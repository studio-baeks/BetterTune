// FineTuneTests/AUQuarantineTests.swift
// BetterTune: au-inflight.json crash quarantine (design 9.6 item 2).
import Foundation
import Testing
@testable import FineTune

@Suite("AUQuarantine", .serialized)
struct AUQuarantineTests {
    private let thirdParty = AUComponentID(type: "aufx", subType: "abcd", manufacturer: "Acme")
    private let other = AUComponentID(type: "aufx", subType: "efgh", manufacturer: "Acme")

    private func make(_ directory: URL, pid: Int32 = 1000,
                      alive: @escaping @Sendable (Int32) -> Bool = { _ in false }) -> AUQuarantine {
        AUQuarantine(directory: directory, processID: pid, isProcessAlive: alive)
    }

    @Test("begin writes the in-flight file, end removes it")
    func beginEnd() throws {
        let dir = AUTest.tempDirectory()
        let q = make(dir)
        let token = try #require(q.begin(component: thirdParty, mode: .outOfProcess, phase: .render))
        #expect(FileManager.default.fileExists(atPath: q.inflightURL.path))
        let text = try String(contentsOf: q.inflightURL, encoding: .utf8)
        #expect(text.contains("\"render\""))
        #expect(q.inflightEntries.count == 1)
        q.end(token)
        #expect(!FileManager.default.fileExists(atPath: q.inflightURL.path))
        #expect(q.inflightEntries.isEmpty)
        q.end(token) // second end is harmless
    }

    @Test("an orderly shutdown drops the pending records so the next launch quarantines nothing")
    func endAllOwnedOnShutdown() throws {
        let dir = AUTest.tempDirectory()
        let q = make(dir, pid: 111)
        let token = try #require(q.begin(component: thirdParty, mode: .inProcess, phase: .render))
        q.endAfterCleanRendering(token, delay: 5)
        q.endAllOwned()
        #expect(q.inflightEntries.isEmpty)
        let next = make(dir, pid: 222)
        #expect(next.recoverAtLaunch().isEmpty)
        #expect(!next.isQuarantined(thirdParty))
    }

    @Test("Apple built-in units are never tracked")
    func appleUntracked() {
        let q = make(AUTest.tempDirectory())
        #expect(q.begin(component: AUTest.delayID, mode: .inProcess, phase: .instantiate) == nil)
        #expect(!FileManager.default.fileExists(atPath: q.inflightURL.path))
        q.quarantine(AUTest.delayID, reason: "manual")
        #expect(!q.isQuarantined(AUTest.delayID))
    }

    @Test("a stale record from a dead process quarantines the component at launch")
    func crashRecovery() throws {
        let dir = AUTest.tempDirectory()
        let first = make(dir, pid: 4242, alive: { _ in true })
        _ = first.begin(component: thirdParty, mode: .inProcess, phase: .render)
        // App dies here. Next launch is a different process; pid 4242 is gone.
        let second = make(dir, pid: 5000, alive: { _ in false })
        #expect(second.inflightEntries.count == 1)
        let newly = second.recoverAtLaunch()
        #expect(newly == [thirdParty])
        #expect(second.isQuarantined(thirdParty))
        #expect(second.inflightEntries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: second.inflightURL.path))
        #expect(second.quarantinedRecords.first?.reason.contains("rendering") == true)

        // The list survives yet another launch.
        let third = make(dir, pid: 6000)
        #expect(third.isQuarantined(thirdParty))
        #expect(third.recoverAtLaunch().isEmpty)
    }

    @Test("the instantiate phase is named in the reason")
    func instantiateReason() {
        let dir = AUTest.tempDirectory()
        _ = make(dir, pid: 11).begin(component: thirdParty, mode: .outOfProcess, phase: .instantiate)
        let q = make(dir, pid: 12)
        q.recoverAtLaunch()
        #expect(q.quarantinedRecords.first?.reason.contains("instantiating") == true)
    }

    @Test("records of a running second instance are kept")
    func liveOwnerKept() {
        let dir = AUTest.tempDirectory()
        _ = make(dir, pid: 77).begin(component: thirdParty, mode: .inProcess, phase: .render)
        let q = make(dir, pid: 88, alive: { $0 == 77 })
        #expect(q.recoverAtLaunch().isEmpty)
        #expect(!q.isQuarantined(thirdParty))
        #expect(q.inflightEntries.count == 1)
    }

    @Test("a record of the current process is never treated as stale")
    func ownRecordKept() {
        let dir = AUTest.tempDirectory()
        let q = make(dir, pid: 99)
        _ = q.begin(component: thirdParty, mode: .inProcess, phase: .render)
        #expect(q.recoverAtLaunch().isEmpty)
        #expect(q.inflightEntries.count == 1)
    }

    @Test("only the crashed component is quarantined")
    func partialRecovery() {
        let dir = AUTest.tempDirectory()
        let old = make(dir, pid: 10)
        _ = old.begin(component: thirdParty, mode: .inProcess, phase: .render)
        let healthy = old.begin(component: other, mode: .inProcess, phase: .render)
        old.end(healthy!)
        let q = make(dir, pid: 20)
        #expect(q.recoverAtLaunch() == [thirdParty])
        #expect(!q.isQuarantined(other))
    }

    @Test("two stale records of one component quarantine it once")
    func duplicateStale() {
        let dir = AUTest.tempDirectory()
        let old = make(dir, pid: 10)
        _ = old.begin(component: thirdParty, mode: .inProcess, phase: .instantiate)
        _ = old.begin(component: thirdParty, mode: .inProcess, phase: .render)
        let q = make(dir, pid: 20)
        #expect(q.recoverAtLaunch() == [thirdParty])
        #expect(q.quarantinedRecords.count == 1)
    }

    @Test("release re-enables a component and removes an empty file")
    func release() {
        let dir = AUTest.tempDirectory()
        let q = make(dir)
        q.quarantine(thirdParty, reason: "unstable")
        #expect(q.isQuarantined(thirdParty))
        #expect(FileManager.default.fileExists(atPath: q.quarantineURL.path))
        #expect(q.release(thirdParty))
        #expect(!q.isQuarantined(thirdParty))
        #expect(!q.release(thirdParty))
        #expect(!FileManager.default.fileExists(atPath: q.quarantineURL.path))
        #expect(!make(dir).isQuarantined(thirdParty))
    }

    @Test("corrupt files read as empty and are replaced on the next write")
    func corruptFiles() throws {
        let dir = AUTest.tempDirectory()
        try Data("not json {{{".utf8).write(to: dir.appendingPathComponent(AUQuarantine.inflightFileName))
        try Data([0xFF, 0x00, 0x13]).write(to: dir.appendingPathComponent(AUQuarantine.quarantineFileName))
        let q = make(dir)
        #expect(q.inflightEntries.isEmpty)
        #expect(q.quarantinedComponents.isEmpty)
        #expect(q.recoverAtLaunch().isEmpty)
        let token = q.begin(component: thirdParty, mode: .inProcess, phase: .render)
        #expect(token != nil)
        #expect(make(dir, pid: 5).inflightEntries.count == 1)
    }

    @Test("a missing directory is created on the first write")
    func createsDirectory() {
        let dir = AUTest.tempDirectory().appendingPathComponent("nested/deeper")
        let q = make(dir)
        _ = q.begin(component: thirdParty, mode: .inProcess, phase: .render)
        #expect(FileManager.default.fileExists(atPath: q.inflightURL.path))
        #expect(q.lastIOError == nil)
    }

    @Test("an unwritable location reports the error and keeps the in-memory record")
    func unwritable() {
        // A file where the directory should be.
        let base = AUTest.tempDirectory()
        let blocker = base.appendingPathComponent("blocker")
        FileManager.default.createFile(atPath: blocker.path, contents: Data("x".utf8))
        let q = make(blocker.appendingPathComponent("sub"))
        let token = q.begin(component: thirdParty, mode: .inProcess, phase: .render)
        #expect(token != nil)
        #expect(q.lastIOError != nil)
        #expect(q.inflightEntries.count == 1)
    }

    @Test("endAfterCleanRendering removes the record after the delay and can be cancelled by end")
    func timedEnd() async throws {
        let q = make(AUTest.tempDirectory())
        let token = try #require(q.begin(component: thirdParty, mode: .inProcess, phase: .render))
        q.endAfterCleanRendering(token, delay: 0.05)
        #expect(q.inflightEntries.count == 1)
        try await Task.sleep(for: .milliseconds(400))
        #expect(q.inflightEntries.isEmpty)

        let second = try #require(q.begin(component: other, mode: .inProcess, phase: .render))
        q.endAfterCleanRendering(second, delay: 5)
        q.end(second)
        #expect(q.inflightEntries.isEmpty)
    }

    @Test("concurrent begin and end keep the file consistent")
    func concurrency() async {
        let dir = AUTest.tempDirectory()
        let q = make(dir)
        await withTaskGroup(of: Void.self) { group in
            for i in 0..<8 {
                group.addTask {
                    let id = AUComponentID(type: "aufx", subType: "p\(i)", manufacturer: "Acme")
                    for _ in 0..<25 {
                        if let token = q.begin(component: id, mode: .inProcess, phase: .render) { q.end(token) }
                    }
                }
            }
        }
        #expect(q.inflightEntries.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: q.inflightURL.path))
        #expect(q.lastIOError == nil)
    }

    @Test("the default directory is Application Support/BetterTune")
    func defaultDirectory() {
        #expect(AUQuarantine.defaultDirectory.path.hasSuffix("Application Support/BetterTune"))
    }
}
