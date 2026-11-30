// FineTune/Views/Settings/Tabs/AboutTab.swift
import AppKit
import SwiftUI

@MainActor
struct AboutTab: View {
    private var versionShort: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?"
    }

    private var buildNumber: String {
        Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
    }

    private var yearText: String {
        let startYear = 2026
        let currentYear = Calendar.current.component(.year, from: .now)
        return startYear == currentYear ? "\(startYear)" : "\(startYear)-\(currentYear)"
    }

    var body: some View {
        VStack(spacing: 0) {
            Spacer()

            VStack(spacing: 12) {
                // Read the bundle's own icon file: NSApp.applicationIconImage is the Dock tile
                // (FineTune's icon) and NSWorkspace can hand back a stale cached icon.
                Image(nsImage: Bundle.main.image(forResource: "fineTuneIcon") ?? NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 96, height: 96)

                Text("BetterTune")
                    .font(.system(size: 22, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textPrimary)

                Text("Version \(versionShort) (\(buildNumber))")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            HStack(spacing: 8) {
                AboutLinkChip(
                    label: "Source on GitHub",
                    icon: "chevron.left.forwardslash.chevron.right",
                    hoverIcon: "chevron.left.forwardslash.chevron.right",
                    hoverColor: .accentColor,
                    url: DesignTokens.Links.repository,
                    isPrimary: true
                )
                AboutLinkChip(
                    label: "Based on FineTune",
                    icon: "arrow.triangle.branch",
                    hoverIcon: "arrow.triangle.branch",
                    hoverColor: .accentColor,
                    url: DesignTokens.Links.upstream
                )
            }

            footer
                .padding(.top, 16)
                .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        HStack(spacing: 6) {
            Button {
                NSWorkspace.shared.open(DesignTokens.Links.license)
            } label: {
                Text("GPL-3.0")
            }
            .buttonStyle(.plain)

            Text("·")
            Text("© \(yearText) Studio Baeks · FineTune © Ronit Singh")
        }
        .font(.system(size: 10))
        .foregroundStyle(.tertiary)
    }
}
