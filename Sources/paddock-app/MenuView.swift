import AppKit
import PaddockCore
import SwiftUI

/// The menu bar popover: the VMs you hold, this Mac's serve, then the pool.
struct MenuView: View {
    let model: MenuModel
    @State private var loginShown = false
    @State private var loginText = ""
    @State private var joinShown = false
    @State private var joinText = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            if model.homeMissing {
                Text("The paddock home at \(AppHome.display) isn't there. Is its drive connected?")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                if !model.held.isEmpty || model.vmError != nil || model.acquiring != nil || model.images?.isEmpty == false {
                    yourVMs
                    Divider()
                }
                thisMac
                Divider()
                if !model.agents.isEmpty {
                    atLogin
                    Divider()
                }
                pool
            }
            Divider()
            home
            Button("Quit Paddock") { NSApplication.shared.terminate(nil) }
                .keyboardShortcut("q")
        }
        .padding(14)
        .frame(width: 340, alignment: .leading)
        .background(WindowKeyObserver(opened: model.start, closed: model.stop))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Paddock").font(.headline)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
            }
            Spacer()
            if !model.homeMissing {
                Text(poolBadge)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.quaternary, in: Capsule())
            }
        }
    }

    /// Where the app reads from, and choosing another folder, unless PADDOCK_HOME set it.
    private var home: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Paddock home").foregroundStyle(.secondary)
            Text(AppHome.display).lineLimit(1).truncationMode(.middle).help(AppHome.url.path)
            Spacer()
            if AppHome.source == .environment {
                Text("PADDOCK_HOME").font(.caption.monospaced()).foregroundStyle(.secondary)
                    .help("Set by PADDOCK_HOME when the app started")
            } else {
                Button("Change…") { AppHome.choose() }
            }
        }
        .font(.callout)
    }

    private var subtitle: String {
        if model.homeMissing { return "Paddock home not found" }
        guard model.serving, case let .ready(mac) = model.thisMac else { return "Not serving VMs" }
        let images = mac.imageSlots.map(\.image)
        return images.isEmpty ? mac.name : "\(mac.name) · serving \(images.joined(separator: ", "))"
    }

    private var poolBadge: String {
        switch model.pool {
        case nil: "No pool"
        case let .ready(pool): pool.macs.count == 1 ? "1 Mac" : "\(pool.macs.count) Macs"
        case .loading: "Pool"
        case .failed: "Pool unreachable"
        }
    }

    /// This login's pool VMs and this Mac's own, and New VM: each runs the bundled CLI.
    private var yourVMs: some View {
        Section(title: "Your VMs") {
            ForEach(model.held) { vm in
                HeldRow(vm: vm, viewing: model.viewing.contains(vm.vm), releasing: model.releasing == vm.vm,
                        idle: model.releasing == nil) { watch in
                    model.view(vm.vm, local: vm.local, watch: watch)
                } release: {
                    guard confirmRelease(vm) else { return }
                    Task { await model.release(vm) }
                }
            }
            if let acquiring = model.acquiring {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Getting a \(acquiring.image) VM…").font(.callout)
                        if let note = acquiring.note {
                            Text(Self.sentence(note)).font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                    Button("Cancel", action: model.cancelAcquire).controlSize(.small).disabled(!acquiring.started)
                }
            } else if let images = model.images, !images.isEmpty {
                Menu("New VM") {
                    ForEach(images, id: \.image) { image in
                        Button("\(image.image) (\(Self.summary(image)))") { Task { await model.acquire(image.image) } }
                    }
                }
                .fixedSize()
            }
            if let error = model.vmError {
                Text(Self.sentence(error)).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// A release wipes the VM, and a script or agent on this Mac may hold it, by this login or
    /// without the pool: ask first.
    private func confirmRelease(_ vm: HeldVM) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Release \(vm.vm)?"
        alert.informativeText = "It goes back to \(vm.local ? "this Mac's serve" : "the pool") and is wiped, with any work in it. A script or agent on this Mac may be using it."
        alert.addButton(withTitle: "Release")
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    @ViewBuilder private var thisMac: some View {
        Section(title: "This Mac") {
            if !model.serving {
                Text("paddock serve isn't running on this Mac.").foregroundStyle(.secondary)
                if model.agents.contains(where: { $0.agent.label == LoginAgent.serve.label }) {
                    Text("paddock serve <image>").font(.caption.monospaced()).textSelection(.enabled)
                } else {
                    Button("Set Up serve…") { ServeSetupWindow.show(model: model, editing: false) }
                }
            } else {
                switch model.thisMac {
                case .loading:
                    Text("Reading…").foregroundStyle(.secondary)
                case let .failed(message):
                    Text(Self.sentence(message)).foregroundStyle(.secondary)
                case let .ready(mac):
                    if let offering = mac.offering {
                        offerRow(offering, inPool: mac.control != nil)
                        poolRow(mac)
                    }
                    if let error = model.hostError {
                        Text(Self.sentence(error)).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(mac.imageSlots, id: \.image) { image in
                        HStack(alignment: .firstTextBaseline) {
                            Text(image.image).fontWeight(.semibold)
                            Spacer()
                            Text(Self.summary(image)).font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    ForEach(mac.slots, id: \.number) { slot in
                        SlotRow(slot: slot, image: slot.image ?? mac.image ?? "-")
                    }
                    if let usage = mac.usage {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Memory").foregroundStyle(.secondary)
                                Spacer()
                                Text("\(ByteFormat.memory(usage.memoryUsed)) of \(ByteFormat.memory(usage.memoryTotal)) · \(usage.pressure)")
                            }
                            .font(.callout)
                            ProgressView(value: Double(usage.memoryUsed), total: Double(max(usage.memoryTotal, 1)))
                        }
                    }
                }
            }
        }
    }

    /// Whether serve hands out VMs, with its switch. Off stops no VM in use, so it asks nothing.
    private func offerRow(_ offering: Bool, inPool: Bool) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Offer VMs")
                Text(!offering ? "Hands out none; VMs in use run until they're released."
                     : inPool ? "Hands out VMs here and to its pool." : "Hands out VMs on this Mac.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("Offer VMs", isOn: Binding(get: { offering }, set: { on in Task { await model.setOffering(on) } }))
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.mini)
                .disabled(model.hosting)
        }
    }

    /// The pool this Mac's serve is in, with Leave, or Join… to paste join-token's line.
    @ViewBuilder private func poolRow(_ mac: MacStatus) -> some View {
        if let control = mac.control {
            HStack(alignment: .firstTextBaseline) {
                Circle().fill(mac.linked == true ? Color.green : Color.gray).frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text("In the pool at \(Self.place(control))")
                    Text(mac.linked == true ? "Linked: the pool hands out its VMs." : "Not linked now; serve keeps trying.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Leave") {
                    let held = mac.slots.filter { $0.state == "assigned" && $0.pool == true }.count
                    guard held == 0 || confirmLeave(held) else { return }
                    Task { await model.leave(force: held > 0) }
                }
                .controlSize(.small)
                .disabled(model.hosting)
            }
        } else if joinShown {
            joinForm
        } else {
            HStack(alignment: .firstTextBaseline) {
                Text("Not in a pool.").foregroundStyle(.secondary)
                Spacer()
                Button("Join…") { joinShown = true }
                    .controlSize(.small)
                    .disabled(model.hosting)
            }
        }
    }

    /// The line `paddock-control join-token` printed, pasted in, and Join.
    @ViewBuilder private var joinForm: some View {
        Text("Paste what paddock-control join-token printed where the control plane runs: the token and the command under it.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        TextField("paddock serve <image> --control <url> --join <token>", text: $joinText, axis: .vertical)
            .lineLimit(1...6)
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospaced())
            .onSubmit(joinPool)
        HStack {
            if model.hosting { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel") {
                joinShown = false
                joinText = ""
            }
            Button("Join", action: joinPool).keyboardShortcut(.defaultAction).disabled(model.hosting || joinText.isEmpty)
        }
    }

    private func joinPool() {
        Task {
            if await model.join(joinText) {
                joinShown = false
                joinText = ""
            }
        }
    }

    /// Leaving wipes the VMs the pool holds here: ask first.
    private func confirmLeave(_ held: Int) -> Bool {
        let them = held == 1 ? "it" : "them"
        let alert = NSAlert()
        alert.messageText = held == 1 ? "The pool holds a VM on this Mac" : "The pool holds \(held) VMs on this Mac"
        alert.informativeText = "Leaving wipes \(them), so whoever holds \(them) loses \(them) and any work in \(them)."
        alert.addButton(withTitle: "Leave Anyway")
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// A pool's host and port, as the Pool section names it.
    static func place(_ url: String) -> String {
        guard let parts = URLComponents(string: url), let host = parts.host else { return url }
        return parts.port.map { "\(host):\($0)" } ?? host
    }

    /// serve and the control plane as LaunchAgents: how each is doing, and starting, stopping,
    /// restarting or moving it onto this app's binaries.
    private var atLogin: some View {
        Section(title: "At login") {
            ForEach(model.agents) { agent in
                // On another home, the plist is another serve's, with other images.
                let edit = agent.agent.label == LoginAgent.serve.label && agent.onThisHome
                    ? { ServeSetupWindow.show(model: model, editing: true) } : nil
                AgentRow(agent: agent, changing: model.changing == agent.agent.label, idle: model.changing == nil, edit: edit) { action in
                    guard confirm(action, agent) else { return }
                    Task { await model.perform(action, on: agent.agent) }
                }
            }
            if let error = model.agentError {
                Text(Self.sentence(error)).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// serve deletes its slots' VMs as it stops, held ones too: ask first when one is in use.
    private func confirm(_ action: MenuModel.Action, _ agent: MenuModel.Agent) -> Bool {
        guard agent.agent.label == LoginAgent.serve.label, action != .start else { return true }
        return Self.confirmStopping(model.thisMac, anyway: "\(action.rawValue) Anyway")
    }

    /// Asks before stopping serve while a VM of `thisMac` is in use; true to go ahead.
    static func confirmStopping(_ thisMac: MenuModel.Reading<MacStatus>, anyway: String) -> Bool {
        guard case let .ready(mac) = thisMac else { return true }
        let inUse = mac.slots.filter { $0.state == "assigned" }.count
        guard inUse > 0 else { return true }
        let alert = NSAlert()
        alert.messageText = inUse == 1 ? "A VM is in use on this Mac" : "\(inUse) VMs are in use on this Mac"
        alert.informativeText = "serve deletes its VMs as it stops, so whoever holds \(inUse == 1 ? "it" : "them") loses \(inUse == 1 ? "it" : "them") and any work in \(inUse == 1 ? "it" : "them")."
        alert.addButton(withTitle: anyway)
        alert.addButton(withTitle: "Cancel")
        NSApplication.shared.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    @ViewBuilder private var pool: some View {
        Section(title: "Pool") {
            switch model.pool {
            case nil:
                Text("Not logged in to a pool.").foregroundStyle(.secondary)
                if loginShown {
                    loginForm
                } else {
                    Button("Log In…") { loginShown = true }
                }
            case .loading:
                Text("Reading…").foregroundStyle(.secondary)
            case let .failed(message):
                Text(Self.sentence(message)).foregroundStyle(.secondary)
                logOutButton
            case let .ready(pool):
                HStack(alignment: .firstTextBaseline) {
                    Text(Self.sentence(pool.source)).font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    logOutButton
                }
                if pool.macs.isEmpty {
                    Text("No Macs have joined yet.").foregroundStyle(.secondary)
                }
                ForEach(pool.macs, id: \.name) { mac in
                    HStack(alignment: .firstTextBaseline) {
                        Circle().fill(mac.online ? Color.green : Color.gray).frame(width: 7, height: 7)
                        Text(mac.name)
                        Spacer()
                        Text(mac.online ? Self.slots(mac) : "offline").font(.callout).foregroundStyle(.secondary)
                    }
                }
            }
            if let error = model.loginError, !loginShown {
                Text(Self.sentence(error)).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The line `paddock-control login-token` printed, pasted in, and Log In.
    @ViewBuilder private var loginForm: some View {
        Text("Paste what paddock-control login-token printed where the control plane runs: the token and the command under it.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        TextField("paddock login <url> --token <token>", text: $loginText, axis: .vertical)
            .lineLimit(1...6)
            .textFieldStyle(.roundedBorder)
            .font(.caption.monospaced())
            .onSubmit(logIn)
        HStack {
            if model.loggingIn { ProgressView().controlSize(.small) }
            Spacer()
            Button("Cancel") {
                loginShown = false
                loginText = ""
            }
            Button("Log In", action: logIn).keyboardShortcut(.defaultAction).disabled(model.loggingIn || loginText.isEmpty)
        }
        if let error = model.loginError {
            Text(Self.sentence(error)).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func logIn() {
        Task {
            if await model.logIn(loginText) {
                loginShown = false
                loginText = ""
            }
        }
    }

    private var logOutButton: some View {
        Button("Log Out") { Task { await model.logOut() } }
            .controlSize(.small)
            .disabled(model.loggingIn)
    }

    /// The CLI's words, which start lowercase, as a sentence on their own.
    static func sentence(_ text: String) -> String {
        text.prefix(1).uppercased() + text.dropFirst()
    }

    /// "2 ready · 1 in use · 1 cold", leaving out the states no slot is in.
    static func summary(_ image: ImageSlots) -> String {
        let parts = [(image.warm, "ready"), (image.assigned, "in use"), (image.cold, "cold"), (image.held, "held"),
                     (image.preparing, "starting"), (image.empty, "empty")]
        return parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " · ")
    }

    /// A pool Mac's images and how many of their VMs are ready.
    static func slots(_ mac: MacStatus) -> String {
        let images = mac.imageSlots
        guard !images.isEmpty else { return "no slots" }
        let ready = images.map(\.warm).reduce(0, +), total = mac.slots.count
        return "\(images.map(\.image).joined(separator: ", ")) · \(ready) of \(total) ready"
    }
}

private struct Section<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            content
        }
    }
}

/// One LaunchAgent: how it's doing, with its actions in a menu.
private struct AgentRow: View {
    let agent: MenuModel.Agent
    let changing: Bool
    let idle: Bool
    let edit: (() -> Void)?  // serve's images, slots and memory, in a window
    let act: (MenuModel.Action) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(agent.name)
                Text(state).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if changing {
                    ProgressView().controlSize(.small)
                } else {
                    Menu {
                        if case .running = agent.status.state {
                            Button("Restart") { act(.restart) }
                            Button("Stop") { act(.stop) }
                        } else {
                            Button("Start") { act(.start) }
                        }
                        if let edit {
                            Button("Edit…", action: edit)
                        }
                        if let log = agent.status.log {
                            Button("Show Log") { NSWorkspace.shared.open(URL(fileURLWithPath: log)) }
                        }
                        if !agent.runsThisApp,
                           FileManager.default.fileExists(atPath: MenuModel.helperURL(agent.agent).path) {
                            Divider()
                            Button("Move to This App") { act(.move) }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!idle)
                }
            }
            .font(.callout)
            if agent.newerBuild {
                Text("A newer build is in place: Restart to run it.").font(.caption).foregroundStyle(.orange)
            }
            if !agent.runsThisApp, let program = agent.status.program {
                Text("Runs \((program as NSString).abbreviatingWithTildeInPath)")
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    .help(program)
            }
        }
    }

    private var state: String {
        switch agent.status.state {
        case let .running(_, since?):
            let style: Date.FormatStyle = Calendar.current.isDateInToday(since)
                ? .dateTime.hour().minute() : .dateTime.month().day().hour().minute()
            return "running since \(since.formatted(style))"
        case .running: return "running"
        case .unloaded: return "stopped until started or the next login"
        case let .stopped(why): return "not running (\(why))"
        case .notSetUp: return "not set up"
        }
    }

    private var color: Color {
        switch agent.status.state {
        case .running: agent.newerBuild ? .orange : .green
        case .stopped: .red
        default: .gray
        }
    }
}

/// A VM you hold: its image, Mac and time in use, with View, and Watch and Release in a menu.
private struct HeldRow: View {
    let vm: HeldVM
    let viewing: Bool
    let releasing: Bool
    let idle: Bool
    let view: (_ watch: Bool) -> Void
    let release: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle().fill(Color.blue).frame(width: 7, height: 7)
                Text(vm.vm).font(.callout.monospaced()).lineLimit(1).truncationMode(.middle)
                Spacer()
                if releasing {
                    ProgressView().controlSize(.small)
                } else {
                    Button("View") { view(false) }.controlSize(.small).disabled(viewing)
                    Menu {
                        Button("Watch") { view(true) }.disabled(viewing)
                        Divider()
                        Button("Release…", action: release)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .disabled(!idle)
                }
            }
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .help(vm.local ? "Handed out on this Mac, not through the pool" : "Handed out to this login by the pool")
    }

    /// "golden on Studio · 4m 12s · open in a window"
    private var detail: String {
        var parts = ["\(vm.image) on \(vm.mac)"]
        if let age = vm.age { parts.append(TopView.age(age)) }
        if vm.local { parts.append("local") }
        if viewing { parts.append("open in a window") }
        return parts.joined(separator: " · ")
    }
}

/// One slot: its state, its VM or why it's empty, who holds it and for how long.
private struct SlotRow: View {
    let slot: ControlLink.SlotReport
    let image: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text("Slot \(slot.number)")
            Text(state).foregroundStyle(.secondary)
            Spacer()
            Text(detail).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        .font(.callout)
        .help(help)
    }

    private var state: String {
        ["warm": "ready", "assigned": "in use", "preparing": "starting"][slot.state] ?? slot.state
    }

    private var detail: String {
        let what = slot.state == "empty" ? slot.reason ?? "" : slot.vm ?? image
        let since = slot.age.map { " · \(TopView.age($0))" } ?? ""
        return what + (slot.state == "assigned" ? since : "")
    }

    private var help: String {
        switch slot.state {
        case "cold": "Saved, with room to restore it when someone asks"
        case "held": "Saved, but there's no room to restore it now"
        case "assigned": slot.holder.map { "In use by \($0)" } ?? "In use on this Mac"
        default: image
        }
    }

    private var color: Color {
        switch slot.state {
        case "warm": .green
        case "assigned": .blue
        case "held": .orange
        case "preparing": .yellow
        case "empty": .red
        default: .gray
        }
    }
}

/// Tells the model when the menu opens and closes: its window becomes key when shown and resigns
/// when dismissed. It also fits the window to the menu, as SwiftUI grows the window for taller
/// content but never shrinks it back, which leaves empty bands above and below the menu.
private struct WindowKeyObserver: NSViewRepresentable {
    let opened: @MainActor () -> Void
    let closed: @MainActor () -> Void

    func makeNSView(context: Context) -> ObservingView {
        ObservingView(opened: opened, closed: closed)
    }

    func updateNSView(_ view: ObservingView, context: Context) {}

    final class ObservingView: NSView {
        private let opened: @MainActor () -> Void
        private let closed: @MainActor () -> Void
        private var observers: [NSObjectProtocol] = []

        init(opened: @escaping @MainActor () -> Void, closed: @escaping @MainActor () -> Void) {
            self.opened = opened
            self.closed = closed
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window, queue: .main) { [weak self, opened] _ in
                    MainActor.assumeIsolated {
                        opened()
                        self?.fitWindow()
                    }
                },
                center.addObserver(forName: NSWindow.didResignKeyNotification, object: window, queue: .main) { [closed] _ in
                    MainActor.assumeIsolated { closed() }
                },
            ]
            if window.isKeyWindow { opened() }
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            // After this layout pass, as resizing the window lays the menu out again.
            DispatchQueue.main.async { [weak self] in self?.fitWindow() }
        }

        /// Sizes the window to this view, which as the menu's background is the menu's size, and
        /// keeps the window's top edge under the menu bar.
        private func fitWindow() {
            guard let window, frame.height > 0 else { return }
            let height = window.frameRect(forContentRect: NSRect(origin: .zero, size: frame.size)).height
            guard abs(window.frame.height - height) >= 1 else { return }
            var fitted = window.frame
            fitted.origin.y = fitted.maxY - height
            fitted.size.height = height
            window.setFrame(fitted, display: true)
        }
    }
}
