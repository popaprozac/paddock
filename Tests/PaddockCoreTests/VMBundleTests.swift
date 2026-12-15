import Foundation
import Testing
import Virtualization
@testable import PaddockCore

@Suite struct BundleNameTests {
    @Test(arguments: ["golden", "ci-runner_1.2", "macOS27"])
    func acceptsSimpleNames(_ name: String) throws {
        try BundleName.validate(name)
    }

    @Test(arguments: ["", "a/b", "..", ".hidden", "with space", String(repeating: "x", count: 65)])
    func rejectsUnsafeNames(_ name: String) {
        #expect(throws: PaddockError.self) { try BundleName.validate(name) }
    }
}

@Suite struct PaddockHomeTests {
    @Test func usesPaddockHomeWhenSet() {
        let home = PaddockHome.fromEnvironment(["PADDOCK_HOME": "/Volumes/Fast/paddock", "HOME": "/Users/me"])
        #expect(home.root.path == "/Volumes/Fast/paddock")
        #expect(home.vmsDirectory.path == "/Volumes/Fast/paddock/vms")
        #expect(home.ipswCacheDirectory.path == "/Volumes/Fast/paddock/cache/ipsw")
    }

    @Test func defaultsToDotPaddockInHome() {
        let home = PaddockHome.fromEnvironment(["HOME": "/Users/me"])
        #expect(home.root.path == "/Users/me/.paddock")
    }

    @Test func resolvesBundlesByName() throws {
        let home = PaddockHome(root: URL(fileURLWithPath: "/tmp/p"))
        let bundle = try home.bundle(named: "golden")
        #expect(bundle.url.path == "/tmp/p/vms/golden")
        #expect(bundle.diskURL.lastPathComponent == "disk.img")
        #expect(bundle.auxiliaryStorageURL.lastPathComponent == "aux.img")
        #expect(bundle.configURL.lastPathComponent == "config.json")
        #expect(throws: PaddockError.self) { try home.bundle(named: "../etc") }
    }
}

@Suite struct VMConfigTests {
    static let sample = VMConfig(
        hardwareModel: Data([1, 2, 3, 4]),
        machineIdentifier: Data([5, 6, 7, 8]),
        macAddress: "12:34:56:78:9a:bc",
        cpuCount: 4,
        memorySize: 8 << 30,
        diskSize: 80 << 30,
        display: .init(widthInPixels: 1920, heightInPixels: 1200, pixelsPerInch: 80),
        os: .init(version: "27.1", build: "27B100")
    )

    static let linuxSample = VMConfig(
        kind: .linux,
        hardwareModel: Data(),
        machineIdentifier: VZGenericMachineIdentifier().dataRepresentation,
        macAddress: "12:34:56:78:9a:bd",
        cpuCount: 4,
        memorySize: 4 << 30,
        diskSize: 16 << 30
    )

    /// Every config.json from before Linux VMs has no kind, and is macOS.
    @Test func readsAConfigWithoutAKindAsMacOS() throws {
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url)
        try bundle.writeConfig(Self.sample)
        #expect(!(try String(contentsOf: bundle.configURL, encoding: .utf8)).contains("kind"))
        #expect(try bundle.readConfig().isLinux == false)
    }

    @Test func keepsALinuxVMsKind() throws {
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url)
        try bundle.writeConfig(Self.linuxSample)
        #expect((try String(contentsOf: bundle.configURL, encoding: .utf8)).contains("\"kind\" : \"linux\""))
        #expect(try bundle.readConfig() == Self.linuxSample)
    }

    /// Only a Linux VM with a desktop has a screen among Linux VMs; config.json keeps the flag,
    /// and a headless config doesn't mention it.
    @Test func knowsWhichVMsHaveAScreen() throws {
        var desktop = Self.linuxSample
        desktop.desktop = true
        #expect(Self.sample.hasScreen && !Self.linuxSample.hasScreen && desktop.hasScreen)
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url)
        try bundle.writeConfig(desktop)
        #expect(try bundle.readConfig() == desktop)
        try bundle.writeConfig(Self.linuxSample)
        #expect(!(try String(contentsOf: bundle.configURL, encoding: .utf8)).contains("desktop"))
    }

    @Test func roundTripsThroughBundle() throws {
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url)
        try bundle.writeConfig(Self.sample)
        #expect(try bundle.readConfig() == Self.sample)
    }

    @Test func storesBinaryFieldsAsBase64() throws {
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url)
        try bundle.writeConfig(Self.sample)
        let json = try String(contentsOf: bundle.configURL, encoding: .utf8)
        #expect(json.contains("\"hardwareModel\" : \"AQIDBA==\""))
    }

    @Test func missingConfigIsAClearError() throws {
        let tmp = try TemporaryDirectory()
        let bundle = VMBundle(url: tmp.url.appendingPathComponent("nope"))
        #expect(throws: PaddockError.self) { try bundle.readConfig() }
    }
}

@Suite struct SlotBundleNameTests {
    @Test func knowsServesSlotBundlesFromVMsSomeoneNamed() {
        #expect(BundleName.isSlotBundle("golden-slot1-d07d90-a903d8", of: "golden"))
        #expect(BundleName.isSlotBundle("golden-slot1-d07d90-saved", of: "golden"))
        #expect(BundleName.isSlotBundle("golden-slot12-d07d90-a903d8", of: "golden"))
        #expect(BundleName.isSlotBundle("ci-clt-slot1-022c52-a79a54", of: "ci-clt"))
        #expect(!BundleName.isSlotBundle("golden", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden-slot1-mytest", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden-slot1-d07d90", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden-slot1-D07D90-saved", of: "golden"))
    }

    /// The names serve gives a slot's bundles are ones a later serve knows to delete, and valid
    /// bundle names, even for a source name as long as one can be.
    /// Set Up serve offers the VMs in vms/ but not serve's slots' bundles.
    @Test func listsImagesWithoutSlotBundles() {
        let names = ["windows-slot2-c09765-4052e1", "ubuntu-desktop", "windows", "ubuntu-desktop-slot1-c47564-saved", "mine"]
        #expect(BundleName.images(among: names) == ["mine", "ubuntu-desktop", "windows"])
        #expect(BundleName.images(among: []) == [])
    }

    @Test func slotBundleNamesAreOnesServeKnows() throws {
        for source in ["golden", String(repeating: "s", count: 64)] {
            let stem = BundleName.slotStem(12, of: source)
            for saved in [true, false] {
                let name = BundleName.slotBundle(of: stem, saved: saved)
                #expect(BundleName.isSlotBundle(name, of: source))
                try BundleName.validate(name)
            }
        }
        #expect(!BundleName.isSlotBundle("golden-slot0-d07d90-saved", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden-slot01-d07d90-saved", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden-slot1-d07d90-a903d8-copy", of: "golden"))
        #expect(!BundleName.isSlotBundle("ci-clt-slot1-022c52-a79a54", of: "golden"))
        #expect(!BundleName.isSlotBundle("golden2-slot1-d07d90-saved", of: "golden"))
    }
}
