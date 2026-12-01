// FineTune/Views/Groups/OutputGroupRows.swift
// BetterTune: output groups rendered as rows at the top of the popup's output device list
// (GR-1…GR-9, DL-1…DL-7, LN-1…LN-4, IN-2).
import AppKit
import SwiftUI

enum GroupEditorTarget: Equatable {
    case new
    case existing(UUID)
}

/// Hosts the draft-based inline editor under a group row or the New Group row.
struct GroupEditorHost: View {
    let draft: GroupDraft
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?

    var body: some View {
        GroupInlineEditor(
            draft: draft,
            audioEngine: audioEngine,
            onSave: { group in
                audioEngine.saveOutputGroup(group)
                close()
            },
            onCancel: { close() },
            onDelete: {
                audioEngine.deleteOutputGroup(draft.id)
                close()
            }
        )
        .id(draft.id)
        .transition(.opacity)
    }

    private func close() {
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { editorTarget = nil }
    }
}

struct OutputGroupRows: View {
    let audioEngine: AudioEngine
    /// Renders only this group (the popup interleaves groups with devices); nil shows all.
    var onlyGroupID: UUID?
    /// The group row that has keyboard focus, if any.
    var focusedGroupID: UUID?
    /// Group that starts expanded (used by the snapshot harness).
    var initiallyExpandedGroupID: UUID?
    /// Opens Settings on the Output Groups tab, optionally on a group.
    let onOpenSettings: (UUID?) -> Void
    /// Last AutoEQ import failure, shown in the wand popover.
    var autoEQImportError: String?
    /// Starts an AutoEQ profile import for a member device.
    var onAutoEQImport: (String) -> Void = { _ in }
    var isPopupVisible: Bool = true
    @State private var expandedGroupID: UUID?
    /// Members whose EQ panel is open, as "groupID|deviceUID".
    @State private var openEQ: Set<String> = []
    /// Member whose EQ panel starts open (used by the snapshot harness).
    var initiallyEQMemberUID: String?
    @State private var latencyByUID: [String: DeviceLatencyReport] = [:]
    @State private var ioMsByGroup: [UUID: Double] = [:]

    private var groups: [OutputGroup] {
        audioEngine.outputGroups.filter { onlyGroupID == nil || $0.id == onlyGroupID }
    }

    var body: some View {
        // A container (not `Group`) so the lifecycle modifiers below fire even while empty.
        VStack(alignment: .leading, spacing: 0) {
            ForEach(groups) { group in
                groupRow(group)
                    .id(PopupKeyboardNavModel.RowID.group(id: group.id))
            }
        }
        .onAppear {
            if expandedGroupID == nil { expandedGroupID = initiallyExpandedGroupID }
            if let uid = initiallyEQMemberUID, let id = initiallyExpandedGroupID { openEQ.insert("\(id)|\(uid)") }
            rememberNames()
            refreshLatency()
        }
        .onChange(of: audioEngine.outputDevices) { _, _ in
            rememberNames()
            refreshLatency()
        }
        .onChange(of: audioEngine.settingsManager.appSettings.ioBufferFrames) { _, _ in refreshLatency() }
        .onChange(of: expandedGroupID) { _, _ in refreshLatency() }
        .onChange(of: groups.flatMap(\.memberUIDs)) { _, _ in refreshLatency() }
        .onChange(of: groups.map(\.id)) { _, ids in
            if let expanded = expandedGroupID, !ids.contains(expanded) { expandedGroupID = nil }
        }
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
            isFocused: focusedGroupID == group.id,
            // A group's volume is its members' shared hardware volume, shown on the app
            // slider scale like the master it replaces.
            masterVolume: VolumeMapping.sliderToGain(VolumeMapping.sliderFraction(forSystemGain: audioEngine.groupVolume, tier: audioEngine.groupVolumeBackend)),
            isMasterMuted: audioEngine.isGroupMuted,
            tooltip: pathTooltip(for: group),
            getLevel: { audioEngine.outputLevel(forGroup: group) },
            isPopupVisible: isPopupVisible,
            onToggle: { audioEngine.selectOutputGroup(group.id) },
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expandedGroupID = expandedGroupID == group.id ? nil : group.id
                }
            },
            onMasterVolume: { gain in
                let fraction = VolumeMapping.gainToSlider(gain)
                audioEngine.setGroupVolume(VolumeMapping.systemGain(forSliderFraction: fraction, tier: audioEngine.groupVolumeBackend))
            },
            onMasterMute: { audioEngine.setGroupMuted($0) },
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
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(group.members.enumerated()), id: \.element.id) { index, member in
                let device = audioEngine.deviceMonitor.device(for: member.deviceUID)
                let report = latencyByUID[member.deviceUID]
                let eqKey = "\(group.id)|\(member.deviceUID)"
                if index > 0 { PanelSeparator() }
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
                    effectiveTrim: audioEngine.effectiveMemberTrim(groupID: group.id, deviceUID: member.deviceUID),
                    isEQOpen: openEQ.contains(eqKey),
                    isEQActive: audioEngine.isMemberEffectActive(groupID: group.id, deviceUID: member.deviceUID),
                    onToggleEQ: {
                        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                            if !openEQ.insert(eqKey).inserted { openEQ.remove(eqKey) }
                        }
                    },
                    onTrim: { audioEngine.setMemberTrim(groupID: group.id, deviceUID: member.deviceUID, db: $0) },
                    onChange: { audioEngine.updateGroupMember(groupID: group.id, member: $0) },
                    onSolo: {
                        audioEngine.setSoloedDevice(audioEngine.soloedDeviceUID == member.deviceUID ? nil : member.deviceUID)
                    }
                ) {
                    DeviceEffectsPanel(audioEngine: audioEngine, deviceUID: member.deviceUID, groupID: group.id,
                                       importError: autoEQImportError, onImport: onAutoEQImport)
                }
            }

            PanelSeparator()

            let balancePoints = audioEngine.balancePointCount(groupID: group.id)
            if balancePoints > 0 {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("Balance: \(balancePoints) point\(balancePoints == 1 ? "" : "s")")
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .help("Trims are keyed along the group volume and blended between points")
                    GroupActionLink(title: "Reset", symbol: "arrow.counterclockwise") {
                        audioEngine.resetGroupBalance(groupID: group.id)
                    }
                    .help("Clear the balance points and keep today's trims")
                    Spacer(minLength: 0)
                }
                .padding(.leading, DesignTokens.Dimensions.panelInset)
                .padding(.bottom, DesignTokens.Spacing.sm)
            }

            HStack(spacing: DesignTokens.Spacing.md) {
                GroupActionLink(title: "Group settings and alignment test", symbol: "slider.horizontal.3") {
                    onOpenSettings(group.id)
                }

                Spacer(minLength: 0)

                if isOn || audioEngine.isOutputGroupAvailable(group) {
                    GroupActionLink(title: "Auto align", symbol: "wand.and.stars") {
                        audioEngine.autoAlignOutputGroup(group.id)
                    }
                    .help("Set delays from the latency each device reports")
                }
            }
            .padding(.leading, DesignTokens.Dimensions.panelInset)
            .padding(.trailing, DesignTokens.Spacing.xs)
        }
        .padding(.top, DesignTokens.Spacing.md)
        .padding(.bottom, DesignTokens.Spacing.xs)
        .frame(maxWidth: .infinity, alignment: .leading)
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
    var isFocused: Bool = false
    let masterVolume: Float
    let isMasterMuted: Bool
    let tooltip: String
    /// Level of the audio going to the group's members (nil leaves the meter column empty).
    var getLevel: (() -> Float)?
    var isPopupVisible: Bool = true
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

    /// Like a device: a click only selects. An engaged group stays on until another device is
    /// chosen; an unavailable one stays off.
    private func select() {
        if !isOn && !isUnavailable { onToggle() }
    }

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
        ExpandableGlassRow(isExpanded: isExpanded, isFocused: isFocused) {
            header
        } expandedContent: {
            expandedContent()
        }
    }

    private var header: some View {
        // Same columns as a device row: meter, badge, name, mute, slider, value, three trailing slots.
        HStack(spacing: DesignTokens.Spacing.sm) {
            RowLevelMeter(isMuted: isMasterMuted, isPopupVisible: isPopupVisible, getLevel: isOn ? getLevel : nil)

            // The badge selects the group.
            DeviceBadge(
                icon: nil,
                isSelected: isOn,
                fallbackSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol
            )
            .opacity(isUnavailable ? 0.55 : 1)
            .contentShape(Rectangle())
            .onTapGesture(perform: select)
            .rowIconSlot()

            VStack(alignment: .leading, spacing: 1) {
                Text(group.name)
                    .font(isOn ? DesignTokens.Typography.rowNameBold : DesignTokens.Typography.rowName)
                    .lineLimit(1)
                Text(unavailableReason ?? summary)
                    .font(DesignTokens.Typography.rowSubtitle)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isUnavailable ? 0.55 : 1)
            .contentShape(Rectangle())
            .onTapGesture(perform: select)
            .help(tooltip)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("Use \(group.name)")

            // Inert until the group is on.
            Group {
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
                .frame(width: DesignTokens.Dimensions.rowSliderWidth)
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
            .opacity(isOn ? 1 : 0.4)
            .allowsHitTesting(isOn)

            GroupExpandButton(isExpanded: isExpanded, name: group.name, action: onToggleExpand)
                .rowTrailingSlot()
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
    }
}

/// The trailing button of a group row: a chevron that turns down while the members are shown.
struct GroupExpandButton: View {
    let isExpanded: Bool
    let name: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.right")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(isHovered || isExpanded ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowTrailingSlot)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowButtonHover(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowTrailingSlot)
        .onHover { isHovered = $0 }
        .help(isExpanded ? "Hide devices" : "Show devices")
        .accessibilityLabel(isExpanded ? "Hide devices of \(name)" : "Show devices of \(name)")
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isExpanded)
        .animation(DesignTokens.Animation.hover, value: isHovered)
    }
}

// MARK: - New group row and hint

/// Subtle "New Group" row at the end of the output device list in edit mode; the draft
/// editor expands right under it.
struct NewGroupRow: View {
    let audioEngine: AudioEngine
    @Binding var editorTarget: GroupEditorTarget?
    @State private var isHovered = false

    @State private var draft: GroupDraft?

    private var isOpen: Bool { editorTarget == .new }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    if !isOpen { draft = newDraft() }
                    editorTarget = isOpen ? nil : .new
                }
            } label: {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .frame(width: 28, height: 28)
                    Text("New Group")
                        .font(DesignTokens.Typography.rowName)
                    Spacer()
                }
                .foregroundStyle(isHovered || isOpen ? DesignTokens.Colors.textSecondary : DesignTokens.Colors.textTertiary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isHovered = $0 }
            .help("Create a group of output devices")

            if isOpen {
                GroupEditorHost(draft: draft ?? newDraft(),audioEngine: audioEngine, editorTarget: $editorTarget)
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

/// One-line discovery hint under the device list.
struct GroupsHint: View {
    var body: some View {
        Text("Play on several outputs at once: Edit \u{2192} New Group")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .padding(.horizontal, DesignTokens.Spacing.sm)
            .padding(.top, DesignTokens.Spacing.xs)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Member row

/// One device inside an expanded group: name, connection state and reported latency, mute,
/// solo and the EQ button on the header line; delay and trim on the panel grid below; the
/// member's unified EQ panel under them while it is open.
struct GroupMemberRow<EQPanel: View>: View {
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
    let effectiveTrim: Float
    let isEQOpen: Bool
    let isEQActive: Bool
    let onToggleEQ: () -> Void
    let onTrim: (Float) -> Void
    let onChange: (GroupMember) -> Void
    let onSolo: () -> Void
    @ViewBuilder let eqPanel: EQPanel

    private var subtitle: String {
        var parts: [String] = []
        parts.append(isConnected ? "Connected" : "Not connected")
        if isClock { parts.append("Clock") }
        if !member.isRequired { parts.append("Optional") }
        return parts.joined(separator: " \u{00B7} ")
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
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            header
                .padding(.leading, DesignTokens.Dimensions.panelInset)

            Group {
                // Delay and Trim share the panel grid: label, then the controls.
                PanelRow(label: "Delay") {
                    DelayControl(delayMs: member.delayMs, sampleRate: sampleRate) { ms in
                        var next = member
                        next.delayMs = GroupMember.clampDelay(ms)
                        onChange(next)
                    }
                }
                PanelRow(label: "Trim") {
                    TrimControl(
                        trimDB: effectiveTrim,
                        sliderInset: 20,
                        trailingWidth: DesignTokens.Dimensions.delayDistanceWidth
                    ) { db in
                        onTrim(db)
                    }
                }
            }
            .opacity(isConnected ? 1 : 0.6)

            if isEQOpen {
                eqPanel
                    .transition(.opacity)
            }
        }
    }

    private var header: some View {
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
            .frame(width: DesignTokens.Dimensions.rowIconSlot)
            .padding(.trailing, 2)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(DesignTokens.Typography.pickerText)
                    .lineLimit(1)
                // One quiet caption: state, clock, and the reported latency.
                Text(caption)
                    .font(DesignTokens.Typography.rowSubtitle)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
                    .help(latencyHelp)
                    .accessibilityLabel(latency.map { "\(subtitle). Reported latency \(Self.ms($0.totalMs)) milliseconds" } ?? subtitle)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(isConnected ? 1 : 0.6)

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

            EQToggleButton(isExpanded: isEQOpen, isActive: isEQActive, action: onToggleEQ)
                .rowTrailingSlot()
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
    }

    private var caption: String {
        guard let latency else { return subtitle }
        return "\(subtitle) \u{00B7} \(Self.ms(latency.totalMs)) ms"
    }
}

/// Quiet text action under an expanded group.
private struct GroupActionLink: View {
    let title: String
    let symbol: String
    let action: () -> Void
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                Text(title)
            }
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(isHovered ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
