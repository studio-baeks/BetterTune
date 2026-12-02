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
    static func reason(missingNames: [String], hasMembers: Bool, locale: Locale) -> String {
        if missingNames.isEmpty { return hasMembers ? l10n("Not available", locale) : l10n("No devices", locale) }
        return l10n("\(missingNames.joined(separator: ", ")) not connected", locale)
    }
}

extension AudioEngine {
    var listedOutputGroups: [OutputGroup] {
        OutputGroupAvailability.split(groups: outputGroups, isAvailable: isOutputGroupAvailable, activeID: settingsManager.activeOutputGroupID).listed
    }

    var unavailableOutputGroups: [OutputGroup] {
        OutputGroupAvailability.split(groups: outputGroups, isAvailable: isOutputGroupAvailable, activeID: settingsManager.activeOutputGroupID).unavailable
    }

    func groupMemberSummary(_ group: OutputGroup, locale: Locale) -> String {
        GroupSummary.members(names: group.memberUIDs.map { memberName(for: $0, locale: locale) }, locale: locale)
    }

    func memberName(for uid: String, locale: Locale) -> String {
        deviceMonitor.device(for: uid)?.name ?? deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? l10n("Disconnected device", locale)
    }

    func groupUnavailableReason(_ group: OutputGroup, locale: Locale) -> String {
        let missing = group.members
            .filter { $0.isRequired && deviceMonitor.device(for: $0.deviceUID) == nil }
            .map { memberName(for: $0.deviceUID, locale: locale) }
        return OutputGroupAvailability.reason(missingNames: missing, hasMembers: !group.members.isEmpty, locale: locale)
    }
}

/// A group in the edit list: the device edit row with the group's glyph, members caption and the
/// (i) button that opens the group's info sheet, which has the Edit button for the inline editor.
struct OutputGroupEditEntry: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let group: OutputGroup
    @Binding var editorTarget: GroupEditorTarget?
    var onDrag: ((ReorderDragEvent) -> Void)? = nil
    /// Snapshot harness only: open with the info sheet showing.
    var initiallyShowsInfo = false

    @State private var showsInfo = false

    private var isEditorOpen: Bool { editorTarget == .existing(group.id) }
    private var isExpanded: Bool { isEditorOpen || showsInfo }

    var body: some View {
        DeviceEditRow(
            device: .groupPlaceholder(group),
            isDefault: audioEngine.isOutputGroupEngaged && audioEngine.activeOutputGroup?.id == group.id,
            isInputDevice: false,
            isExpanded: isExpanded,
            isHidden: audioEngine.settingsManager.isOutputGroupHidden(group.id),
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    if isExpanded {
                        showsInfo = false
                        if isEditorOpen { editorTarget = nil }
                    } else {
                        showsInfo = true
                    }
                }
            },
            onToggleHidden: { audioEngine.settingsManager.toggleOutputGroupHidden(group.id) },
            groupSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol,
            caption: audioEngine.groupMemberSummary(group, locale: locale),
            onDrag: onDrag,
            expandedContent: {
                if isEditorOpen {
                    GroupEditorHost(draft: GroupDraft(editing: group), audioEngine: audioEngine, editorTarget: $editorTarget)
                } else if showsInfo {
                    GroupInfoSheet(audioEngine: audioEngine, group: group) {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            showsInfo = false
                            editorTarget = .existing(group.id)
                        }
                    }
                }
            }
        )
        .onAppear { if initiallyShowsInfo { showsInfo = true } }
    }
}

/// Edit mode: the "+" at the right end of the Devices header opens the editor for a new group
/// (it shows under the header, see `NewGroupEditor`). Groups that can play are rows of the device
/// list; this lists the ones that cannot turn on right now after it, dimmed, saying what is missing.
struct GroupAddButton: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?
    @Binding var draft: GroupDraft?

    @State private var isAddHovered = false

    private var isNewOpen: Bool { editorTarget == .new }

    var body: some View {
        Button {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                if !isNewOpen { draft = GroupsEditSection.newDraft(audioEngine, locale) }
                editorTarget = isNewOpen ? nil : .new
            }
        } label: {
            // Icon and words, like the group card's footer links: a bare "+" did not say what it adds.
            HStack(spacing: 4) {
                Image(systemName: isNewOpen ? "xmark" : "plus")
                Text(isNewOpen ? LocalizedStringKey("Cancel") : LocalizedStringKey("Add Group"))
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(isAddHovered || isNewOpen ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isAddHovered = $0 }
        .help("New Group")
        .accessibilityLabel("New Group")
        .padding(.trailing, DesignTokens.Spacing.sm)
    }
}

/// The new-group editor, under the Devices header while the "+" is open.
struct NewGroupEditor: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?
    let draft: GroupDraft?

    var body: some View {
        if editorTarget == .new {
            GroupEditorHost(draft: draft ?? GroupsEditSection.newDraft(audioEngine, locale), audioEngine: audioEngine, editorTarget: $editorTarget)
        }
    }
}

struct GroupsEditSection: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?

    var body: some View {
        let groups = audioEngine.unavailableOutputGroups
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { group in
                UnavailableGroupRow(
                    group: group,
                    reason: audioEngine.groupUnavailableReason(group, locale: locale),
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

    static func newDraft(_ audioEngine: AudioEngine, _ locale: Locale) -> GroupDraft {
        let devices = audioEngine.prioritySortedOutputDevices.filter {
            !audioEngine.settingsManager.isOutputDeviceHidden($0.uid)
        }
        return GroupDraft(
            existingNames: audioEngine.outputGroups.map(\.name),
            defaultUID: audioEngine.displayedDefaultOutputUID,
            orderedUIDs: devices.map(\.uid),
            locale: locale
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

                DeviceBadge(icon: nil, isSelected: false,
                            fallbackSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol)
                    .rowIconSlot()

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
