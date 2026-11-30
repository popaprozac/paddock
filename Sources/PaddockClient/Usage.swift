import Foundation

/// What this Mac uses right now, measured on the host.
public struct MacUsage: Codable, Equatable, Sendable {
    public var cpu: Double?          // percent of the whole Mac's CPU since the last sample
    public var memoryUsed: UInt64    // bytes: app memory, wired and compressed, as Activity Monitor counts it
    public var memoryTotal: UInt64
    public var pressure: String      // macOS's memory pressure: normal, warn or critical
    public var thermal: String       // nominal, fair, serious or critical
    public var diskFree: UInt64?     // bytes free on the volume VMs are cloned to

    /// The pressure as a level to compare: 0 normal, 1 warn, 2 critical.
    public var pressureLevel: Int {
        ["warn": 1, "critical": 2][pressure] ?? 0
    }

    public init(cpu: Double?, memoryUsed: UInt64, memoryTotal: UInt64, pressure: String, thermal: String,
                diskFree: UInt64?) {
        self.cpu = cpu
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.pressure = pressure
        self.thermal = thermal
        self.diskFree = diskFree
    }
}

/// What one VM costs this Mac: its Virtualization.framework process, measured on the host, so
/// nothing is asked of the guest and nothing it does can change the numbers.
public struct VMUsage: Codable, Equatable, Sendable {
    public var cpu: Double?   // percent of one core since the last sample, as top shows it
    public var memory: UInt64 // the process's memory footprint, in bytes: the guest's memory and the VM's own

    public init(cpu: Double?, memory: UInt64) {
        self.cpu = cpu
        self.memory = memory
    }
}
