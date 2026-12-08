import AppKit
import Foundation
import PaddockCore

/// The paddock home the app uses. An app opened from the Finder gets no shell environment, so
/// PADDOCK_HOME from a shell profile never reaches it: the app keeps its own setting and sets
/// PADDOCK_HOME from it at launch, before anything reads it, for its own reads and for everything
/// it runs.
enum AppHome {
    enum Source {
        /// PADDOCK_HOME was set when the app started, as when it's run from a shell.
        case environment
        /// The folder chosen in the menu.
        case setting
        /// ~/.paddock.
        case standard
    }

    private static let key = "home"

    /// Where the home came from; the first read sets PADDOCK_HOME from the setting.
    static let source: Source = {
        let environment = ProcessInfo.processInfo.environment["PADDOCK_HOME"] ?? ""
        if !environment.isEmpty { return .environment }
        guard let chosen = UserDefaults.standard.string(forKey: key), !chosen.isEmpty else { return .standard }
        setenv("PADDOCK_HOME", chosen, 1)
        return .setting
    }()

    /// Call first thing at launch.
    static func apply() {
        _ = source
    }

    static var url: URL { PaddockHome.fromEnvironment().root }

    /// The home as a person reads it, with ~ for the home folder.
    static var display: String { (url.path as NSString).abbreviatingWithTildeInPath }

    /// A home that was chosen but isn't there, such as one on a drive that isn't connected.
    /// ~/.paddock missing only means paddock hasn't made it yet.
    static var isMissing: Bool {
        source != .standard && !FileManager.default.fileExists(atPath: url.path)
    }

    /// Asks for a folder, saves it and opens the app again on it: PADDOCK_HOME is read all over
    /// and only safely set before anything runs.
    @MainActor static func choose() {
        let panel = NSOpenPanel()
        panel.message = "Choose the folder paddock keeps its VMs and logins in, the one PADDOCK_HOME names."
        panel.prompt = "Use This Folder"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = url
        NSApplication.shared.activate()
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        let standard = PaddockHome.fromEnvironment(["HOME": NSHomeDirectory()]).root
        if chosen.standardizedFileURL.path == standard.standardizedFileURL.path {
            UserDefaults.standard.removeObject(forKey: key)
        } else {
            UserDefaults.standard.set(chosen.path, forKey: key)
        }
        // So the app opened next reads the new folder.
        UserDefaults.standard.synchronize()
        relaunch()
    }

    @MainActor private static func relaunch() {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) { _, error in
            if let error {
                FileHandle.standardError.write(Data("paddock-app: can't open again: \(error.localizedDescription)\n".utf8))
                return
            }
            DispatchQueue.main.async { NSApplication.shared.terminate(nil) }
        }
    }
}
