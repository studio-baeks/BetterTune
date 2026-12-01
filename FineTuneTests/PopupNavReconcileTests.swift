// FineTuneTests/PopupNavReconcileTests.swift
// BetterTune: popup keyboard-nav state stays consistent with the rows on screen.

import Testing
import Foundation
@testable import FineTune

@Suite("PopupKeyboardNavModel reconcile and input order") @MainActor
struct PopupNavReconcileTests {
    @Test("a stale expanded id is dropped, a live one is kept")
    func reconcileExpanded() {
        #expect(PopupKeyboardNavModel.reconcileExpanded("com.app.x", validIDs: ["com.app.y"]) == nil)
        #expect(PopupKeyboardNavModel.reconcileExpanded("com.app.y", validIDs: ["com.app.y"]) == "com.app.y")
        #expect(PopupKeyboardNavModel.reconcileExpanded(nil, validIDs: ["a"]) == nil)
    }

    @Test("an empty priority list keeps input devices in the order given")
    func inputOrderKept() {
        let model = PopupKeyboardNavModel()
        let micA = AudioDevice(id: 1, uid: "micA", name: "A", icon: nil, supportsAutoEQ: false)
        let micB = AudioDevice(id: 2, uid: "micB", name: "B", icon: nil, supportsAutoEQ: false)
        let duplex = AudioDevice(id: 3, uid: "duplex", name: "D", icon: nil, supportsAutoEQ: false)
        model.syncOrder(priorityOrder: [], activeDevices: [micA, micB, duplex], appPersistenceIDs: [], isEditingPriority: false)
        #expect(model.orderedRowIDs == [.device(uid: "micA"), .device(uid: "micB"), .device(uid: "duplex")])
    }
}
