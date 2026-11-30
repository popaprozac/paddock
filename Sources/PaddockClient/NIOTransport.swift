#if os(Linux)
@preconcurrency import Crypto  // see ControlLink.swift
import Foundation
import NIOConcurrencyHelpers
import NIOCore
import NIOHTTP1
import NIOPosix
import NIOSSL
import NIOWebSocket

/// The pool link on SwiftNIO, for Linux: Foundation's URLSession there trusts only the system's
/// CAs. NIOSSL takes the pool's CA as its only trust root and checks that the certificate names
/// the host, or, connecting by address, the address.
extension ControlTransport {
    /// A link to `url`, a wss URL, trusting only `authority`, the pool's CA in DER.
    public static func socket(to url: URL, authority: Data) async throws -> any LinkSocket {
        try await NIOLinkSocket.open(url, authority: authority)
    }

    /// Enrolls at `base` with `body`, an EnrollRequest, trusting only the CA in the server's chain
    /// whose key has `pin`: a first handshake only reads the chain and sends nothing, then the
    /// enroll goes over a second with that CA as the only root.
    public static func enroll(at base: URL, body: Data, pin: Data) async throws -> Enrolled {
        let (host, port) = try NIOLink.endpoint(base)
        let reach = "can't reach the control plane at \(base.absoluteString)"
        let chain: [Data]
        do {
            chain = try await NIOLink.chain(host: host, port: port)
        } catch {
            throw PaddockError("\(reach): \(NIOLink.reason(error, host: host))")
        }
        guard let authority = chain.first(where: { NIOLink.pin(of: $0) == pin }) else {
            throw PaddockError("\(reach): the server at \(host) isn't the control plane the join token is for: "
                + "its certificate isn't from that CA")
        }
        do {
            let (status, answer) = try await NIOLink.post(base.appendingPathComponent("v1/enroll"), host: host, port: port,
                                                         body: body, authority: authority)
            return Enrolled(status: status, body: answer, authority: authority)
        } catch {
            throw PaddockError("\(reach): \(NIOLink.reason(error, host: host))")
        }
    }
}

/// A WebSocket on NIO as a LinkSocket. The channel lives in a task that reads it until the link
/// ends; sends go to its writer, which takes them from any task, in turn, waiting when the network
/// is slow, so a big upload doesn't pile up in memory.
final class NIOLinkSocket: LinkSocket {
    let messages: AsyncThrowingStream<Data, Error>
    private let writer: NIOAsyncChannelOutboundWriter<WebSocketFrame>
    private let channel: any Channel
    private let state: NIOLockedValueBox<(code: Int?, closing: Bool)>

    var closeCode: Int? { state.withLockedValue { $0.code } }
    var failure: String? { nil }  // a certificate NIOSSL refuses fails the open, which says why

    private init(messages: AsyncThrowingStream<Data, Error>, writer: NIOAsyncChannelOutboundWriter<WebSocketFrame>,
                 channel: any Channel, state: NIOLockedValueBox<(code: Int?, closing: Bool)>) {
        self.messages = messages
        self.writer = writer
        self.channel = channel
        self.state = state
    }

    private enum Upgrade: Sendable {
        case websocket(NIOAsyncChannel<WebSocketFrame, WebSocketFrame>)
        case refused
    }

    static func open(_ url: URL, authority: Data) async throws -> NIOLinkSocket {
        let (host, port) = try NIOLink.endpoint(url)
        let context = try NIOLink.context(trusting: authority)
        let upgraded: Upgrade
        do {
            let upgrade: EventLoopFuture<Upgrade> = try await NIOLink.bootstrap().connect(host: host, port: port) { channel in
                channel.eventLoop.makeCompletedFuture {
                    // TLS and the upgrade within 15 s, or the channel closes and the open fails.
                    let deadline = channel.eventLoop.scheduleTask(in: .seconds(15)) { channel.close(promise: nil) }
                    try channel.pipeline.syncOperations.addHandler(NIOLink.handler(context, host: host))
                    let upgrader = NIOTypedWebSocketClientUpgrader<Upgrade>(maxFrameSize: 16 << 20) { channel, _ in
                        deadline.cancel()
                        return channel.eventLoop.makeCompletedFuture {
                            .websocket(try NIOAsyncChannel<WebSocketFrame, WebSocketFrame>(wrappingChannelSynchronously: channel))
                        }
                    }
                    var headers = HTTPHeaders()
                    headers.add(name: "Host", value: NIOLink.hostHeader(host: host, port: port))
                    headers.add(name: "Content-Length", value: "0")
                    let head = HTTPRequestHead(version: .http1_1, method: .GET, uri: url.path, headers: headers)
                    let upgrading = NIOTypedHTTPClientUpgradeConfiguration<Upgrade>(
                        upgradeRequestHead: head, upgraders: [upgrader],
                        notUpgradingCompletionHandler: { channel in channel.eventLoop.makeCompletedFuture { .refused } })
                    // The control plane speaks first, its challenge right behind the 101 and often in
                    // the same read; NIO drops bytes left after an upgrade unless told to pass them on.
                    var pipeline = NIOUpgradableHTTPClientPipelineConfiguration(upgradeConfiguration: upgrading)
                    pipeline.leftOverBytesStrategy = .forwardBytes
                    return try channel.pipeline.syncOperations.configureUpgradableHTTPClientPipeline(configuration: pipeline)
                }
            }
            upgraded = try await upgrade.get()
        } catch {
            // A refused certificate says so on its own, as PinnedTrust's refusals do.
            let reason = NIOLink.reason(error, host: host)
            throw PaddockError(NIOLink.refusesCertificate(error) ? reason
                : "can't reach the control plane at https://\(NIOLink.hostHeader(host: host, port: port)): \(reason)")
        }
        guard case let .websocket(channel) = upgraded else {
            throw PaddockError("the control plane at \(host) didn't take the link")
        }

        let state = NIOLockedValueBox<(code: Int?, closing: Bool)>((nil, false))
        let (messages, received) = AsyncThrowingStream<Data, Error>.makeStream()
        let writer = await withCheckedContinuation { (handOut: CheckedContinuation<NIOAsyncChannelOutboundWriter<WebSocketFrame>, Never>) in
            Task {
                do {
                    try await channel.executeThenClose { inbound, outbound in
                        handOut.resume(returning: outbound)
                        try await read(inbound, answering: outbound, into: received, state: state)
                    }
                    received.finish()
                } catch {
                    received.finish(throwing: error)
                }
            }
        }
        return NIOLinkSocket(messages: messages, writer: writer, channel: channel.channel, state: state)
    }

    /// Passes on each whole message, answers pings, and returns at the control plane's close,
    /// answering it unless this side closed first.
    private static func read(_ inbound: NIOAsyncChannelInboundStream<WebSocketFrame>,
                             answering outbound: NIOAsyncChannelOutboundWriter<WebSocketFrame>,
                             into received: AsyncThrowingStream<Data, Error>.Continuation,
                             state: NIOLockedValueBox<(code: Int?, closing: Bool)>) async throws {
        var message = Data()
        for try await frame in inbound {
            var data = frame.unmaskedData
            switch frame.opcode {
            case .text, .binary, .continuation:
                message.append(contentsOf: data.readableBytesView)
                guard frame.fin else { continue }
                received.yield(message)
                message = Data()
            case .ping:
                try await outbound.write(WebSocketFrame(fin: true, opcode: .pong, maskKey: .random(), data: data))
            case .connectionClose:
                let code = data.readInteger(as: UInt16.self)
                let answer = state.withLockedValue { state -> Bool in
                    state.code = code.map(Int.init) ?? 1005  // 1005: closed with no code
                    defer { state.closing = true }
                    return !state.closing
                }
                if answer {
                    try? await outbound.write(NIOLink.closeFrame(code ?? 1000))
                }
                return
            default:
                continue
            }
        }
    }

    func send(_ text: String) async throws {
        try await writer.write(WebSocketFrame(fin: true, opcode: .text, maskKey: .random(), data: ByteBuffer(string: text)))
    }

    func close() {
        let first = state.withLockedValue { state -> Bool in
            defer { state.closing = true }
            return !state.closing
        }
        guard first else { return }
        let (writer, channel) = (writer, channel)
        Task { try? await writer.write(NIOLink.closeFrame(1000)) }
        // A control plane that never answers the close doesn't keep the connection open.
        channel.eventLoop.scheduleTask(in: .seconds(5)) { channel.close(promise: nil) }
    }
}

/// What both NIO calls need: TLS that trusts one CA, the server's chain, a POST, and errors in words.
enum NIOLink {
    static func endpoint(_ url: URL) throws -> (host: String, port: Int) {
        guard let host = url.host, !host.isEmpty else { throw PaddockError("no host in \(url.absoluteString)") }
        return (host, url.port ?? 443)
    }

    static func hostHeader(host: String, port: Int) -> String {
        port == 443 ? host : "\(host):\(port)"
    }

    static func bootstrap() -> ClientBootstrap {
        ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton).connectTimeout(.seconds(10))
    }

    /// TLS 1.2 or later, with `authority` as the only root, the certificate checked against the host.
    static func context(trusting authority: Data) throws -> NIOSSLContext {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = .tlsv12
        configuration.trustRoots = .certificates([try NIOSSLCertificate(bytes: [UInt8](authority), format: .der)])
        configuration.certificateVerification = .fullVerification
        return try NIOSSLContext(configuration: configuration)
    }

    /// No SNI for an address; NIOSSL then checks the address against the certificate's IP names.
    static func handler(_ context: NIOSSLContext, host: String) throws -> NIOSSLClientHandler {
        try NIOSSLClientHandler(context: context, serverHostname: isAddress(host) ? nil : host)
    }

    static func isAddress(_ host: String) -> Bool {
        (try? SocketAddress(ipAddress: host, port: 0)) != nil
    }

    static func closeFrame(_ code: UInt16) -> WebSocketFrame {
        var data = ByteBuffer()
        data.writeInteger(code)
        return WebSocketFrame(fin: true, opcode: .connectionClose, maskKey: .random(), data: data)
    }

    /// The token's pin of a certificate: the SHA-256 of its SubjectPublicKeyInfo.
    static func pin(of certificate: Data) -> Data? {
        guard let key = try? NIOSSLCertificate(bytes: [UInt8](certificate), format: .der).extractPublicKey(),
              let info = try? key.toSPKIBytes()
        else { return nil }
        return Data(SHA256.hash(data: info))
    }

    /// The server's certificates from a handshake that ends once it has them, so nothing is sent.
    static func chain(host: String, port: Int) async throws -> [Data] {
        var configuration = TLSConfiguration.makeClientConfiguration()
        configuration.minimumTLSVersion = .tlsv12
        let context = try NIOSSLContext(configuration: configuration)
        let chain = MultiThreadedEventLoopGroup.singleton.any().makePromise(of: [Data].self)
        let channel = try await bootstrap().connect(host: host, port: port) { channel in
            channel.eventLoop.makeCompletedFuture {
                channel.eventLoop.scheduleTask(in: .seconds(15)) {
                    chain.fail(PaddockError("the control plane didn't finish TLS within 15 s"))
                    channel.close(promise: nil)
                }
                try channel.pipeline.syncOperations.addHandler(NIOSSLClientHandler(
                    context: context, serverHostname: isAddress(host) ? nil : host,
                    customVerificationCallback: { (certificates: [NIOSSLCertificate], verdict: EventLoopPromise<NIOSSLVerificationResult>) in
                        chain.succeed(certificates.compactMap { try? Data($0.toDERBytes()) })
                        verdict.succeed(.failed)
                    }))
                return channel
            }
        }
        defer { channel.close(promise: nil) }
        return try await chain.futureResult.get()
    }

    /// POSTs `body` as JSON, trusting only `authority`, and returns the status and the answer.
    static func post(_ url: URL, host: String, port: Int, body: Data, authority: Data) async throws -> (Int, Data) {
        let context = try context(trusting: authority)
        let channel = try await bootstrap().connect(host: host, port: port) { channel in
            channel.eventLoop.makeCompletedFuture {
                channel.eventLoop.scheduleTask(in: .seconds(30)) { channel.close(promise: nil) }
                try channel.pipeline.syncOperations.addHandler(handler(context, host: host))
                try channel.pipeline.syncOperations.addHTTPClientHandlers()
                return try NIOAsyncChannel<HTTPClientResponsePart, HTTPClientRequestPart>(wrappingChannelSynchronously: channel)
            }
        }
        return try await channel.executeThenClose { inbound, outbound in
            var headers = HTTPHeaders()
            headers.add(name: "Host", value: hostHeader(host: host, port: port))
            headers.add(name: "Content-Type", value: "application/json")
            headers.add(name: "Content-Length", value: String(body.count))
            headers.add(name: "Connection", value: "close")
            try await outbound.write(.head(HTTPRequestHead(version: .http1_1, method: .POST, uri: url.path, headers: headers)))
            try await outbound.write(.body(.byteBuffer(ByteBuffer(bytes: body))))
            try await outbound.write(.end(nil))
            var status = 0
            var answer = Data()
            for try await part in inbound {
                switch part {
                case let .head(head): status = Int(head.status.code)
                case let .body(buffer): answer.append(contentsOf: buffer.readableBytesView)
                case .end: return (status, answer)
                }
            }
            throw PaddockError("the control plane closed the connection before answering")
        }
    }

    /// Whether NIOSSL refused the server's certificate: not from the CA, or not naming the host.
    static func refusesCertificate(_ error: Error) -> Bool {
        if let error = error as? NIOSSLExtraError, error == .failedToValidateHostname { return true }
        if case let .handshakeFailed(inner)? = error as? NIOSSLError { return "\(inner)".contains("CERTIFICATE_VERIFY_FAILED") }
        return false
    }

    /// An error from NIO in words: the certificate, the connection, or NIO's own description.
    static func reason(_ error: Error, host: String) -> String {
        if let error = error as? PaddockError { return error.message }
        if let error = error as? NIOSSLExtraError, error == .failedToValidateHostname {
            return "the server at \(host) doesn't know itself as \(host): if it is the same control plane, "
                + "start it with --name \(host); if not, log in to it"
        }
        if case let .handshakeFailed(inner)? = error as? NIOSSLError {
            if "\(inner)".contains("CERTIFICATE_VERIFY_FAILED") {
                return "the server at \(host) isn't the control plane this client trusts: its certificate isn't "
                    + "from the CA saved when it logged in"
            }
            return "TLS with \(host) failed: \(inner)"
        }
        if let error = error as? NIOConnectionError, let first = error.connectionErrors.first?.error as? IOError {
            return String(cString: strerror(first.errnoCode))
        }
        if let error = error as? ChannelError, error == .connectTimeout(.seconds(10)) {
            return "nothing answered at \(host) within 10 s"
        }
        if let error = error as? ChannelError, error == .ioOnClosedChannel || error == .alreadyClosed {
            return "the connection closed before TLS and the link were set up, within 15 s"
        }
        return "\(error)"
    }
}
#endif
