import AppKit
import PaddockCore
import SwiftUI

/// Paddock's menu bar app: the VMs you hold, this Mac's serve and its agents at login, and the pool.
/// With PADDOCK_APP_SNAPSHOT=<png> it instead reads once, draws the menu into that PNG and exits,
/// for checking it without clicking the menu bar.
@main
enum Main {
    static func main() {
        AppHome.apply()
        if let path = ProcessInfo.processInfo.environment["PADDOCK_APP_SNAPSHOT"], !path.isEmpty {
            Snapshot.write(to: URL(fileURLWithPath: path))
        }
        PaddockMenuApp.main()
    }
}

struct PaddockMenuApp: App {
    @State private var model = MenuModel()

    var body: some Scene {
        MenuBarExtra("Paddock", systemImage: "square.stack.3d.up") {
            MenuView(model: model)
        }
        .menuBarExtraStyle(.window)
    }
}

/// The menu drawn once into a PNG, at 2x, in an offscreen window so AppKit's own controls draw too.
@MainActor
enum Snapshot {
    static func write(to url: URL) -> Never {
        _ = NSApplication.shared
        Task { @MainActor in
            let model = MenuModel()
            await model.refresh()
            let view = NSHostingView(rootView: MenuView(model: model).background(Color(nsColor: .windowBackgroundColor)))
            view.frame.size = view.fittingSize
            let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.contentView = view
            view.layoutSubtreeIfNeeded()
            guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
                FileHandle.standardError.write(Data("paddock-app: can't draw the menu\n".utf8))
                exit(1)
            }
            view.cacheDisplay(in: view.bounds, to: bitmap)
            do {
                try bitmap.representation(using: .png, properties: [:])?.write(to: url)
            } catch {
                FileHandle.standardError.write(Data("paddock-app: can't write \(url.path): \(error.localizedDescription)\n".utf8))
                exit(1)
            }
            model.stop()
            exit(0)
        }
        // CFRunLoopRun(), as paddock's Entry does: dispatchMain() drains the main queue on a worker
        // thread, and AppKit draws on the main thread only.
        CFRunLoopRun()
        exit(0)
    }
}
