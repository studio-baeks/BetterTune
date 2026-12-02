// FineTune/Views/Components/PopupSection.swift
// One header and one divider for every section of the popup, so the gaps cannot drift apart.
import SwiftUI

extension DesignTokens.Dimensions {
    /// Height of every section header row; a trailing control (switch, eye, "+ Add Group")
    /// is centred in it and may keep a larger hit area without growing the row.
    static let sectionHeaderHeight: CGFloat = 24
    /// Gap between a section header row and its first row.
    static let sectionHeaderGap: CGFloat = 4
    /// Empty space between two sections (no line between them).
    static let sectionGap: CGFloat = 20
    /// Space above and below the one divider, the one above the footer.
    static let sectionDividerGap: CGFloat = 10
    /// Minimum height of the empty Direct section (also its drop zone).
    static let directEmptyHeight: CGFloat = 48
}

/// A popup section: title row (with an optional trailing control), then the content.
struct PopupSection<Trailing: View, Content: View>: View {
    private let title: Text
    private let trailing: Trailing
    private let content: Content
    private let help: LocalizedStringKey?

    init(title: LocalizedStringKey, help: LocalizedStringKey? = nil,
         @ViewBuilder trailing: () -> Trailing,
         @ViewBuilder content: () -> Content) {
        self.title = Text(title)
        self.help = help
        self.trailing = trailing()
        self.content = content()
    }

    @ViewBuilder private var header: some View {
        if let help {
            SectionHeader(text: title).help(help)
        } else {
            SectionHeader(text: title)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 0) {
                header
                Spacer(minLength: 0)
                trailing
            }
            .frame(height: DesignTokens.Dimensions.sectionHeaderHeight)
            .padding(.bottom, DesignTokens.Dimensions.sectionHeaderGap)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension PopupSection where Trailing == EmptyView {
    init(title: LocalizedStringKey, help: LocalizedStringKey? = nil, @ViewBuilder content: () -> Content) {
        self.init(title: title, help: help, trailing: { EmptyView() }, content: content)
    }
}

/// The space between two sections.
struct PopupSectionGap: View {
    var body: some View {
        Color.clear.frame(height: DesignTokens.Dimensions.sectionGap)
    }
}

/// The one hairline of the popup, above the footer: same space on both sides.
struct PopupDivider: View {
    var body: some View {
        Divider().padding(.vertical, DesignTokens.Dimensions.sectionDividerGap)
    }
}

/// Empty Direct section in edit mode. It is also the drop zone for apps dragged from Sounds,
/// so it is tall enough to aim at.
struct DirectEmptyState: View {
    var body: some View {
        VStack(spacing: DesignTokens.Spacing.xs) {
            Text("No direct apps")
                .font(DesignTokens.Typography.rowName)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Text("Drag an app here from Sounds to play it without BetterTune")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: DesignTokens.Dimensions.directEmptyHeight)
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }
}
