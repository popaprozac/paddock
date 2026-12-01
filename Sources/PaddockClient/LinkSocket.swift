import Foundation

/// A WebSocket to the control plane, carrying whole messages, that trusts only the pool's CA:
/// what PoolConnection needs from the OS. Each OS has its own, in ControlTransport.
public protocol LinkSocket: Sendable {
    /// Every whole message from the control plane, in order. It finishes, or throws, when the
    /// link ends; read it from one task.
    var messages: AsyncThrowingStream<Data, Error> { get }
    /// The close code the control plane ended the link with, once it has: 1008 when it refused
    /// this client, 1001 when it stopped.
    var closeCode: Int? { get }
    /// Why the server's certificate was refused, in words, if it was and the error alone doesn't say.
    var failure: String? { get }
    /// Sends one text message, once the network takes it.
    func send(_ text: String) async throws
    /// Ends the link with a normal closure.
    func close()
}

/// How this OS reaches the control plane over TLS while trusting only the pool's CA: Apple's
/// URLSession with PinnedTrust, SwiftNIO on Linux.
public enum ControlTransport {
    /// An answer to an enroll, and the CA the server's certificate chained to: the one the token
    /// pinned.
    public struct Enrolled: Sendable {
        public var status: Int
        public var body: Data
        public var authority: Data  // the CA certificate, DER
    }
}
