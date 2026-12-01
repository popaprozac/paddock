import Foundation
import PaddockClient
import Testing

/// The pool link on this OS's transport against a real paddock-control: logging in with the token's
/// pin, a link that's accepted, and the refusals that keep a client to its own control plane. Runs
/// when PADDOCK_CONTROL names a paddock-control binary, as CI's jobs set it.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PADDOCK_CONTROL"] != nil,
                             "set PADDOCK_CONTROL to a paddock-control binary"))
struct PoolLinkTests {
    @Test func logsInAndListsTheHosts() async throws {
        let control = try ControlPlane()
        defer { control.stop() }
        let identity = try await control.logIn()
        #expect(identity.id.hasPrefix("client-"))
        let connection = try await PoolConnection.open(identity)
        defer { connection.close() }
        let answers = try await connection.ask(ControlLink.Message(type: "request", op: "hosts"))
        #expect(answers.last?.done == true)
        #expect(answers.flatMap { $0.hosts ?? [] }.isEmpty)  // no Mac has joined
    }

    @Test func refusesATokenPinningAnotherCABeforeSendingItsSecret() async throws {
        let control = try ControlPlane()
        defer { control.stop() }
        let token = try control.loginToken()
        let parts = token.split(separator: ".")
        let otherPin = Data(repeating: 7, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let forged = try ControlLink.Token("\(parts[0]).\(parts[1]).\(otherPin)")
        let error = await #expect(throws: PaddockError.self) {
            try await ControlEnrollment.join(control.url, token: forged, as: .client, name: "test")
        }
        #expect(error?.message.contains("isn't the control plane the join token is for") == true, "\(error?.message ?? "")")
        // The secret went nowhere: the same token still logs in.
        _ = try await ControlEnrollment.join(control.url, token: ControlLink.Token(token), as: .client, name: "test")
    }

    @Test func refusesAnotherControlPlanesCertificate() async throws {
        let ours = try ControlPlane(), theirs = try ControlPlane()
        defer { ours.stop(); theirs.stop() }
        var identity = try await ours.logIn()
        identity.url = theirs.url
        let error = await #expect(throws: PaddockError.self) { try await PoolConnection.open(identity) }
        #expect(error?.message.contains("isn't the control plane") == true, "\(error?.message ?? "")")
    }

#if !os(macOS)  // macOS's loopback has 127.0.0.1 only
    @Test func refusesACertificateThatDoesntListTheAddress() async throws {
        // A control plane's certificate lists its interfaces' addresses, and 127.0.0.2 isn't one.
        let control = try ControlPlane(listen: "127.0.0.2")
        defer { control.stop() }
        let error = await #expect(throws: PaddockError.self) { try await control.logIn() }
        #expect(error?.message.contains("doesn't know itself as 127.0.0.2") == true, "\(error?.message ?? "")")
    }
#endif
}

/// A paddock-control run in a state folder of its own, on a free port.
final class ControlPlane: @unchecked Sendable {
    let url: URL
    private let binary: URL
    private let state: URL
    private let process = Process()

    init(listen host: String = "127.0.0.1") throws {
        binary = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PADDOCK_CONTROL"] ?? "")
        // A short path: the admin socket in it has to fit a Unix socket's 104 bytes, which macOS's
        // own temporary folder is too deep for.
#if os(Windows)
        let parent = FileManager.default.temporaryDirectory
#else
        let parent = URL(fileURLWithPath: "/tmp", isDirectory: true)
#endif
        state = parent.appendingPathComponent("pdk-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        process.executableURL = binary
        process.arguments = ["run", "-listen", "\(host):0", "-state", Self.path(state)]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        // Its first line says where it listens: "paddock control plane listening on 127.0.0.1:PORT".
        var text = ""
        while !text.contains("\n") {
            let data = output.fileHandleForReading.availableData
            guard !data.isEmpty else { throw PaddockError("paddock-control stopped: \(text)") }
            text += String(decoding: data, as: UTF8.self)
        }
        let line = text.split(separator: "\n")[0]
        guard line.hasPrefix("paddock control plane listening on "), let port = line.split(separator: ":").last else {
            throw PaddockError("paddock-control said: \(text)")
        }
        url = URL(string: "https://\(host):\(port)")!
        // Keep reading what it logs, so a full pipe never holds it up.
        output.fileHandleForReading.readabilityHandler = { _ = $0.availableData }
    }

    /// A fresh login token, from paddock-control login-token.
    func loginToken() throws -> String {
        let tokens = Process()
        tokens.executableURL = binary
        tokens.arguments = ["login-token", "-state", Self.path(state)]
        let output = Pipe()
        tokens.standardOutput = output
        try tokens.run()
        let text = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        tokens.waitUntilExit()
        guard let token = text.split(separator: "\n").map({ $0.trimmingCharacters(in: .whitespaces) })
            .first(where: { $0.hasPrefix("pl1.") })
        else { throw PaddockError("no login token in: \(text)") }
        return token
    }

    func logIn() async throws -> ControlIdentity {
        try await ControlEnrollment.join(url, token: ControlLink.Token(loginToken()), as: .client, name: "test")
    }

    func stop() {
        process.terminate()
        process.waitUntilExit()
        try? FileManager.default.removeItem(at: state)
    }

    /// A folder's path as this OS spells it, for a command's arguments.
    private static func path(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { String(cString: $0!) }
    }
}
