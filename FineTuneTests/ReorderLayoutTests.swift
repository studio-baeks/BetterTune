// FineTuneTests/ReorderLayoutTests.swift
// Pure math of the edit-mode live reorder: target slot, displaced rows and settle shift.

import Testing
import CoreGraphics
@testable import FineTune

@Suite("Reorder layout")
struct ReorderLayoutTests {
    private let layout = ReorderLayout(heights: [40, 40, 100, 40], draggedIndex: 1)

    @Test("the dragged row takes a slot once its centre passes the neighbour's centre")
    func targetFollowsCentres() {
        #expect(layout.targetIndex(translation: 0) == 1)
        #expect(layout.targetIndex(translation: 40) == 1)       // 20 + 50 = 70 to pass the tall row
        #expect(layout.targetIndex(translation: 71) == 2)
        #expect(layout.targetIndex(translation: 140) == 2)      // 20 + 100 + 20 = 140 to pass the last row
        #expect(layout.targetIndex(translation: 141) == 3)
        #expect(layout.targetIndex(translation: 9999) == 3)
        #expect(layout.targetIndex(translation: -19) == 1)
        #expect(layout.targetIndex(translation: -41) == 0)
        #expect(layout.targetIndex(translation: -9999) == 0)
    }

    @Test("passed rows slide by the dragged row's height, the rest stay")
    func displacement() {
        #expect(layout.displacement(of: 2, target: 2) == -40)
        #expect(layout.displacement(of: 3, target: 2) == 0)
        #expect(layout.displacement(of: 0, target: 2) == 0)
        #expect(layout.displacement(of: 0, target: 0) == 40)
        #expect(layout.displacement(of: 2, target: 0) == 0)
        #expect(layout.displacement(of: 1, target: 3) == 0)     // the dragged row follows the pointer
    }

    @Test("settle shift is the height of the rows that were passed")
    func settleShift() {
        #expect(layout.settleShift(target: 1) == 0)
        #expect(layout.settleShift(target: 3) == 140)
        #expect(layout.settleShift(target: 0) == -40)
    }

    @Test("an out-of-range drag never crashes")
    func degenerate() {
        let empty = ReorderLayout(heights: [], draggedIndex: 0)
        #expect(empty.targetIndex(translation: 50) == 0)
        #expect(empty.settleShift(target: 0) == 0)
        let one = ReorderLayout(heights: [40], draggedIndex: 0)
        #expect(one.targetIndex(translation: -500) == 0)
    }
}
