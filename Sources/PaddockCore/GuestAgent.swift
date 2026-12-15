import Darwin
import Foundation
import SystemConfiguration

/// The protocol between the host and paddock-guestd, the agent inside each macOS guest.
///
/// The agent listens only on vsock, so nothing on the VM network can reach it. Each
/// connection carries one request line of JSON and gets one or more answer lines back:
///
///     {"op":"health"}                       ->  {"version":"0.6.2"}
///     {"op":"run","command":"ls"}           ->  {"output":"..."} per line, then {"exit":0}
///     {"op":"run","command":"ls","as":"root"}  ->  the same, run as root
///     {"op":"put","name":"a","size":N} + N bytes  ->  {"exit":0}
///     {"op":"get","name":"a"}               ->  {"chunk":n} + n bytes, repeated, then {"exit":0}
///     {"op":"state"}                        ->  {"output":"network"} and {"output":"session-helper"}
///                                               when they hold, then {"exit":0}
///
/// `run` runs as the workload account unless it asks for root, which the host does only to build
/// an image; the agent answers only the host (see `onlyFromHost`), so nothing in the guest can ask.
/// `put` and `get` work on files in the workload account's `~/paddock` folder.
/// The host treats every answer as untrusted: the workload runs as admin and can replace the
/// agent.
public enum GuestAgent {
    /// The vsock port the agent listens on inside the guest.
    public static let port: UInt32 = 52525
    public static let version = "0.6.2"

    /// Output lines longer than this are split, so every answer line stays well under the
    /// 64 KB a reader accepts even after JSON escaping.
    static let outputChunk = 8 * 1024

    public struct Request: Codable, Equatable, Sendable {
        public var op: String  // "health", "run", "put", "get" or "state"
        public var command: String?
        public var name: String?
        public var size: Int64?
        /// For `run`: "root", or nil for the workload account.
        public var user: String?
        /// For `clock`, which only the Linux agent answers: the time to set, in nanoseconds since 1970.
        public var time: Int64?

        private enum CodingKeys: String, CodingKey {
            case op, command, name, size, time
            case user = "as"
        }

        public init(op: String, command: String? = nil, name: String? = nil, size: Int64? = nil, user: String? = nil,
                    time: Int64? = nil) {
            self.op = op
            self.command = command
            self.name = name
            self.size = size
            self.user = user
            self.time = time
        }

        var line: String {
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }

    public struct Response: Codable, Equatable, Sendable {
        public var version: String?
        public var output: String?
        public var chunk: Int?
        public var exit: Int32?
        public var error: String?

        public init(
            version: String? = nil, output: String? = nil, chunk: Int? = nil, exit: Int32? = nil, error: String? = nil
        ) {
            self.version = version
            self.output = output
            self.chunk = chunk
            self.exit = exit
            self.error = error
        }

        public var line: String {
            (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
        }
    }

    /// The account a workload runs as: the first one made in Setup Assistant.
    /// shortcut: assumes uid 501; the design's Assign step should name each session's user.
    public static func workloadUser() -> String? {
        getpwuid(501).map { String(cString: $0.pointee.pw_name) }
    }

    /// Answers one request on `responder`. `run`, `put` and `get` work on their own thread as
    /// `user`, through sudo, which needs the agent to run as root; with no user they run as the
    /// agent's own user, as the tests do. `files` is the folder `put` and `get` use.
    public static func handle(_ line: String, runAs user: String?, files: String, responder: Responder) {
        guard let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8)) else {
            return responder.finish(answer(line))
        }
        let work: @Sendable () -> Response
        switch request.op {
        case "run":
            guard let command = request.command else { return responder.finish(answer(line)) }
            let send: @Sendable ([String]) -> Void = { responder.send(lines: $0.map { Response(output: $0).line }) }
            switch request.user {
            case nil:
                work = { run(command, as: user, output: send) }
            case "root":
                // As the agent's own user, root under launchd, in a login shell as for the account.
                work = { run(command, shell: ["/bin/zsh", "-lc"], as: nil, output: send) }
            case let other?:
                return responder.finish(Response(error: "run as 'root' or as the workload account, not '\(other.prefix(64))'").line)
            }
        case "put":
            guard let name = request.name, isFileName(name), let size = request.size, (0...maxFileSize).contains(size) else {
                return responder.finish(Response(error: "put needs a plain file name and a size up to \(maxFileSize) bytes").line)
            }
            work = { put(name, size: size, into: files, as: user, from: responder) }
        case "get":
            guard let name = request.name, isFileName(name) else {
                return responder.finish(Response(error: "get needs a plain file name").line)
            }
            work = { get(name, from: files, as: user, to: responder) }
        case "state":
            work = {
                responder.send(lines: state().map { Response(output: $0).line })
                return Response(exit: 0)
            }
        default:
            return responder.finish(answer(line))
        }
        // Commands and file transfers can take a long time, so each gets its own thread.
        Thread.detachNewThread {
            responder.finish(work().line)
        }
    }

    /// The agent's one-line answer to a request that doesn't stream.
    public static func answer(_ line: String) -> String {
        let request = try? JSONDecoder().decode(Request.self, from: Data(line.utf8))
        let response = switch request?.op {
        case "health": Response(version: version)
        case "run": Response(error: "run needs a command")
        case let op?: Response(error: "unknown request '\(op.prefix(64))'")
        case nil: Response(error: "unreadable request")
        }
        return response.line
    }

    /// How long `run` waits, once the command has exited, for the end of its output. A program
    /// the command left running, as with `daemon &`, keeps the output open, so `run` answers
    /// without waiting for it.
    static let outputGrace: Duration = .seconds(1)

    /// Runs `command` with stdin closed, passes its combined stdout and stderr to `output` as
    /// lines, all those that arrive together at once, and returns its exit status, or an error if
    /// it couldn't start. Output still open `outputGrace` after the command exits is read and
    /// dropped until it closes, so a program left running doesn't die writing to a closed pipe.
    static func run(_ command: String, shell: [String]? = nil, as user: String?, output: ([String]) -> Void) -> Response {
        let pipe = Pipe()
        let process: Process
        do {
            process = try launch((shell ?? (user == nil ? ["/bin/zsh", "-c"] : ["/bin/zsh", "-lc"])) + [command], as: user) {
                $0.standardOutput = pipe
                $0.standardError = pipe
            }
        } catch {
            return Response(error: "can't start the command: \(error.localizedDescription)")
        }

        var pending: [UInt8] = []
        var lines: [String] = []
        func emit(_ bytes: ArraySlice<UInt8>) {
            lines.append(String(decoding: bytes, as: UTF8.self))
        }
        let reader = pipe.fileHandleForReading
        let fd = reader.fileDescriptor
        var block = [UInt8](repeating: 0, count: 64 * 1024)
        var deadline: ContinuousClock.Instant?
        while true {
            if deadline == nil, !process.isRunning {
                deadline = .now + outputGrace
            }
            if let deadline, .now >= deadline {
                Thread.detachNewThread {
                    var block = [UInt8](repeating: 0, count: 64 * 1024)
                    while read(fd, &block, block.count) > 0 {}
                    withExtendedLifetime(reader) {}  // keeps the pipe open until then
                }
                break
            }
            // While the command runs, wake every 100 ms to see whether it has exited.
            let wait = deadline.map { Int((($0 - .now) / .milliseconds(1)).rounded(.up)) } ?? 100
            var poller = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&poller, 1, Int32(max(wait, 0)))
            guard ready > 0 else {
                if ready < 0, errno != EINTR { break }
                continue
            }
            let count = read(fd, &block, block.count)
            guard count > 0 else {
                if count < 0, errno == EINTR { continue }
                break  // the end of the output
            }
            pending.append(contentsOf: block[..<count])
            while true {
                // A newline counts only within a chunk, so a long line that ends in one is split too.
                if let newline = pending.prefix(outputChunk + 1).firstIndex(of: UInt8(ascii: "\n")) {
                    emit(pending[..<newline])
                    pending.removeSubrange(...newline)
                } else if pending.count > outputChunk {
                    let cut = chunkEnd(pending)
                    emit(pending[..<cut])
                    pending.removeSubrange(..<cut)
                } else {
                    break
                }
            }
            output(lines)
            lines.removeAll(keepingCapacity: true)
        }
        if !pending.isEmpty {
            emit(pending[...])
            output(lines)
        }
        process.waitUntilExit()
        return Response(exit: process.terminationStatus)
    }

    /// Where to end a chunk of `bytes`, which are longer than `outputChunk`, so it doesn't split
    /// a UTF-8 character: before the character's first byte, at most three bytes back, since a
    /// character takes at most four.
    static func chunkEnd(_ bytes: [UInt8]) -> Int {
        var end = outputChunk
        while end > outputChunk - 3, bytes[end] & 0xC0 == 0x80 {
            end -= 1
        }
        return end
    }

    /// Copies the workload user's per-host preferences from the Mac the image was set up on to
    /// this one, and returns a line for each it copied. macOS keeps settings such as the screen
    /// saver's per host, under the hardware UUID, which every clone changes with its machine
    /// identifier, so a clone would otherwise start from macOS's defaults. Each setting comes from
    /// its newest file, and only where this Mac has none yet, so the agent, which starts before
    /// the user logs in, never overwrites one the clone has made. It runs as the user, with no
    /// shell startup files, so root never writes in the user's folder.
    public static func carryHostPreferences(for user: String) -> [String] {
        let script = #"""
            uuid=$(ioreg -rd1 -c IOPlatformExpertDevice | awk -F'"' '/IOPlatformUUID/{print $4}')
            [[ -n $uuid ]] && cd ~/Library/Preferences/ByHost 2>/dev/null || exit 0
            pattern='^(.+)\.([0-9A-F-]{36})\.plist$'
            for file in *.plist(Nom); do
              [[ $file =~ $pattern && ! -e $match[1].$uuid.plist ]] || continue
              cp -p $file $match[1].$uuid.plist && print "carried $match[1] from ${match[2]%%-*}"
            done
            """#
        var lines: [String] = []
        let result = run(script, shell: ["/bin/zsh", "-fc"], as: user) { lines += $0 }
        if let error = result.error { lines.append(error) }
        return lines
    }

    /// What the host waits for before handing the guest out: "network" once en0 has an IPv4
    /// address and the guest an IPv4 DNS server, and "session-helper" if paddock-session is
    /// installed. The agent checks itself, without sudo or a login shell, which take seconds
    /// each while the guest's user is logging in. Only IPv4 counts for DNS: a restored guest's
    /// IPv6 DNS server stays listed through the restore.
    static func state() -> [String] {
        var lines: [String] = []
        if hasIPv4Address(on: "en0") && hasIPv4DNSServer() {
            lines.append("network")
        }
        if FileManager.default.isExecutableFile(atPath: SessionHelper.installedPath) {
            lines.append("session-helper")
        }
        return lines
    }

    static func hasIPv4Address(on interface: String) -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        var current = first
        while let entry = current {
            if String(cString: entry.pointee.ifa_name) == interface, entry.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_INET) {
                return true
            }
            current = entry.pointee.ifa_next
        }
        return false
    }

    static func hasIPv4DNSServer() -> Bool {
        let dns = SCDynamicStoreCopyValue(nil, "State:/Network/Global/DNS" as CFString) as? [String: Any]
        let servers = dns?["ServerAddresses"] as? [String] ?? []
        return servers.contains { isIPv4Address($0) }
    }

    /// Whether `text` is a dotted IPv4 address.
    static func isIPv4Address(_ text: String) -> Bool {
        var address = in_addr()
        return inet_pton(AF_INET, text, &address) == 1
    }

    /// Starts `arguments` as `user` through sudo, in that account's home folder, or as this
    /// process when `user` is nil. Stdin is closed unless `configure` sets it.
    static func launch(_ arguments: [String], as user: String?, configure: (Process) -> Void) throws -> Process {
        let process = Process()
        if let user {
            guard let account = getpwnam(user) else { throw PaddockError("no user '\(user)' in the guest") }
            process.executableURL = URL(fileURLWithPath: "/usr/bin/sudo")
            process.arguments = ["-u", user, "-H"] + arguments
            process.currentDirectoryURL = URL(fileURLWithPath: String(cString: account.pointee.pw_dir))
        } else {
            process.executableURL = URL(fileURLWithPath: arguments[0])
            process.arguments = Array(arguments.dropFirst())
        }
        process.standardInput = FileHandle.nullDevice
        configure(process)
        try process.run()
        return process
    }

    /// Sends `request` over `fd`, a connection to the agent, and returns its answer. The answer
    /// comes from a guest that may be hostile, so it is size-limited and checked, not trusted.
    public static func ask(_ request: Request, over fd: Int32, timeout seconds: Int = 2) throws -> Response {
        UnixSocket.configure(fd, readTimeout: seconds)
        UnixSocket.writeLine(request.line, to: fd)
        guard let answer = UnixSocket.readLine(fd, limit: 4096) else {
            throw PaddockError("the guest agent didn't answer")
        }
        return try checked(answer)
    }

    /// Asks a Linux guest's agent over `fd` to set the guest's clock to `date`.
    public static func askToSetClock(to date: Date, over fd: Int32) throws {
        _ = try ask(Request(op: "clock", time: Int64(date.timeIntervalSince1970 * 1_000_000_000)), over: fd)
    }

    /// Asks the agent over `fd` to run `command`, passes each output line to `output` as it
    /// arrives and returns the command's exit status. Waits as long as the command runs.
    public static func askToRun(_ command: String, asRoot: Bool = false, over fd: Int32, output: (String) -> Void) throws -> Int32 {
        try askStreaming(Request(op: "run", command: command, user: asRoot ? "root" : nil), over: fd, output: output)
    }

    /// Sends `request` over `fd`, passes each `output` line of the answer to `output` and returns
    /// the `exit` status that ends it. Waits as long as the answer takes, or, with `timeout`, up
    /// to that many seconds for each line.
    public static func askStreaming(_ request: Request, over fd: Int32, timeout seconds: Int? = nil,
                                    output: (String) -> Void) throws -> Int32 {
        let line = request.line
        try UnixSocket.checkRequest(line)
        UnixSocket.configure(fd, readTimeout: seconds)
        UnixSocket.writeLine(line, to: fd)
        var reader = LineReader(fd: fd)
        while let answer = reader.readLine() {
            let response = try checked(answer)
            if let exit = response.exit {
                return exit
            }
            if let text = response.output {
                output(text)
            }
        }
        throw PaddockError("the guest agent stopped answering before it finished")
    }

    static func checked(_ answer: String) throws -> Response {
        guard let response = try? JSONDecoder().decode(Response.self, from: Data(answer.utf8)) else {
            throw PaddockError("unreadable answer from the guest agent")
        }
        if let error = response.error {
            throw PaddockError("the guest refused: \(error.prefix(200))")
        }
        return response
    }

    /// For LineServer: accepts a vsock connection only from the host, and logs any other as
    /// refused. A process in the guest can reach the guest's own vsock listeners through the
    /// guest's own CID, as vsock loopback; the guest's kernel sets the peer's CID, so only the
    /// host's connections come from VMADDR_CID_HOST.
    public static func onlyFromHost(_ name: String) -> @Sendable (sockaddr_storage) -> Bool {
        { peer in
            let cid = vsockCID(of: peer)
            guard cid != UInt32(VMADDR_CID_HOST) else { return true }
            print("\(name): refused a connection from \(cid.map { "vsock CID \($0)" } ?? "a non-vsock address")")
            return false
        }
    }

    /// The CID of a vsock peer address, or nil for another kind of address.
    static func vsockCID(of peer: sockaddr_storage) -> UInt32? {
        guard peer.ss_family == sa_family_t(AF_VSOCK) else { return nil }
        return withUnsafePointer(to: peer) {
            $0.withMemoryRebound(to: sockaddr_vm.self, capacity: 1) { $0.pointee.svm_cid }
        }
    }

    /// Opens a vsock socket listening on `port` for the host. Works only inside a VM: a macOS
    /// host has no vsock transport and reaches guests through Virtualization.framework instead.
    public static func listen(port: UInt32) throws -> Int32 {
        let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard fd >= 0 else { throw UnixSocket.error("create a vsock socket") }
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_port = port
        address.svm_cid = VMADDR_CID_ANY
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        guard bound == 0, Darwin.listen(fd, 16) == 0 else {
            let error = UnixSocket.error("listen on vsock port \(port)")
            close(fd)
            throw error
        }
        return fd
    }
}
