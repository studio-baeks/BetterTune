// FineTune/Views/Groups/OutputGroupEntries.swift
// BetterTune: output groups as peers of devices in the popup — one merged priority order and
// the same edit row. Groups that cannot play right now are not shown in the popup at all;
// Settings › Output Groups manages them.
import SwiftUI

/// One row of the normal-mode output list: a device or a group, in priority order.
enum OutputListRow: Identifiable {
    case device(AudioDevice)
    case group(OutputGroup)

    var id: String {
        switch self {
        case .device(let device): return device.uid
        case .group(let group): return group.priorityEntry
        }
    }

    /// Interleaves visible groups with the (already priority-sorted) devices by the merged
    /// priority order. Devices without an entry keep their order after the listed ones; groups
    /// without an entry lead the list.
    static func merge(devices: [AudioDevice], groups: [OutputGroup], priorityOrder: [String]) -> [OutputListRow] {
        let groupByEntry = Dictionary(groups.map { ($0.priorityEntry, $0) }, uniquingKeysWith: { _, latest in latest })
        let deviceByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })
        var rows: [OutputListRow] = []
        var seen = Set<String>()
        for entry in priorityOrder where seen.insert(entry).inserted {
            if let group = groupByEntry[entry] { rows.append(.group(group)) } else if let device = deviceByUID[entry] { rows.append(.device(device)) }
        }
        let leading = groups.filter { !seen.contains($0.priorityEntry) }.map { OutputListRow.group($0) }
        let trailing = devices.filter { !seen.contains($0.uid) }.map { OutputListRow.device($0) }
        return leading + rows + trailing
    }
}

extension AudioEngine {
    /// Groups that take part in the popup's lists: available ones, plus the one that is on.
    var listedOutputGroups: [OutputGroup] {
        let activeID = settingsManager.activeOutputGroupID
        return outputGroups.filter { isOutputGroupAvailable($0) || $0.id == activeID }
    }

    func groupMemberSummary(_ group: OutputGroup, locale: Locale) -> String {
        GroupSummary.members(names: group.memberUIDs.map { memberName(for: $0, locale: locale) }, locale: locale)
    }

    func memberName(for uid: String, locale: Locale) -> String {
        deviceMonitor.device(for: uid)?.name ?? deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? l10n("Disconnected device", locale)
    }
}

/// A group in the edit list: the device edit row with the group's glyph, members caption and the
/// (i) button that opens the group's info sheet, whose Edit button opens the group in Settings.
struct OutputGroupEditEntry: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let group: OutputGroup
    /// Opens Settings › Output Groups on this group.
    let onEdit: () -> Void
    var onDrag: ((ReorderDragEvent) -> Void)? = nil
    /// Snapshot harness only: open with the info sheet showing.
    var initiallyShowsInfo = false

    @State private var showsInfo = false

    var body: some View {
        DeviceEditRow(
            device: .groupPlaceholder(group),
            isDefault: audioEngine.isOutputGroupEngaged && audioEngine.activeOutputGroup?.id == group.id,
            isInputDevice: false,
            isExpanded: showsInfo,
            isHidden: false,
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { showsInfo.toggle() }
            },
            onToggleHidden: {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    showsInfo = false
                    audioEngine.settingsManager.toggleOutputGroupHidden(group.id)
                }
            },
            groupSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol,
            caption: audioEngine.groupMemberSummary(group, locale: locale),
            volume: AnyView(GroupEditVolume(audioEngine: audioEngine, group: group)),
            onDrag: onDrag,
            expandedContent: {
                if showsInfo {
                    GroupInfoSheet(audioEngine: audioEngine, group: group, onEdit: onEdit)
                }
            }
        )
        .onAppear { if initiallyShowsInfo { showsInfo = true } }
    }
}

/// Edit mode: the "+ Add Group" at the right end of the Devices header. Groups are created in
/// Settings, so it only asks for that.
struct GroupAddButton: View {
    let onAdd: () -> Void

    @State private var isAddHovered = false

    var body: some View {
        Button(action: onAdd) {
            // Icon and words, like the group card's footer links: a bare "+" did not say what it adds.
            HStack(spacing: 4) {
                Image(systemName: "plus")
                Text("Add Group")
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(isAddHovered ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isAddHovered = $0 }
        .help("New Group")
        .accessibilityLabel("New Group")
    }
}

/// The small gear next to "+ Add Group": opens Settings on the Output Groups tab.
struct GroupSettingsButton: View {
    let onOpen: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: onOpen) {
            Image(systemName: "gearshape")
                .font(.system(size: 11))
                .foregroundStyle(isHovered ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Output group settings")
        .accessibilityLabel("Output group settings")
    }
}

/// The trailing controls of the Devices header in edit mode.
struct GroupHeaderControls: View {
    let onAdd: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        // Ends at the right edge of the rows' last slot (row inset, gear centred in a slot).
        HStack(spacing: DesignTokens.Spacing.xs) {
            GroupAddButton(onAdd: onAdd)
            GroupSettingsButton(onOpen: onOpenSettings)
        }
        .padding(.trailing, DesignTokens.Spacing.sm)
    }
}

/// The volume of a group in edit mode: the active group's shared volume, like its normal row. A
/// group that is not on is inert there (dimmed) and stays so here.
struct GroupEditVolume: View {
    let audioEngine: AudioEngine
    let group: OutputGroup

    private var isOn: Bool { audioEngine.isOutputGroupEngaged && audioEngine.activeOutputGroup?.id == group.id }

    var body: some View {
        EditVolumeControls(
            fraction: VolumeMapping.sliderFraction(forSystemGain: audioEngine.groupVolume(for: group), tier: audioEngine.groupVolumeBackend(for: group)),
            isMuted: audioEngine.isGroupMuted(for: group),
            onFraction: { audioEngine.setGroupVolume(VolumeMapping.systemGain(forSliderFraction: $0, tier: audioEngine.groupVolumeBackend)) },
            setMuted: { audioEngine.setGroupMuted($0) }
        )
        .opacity(isOn ? 1 : 0.4)
        .allowsHitTesting(isOn)
    }
}
