import Foundation
@testable import PaddockCore
import Testing

/// Reading launchd's view of an agent, and moving its plist onto another binary.
@Suite struct LoginAgentTests {
    @Test func readsTheServicesOwnLinesOnly() {
        let output = """
            gui/501/dev.paddock.serve = {
            \tactive count = 1
            \tendpoints = {
            \t\tstate = active
            \t\tpid = 1
            \t}
            \tpath = /Users/zach/Library/LaunchAgents/dev.paddock.serve.plist
            \tstate = running
            \tprogram = /usr/local/bin/paddock
            \tpid = 83645
            \tlast exit code = (never exited)
            }
            """
        let parsed = LoginAgent.parse(print: output)
        #expect(parsed.state == "running")
        #expect(parsed.pid == 83645)
        #expect(parsed.lastExit == nil)
    }

    @Test func readsAnExitOrASignal() {
        let exited = LoginAgent.parse(print: "x = {\n\tstate = not running\n\tlast exit code = 1\n}\n")
        #expect(exited.state == "not running")
        #expect(exited.pid == nil)
        #expect(exited.lastExit == "1")
        let killed = LoginAgent.parse(print: "x = {\n\tstate = not running\n\tlast terminating signal = Killed: 9\n}\n")
        #expect(killed.lastExit == "Killed: 9")
    }

    @Test func movesOnlyTheProgram() throws {
        let plist: [String: Any] = [
            "Label": "dev.paddock.serve",
            "ProgramArguments": ["/old/paddock", "serve", "golden", "--control", "https://c:7443"],
            "EnvironmentVariables": ["PADDOCK_HOME": "/Volumes/Drive/paddock"],
            "RunAtLoad": true,
        ]
        let moved = try LoginAgent.moved(plist, to: "/Applications/Paddock.app/Contents/Helpers/paddock", bundleID: "io.example")
        #expect(moved["ProgramArguments"] as? [String]
            == ["/Applications/Paddock.app/Contents/Helpers/paddock", "serve", "golden", "--control", "https://c:7443"])
        #expect(moved["EnvironmentVariables"] as? [String: String] == ["PADDOCK_HOME": "/Volumes/Drive/paddock"])
        #expect(moved["RunAtLoad"] as? Bool == true)
        #expect(moved["AssociatedBundleIdentifiers"] as? [String] == ["io.example"])

        let program = try LoginAgent.moved(["Program": "/old/paddock-control"], to: "/new/paddock-control", bundleID: "io.example")
        #expect(program["Program"] as? String == "/new/paddock-control")
        #expect(throws: PaddockError.self) { try LoginAgent.moved(["Label": "x"], to: "/new", bundleID: "io.example") }
    }

    /// Join and Leave keep the plist's pool in step, and a join token never lands in it.
    @Test func setsOrDropsThePoolNeverAToken() throws {
        let plist: [String: Any] = [
            "Label": "dev.paddock.serve",
            "ProgramArguments": ["/p/paddock", "serve", "golden", "--control", "https://old:7443", "--join", "pj1.x", "--slots", "1"],
            "RunAtLoad": true,
        ]
        let joined = try LoginAgent.linking(plist, to: "https://new:7443")
        #expect(joined["ProgramArguments"] as? [String] == ["/p/paddock", "serve", "golden", "--slots", "1", "--control", "https://new:7443"])
        #expect(joined["RunAtLoad"] as? Bool == true)
        let left = try LoginAgent.linking(["ProgramArguments": ["/p/paddock", "serve", "golden", "--control=https://c:7443", "--join=pj1.x"]], to: nil)
        #expect(left["ProgramArguments"] as? [String] == ["/p/paddock", "serve", "golden"])
        #expect(throws: PaddockError.self) { try LoginAgent.linking(["Program": "/p/paddock"], to: nil) }

        let tmp = try TemporaryDirectory()
        let agent = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString)", helper: "paddock", folder: tmp.url)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: agent.plistURL)
        try agent.setControl(nil)
        let saved = try PropertyListSerialization.propertyList(from: Data(contentsOf: agent.plistURL), format: nil) as? [String: Any]
        #expect(saved?["ProgramArguments"] as? [String] == ["/p/paddock", "serve", "golden", "--slots", "1"])
    }

    /// Edit changes serve's images, --slots and --memory and keeps every other option.
    @Test func readsAndRewritesServesSetup() {
        let arguments = ["/p/paddock", "serve", "ubuntu", "windows", "--slots", "1", "--userspace",
                         "--control", "https://c:7443", "--memory=20", "--warm", "1"]
        let setup = LoginAgent.ServeSetup(arguments: arguments)
        #expect(setup == LoginAgent.ServeSetup(images: ["ubuntu", "windows"], slots: 1, memory: 20))
        var changed = setup
        changed.images = ["golden"]
        changed.slots = 2
        changed.memory = nil
        #expect(changed.arguments(program: "/app/paddock", keeping: arguments)
            == ["/app/paddock", "serve", "golden", "--userspace", "--control", "https://c:7443", "--warm", "1", "--slots", "2"])
        #expect(LoginAgent.ServeSetup(arguments: ["/p/paddock", "serve", "golden"]) == LoginAgent.ServeSetup(images: ["golden"], slots: nil, memory: nil))
    }

    /// Join and Leave change serve's plist only when it runs on the app's home, where the serve
    /// they talk to is.
    @Test func knowsWhichHomeItRunsOn() throws {
        let tmp = try TemporaryDirectory()
        let agent = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString)", helper: "paddock", folder: tmp.url)
        #expect(!agent.runs(on: PaddockHome(root: URL(fileURLWithPath: "/h"))))
        try agent.create(arguments: ["/app/paddock", "serve", "golden"], environment: ["PADDOCK_HOME": "/h/"], log: "/tmp/s.log", bundleID: "io.example")
        #expect(agent.runs(on: PaddockHome(root: URL(fileURLWithPath: "/h"))))
        #expect(!agent.runs(on: PaddockHome(root: URL(fileURLWithPath: "/x"))))

        let plain = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString)", helper: "paddock", folder: tmp.url)
        try PropertyListSerialization.data(fromPropertyList: ["ProgramArguments": ["/p/paddock", "serve"]], format: .xml, options: 0)
            .write(to: plain.plistURL)
        var environment = ProcessInfo.processInfo.environment
        environment["PADDOCK_HOME"] = nil
        #expect(plain.runs(on: PaddockHome.fromEnvironment(environment)))
    }

    /// Set Up writes the plist docs/hosts.md describes, and never over one that's there.
    @Test func createsAPlistOnce() throws {
        let tmp = try TemporaryDirectory()
        let agent = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString)", helper: "paddock", folder: tmp.url)
        try agent.create(arguments: ["/app/paddock", "serve", "golden"], environment: ["PADDOCK_HOME": "/h"], log: "/tmp/s.log", bundleID: "io.example")
        let status = agent.status()
        #expect(status.state == .unloaded)
        #expect(status.program == "/app/paddock")
        #expect(status.log == "/tmp/s.log")
        #expect(try agent.arguments() == ["/app/paddock", "serve", "golden"])
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: agent.plistURL), format: nil) as? [String: Any]
        #expect(plist?["EnvironmentVariables"] as? [String: String] == ["PADDOCK_HOME": "/h"])
        #expect((plist?["KeepAlive"] as? [String: Bool])?["SuccessfulExit"] == false)
        #expect(throws: PaddockError.self) {
            try agent.create(arguments: ["/x"], environment: [:], log: "/tmp/x.log", bundleID: "io.example")
        }
    }

    /// An agent launchd doesn't know is only rewritten, with nothing loaded.
    @Test func movesAnUnloadedAgentsPlist() throws {
        let tmp = try TemporaryDirectory()
        let agent = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString)", helper: "paddock", folder: tmp.url)
        #expect(agent.status().state == .notSetUp)
        let plist: [String: Any] = ["Label": agent.label, "ProgramArguments": ["/old/paddock", "serve"], "StandardOutPath": "/tmp/x.log"]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: agent.plistURL)

        try agent.move(to: URL(fileURLWithPath: "/new/paddock"), bundleID: "io.example")
        let status = agent.status()
        #expect(status.state == .unloaded)
        #expect(status.program == "/new/paddock")
        #expect(status.log == "/tmp/x.log")
    }

    /// Starts, restarts, moves and stops a throwaway agent running sleep, in this user's login
    /// session. It changes launchd's state, so it runs only with PADDOCK_LAUNCHD_TESTS=1.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["PADDOCK_LAUNCHD_TESTS"] == "1"))
    func drivesARealAgent() throws {
        let tmp = try TemporaryDirectory()
        let agent = LoginAgent(label: "dev.paddock.test-\(UUID().uuidString.prefix(8))", helper: "sleep", folder: tmp.url)
        // A script, since macOS kills a copy of a system binary such as sleep.
        let copy = tmp.url.appendingPathComponent("sleep")
        try Data("#!/bin/sh\nexec /bin/sleep \"$1\"\n".utf8).write(to: copy)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
        let plist: [String: Any] = [
            "Label": agent.label, "ProgramArguments": ["/bin/sleep", "600"], "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false], "StandardOutPath": tmp.url.appendingPathComponent("log").path,
        ]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: agent.plistURL)
        defer { try? agent.stop() }

        try agent.start()
        guard case let .running(first, since) = running(agent) else { Issue.record("not running after start"); return }
        #expect(since.map { abs($0.timeIntervalSinceNow) < 30 } == true)

        try agent.restart()
        guard case let .running(second, _) = running(agent) else { Issue.record("not running after restart"); return }
        #expect(second != first)

        try agent.move(to: copy, bundleID: "io.example")
        #expect(agent.status().program == copy.path)
        guard case .running = running(agent) else { Issue.record("not running after move"); return }

        try agent.stop()
        #expect(agent.status().state == .unloaded)
    }

    /// The agent's state once launchd has spawned it, or after 5 s.
    private func running(_ agent: LoginAgent) -> LoginAgent.State {
        let deadline = Date().addingTimeInterval(5)
        while true {
            let state = agent.status().state
            if case .running = state { return state }
            if Date() > deadline { return state }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}
