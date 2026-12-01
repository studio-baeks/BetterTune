// FineTune/Views/Groups/OutputGroupEntries.swift
// BetterTune: output groups as peers of devices in the popup — one merged priority order,
// the same edit row, and a GROUPS section for groups that cannot turn on right now.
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

enum OutputGroupAvailability {
    /// Groups that take part in the device list: available ones, plus the one that is on.
    static func split(groups: [OutputGroup], isAvailable: (OutputGroup) -> Bool, activeID: UUID?) -> (listed: [OutputGroup], unavailable: [OutputGroup]) {
        var listed: [OutputGroup] = []
        var unavailable: [OutputGroup] = []
        for group in groups {
            if isAvailable(group) || group.id == activeID { listed.append(group) } else { unavailable.append(group) }
        }
        return (listed, unavailable)
    }

    /// "<names> not connected" for the required members that are missing.
    static func reason(missingNames: [String], hasMembers: Bool) -> String {
        if missingNames.isEmpty { return hasMembers ? String(localized: "Not available") : String(localized: "No devices") }
        return String(localized: "\(missingNames.joined(separator: ", ")) not connected")
    }
}

extension AudioEngine {
    var listedOutputGroups: [OutputGroup] {
        OutputGroupAvailability.split(groups: outputGroups, isAvailable: isOutputGroupAvailable, activeID: settingsManager.activeOutputGroupID).listed
    }

    var unavailableOutputGroups: [OutputGroup] {
        OutputGroupAvailability.split(groups: outputGroups, isAvailable: isOutputGroupAvailable, activeID: settingsManager.activeOutputGroupID).unavailable
    }

    func groupMemberSummary(_ group: OutputGroup) -> String {
        GroupSummary.members(names: group.memberUIDs.map(memberName(for:)))
    }

    func memberName(for uid: String) -> String {
        deviceMonitor.device(for: uid)?.name ?? deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? String(localized: "Disconnected device")
    }

    func groupUnavailableReason(_ group: OutputGroup) -> String {
        let missing = group.members
            .filter { $0.isRequired && deviceMonitor.device(for: $0.deviceUID) == nil }
            .map { memberName(for: $0.deviceUID) }
        return OutputGroupAvailability.reason(missingNames: missing, hasMembers: !group.members.isEmpty)
    }
}

/// A group in the edit list: the device edit row with the group's glyph, members caption and a
/// pencil that expands the inline group editor.
struct OutputGroupEditEntry: View {
    let audioEngine: AudioEngine
    let group: OutputGroup
    let index: Int
    let count: Int
    @Binding var editorTarget: GroupEditorTarget?
    let onReorder: (Int) -> Void

    private var isExpanded: Bool { editorTarget == .existing(group.id) }

    var body: some View {
        DeviceEditRow(
            device: .groupPlaceholder(group),
            priorityIndex: index,
            isDefault: audioEngine.isOutputGroupEngaged && audioEngine.activeOutputGroup?.id == group.id,
            isInputDevice: false,
            deviceCount: count,
            isExpanded: isExpanded,
            isHidden: audioEngine.settingsManager.isOutputGroupHidden(group.id),
            onReorder: onReorder,
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    editorTarget = isExpanded ? nil : .existing(group.id)
                }
            },
            onToggleHidden: { audioEngine.settingsManager.toggleOutputGroupHidden(group.id) },
            groupSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol,
            caption: audioEngine.groupMemberSummary(group),
            expandedContent: {
                if isExpanded {
                    GroupEditorHost(draft: GroupDraft(editing: group), audioEngine: audioEngine, editorTarget: $editorTarget)
                }
            }
        )
    }
}

/// "GROUPS": groups that cannot turn on now. Built like the PAIRED section (edit mode only,
/// after the device list); each row is dimmed and says what is missing.
/// The GROUPS section of edit mode: a header with a "+" at the right end (new group, editor
/// opens under the header), then the groups that cannot play right now. Available groups are
/// part of the device priority list.
struct GroupsEditSection: View {
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?

    @State private var draft: GroupDraft?
    @State private var isAddHovered = false

    private var isNewOpen: Bool { editorTarget == .new }

    var body: some View {
        let groups = audioEngine.unavailableOutputGroups
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionHeader(title: "Groups")
                Spacer()
                Button {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                        if !isNewOpen { draft = newDraft() }
                        editorTarget = isNewOpen ? nil : .new
                    }
                } label: {
                    Image(systemName: isNewOpen ? "xmark" : "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isAddHovered || isNewOpen ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
                        .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .rowButtonHover(width: DesignTokens.Dimensions.editSlot - 4, height: DesignTokens.Dimensions.editSlot - 4)
                .onHover { isAddHovered = $0 }
                .help("New Group")
                .accessibilityLabel("New Group")
                .padding(.trailing, DesignTokens.Spacing.sm)
            }
            .padding(.top, DesignTokens.Spacing.sm)

            if isNewOpen {
                GroupEditorHost(draft: draft ?? newDraft(), audioEngine: audioEngine, editorTarget: $editorTarget)
            }

            ForEach(groups) { group in
                UnavailableGroupRow(
                    group: group,
                    reason: audioEngine.groupUnavailableReason(group),
                    isExpanded: editorTarget == .existing(group.id),
                    onToggleEdit: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            editorTarget = editorTarget == .existing(group.id) ? nil : .existing(group.id)
                        }
                    },
                    expandedContent: {
                        if editorTarget == .existing(group.id) {
                            GroupEditorHost(draft: GroupDraft(editing: group), audioEngine: audioEngine, editorTarget: $editorTarget)
                        }
                    }
                )
            }
        }
    }

    private func newDraft() -> GroupDraft {
        let devices = audioEngine.prioritySortedOutputDevices.filter {
            !audioEngine.settingsManager.isOutputDeviceHidden($0.uid)
        }
        return GroupDraft(
            existingNames: audioEngine.outputGroups.map(\.name),
            defaultUID: audioEngine.displayedDefaultOutputUID,
            orderedUIDs: devices.map(\.uid)
        )
    }
}

struct UnavailableGroupRow<Expanded: View>: View {
    let group: OutputGroup
    let reason: String
    let isExpanded: Bool
    let onToggleEdit: () -> Void
    @ViewBuilder let expandedContent: () -> Expanded

    @State private var isHovered = false

    var body: some View {
        ExpandableGlassRow(isExpanded: isExpanded) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                EditRowLeadSpacer()

                Image(systemName: group.iconSymbol ?? OutputGroup.defaultIconSymbol)
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: DesignTokens.Dimensions.iconSize, height: DesignTokens.Dimensions.iconSize)

                VStack(alignment: .leading, spacing: 1) {
                    Text(group.name)
                        .font(DesignTokens.Typography.rowName)
                        .lineLimit(1)
                    Text(reason)
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .opacity(0.55)

                EditRowSlot { EmptyView() }

                Button(action: onToggleEdit) {
                    Image(systemName: isExpanded ? "xmark" : "pencil")
                        .font(.system(size: 12))
                        .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(isHovered || isExpanded ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
                .onHover { isHovered = $0 }
                .help(isExpanded ? "Close editor" : "Edit group")
                .accessibilityLabel("Edit \(group.name)")
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight)
        } expandedContent: {
            expandedContent()
        }
    }
}
