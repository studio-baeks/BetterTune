// FineTune/Views/Groups/PopupFooterToggles.swift
// BetterTune: the quick switches at the left of the popup footer.
import SwiftUI

/// "Loudness" (equal-loudness compensation), "Leveler" (loudness equalization) and
/// "Performance" (PS-5: stop all processing so instruments and DAWs play untouched).
struct PopupFooterToggles: View {
    let audioEngine: AudioEngine

    private var settings: AppSettings { audioEngine.settingsManager.appSettings }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            FooterToggleChip(
                title: "Loudness",
                help: "Loudness compensation: restores bass and treble at low volume",
                isOn: settings.loudnessCompensationEnabled
            ) { enabled in
                // Settings first: the engine reads the flag when it refreshes lane levels.
                var updated = audioEngine.settingsManager.appSettings
                updated.loudnessCompensationEnabled = enabled
                audioEngine.settingsManager.appSettings = updated
                audioEngine.setLoudnessCompensationEnabled(enabled)
            }

            FooterToggleChip(
                title: "Leveler",
                help: "Leveler: evens out loud and quiet parts",
                isOn: settings.loudnessEqualizationEnabled
            ) { enabled in
                var updated = audioEngine.settingsManager.appSettings
                updated.loudnessEqualizationEnabled = enabled
                audioEngine.settingsManager.appSettings = updated
                audioEngine.setLoudnessEqualizationEnabled(enabled)
            }

            let performance = audioEngine.isPerformanceModeActive
            FooterToggleChip(
                title: "Performance",
                help: performance
                    ? "Performance mode is on: apps using input play untouched, other apps keep playing with EQ, effects and leveling off"
                    : "Performance mode: instruments and DAWs play untouched, everything else keeps playing without EQ, effects and leveling",
                systemImage: performance ? "guitars.fill" : "guitars",
                isOn: performance
            ) { _ in
                audioEngine.togglePerformanceMode()
            }
        }
    }
}

/// A compact capsule switch that matches the footer's glass buttons.
struct FooterToggleChip: View {
    let title: LocalizedStringKey
    let help: LocalizedStringKey
    /// Shown in place of the status dot (accent-coloured while on).
    var systemImage: String? = nil
    let isOn: Bool
    let onToggle: (Bool) -> Void

    @State private var isHovered = false

    var body: some View {
        Button {
            onToggle(!isOn)
        } label: {
            HStack(spacing: 5) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(isOn ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textSecondary)
                } else {
                    Circle()
                        .fill(isOn ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textQuaternary)
                        .frame(width: 6, height: 6)
                }
                Text(title)
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(isOn ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, DesignTokens.Spacing.xs)
            .background {
                Capsule()
                    .fill(isOn ? DesignTokens.Colors.accentPrimary.opacity(0.14) : Color.clear)
                    .background(Capsule().fill(.ultraThinMaterial))
            }
            .overlay {
                Capsule()
                    .strokeBorder(
                        isOn
                            ? DesignTokens.Colors.accentPrimary.opacity(0.45)
                            : (isHovered ? DesignTokens.Colors.glassBorderHover : DesignTokens.Colors.glassBorder),
                        lineWidth: 0.5
                    )
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .animation(DesignTokens.Animation.hover, value: isHovered)
        .animation(DesignTokens.Animation.hover, value: isOn)
        .help(help)
        .accessibilityLabel(title)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }
}
