import ArgumentParser
import Foundation
import PaddockCore

struct Serve: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Keep warm clones of golden images running headless, ready to hand out.",
        discussion: """
            serve keeps slots of each image it's given, two by default. It clones the image into \
            each slot with the slot's own machine identifier and MAC address, boots it until its \
            guest agent answers and saves its state. Each slot then restores a fresh clone of its \
            saved state and keeps it running, warm; with --warm, only that many of an image's slots \
            stay warm, and the others wait cold, restoring when an acquire asks, in about a second \
            for Linux and 7 to 9 seconds for macOS. VMs run as memory allows: their costs together stay \
            within --memory, and at most two are macOS VMs. To make room for an acquire, serve \
            stops a warm VM of another image that nobody holds. If a warm VM stops, its slot \
            restores another. A state that won't restore, as while the Mac's screen is locked, \
            gets a fresh clone booted instead. \
            'paddock acquire' takes a warm VM, of the image --image names when serve has more than \
            one, and 'paddock release' hands it back to be wiped \
            and replaced; they reach serve through a socket in the paddock home that only you \
            can open. A slot that can't start stays empty, with the reason, and the others keep \
            serving. Press Ctrl-C, or send SIGTERM as launchd does, to stop serve and delete \
            the slots' VMs.

            With --control, serve also links this Mac to paddock-control, the control plane, and \
            reports its slots there. The first time, add --join with a token from \
            'paddock-control join-token': serve makes this Mac a key, which never leaves it, and \
            trusts only the control plane's CA that the token names. The link goes out from this \
            Mac, so it needs no open port, and serve goes on handing out VMs here while the \
            control plane is down, linking again when it's back.
            """)

    @Argument(help: "Golden images to clone, with the guest agent installed; each gets slots of its own.")
    var images: [String]

    @Option(help: "Slots of each image, the most of its VMs at once, each a saved state on disk. A macOS image has at most 2, as macOS runs at most two macOS VMs at once; a Linux or Windows image can have any number.")
    var slots = 2

    @Option(help: "VMs of each image to keep running for nobody, ready at once; its other slots restore when an acquire asks. Default: every slot.")
    var warm: Int?

    @Option(help: "GB of this Mac's memory the VMs may take, each counted at what it costs the Mac. Default: all but 8 GB.")
    var memory: Int?

    @Flag(help: "Give each VM its own userspace network (paddock-net) instead of the shared NAT.")
    var userspace = false

    @Option(help: "The control plane to link this Mac to, such as https://studio.local:7443.")
    var control: String?

    @Option(help: "A join token from 'paddock-control join-token', the first time this Mac links to --control.")
    var join: String?

    func validate() throws {
        guard !images.isEmpty else {
            throw ValidationError("name the golden image to serve, or several")
        }
        for (index, image) in images.enumerated() {
            try BundleName.validate(image)
            if images[..<index].contains(image) {
                throw ValidationError("'\(image)' is named twice")
            }
        }
        guard slots >= 1 else {
            throw ValidationError("--slots is at least 1")
        }
        if let warm, !(0...slots).contains(warm) {
            throw ValidationError("--warm is 0 to --slots")
        }
        if let memory, memory < 1 {
            throw ValidationError("--memory is at least 1 GB")
        }
        if join != nil, control == nil {
            throw ValidationError("--join needs --control, the control plane's URL")
        }
    }

    func run() async throws {
        let home = PaddockHome.fromEnvironment()
        let offered = try images.map { name in
            let config = try home.bundle(named: name).readConfig()
            var count = slots
            if config.isMac && slots > ServeRoom.macOSLimit {
                count = ServeRoom.macOSLimit
                print("'\(name)' is a macOS image, so it has \(count) slots: macOS runs at most two macOS VMs at once")
            }
            return WarmPool.Offered(name: name, slots: count, warm: min(warm ?? count, count), isMac: config.isMac,
                                    cost: VMSizing.hostMemory(for: config.memorySize, linux: !config.isMac, desktop: config.hasScreen))
        }
        let total = ProcessInfo.processInfo.physicalMemory
        // shortcut: 8 GB for macOS and its apps, so the 36 GB Studio keeps its two 8 GB macOS VMs, at warn
        // pressure; tune once hosts run other workloads.
        let budget = memory.map { UInt64($0) << 30 } ?? (total > 8 << 30 ? total - (8 << 30) : 0)
        // Joined before any VM boots, so a bad token or URL fails in seconds.
        var identity: ControlIdentity?
        if let control {
            identity = try await ControlEnrollment.identity(control: try ControlEnrollment.url(control), join: join,
                                                            home: .fromEnvironment())
        }
        try await WarmPool.serve(images: offered, budget: budget, userspaceNetwork: userspace, control: identity)
    }
}

/// A slot of one image: its own saved state, and a warm VM restored from it, or none while it's
/// cold.
///
/// A saved state only restores with the machine identifier and MAC address it was saved with,
/// so the slot keeps one identity, and its VMs run one at a time.
@MainActor
final class Slot {
    let number: Int
    let image: String  // the golden image the slot clones
    let name: String
    var saved: VMBundle?    // the slot's paused VM, cloned for every refill
    var current: VMBundle? { didSet { noteState() } }  // the clone that is booting, restoring or warm
    var vm: HeadlessVM?
    var warmAddress: String? { didSet { noteState() } }  // set once the current VM's agent answers
    var assigned = false { didSet { noteState() } }      // the current VM has been handed out
    var heldByPool = false  // handed out through the control plane, not on this Mac
    private(set) var lease = ServeRequest.defaultLease  // seconds the VM handed out may go unused before it lapses
    private var lastUse = ContinuousClock.now
    private var running: [Running] = []  // requests for the VM handed out, which keep it in use until they end
    private struct Running { weak var responder: Responder? }
    var emptyReason: String? { didSet { noteState() } }  // why the slot holds no VM, after a refill failed
    /// What a task of serve's is doing with the slot: while one is, nothing else starts on it, and
    /// it counts against this Mac's room even before its VM runs.
    enum Work { case saving, restoring, stopping }
    var work: Work? { didSet { noteState() } }
    var nextTry: ContinuousClock.Instant?  // after a failure: the slot isn't tried again before this
    var retryWait = Duration.seconds(5)    // the wait after the next failure: doubles to 5 minutes
    private(set) var stateSince = ContinuousClock.now
    private var lastState = "preparing"

    init(number: Int, image: String) {
        self.number = number
        self.image = image
        name = BundleName.slotStem(number, of: image)
    }

    /// What the slot reports: its image and state, and its VM's name while it has one.
    var report: ControlLink.SlotReport {
        ControlLink.SlotReport(number: number, emptyReason: emptyReason, assigned: assigned, warm: warmAddress != nil,
                               cold: saved != nil && current == nil && work == nil, vm: current?.name, image: image)
    }

    private func noteState() {
        let state = report.state
        guard state != lastState else { return }
        lastState = state
        stateSince = .now
    }

    /// Starts the lease of the VM just handed out in answer to `responder`.
    func startLease(_ seconds: Int, with responder: Responder) {
        lease = seconds
        running = []
        use(by: responder)
    }

    /// Counts a request for the VM handed out as use, for as long as it runs.
    func use(by responder: Responder) {
        lastUse = .now
        running.removeAll { $0.responder?.isFinished ?? true }
        running.append(Running(responder: responder))
    }

    /// Whether the VM handed out has lapsed: for longer than its lease, no request for it ran and
    /// it wasn't on this Mac's screen, where a person uses it without sending any.
    func lapsed(at now: ContinuousClock.Instant) -> Bool {
        running.removeAll { $0.responder?.isFinished ?? true }
        if !running.isEmpty || vm?.isShown == true {
            lastUse = now
        }
        return assigned && now - lastUse > .seconds(lease)
    }

    /// The VM this slot handed out as `name`, if it did.
    func handedOut(_ name: String?) -> (vm: HeadlessVM, bundle: VMBundle)? {
        guard assigned, let vm, let current, name == current.name else { return nil }
        return (vm, current)
    }
}

/// Serves warm VMs from its slots to `paddock acquire` and the requests that follow, through a
/// socket in the paddock home.
@MainActor
final class WarmPool {
    private static let timeout: Duration = .seconds(300)
    private static let sessionTimeout: Duration = .seconds(120)
    private static let maxWatchers = 2  // per VM, with paddock view --watch: each has its own encoder session

    private let home = PaddockHome.fromEnvironment()
    private let slots: [Slot]
    /// An acquire that came in before a VM of its image was warm.
    private struct Waiting {
        let responder: Responder
        let image: String
        let allow: [String]
        let pool: Bool
        let lease: Int
    }
    private var waiting: [Waiting] = []
    private var server: LineServer?
    private var interrupts: [any DispatchSourceSignal] = []
    private var awake: (any NSObjectProtocol)?
    private var stopping = false
    private var sessionHelpers: [String: Bool] = [:]  // by image: whether it has paddock-session, asked once
    private var checkedImages: Set<String> = []  // the first slot of an image to boot checks the image for all
    private var controlClient: ControlClient?

    /// An image serve hands out clones of.
    struct Offered {
        let name: String
        let slots: Int
        let warm: Int       // VMs of it to keep running for nobody
        let isMac: Bool
        let cost: UInt64    // what one of its VMs costs this Mac, as VMSizing counts it
    }

    static func serve(images: [Offered], budget: UInt64, userspaceNetwork: Bool, control: ControlIdentity? = nil) async throws {
        let pool = WarmPool(images: images, budget: budget, userspaceNetwork: userspaceNetwork, control: control)
        defer { withExtendedLifetime(pool) {} }
        try await pool.run()
    }

    private let userspaceNetwork: Bool
    private var control: ControlIdentity?
    /// Whether this Mac hands out VMs: `paddock offer off` stops new hand-outs and keeps slots
    /// empty, with their saved state, until `offer on`.
    private var offering = true
    private var leaving = false  // between paddock leave and the link closing
    private static let notOffering = "this Mac isn't offering VMs: paddock offer on"
    private var lapses: [(vm: String, why: String)] = []  // the last VMs that lapsed, for their holders' next requests

    private let images: [String]  // in the order given, which goes first when room is short
    private let offered: [String: Offered]
    private let room: ServeRoom
    private let sampler = UsageSampler()
    private var usage: (mac: MacUsage, vms: [String: VMUsage])?
    private var pressureWarned = 0  // the highest pressure level serve has warned about

    private init(images: [Offered], budget: UInt64, userspaceNetwork: Bool, control: ControlIdentity?) {
        // Numbered across images, so a slot number names one slot in serve's log and in top.
        var slots: [Slot] = []
        for image in images {
            let first = slots.count
            slots += (1...image.slots).map { Slot(number: first + $0, image: image.name) }
        }
        self.slots = slots
        self.userspaceNetwork = userspaceNetwork
        self.control = control
        self.images = images.map(\.name)
        offered = Dictionary(uniqueKeysWithValues: images.map { ($0.name, $0) })
        room = ServeRoom(budget: budget)
    }

    /// The slots of `image`.
    private func slots(of image: String) -> [Slot] {
        slots.filter { $0.image == image }
    }

    /// The image an acquire asked for, or this Mac's only one; or why there's none.
    private func image(for asked: String?) throws -> String {
        guard let asked else {
            guard images.count == 1 else {
                throw PaddockError("this Mac serves \(images.joined(separator: ", ")): choose one with --image")
            }
            return images[0]
        }
        guard images.contains(asked) else {
            throw PaddockError("this Mac doesn't serve '\(asked)'; it serves \(images.joined(separator: ", "))")
        }
        return asked
    }

    /// Deletes the slot bundles of `source` that a serve stopped without cleaning up left, as
    /// Force Quit does. Only one serve listens in a paddock home and this one listens now, so none
    /// of them is a slot's; one that something else holds, such as paddock run, is left alone.
    private func deleteLeftoverSlots(of source: String) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: home.vmsDirectory.path)) ?? []
        for name in names.sorted() where BundleName.isSlotBundle(name, of: source) {
            guard let bundle = try? home.bundle(named: name), let lock = try? BundleLock(bundle: bundle) else { continue }
            do {
                try FileManager.default.removeItem(at: bundle.url)
                print("Deleted '\(name)', which a serve stopped without cleaning up left behind")
            } catch {
                print("  warning: can't delete '\(name)', left by an earlier serve: \(error.localizedDescription)")
            }
            withExtendedLifetime(lock) {}
        }
    }

    /// Samples this Mac's usage and its VMs' every 2 s, off the main actor, for `status`.
    private func sampleUsage() {
        let sampler = sampler, folder = home.vmsDirectory
        Task.detached { [weak self] in
            while let pool = self {
                let disk = await pool.freeDisk()
                await pool.keep(sampler.sample(vms: folder, diskFree: disk))
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func keep(_ sample: (mac: MacUsage, vms: [String: VMUsage])) {
        usage = sample
        warnAboutPressure(sample)
    }

    /// Warns when macOS's memory pressure rises past what it already warned about: once at warn
    /// and once at critical, with what the Mac and its VMs use, measured.
    private func warnAboutPressure(_ sample: (mac: MacUsage, vms: [String: VMUsage])) {
        guard sample.mac.pressureLevel > pressureWarned else { return }
        pressureWarned = sample.mac.pressureLevel
        let vms = sample.vms.values.reduce(0) { $0 + $1.memory }
        print("  warning: memory pressure is \(sample.mac.pressure): this Mac uses "
            + "\(ByteFormat.memory(sample.mac.memoryUsed)) of its \(ByteFormat.memory(sample.mac.memoryTotal)), "
            + "\(ByteFormat.memory(vms)) of it for \(sample.vms.count == 1 ? "1 VM" : "\(sample.vms.count) VMs"); "
            + "the VMs and the Mac slow down from here, so use fewer slots or give the image less memory")
    }

    /// This Mac and its slots as `paddock top` shows them, from the last sample.
    private func status() -> MacStatus {
        let now = ContinuousClock.now
        return MacStatus(name: ControlLink.computerName, image: images.count == 1 ? images[0] : nil, online: true, usage: usage?.mac,
                         slots: slots.map { slot in
                             var report = report(of: slot)
                             report.age = Int((now - slot.stateSince).components.seconds)
                             report.usage = slot.current.flatMap { usage?.vms[$0.name] }
                             report.pool = slot.assigned ? slot.heldByPool : nil
                             return report
                         },
                         offering: offering, control: control?.url.absoluteString,
                         linked: control == nil ? nil : controlClient?.isLinked == true)
    }

    /// Saves every slot's state, as room allows, fills the warm ones and serves until Ctrl-C or
    /// SIGTERM, which exit the process. Fails only if no slot could start.
    private func run() async throws {
        let costs = images.compactMap { name in offered[name].map { "'\(name)' \(ByteFormat.memory($0.cost))" } }
        print("VMs may take \(ByteFormat.memory(room.budget)) of this Mac's \(ByteFormat.memory(ProcessInfo.processInfo.physicalMemory)) "
            + "(--memory), each counted at what it costs the Mac: " + costs.joined(separator: ", "))
        // Listen before booting anything: a second serve fails here, and an acquire made
        // during startup waits for the first warm VM.
        server = try LineServer(path: home.socketURL.path, queue: .main) { [weak self] line, responder in
            MainActor.assumeIsolated { self?.handle(line, responder) }
        }
        // SIGTERM is how launchd stops a job, and how shutdown and logout stop everything.
        interrupts = [SIGINT, SIGTERM].map { number in onInterrupt(number) { [weak self] in self?.shutDown() } }
        // Neither serve nor macOS's VM service otherwise keeps a host with a sleep timer from
        // idle sleep, which would stop every slot. Lid close and Sleep from the menu still work.
        awake = ProcessInfo.processInfo.beginActivity(options: .idleSystemSleepDisabled,
                                                      reason: "paddock serve keeps its slots' VMs running")
        for image in images {
            deleteLeftoverSlots(of: image)
        }
        sampleUsage()
        watchLeases()
        if let control {
            link(to: control)
        }
        rebalance()
        // Until every slot has saved its state or failed to: they start as room frees.
        while slots.contains(where: { $0.saved == nil && $0.emptyReason == nil }) {
            try await Task.sleep(for: .milliseconds(500))
        }
        // paddock offer off during startup empties slots too, but nothing failed.
        let reasons = slots.compactMap { slot in
            slot.emptyReason.flatMap { $0 == Self.notOffering ? nil : "slot \(slot.number) (\(slot.image)): \($0)" }
        }
        if reasons.count == slots.count {
            server?.stop()
            throw PaddockError(reasons.joined(separator: "; "))
        }
        while true {
            try await Task.sleep(for: .seconds(3600))
        }
    }

    /// Links this Mac to the control plane `identity` belongs to, and keeps it linked.
    private func link(to identity: ControlIdentity) {
        control = identity
        controlClient = ControlClient(identity: identity, images: images,
                                      slots: { [weak self] in self?.slotReports() ?? [] },
                                      diskFree: { [weak self] in self?.freeDisk() },
                                      status: { [weak self] in self?.status() },
                                      onRequest: { [weak self] line, responder in self?.handle(line, responder) })
        controlClient?.start()
    }

    /// The slots as the control plane sees them.
    private func slotReports() -> [ControlLink.SlotReport] {
        slots.map(report(of:))
    }

    /// What `slot` reports: a cold slot that has no room to restore now is held.
    private func report(of slot: Slot) -> ControlLink.SlotReport {
        var report = slot.report
        if report.state == "cold" && roomToStart(slot.image) == nil {
            report.state = "held"
        }
        return report
    }

    /// Free space on the paddock home's volume, where clones go.
    private func freeDisk() -> UInt64? {
        let values = try? home.root.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values?.volumeAvailableCapacityForImportantUsage.map { UInt64(max(0, $0)) }
    }

    /// Boots a clone of `source` with the slot's fresh identity until its agent answers, then
    /// saves its state.
    private func saveBootedClone(of source: VMBundle, in slot: Slot) async throws {
        let started = ContinuousClock.now
        let bundle = try home.bundle(named: BundleName.slotBundle(of: slot.name, saved: true))
        slot.current = bundle
        let config = try VMClone.clone(source, to: bundle)
        let vm = try HeadlessVM(bundle: bundle, config: config, userspaceNetwork: userspaceNetwork)
        slot.vm = vm
        try await vm.start()
        let ip = try await waitUntilReady(vm, image: slot.image)
        let booted = ContinuousClock.now - started
        if !checkedImages.contains(slot.image) {
            checkedImages.insert(slot.image)
            await warnAboutSource(vm, source)
        }
        let saveStarted = ContinuousClock.now
        try await vm.pauseAndSave()
        await vm.stop()
        slot.vm = nil
        slot.current = nil
        slot.saved = bundle
        let attributes = try? FileManager.default.attributesOfItem(atPath: bundle.savedStateURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        print("  slot \(slot.number) booted at \(ip) in \(DurationFormat.short(booted)), "
            + "saved \(ByteFormat.gigabytes(size)) of state in \(DurationFormat.short(ContinuousClock.now - saveStarted))")
    }

    /// Prints what in `source` breaks VMs that nobody watches, found in its freshly booted clone:
    /// see SourceCheck. serve carries on, since the VMs still work until the setting bites.
    private func warnAboutSource(_ vm: HeadlessVM, _ source: VMBundle) async {
        guard let problems = await vm.imageProblems(sessionHelper: sessionHelpers[source.name] == true) else {
            return print("  warning: couldn't check '\(source.name)' for settings that break unattended VMs")
        }
        guard !problems.isEmpty else { return }
        print("  warning: '\(source.name)' isn't set up for VMs that nobody watches; change it in the golden image:")
        for problem in problems {
            print("    - \(problem)")
        }
    }

    /// Restores a fresh clone of the slot's saved state and waits until its agent answers. When
    /// the state won't restore, as while the Mac's screen is locked, which keeps its key from
    /// paddock, the slot boots a fresh clone of the source instead, and tries its state again next time.
    private func refill(_ slot: Slot) async throws {
        guard let saved = slot.saved else { return }
        let started = ContinuousClock.now
        var how = "restored"
        let vm: HeadlessVM
        do {
            vm = try await startClone(of: saved, in: slot, restoring: true)
        } catch {
            print("Slot \(slot.number) boots a fresh clone of '\(slot.image)' instead: \(error.localizedDescription)")
            await discardCurrent(of: slot)
            vm = try await startClone(of: try home.bundle(named: slot.image), in: slot, restoring: false)
            how = "booted"
        }
        let bundle = vm.bundle
        let ip = try await waitUntilReady(vm, image: slot.image)
        if !vm.config.isMac {
            // A restored guest runs at the time its state was saved, and a booted Linux one starts at
            // 1970 until its network time arrives; macOS corrects that itself, Linux and Windows don't.
            do { try await vm.setGuestClock() } catch {
                print("  warning: couldn't set the clock of '\(bundle.name)': \(error.localizedDescription)")
            }
        }
        if let failure = vm.failure { throw failure }  // it stopped while its clock was set
        vm.onFailure = { [weak self, weak vm] error in
            // A VM the slot already threw away is no longer its VM, and must not refill it twice;
            // nor must one it is throwing away, which stays its VM until it has stopped.
            guard let self, let vm, slot.vm === vm, slot.warmAddress != nil else { return }
            print("Slot \(slot.number): \(error.message); restoring a fresh clone")
            self.replaceCurrent(of: slot)
        }
        // paddock offer off came while it filled: the saved state stays, for offer on.
        guard offering else {
            await discardCurrent(of: slot)
            slot.emptyReason = Self.notOffering
            return
        }
        slot.warmAddress = ip
        slot.emptyReason = nil
        print("Slot \(slot.number) warm: '\(bundle.name)' at \(ip), \(how) in \(DurationFormat.short(ContinuousClock.now - started))")
        handOut()
    }

    /// Clones `source` into the slot and starts the clone: from the saved state it keeps when
    /// `restoring`, otherwise with a cold boot under a fresh identity.
    private func startClone(of source: VMBundle, in slot: Slot, restoring: Bool) async throws -> HeadlessVM {
        let bundle = try home.bundle(named: BundleName.slotBundle(of: slot.name, saved: false))
        slot.current = bundle
        let config = try VMClone.clone(source, to: bundle, keepingSavedState: restoring)
        let vm = try HeadlessVM(bundle: bundle, config: config, userspaceNetwork: userspaceNetwork)
        slot.vm = vm
        // Attached before the guest runs, the display catches the frames it draws then; a serve
        // that can't reach the window server just refuses screenshots later.
        if restoring {
            try await vm.restore()
            try? vm.attachScreen()
            try await vm.resume()
        } else {
            try? vm.attachScreen()
            try await vm.start()
        }
        return vm
    }

    private func handle(_ line: String, _ responder: Responder) {
        let request = try? JSONDecoder().decode(ServeRequest.self, from: Data(line.utf8))
        switch request?.op {
        case "acquire":
            // busy, so the control plane offers the acquire to another Mac.
            guard offering else {
                return responder.finish(ServeResponse(error: Self.notOffering, busy: true).line)
            }
            if request?.pool == true && leaving {
                return responder.finish(ServeResponse(error: "this Mac is leaving the pool", busy: true).line)
            }
            let image: String
            do { image = try self.image(for: request?.image) } catch {
                return responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
            let ofImage = slots(of: image)
            let reasons = ofImage.compactMap { slot in slot.emptyReason.map { "slot \(slot.number) is empty: \($0)" } }
            if reasons.count == ofImage.count {
                return responder.finish(ServeResponse(error: reasons.joined(separator: "; ")).line)
            }
            let lease = request?.idle ?? ServeRequest.defaultLease
            guard lease > 0 else {
                return responder.finish(ServeResponse(error: "idle is a time of a second or more, such as 30m or 4h").line)
            }
            let allow = request?.allow ?? []
            if !allow.isEmpty && !userspaceNetwork {
                return responder.finish(ServeResponse(error: "--allow needs 'paddock serve --userspace'; the NAT network has no allowlist").line)
            }
            // Acquires whose client gave up would otherwise wait here, each holding its
            // connection open, until a slot frees.
            waiting.removeAll { $0.responder.clientHungUp }
            // A cold slot with room counts: the acquire then waits here while it restores.
            let canStart = freeSlot(of: image) != nil || (coldSlot(of: image, at: .now) != nil && roomToStart(image) != nil)
            if request?.wait == false && !(waiting.allSatisfy { $0.image != image } && canStart) {
                return responder.finish(ServeResponse(error: "no warm VM is free on this Mac", busy: true).line)
            }
            waiting.append(Waiting(responder: responder, image: image, allow: allow, pool: request?.pool == true, lease: lease))
            handOut()
            rebalance()
        case "release":
            release(request?.vm, responder)
        case "renew":
            if let (slot, _, current) = use(request?.vm, for: responder) {
                responder.finish(ServeResponse(vm: current.name, idle: slot.lease).line)
            }
        case "exec":
            exec(request?.command, in: request?.vm, responder)
        case "task":
            task(request, responder)
        case "put":
            put(request, responder)
        case "get":
            get(request, responder)
        case "screenshot":
            screenshot(request, responder)
        case "axtree":
            accessibilityTree(of: request?.vm, responder)
        case "input":
            input(request, responder)
        case "status":
            responder.finish(ServeResponse(status: status()).line)
        case "show":
            show(request?.vm, responder)
        case "hide":
            hide(request?.vm, responder)
        case "view":
            view(request?.vm, watch: request?.watch == true, responder)
        case "join":
            join(request, responder)
        case "leave":
            leave(force: request?.force == true, responder)
        case "offer":
            offer(request?.offering, responder)
        default:
            responder.finish(ServeResponse(error: "unknown request: \(line.prefix(200))").line)
        }
    }

    /// A slot with a warm VM of `image` nobody has been given.
    private func freeSlot(of image: String) -> Slot? {
        slots.first { $0.image == image && !$0.assigned && $0.warmAddress != nil && $0.vm != nil }
    }

    /// Gives a warm VM of its image to the acquire that has waited longest for one, once there
    /// are both, with that acquire's list in force on the userspace network. Until then the VM
    /// reaches nothing there.
    private func handOut() {
        guard let index = waiting.firstIndex(where: { freeSlot(of: $0.image) != nil }),
              let slot = freeSlot(of: waiting[index].image),
              let warmAddress = slot.warmAddress, let current = slot.current, let vm = slot.vm else { return }
        let next = waiting.remove(at: index)
        // An acquire stopped while it waited gets nothing: the VM stays warm for the next.
        if next.responder.clientHungUp {
            return handOut()
        }
        let (responder, allow, lease) = (next.responder, next.allow, next.lease)
        if !allow.isEmpty {
            do {
                try vm.allow(allow)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
                // A list paddock-net didn't answer for in time can still land, so the next client
                // gets a fresh VM. One it refused left the VM clean, but a fresh one costs only a
                // restore.
                replaceCurrent(of: slot)
                return handOut()
            }
        }
        slot.assigned = true
        slot.heldByPool = next.pool
        slot.startLease(lease, with: responder)
        print("Slot \(slot.number) assigned: '\(current.name)' at \(warmAddress)"
            + (allow.isEmpty ? "" : ", allowing \(allow.joined(separator: ", "))")
            + ", until it goes \(DurationFormat.lease(lease)) unused")
        // What the VM is, for a client on another Mac, which can't read its config.
        let config = vm.config
        responder.finish(ServeResponse(
            vm: current.name, ip: warmAddress, os: config.kind?.rawValue ?? "macos", screen: config.hasScreen,
            width: config.display.widthInPixels, height: config.display.heightInPixels, idle: lease).line)
    }

    /// Runs a command in a VM this serve handed out, streaming its output to the caller.
    private func exec(_ command: String?, in name: String?, _ responder: Responder) {
        guard let (slot, vm, current) = use(name, for: responder) else { return }
        guard let command, !command.isEmpty else {
            return responder.finish(ServeResponse(error: "exec needs a command").line)
        }
        print("Slot \(slot.number): running a command in '\(current.name)'")
        Task {
            do {
                let status = try await vm.runInGuest(command) { responder.send(ServeResponse(output: $0).line) }
                responder.finish(ServeResponse(exit: status).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Runs a task on a git bundle in a VM this serve handed out; see `HeadlessVM.runTask`.
    private func task(_ request: ServeRequest?, _ responder: Responder) {
        guard let (slot, vm, current) = use(request?.vm, for: responder), let request else { return }
        guard let command = request.command, !command.isEmpty,
              let bundle = request.bundle, bundle.hasPrefix("/"), let result = request.result, result.hasPrefix("/") else {
            return responder.finish(ServeResponse(error: "task needs a command and absolute bundle and result paths").line)
        }
        print("Slot \(slot.number): running a task in '\(current.name)'")
        Task {
            do {
                let outcome = try await vm.runTask(
                    command, bundle: URL(fileURLWithPath: bundle), result: URL(fileURLWithPath: result)
                ) { responder.send(ServeResponse(output: $0).line) }
                responder.finish(ServeResponse(exit: outcome.status, result: outcome.changed ? result : nil).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Copies a file on this Mac into a VM this serve handed out (see HeadlessVM.copyIn).
    private func put(_ request: ServeRequest?, _ responder: Responder) {
        guard let (slot, vm, current) = use(request?.vm, for: responder), let request else { return }
        guard let file = request.file, file.hasPrefix("/"), let name = request.name else {
            return responder.finish(ServeResponse(error: "put needs an absolute file path and the file's name").line)
        }
        print("Slot \(slot.number): copying a file into '\(current.name)'")
        Task {
            do {
                try await vm.copyIn(URL(fileURLWithPath: file), to: request.path ?? "", name: name)
                responder.finish(ServeResponse(exit: 0).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Copies a file out of a VM this serve handed out, to `result` on this Mac.
    private func get(_ request: ServeRequest?, _ responder: Responder) {
        guard let (slot, vm, current) = use(request?.vm, for: responder), let request else { return }
        guard let path = request.path, !path.isEmpty, let result = request.result, result.hasPrefix("/") else {
            return responder.finish(ServeResponse(error: "get needs a path in the VM and an absolute result path").line)
        }
        print("Slot \(slot.number): copying a file out of '\(current.name)'")
        Task {
            do {
                try await vm.copyOut(path, to: URL(fileURLWithPath: result))
                responder.finish(ServeResponse(result: result).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Streams the accessibility tree of the focused app in a VM this serve handed out.
    private func accessibilityTree(of name: String?, _ responder: Responder) {
        guard let (slot, vm, current) = use(name, for: responder) else { return }
        print("Slot \(slot.number): reading the accessibility tree of '\(current.name)'")
        Task {
            do {
                try await vm.accessibilityTree { responder.send(ServeResponse(output: $0).line) }
                responder.finish(ServeResponse(exit: 0).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Sends a click, text, key combinations or a scroll to a VM this serve handed out, through
    /// its virtual pointer and keyboard. Answers once the input is sent, before the guest has acted
    /// on it.
    private func input(_ request: ServeRequest?, _ responder: Responder) {
        guard let (_, vm, current) = use(request?.vm, for: responder), let request else { return }
        Task {
            do {
                guard let action = request.input else { throw PaddockError("input needs an action") }
                // After the requests before it: the MCP server runs an agent's calls side by side.
                try await vm.inputs.run {
                    // A person and an agent sharing one pointer and keyboard would undo each other.
                    // Checked when its turn comes, since a person may have taken the VM meanwhile.
                    guard !vm.isShown else {
                        throw PaddockError("a person has '\(current.name)' on this Mac's screen, so input waits "
                            + "until they hand it back, with paddock hide or by closing its window")
                    }
                    guard !vm.isViewed else {
                        throw PaddockError("a person is driving '\(current.name)' with paddock view, so input waits "
                            + "until they close the view")
                    }
                    switch action.kind {
                    case "click":
                        guard let x = action.x, let y = action.y else { throw PaddockError("click needs x and y") }
                        guard let button = VMScreen.MouseButton(rawValue: action.button ?? "left") else {
                            throw PaddockError("click's button is left or right")
                        }
                        let count = action.count ?? 1
                        guard (1...3).contains(count) else { throw PaddockError("click's count is 1 to 3") }
                        try vm.click(x: x, y: y, button: button, count: count)
                    case "type":
                        guard let text = action.text, (1...10_000).contains(text.count) else {
                            throw PaddockError("type needs text of 1 to 10,000 characters")
                        }
                        try await vm.press(KeyInput.strokes(typing: text))
                    case "key":
                        guard let keys = action.keys, (1...100).contains(keys.count) else {
                            throw PaddockError("key needs 1 to 100 key combinations")
                        }
                        try await vm.press(keys.map(KeyInput.stroke))
                    case "scroll":
                        guard let x = action.x, let y = action.y else { throw PaddockError("scroll needs x and y") }
                        let down = action.down ?? 0, right = action.right ?? 0
                        // A range, not abs(): abs of Int.min traps, which would end serve and every VM in it.
                        guard (-1000...1000).contains(down), (-1000...1000).contains(right) else {
                            throw PaddockError("scroll is at most 1,000 lines")
                        }
                        try vm.scroll(x: x, y: y, down: down, right: right)
                    default:
                        throw PaddockError("input is click, type, key or scroll")
                    }
                }
                responder.finish(ServeResponse(exit: 0).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Saves the screen of a VM this serve handed out as a PNG at the request's result path.
    private func screenshot(_ request: ServeRequest?, _ responder: Responder) {
        guard let (slot, vm, current) = use(request?.vm, for: responder), let request else { return }
        guard let path = request.result, path.hasPrefix("/") else {
            return responder.finish(ServeResponse(error: "screenshot needs an absolute path to save the PNG at").line)
        }
        print("Slot \(slot.number): saving the screen of '\(current.name)'")
        Task {
            do {
                let image = try await vm.screenshot()
                // Encoding takes about 70 ms; keep it off the main actor.
                try await Task.detached { try FrameImage.pngData(image).write(to: URL(fileURLWithPath: path)) }.value
                responder.finish(ServeResponse(result: path).line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    private func release(_ name: String?, _ responder: Responder) {
        guard let (slot, _, current) = use(name, for: responder) else { return }
        responder.finish(ServeResponse(vm: current.name).line)
        print("Slot \(slot.number) released: '\(current.name)'; wiping it"
            + (offering ? "" : ", and the slot stays empty while this Mac doesn't offer VMs"))
        replaceCurrent(of: slot)
    }

    /// Puts a VM this serve handed out on this Mac's screen for a person. Screenshots, the
    /// accessibility tree and commands go on; input from agents and the CLI waits for the hand-back.
    private func show(_ name: String?, _ responder: Responder) {
        guard let (slot, vm, current) = use(name, for: responder) else { return }
        guard !vm.isViewed else {
            return responder.finish(ServeResponse(error: "a person is driving '\(current.name)' with paddock view; it goes on "
                + "screen here once they close the view").line)
        }
        let wasShown = vm.isShown
        do {
            try vm.show(title: "\(current.name): handed to you; close this window to hand it back") { [weak self] in
                self?.handBack(slot, vm, current)
            }
        } catch {
            return responder.finish(ServeResponse(error: error.localizedDescription).line)
        }
        if !wasShown {
            print("Slot \(slot.number): '\(current.name)' is on screen; input from agents waits until it's handed back")
        }
        responder.finish(ServeResponse(vm: current.name).line)
    }

    private func hide(_ name: String?, _ responder: Responder) {
        guard let (slot, vm, current) = use(name, for: responder) else { return }
        handBack(slot, vm, current)
        responder.finish(ServeResponse(vm: current.name).line)
    }

    /// Streams a VM this serve handed out to a person's viewer, here or on another Mac through the
    /// pool, and takes their pointer and keyboard back (see ViewSession). Screenshots, the
    /// accessibility tree and commands go on; input from agents and the CLI waits for the view to close.
    /// A watch takes no input, so agents keep driving, and goes alongside a show or a view.
    private func view(_ name: String?, watch: Bool, _ responder: Responder) {
        guard let (slot, vm, current) = use(name, for: responder) else { return }
        if watch {
            guard vm.watchers < Self.maxWatchers else {
                return responder.finish(ServeResponse(error: "\(Self.maxWatchers) people are already watching '\(current.name)'").line)
            }
        } else {
            guard !vm.isShown else {
                return responder.finish(ServeResponse(error: "a person has '\(current.name)' on this Mac's screen; hand it "
                    + "back with paddock hide first").line)
            }
            guard !vm.isViewed else {
                return responder.finish(ServeResponse(error: "someone is already viewing '\(current.name)'").line)
            }
        }
        let screen: VMScreen
        do {
            screen = try vm.viewScreen()
        } catch {
            return responder.finish(ServeResponse(error: error.localizedDescription).line)
        }
        if watch {
            vm.watchers += 1
            print("Slot \(slot.number): someone is watching '\(current.name)'; input from agents goes on")
        } else {
            vm.isViewed = true
            print("Slot \(slot.number): '\(current.name)' is being viewed; input from agents waits until the view closes")
        }
        let session = ViewSession(screen: screen, responder: responder, watch: watch, stillHandedOut: { [weak self, weak vm] in
            guard let self, let vm else { return false }
            return self.handedOut(current.name)?.1 === vm
        }, onEnd: { [weak vm] reason in
            if watch {
                vm?.watchers -= 1
                print("Slot \(slot.number): a watch of '\(current.name)' closed (\(reason))")
            } else {
                vm?.isViewed = false
                print("Slot \(slot.number): the view of '\(current.name)' closed (\(reason)); input from agents goes through")
            }
        })
        session.start()
    }

    private func handBack(_ slot: Slot, _ vm: HeadlessVM, _ current: VMBundle) {
        guard vm.isShown else { return }
        vm.hide()
        print("Slot \(slot.number): '\(current.name)' is off screen again; input from agents goes through")
    }

    /// The slot that handed out the VM named `name`, with that VM, if one did.
    private func handedOut(_ name: String?) -> (Slot, HeadlessVM, VMBundle)? {
        for slot in slots {
            if let (vm, bundle) = slot.handedOut(name) { return (slot, vm, bundle) }
        }
        return nil
    }

    /// As `handedOut`, for a request that uses the VM: it counts as use until it ends. If no slot
    /// handed the VM out, it answers why, saying so if the VM lapsed.
    private func use(_ name: String?, for responder: Responder) -> (Slot, HeadlessVM, VMBundle)? {
        guard let found = handedOut(name) else {
            let why = lapses.last { $0.vm == name }?.why ?? "'\(name ?? "")' is not a VM this serve has handed out"
            responder.finish(ServeResponse(error: why).line)
            return nil
        }
        found.0.use(by: responder)
        return found
    }

    /// Every 10 s, wipes the VMs handed out that went unused for longer than their lease, whoever
    /// holds them: a holder that died, or one that lost the acquire's answer, never releases them.
    private func watchLeases() {
        Task { [weak self] in
            while let pool = self, !pool.stopping {
                pool.takeBackLapsed()
                try? await Task.sleep(for: .seconds(10))
            }
        }
    }

    private func takeBackLapsed() {
        let now = ContinuousClock.now
        for slot in slots where slot.lapsed(at: now) {
            guard let current = slot.current else { continue }
            let why = "'\(current.name)' lapsed after \(DurationFormat.lease(slot.lease)) unused, and was wiped"
            lapses.append((current.name, why))
            if lapses.count > 100 { lapses.removeFirst() }
            print("Slot \(slot.number): \(why)")
            if slot.heldByPool {
                controlClient?.tellLapsed(current.name, why: why)
            }
            replaceCurrent(of: slot)
        }
    }

    /// Waits for the guest agent to answer over vsock and for the guest's network, and, if the
    /// source has paddock-session, for the helper to answer and loginwindow to finish the login,
    /// so the desktop takes input, or for a desktop Linux VM's agent to say its desktop is up; then returns the guest's address for the workload. Saving the
    /// slot's state any earlier would hand out every restore mid-login. A restored guest still holds the lease it had when its state was
    /// saved, so its lease is found at once, but its network comes back about 1.5 s after its agent.
    private func waitUntilReady(_ vm: HeadlessVM, image: String) async throws -> String {
        guard try await vm.agentVersion(within: Self.timeout) != nil else {
            throw PaddockError("'\(vm.bundle.name)' never answered over vsock; install the guest agent in the golden image")
        }
        guard try await vm.networkReady(within: Self.timeout) else {
            throw PaddockError("'\(vm.bundle.name)' had no IPv4 address and DNS server within \(DurationFormat.short(Self.timeout))")
        }
        if sessionHelpers[image] == nil {
            sessionHelpers[image] = await vm.hasSessionHelper()
        }
        if sessionHelpers[image] == true {
            guard try await vm.sessionHelperVersion(within: Self.sessionTimeout) != nil else {
                throw PaddockError("'\(vm.bundle.name)' has paddock-session installed, but it didn't answer within "
                    + "\(DurationFormat.short(Self.sessionTimeout)); turn on automatic login in the golden image, and boot it once to finish Setup Assistant")
            }
            guard try await vm.desktopReady(within: Self.sessionTimeout) else {
                throw PaddockError("loginwindow in '\(vm.bundle.name)' still covered the screen after "
                    + "\(DurationFormat.short(Self.sessionTimeout)); turn off the screen lock in the golden image")
            }
            // Before the save, so every VM restored from it starts with Finder, not an app with no
            // window, taking the keyboard. macOS has made its choice by the time the desktop is up.
            if let replaced = await vm.bringFinderForward().flatMap(SessionHelper.replacedApp) {
                print("  '\(vm.bundle.name)': macOS left \(replaced) in front, which has no window; brought Finder forward")
            }
        }
        if !vm.config.isMac, vm.config.hasScreen {
            guard try await vm.desktopReady(within: Self.sessionTimeout) else {
                throw PaddockError("'\(vm.bundle.name)' showed no desktop within \(DurationFormat.short(Self.sessionTimeout)); "
                    + "the golden image must log its account in to a desktop by itself, on a kernel that drives the screen "
                    + "and USB input, and not lock it")
            }
        }
        guard let ip = try await vm.leasedAddress(within: Self.timeout) else {
            throw PaddockError("'\(vm.bundle.name)' got no DHCP lease within \(DurationFormat.short(Self.timeout))")
        }
        return ip
    }

    /// Throws the slot's current VM away, with everything its user did. The slot is cold after,
    /// and `rebalance` restores a fresh clone if its image wants one warm and there's room.
    private func replaceCurrent(of slot: Slot) {
        slot.warmAddress = nil
        slot.assigned = false
        slot.heldByPool = false
        slot.work = .stopping
        Task {
            await discardCurrent(of: slot)
            slot.work = nil
            rebalance()
        }
    }

    /// Starts work on slots while this Mac has room, the most needed first:
    /// 1. a VM for each acquire waiting with none on its way;
    /// 2. a saved state for each slot without one;
    /// 3. once every slot has tried to save, warm VMs up to each image's --warm, for the image
    ///    with the fewest first, then in the order the images were given.
    /// The first two stop warm VMs of other images that nobody holds, if that's what makes room.
    /// Called whenever that may change: an acquire, a VM starting or stopping, a wait after a
    /// failure ending.
    private func rebalance() {
        guard !stopping else { return }
        guard offering else {
            for slot in slots where slot.work == nil && slot.vm == nil && !slot.assigned {
                slot.emptyReason = Self.notOffering
            }
            return
        }
        let now = ContinuousClock.now
        for image in images {
            let wanted = waiting.filter { $0.image == image && !$0.responder.clientHungUp }.count
            var coming = warmOrComing(image)
            while coming < wanted, let slot = coldSlot(of: image, at: now), let stops = roomToStart(image) {
                restore(slot, after: stops)
                coming += 1
            }
        }
        for slot in slots where slot.saved == nil && slot.work == nil && slot.vm == nil && ready(slot, at: now) {
            if let stops = roomToStart(slot.image) {
                save(slot, after: stops)
            }
        }
        guard !slots.contains(where: { $0.saved == nil && $0.emptyReason == nil }) else { return }
        while let image = images.filter({ image in
                  warmOrComing(image) < (offered[image]?.warm ?? 0) && coldSlot(of: image, at: now) != nil
                      && roomToStart(image)?.isEmpty == true
              }).min(by: { warmOrComing($0) < warmOrComing($1) }),
              let slot = coldSlot(of: image, at: now) {
            restore(slot)
        }
    }

    /// Warm VMs of `image` nobody holds, and VMs of it restoring.
    private func warmOrComing(_ image: String) -> Int {
        slots(of: image).filter { $0.work == .restoring || ($0.work == nil && !$0.assigned && $0.warmAddress != nil) }.count
    }

    /// A slot of `image` with its saved state and no VM, which nothing is working on.
    private func coldSlot(of image: String, at now: ContinuousClock.Instant) -> Slot? {
        slots.first { slot in
            slot.image == image && slot.saved != nil && slot.current == nil && slot.vm == nil && slot.work == nil
                && !slot.assigned && ready(slot, at: now)
        }
    }

    /// Whether the slot may be tried: it hasn't failed, or its wait after failing is over.
    private func ready(_ slot: Slot, at now: ContinuousClock.Instant) -> Bool {
        guard let reason = slot.emptyReason else { return true }
        return reason != Self.notOffering && (slot.nextTry.map { $0 <= now } ?? true)
    }

    /// The VMs that take this Mac's room: running, or starting.
    private var runningVMs: [ServeRoom.VM] {
        slots.compactMap { slot in
            guard slot.work != nil || slot.vm != nil, let image = offered[slot.image] else { return nil }
            return ServeRoom.VM(slot: slot.number, image: slot.image, cost: image.cost, isMac: image.isMac,
                                idle: slot.work == nil && !slot.assigned && slot.warmAddress != nil)
        }
    }

    /// The warm VMs nobody holds to stop for a VM of `image` to start: none if it fits now; nil
    /// if it doesn't fit even then.
    private func roomToStart(_ image: String) -> [Slot]? {
        guard let offered = offered[image],
              let numbers = room.room(for: image, cost: offered.cost, isMac: offered.isMac, among: runningVMs)
        else { return nil }
        return slots.filter { numbers.contains($0.number) }
    }

    /// Stops a warm VM nobody holds, to make room for another; its slot is cold after.
    private func stopForRoom(_ slot: Slot) -> Task<Void, Never> {
        print("Slot \(slot.number): stopping its warm VM of '\(slot.image)' to make room")
        slot.warmAddress = nil
        slot.work = .stopping
        return Task {
            await discardCurrent(of: slot)
            slot.work = nil
        }
    }

    /// Boots a clone of the slot's image and saves its state, once `stops` have stopped; the
    /// slot is cold after.
    private func save(_ slot: Slot, after stops: [Slot]) {
        slot.work = .saving
        let stopping = stops.map(stopForRoom)
        Task {
            for task in stopping { await task.value }
            do {
                print("Slot \(slot.number): boot a clone of '\(slot.image)' once and save its state")
                try await saveBootedClone(of: try home.bundle(named: slot.image), in: slot)
                slot.emptyReason = nil
                slot.nextTry = nil
                slot.retryWait = .seconds(5)
            } catch {
                await discardCurrent(of: slot)
                failed(slot, error)
            }
            slot.work = nil
            rebalance()
        }
    }

    /// Restores a fresh clone of the slot's saved state until it's warm, once `stops` have
    /// stopped.
    private func restore(_ slot: Slot, after stops: [Slot] = []) {
        slot.work = .restoring
        let stopping = stops.map(stopForRoom)
        Task {
            for task in stopping { await task.value }
            do {
                try await refill(slot)
                slot.nextTry = nil
                slot.retryWait = .seconds(5)
            } catch {
                await discardCurrent(of: slot)
                failed(slot, error)
            }
            slot.work = nil
            rebalance()
        }
    }

    /// Leaves the slot empty with why, to be tried again after a wait that doubles from 5 s up to
    /// 5 minutes, since most failures pass, as a full disk, a Mac that slept or a slow boot do.
    private func failed(_ slot: Slot, _ error: any Error) {
        let wait = slot.retryWait
        slot.emptyReason = error.localizedDescription
        slot.nextTry = .now + wait
        slot.retryWait = min(wait * 2, .seconds(300))
        print("Slot \(slot.number) is empty: \(error.localizedDescription); it tries again in \(DurationFormat.short(wait))")
        Task { [weak self] in
            try? await Task.sleep(for: wait)
            self?.rebalance()
        }
        // Waiting acquires wait on for another slot of their image, unless every one is empty.
        if slots(of: slot.image).allSatisfy({ $0.emptyReason != nil }) {
            answerWaiting(for: slot.image, with: "slot \(slot.number) is empty: \(error.localizedDescription)")
        }
    }

    /// Links this Mac to the control plane at the request's URL without a restart, joining it
    /// first with the request's token; with no token, this Mac must have joined it before.
    private func join(_ request: ServeRequest?, _ responder: Responder) {
        guard let text = request?.url else {
            return responder.finish(ServeResponse(error: "join needs the control plane's URL").line)
        }
        Task {
            do {
                let url = try ControlEnrollment.url(text)
                if let control {
                    guard control.url.absoluteString == url.absoluteString else {
                        throw PaddockError("this Mac is in the pool at \(control.url.absoluteString): paddock leave first")
                    }
                    return responder.finish(ServeResponse(output: "This Mac is already in the pool at \(url.absoluteString)").line)
                }
                let identity = try await ControlEnrollment.identity(control: url, join: request?.token, home: home)
                guard controlClient == nil else { throw PaddockError("this Mac joined another pool meanwhile") }
                link(to: identity)
                responder.finish(ServeResponse(output: "This Mac is joining the pool at \(url.absoluteString) as \(identity.id)").line)
            } catch {
                responder.finish(ServeResponse(error: error.localizedDescription).line)
            }
        }
    }

    /// Closes this Mac's link to its control plane; serve goes on here alone, and can join again
    /// without a token. While the pool holds VMs here it refuses, unless `force`, which wipes them
    /// first and waits for the link's next report, so the control plane forgets them at once.
    private func leave(force: Bool, _ responder: Responder) {
        guard let client = controlClient, let control else {
            return responder.finish(ServeResponse(error: "this Mac isn't in a pool").line)
        }
        guard !leaving else {
            return responder.finish(ServeResponse(error: "this Mac is already leaving the pool").line)
        }
        let held = slots.filter { $0.assigned && $0.heldByPool }
        if !held.isEmpty && !force {
            let names = held.compactMap { $0.current?.name }.joined(separator: ", ")
            return responder.finish(ServeResponse(error: "the pool holds \(names) here: leave once it's released, "
                + "or with --force, which wipes \(held.count == 1 ? "it" : "them")").line)
        }
        leaving = true
        Task {
            for slot in held {
                print("Slot \(slot.number): leaving the pool, so wiping '\(slot.current?.name ?? "")'")
                slot.warmAddress = nil
                slot.assigned = false
                slot.heldByPool = false
                await discardCurrent(of: slot)
                rebalance()
            }
            // The link reports the slots within a second of a change, and the control plane
            // forgets the hand-outs of VMs a report no longer names.
            if !held.isEmpty { try? await Task.sleep(for: .seconds(2)) }
            client.stop()
            controlClient = nil
            self.control = nil
            leaving = false
            print("Left the pool at \(control.url.absoluteString); serve goes on here alone")
            responder.finish(ServeResponse(output: "This Mac left the pool at \(control.url.absoluteString)"
                + (held.isEmpty ? "" : ", and wiped the \(held.count) VM\(held.count == 1 ? "" : "s") it held here")).line)
        }
    }

    /// Starts or stops handing out VMs. Off, warm VMs nobody holds stop, keeping the slots' saved
    /// state, and VMs in use run until they're released; on, the empty slots fill again.
    private func offer(_ on: Bool?, _ responder: Responder) {
        guard let on else {
            return responder.finish(ServeResponse(error: "offer needs on or off").line)
        }
        defer {
            responder.finish(ServeResponse(output: on ? "This Mac offers VMs"
                : "This Mac doesn't offer VMs now; VMs in use run until they're released").line)
        }
        guard on != offering else { return }
        offering = on
        if on {
            print("Offering VMs again: filling the empty slots")
            for slot in slots where slot.emptyReason == Self.notOffering {
                slot.emptyReason = nil
            }
            rebalance()
            return
        }
        print("Not offering VMs: no new hand-outs, and VMs in use run until they're released")
        answerWaiting(with: Self.notOffering)
        // rebalance leaves the slots empty while offering is off; a slot still restoring sees it
        // once it's done, and stops its VM then.
        for slot in slots where slot.warmAddress != nil && !slot.assigned && slot.work == nil {
            replaceCurrent(of: slot)
        }
        rebalance()
    }

    /// Answers the acquires waiting for `image`, or with nil every one, with `error`.
    private func answerWaiting(for image: String? = nil, with error: String) {
        for next in waiting where image == nil || next.image == image {
            next.responder.finish(ServeResponse(error: error).line)
        }
        waiting.removeAll { image == nil || $0.image == image }
    }

    /// Forces the slot's current VM off and deletes its clone.
    private func discardCurrent(of slot: Slot) async {
        await slot.vm?.stop()
        slot.vm = nil
        if let current = slot.current {
            try? FileManager.default.removeItem(at: current.url)
        }
        slot.current = nil
    }

    private func removeSaved(of slot: Slot) {
        if let saved = slot.saved {
            try? FileManager.default.removeItem(at: saved.url)
        }
        slot.saved = nil
    }

    private func shutDown() {
        guard !stopping else { Darwin.exit(130) }
        stopping = true
        print("\nStopping; deleting \(slots.count == 1 ? "slot 1's" : "the slots'") VMs. Press Ctrl-C again to quit now.")
        server?.stop()
        controlClient?.stop()
        answerWaiting(with: "paddock serve stopped")
        Task {
            for slot in slots {
                await discardCurrent(of: slot)
                removeSaved(of: slot)
            }
            Darwin.exit(0)
        }
    }
}
