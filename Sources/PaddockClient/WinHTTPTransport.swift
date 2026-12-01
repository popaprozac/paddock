#if os(Windows)
import CWinHTTP
@preconcurrency import Crypto  // see ControlLink.swift
import Foundation
import WinSDK

/// The pool link on WinHTTP, for Windows: URLSession there trusts only the system's CAs, and
/// SwiftNIO doesn't build. WinHTTP's own certificate checks are turned off, and the certificate
/// is checked here instead, right after the TLS handshake and before anything secret is sent: a
/// chain engine whose only root is the pool's CA, then Windows' SSL policy for the host.
extension ControlTransport {
    /// A link to `url`, a wss URL, trusting only `authority`, the pool's CA in DER.
    public static func socket(to url: URL, authority: Data) async throws -> any LinkSocket {
        try await WinHTTP.offThread { try WinHTTPLinkSocket(url: url, authority: authority) }
    }

    /// Enrolls at `base` with `body`, an EnrollRequest, trusting only the CA in the server's chain
    /// whose key has `pin`, all on one connection: the request's headers go with the handshake,
    /// and its body, which holds the token, only once the certificate checks out.
    public static func enroll(at base: URL, body: Data, pin: Data) async throws -> Enrolled {
        try await WinHTTP.offThread { try WinHTTP.enroll(at: base, body: body, pin: pin) }
    }
}

/// A WinHTTP WebSocket as a LinkSocket. A thread of its own reads it, and owns its handles, until
/// the link ends; sends go out in turn on a queue of their own, each waiting for the network.
final class WinHTTPLinkSocket: LinkSocket, @unchecked Sendable {
    let messages: AsyncThrowingStream<Data, Error>
    private let handles: WinHTTP.Handles
    private let socket: HINTERNET
    private let sends = DispatchQueue(label: "paddock.winhttp.send")
    private let lock = NSLock()
    private var code: Int?
    private var ended = false  // the reader closed the handles; under lock

    var closeCode: Int? { lock.withLock { code } }
    var failure: String? { nil }  // a refused certificate fails the open, which says why

    /// Connects, checks the certificate and upgrades, blocking: call it off the cooperative pool.
    init(url: URL, authority: Data) throws {
        let handles = try WinHTTP.open(url, method: "GET")
        guard WinHttpSetOption(handles.request, WinHTTP.optionUpgradeToWebSocket, nil, 0) else {
            handles.close()
            throw WinHTTP.failure("asking \(handles.host) for a WebSocket")
        }
        guard WinHttpSendRequest(handles.request, nil, 0, nil, 0, 0, 0) else {
            handles.close()
            throw WinHTTP.failure("reaching the control plane at \(handles.host)")
        }
        do {
            try WinHTTP.verify(handles.request, host: handles.host, authority: authority)
        } catch {
            handles.close()
            throw error
        }
        guard WinHttpReceiveResponse(handles.request, nil) else {
            handles.close()
            throw WinHTTP.failure("reading the control plane's answer")
        }
        let status = WinHTTP.statusCode(handles.request)
        guard status == 101, let socket = WinHttpWebSocketCompleteUpgrade(handles.request, 0) else {
            handles.close()
            throw PaddockError("the control plane at \(handles.host) didn't take the link (HTTP \(status))")
        }
        // The link waits as long as it's open: the timeouts were for setting it up.
        var forever: DWORD = 0
        _ = WinHttpSetOption(socket, WinHTTP.optionReceiveTimeout, &forever, DWORD(MemoryLayout<DWORD>.size))
        self.handles = handles
        self.socket = socket
        let (messages, received) = AsyncThrowingStream<Data, Error>.makeStream()
        self.messages = messages
        Thread.detachNewThread { [self] in read(into: received) }
    }

    /// Passes on each whole message until the control plane closes the link or it fails, then
    /// closes the handles.
    private func read(into received: AsyncThrowingStream<Data, Error>.Continuation) {
        var message = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var outcome: Error?
        while true {
            var read: DWORD = 0
            var type = WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE
            let error = WinHttpWebSocketReceive(socket, &buffer, DWORD(buffer.count), &read, &type)
            guard error == 0 else {
                outcome = WinHTTP.failure("reading the link", code: error)
                break
            }
            if type == WINHTTP_WEB_SOCKET_CLOSE_BUFFER_TYPE {
                var status: USHORT = 0
                var reasonLength: DWORD = 0
                if WinHttpWebSocketQueryCloseStatus(socket, &status, nil, 0, &reasonLength) == 0 {
                    lock.withLock { code = Int(status) }
                }
                break
            }
            message.append(contentsOf: buffer[0..<Int(read)])
            if type == WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE || type == WINHTTP_WEB_SOCKET_BINARY_MESSAGE_BUFFER_TYPE {
                received.yield(message)
                message = Data()
            }
        }
        // Sends still queued find the link ended rather than a closed handle.
        sends.sync { lock.withLock { ended = true } }
        WinHttpCloseHandle(socket)
        handles.close()
        if let outcome { received.finish(throwing: outcome) } else { received.finish() }
    }

    func send(_ text: String) async throws {
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
            sends.async { [self] in
                guard !lock.withLock({ ended }) else {
                    return sent.resume(throwing: PaddockError("the link closed"))
                }
                var bytes = Array(text.utf8)
                let error = WinHttpWebSocketSend(socket, WINHTTP_WEB_SOCKET_UTF8_MESSAGE_BUFFER_TYPE, &bytes, DWORD(bytes.count))
                if error == 0 {
                    sent.resume()
                } else {
                    sent.resume(throwing: WinHTTP.failure("sending on the link", code: error))
                }
            }
        }
    }

    /// Sends the close and returns: the control plane answers it, and the reader ends there.
    func close() {
        sends.async { [self] in
            guard !lock.withLock({ ended }) else { return }
            _ = WinHttpWebSocketShutdown(socket, 1000, nil, 0)
        }
    }
}

/// What both WinHTTP calls need: handles, the certificate check, the pin, and errors in words.
enum WinHTTP {
    // WinHTTP's and CryptoAPI's values, spelled here: several are cast macros Swift doesn't import.
    static let accessDefaultProxy: DWORD = 0
    static let flagSecure: DWORD = 0x0080_0000
    static let optionSecurityFlags: DWORD = 31
    static let optionReceiveTimeout: DWORD = 7
    static let optionServerCertContext: DWORD = 78
    static let optionUpgradeToWebSocket: DWORD = 114
    // WinHTTP's own checks, all off: verify() checks against the pool's CA only.
    static let ignoreOwnChecks: DWORD = 0x100 | 0x200 | 0x1000 | 0x2000  // unknown CA, wrong usage, name, date
    static let queryStatusCode: DWORD = 19 | 0x2000_0000  // WINHTTP_QUERY_STATUS_CODE | WINHTTP_QUERY_FLAG_NUMBER
    static let encoding: DWORD = 0x1 | 0x1_0000  // X509_ASN_ENCODING | PKCS_7_ASN_ENCODING
    static let storeAddAlways: DWORD = 4
    // Pointers that are really numbers, computed each time: a stored pointer isn't Sendable.
    static var storeProviderMemory: UnsafePointer<CChar>? { UnsafePointer(bitPattern: 2) }  // CERT_STORE_PROV_MEMORY
    static var policySSL: UnsafePointer<CChar>? { UnsafePointer(bitPattern: 4) }  // CERT_CHAIN_POLICY_SSL
    static var publicKeyInfo: UnsafePointer<CChar>? { UnsafePointer(bitPattern: 8) }  // X509_PUBLIC_KEY_INFO
    static let authServer: DWORD = 2  // AUTHTYPE_SERVER

    struct Handles: @unchecked Sendable {
        let session: HINTERNET, connection: HINTERNET, request: HINTERNET
        let host: String

        func close() {
            WinHttpCloseHandle(request)
            WinHttpCloseHandle(connection)
            WinHttpCloseHandle(session)
        }
    }

    /// Runs a blocking WinHTTP call on a thread of its own, so it never holds a cooperative one.
    static func offThread<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            Thread.detachNewThread { continuation.resume(with: Result { try body() }) }
        }
    }

    static func wide<T>(_ text: String, _ body: (UnsafePointer<WCHAR>) throws -> T) rethrows -> T {
        try text.withCString(encodedAs: UTF16.self) { try body($0) }
    }

    /// A session, a connection and a request to `url`, with WinHTTP's own certificate checks off,
    /// and 10 s to resolve and connect, 30 s to send and to wait for an answer.
    static func open(_ url: URL, method: String) throws -> Handles {
        guard let host = url.host, !host.isEmpty else { throw PaddockError("no host in \(url.absoluteString)") }
        guard let session = wide("paddock", { WinHttpOpen($0, accessDefaultProxy, nil, nil, 0) }) else {
            throw failure("starting WinHTTP")
        }
        _ = WinHttpSetTimeouts(session, 10_000, 10_000, 30_000, 30_000)
        guard let connection = wide(host, { WinHttpConnect(session, $0, INTERNET_PORT(url.port ?? 443), 0) }) else {
            WinHttpCloseHandle(session)
            throw failure("reaching \(host)")
        }
        let path = url.path.isEmpty ? "/" : url.path
        guard let request = wide(method, { verb in wide(path) { WinHttpOpenRequest(connection, verb, $0, nil, nil, nil, flagSecure) } }) else {
            WinHttpCloseHandle(connection)
            WinHttpCloseHandle(session)
            throw failure("making the request to \(host)")
        }
        let handles = Handles(session: session, connection: connection, request: request, host: host)
        var flags = ignoreOwnChecks
        guard WinHttpSetOption(request, optionSecurityFlags, &flags, DWORD(MemoryLayout<DWORD>.size)) else {
            handles.close()
            throw failure("turning off WinHTTP's own certificate checks")
        }
        return handles
    }

    static func enroll(at base: URL, body: Data, pin: Data) throws -> ControlTransport.Enrolled {
        let reach = "can't reach the control plane at \(base.absoluteString)"
        let handles = try open(base.appendingPathComponent("v1/enroll"), method: "POST")
        defer { handles.close() }
        let sent = wide("Content-Type: application/json\r\n") {
            WinHttpSendRequest(handles.request, $0, DWORD.max, nil, 0, DWORD(body.count), 0)
        }
        guard sent else { throw PaddockError("\(reach): \(failure("connecting", code: GetLastError()).message)") }
        let leaf = try serverCertificate(handles.request)
        defer { CertFreeCertificateContext(leaf) }
        guard let authority = chain(of: leaf).first(where: { $0.pin == pin })?.der else {
            throw PaddockError("\(reach): the server at \(handles.host) isn't the control plane the join token is for: "
                + "its certificate isn't from that CA")
        }
        do {
            try check(leaf, host: handles.host, authority: authority)
        } catch let error as PaddockError {
            throw PaddockError("\(reach): \(error.message)")
        }
        var written: DWORD = 0
        let wrote = body.withUnsafeBytes { WinHttpWriteData(handles.request, $0.baseAddress, DWORD(body.count), &written) }
        guard wrote, written == DWORD(body.count) else { throw PaddockError("\(reach): \(failure("sending", code: GetLastError()).message)") }
        guard WinHttpReceiveResponse(handles.request, nil) else {
            throw PaddockError("\(reach): \(failure("reading the answer", code: GetLastError()).message)")
        }
        let status = statusCode(handles.request)
        var answer = Data()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            var read: DWORD = 0
            guard WinHttpReadData(handles.request, &buffer, DWORD(buffer.count), &read) else {
                throw PaddockError("\(reach): \(failure("reading the answer", code: GetLastError()).message)")
            }
            if read == 0 { break }
            answer.append(contentsOf: buffer[0..<Int(read)])
        }
        return ControlTransport.Enrolled(status: status, body: answer, authority: authority)
    }

    /// Checks the certificate the request's handshake brought against `authority` alone.
    static func verify(_ request: HINTERNET, host: String, authority: Data) throws {
        let leaf = try serverCertificate(request)
        defer { CertFreeCertificateContext(leaf) }
        try check(leaf, host: host, authority: authority)
    }

    static func serverCertificate(_ request: HINTERNET) throws -> PCCERT_CONTEXT {
        var certificate: PCCERT_CONTEXT? = nil
        var size = DWORD(MemoryLayout<PCCERT_CONTEXT?>.size)
        guard WinHttpQueryOption(request, optionServerCertContext, &certificate, &size), let certificate else {
            throw failure("reading the server's certificate")
        }
        return certificate
    }

    /// The certificates the server sent, each in DER with its key's pin.
    static func chain(of leaf: PCCERT_CONTEXT) -> [(der: Data, pin: Data?)] {
        var chain: [(der: Data, pin: Data?)] = []
        var current: PCCERT_CONTEXT? = nil
        while let next = CertEnumCertificatesInStore(leaf.pointee.hCertStore, current) {
            chain.append((Data(bytes: next.pointee.pbCertEncoded, count: Int(next.pointee.cbCertEncoded)), pin(of: next)))
            current = next
        }
        return chain
    }

    /// The token's pin of a certificate: the SHA-256 of its SubjectPublicKeyInfo.
    static func pin(of certificate: PCCERT_CONTEXT) -> Data? {
        var info = certificate.pointee.pCertInfo.pointee.SubjectPublicKeyInfo
        var size: DWORD = 0
        guard CryptEncodeObjectEx(encoding, publicKeyInfo, &info, 0, nil, nil, &size) else { return nil }
        var der = [UInt8](repeating: 0, count: Int(size))
        guard CryptEncodeObjectEx(encoding, publicKeyInfo, &info, 0, nil, &der, &size) else { return nil }
        return Data(SHA256.hash(data: der[0..<Int(size)]))
    }

    /// Whether `leaf` chains to `authority` and nothing else, and names `host`.
    static func check(_ leaf: PCCERT_CONTEXT, host: String, authority: Data) throws {
        guard let roots = CertOpenStore(storeProviderMemory, 0, 0, 0, nil) else { throw failure("making a certificate store") }
        defer { CertCloseStore(roots, 0) }
        let added = authority.withUnsafeBytes {
            CertAddEncodedCertificateToStore(roots, encoding, $0.bindMemory(to: BYTE.self).baseAddress, DWORD(authority.count),
                                             storeAddAlways, nil)
        }
        guard added else { throw failure("reading the pool's CA") }
        var configuration = CERT_CHAIN_ENGINE_CONFIG()
        configuration.cbSize = DWORD(MemoryLayout<CERT_CHAIN_ENGINE_CONFIG>.size)
        configuration.hExclusiveRoot = roots
        var engine: HCERTCHAINENGINE? = nil
        guard CertCreateCertificateChainEngine(&configuration, &engine) else { throw failure("making a chain engine") }
        defer { CertFreeCertificateChainEngine(engine) }
        var parameters = CERT_CHAIN_PARA()
        parameters.cbSize = DWORD(MemoryLayout<CERT_CHAIN_PARA>.size)
        var chain: PCCERT_CHAIN_CONTEXT? = nil
        guard CertGetCertificateChain(engine, leaf, nil, leaf.pointee.hCertStore, &parameters, 0, nil, &chain), let chain else {
            throw failure("building the certificate chain")
        }
        defer { CertFreeCertificateChain(chain) }
        var status = CERT_CHAIN_POLICY_STATUS()
        status.cbSize = DWORD(MemoryLayout<CERT_CHAIN_POLICY_STATUS>.size)
        let checked: Bool = wide(host) { name in
            var ssl = SSL_EXTRA_CERT_CHAIN_POLICY_PARA()
            ssl.cbSize = DWORD(MemoryLayout<SSL_EXTRA_CERT_CHAIN_POLICY_PARA>.size)
            ssl.dwAuthType = authServer
            ssl.pwszServerName = UnsafeMutablePointer(mutating: name)
            return withUnsafeMutablePointer(to: &ssl) { extra in
                var policy = CERT_CHAIN_POLICY_PARA()
                policy.cbSize = DWORD(MemoryLayout<CERT_CHAIN_POLICY_PARA>.size)
                policy.pvExtraPolicyPara = UnsafeMutableRawPointer(extra)
                return CertVerifyCertificateChainPolicy(policySSL, chain, &policy, &status)
            }
        }
        guard checked else { throw failure("checking the certificate") }
        switch status.dwError {
        case 0:
            return
        case 0x800B_010F:  // CERT_E_CN_NO_MATCH
            throw PaddockError("the server at \(host) doesn't know itself as \(host): if it is the same control plane, "
                + "start it with --name \(host); if not, log in to it")
        default:
            throw PaddockError("the server at \(host) isn't the control plane this client trusts: its certificate isn't "
                + "from the CA saved when it logged in (Windows says \(hex(status.dwError)))")
        }
    }

    static func statusCode(_ request: HINTERNET) -> Int {
        var status: DWORD = 0
        var size = DWORD(MemoryLayout<DWORD>.size)
        guard WinHttpQueryHeaders(request, queryStatusCode, nil, &status, &size, nil) else { return 0 }
        return Int(status)
    }

    /// What failed and why, in Windows' own words for the error, WinHTTP's included.
    static func failure(_ what: String, code: DWORD = GetLastError()) -> PaddockError {
        var buffer = [WCHAR](repeating: 0, count: 512)
        let flags = DWORD(FORMAT_MESSAGE_FROM_SYSTEM | FORMAT_MESSAGE_FROM_HMODULE | FORMAT_MESSAGE_IGNORE_INSERTS)
        let module = wide("winhttp.dll") { GetModuleHandleW($0) }
        let length = FormatMessageW(flags, module.map { UnsafeRawPointer($0) }, code, 0, &buffer, DWORD(buffer.count), nil)
        let words = length > 0
            ? String(decoding: buffer[0..<Int(length)], as: UTF16.self).trimmingCharacters(in: .whitespacesAndNewlines)
            : "Windows error \(code)"
        return PaddockError("\(what) failed: \(words)")
    }

    static func hex(_ value: DWORD) -> String {
        "0x" + String(value, radix: 16, uppercase: true)
    }
}
#endif
