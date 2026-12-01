import ArgumentParser
import Foundation
import PaddockClient
#if os(Windows)
import WinSDK
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#else
import Darwin
#endif

public struct Top: AsyncParsableCommand {
    public init() {}

    public static let configuration = CommandConfiguration(
        abstract: "Watch the pool's Macs, or this Mac's: CPU, memory and disk, and each slot's VM and what it uses.",
        discussion: """
            On a Mac logged in to a control plane, shows every Mac in its pool and who holds each \
            VM; with --local, or with no login, this Mac's serve. Redraws every 2 s until Ctrl-C. \
            Every number is measured on the Macs, never asked of a guest: a VM's CPU and memory are \
            those of its Virtualization.framework process. With --json, or when the output isn't a \
            terminal, prints one snapshot and exits.
            """)

    @OptionGroup var target: Target

    @Flag(help: "Print one snapshot as JSON and exit.")
    var json = false

    @MainActor
    public func run() async throws {
        let watcher = StatusWatcher(pool: try PoolRoute.identity(local: target.local))
        let live = !json && Self.isTerminal()
        guard live else {
            let snapshot = try await watcher.fetch()
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                print(String(decoding: try encoder.encode(snapshot.macs), as: UTF8.self))
            } else {
                let lines = TopView.lines(of: snapshot.macs, from: watcher.source, waiting: snapshot.waiting, width: 1000)
                print(lines.joined(separator: "\n"))
            }
            return
        }
        #if os(Windows)
        // Windows's console draws escape codes only when asked to.
        let console = GetStdHandle(STD_OUTPUT_HANDLE)
        var mode: DWORD = 0
        if GetConsoleMode(console, &mode).boolValue {
            _ = SetConsoleMode(console, mode | DWORD(ENABLE_VIRTUAL_TERMINAL_PROCESSING))
        }
        #endif
        // The alternate screen, as top and htop use, so Ctrl-C leaves the terminal as it was.
        Self.draw("\u{1B}[?1049h\u{1B}[?25l")
        // C's signal, which Windows's C runtime runs on Ctrl-C too. The handler only writes a
        // constant and exits, which is safe in a signal handler.
        signal(SIGINT) { _ in
            let restore: StaticString = "\u{1B}[?25h\u{1B}[?1049l"
            #if os(Windows)
            _ = _write(1, restore.utf8Start, UInt32(restore.utf8CodeUnitCount))
            #else
            _ = write(1, restore.utf8Start, restore.utf8CodeUnitCount)
            #endif
            _exit(0)
        }
        while true {
            let lines: [String]
            do {
                let snapshot = try await watcher.fetch()
                lines = TopView.lines(of: snapshot.macs, from: watcher.source, waiting: snapshot.waiting, width: Self.width())
            } catch {
                // serve or the control plane may be restarting: keep watching and say why.
                lines = ["paddock top · \(watcher.source)", "", (error as? PaddockError)?.message ?? "\(error)"]
            }
            Self.draw("\u{1B}[H\u{1B}[2J" + lines.joined(separator: "\n"))
            try await Task.sleep(for: .seconds(2))
        }
    }

    private static func isTerminal() -> Bool {
        #if os(Windows)
        _isatty(1) != 0
        #else
        isatty(1) == 1
        #endif
    }

    private static func width() -> Int {
        #if os(Windows)
        var info = CONSOLE_SCREEN_BUFFER_INFO()
        guard GetConsoleScreenBufferInfo(GetStdHandle(STD_OUTPUT_HANDLE), &info).boolValue else { return 120 }
        return Int(info.srWindow.Right - info.srWindow.Left) + 1
        #else
        var size = winsize()
        return ioctl(1, numericCast(TIOCGWINSZ), &size) == 0 && size.ws_col > 0 ? Int(size.ws_col) : 120
        #endif
    }

    private static func draw(_ text: String) {
        FileHandle.standardOutput.write(Data(text.utf8))
    }
}
