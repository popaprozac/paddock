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

    /// serve and the control plane as LaunchAgents, each that has a plist.
    struct Agent: Identifiable {
        let agent: LoginAgent
        let name: String
        var status: LoginAgent.Status
        /// It runs this app's own binary, through links or not.
        var runsThisApp: Bool
        /// The binary at its path is newer than the process running: a restart runs the new build.
        var newerBuild: Bool
        /// It runs on this app's paddock home, so its serve is the one this app shows.
        var onThisHome: Bool
        var id: String { agent.label }
    }

    /// The VMs this Mac's user holds: this login's in the pool, then this Mac's own.
    var held: [HeldVM] {
        guard !homeMissing else { return [] }
        let here: MacStatus? = if serving, case let .ready(mac) = thisMac { mac } else { nil }
        let macs: [MacStatus]? = if case let .ready(pool) = pool { pool.macs } else { nil }
        return HeldVM.list(pool: macs, thisMac: here)
    }
    /// What New VM offers: the pool's images when logged in, else this Mac's, as the CLI picks;
    /// nil while there's nothing to read them from.
    var images: [ImageSlots]? {
        switch pool {
        case nil: if serving, case let .ready(mac) = thisMac { mac.imageSlots } else { nil }
        case let .ready(pool)?: ImageSlots.across(pool.macs)
        default: nil
        }
    }

    /// A New VM while the CLI waits for one: the image, the pool's last note, and whether it can
    /// be cancelled yet.
    struct Acquiring {
        var image: String
        var note: String?
        var started = false
    }
    private(set) var acquiring: Acquiring?
    @ObservationIgnored private var acquireProcess: Process?
    @ObservationIgnored private var acquireCancelled = false

    /// VMs with a window from this app's View or Watch open.
    private(set) var viewing: Set<String> = []
    /// The VM being released, while that runs, and why the last view or release failed.
    private(set) var releasing: String?
    private(set) var vmError: String?

    /// Logging in or out, while that runs, and why the last try failed.
    private(set) var loggingIn = false
    private(set) var loginError: String?

    /// Offering, joining or leaving, while that runs, and why the last one failed.
    private(set) var hosting = false
    private(set) var hostError: String?

    private(set) var agents: [Agent] = []
    /// The label of the agent being started, stopped or moved, while that runs.
    private(set) var changing: String?
    private(set) var agentError: String?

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
        await readAgents()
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

    /// Logs in with the line `paddock-control login-token` printed. True once logged in.
    func logIn(_ text: String) async -> Bool {
        guard !loggingIn else { return false }
        guard let line = ControlEnrollment.loginLine(text) else {
            loginError = "Paste what paddock-control login-token printed: the token and the paddock login command under it."
            return false
        }
        loggingIn = true
        loginError = nil
        defer { loggingIn = false }
        do {
            // In the app, not the CLI: a process's arguments, which ps shows, would carry the token.
            _ = try await ControlEnrollment.login(line.url, token: line.token, in: PaddockHome.fromEnvironment())
        } catch {
            loginError = Self.message(error)
            return false
        }
        await refresh()
        return true
    }

    /// Logs out with the CLI, which tells the control plane to forget this client.
    func logOut() async {
        guard !loggingIn else { return }
        loggingIn = true
        loginError = nil
        do {
            let result = try await Helper.run(["logout"])
            if result.status != 0 { loginError = result.failure }
        } catch {
            loginError = Self.message(error)
        }
        loggingIn = false
        await refresh()
    }

    /// Opens the CLI's window onto `vm`, to drive it or, with `watch`, only to follow it. The VM
    /// stays held after the window closes.
    func view(_ vm: String, local: Bool, watch: Bool) {
        guard !viewing.contains(vm) else { return }
        viewing.insert(vm)
        vmError = nil
        Task {
            do {
                let result = try await Helper.run(["view", vm] + (watch ? ["--watch"] : []) + (local ? ["--local"] : []))
                if result.status != 0 { vmError = result.failure }
            } catch {
                vmError = Self.message(error)
            }
            viewing.remove(vm)
        }
    }

    /// Takes a VM of `image` with the CLI, which waits for one to be free, then opens its view if
    /// it has a screen.
    func acquire(_ image: String) async {
        guard acquiring == nil else { return }
        acquiring = Acquiring(image: image)
        acquireCancelled = false
        vmError = nil
        do {
            let result = try await Helper.run(["acquire", "--json", "--image", image], started: { process in
                Task { @MainActor in
                    self.acquireProcess = process
                    self.acquiring?.started = true
                }
            }, onLine: { line in
                let note = line.hasPrefix("paddock: ") ? String(line.dropFirst("paddock: ".count)) : line
                Task { @MainActor in self.acquiring?.note = note }
            })
            if acquireCancelled {
                // Stopped while it waited: serve and the control plane drop a waiter that hung up.
            } else if result.status != 0 {
                vmError = result.failure
            } else {
                let answer = try JSONDecoder().decode(ServeResponse.self, from: Data(result.output.utf8))
                if answer.screen == true, let vm = answer.vm {
                    view(vm, local: false, watch: false)  // as acquire, the CLI picks the pool when logged in
                }
            }
        } catch {
            vmError = Self.message(error)
        }
        acquiring = nil
        acquireProcess = nil
        await refreshIfOpen()
    }

    /// Stops the CLI's acquire while it waits.
    func cancelAcquire() {
        acquireCancelled = true
        acquireProcess?.terminate()
    }

    /// Gives `vm` back with the CLI, which wipes it.
    func release(_ vm: HeldVM) async {
        guard releasing == nil else { return }
        releasing = vm.vm
        vmError = nil
        do {
            let result = try await Helper.run(["release", vm.vm] + (vm.local ? ["--local"] : []))
            if result.status != 0 { vmError = result.failure }
        } catch {
            vmError = Self.message(error)
        }
        releasing = nil
        await refreshIfOpen()
    }

    /// Starts or stops this Mac's serve handing out VMs, here and to its pool.
    func setOffering(_ on: Bool) async {
        await ask(ServeRequest(op: "offer", offering: on))
    }

    /// Joins this Mac's serve to the pool in the line `paddock-control join-token` printed, over
    /// serve's socket so the token stays out of process arguments, and makes serve's plist link
    /// to that pool from the next login. True once serve joined.
    func join(_ text: String) async -> Bool {
        guard let line = ControlEnrollment.joinLine(text) else {
            hostError = "Paste what paddock-control join-token printed: the token and the paddock serve command under it."
            return false
        }
        guard await ask(ServeRequest(op: "join", url: line.url, token: line.token)) else { return false }
        await keepInPlist((try? ControlEnrollment.url(line.url))?.absoluteString ?? line.url)
        return true
    }

    /// Takes this Mac's serve out of its pool, `force` wiping the VMs the pool holds here, and
    /// drops the pool from serve's plist.
    func leave(force: Bool) async {
        guard await ask(ServeRequest(op: "leave", force: force)) else { return }
        await keepInPlist(nil)
    }

    /// Sets serve up at login for `setup`: a plist running this app's paddock on this app's home,
    /// loaded now; then, with a join line, joins that pool once serve listens. Nil once done, else
    /// why not.
    func setUpServe(_ setup: LoginAgent.ServeSetup, join text: String) async -> String? {
        let joining = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if joining, ControlEnrollment.joinLine(text) == nil {
            return "Paste what paddock-control join-token printed, the token and the command under it, or leave the pool empty."
        }
        let agent = LoginAgent.serve
        let home = PaddockHome.fromEnvironment()
        let arguments = setup.arguments(program: Self.helperURL(agent).path, keeping: [])
        let log = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/paddock-serve.log").path
        let bundleID = Self.bundleID
        do {
            try await Task.detached {
                try agent.create(arguments: arguments, environment: ["PADDOCK_HOME": home.root.path], log: log, bundleID: bundleID)
                try agent.start()
            }.value
        } catch {
            await readAgents()
            return Self.message(error)
        }
        await readAgents()
        guard joining else { return nil }
        // serve listens before it boots anything, so the join can go once its socket is there.
        var waited = 0
        while !FileManager.default.fileExists(atPath: home.socketURL.path), waited < 60 {
            try? await Task.sleep(for: .milliseconds(500))
            waited += 1
        }
        guard await join(text) else {
            return "serve is set up but not in the pool: \(hostError ?? "it didn't answer"). Try Join… under This Mac."
        }
        return nil
    }

    /// Gives serve's plist `setup`'s images, slots and memory, keeping its program and every
    /// other option, and restarts serve if it runs, so it takes them now. Nil once done, else why not.
    func editServe(_ setup: LoginAgent.ServeSetup) async -> String? {
        let agent = LoginAgent.serve
        let fallback = Self.helperURL(agent).path
        do {
            try await Task.detached {
                let arguments = try agent.arguments()
                try agent.setArguments(setup.arguments(program: arguments.first ?? fallback, keeping: arguments))
                if case .running = agent.status().state { try agent.restart() }
            }.value
        } catch {
            return Self.message(error)
        }
        await readAgents()
        return nil
    }

    /// serve's plist, if it has one for the serve this app talks to, on this app's home, links to
    /// the pool at `url` from its next start, or to none. A plist on another home is another serve's.
    private func keepInPlist(_ url: String?) async {
        let agent = LoginAgent.serve
        guard agent.runs(on: PaddockHome.fromEnvironment()) else { return }
        do {
            try await Task.detached { try agent.setControl(url) }.value
        } catch {
            hostError = "serve changed, but its plist didn't, so the next login won't match: \(Self.message(error))"
        }
    }

    /// Sends `request` to this Mac's serve, never through the pool, then reads again. True once
    /// serve did it.
    @discardableResult
    private func ask(_ request: ServeRequest) async -> Bool {
        guard !hosting else { return false }
        hosting = true
        hostError = nil
        defer { hosting = false }
        do {
            _ = try await Task.detached { try ServeClient.send(request, local: true) }.value
        } catch {
            hostError = Self.message(error)
            return false
        }
        await refreshIfOpen()
        return true
    }

    /// Reads again if the menu is open: a read with it closed would open a pool link nothing closes.
    private func refreshIfOpen() async {
        if reading != nil { await refresh() }
    }

    enum Action: String {
        case start = "Start", stop = "Stop", restart = "Restart", move = "Move to This App"
    }

    /// Runs `action` on `agent` off the main thread, then reads the agents again.
    func perform(_ action: Action, on agent: LoginAgent) async {
        guard changing == nil else { return }
        changing = agent.label
        agentError = nil
        let helper = Self.helperURL(agent)
        let bundleID = Self.bundleID
        do {
            try await Task.detached {
                switch action {
                case .start: try agent.start()
                case .stop: try agent.stop()
                case .restart: try agent.restart()
                case .move: try agent.move(to: helper, bundleID: bundleID)
                }
            }.value
        } catch {
            agentError = Self.message(error)
        }
        changing = nil
        await readAgents()
    }

    /// The app, as agents name it in Login Items.
    private static var bundleID: String { Bundle.main.bundleIdentifier ?? "io.github.popaprozac.paddock" }

    /// Where this app keeps the agent's binary.
    nonisolated static func helperURL(_ agent: LoginAgent) -> URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/\(agent.helper)")
    }

    private func readAgents() async {
        let home = PaddockHome.fromEnvironment()
        agents = await Task.detached {
            [(LoginAgent.serve, "serve"), (LoginAgent.control, "Control plane")].compactMap { agent, name in
                let status = agent.status()
                if status.state == .notSetUp { return nil }
                let helper = Self.helperURL(agent).resolvingSymlinksInPath().path
                let program = status.program.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
                var newer = false
                if case let .running(_, since?) = status.state, let program,
                   let built = (try? FileManager.default.attributesOfItem(atPath: program))?[.modificationDate] as? Date {
                    newer = built > since
                }
                return Agent(agent: agent, name: name, status: status, runsThisApp: program == helper, newerBuild: newer,
                             onThisHome: agent.runs(on: home))
            }
        }.value
    }

    private static func message(_ error: Error) -> String {
        (error as? PaddockError)?.message ?? error.localizedDescription
    }
}
