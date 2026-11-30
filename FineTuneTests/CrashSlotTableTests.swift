// FineTuneTests/CrashSlotTableTests.swift
// Pure bookkeeping tests; no signal handlers are installed.
import Testing
import AudioToolbox
import Foundation
@testable import FineTune

@Suite("CrashSlotTable")
struct CrashSlotTableTests {
    private func checkAdd(_ t: inout CrashSlotTable, _ id: AudioObjectID, kind: CrashSlotKind, expect: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let ok = t.add(id, kind: kind)
        #expect(ok == expect, sourceLocation: sourceLocation)
    }

    private func checkRemove(_ t: inout CrashSlotTable, _ id: AudioObjectID, kind: CrashSlotKind, expect: Bool, sourceLocation: SourceLocation = #_sourceLocation) {
        let ok = t.remove(id, kind: kind)
        #expect(ok == expect, sourceLocation: sourceLocation)
    }

    private func withTable(capacity: Int = 8, _ body: (inout CrashSlotTable) -> Void) {
        let mem = UnsafeMutablePointer<CrashSlot>.allocate(capacity: capacity)
        defer { mem.deallocate() }
        var table = CrashSlotTable(slots: mem, capacity: capacity)
        body(&table)
    }

    @Test("Aggregates are destroyed before taps regardless of insertion order")
    func order() {
        withTable { t in
            checkAdd(&t, 1, kind: .tap, expect: true)
            checkAdd(&t, 2, kind: .aggregate, expect: true)
            checkAdd(&t, 3, kind: .tap, expect: true)
            checkAdd(&t, 4, kind: .aggregate, expect: true)
            let order = t.destructionOrder()
            #expect(order.map(\.id) == [2, 4, 1, 3])
            #expect(order.map(\.kind) == [.aggregate, .aggregate, .tap, .tap])
        }
    }

    @Test("Same id as aggregate and as tap are distinct entries")
    func kindsDistinct() {
        withTable { t in
            checkAdd(&t, 5, kind: .aggregate, expect: true)
            checkAdd(&t, 5, kind: .tap, expect: true)
            checkRemove(&t, 5, kind: .tap, expect: true)
            #expect(t.contains(5, kind: .aggregate))
            #expect(!t.contains(5, kind: .tap))
        }
    }

    @Test("Remove swaps with last and keeps the rest")
    func remove() {
        withTable { t in
            for i in 1...4 { _ = t.add(AudioObjectID(i), kind: .tap) }
            checkRemove(&t, 2, kind: .tap, expect: true)
            #expect(t.count == 3)
            #expect(Set(t.destructionOrder().map(\.id)) == [1, 3, 4])
            checkRemove(&t, 2, kind: .tap, expect: false)
            checkRemove(&t, 1, kind: .aggregate, expect: false)
        }
    }

    @Test("Full table refuses without corrupting")
    func full() {
        withTable(capacity: 2) { t in
            checkAdd(&t, 1, kind: .tap, expect: true)
            checkAdd(&t, 2, kind: .tap, expect: true)
            checkAdd(&t, 3, kind: .tap, expect: false)
            #expect(t.count == 2)
            checkRemove(&t, 1, kind: .tap, expect: true)
            checkAdd(&t, 3, kind: .tap, expect: true)
        }
    }

    @Test("The unknown object id is never stored")
    func unknownRejected() {
        withTable { t in
            checkAdd(&t, AudioObjectID(kAudioObjectUnknown), kind: .aggregate, expect: false)
            #expect(t.count == 0)
        }
    }

    @Test("Design capacity: 128 mixed entries fit")
    func capacity128() {
        withTable(capacity: 128) { t in
            for i in 1...128 { checkAdd(&t, AudioObjectID(i), kind: i % 2 == 0 ? .tap : .aggregate, expect: true) }
            checkAdd(&t, 999, kind: .tap, expect: false)
            let order = t.destructionOrder()
            #expect(order.count == 128)
            #expect(order.prefix(64).allSatisfy { $0.kind == .aggregate })
        }
    }

    @Test("Duplicate adds are both kept and removed one at a time")
    func duplicates() {
        withTable { t in
            checkAdd(&t, 9, kind: .tap, expect: true)
            checkAdd(&t, 9, kind: .tap, expect: true)
            checkRemove(&t, 9, kind: .tap, expect: true)
            #expect(t.contains(9, kind: .tap))
            checkRemove(&t, 9, kind: .tap, expect: true)
            #expect(!t.contains(9, kind: .tap))
        }
    }

    @Test("Removing an entry leaves no stale slot a signal handler could act on")
    func noStaleSlots() {
        withTable { t in
            for i in 1...3 { _ = t.add(AudioObjectID(i), kind: i == 2 ? .aggregate : .tap) }
            checkRemove(&t, 3, kind: .tap, expect: true)   // last entry
            checkRemove(&t, 1, kind: .tap, expect: true)   // swapped with last
            #expect(t.count == 1)
            // Everything at or beyond `count` is zeroed, and the live prefix holds only id 2.
            #expect(t.slots[0].id == 2 && t.slots[0].kind == CrashSlotKind.aggregate.rawValue)
            for i in 1..<8 { #expect(t.slots[i].id == 0 && t.slots[i].kind == 0) }
        }
    }
}
