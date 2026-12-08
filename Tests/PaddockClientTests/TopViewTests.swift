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

    @Test func countsEachImageAcrossTheOnlineMacs() {
        func slot(_ number: Int, _ state: String, _ image: String?) -> ControlLink.SlotReport {
            var slot = ControlLink.SlotReport(number: number, emptyReason: nil, assigned: false, warm: true, vm: nil, image: image)
            slot.state = state
            return slot
        }
        let studio = MacStatus(name: "Studio", image: nil, online: true, usage: nil,
                               slots: [slot(1, "warm", "golden"), slot(2, "assigned", "ubuntu")])
        // A Mac before several images: its slots are its one image's.
        let mini = MacStatus(name: "Mini", image: "golden", online: true, usage: nil,
                             slots: [slot(1, "warm", nil), slot(2, "cold", nil)])
        let gone = MacStatus(name: "Laptop", image: "windows", online: false, usage: nil, slots: [slot(1, "warm", nil)])
        var golden = ImageSlots(image: "golden")
        (golden.warm, golden.cold) = (2, 1)
        var ubuntu = ImageSlots(image: "ubuntu")
        ubuntu.assigned = 1
        #expect(ImageSlots.across([studio, mini, gone]) == [golden, ubuntu])
        #expect(ImageSlots.across([]).isEmpty)
    }

    @Test func listsThisLoginsPoolVMsThenThisMacsOwn() {
        func slot(_ number: Int, _ state: String, _ vm: String?, yours: Bool? = nil, pool: Bool? = nil) -> ControlLink.SlotReport {
            var slot = ControlLink.SlotReport(number: number, emptyReason: nil, assigned: false, warm: true, vm: vm)
            (slot.state, slot.yours, slot.pool, slot.age) = (state, yours, pool, 60)
            return slot
        }
        // The pool: one VM of this login's, one of another client's of the same name, a warm one,
        // and one of this login's on a Mac that went offline.
        let studio = MacStatus(name: "Studio", image: "golden", online: true, usage: nil, slots: [
            slot(1, "assigned", "golden-slot1-a", yours: true), slot(2, "assigned", "golden-slot2-b", yours: false),
            slot(3, "warm", "golden-slot3-c"),
        ])
        let gone = MacStatus(name: "Mini", image: "golden", online: false, usage: nil,
                             slots: [slot(1, "assigned", "golden-slot1-d", yours: true)])
        // This Mac: a hand-out of its own, one that went out through the pool, one from a serve
        // that doesn't say, and a warm one.
        let here = MacStatus(name: "Laptop", image: "ubuntu", online: true, usage: nil, slots: [
            slot(1, "assigned", "ubuntu-slot1-e", pool: false), slot(2, "assigned", "ubuntu-slot2-f", pool: true),
            slot(3, "assigned", "ubuntu-slot3-g"), slot(4, "warm", "ubuntu-slot4-h", pool: false),
        ])
        #expect(HeldVM.list(pool: [studio, gone], thisMac: here) == [
            HeldVM(vm: "golden-slot1-a", image: "golden", mac: "Studio", age: 60, local: false),
            HeldVM(vm: "ubuntu-slot1-e", image: "ubuntu", mac: "Laptop", age: 60, local: true),
        ])
        #expect(HeldVM.list(pool: nil, thisMac: nil).isEmpty)
    }

    @Test func agesReadShort() {
        #expect(TopView.age(8) == "8s")
        #expect(TopView.age(252) == "4m 12s")
        #expect(TopView.age(7500) == "2h 05m")
    }
}
