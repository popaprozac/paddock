import Foundation
import Testing
@testable import PaddockCore

@Suite struct UsageTests {
    @Test func cpuIsTheShareOfTimeAndNoneWithoutTime() {
        #expect(UsageSampler.percent(50, of: 200) == 25)
        #expect(UsageSampler.percent(3, of: 1) == 300)  // a VM busy on three cores
        #expect(UsageSampler.percent(5, of: 0) == nil)
    }

    @Test func aVMIsKnownByItsBundlesDiskImage() {
        let folder = "/Users/me/.paddock/vms"
        #expect(UsageSampler.vmName(openFile: "\(folder)/golden-slot1-abc/disk.img", in: folder) == "golden-slot1-abc")
        #expect(UsageSampler.vmName(openFile: "\(folder)/golden-slot1-abc/disk.img", in: folder + "/") == "golden-slot1-abc")
        #expect(UsageSampler.vmName(openFile: "\(folder)/golden-slot1-abc/aux.img", in: folder) == nil)
        #expect(UsageSampler.vmName(openFile: "\(folder)/a/b/disk.img", in: folder) == nil)
        #expect(UsageSampler.vmName(openFile: "/Volumes/Other/vms/x/disk.img", in: folder) == nil)
    }

    @Test func pressureLevelsReadAsMacOSNamesThem() {
        #expect(UsageSampler.pressure(level: 1) == "normal")
        #expect(UsageSampler.pressure(level: 2) == "warn")
        #expect(UsageSampler.pressure(level: 4) == "critical")
    }

    @Test func samplesThisMac() async throws {
        let empty = try TemporaryDirectory()
        let sampler = UsageSampler()
        let first = sampler.sample(vms: empty.url, diskFree: 42)
        #expect(first.mac.cpu == nil)
        #expect(first.mac.memoryTotal == ProcessInfo.processInfo.physicalMemory)
        #expect(first.mac.memoryUsed > 0 && first.mac.memoryUsed <= first.mac.memoryTotal)
        #expect(["normal", "warn", "critical"].contains(first.mac.pressure))
        #expect(first.mac.diskFree == 42)
        #expect(first.vms.isEmpty)
        try await Task.sleep(for: .milliseconds(200))
        let cpu = try #require(sampler.sample(vms: empty.url, diskFree: nil).mac.cpu)
        #expect(cpu >= 0 && cpu <= 100)
    }
}

@Suite struct HostMemoryTests {
    @Test func aVMCostsItsMacMoreThanItsMemory() {
        #expect(VMSizing.hostMemory(for: 8 << 30) == 14_602_888_806)  // 13.6 GB, as measured
        #expect(VMSizing.hostMemory(for: 4 << 30, linux: true) == 4_939_212_390)  // 4.6 GB, Ubuntu's as measured
        #expect(VMSizing.hostMemory(for: 4 << 30, linux: true, desktop: true) == 6_871_947_673)  // GNOME's 6.3 GB
        #expect(VMSizing.hostMemory(for: 8 << 30, desktop: true) == 14_602_888_806)  // macOS's has a screen anyway
    }

    @Test func pressureLevelsCompare() {
        let usage = { (pressure: String) in
            MacUsage(cpu: nil, memoryUsed: 0, memoryTotal: 0, pressure: pressure, thermal: "nominal", diskFree: nil)
        }
        #expect(usage("normal").pressureLevel == 0)
        #expect(usage("warn").pressureLevel == 1)
        #expect(usage("critical").pressureLevel == 2)
    }
}
