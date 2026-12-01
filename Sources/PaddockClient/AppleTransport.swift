#if canImport(Security)
import Foundation
import Security

/// The pool link on Apple's URLSession, with PinnedTrust checking the control plane's certificate.
extension ControlTransport {
    /// A link to `url`, a wss URL, trusting only `authority`, the pool's CA in DER.
    public static func socket(to url: URL, authority: Data) async throws -> any LinkSocket {
        try AppleLinkSocket(url: url, authority: authority)
    }

    /// Enrolls at `base` with `body`, an EnrollRequest, trusting only the CA in the server's chain
    /// whose key has `pin`.
    public static func enroll(at base: URL, body: Data, pin: Data) async throws -> Enrolled {
        let trust = PinnedTrust(.pin(pin))
        let session = URLSession(configuration: .ephemeral, delegate: trust, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: base.appendingPathComponent("v1/enroll"), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        let data: Data, response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw PaddockError("can't reach the control plane at \(base.absoluteString): \(trust.failure ?? error.localizedDescription)")
        }
        guard let authority = trust.matchedAuthority else {
            throw PaddockError("the control plane at \(base.absoluteString) answered without the CA the token pins")
        }
        return Enrolled(status: (response as? HTTPURLResponse)?.statusCode ?? 0, body: data,
                        authority: SecCertificateCopyData(authority) as Data)
    }
}

/// A URLSessionWebSocketTask as a LinkSocket.
final class AppleLinkSocket: LinkSocket, @unchecked Sendable {
    let messages: AsyncThrowingStream<Data, Error>
    private let session: URLSession
    private let task: URLSessionWebSocketTask
    private let trust: PinnedTrust

    init(url: URL, authority: Data) throws {
        guard let certificate = SecCertificateCreateWithData(nil, authority as CFData) else {
            throw PaddockError("the saved control plane CA can't be read; log in again")
        }
        let trust = PinnedTrust(.authority(certificate))
        let session = URLSession(configuration: .ephemeral, delegate: trust, delegateQueue: nil)
        let task = session.webSocketTask(with: url)
        task.maximumMessageSize = 16 << 20
        let (messages, received) = AsyncThrowingStream<Data, Error>.makeStream()
        self.trust = trust
        self.session = session
        self.task = task
        self.messages = messages
        // A task URLSession ends, at TLS or later, can leave a pending receive() never resumed, as
        // serve's link found; so the messages end as soon as URLSession says the task ended.
        trust.onTaskEnd { received.finish(throwing: $0) }
        task.resume()
        Task.detached {
            while true {
                do {
                    switch try await task.receive() {
                    case let .string(text): received.yield(Data(text.utf8))
                    case let .data(data): received.yield(data)
                    @unknown default: continue
                    }
                } catch {
                    received.finish(throwing: error)
                    return
                }
            }
        }
    }

    var closeCode: Int? {
        task.closeCode == .invalid ? nil : task.closeCode.rawValue
    }

    var failure: String? {
        trust.failure
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
        session.finishTasksAndInvalidate()
    }
}
#endif
