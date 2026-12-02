// FineTune/Views/Rows/ReorderLayout.swift
// BetterTune: live reordering of the edit-mode device list. A row follows the pointer while the
// rows it passes slide out of its way; on drop the order is committed and the dragged row
// settles into its slot. The math is pure so it can be tested without a view.
import SwiftUI

/// Where a drag of one row stands: pointer travel since the drag began, in points.
struct ReorderDragState: Equatable {
    var uid: String
    var translation: CGFloat
}

/// What a row's drag reports to the list.
enum ReorderDragEvent {
    case changed(CGFloat)
    case ended(CGFloat)
}

nonisolated struct ReorderLayout: Equatable {
    /// Row heights in list order (rows touch each other, no spacing).
    let heights: [CGFloat]
    let draggedIndex: Int

    /// The slot the dragged row would take if dropped after `translation`: it moves one row
    /// at a time, once its centre has passed the centre of the next row.
    func targetIndex(translation: CGFloat) -> Int {
        guard heights.indices.contains(draggedIndex) else { return draggedIndex }
        let own = heights[draggedIndex]
        var target = draggedIndex
        if translation > 0 {
            var reach = own / 2
            var j = draggedIndex + 1
            while j < heights.count {
                reach += heights[j] / 2
                if translation <= reach { break }
                target = j
                reach += heights[j] / 2
                j += 1
            }
        } else if translation < 0 {
            var reach = own / 2
            var j = draggedIndex - 1
            while j >= 0 {
                reach += heights[j] / 2
                if -translation <= reach { break }
                target = j
                reach += heights[j] / 2
                j -= 1
            }
        }
        return target
    }

    /// How far row `index` slides to open a gap at `target` (the dragged row itself returns 0:
    /// it follows the pointer instead).
    func displacement(of index: Int, target: Int) -> CGFloat {
        guard heights.indices.contains(draggedIndex), index != draggedIndex else { return 0 }
        let own = heights[draggedIndex]
        if target > draggedIndex, index > draggedIndex, index <= target { return -own }
        if target < draggedIndex, index < draggedIndex, index >= target { return own }
        return 0
    }

    /// How far the dragged row's layout position moves when the order is committed.
    func settleShift(target: Int) -> CGFloat {
        guard heights.indices.contains(draggedIndex), heights.indices.contains(target) else { return 0 }
        if target > draggedIndex { return heights[(draggedIndex + 1)...target].reduce(0, +) }
        if target < draggedIndex { return -heights[target..<draggedIndex].reduce(0, +) }
        return 0
    }
}

/// Applies the live drag to one row of the list.
private struct ReorderRowModifier: ViewModifier {
    let uid: String
    let order: [String]
    let drag: ReorderDragState?
    let heights: [String: CGFloat]
    let onHeight: (CGFloat) -> Void

    private static let slide = Animation.spring(response: 0.28, dampingFraction: 0.86)

    private var offset: CGFloat {
        guard let drag, let dragged = order.firstIndex(of: drag.uid), let index = order.firstIndex(of: uid) else { return 0 }
        if index == dragged { return drag.translation }
        let layout = ReorderLayout(heights: order.map { heights[$0] ?? 0 }, draggedIndex: dragged)
        return layout.displacement(of: index, target: layout.targetIndex(translation: drag.translation))
    }

    private var isDragged: Bool { drag?.uid == uid }

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }, action: onHeight)
            .offset(y: offset)
            // The dragged row tracks the pointer without easing; the others slide. Offsets never
            // change layout, so none of this can feed back into the row heights.
            .animation(isDragged ? nil : Self.slide, value: offset)
            .zIndex(isDragged ? 1 : 0)
            .shadow(color: .black.opacity(isDragged ? 0.18 : 0), radius: isDragged ? 8 : 0, y: isDragged ? 2 : 0)
    }
}

extension View {
    func reorderRow(uid: String, order: [String], drag: ReorderDragState?, heights: [String: CGFloat], onHeight: @escaping (CGFloat) -> Void) -> some View {
        modifier(ReorderRowModifier(uid: uid, order: order, drag: drag, heights: heights, onHeight: onHeight))
    }
}
