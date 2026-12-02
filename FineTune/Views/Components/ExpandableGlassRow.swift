// FineTune/Views/Components/ExpandableGlassRow.swift
import SwiftUI

/// A reusable expandable row with Liquid Glass styling
/// The glass container grows/shrinks smoothly during expansion using SwiftUI's natural height calculation
struct ExpandableGlassRow<Header: View, ExpandedContent: View>: View {
    let isExpanded: Bool
    var isFocused: Bool = false
    /// Rows with a recessed panel: equal padding on all four sides while open.
    var usesCardPadding = false
    @ViewBuilder let header: Header
    @ViewBuilder let expandedContent: ExpandedContent

    @State private var isHovered = false

    private var cardPadded: Bool { usesCardPadding && isExpanded }

    var body: some View {
        VStack(spacing: 0) {
            // Header content - always visible
            header
                .contentShape(Rectangle())

            // Expandable content - conditional rendering lets SwiftUI calculate natural height
            if isExpanded {
                expandedContent
                    .padding(.top, usesCardPadding ? DesignTokens.Dimensions.cardPadding : 0)
                    .transition(
                        .asymmetric(
                            insertion: .opacity.combined(with: .scale(scale: 0.98, anchor: .top)),
                            removal: .opacity.combined(with: .scale(scale: 0.98, anchor: .top))
                        )
                    )
            }
        }
        .padding(.horizontal, cardPadded ? DesignTokens.Dimensions.cardPadding : DesignTokens.Spacing.sm)
        // +1: the badge sits 1 pt inside the fill, so the icon is cardPadding from the top edge.
        .padding(.vertical, cardPadded ? DesignTokens.Dimensions.cardPadding + 1 : 6)
        // Flat at rest, hover reveals hoverSurface (System Settings pattern).
        // An open panel keeps the same fill so the active row reads at a glance.
        // The 1pt vertical inset on the fill keeps adjacent active rows
        // visually separated when two are simultaneously lit (e.g. an
        // expanded row with a hovered neighbour).
        // An open row is a card of its own (near-white in light mode, see `expandedSurface`).
        .background {
            let shape = RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
            shape
                .fill(isExpanded ? DesignTokens.Colors.expandedSurface
                      : (isHovered || isFocused ? DesignTokens.Colors.hoverSurface : Color.clear))
                .overlay {
                    if isExpanded {
                        shape.strokeBorder(DesignTokens.Colors.expandedBorder, lineWidth: 0.5)
                    }
                }
                .padding(.vertical, 1)
                .allowsHitTesting(false)
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .animation(DesignTokens.Animation.hover, value: isHovered)
        .animation(DesignTokens.Animation.hover, value: isFocused)
        // NOTE: Do NOT add .animation(_, value: isExpanded) here!
        // Animation is handled by the caller via withAnimation in onEQToggle.
        // Adding animation here causes layout loops with conditional content rendering.
        // The hoverSurface fill flips with isExpanded under that same caller
        // animation, so it cross-fades smoothly without an explicit modifier.
    }
}

// MARK: - Previews

#Preview("Expandable Glass Row - Collapsed") {
    PreviewContainer {
        ExpandableGlassRow(isExpanded: false) {
            HStack {
                Image(systemName: "music.note")
                Text("Spotify")
                Spacer()
                Text("75%")
                    .foregroundStyle(.secondary)
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight)
        } expandedContent: {
            VStack {
                Text("Expanded Content")
                    .padding()
            }
            .frame(height: 100)
            .background(DesignTokens.Colors.recessedBackground)
        }
    }
}

#Preview("Expandable Glass Row - Expanded") {
    PreviewContainer {
        ExpandableGlassRow(isExpanded: true) {
            HStack {
                Image(systemName: "music.note")
                Text("Spotify")
                Spacer()
                Text("75%")
                    .foregroundStyle(.secondary)
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight)
        } expandedContent: {
            VStack(spacing: 8) {
                Text("EQ Panel Content")
                HStack(spacing: 16) {
                    ForEach(0..<5, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: 2)
                            .fill(.secondary)
                            .frame(width: 4, height: 60)
                    }
                }
            }
            .padding(.top, DesignTokens.Spacing.sm)
            .padding(.bottom, DesignTokens.Spacing.xs)
        }
    }
}
