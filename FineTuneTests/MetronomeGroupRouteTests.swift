// FineTuneTests/MetronomeGroupRouteTests.swift
// The metronome follows the engaged output group on the legacy engine. A fake output stands in
// for the group aggregate, so no audio device is touched and nothing is audible.
import Foundation
import Testing
@testable import FineTune

@MainActor
private final class FakeGroupOutput: GroupMetronomeOutput {
    var wanted = true
    var live = true
    private(set) var starts = 0
    private(set) var stops = 0
    private(set) var render: BusInternalFeeder.Render?
    var groupInternalWanted: Bool { wanted }
    var groupInternalIsLive: Bool { live }
    func startGroupInternal(_ render: @escaping BusInternalFeeder.Render, onFailure: @escaping @MainActor () -> Void) -> Bool {
        starts += 1
        self.render = render
        return true
    }
    func stopGroupInternal() { stops += 1 }
}

@Suite("Metronome on the legacy group")
@MainActor
struct MetronomeGroupRouteTests {
    private func makeController() -> MetronomeController {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("metronome-group-\(UUID().uuidString)")
        return MetronomeController(settingsManager: SettingsManager(directory: dir))
    }

    @Test("with an engaged legacy group the metronome is rendered for the group, not its own engine")
    func startsOnGroup() {
        let controller = makeController()
        let group = FakeGroupOutput()
        controller.groupOutput = group
        controller.start()
        #expect(controller.isRunning)
        #expect(group.starts == 1)
        var buffer = [Float](repeating: 0, count: 4_800)
        buffer.withUnsafeMutableBufferPointer { group.render?($0.baseAddress!, 4_800, 48_000) }
        #expect(buffer.contains { abs($0) > 0.001 }, "the first beat clicks at once")
        controller.stop()
        #expect(group.stops == 1)
    }

    @Test("a stream that lost its members is started again; a live one is left alone")
    func followsMembers() {
        let controller = makeController()
        let group = FakeGroupOutput()
        controller.groupOutput = group
        controller.start()
        controller.groupRouteChanged()
        #expect(group.starts == 1)
        group.live = false
        controller.groupRouteChanged()
        #expect(group.starts == 2)
        controller.stop()
    }
}
