import Foundation
import PaddockClient
import Testing

/// The paddock binary itself against a real paddock-control: logging in, the pool's hosts, top and
/// logging out, run as a person runs them, each test with a paddock home of its own. Runs when
/// PADDOCK_BINARY names a built paddock and PADDOCK_CONTROL a paddock-control, as CI's jobs set them.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["PADDOCK_BINARY"] != nil
                             && ProcessInfo.processInfo.environment["PADDOCK_CONTROL"] != nil,
                             "set PADDOCK_BINARY to a built paddock and PADDOCK_CONTROL to a paddock-control binary"))
struct CommandLineTests {
    @Test func logsInListsTheHostsAndLogsOut() throws {
        let control = try ControlPlane()
        defer { control.stop() }
        let home = try TemporaryDirectory()
        let url = control.url.absoluteString

        let version = try paddock(["--version"], home: home)
        #expect(version.status == 0 && version.output.trimmingCharacters(in: .whitespacesAndNewlines) == paddockVersion, "\(version.output)")
        let login = try paddock(["login", url, "--token", control.loginToken()], home: home)
        #expect(login.status == 0 && login.output.contains("Logged in to the control plane at \(url)"), "\(login.output)")
        let hosts = try paddock(["hosts"], home: home)
        #expect(hosts.status == 0 && hosts.output.contains("No Macs have joined the pool yet"), "\(hosts.output)")
        for command in [["hosts", "--json"], ["top", "--json"]] {
            let result = try paddock(command, home: home)
            #expect(result.status == 0, "\(command): \(result.output)")
            let parsed = try? JSONSerialization.jsonObject(with: Data(result.output.utf8)) as? [Any]
            #expect(parsed?.isEmpty == true, "\(command): \(result.output)")  // no Mac has joined
        }
        let logout = try paddock(["logout"], home: home)
        #expect(logout.status == 0 && logout.output.contains("Logged out of \(url); it no longer knows client-"), "\(logout.output)")
        #expect(try paddock(["hosts"], home: home).status != 0)
    }

    @Test func refusesATokenPinningAnotherCA() throws {
        let control = try ControlPlane()
        defer { control.stop() }
        let home = try TemporaryDirectory()
        let parts = try control.loginToken().split(separator: ".")
        let otherPin = Data(repeating: 7, count: 32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
        let login = try paddock(["login", control.url.absoluteString, "--token", "\(parts[0]).\(parts[1]).\(otherPin)"], home: home)
        #expect(login.status != 0 && login.output.contains("isn't the control plane the join token is for"), "\(login.output)")
        #expect(try paddock(["hosts"], home: home).status != 0)  // nothing was saved
    }

    @Test func aVMCommandWithNoLoginGoesToThisMachinesServe() throws {
        let home = try TemporaryDirectory()
        let acquire = try paddock(["acquire"], home: home)
        #expect(acquire.status != 0, "\(acquire.output)")
#if !os(macOS)
        #expect(acquire.output.contains("paddock serve runs only on a Mac"), "\(acquire.output)")
#endif
    }

    /// Runs paddock with `arguments` and `home` as its paddock home, and returns its exit status and
    /// what it printed on either stream.
    private func paddock(_ arguments: [String], home: TemporaryDirectory) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["PADDOCK_BINARY"] ?? "")
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PADDOCK_HOME"] = ControlPlane.path(home.url)
        environment["PADDOCK_LOCAL"] = nil
        process.environment = environment
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }
}
