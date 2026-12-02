// FineTune/Views/Groups/GroupAutoEQPicker.swift
// BetterTune: the AutoEQ wand on a group row. AutoEQ is per physical device and each lane already
// applies its member's profile, so the popover lists the members and opens the same profile
// panel the device rows use for the one you pick.
import SwiftUI

struct GroupAutoEQPicker: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let group: OutputGroup
    var importError: String?
    var onImport: (String) -> Void = { _ in }

    @State private var isExpanded = false
    @State private var isButtonHovered = false
    @State private var selectedUID: String?

    @Environment(\.appearancePreference) private var appearancePreference

    private let popoverWidth: CGFloat = 260

    private var manager: AutoEQProfileManager { audioEngine.autoEQProfileManager }

    private func device(_ uid: String) -> AudioDevice? { audioEngine.deviceMonitor.device(for: uid) }

    private func name(_ uid: String) -> String {
        device(uid)?.name ?? audioEngine.deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? l10n("Disconnected device", locale)
    }

    private func profileName(_ uid: String) -> String? {
        guard let selection = audioEngine.getAutoEQSelection(for: uid) else { return nil }
        let base = manager.profile(for: selection.profileID)?.name ?? manager.catalogEntry(for: selection.profileID)?.name
        guard let base else { return nil }
        return selection.isEnabled ? base : l10n("\(base) (off)", locale)
    }

    private var anyActive: Bool {
        group.memberUIDs.contains { audioEngine.getAutoEQSelection(for: $0)?.isEnabled == true }
    }

    private var anyAssigned: Bool {
        group.memberUIDs.contains { audioEngine.getAutoEQSelection(for: $0) != nil }
    }

    private var iconColor: Color {
        if isExpanded || anyActive { return DesignTokens.Colors.accentPrimary }
        if isButtonHovered { return DesignTokens.Colors.interactiveHover }
        return DesignTokens.Colors.interactiveDefault
    }

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.2)) { isExpanded.toggle() }
        } label: {
            Image(systemName: "wand.and.sparkles")
                .font(.system(size: 16))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(iconColor)
                .frame(minWidth: DesignTokens.Dimensions.minTouchTarget, minHeight: DesignTokens.Dimensions.minTouchTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isButtonHovered = $0 }
        .help(isExpanded ? "Close AutoEQ" : (anyAssigned ? "AutoEQ correction for the devices in this group" : "AutoEQ correction"))
        .accessibilityLabel("AutoEQ for \(group.name)")
        .animation(DesignTokens.Animation.hover, value: isButtonHovered)
        .onChange(of: isExpanded) { _, open in if !open { selectedUID = nil } }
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

    private var popoverContent: some View {
        Group {
            if let uid = selectedUID {
                detail(uid)
            } else {
                list
            }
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

    private var list: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("AutoEQ")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.top, DesignTokens.Spacing.sm)
                .padding(.bottom, DesignTokens.Spacing.xxs)
            ForEach(group.memberUIDs, id: \.self) { uid in
                memberButton(uid)
            }
        }
        .padding(.bottom, DesignTokens.Spacing.xs)
    }

    private func memberButton(_ uid: String) -> some View {
        let connected = device(uid) != nil
        let profile = profileName(uid)
        return Button {
            selectedUID = uid
        } label: {
            HStack(spacing: DesignTokens.Spacing.sm) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(name(uid))
                        .font(DesignTokens.Typography.pickerText)
                        .lineLimit(1)
                    Text(connected ? (profile ?? l10n("No profile", locale)) : l10n("Not connected", locale))
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.interactiveDefault)
            }
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.vertical, 5)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!connected)
        .opacity(connected ? 1 : 0.45)
    }

    private func detail(_ uid: String) -> some View {
        let selection = audioEngine.getAutoEQSelection(for: uid)
        return VStack(spacing: 0) {
            Button {
                selectedUID = nil
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 9, weight: .semibold))
                    Text(name(uid))
                        .font(DesignTokens.Typography.pickerText)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            AutoEQSearchPanel(
                profileManager: manager,
                favoriteIDs: audioEngine.settingsManager.favoriteAutoEQProfileIDs,
                selectedProfileID: selection?.profileID,
                onSelect: { profile in
                    audioEngine.setAutoEQProfile(for: uid, profileID: profile?.id)
                    selectedUID = nil
                },
                onDismiss: { selectedUID = nil },
                onImport: {
                    isExpanded = false
                    onImport(uid)
                },
                onToggleFavorite: { id in
                    if audioEngine.settingsManager.isAutoEQFavorite(id: id) {
                        audioEngine.settingsManager.unfavoriteAutoEQProfile(id: id)
                    } else {
                        audioEngine.settingsManager.favoriteAutoEQProfile(id: id)
                    }
                },
                importErrorMessage: importError,
                looksLikeHeadphones: device(uid)?.supportsAutoEQ ?? true,
                isCorrectionEnabled: selection?.isEnabled ?? false,
                onCorrectionToggle: { enabled in audioEngine.setAutoEQEnabled(for: uid, enabled: enabled) },
                preampEnabled: audioEngine.autoEQPreampEnabled,
                onPreampToggle: { audioEngine.setAutoEQPreampEnabled(!audioEngine.autoEQPreampEnabled) }
            )
        }
    }
}
