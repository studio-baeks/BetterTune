// FineTune/Views/Components/AutoEQPicker.swift
import SwiftUI

/// Icon-only button that opens a popover for selecting AutoEQ headphone correction profiles.
/// Follows the same pattern as the EQ toggle button in `AppRowControls`.
struct AutoEQPicker: View {
    let profileManager: AutoEQProfileManager
    let profileName: String?
    let selection: AutoEQSelection?
    let favoriteIDs: Set<String>
    let onSelect: (AutoEQProfile?) -> Void
    let onImport: () -> Void
    let onToggleFavorite: (String) -> Void
    let importError: String?
    var looksLikeHeadphones: Bool = true
    var isCorrectionEnabled: Bool = false
    var onCorrectionToggle: ((Bool) -> Void)?
    var preampEnabled: Bool = true
    var onPreampToggle: (() -> Void)?
    /// When set, the trigger is a labelled field (the unified panel) instead of the wand icon.
    var fieldTitle: String?
    var fieldWidth: CGFloat = 210
    @Environment(\.isInPanelCard) private var inPanel

    @State private var isExpanded = false
    @State private var isButtonHovered = false

    @Environment(\.appearancePreference) private var appearancePreference

    // MARK: - Layout Constants

    private let popoverWidth: CGFloat = 260

    // MARK: - Computed

    private var iconColor: Color {
        if isExpanded {
            return DesignTokens.Colors.accentPrimary
        } else if selection != nil || profileName != nil {
            // Dim when profile assigned but correction disabled
            return isCorrectionEnabled
                ? DesignTokens.Colors.accentPrimary
                : DesignTokens.Colors.interactiveDefault
        } else if isButtonHovered {
            return DesignTokens.Colors.interactiveHover
        }
        return DesignTokens.Colors.interactiveDefault
    }

    // MARK: - Body

    var body: some View {
        triggerButton
            .background(
                PopoverHost(
                    isPresented: $isExpanded,
                    preferredColorScheme: appearancePreference.swiftUIColorScheme,
                    nsAppearance: appearancePreference.nsAppearance
                ) {
                    popoverContent
                }
            )
    }

    // MARK: - Trigger Button

    @ViewBuilder
    private var triggerButton: some View {
        if let fieldTitle {
            fieldTrigger(fieldTitle)
        } else {
            iconTrigger
        }
    }

    private func fieldTrigger(_ title: String) -> some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
        } label: {
            HStack(spacing: DesignTokens.Spacing.xs) {
                Image(systemName: "wand.and.sparkles")
                    .font(.system(size: inPanel ? 13 : 11))
                    .foregroundStyle(iconColor)
                    .frame(width: inPanel ? PanelMenuStyle.iconSize : nil, height: inPanel ? PanelMenuStyle.iconSize : nil)
                Text(title)
                    .font(inPanel ? PanelMenuStyle.font : .system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, inPanel ? 0 : 4)
            .frame(width: fieldWidth, height: inPanel ? PanelMenuStyle.height : nil)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background { RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius).fill(.regularMaterial) }
        .overlay {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .strokeBorder(isButtonHovered ? DesignTokens.Colors.glassRowBorderHover : DesignTokens.Colors.glassRowBorder, lineWidth: 0.5)
        }
        .onHover { isButtonHovered = $0 }
        .help("AutoEQ correction")
    }

    private var iconTrigger: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) {
                isExpanded.toggle()
            }
        } label: {
            Image(systemName: "wand.and.sparkles")
                .font(.system(size: 16))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
                .frame(
                    minWidth: DesignTokens.Dimensions.minTouchTarget,
                    minHeight: DesignTokens.Dimensions.minTouchTarget
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isButtonHovered = $0 }
        .help(isExpanded ? "Close AutoEQ" : "AutoEQ correction")
        .animation(DesignTokens.Animation.hover, value: isButtonHovered)
    }

    // MARK: - Popover Content

    private var popoverContent: some View {
        VStack(spacing: 0) {
            AutoEQSearchPanel(
                profileManager: profileManager,
                favoriteIDs: favoriteIDs,
                selectedProfileID: selection?.profileID,
                onSelect: { profile in
                    onSelect(profile)
                    withAnimation(.easeOut(duration: 0.15)) {
                        isExpanded = false
                    }
                },
                onDismiss: {
                    withAnimation(.easeOut(duration: 0.15)) {
                        isExpanded = false
                    }
                },
                onImport: {
                    isExpanded = false
                    onImport()
                },
                onToggleFavorite: onToggleFavorite,
                importErrorMessage: importError,
                looksLikeHeadphones: looksLikeHeadphones,
                isCorrectionEnabled: isCorrectionEnabled,
                onCorrectionToggle: onCorrectionToggle,
                preampEnabled: preampEnabled,
                onPreampToggle: onPreampToggle
            )
        }
        .frame(width: popoverWidth)
        .background(
            VisualEffectBackground(material: .menu, blendingMode: .behindWindow)
                .clipShape(RoundedRectangle(cornerRadius: 8))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(DesignTokens.Colors.glassBorder, lineWidth: 0.5)
        }
    }
}
