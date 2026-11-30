import Testing
@testable import FineTune

@Suite("Alert volume")
@MainActor
struct AlertVolumeControllerTests {
    @Test("reads the level, writes percent, and mute restores the previous level")
    func readWriteMute() {
        var stored = 40
        var writes: [Int] = []
        let alert = AlertVolumeController(read: { stored }, write: { stored = $0; writes.append($0) })
        #expect(alert.level == 1)   // nothing is read until refresh()
        alert.refresh()
        #expect(alert.level == 0.4)

        alert.setLevel(0.75)
        #expect(writes.last == 75)

        alert.setMuted(true)
        #expect(alert.isMuted)
        #expect(writes.last == 0)

        alert.setMuted(false)
        #expect(writes.last == 75)
        #expect(alert.level == 0.75)
    }

    @Test("an unchanged percent writes nothing; refresh picks up outside changes")
    func noRedundantWrites() {
        var stored = 50
        var writes = 0
        let alert = AlertVolumeController(read: { stored }, write: { stored = $0; writes += 1 })
        alert.refresh()
        alert.setLevel(0.501)
        #expect(writes == 0)
        stored = 20
        alert.refresh()
        #expect(alert.level == 0.2)
    }
}
