import Testing
@testable import paddock

/// What runs at once while serve has several images: the memory budget, macOS's two VMs, and
/// which idle VMs stop to make room.
@Suite struct ServeRoomTests {
    let room = ServeRoom(budget: 28 << 30)
    let mac: UInt64 = 13_958_643_712  // an 8 GB macOS VM, at 1.7 times
    let linux: UInt64 = 4_939_212_390  // a 4 GB Linux VM, at 1.15 times

    func vm(_ slot: Int, _ image: String, idle: Bool = true) -> ServeRoom.VM {
        image == "golden" ? .init(slot: slot, image: image, cost: mac, isMac: true, idle: idle)
            : .init(slot: slot, image: image, cost: linux, isMac: false, idle: idle)
    }

    @Test func fitsTheBudgetAndMacOSsLimit() {
        #expect(room.fits(cost: mac, isMac: true, beside: [vm(1, "golden")]), "two 8 GB macOS VMs fit 28 GB")
        #expect(!room.fits(cost: linux, isMac: false, beside: [vm(1, "golden"), vm(2, "golden")]))
        #expect(!ServeRoom(budget: 1 << 40).fits(cost: mac, isMac: true, beside: [vm(1, "golden"), vm(2, "golden")]),
                "macOS runs two macOS VMs at most, whatever the memory")
        #expect(ServeRoom(budget: 1 << 40).fits(cost: linux, isMac: false, beside: [vm(1, "golden"), vm(2, "golden")]))
        #expect(ServeRoom(budget: 0).fits(cost: mac, isMac: true, beside: []), "one VM always runs")
    }

    @Test func stopsIdleVMsOfOtherImagesOnlyWhenThatMakesRoom() {
        #expect(room.room(for: "ubuntu", cost: linux, isMac: false, among: [vm(1, "golden")]) == [])
        // Two warm macOS VMs fill 28 GB: one stops for a Linux VM.
        #expect(room.room(for: "ubuntu", cost: linux, isMac: false, among: [vm(1, "golden"), vm(2, "golden")])?.count == 1)
        // Held VMs never stop, so there's no room, and nothing stops for nothing.
        #expect(room.room(for: "ubuntu", cost: linux, isMac: false,
                          among: [vm(1, "golden", idle: false), vm(2, "golden", idle: false)]) == nil)
        // An idle VM of the image asked for is the one to hand out, not to stop.
        #expect(room.room(for: "golden", cost: mac, isMac: true, among: [vm(1, "golden"), vm(2, "golden")]) == nil)
    }

    @Test func stopsFromTheImageWithTheMostIdleFirst() {
        let running = [vm(1, "debian"), vm(2, "ubuntu"), vm(3, "ubuntu"), vm(4, "ubuntu"), vm(5, "debian", idle: false)]
        // Room for the macOS VM once two of the five Linux VMs stop: both ubuntu's, which has three idle.
        let tight = ServeRoom(budget: 3 * linux + mac)
        #expect(tight.room(for: "golden", cost: mac, isMac: true, among: running) == [2, 3])
    }

    @Test func macOSsLimitStopsOnlyAMacOSVM() {
        let big = ServeRoom(budget: 1 << 40)
        let running = [vm(1, "ubuntu"), vm(2, "ubuntu"), .init(slot: 3, image: "sonoma", cost: mac, isMac: true, idle: true),
                       vm(4, "golden", idle: false)]
        #expect(big.room(for: "golden", cost: mac, isMac: true, among: running) == [3])
    }
}
