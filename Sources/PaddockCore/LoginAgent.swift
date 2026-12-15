import Darwin
import Foundation

/// serve or the control plane as one of this user's LaunchAgents, the plist that docs/hosts.md
/// and docs/control-plane.md describe: launchd starts it at each login and again if it fails. The
/// menu bar app starts, stops and restarts it with launchctl, and moves it onto its own binaries.
public struct LoginAgent: Sendable {
    public let label: String
    /// Its binary's name in Paddock.app's Contents/Helpers.
    public let helper: String

    public static let serve = LoginAgent(label: "dev.paddock.serve", helper: "paddock")
    public static let control = LoginAgent(label: "dev.paddock.control", helper: "paddock-control")

    public init(label: String, helper: String, folder: URL? = nil) {
        self.label = label
        self.helper = helper
        self.folder = folder ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    }

    private let folder: URL

    public var plistURL: URL { folder.appendingPathComponent("\(label).plist") }

    private var target: String { "gui/\(getuid())/\(label)" }

    public enum State: Equatable, Sendable {
        /// No plist: launchd doesn't start it at login.
        case notSetUp
        /// A plist, but not loaded: stopped until it's started or the user logs in again.
        case unloaded
        case running(pid: Int32, since: Date?)
        /// Loaded but not running, as after a clean exit, with launchd's state and last exit.
        case stopped(String)
    }

    public struct Status: Sendable {
        public var state: State
        /// The binary the plist runs.
        public var program: String?
        /// Where its output goes.
        public var log: String?
    }

    public func status() -> Status {
        guard let plist = try? read() else { return Status(state: .notSetUp) }
        let program = Self.program(of: plist)
        let log = plist["StandardOutPath"] as? String
        let (code, output) = Self.launchctl(["print", target])
        guard code == 0 else { return Status(state: .unloaded, program: program, log: log) }
        let parsed = Self.parse(print: output)
        if let pid = parsed.pid, parsed.state == "running" {
            return Status(state: .running(pid: pid, since: Self.started(pid)), program: program, log: log)
        }
        let exit = parsed.lastExit.map { ", last exit \($0)" } ?? ""
        return Status(state: .stopped((parsed.state ?? "not running") + exit), program: program, log: log)
    }

    /// Loads it, or, loaded already, starts it.
    public func start() throws {
        let (code, _) = Self.launchctl(["print", target])
        if code == 0 {
            try Self.check(["kickstart", target], "start \(label)")
        } else {
            try Self.check(["bootstrap", "gui/\(getuid())", plistURL.path], "load \(label)")
        }
    }

    /// Unloads it and waits until launchd has let it go: stopped until it's started again or the
    /// user logs in again. serve deletes its slots' VMs as it stops.
    public func stop() throws {
        try Self.check(["bootout", target], "stop \(label)")
        let deadline = Date().addingTimeInterval(60)
        while Self.launchctl(["print", target]).code == 0 {
            guard Date() < deadline else { throw PaddockError("\(label) is still stopping after 60 s") }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// Stops it and starts it again, on the binary that's at its path now.
    public func restart() throws {
        try Self.check(["kickstart", "-k", target], "restart \(label)")
    }

    /// Points its plist at `program`, changing nothing else, and reloads it if it's loaded.
    public func move(to program: URL, bundleID: String) throws {
        let moved = try Self.moved(try read(), to: program.path, bundleID: bundleID)
        let data = try PropertyListSerialization.data(fromPropertyList: moved, format: .xml, options: 0)
        let loaded = Self.launchctl(["print", target]).code == 0
        if loaded { try stop() }
        try data.write(to: plistURL, options: .atomic)
        if loaded { try start() }
    }

    /// Writes a new plist as docs/hosts.md describes, running `arguments` with `environment`,
    /// output to `log` and the app named in Login Items, without loading it. Fails if one is there.
    public func create(arguments: [String], environment: [String: String], log: String, bundleID: String) throws {
        guard !FileManager.default.fileExists(atPath: plistURL.path) else {
            throw PaddockError("\(plistURL.path) is there already")
        }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": arguments,
            "EnvironmentVariables": environment,
            "LimitLoadToSessionType": "Aqua",
            "RunAtLoad": true,
            "KeepAlive": ["SuccessfulExit": false],
            "StandardOutPath": log,
            "StandardErrorPath": log,
            "AssociatedBundleIdentifiers": [bundleID],
        ]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL, options: .atomic)
    }

    /// The arguments the plist runs, its program first.
    public func arguments() throws -> [String] {
        guard let arguments = try read()["ProgramArguments"] as? [String] else {
            throw PaddockError("\(plistURL.path) has no arguments")
        }
        return arguments
    }

    /// Runs `arguments` from its next start, changing nothing else in the plist.
    public func setArguments(_ arguments: [String]) throws {
        var plist = try read()
        plist["ProgramArguments"] = arguments
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: plistURL, options: .atomic)
    }

    /// What serve's arguments ask for that Set Up and Edit change: its images, and --slots and
    /// --memory when given. Everything else in them stays as it is.
    public struct ServeSetup: Equatable, Sendable {
        public var images: [String]
        public var slots: Int?
        public var memory: Int?

        public init(images: [String], slots: Int?, memory: Int?) {
            self.images = images
            self.slots = slots
            self.memory = memory
        }

        /// serve's options that take a value, so the word after one isn't an image.
        private static let valued: Set = ["--slots", "--warm", "--memory", "--control", "--join"]

        /// Reads `arguments`, the program, then serve, its images and its options.
        public init(arguments: [String]) {
            self.init(images: [], slots: nil, memory: nil)
            var words = arguments.drop { $0 != "serve" }.dropFirst().makeIterator()
            while let word = words.next() {
                let (flag, inline) = Self.split(word)
                guard flag.hasPrefix("--") else {
                    images.append(word)
                    continue
                }
                let value = Self.valued.contains(flag) ? inline ?? words.next() : nil
                if flag == "--slots" { slots = value.flatMap { Int($0) } }
                if flag == "--memory" { memory = value.flatMap { Int($0) } }
            }
        }

        /// `arguments` with these images, --slots and --memory in place of theirs, run by `program`.
        public func arguments(program: String, keeping arguments: [String]) -> [String] {
            var kept: [String] = []
            var words = arguments.drop { $0 != "serve" }.dropFirst().makeIterator()
            while let word = words.next() {
                let (flag, inline) = Self.split(word)
                guard flag.hasPrefix("--") else { continue }  // an image
                let value = Self.valued.contains(flag) && inline == nil ? words.next() : nil
                if flag == "--slots" || flag == "--memory" { continue }
                kept.append(word)
                if let value { kept.append(value) }
            }
            return [program, "serve"] + images + kept
                + (slots.map { ["--slots", String($0)] } ?? []) + (memory.map { ["--memory", String($0)] } ?? [])
        }

        private static func split(_ word: String) -> (flag: String, value: String?) {
            guard word.hasPrefix("--"), let equals = word.firstIndex(of: "=") else { return (word, nil) }
            return (String(word[..<equals]), String(word[word.index(after: equals)...]))
        }
    }

    /// Whether the plist runs its program on `home`: the PADDOCK_HOME it sets, else the default
    /// home. The app's serve and the plist's are the same serve only then.
    public func runs(on home: PaddockHome) -> Bool {
        guard let plist = try? read() else { return false }
        var environment = ProcessInfo.processInfo.environment
        environment["PADDOCK_HOME"] = (plist["EnvironmentVariables"] as? [String: String])?["PADDOCK_HOME"]
        return PaddockHome.fromEnvironment(environment).root.standardizedFileURL.path == home.root.standardizedFileURL.path
    }

    /// Makes serve's plist link to the pool at `url` from its next start, or to none, leaving the
    /// running serve as it is: Join and Leave change that one, and this keeps the next login in
    /// step. It never writes a join token, since serve links again with the identity it saved.
    public func setControl(_ url: String?) throws {
        let linked = try Self.linking(try read(), to: url)
        let data = try PropertyListSerialization.data(fromPropertyList: linked, format: .xml, options: 0)
        try data.write(to: plistURL, options: .atomic)
    }

    private func read() throws -> [String: Any] {
        let data = try Data(contentsOf: plistURL)
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw PaddockError("\(plistURL.path) isn't a launchd property list")
        }
        return plist
    }

    static func program(of plist: [String: Any]) -> String? {
        plist["Program"] as? String ?? (plist["ProgramArguments"] as? [String])?.first
    }

    /// `plist` running `program` in place of its binary, with the app named as the program's owner
    /// in Login Items; its arguments, home, logs and the rest stay as they are.
    static func moved(_ plist: [String: Any], to program: String, bundleID: String) throws -> [String: Any] {
        var plist = plist
        if plist["Program"] != nil {
            plist["Program"] = program
        } else if var arguments = plist["ProgramArguments"] as? [String], !arguments.isEmpty {
            arguments[0] = program
            plist["ProgramArguments"] = arguments
        } else {
            throw PaddockError("the plist names no program to run")
        }
        plist["AssociatedBundleIdentifiers"] = [bundleID]
        return plist
    }

    /// `plist` with `--control url` last in its arguments, or none, and no `--join` token.
    static func linking(_ plist: [String: Any], to url: String?) throws -> [String: Any] {
        guard let arguments = plist["ProgramArguments"] as? [String], !arguments.isEmpty else {
            throw PaddockError("the plist has no arguments to change")
        }
        var kept: [String] = []
        var index = 0
        while index < arguments.count {
            let word = arguments[index]
            if word == "--control" || word == "--join" {
                index += 2
                continue
            }
            if !word.hasPrefix("--control="), !word.hasPrefix("--join=") { kept.append(word) }
            index += 1
        }
        if let url { kept += ["--control", url] }
        var plist = plist
        plist["ProgramArguments"] = kept
        return plist
    }

    /// The service's own lines in `launchctl print`'s output, indented by one tab; deeper lines
    /// belong to its sockets and the like. The output is launchd's, not an API, so anything
    /// missing is nil.
    static func parse(print output: String) -> (state: String?, pid: Int32?, lastExit: String?) {
        var fields: [String: String] = [:]
        for line in output.split(separator: "\n") where line.hasPrefix("\t") && !line.hasPrefix("\t\t") {
            let parts = line.dropFirst().split(separator: "=", maxSplits: 1)
            guard parts.count == 2 else { continue }
            let key = parts[0].trimmingCharacters(in: .whitespaces)
            fields[key] = fields[key] ?? parts[1].trimmingCharacters(in: .whitespaces)
        }
        let exit = fields["last exit code"].flatMap { $0.hasPrefix("(") ? nil : $0 }
        return (fields["state"], fields["pid"].flatMap { Int32($0) }, exit ?? fields["last terminating signal"])
    }

    private static func started(_ pid: Int32) -> Date? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let start = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000)
    }

    private static func check(_ arguments: [String], _ what: String) throws {
        let (code, output) = launchctl(arguments)
        guard code == 0 else {
            let reason = output.trimmingCharacters(in: .whitespacesAndNewlines)
            throw PaddockError("can't \(what): launchctl \(arguments[0]) exited \(code)" + (reason.isEmpty ? "" : ": \(reason.prefix(300))"))
        }
    }

    private static func launchctl(_ arguments: [String]) -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do { try process.run() } catch { return (-1, error.localizedDescription) }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output)
    }
}
