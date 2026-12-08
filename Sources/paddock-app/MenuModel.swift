import Foundation
import Observation
import PaddockCore

/// What the menu shows: this Mac's serve and, when this Mac is logged in to a control plane, its
/// pool. It reads every 2 s while the menu is open and nothing while it's closed.
@MainActor @Observable
final class MenuModel {
    enum Reading<Value> {
        case loading
        case ready(Value)
        case failed(String)
    }

    struct Pool {
        var source: String
        var macs: [MacStatus]
    }

    /// This Mac's serve, or why it can't be read.
    private(set) var thisMac: Reading<MacStatus> = .loading
    /// Whether this Mac's serve is running at all: its socket is there.
    private(set) var serving = true
    /// The pool, or nil when this Mac isn't logged in to a control plane.
    private(set) var pool: Reading<Pool>?
    /// The chosen paddock home isn't there, so there's nothing to read.
    private(set) var homeMissing = false

    @ObservationIgnored private let local = StatusWatcher(pool: nil)
    @ObservationIgnored private var poolWatcher: (identity: ControlIdentity, watcher: StatusWatcher)?
    @ObservationIgnored private var reading: Task<Void, Never>?

    /// Reads now, then every 2 s until `stop`.
    func start() {
        guard reading == nil else { return }
        reading = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    /// Stops reading and lets the pool link go.
    func stop() {
        reading?.cancel()
        reading = nil
        poolWatcher?.watcher.close()
        poolWatcher = nil
    }

    func refresh() async {
        homeMissing = AppHome.isMissing
        if homeMissing {
            poolWatcher?.watcher.close()
            poolWatcher = nil
            return
        }
        let home = PaddockHome.fromEnvironment()
        serving = FileManager.default.fileExists(atPath: home.socketURL.path)
        if serving {
            do {
                thisMac = .ready(try await local.fetch().macs[0])
            } catch {
                thisMac = .failed(Self.message(error))
            }
        }
        let identity: ControlIdentity?
        do {
            identity = try ControlIdentity.load(.client, from: ControlIdentity.folder(in: home, for: .client))
        } catch {
            pool = .failed(Self.message(error))
            return
        }
        guard let identity else {
            pool = nil
            poolWatcher?.watcher.close()
            poolWatcher = nil
            return
        }
        // Logged in again, maybe elsewhere: a new link for the new identity.
        if poolWatcher?.identity != identity {
            poolWatcher?.watcher.close()
            poolWatcher = (identity, StatusWatcher(pool: identity))
        }
        guard let watcher = poolWatcher?.watcher else { return }
        do {
            pool = .ready(Pool(source: watcher.source, macs: try await watcher.fetch().macs))
        } catch {
            pool = .failed(Self.message(error))
        }
    }

    private static func message(_ error: Error) -> String {
        (error as? PaddockError)?.message ?? error.localizedDescription
    }
}
