#if canImport(Darwin)
import Darwin
import Foundation

/// Sends a line to a server on a Unix socket, such as this Mac's serve, and reads its answer.
/// It, LineReader and UnixSocket, which PaddockCore's servers use too, are Darwin's alone: serve
/// runs only on macOS.
public enum LineClient {
    /// Sends `line` to the server at `path` and waits, without a time limit, for the first line
    /// of its answer.
    public static func send(_ line: String, to path: String) throws -> String {
        var answer: String?
        try stream(line, to: path) { line in
            answer = line
            return false
        }
        guard let answer else {
            throw PaddockError("the server at \(path) closed the connection without answering")
        }
        return answer
    }

    /// Sends `line` and passes each line of the answer to `onLine` until the server closes the
    /// connection or `onLine` returns false.
    public static func stream(_ line: String, to path: String, onLine: (String) throws -> Bool) throws {
        try UnixSocket.checkRequest(line)
        let fd = try UnixSocket.connect(path)
        defer { close(fd) }
        UnixSocket.writeLine(line, to: fd)
        var reader = LineReader(fd: fd)
        while let answer = reader.readLine(), try onLine(answer) {}
    }
}

/// Reads lines from a socket in blocks of up to 64 KB instead of a system call per byte, for
/// answers of many lines.
package struct LineReader {
    package let fd: Int32
    private var buffer: [UInt8] = []
    private var start = 0  // where the unread part of `buffer` begins

    package init(fd: Int32) {
        self.fd = fd
    }

    /// The next line without its newline, or nil at the end of the stream, on a read timeout or
    /// error, or when a line runs past `limit` bytes.
    package mutating func readLine(limit: Int = 64 * 1024) -> String? {
        var searched = start
        while true {
            if let newline = buffer[searched...].firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: buffer[start..<newline], as: UTF8.self)
                start = newline + 1
                if start == buffer.count {
                    buffer.removeAll(keepingCapacity: true)
                    start = 0
                }
                return line
            }
            guard buffer.count - start < limit else { return nil }
            searched = buffer.count
            if start > 0 {
                buffer.removeSubrange(..<start)
                searched -= start
                start = 0
            }
            var block = [UInt8](repeating: 0, count: 64 * 1024)
            let count = Darwin.read(fd, &block, block.count)
            guard count > 0 else { return nil }
            buffer.append(contentsOf: block[..<count])
        }
    }
}

package enum UnixSocket {
    package static func address(_ path: String) throws -> sockaddr_un {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard bytes.count < capacity else {
            throw PaddockError("socket path is \(bytes.count) bytes, over the limit of \(capacity - 1): \(path)")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return address
    }

    package static func connect(_ path: String) throws -> Int32 {
        var address = try address(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw error("create a socket") }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connected == 0 else {
            close(fd)
            throw PaddockError("nothing is listening at \(path); start 'paddock serve' first")
        }
        configure(fd, readTimeout: nil)
        return fd
    }

    package static func isListening(_ path: String) -> Bool {
        guard let fd = try? connect(path) else { return false }
        close(fd)
        return true
    }

    /// Stops a closed peer from killing the process with SIGPIPE, and bounds how long a read
    /// waits.
    package static func configure(_ fd: Int32, readTimeout seconds: Int?) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        if let seconds {
            var timeout = timeval(tv_sec: seconds, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    /// Reads up to a newline. Nil if the peer closes first, the read times out or the line
    /// runs past `limit` bytes.
    package static func readLine(_ fd: Int32, limit: Int = 64 * 1024) -> String? {
        var line: [UInt8] = []
        var byte: UInt8 = 0
        while line.count < limit {
            guard Darwin.read(fd, &byte, 1) == 1 else { return nil }
            if byte == UInt8(ascii: "\n") {
                return String(decoding: line, as: UTF8.self)
            }
            line.append(byte)
        }
        return nil
    }

    /// Throws for a request line too long to be read. `readLine` above, which serve and the macOS
    /// agent read requests with, and the Linux and Windows agents all stop at 64 KB and close the
    /// connection without answering.
    package static func checkRequest(_ line: String) throws {
        let size = line.utf8.count
        guard size >= 64 * 1024 else { return }
        throw PaddockError(
            "this request is \(size.formatted()) bytes, over the \((64 * 1024 - 1).formatted()) paddock serve and the guest agents read; "
                + "put a long command in a script, copy it in with paddock cp and run the script")
    }

    package static func writeLine(_ line: String, to fd: Int32) {
        _ = writeAll(Data((line + "\n").utf8), to: fd)
    }

    /// Writes all of `data`; false if the peer went away first.
    package static func writeAll(_ data: Data, to fd: Int32) -> Bool {
        data.withUnsafeBytes { buffer in
            var sent = 0
            while sent < buffer.count {
                let count = write(fd, buffer.baseAddress! + sent, buffer.count - sent)
                guard count > 0 else { return false }
                sent += count
            }
            return true
        }
    }

    /// Reads whatever has arrived, up to `count` bytes. Nil at end of stream or on a timeout.
    package static func read(upTo count: Int, from fd: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: count)
        let received = Darwin.read(fd, &buffer, count)
        return received > 0 ? Data(buffer[..<received]) : nil
    }

    /// Reads exactly `count` bytes. Nil if the stream ends or times out first.
    package static func readExactly(_ count: Int, from fd: Int32) -> Data? {
        var data = Data(capacity: count)
        while data.count < count {
            guard let chunk = read(upTo: count - data.count, from: fd) else { return nil }
            data.append(chunk)
        }
        return data
    }

    package static func error(_ action: String) -> PaddockError {
        PaddockError("can't \(action): \(String(cString: strerror(errno)))")
    }
}
#endif
