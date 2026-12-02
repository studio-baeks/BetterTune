// FineTuneTests/RT/ParamMailboxTests.swift
// BetterTune: ParamMailbox and MailboxRecord tests.
import Testing
import Foundation
@testable import FineTune

@Suite("ParamMailbox")
nonisolated struct ParamMailboxTests {

    @Test("records are exactly 32 bytes")
    func recordSize() {
        #expect(MemoryLayout<MailboxRecord>.size == MailboxRecord.byteSize)
        #expect(MemoryLayout<MailboxRecord>.stride == 32)
    }

    @Test("float and double payloads round-trip bit-exactly, including NaN payload and -0")
    func bitPatterns() {
        for f: Float in [0, -0.0, 1, -1.5, .infinity, -.infinity, .leastNonzeroMagnitude, .greatestFiniteMagnitude] {
            #expect(MailboxRecord.float(fromBits: MailboxRecord.bits(f)).bitPattern == f.bitPattern)
        }
        let nan = Float(bitPattern: 0x7FC0_1234)
        #expect(MailboxRecord.float(fromBits: MailboxRecord.bits(nan)).bitPattern == 0x7FC0_1234)
        for d: Double in [0, -0.0, .pi, .infinity, .leastNonzeroMagnitude] {
            #expect(MailboxRecord.double(fromBits: MailboxRecord.bits(d)).bitPattern == d.bitPattern)
        }
    }

    @Test("invalid capacities fail without leaking the first ring")
    func invalidCapacities() {
        #expect(ParamMailbox(commandCapacity: 3) == nil)
        #expect(ParamMailbox(commandCapacity: 8, eventCapacity: 5) == nil)
        #expect(ParamMailbox(commandCapacity: 0, eventCapacity: 0) == nil)
    }

    @Test("commands arrive in order with all fields intact")
    func commandRoundTrip() throws {
        let box = try #require(ParamMailbox())
        defer { box.destroy() }
        // Spelled out step by step: Xcode 26.6's type checker gives up on the one-line form.
        let records: [MailboxRecord] = (0..<20).map { (i: Int) -> MailboxRecord in
            let n = UInt32(i)
            let a: UInt64 = UInt64(i) << 40
            let c = MailboxRecord.bits(Float(i) + 0.5)
            return MailboxRecord(kind: n, tag: n * 3, a: a, b: .max, c: c)
        }
        for r in records { #expect(box.postCommand(r)) }
        var got: [MailboxRecord] = []
        #expect(box.drainCommands { got.append($0) } == 20)
        #expect(got == records)
        #expect(box.drainCommands { _ in } == 0)
    }

    @Test("event ring holds 64 records by default and drops the newest, counted")
    func eventOverflow() throws {
        let box = try #require(ParamMailbox())
        defer { box.destroy() }
        for i in 0..<100 { box.postEvent(MailboxRecord(kind: UInt32(i))) }
        #expect(box.droppedEvents == 36)
        var kinds: [UInt32] = []
        box.drainEvents { kinds.append($0.kind) }
        #expect(kinds == (0..<64).map { UInt32($0) })
        #expect(box.droppedCommands == 0)
    }

    @Test("command overflow reports failure and keeps the queued ones")
    func commandOverflow() throws {
        let box = try #require(ParamMailbox(commandCapacity: 4, eventCapacity: 4))
        defer { box.destroy() }
        for i in 0..<4 { #expect(box.postCommand(MailboxRecord(kind: UInt32(i)))) }
        #expect(!box.postCommand(MailboxRecord(kind: 99)))
        #expect(box.droppedCommands == 1)
        var kinds: [UInt32] = []
        box.drainCommands(limit: 2) { kinds.append($0.kind) }
        #expect(kinds == [0, 1])
        #expect(box.postCommand(MailboxRecord(kind: 5)))
        box.drainCommands { kinds.append($0.kind) }
        #expect(kinds == [0, 1, 2, 3, 5])
    }

    @Test("commands and events do not interfere")
    func independentRings() throws {
        let box = try #require(ParamMailbox(commandCapacity: 4, eventCapacity: 4))
        defer { box.destroy() }
        box.postCommand(MailboxRecord(kind: 1))
        box.postEvent(MailboxRecord(kind: 2))
        var cmd: [UInt32] = [], evt: [UInt32] = []
        box.drainEvents { evt.append($0.kind) }
        box.drainCommands { cmd.append($0.kind) }
        #expect(cmd == [1])
        #expect(evt == [2])
    }

    @Test("stress: main posts commands, RT thread applies them and answers with events")
    func stressRoundTrip() throws {
        let box = try #require(ParamMailbox(commandCapacity: 256, eventCapacity: 64))
        defer { box.destroy() }
        let total = 300_000
        let rtDone = AtomicBox()
        let acked = AtomicBox()
        let bad = AtomicBox()
        let rtApplied = AtomicBox()
        runConcurrently([
            {   // "main"
                var sent = 0
                var lastAck: UInt64 = 0
                while sent < total || acked.current < total {
                    if sent < total, box.postCommand(MailboxRecord(kind: 1, tag: UInt32(truncatingIfNeeded: sent), a: UInt64(sent))) {
                        sent += 1
                    }
                    box.drainEvents { e in
                        // Events are acks carrying the applied sequence; drops lose acks, not order.
                        if e.a < lastAck { bad.add(1) }
                        lastAck = e.a
                        if Int(e.a) == total - 1 { acked.set(total) }
                    }
                    if sent == total && rtDone.current == 1 && box.events.isEmpty { acked.set(total) }
                }
            },
            {   // "RT"
                var expect: UInt64 = 0
                var applied = 0
                while applied < total {
                    box.drainCommands(limit: 16) { c in
                        if c.a != expect { bad.add(1) }
                        expect += 1
                        applied += 1
                        if applied % 8 == 0 || applied == total { box.postEvent(MailboxRecord(kind: 2, a: c.a)) }
                    }
                }
                rtApplied.set(applied)
                rtDone.set(1)
            },
        ])
        #expect(bad.current == 0)
        #expect(rtApplied.current == total)
    }
}
