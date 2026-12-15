import Darwin
import Dispatch
import Foundation
import Testing
@testable import PaddockCore

@Suite struct GuestFilesTests {
    let tmp: TemporaryDirectory
    let files: URL
    let server: LineServer
    let path: String

    /// An agent on a Unix socket, storing files in a temporary folder.
    init() throws {
        tmp = try TemporaryDirectory()
        files = tmp.url.appendingPathComponent("paddock")
        path = "/tmp/paddock-test-\(UUID().uuidString.prefix(8)).sock"
        let folder = files.path
        server = try LineServer(path: path, queue: DispatchQueue(label: "guest-files-tests")) { line, responder in
            GuestAgent.handle(line, runAs: nil, files: folder, responder: responder)
        }
    }

    func connection() throws -> Int32 {
        try UnixSocket.connect(path)
    }

    func put(_ data: Data, as name: String) throws {
        let source = tmp.url.appendingPathComponent("source-\(UUID().uuidString)")
        try data.write(to: source)
        let fd = try connection()
        defer { close(fd) }
        try GuestAgent.askToPut(source, as: name, over: fd)
    }

    @Test func putThenGetRoundTrips() throws {
        let original = Data((0..<3_000_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        try put(original, as: "in.bundle")
        let stored = try FileManager.default.attributesOfItem(atPath: files.appendingPathComponent("in.bundle").path)
        #expect((stored[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let back = tmp.url.appendingPathComponent("back")
        let fd = try connection()
        defer { close(fd) }
        #expect(try GuestAgent.askToGet("in.bundle", to: back, over: fd) == 3_000_000)
        #expect(try Data(contentsOf: back) == original)
        server.stop()
    }

    @Test(arguments: ["../escape", ".hidden", "a/b", ""])
    func refusesNamesOutsideTheFolder(_ name: String) throws {
        #expect(throws: PaddockError.self) { try put(Data("x".utf8), as: name) }
        #expect(!FileManager.default.fileExists(atPath: tmp.url.appendingPathComponent("escape").path))
        server.stop()
    }

    /// A combining mark after a "/" or a leading "." makes one Character of the two, which a
    /// Character check misses.
    @Test func fileNamesAreCheckedByteByByte() {
        #expect(!GuestAgent.isFileName("a/\u{301}b"))
        #expect(!GuestAgent.isFileName(".\u{301}x"))
        #expect(GuestAgent.isFileName("caf\u{E9}.txt"))
        server.stop()
    }

    /// A host that hangs up partway stops the agent's get, which stops reading the file and says
    /// so, rather than reading the rest of it into a closed connection.
    @Test func getStopsWhenTheHostHangsUp() throws {
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        try Data(count: 8 << 20).write(to: files.appendingPathComponent("big"))
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let (host, guest) = (fds[0], fds[1])
        UnixSocket.configure(guest, readTimeout: nil)  // as LineServer does for real connections
        Thread.detachNewThread {
            _ = UnixSocket.readLine(host)  // the first chunk's header, then hang up
            close(host)
        }
        let response = GuestAgent.get("big", from: files.path, as: nil, to: Responder(fd: guest))
        #expect(response.error?.contains("stopped reading 'big'") == true, "\(response)")
        server.stop()
    }

    /// The store stops at once, here because a folder has the name, and the agent's next write
    /// meets a closed pipe: the agent must live through it and say the file wasn't stored.
    @Test func putThatCantBeStoredFailsWithoutKillingTheAgent() throws {
        try FileManager.default.createDirectory(at: files.appendingPathComponent("in.bundle"), withIntermediateDirectories: true)
        let error = #expect(throws: PaddockError.self) { try put(Data(count: 3_000_000), as: "in.bundle") }
        #expect(error?.message.contains("can't store 'in.bundle'") == true, "\(error?.message ?? "")")
        server.stop()
    }

    @Test func getOfAMissingFileFails() throws {
        let back = tmp.url.appendingPathComponent("back")
        let fd = try connection()
        defer { close(fd) }
        #expect(throws: PaddockError.self) { try GuestAgent.askToGet("nothing-here", to: back, over: fd) }
        #expect(!FileManager.default.fileExists(atPath: back.path))
        server.stop()
    }

    @Test func getStopsAtTheLimitAndRemovesThePartFile() throws {
        try put(Data(count: 1000), as: "big")
        let back = tmp.url.appendingPathComponent("back")
        let fd = try connection()
        defer { close(fd) }
        #expect(throws: PaddockError.self) { try GuestAgent.askToGet("big", to: back, over: fd, limit: 100) }
        #expect(!FileManager.default.fileExists(atPath: back.path))
        server.stop()
    }

    /// The host's side of get against an agent that lies, as a workload that replaced it could:
    /// each answer throws for the reason given and leaves no part of the file behind.
    @Test(arguments: [
        (#"{"chunk":0}\#n"#, "unexpected answer"),
        (#"{"chunk":\#(GuestAgent.fileChunk + 1)}\#n"#, "unexpected answer"),
        (#"{"chunk":3}\#nabc{"chunk":10}\#nab"#, "stopped before"),  // fewer bytes than it said
        (#"{"chunk":3}\#nabcnot json\#n"#, "unreadable answer"),
    ])
    func getRefusesAnAgentThatLies(_ answer: String, _ reason: String) throws {
        var fds: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        let (host, guest) = (fds[0], fds[1])
        UnixSocket.configure(guest, readTimeout: nil)  // as LineServer does for real connections
        defer { close(host) }
        Thread.detachNewThread {
            _ = UnixSocket.readLine(guest)
            _ = UnixSocket.writeAll(Data(answer.utf8), to: guest)
            close(guest)
        }
        let back = tmp.url.appendingPathComponent("back")
        let error = #expect(throws: PaddockError.self) { try GuestAgent.askToGet("a", to: back, over: host) }
        #expect(error?.message.contains(reason) == true, "\(error?.message ?? "")")
        #expect(!FileManager.default.fileExists(atPath: back.path))
        server.stop()
    }
}
