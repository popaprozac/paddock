import Testing
@testable import PaddockClient

@Suite struct TopViewTests {
    @Test func topShowsEachMacThenEachSlot() {
        let usage = MacUsage(cpu: 23.4, memoryUsed: 21 << 30, memoryTotal: 36 << 30, pressure: "normal",
                             thermal: "nominal", diskFree: 1_234_000_000_000)
        var assigned = ControlLink.SlotReport(number: 1, emptyReason: nil, assigned: true, warm: true, vm: "golden-slot1-a")
        assigned.age = 252
        assigned.usage = VMUsage(cpu: 112, memory: 13_958_643_712)
        assigned.holder = "zach on Studio"
        let preparing = ControlLink.SlotReport(number: 2, emptyReason: nil, assigned: false, warm: false, vm: "ubuntu-slot2-b",
                                               image: "ubuntu")
        let studio = MacStatus(name: "Studio", image: "golden", online: true, usage: usage, slots: [assigned, preparing])
        let laptop = MacStatus(name: "Laptop", image: "golden", online: false, usage: nil, slots: [])
        let lines = TopView.lines(of: [studio, laptop], from: "the pool", waiting: 2, width: 200)
        #expect(lines[0] == "paddock top · the pool · 2 Macs · 1 assigned · 1 preparing · 2 waiting")
        #expect(lines[2].hasPrefix("MAC "))
        #expect(lines[3] == "Studio  23%      21.0/36.0 GB  normal    1.2 TB     nominal")
        #expect(lines[4] == "Laptop  offline  -             -         -          -")
        // A slot from a Mac before several images names none: it's the Mac's one image.
        #expect(lines[7] == "Studio  1     golden  assigned   golden-slot1-a  zach on Studio  4m 12s  112%  13.0 GB")
        #expect(lines[8] == "Studio  2     ubuntu  preparing  ubuntu-slot2-b  -               -       -     -")
        #expect(TopView.lines(of: [studio], from: "x", waiting: 0, width: 200)[0] == "paddock top · x · 1 Mac · 1 assigned · 1 preparing")
        #expect(TopView.lines(of: [studio], from: "x", width: 30).allSatisfy { $0.count <= 30 })
    }

    @Test func countsEachImagesSlotsByState() {
        func slot(_ number: Int, _ state: String, _ image: String?) -> ControlLink.SlotReport {
            var slot = ControlLink.SlotReport(number: number, emptyReason: nil, assigned: false, warm: true, vm: nil, image: image)
            slot.state = state
            return slot
        }
        let mac = MacStatus(name: "Studio", image: nil, online: true, usage: nil, slots: [
            slot(1, "warm", "golden"), slot(2, "assigned", "golden"), slot(3, "cold", "ubuntu"),
            slot(4, "held", "ubuntu"), slot(5, "preparing", "golden"), slot(6, "empty", "ubuntu"),
        ])
        var golden = ImageSlots(image: "golden")
        (golden.warm, golden.assigned, golden.preparing) = (1, 1, 1)
        var ubuntu = ImageSlots(image: "ubuntu")
        (ubuntu.cold, ubuntu.held, ubuntu.empty) = (1, 1, 1)
        #expect(mac.imageSlots == [golden, ubuntu])
        // A Mac before several images names its one image only in its hello.
        let older = MacStatus(name: "Mini", image: "golden", online: true, usage: nil, slots: [slot(1, "warm", nil)])
        #expect(older.imageSlots.map(\.image) == ["golden"])
        #expect(MacStatus(name: "Empty", image: nil, online: true, usage: nil, slots: []).imageSlots.isEmpty)
    }

    @Test func agesReadShort() {
        #expect(TopView.age(8) == "8s")
        #expect(TopView.age(252) == "4m 12s")
        #expect(TopView.age(7500) == "2h 05m")
    }
}
