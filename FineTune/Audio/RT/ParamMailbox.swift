// FineTune/Audio/RT/ParamMailbox.swift
// BetterTune: main <-> RT structural command and event channel (mix-bus design section 5).
import Foundation

/// Fixed 32-byte record used by both mailbox rings. `kind` and `tag` are caller-defined
/// (command opcode, target slot id); the three words carry arguments, including float bit patterns.
nonisolated struct MailboxRecord: BitwiseCopyable, Equatable, Sendable {
    var kind: UInt32
    var tag: UInt32
    var a: UInt64
    var b: UInt64
    var c: UInt64

    init(kind: UInt32, tag: UInt32 = 0, a: UInt64 = 0, b: UInt64 = 0, c: UInt64 = 0) {
        self.kind = kind
        self.tag = tag
        self.a = a
        self.b = b
        self.c = c
    }

    static let byteSize = 32

    static func bits(_ f: Float) -> UInt64 { UInt64(f.bitPattern) }
    static func bits(_ d: Double) -> UInt64 { d.bitPattern }
    static func float(fromBits b: UInt64) -> Float { Float(bitPattern: UInt32(truncatingIfNeeded: b)) }
    static func double(fromBits b: UInt64) -> Double { Double(bitPattern: b) }
}

/// Main -> RT structural commands plus RT -> main events.
///
/// - Commands: producer = main thread, consumer = IO thread (`drainCommands`).
/// - Events: producer = IO thread (`postEvent`), consumer = main (`drainEvents`).
/// Both are `SPSCRing`s of `MailboxRecord`, so every operation is wait-free and allocation-free;
/// a full ring drops the newest record and counts it (`droppedCommands` / `droppedEvents`).
/// Handle semantics as in `SPSCRing`: copy freely, `destroy()` once.
nonisolated struct ParamMailbox: @unchecked Sendable {
    let commands: SPSCRing<MailboxRecord>
    let events: SPSCRing<MailboxRecord>

    static let defaultCommandCapacity = 256
    /// Design: 64 fixed 32-byte records.
    static let defaultEventCapacity = 64

    init?(commandCapacity: Int = defaultCommandCapacity, eventCapacity: Int = defaultEventCapacity) {
        guard let c = SPSCRing<MailboxRecord>(capacity: commandCapacity) else { return nil }
        guard let e = SPSCRing<MailboxRecord>(capacity: eventCapacity) else {
            c.destroy()
            return nil
        }
        commands = c
        events = e
    }

    func destroy() {
        commands.destroy()
        events.destroy()
    }

    // MARK: Main thread

    /// Queues a command for the IO thread. False (and counted) when the ring is full.
    @discardableResult
    func postCommand(_ record: MailboxRecord) -> Bool { commands.push(record) }

    /// Reads events posted by the IO thread.
    @discardableResult
    func drainEvents(limit: Int = Int.max, _ body: (MailboxRecord) -> Void) -> Int {
        events.drain(limit: limit, body)
    }

    var droppedCommands: UInt64 { commands.droppedCount }

    // MARK: IO thread

    /// Applies queued commands (call at the top of the callback). `limit` bounds the work per block.
    @inline(__always)
    @discardableResult
    func drainCommands(limit: Int = Int.max, _ body: (MailboxRecord) -> Void) -> Int {
        commands.drain(limit: limit, body)
    }

    /// Reports something to the main thread. Dropped (newest) and counted when the ring is full.
    @inline(__always)
    @discardableResult
    func postEvent(_ record: MailboxRecord) -> Bool { events.push(record) }

    var droppedEvents: UInt64 { events.droppedCount }
}
