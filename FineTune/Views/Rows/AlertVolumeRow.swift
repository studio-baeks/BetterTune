// FineTune/Views/Rows/AlertVolumeRow.swift
// BetterTune: the macOS alert volume as a row at the top of the Apps section.
import SwiftUI

/// Same columns as an app row (VU slot, icon, name, mute, slider, %, and the empty
/// boost / device / EQ slots) so its slider lines up with the apps below.
struct AlertVolumeRow: View {
    let controller: AlertVolumeController

    var body: some View {
        ExpandableGlassRow(isExpanded: false, isFocused: false) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Color.clear.frame(width: 10, height: 1)
                Image(systemName: "bell.fill")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(width: DesignTokens.Dimensions.rowContentHeight - 4, height: DesignTokens.Dimensions.rowContentHeight - 4)
                Text("Alert Volume")
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("macOS alert and sound-effect volume")
                MuteButton(isMuted: controller.isMuted, levelFraction: controller.level) {
                    controller.setMuted(!controller.isMuted)
                }
                LiquidGlassSlider(value: Binding(get: { controller.level }, set: { controller.setLevel($0) }))
                    .frame(width: DesignTokens.Dimensions.sliderWidth)
                    .opacity(controller.isMuted ? 0.5 : 1)
                EditablePercentage(
                    percentage: Binding(
                        get: { Int((controller.level * 100).rounded()) },
                        set: { controller.setLevel(Double($0) / 100) }
                    ),
                    range: 0...100
                )
                Color.clear.frame(width: DesignTokens.Dimensions.minTouchTarget, height: 1)
                Color.clear.frame(width: 28, height: 1)
                Color.clear.frame(width: DesignTokens.Dimensions.minTouchTarget, height: 1)
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight)
        } expandedContent: {
            EmptyView()
        }
        .task { controller.refresh() }
    }
}
