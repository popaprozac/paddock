import Foundation

/// One Mac as `paddock top` shows it: what its serve reports, from the Mac itself or through the
/// control plane.
public struct MacStatus: Codable, Equatable, Sendable {
    public var name: String
    public var image: String?
    public var online: Bool
    public var usage: MacUsage?  // none until serve has sampled twice, or while the Mac is offline
    public var slots: [ControlLink.SlotReport]
    // This Mac's own status only; older serves leave them out.
    public var offering: Bool?  // whether serve hands out VMs (paddock offer)
    public var control: String? // the pool's URL, while this Mac is in one
    public var linked: Bool?    // in a pool: whether its link is up now

    public init(name: String, image: String?, online: Bool, usage: MacUsage?, slots: [ControlLink.SlotReport],
                offering: Bool? = nil, control: String? = nil, linked: Bool? = nil) {
        self.name = name
        self.image = image
        self.online = online
        self.usage = usage
        self.slots = slots
        self.offering = offering
        self.control = control
        self.linked = linked
    }
}

/// One image's slots on a Mac, counted by state, as the menu bar app shows them.
public struct ImageSlots: Equatable, Sendable {
    public var image: String
    public var warm = 0, assigned = 0, cold = 0, held = 0, preparing = 0, empty = 0

    public init(image: String) {
        self.image = image
    }
}

extension MacStatus {
    /// Its slots by image, in the order the images first appear. A slot from a Mac before several
    /// images names none: it counts for the Mac's one image.
    public var imageSlots: [ImageSlots] {
        var counts: [ImageSlots] = []
        for slot in slots {
            let image = slot.image ?? self.image ?? "-"
            if !counts.contains(where: { $0.image == image }) { counts.append(ImageSlots(image: image)) }
            let index = counts.firstIndex { $0.image == image }!
            switch slot.state {
            case "warm": counts[index].warm += 1
            case "assigned": counts[index].assigned += 1
            case "cold": counts[index].cold += 1
            case "held": counts[index].held += 1
            case "preparing": counts[index].preparing += 1
            default: counts[index].empty += 1
            }
        }
        return counts
    }
}

extension ImageSlots {
    /// Each image's slots across the online Macs, in the order the images first appear: what the
    /// menu bar app offers a new VM of.
    public static func across(_ macs: [MacStatus]) -> [ImageSlots] {
        // A slot that names no image is its own Mac's one image, as in imageSlots.
        let slots = macs.filter(\.online).flatMap { mac in
            mac.slots.map { slot in
                var slot = slot
                slot.image = slot.image ?? mac.image
                return slot
            }
        }
        return MacStatus(name: "", image: nil, online: true, usage: nil, slots: slots).imageSlots
    }
}

/// A VM this Mac's user holds, as the menu bar app lists it: one the pool handed to this login,
/// on any Mac, or one handed out on this Mac without the pool.
public struct HeldVM: Equatable, Sendable, Identifiable {
    public var vm: String
    public var image: String
    public var mac: String
    public var age: Int?     // seconds since it was handed out
    public var local: Bool   // handed out on this Mac, not through the pool: the CLI needs --local
    public var id: String { vm }

    /// This login's VMs in `pool`, then this Mac's own hand-outs. A local slot that went out through
    /// the pool, or that doesn't say (a serve before the flag), is left out: it may be another
    /// client's, which a local release would take away.
    public static func list(pool: [MacStatus]?, thisMac: MacStatus?) -> [HeldVM] {
        func held(on mac: MacStatus, local: Bool, where mine: (ControlLink.SlotReport) -> Bool) -> [HeldVM] {
            mac.slots.compactMap { slot in
                guard slot.state == "assigned", let vm = slot.vm, mine(slot) else { return nil }
                return HeldVM(vm: vm, image: slot.image ?? mac.image ?? "-", mac: mac.name, age: slot.age, local: local)
            }
        }
        let pooled = (pool ?? []).filter(\.online).flatMap { held(on: $0, local: false) { $0.yours == true } }
        let local = thisMac.map { held(on: $0, local: true) { $0.pool == false } } ?? []
        return pooled + local
    }
}

/// `paddock top`'s screen, as lines: a summary, then a row per Mac, then a row per slot.
public enum TopView {
    public static func lines(of macs: [MacStatus], from source: String, waiting: Int? = nil, width: Int) -> [String] {
        let slots = macs.filter(\.online).flatMap(\.slots)
        var counts = ["warm", "assigned", "cold", "held", "preparing", "empty"].compactMap { state -> String? in
            let count = slots.filter { $0.state == state }.count
            return count == 0 ? nil : "\(count) \(state)"
        }
        if let waiting, waiting > 0 {
            counts.append("\(waiting) waiting")
        }
        let summary = (["paddock top", source, macs.count == 1 ? "1 Mac" : "\(macs.count) Macs"] + counts)
            .joined(separator: " · ")
        let macRows = [["MAC", "CPU", "MEMORY", "PRESSURE", "DISK FREE", "THERMAL"]] + macs.map(row)
        var slotRows = [["MAC", "SLOT", "IMAGE", "STATE", "VM", "HELD BY", "FOR", "CPU", "MEMORY"]]
        for mac in macs where mac.online {
            slotRows += mac.slots.map { row($0, on: mac) }
        }
        let screen = [summary, ""] + columns(macRows) + [""] + columns(slotRows)
        return screen.map { String($0.prefix(max(width, 20))) }
    }

    static func row(_ mac: MacStatus) -> [String] {
        guard mac.online else { return [mac.name, "offline", "-", "-", "-", "-"] }
        guard let usage = mac.usage else { return [mac.name, "-", "-", "-", "-", "-"] }
        let used = String(format: "%.1f", Double(usage.memoryUsed) / Double(1 << 30))
        let memory = used + "/" + ByteFormat.memory(usage.memoryTotal)
        return [mac.name, percent(usage.cpu), memory, usage.pressure, usage.diskFree.map(disk) ?? "-", usage.thermal]
    }

    static func row(_ slot: ControlLink.SlotReport, on mac: MacStatus) -> [String] {
        let vm: String = slot.vm ?? slot.reason ?? "-"
        let since: String = slot.age.map(age) ?? "-"
        let memory: String = slot.usage.map { ByteFormat.memory($0.memory) } ?? "-"
        return [mac.name, String(slot.number), slot.image ?? mac.image ?? "-", slot.state, vm, slot.holder ?? "-", since,
                percent(slot.usage?.cpu), memory]
    }

    static func percent(_ value: Double?) -> String {
        value.map { "\(Int($0.rounded()))%" } ?? "-"
    }

    /// Free disk in decimal units, as Finder counts it: "180.3 GB" or "1.2 TB".
    static func disk(_ bytes: UInt64) -> String {
        bytes >= 1_000_000_000_000 ? String(format: "%.1f TB", Double(bytes) / 1e12) : ByteFormat.gigabytes(Int64(bytes))
    }

    /// "8s", "4m 12s" or "2h 05m".
    public static func age(_ seconds: Int) -> String {
        switch seconds {
        case ..<60: "\(seconds)s"
        case ..<3600: "\(seconds / 60)m \(seconds % 60)s"
        default: "\(seconds / 3600)h " + String(format: "%02dm", seconds % 3600 / 60)
        }
    }

    /// Rows as columns two spaces apart, the last one unpadded.
    static func columns(_ rows: [[String]]) -> [String] {
        let widths = (0..<(rows.first?.count ?? 0)).map { index in rows.map { $0[index].count }.max() ?? 0 }
        return rows.map { row in
            zip(row, widths).enumerated().map { index, cell in
                index == row.count - 1 ? cell.0 : cell.0.padding(toLength: cell.1, withPad: " ", startingAt: 0)
            }.joined(separator: "  ")
        }
    }
}
