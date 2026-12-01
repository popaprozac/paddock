import ArgumentParser
import PaddockClient
import PaddockCommands
#if os(Windows)
import CRT  // Swift's overlay of ucrt, which declares stdout; ucrt's own is a macro
#elseif canImport(Glibc)
@preconcurrency import Glibc  // its stdout is a mutable global, which Swift 6 otherwise refuses
#elseif canImport(Musl)
import Musl
#endif

/// paddock on Linux and Windows: the commands that use a control plane's pool. Serving VMs, and
/// the commands that need a Mac's own serve, are the Mac's alone.
struct Paddock: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "paddock",
        abstract: "Use sandbox VMs from a pool of Macs: run commands and tasks in them, copy files, and read and drive their screens.",
        version: paddockVersion,
        subcommands: [Acquire.self, Exec.self, RunTask.self, Copy.self, Screenshot.self, AXTreeCommand.self, Click.self, TypeText.self, Key.self, Scroll.self, Release.self, Renew.self, Login.self, Logout.self, Hosts.self, Top.self]
    )
}

@main
enum Entry {
    static func main() async {
        // stdout line by line, so exec's output streams through a pipe. Windows's C runtime
        // buffers a line-buffered stream fully, so there it isn't buffered at all.
        #if os(Windows)
        setvbuf(stdout, nil, _IONBF, 0)
        #else
        setvbuf(stdout, nil, _IOLBF, 0)
        #endif
        await Paddock.main()
    }
}
