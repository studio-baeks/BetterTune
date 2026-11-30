// FineTune/Views/Groups/OutputGroupsSection.swift
// BetterTune: "Output Groups" section above the device list in the popup's Output tab
// (GR-1…GR-9, DL-1…DL-7, LN-1…LN-4, IN-2).
import AppKit
import SwiftUI

enum GroupEditorTarget: Equatable {
    case new
    case existing(UUID)
}

struct OutputGroupsSection: View {
    let audioEngine: AudioEngine
    /// The popup is in device edit mode: rows become compact with an edit affordance.
    let isEditing: Bool
    /// Opens Settings on the Output Groups tab, optionally on a group.
    let onOpenSettings: (UUID?) -> Void
    /// The inline editor that is open (new group or an existing one). Owned by the popup so
    /// Escape can close it before leaving edit mode.
    @Binding var editorTarget: GroupEditorTarget?
    /// Enters the popup's edit mode (used by the empty-state hint).
    let onEnterEditMode: () -> Void

    @State private var expandedGroupID: UUID?
    @State private var latencyByUID: [String: DeviceLatencyReport] = [:]
    @State private var ioMsByGroup: [UUID: Double] = [:]

    private var groups: [OutputGroup] { audioEngine.outputGroups }

    var body: some View {
        // A container (not `Group`) so the lifecycle modifiers below fire even while empty.
        VStack(alignment: .leading, spacing: 0) {
            if !isEditing && groups.isEmpty { emptyHint }
            if isEditing || !groups.isEmpty {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        SectionHeader(title: "Output Groups")
                        Spacer()
                        if isEditing { newGroupButton }
                    }
                    .padding(.bottom, DesignTokens.Spacing.xs)

                    ForEach(groups) { group in
                        if isEditing {
                            GroupEditRow(
                                group: group,
                                summary: summary(for: group),
                                isEditorOpen: editorTarget == .existing(group.id),
                                onEdit: { toggleEditor(.existing(group.id)) }
                            )
                            if editorTarget == .existing(group.id) {
                                inlineEditor(GroupDraft(editing: group))
                            }
                        } else {
                            groupRow(group)
                        }
                    }

                    if isEditing && editorTarget == .new {
                        inlineEditor(newDraft())
                    }

                    if isEditing && groups.isEmpty && editorTarget != .new {
                        Text("Play on several devices at once, with each one's timing matched.")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                            .padding(.vertical, DesignTokens.Spacing.xs)
                    }

                    Divider()
                        .padding(.vertical, DesignTokens.Spacing.xs)

                    SectionHeader(title: "Devices")
                        .padding(.bottom, DesignTokens.Spacing.xs)
                }
            }
        }
        .onAppear {
            rememberNames()
            refreshLatency()
        }
        .onChange(of: audioEngine.outputDevices) { _, _ in
            rememberNames()
            refreshLatency()
        }
        .onChange(of: audioEngine.settingsManager.appSettings.ioBufferFrames) { _, _ in refreshLatency() }
        .onChange(of: expandedGroupID) { _, _ in refreshLatency() }
        .onChange(of: isEditing) { _, editing in
            if !editing { editorTarget = nil }
        }
        .onChange(of: groups.flatMap(\.memberUIDs)) { _, _ in refreshLatency() }
        .onChange(of: groups.map(\.id)) { _, ids in
            if let expanded = expandedGroupID, !ids.contains(expanded) { expandedGroupID = nil }
        }
    }

    // MARK: New group

    private var newGroupButton: some View {
        Button {
            toggleEditor(.new)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "plus")
                    .font(.system(size: 9, weight: .bold))
                Text("New Group")
            }
        }
        .buttonStyle(.plain)
        .font(DesignTokens.Typography.caption)
        .foregroundStyle(DesignTokens.Colors.textSecondary)
        .glassButtonStyle()
        .help("Create a group of output devices")
    }

    private func newDraft() -> GroupDraft {
        let devices = audioEngine.prioritySortedOutputDevices.filter {
            !audioEngine.settingsManager.isOutputDeviceHidden($0.uid)
        }
        return GroupDraft(
            existingNames: groups.map(\.name),
            defaultUID: audioEngine.deviceVolumeMonitor.defaultDeviceUID,
            orderedUIDs: devices.map(\.uid)
        )
    }

    private func toggleEditor(_ target: GroupEditorTarget) {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            editorTarget = editorTarget == target ? nil : target
        }
    }

    private func inlineEditor(_ draft: GroupDraft) -> some View {
        GroupInlineEditor(
            draft: draft,
            audioEngine: audioEngine,
            onSave: { group in
                audioEngine.saveOutputGroup(group)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { editorTarget = nil }
            },
            onCancel: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { editorTarget = nil }
            },
            onDelete: {
                audioEngine.deleteOutputGroup(draft.id)
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { editorTarget = nil }
            }
        )
        .id(draft.id)
        .transition(.opacity)
    }

    private var emptyHint: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "hifispeaker.2")
                .font(.system(size: 11))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            Text("Play on several outputs at once")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            Spacer(minLength: 0)
            Button("Create a group") {
                onEnterEditMode()
                editorTarget = .new
            }
            .buttonStyle(.plain)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.accentPrimary)
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    // MARK: Group row

    @ViewBuilder
    private func groupRow(_ group: OutputGroup) -> some View {
        let isOn = audioEngine.activeOutputGroup?.id == group.id
        let reason = unavailableReason(for: group)
        OutputGroupRow(
            group: group,
            summary: summary(for: group),
            isOn: isOn,
            unavailableReason: isOn ? nil : reason,
            isExpanded: expandedGroupID == group.id,
            masterVolume: audioEngine.masterVolume,
            isMasterMuted: audioEngine.isMasterMuted,
            tooltip: pathTooltip(for: group),
            onToggle: { audioEngine.toggleOutputGroup(group.id) },
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expandedGroupID = expandedGroupID == group.id ? nil : group.id
                }
            },
            onMasterVolume: { audioEngine.setMasterVolume($0) },
            onMasterMute: { audioEngine.setMasterMuted($0) },
            expandedContent: {
                if expandedGroupID == group.id {
                    membersPanel(group, isOn: isOn)
                }
            }
        )
    }

    private func membersPanel(_ group: OutputGroup, isOn: Bool) -> some View {
        let clock = audioEngine.resolvedClockUID(for: group)
        let ioMs = ioMsByGroup[group.id] ?? 0
        return VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            ForEach(group.members) { member in
                let device = audioEngine.deviceMonitor.device(for: member.deviceUID)
                let report = latencyByUID[member.deviceUID]
                GroupMemberRow(
                    member: member,
                    name: device?.name ?? (audioEngine.deviceDisplayName(for: member.deviceUID) ?? GroupDeviceNames.name(for: member.deviceUID)) ?? "Disconnected device",
                    icon: device.flatMap { d in
                        DeviceIconResolver.displayIcon(
                            overrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: d.uid),
                            automatic: d.icon,
                            deviceName: d.name
                        )
                    },
                    isConnected: device != nil,
                    isClock: member.deviceUID == clock,
                    isGroupOn: isOn,
                    isSoloed: audioEngine.soloedDeviceUID == member.deviceUID,
                    latency: report,
                    path: report.map { PathLatency(ioMs: ioMs, delayMs: member.delayMs, reportedMs: $0.totalMs) },
                    sampleRate: report?.sampleRate ?? 48_000,
                    onChange: { audioEngine.updateGroupMember(groupID: group.id, member: $0) },
                    onSolo: {
                        audioEngine.setSoloedDevice(audioEngine.soloedDeviceUID == member.deviceUID ? nil : member.deviceUID)
                    }
                )
            }

            Button {
                onOpenSettings(group.id)
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "slider.horizontal.3")
                    Text("Group settings and alignment test")
                }
            }
            .buttonStyle(.plain)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
        }
        .padding(DesignTokens.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                .fill(DesignTokens.Colors.recessedBackground)
        )
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.xxs)
    }

    // MARK: Text

    private func displayName(for uid: String) -> String {
        audioEngine.deviceMonitor.device(for: uid)?.name ?? audioEngine.deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? "Disconnected device"
    }

    private func summary(for group: OutputGroup) -> String {
        GroupSummary.members(names: group.memberUIDs.map(displayName(for:)))
    }

    private func unavailableReason(for group: OutputGroup) -> String? {
        guard !audioEngine.isOutputGroupAvailable(group) else { return nil }
        let connected = group.memberUIDs.filter { audioEngine.deviceMonitor.device(for: $0) != nil }
        let missing = group.members
            .filter { $0.isRequired && audioEngine.deviceMonitor.device(for: $0.deviceUID) == nil }
            .map { displayName(for: $0.deviceUID) }
        return GroupSummary.unavailableReason(connectedCount: connected.count, missing: missing)
    }

    /// IN-2: when each member's sound arrives, shown as the group row's tooltip.
    private func pathTooltip(for group: OutputGroup) -> String {
        let ioMs = ioMsByGroup[group.id] ?? 0
        let entries: [(name: String, path: PathLatency)] = group.members.compactMap { member in
            guard let report = latencyByUID[member.deviceUID] else { return nil }
            return (displayName(for: member.deviceUID),
                    PathLatency(ioMs: ioMs, delayMs: member.delayMs, reportedMs: report.totalMs))
        }
        return PathLatency.tooltip(for: entries)
    }

    // MARK: Data

    private func rememberNames() {
        GroupDeviceNames.remember(audioEngine.outputDevices.map { ($0.uid, $0.name) })
    }

    /// Reads reported latencies and IO periods. Only runs on appear, device changes, expand
    /// and buffer changes — never per slider tick.
    private func refreshLatency() {
        var reports: [String: DeviceLatencyReport] = [:]
        for group in groups {
            for uid in group.memberUIDs {
                if let id = audioEngine.deviceMonitor.device(for: uid)?.id, let report = id.readOutputLatencyReport() {
                    reports[uid] = report
                }
            }
        }
        latencyByUID = reports

        let configured = audioEngine.settingsManager.appSettings.ioBufferFrames
        var ioMs: [UUID: Double] = [:]
        for group in groups {
            let clock = audioEngine.resolvedClockUID(for: group)
            let clockID = clock.flatMap { audioEngine.deviceMonitor.device(for: $0)?.id }
            let frames = configured > 0 ? Int(configured) : Int(clockID?.readBufferFrameSize() ?? 0)
            let rate = clock.flatMap { reports[$0]?.sampleRate } ?? 48_000
            ioMs[group.id] = PathLatency.ioPeriodMs(bufferFrames: frames, sampleRate: rate)
        }
        ioMsByGroup = ioMs
    }
}

// MARK: - Group row

/// One output group: icon, name, member summary, and (when on) the group master controls.
struct OutputGroupRow<Expanded: View>: View {
    let group: OutputGroup
    let summary: String
    let isOn: Bool
    /// Non-nil when the group cannot be turned on right now.
    let unavailableReason: String?
    let isExpanded: Bool
    let masterVolume: Float
    let isMasterMuted: Bool
    let tooltip: String
    let onToggle: () -> Void
    let onToggleExpand: () -> Void
    let onMasterVolume: (Float) -> Void
    let onMasterMute: (Bool) -> Void
    @ViewBuilder let expandedContent: () -> Expanded

    @State private var dragOverrideValue: Double?
    @State private var isDraggingSlider = false

    private var sliderValue: Double {
        dragOverrideValue ?? VolumeMapping.gainToSlider(masterVolume)
    }

    private var displayedPercentage: Int { Int(round(sliderValue * 100)) }
    private var showMutedIcon: Bool { isMasterMuted || displayedPercentage == 0 }
    private var isUnavailable: Bool { unavailableReason != nil }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { sliderValue },
            set: { newValue in
                dragOverrideValue = newValue
                onMasterVolume(VolumeMapping.sliderToGain(newValue))
                if isMasterMuted && newValue > 0 { onMasterMute(false) }
            }
        )
    }

    var body: some View {
        ExpandableGlassRow(isExpanded: isExpanded) {
            header
        } expandedContent: {
            expandedContent()
        }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                DeviceBadge(
                    icon: nil,
                    isSelected: isOn,
                    fallbackSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol
                )

                VStack(alignment: .leading, spacing: 1) {
                    Text(group.name)
                        .font(isOn ? DesignTokens.Typography.rowNameBold : DesignTokens.Typography.rowName)
                        .lineLimit(1)
                    Text(unavailableReason ?? summary)
                        .font(.system(size: 9))
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .opacity(isUnavailable ? 0.55 : 1)
            .contentShape(Rectangle())
            .onTapGesture {
                // An unavailable group stays off; a group that is on can always be turned off.
                if isOn || !isUnavailable { onToggle() }
            }
            .help(tooltip)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel(isOn ? "Turn off \(group.name)" : "Turn on \(group.name)")

            if isOn {
                MuteButton(isMuted: showMutedIcon, levelFraction: sliderValue) {
                    if showMutedIcon {
                        if displayedPercentage == 0 { onMasterVolume(1) }
                        onMasterMute(false)
                    } else {
                        onMasterMute(true)
                    }
                }

                LiquidGlassSlider(
                    value: sliderBinding,
                    showUnityMarker: false,
                    onEditingChanged: { editing in
                        isDraggingSlider = editing
                        if !editing { dragOverrideValue = nil }
                    }
                )
                .frame(width: DesignTokens.Dimensions.sliderWidth)
                .opacity(showMutedIcon ? 0.5 : 1)
                .scrollWheelStep(sliderBinding, in: 0.0...1.0)
                .onChange(of: masterVolume) { _, newVolume in
                    if !isDraggingSlider, let override = dragOverrideValue,
                       VolumeMapping.isOverrideStale(override: override, gain: newVolume) {
                        dragOverrideValue = nil
                    }
                }

                EditablePercentage(
                    percentage: Binding(
                        get: { Int(round(sliderValue * 100)) },
                        set: { onMasterVolume(VolumeMapping.sliderToGain(Double($0) / 100)) }
                    ),
                    range: 0...100
                )
            }

            Button(action: onToggleExpand) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(isExpanded ? 90 : 0))
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(DesignTokens.Colors.interactiveDefault)
            .help(isExpanded ? "Hide devices" : "Show devices")
            .accessibilityLabel(isExpanded ? "Hide devices of \(group.name)" : "Show devices of \(group.name)")
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
    }
}

// MARK: - Edit-mode row

/// Compact group row for the popup's edit mode.
struct GroupEditRow: View {
    let group: OutputGroup
    let summary: String
    var isEditorOpen = false
    let onEdit: () -> Void

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            DeviceBadge(icon: nil, isSelected: false, fallbackSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol)

            VStack(alignment: .leading, spacing: 1) {
                Text(group.name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                Text(summary)
                    .font(.system(size: 9))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.system(size: 11, weight: .medium))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(isHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
            .onHover { isHovered = $0 }
            .help(isEditorOpen ? "Close editor" : "Edit group")
            .accessibilityLabel("Edit \(group.name)")
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
        .hoverableRow()
    }
}

// MARK: - Member row

/// One device inside an expanded group: name, connection state, reported latency, mute, solo,
/// delay and trim.
struct GroupMemberRow: View {
    let member: GroupMember
    let name: String
    let icon: NSImage?
    let isConnected: Bool
    let isClock: Bool
    let isGroupOn: Bool
    let isSoloed: Bool
    let latency: DeviceLatencyReport?
    let path: PathLatency?
    let sampleRate: Double
    let onChange: (GroupMember) -> Void
    let onSolo: () -> Void

    private var subtitle: String {
        var parts: [String] = []
        parts.append(isConnected ? "Connected" : "Not connected")
        if isClock { parts.append("Clock") }
        if !member.isRequired { parts.append("Optional") }
        return parts.joined(separator: " · ")
    }

    private var latencyHelp: String {
        guard let latency else { return "Reported latency unavailable" }
        var lines = [
            "Reported by the device: \(Self.ms(latency.totalMs)) ms",
            "Device \(Self.ms(latency.deviceMs)) + safety offset \(Self.ms(latency.safetyOffsetMs)) + stream \(Self.ms(latency.streamMs))"
        ]
        if let path {
            lines.append("Total arrival: \(Self.ms(path.totalMs)) ms (buffer \(Self.ms(path.ioMs)) + delay \(Self.ms(path.delayMs)) + device \(Self.ms(path.reportedMs)))")
        }
        return lines.joined(separator: "\n")
    }

    private static func ms(_ value: Double) -> String { String(format: "%.1f", value) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Group {
                    if let icon {
                        Image(nsImage: icon).resizable().aspectRatio(contentMode: .fit)
                    } else {
                        Image(systemName: "speaker.wave.2")
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 18, height: 18)

                VStack(alignment: .leading, spacing: 1) {
                    Text(name)
                        .font(.system(size: 12))
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 9))
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                if let latency {
                    Text("\(Self.ms(latency.totalMs)) ms")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .help(latencyHelp)
                        .accessibilityLabel("Reported latency \(Self.ms(latency.totalMs)) milliseconds")
                }

                GroupLaneChip(
                    title: "M",
                    isOn: member.isMuted,
                    tint: DesignTokens.Colors.mutedIndicator,
                    help: member.isMuted ? "Unmute \(name)" : "Mute \(name)"
                ) {
                    var next = member
                    next.isMuted.toggle()
                    onChange(next)
                }

                GroupLaneChip(
                    title: "S",
                    isOn: isSoloed,
                    tint: DesignTokens.Colors.accentPrimary,
                    help: isGroupOn ? (isSoloed ? "Stop soloing \(name)" : "Solo \(name) to check alignment") : "Turn the group on to solo a device",
                    isEnabled: isGroupOn && isConnected,
                    action: onSolo
                )
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                rowLabel("Delay")
                DelayControl(delayMs: member.delayMs, sampleRate: sampleRate) { ms in
                    var next = member
                    next.delayMs = GroupMember.clampDelay(ms)
                    onChange(next)
                }
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                rowLabel("Trim")
                // The inset lines the slider and field up with the delay row above.
                TrimControl(trimDB: member.trimDB, sliderInset: 20) { db in
                    var next = member
                    next.trimDB = GroupMember.clampTrim(db)
                    onChange(next)
                }
                Color.clear.frame(width: 46, height: 1)
            }
        }
        .opacity(isConnected ? 1 : 0.6)
    }

    private func rowLabel(_ text: String) -> some View {
        Text(text)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textSecondary)
            .frame(width: 32, alignment: .leading)
    }
}
