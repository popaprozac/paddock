import Foundation
import PaddockCore

/// The paddock CLI this app carries in Contents/Helpers. The menu's acquire, view, release and
/// logout run it, so they wait, stop and fail just as the CLI does.
enum Helper {
    static var url: URL { Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/paddock") }

    struct Result: Sendable {
        var status: Int32
        var output: String
        var errors: String

        /// What went wrong, in the CLI's words without its "Error: ".
        var failure: String {
            let text = errors.trimmingCharacters(in: .whitespacesAndNewlines)
            let last = text.split(separator: "\n").last.map(String.init) ?? "paddock exited \(status)"
            return last.hasPrefix("Error: ") ? String(last.dropFirst("Error: ".count)) : last
        }
    }

    /// Runs paddock until it exits, on a thread of its own, since a view runs as long as its
    /// window is open. `started` gets the process, to stop it; `onLine` each line of its stderr
    /// as it comes, such as the pool's notes while an acquire waits.
    static func run(_ arguments: [String], started: @escaping @Sendable (Process) -> Void = { _ in },
                    onLine: @escaping @Sendable (String) -> Void = { _ in }) async throws -> Result {
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw PaddockError("there's no paddock in this app's Contents/Helpers; build it with scripts/build.sh")
        }
        let process = Process()
        process.executableURL = url
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        try process.run()
        started(process)
        return await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let lines = Lines(onLine: onLine)
                let reader = Thread { lines.read(errors.fileHandleForReading) }
                reader.start()
                let out = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                process.waitUntilExit()
                lines.done.wait()
                continuation.resume(returning: Result(status: process.terminationStatus, output: out, errors: lines.text))
            }
        }
    }

    /// stderr, line by line, kept whole for the error at the end.
    private final class Lines: @unchecked Sendable {
        let onLine: @Sendable (String) -> Void
        let done = DispatchSemaphore(value: 0)
        private(set) var text = ""

        init(onLine: @escaping @Sendable (String) -> Void) {
            self.onLine = onLine
        }

        func read(_ handle: FileHandle) {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: UInt8(ascii: "\n")) {
                    let line = String(decoding: buffer[buffer.startIndex..<end], as: UTF8.self)
                    buffer.removeSubrange(buffer.startIndex...end)
                    text += line + "\n"
                    onLine(line)
                }
            }
            if !buffer.isEmpty {
                let line = String(decoding: buffer, as: UTF8.self)
                text += line
                onLine(line)
            }
            done.signal()
        }
    }
}
