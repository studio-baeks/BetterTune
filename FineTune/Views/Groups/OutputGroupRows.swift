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
    @Environment(\.locale) private var locale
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
            masterVolume: VolumeMapping.sliderToGain(VolumeMapping.sliderFraction(forSystemGain: audioEngine.groupVolume(for: group), tier: audioEngine.groupVolumeBackend(for: group))),
            isMasterMuted: audioEngine.isGroupMuted(for: group),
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
            VStack(alignment: .leading, spacing: DesignTokens.Dimensions.cardStackGap) {
            PanelCard {
                GroupBaseDeviceRow(audioEngine: audioEngine, group: group)
            }
            ForEach(Array(group.members.enumerated()), id: \.element.id) { index, member in
                let device = audioEngine.deviceMonitor.device(for: member.deviceUID)
                let report = latencyByUID[member.deviceUID]
                let eqKey = "\(group.id)|\(member.deviceUID)"
                GroupMemberRow(
                    member: member,
                    name: device?.name ?? (audioEngine.deviceDisplayName(for: member.deviceUID) ?? GroupDeviceNames.name(for: member.deviceUID)) ?? l10n("Disconnected device", locale),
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
            }

            let balancePoints = audioEngine.balancePointCount(groupID: group.id)
            if balancePoints > 0 {
                HStack(spacing: DesignTokens.Spacing.sm) {
                    Text("Balance: \(balancePoints) points")
                        .font(DesignTokens.Typography.pickerText)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .help("Trims are keyed along the group volume and blended between points")
                    GroupActionLink(title: "Reset", symbol: "arrow.counterclockwise") {
                        audioEngine.resetGroupBalance(groupID: group.id)
                    }
                    .help("Clear the balance points and keep today's trims")
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, DesignTokens.Dimensions.cardPadding)
                .padding(.top, DesignTokens.Dimensions.cardPadding)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                GroupActionLink(title: "Group settings and alignment test", symbol: "slider.horizontal.3") {
                    onOpenSettings(group.id)
                }

                Spacer(minLength: 0)

                if isOn || audioEngine.isOutputGroupAvailable(group) {
                    GroupActionLink(title: "Auto align", symbol: "wand.and.stars") {
                        audioEngine.autoAlignOutputGroup(group.id)
                    }
                    .help("Sets delays from each device's reported latency. It is a starting point: reported latency is often off, especially over Bluetooth. Finish by ear with the alignment test.")
                }
            }
            .padding(.horizontal, DesignTokens.Dimensions.cardPadding)
            .padding(.top, DesignTokens.Dimensions.cardPadding)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Text

    private func displayName(for uid: String) -> String {
        audioEngine.deviceMonitor.device(for: uid)?.name ?? audioEngine.deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? l10n("Disconnected device", locale)
    }

    private func summary(for group: OutputGroup) -> String {
        GroupSummary.members(names: group.memberUIDs.map(displayName(for:)), locale: locale)
    }

    private func unavailableReason(for group: OutputGroup) -> String? {
        guard !audioEngine.isOutputGroupAvailable(group) else { return nil }
        let connected = group.memberUIDs.filter { audioEngine.deviceMonitor.device(for: $0) != nil }
        let missing = group.members
            .filter { $0.isRequired && audioEngine.deviceMonitor.device(for: $0.deviceUID) == nil }
            .map { displayName(for: $0.deviceUID) }
        return GroupSummary.unavailableReason(connectedCount: connected.count, missing: missing, locale: locale)
    }

    /// IN-2: when each member's sound arrives, shown as the group row's tooltip.
    private func pathTooltip(for group: OutputGroup) -> String {
        let ioMs = ioMsByGroup[group.id] ?? 0
        let entries: [(name: String, path: PathLatency)] = group.members.compactMap { member in
            guard let report = latencyByUID[member.deviceUID] else { return nil }
            return (displayName(for: member.deviceUID),
                    PathLatency(ioMs: ioMs, delayMs: member.delayMs, reportedMs: report.totalMs))
        }
        return PathLatency.tooltip(for: entries, locale: locale)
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
        ExpandableGlassRow(isExpanded: isExpanded, isFocused: isFocused, usesCardPadding: true) {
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
    @Environment(\.locale) private var locale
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
        parts.append(isConnected ? l10n("Connected", locale) : l10n("Not connected", locale))
        if isClock { parts.append(l10n("Clock", locale)) }
        if !member.isRequired { parts.append(l10n("Optional", locale)) }
        return parts.joined(separator: " \u{00B7} ")
    }

    private var latencyHelp: String {
        guard let latency else { return l10n("Reported latency unavailable", locale) }
        var lines = [
            l10n("Reported by the device: \(Self.ms(latency.totalMs)) ms", locale),
            l10n("Device \(Self.ms(latency.deviceMs)) + safety offset \(Self.ms(latency.safetyOffsetMs)) + stream \(Self.ms(latency.streamMs))", locale)
        ]
        if let path {
            lines.append(l10n("Total arrival: \(Self.ms(path.totalMs)) ms (buffer \(Self.ms(path.ioMs)) + delay \(Self.ms(path.delayMs)) + device \(Self.ms(path.reportedMs)))", locale))
        }
        return lines.joined(separator: "\n")
    }

    private static func ms(_ value: Double) -> String { String(format: "%.1f", value) }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Dimensions.cardStackGap) {
            PanelCard {
                PanelGroup {
                    header

                    Group {
                        DelayControl(delayMs: member.delayMs, sampleRate: sampleRate, onChange: { ms in
                            var next = member
                            next.delayMs = GroupMember.clampDelay(ms)
                            onChange(next)
                        }, asSubRow: true)
                        TrimControl(trimDB: effectiveTrim, asSubRow: true) { db in
                            onTrim(db)
                        }
                    }
                    .opacity(isConnected ? 1 : 0.6)
                }
            }

            if isEQOpen {
                eqPanel
                    .transition(.opacity)
            }
        }
    }

    /// The member: device badge, bold name and state, then M / S as round toggles and the EQ
    /// button at the right.
    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            DeviceBadge(icon: icon, isSelected: false, fallbackSymbol: "speaker.wave.2.fill")
                .opacity(isConnected ? 1 : 0.6)

            VStack(alignment: .leading, spacing: 1) {
                Text(name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                // One quiet caption: state, clock, and the reported latency.
                Text(caption)
                    .font(DesignTokens.Typography.rowSubtitle)
                    .monospacedDigit()
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
                    .help(latencyHelp)
                    .accessibilityLabel(latency.map { l10n("\(subtitle). Reported latency \(Self.ms($0.totalMs)) milliseconds", locale) } ?? subtitle)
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
                .frame(width: DesignTokens.Dimensions.rowTrailingSlot, height: DesignTokens.Dimensions.rowTrailingSlot)
        }
        .frame(minHeight: 32)
    }

    private var caption: String {
        guard let latency else { return subtitle }
        return "\(subtitle) \u{00B7} \(Self.ms(latency.totalMs)) ms"
    }
}

/// Quiet text action under an expanded group.
private struct GroupActionLink: View {
    let title: LocalizedStringKey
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
