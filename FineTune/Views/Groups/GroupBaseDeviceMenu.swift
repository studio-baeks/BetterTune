// FineTune/Views/Groups/GroupBaseDeviceMenu.swift
// BetterTune: the "Base device" row of an expanded group and of its info sheet. The base (clock)
// device is the one the other members follow; Auto lets the app pick by the ordering rule.
import AppKit
import SwiftUI

/// What the menu offers and how Auto reads, kept free of views so it can be tested.
enum GroupBaseDeviceChoice {
    struct Option: Identifiable, Equatable {
        /// The member's device UID, or `autoID`.
        let id: String
        let title: String
        let icon: NSImage?
        var uid: String? { id == GroupBaseDeviceChoice.autoID ? nil : id }

        static func == (lhs: Option, rhs: Option) -> Bool { lhs.id == rhs.id && lhs.title == rhs.title }
    }

    static let autoID = "__auto__"

    /// "Auto (Speakers)": Auto with the device it resolves to right now, plain "Auto" with none.
    static func autoTitle(resolvedName: String?, locale: Locale) -> String {
        guard let resolvedName else { return l10n("Auto", locale) }
        return l10n("Auto (\(resolvedName))", locale)
    }

    /// An explicit choice that is no longer a member reads as Auto, like the Settings editor.
    static func selectedID(for group: OutputGroup) -> String {
        guard let uid = group.clockDeviceUID, group.member(for: uid) != nil else { return autoID }
        return uid
    }
}

extension AudioEngine {
    /// Sets the group's base device (nil = Auto) through the same save path as the editors, so a
    /// running group re-clocks live (default output, follow-default fan-out, lanes and the bus).
    func setGroupClock(_ uid: String?, groupID: UUID) {
        guard var latest = outputGroups.first(where: { $0.id == groupID }) else { return }
        guard latest.clockDeviceUID != uid else { return }
        latest.clockDeviceUID = uid
        saveOutputGroup(latest)
    }

    func groupBaseDeviceOptions(for group: OutputGroup, locale: Locale) -> [GroupBaseDeviceChoice.Option] {
        let resolved = resolvedClockUID(for: group).map { memberName(for: $0, locale: locale) }
        var options = [GroupBaseDeviceChoice.Option(
            id: GroupBaseDeviceChoice.autoID,
            title: GroupBaseDeviceChoice.autoTitle(resolvedName: resolved, locale: locale),
            icon: nil)]
        for member in group.members {
            let device = deviceMonitor.device(for: member.deviceUID)
            let icon = device.flatMap { d in
                DeviceIconResolver.displayIcon(
                    overrideSymbol: settingsManager.getDeviceIconOverride(for: d.uid),
                    automatic: d.icon,
                    deviceName: d.name)
            }
            options.append(.init(id: member.deviceUID, title: memberName(for: member.deviceUID, locale: locale), icon: icon))
        }
        return options
    }
}

/// The dropdown itself: the app's DropdownMenu in the panel's trigger size.
struct GroupBaseDeviceMenu: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let group: OutputGroup
    var width: CGFloat = DesignTokens.Dimensions.panelControlWidth

    var body: some View {
        let options = audioEngine.groupBaseDeviceOptions(for: group, locale: locale)
        let selectedID = GroupBaseDeviceChoice.selectedID(for: group)
        DropdownMenu(
            items: options,
            selectedItem: options.first { $0.id == selectedID },
            maxVisibleItems: 6,
            width: width,
            popoverWidth: 220,
            onSelect: { audioEngine.setGroupClock($0.uid, groupID: group.id) },
            label: { item in
                HStack(spacing: DesignTokens.Spacing.xs) {
                    // Auto's trigger drops its glyph so the resolved device name gets the room.
                    if item?.id != GroupBaseDeviceChoice.autoID { glyph(item) }
                    Text(item?.title ?? "")
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(PanelMenuStyle.font)
                .frame(height: PanelMenuStyle.height)
            },
            itemContent: { item, isSelected in
                HStack(spacing: DesignTokens.Spacing.xs) {
                    glyph(item)
                    Text(item.title).lineLimit(1)
                    Spacer(minLength: 0)
                    if isSelected {
                        Image(systemName: "checkmark")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(DesignTokens.Colors.accentPrimary)
                    }
                }
            }
        )
        .help("The group plays on this device's clock and the other members follow it. Auto picks built-in speakers first, then a wired device, and Bluetooth last.")
    }

    @ViewBuilder
    private func glyph(_ item: GroupBaseDeviceChoice.Option?) -> some View {
        if let item, item.id != GroupBaseDeviceChoice.autoID {
            if let icon = item.icon {
                Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                    .frame(width: PanelMenuStyle.iconSize, height: PanelMenuStyle.iconSize)
            } else {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 11))
                    .frame(width: PanelMenuStyle.iconSize, height: PanelMenuStyle.iconSize)
            }
        } else {
            Image(systemName: "wand.and.stars")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: PanelMenuStyle.iconSize, height: PanelMenuStyle.iconSize)
        }
    }
}

/// "Base device" label at the left, the dropdown at the right: one row of a panel card.
struct GroupBaseDeviceRow: View {
    let audioEngine: AudioEngine
    let group: OutputGroup

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            PanelLabel("Base device")
            Spacer(minLength: 0)
            GroupBaseDeviceMenu(audioEngine: audioEngine, group: group)
        }
        .panelRow()
    }
}
