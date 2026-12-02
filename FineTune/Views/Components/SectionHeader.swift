// FineTune/Views/Components/SectionHeader.swift
import SwiftUI

/// A styled section header for organizing content
/// Renders text in uppercase with letter spacing
struct SectionHeader: View {
    let title: Text

    init(text: Text) { self.title = text }
    init(title: LocalizedStringKey) { self.title = Text(title) }
    init(verbatim: String) { self.title = Text(verbatim: verbatim) }

    var body: some View {
        title
            .sectionHeaderStyle()
    }
}

// MARK: - Previews

#Preview("Section Headers") {
    ComponentPreviewContainer {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            SectionHeader(title: "Output Devices")

            SectionHeader(title: "Apps")

            SectionHeader(title: "Active Applications")
        }
    }
}
