/// What runs at once on a Mac that serves: VMs whose costs together fit its memory budget, each
/// counted as VMSizing.hostMemory counts it, and at most two macOS VMs, as macOS allows. One VM can
/// always run, whatever it costs, as serve ran before it had a budget.
struct ServeRoom {
    static let macOSLimit = 2
    let budget: UInt64

    /// A VM that runs, or is starting.
    struct VM: Equatable {
        var slot: Int  // its slot's number
        var image: String
        var cost: UInt64
        var isMac: Bool
        var idle: Bool  // warm and held by nobody, so it can stop to make room
    }

    func fits(cost: UInt64, isMac: Bool, beside running: [VM]) -> Bool {
        if isMac && running.filter(\.isMac).count >= Self.macOSLimit { return false }
        return running.isEmpty || running.reduce(0) { $0 + $1.cost } + cost <= budget
    }

    /// The slots of the idle VMs to stop so that a VM of `image` fits beside `running`: none if it
    /// fits already, otherwise idle VMs of other images, from the image with the most of them
    /// first, until it fits. Nil if stopping them all isn't enough, so none need stop for nothing.
    func room(for image: String, cost: UInt64, isMac: Bool, among running: [VM]) -> [Int]? {
        var running = running
        var stopped: [Int] = []
        while !fits(cost: cost, isMac: isMac, beside: running) {
            // When macOS's limit is what's full, only stopping a macOS VM helps.
            let macFull = isMac && running.filter(\.isMac).count >= Self.macOSLimit
            let idle = running.filter { $0.idle && $0.image != image && (!macFull || $0.isMac) }
            let counts = Dictionary(grouping: idle, by: \.image).mapValues(\.count)
            guard let victim = idle.max(by: { (counts[$0.image] ?? 0, $0.cost) < (counts[$1.image] ?? 0, $1.cost) }) else {
                return nil
            }
            running.removeAll { $0.slot == victim.slot }
            stopped.append(victim.slot)
        }
        return stopped
    }
}
