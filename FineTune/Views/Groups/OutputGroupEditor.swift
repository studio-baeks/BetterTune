// FineTune/Views/Groups/OutputGroupEditor.swift
// BetterTune: the editor for one output group (Settings → Output Groups).
import AppKit
import SwiftUI

@MainActor
struct OutputGroupEditor: View {
    let group: OutputGroup
    @Bindable var settings: SettingsManager
    @Bindable var audioEngine: AudioEngine
    let onDelete: () -> Void

    @State private var nameDraft = ""
    @FocusState private var nameFocused: Bool
    @State private var reports: [String: DeviceLatencyReport] = [:]

    private let player = TestSignalPlayer.shared

    private static let iconChoices: [(symbol: String, title: String)] = [
        ("hifispeaker.2.fill", String(localized: "Speakers")),
        ("hifispeaker.fill", String(localized: "Speaker")),
        ("speaker.wave.3.fill", String(localized: "Loud speaker")),
        ("headphones", String(localized: "Headphones")),
        ("tv.fill", String(localized: "TV")),
        ("desktopcomputer", String(localized: "Desktop")),
        ("laptopcomputer", String(localized: "Laptop")),
        ("music.note.house.fill", String(localized: "Home")),
        ("gamecontroller.fill", String(localized: "Games")),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                generalSection
                devicesSection
                playbackSection
                if !group.members.isEmpty {
                    alignmentSection
                    testSection
                }
                bufferSection
                deleteButton
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollIndicators(.never)
        .onAppear {
            nameDraft = group.name
            refreshReports()
        }
        .onChange(of: group.name) { _, newValue in
            if !nameFocused { nameDraft = newValue }
        }
        .onChange(of: audioEngine.outputDevices) { _, _ in refreshReports() }
        .onChange(of: group.memberUIDs) { _, _ in refreshReports() }
        .onChange(of: nameFocused) { _, focused in
            if !focused { commitName() }
        }
        .onDisappear {
            commitName()
            player.stop()
        }
    }

    // MARK: - Updating

    private func update(_ change: (inout OutputGroup) -> Void) {
        guard var latest = audioEngine.outputGroups.first(where: { $0.id == group.id }) else { return }
        change(&latest)
        audioEngine.saveOutputGroup(latest)
    }

    private func updateMember(_ uid: String, _ change: (inout GroupMember) -> Void) {
        guard var member = audioEngine.outputGroups.first(where: { $0.id == group.id })?.member(for: uid) else { return }
        change(&member)
        audioEngine.updateGroupMember(groupID: group.id, member: member)
    }

    private func commitName() {
        let cleaned = GroupSummary.cleanedName(nameDraft, fallback: group.name)
        nameDraft = cleaned
        guard cleaned != group.name else { return }
        update { $0.name = cleaned }
    }

    private func refreshReports() {
        var next: [String: DeviceLatencyReport] = [:]
        for uid in group.memberUIDs {
            if let id = audioEngine.deviceMonitor.device(for: uid)?.id, let report = id.readOutputLatencyReport() {
                next[uid] = report
            }
        }
        reports = next
    }

    private func name(for uid: String) -> String {
        audioEngine.deviceMonitor.device(for: uid)?.name ?? audioEngine.deviceDisplayName(for: uid) ?? GroupDeviceNames.name(for: uid) ?? String(localized: "Disconnected device")
    }

    // MARK: - General

    private var generalSection: some View {
        SettingsSection("Group") {
            SettingsRow("Name") {
                TextField("Group name", text: $nameDraft)
                    .textFieldStyle(.roundedBorder)
                    .focused($nameFocused)
                    .onSubmit { commitName() }
                    .frame(width: 220)
            }
            SettingsRowDivider()
            SettingsRow("Icon", description: "Shown in the popup") {
                Picker("", selection: Binding(
                    get: { group.iconSymbol ?? OutputGroup.defaultIconSymbol },
                    set: { symbol in
                        update { $0.iconSymbol = symbol == OutputGroup.defaultIconSymbol ? nil : symbol }
                    }
                )) {
                    ForEach(Self.iconChoices, id: \.symbol) { choice in
                        Label(choice.title, systemImage: choice.symbol).tag(choice.symbol)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 160)
            }
        }
    }

    // MARK: - Devices

    /// Connected output devices, then members that are offline.
    private var deviceRows: [(uid: String, name: String, isConnected: Bool)] {
        let connected = audioEngine.prioritySortedOutputDevices
        var rows = connected.map { (uid: $0.uid, name: $0.name, isConnected: true) }
        let known = Set(connected.map(\.uid))
        for member in group.members where !known.contains(member.deviceUID) {
            rows.append((member.deviceUID, name(for: member.deviceUID), false))
        }
        return rows
    }

    private var devicesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSection("Devices") {
                let rows = deviceRows
                ForEach(Array(rows.enumerated()), id: \.element.uid) { index, row in
                    if index > 0 { SettingsRowDivider() }
                    deviceRow(row)
                }
                if rows.isEmpty {
                    SettingsRow("No output devices") { EmptyView() }
                }
            }
            if group.members.count < 2 {
                Label("Choose at least two devices to play on more than one at a time.", systemImage: "info.circle")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }
        }
    }

    private func deviceRow(_ row: (uid: String, name: String, isConnected: Bool)) -> some View {
        let member = group.member(for: row.uid)
        return HStack(spacing: 12) {
            Toggle(isOn: Binding(
                get: { member != nil },
                set: { include in setMembership(row.uid, include: include) }
            )) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.name)
                        .font(.system(size: 13, weight: .medium))
                    Text(row.isConnected ? "Connected" : "Not connected")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.checkbox)

            Spacer(minLength: 8)

            if let member {
                HStack(spacing: 6) {
                    Text("Required")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Toggle("", isOn: Binding(
                        get: { member.isRequired },
                        set: { value in updateMember(row.uid) { $0.isRequired = value } }
                    ))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .labelsHidden()
                }
                .help("A required device must be connected for the group to be available. Optional devices join when they are connected.")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 48)
    }

    private func setMembership(_ uid: String, include: Bool) {
        if include {
            guard group.member(for: uid) == nil else { return }
            update { $0.members.append(GroupMember(deviceUID: uid)) }
        } else {
            update { latest in
                latest.members.removeAll { $0.deviceUID == uid }
                if latest.clockDeviceUID == uid { latest.clockDeviceUID = nil }
            }
        }
    }

    // MARK: - Playback

    private var playbackSection: some View {
        SettingsSection("Playback") {
            SettingsRow(
                "Clock Device",
                description: "The device the others keep time with. Auto prefers built-in, then wired devices; Bluetooth comes last."
            ) {
                Picker("", selection: Binding<String?>(
                    get: { group.clockDeviceUID.flatMap { uid in group.member(for: uid) != nil ? uid : nil } },
                    set: { uid in update { $0.clockDeviceUID = uid } }
                )) {
                    Text("Auto").tag(String?.none)
                    ForEach(group.members) { member in
                        Text(name(for: member.deviceUID)).tag(Optional(member.deviceUID))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 200)
            }
            SettingsRowDivider()
            SettingsRow(
                "When a Device Disconnects",
                description: "What the group does if one of its devices goes away"
            ) {
                Picker("", selection: Binding(
                    get: { group.onMemberLoss },
                    set: { policy in update { $0.onMemberLoss = policy } }
                )) {
                    ForEach(MemberLossPolicy.allCases, id: \.self) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 200)
            }
            Text(group.onMemberLoss.detail)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            SettingsRowDivider()
            SettingsRow(
                "Include System Sounds",
                description: "Play alerts and notification sounds on every device"
            ) {
                Toggle("", isOn: Binding(
                    get: { group.includeSystemSounds },
                    set: { value in update { $0.includeSystemSounds = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow(
                "Turn On Automatically",
                description: "Start playing on the group when its required devices are connected"
            ) {
                Toggle("", isOn: Binding(
                    get: { group.autoActivate },
                    set: { value in update { $0.autoActivate = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
        }
    }

    // MARK: - Per-device alignment

    private var alignmentSection: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Device Alignment")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button("Auto align") { audioEngine.autoAlignOutputGroup(group.id) }
                    .controlSize(.small)
                    .help("Set delays from the latency each device reports")
            }
            .padding(.horizontal, 4)
            .padding(.bottom, -6)

            ForEach(group.members) { member in
                memberCard(member)
            }
        }
    }

    private func memberCard(_ member: GroupMember) -> some View {
        let uid = member.deviceUID
        let isConnected = audioEngine.deviceMonitor.device(for: uid) != nil
        let rate = reports[uid]?.sampleRate ?? 48_000
        var title = name(for: uid)
        if let report = reports[uid] {
            title += "  ·  " + String(localized: "\(String(format: "%.1f", report.totalMs)) ms reported latency")
        } else if !isConnected {
            title += "  ·  " + String(localized: "not connected")
        }

        return SettingsSection(verbatim: title) {
            SettingsRow(
                "Delay",
                description: "Extra time added to this device. Sound travels 34.3 cm per millisecond."
            ) {
                DelayControl(delayMs: member.delayMs, sampleRate: rate) { ms in
                    updateMember(uid) { $0.delayMs = GroupMember.clampDelay(ms) }
                }
                .frame(width: 340)
            }
            SettingsRowDivider()
            SettingsRow("Trim", description: "Level of this device against the others") {
                TrimControl(
                    trimDB: audioEngine.effectiveMemberTrim(groupID: group.id, deviceUID: uid),
                    sliderInset: 20
                ) { db in
                    audioEngine.setMemberTrim(groupID: group.id, deviceUID: uid, db: db)
                }
                .frame(width: 340 - 46 - DesignTokens.Spacing.xs)
            }
            SettingsRowDivider()
            SettingsRow(
                "Channels",
                descriptionText: member.channelMode.detail
            ) {
                Picker("", selection: Binding(
                    get: { member.channelMode },
                    set: { mode in updateMember(uid) { $0.channelMode = mode } }
                )) {
                    ForEach(LaneChannelMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 160)
            }
            SettingsRowDivider()
            SettingsRow("Invert Polarity", description: "Flip the signal. Fixes a speaker wired out of phase.") {
                Toggle("", isOn: Binding(
                    get: { member.invertPolarity },
                    set: { value in updateMember(uid) { $0.invertPolarity = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
            SettingsRowDivider()
            SettingsRow("Mute") {
                Toggle("", isOn: Binding(
                    get: { member.isMuted },
                    set: { value in updateMember(uid) { $0.isMuted = value } }
                ))
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
            }
        }
    }

    // MARK: - Alignment test

    private var connectedMemberCount: Int {
        group.members.filter { audioEngine.deviceMonitor.device(for: $0.deviceUID) != nil }.count
    }

    private var testSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingsSection("Alignment Test") {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Play a test sound through the group while you adjust the delays above. The regular sound is muted while a test plays.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        ForEach(TestSignalKind.allCases) { kind in
                            testButton(kind)
                        }
                        Spacer(minLength: 0)
                    }

                    testStatus
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    private func testButton(_ kind: TestSignalKind) -> some View {
        let isActive = player.activeKind == kind && player.activeGroupID == group.id
        let enabled = connectedMemberCount >= kind.minimumMembers
        return Button {
            if isActive {
                player.stop()
            } else {
                player.start(kind, group: group, engine: audioEngine)
            }
        } label: {
            Label(isActive ? String(localized: "Stop") : kind.title, systemImage: isActive ? "stop.fill" : kind.symbol)
                .frame(minWidth: 96)
        }
        .buttonStyle(.bordered)
        .tint(isActive ? Color.accentColor : nil)
        .disabled(!enabled && !isActive)
        .help(enabled ? kind.detail : String(localized: "Needs at least \(kind.minimumMembers) connected devices"))
    }

    @ViewBuilder
    private var testStatus: some View {
        if player.activeGroupID == group.id, let kind = player.activeKind {
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.detail)
                Text("Stops by itself in \(player.secondsRemaining) s")
                    .foregroundStyle(.tertiary)
            }
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
        } else if let error = player.lastError {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.system(size: 11))
                .foregroundStyle(.orange)
        } else {
            Text("Tip: in the popup, expand the group row and use its Solo and Mute chips to hear one device alone.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
    }

    // MARK: - IO buffer

    private var bufferSection: some View {
        SettingsSection("Audio Buffer") {
            SettingsRow(
                "Group Buffer Size",
                description: "Smaller buffers cut the delay of the group mix and use more CPU. Audio interfaces (USB, Thunderbolt and similar) are never changed: the size is not applied while a group includes one."
            ) {
                Picker("", selection: Binding(
                    get: { settings.appSettings.ioBufferFrames },
                    set: { audioEngine.setIOBufferFrames($0) }
                )) {
                    ForEach(IOBufferChoice.frames, id: \.self) { frames in
                        Text(IOBufferChoice.label(frames: frames)).tag(frames)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: 200)
            }
        }
    }

    // MARK: - Delete

    private var deleteButton: some View {
        HStack {
            Spacer()
            Button("Delete Group…", role: .destructive, action: onDelete)
        }
    }
}

// MARK: - Titles

extension MemberLossPolicy {
    var title: String {
        switch self {
        case .continueWithRemaining: String(localized: "Keep playing on the rest")
        case .deactivate: String(localized: "Turn the group off")
        }
    }

    /// Explains that the policy only covers optional members (required ones always turn it off).
    var detail: String {
        switch self {
        case .continueWithRemaining: String(localized: "When an optional device leaves, keep playing on the others. A required device leaving always turns the group off.")
        case .deactivate: String(localized: "Turn the group off when any device leaves.")
        }
    }
}

extension LaneChannelMode {
    var title: String {
        switch self {
        case .stereo: String(localized: "Stereo")
        case .swapped: String(localized: "Swapped")
        case .mono: String(localized: "Mono")
        case .leftOnly: String(localized: "Left only")
        case .rightOnly: String(localized: "Right only")
        }
    }

    var detail: String {
        switch self {
        case .stereo: String(localized: "Left and right as they are")
        case .swapped: String(localized: "Left and right exchanged")
        case .mono: String(localized: "Left and right mixed together")
        case .leftOnly: String(localized: "Plays the left channel. Use for a device placed on the left.")
        case .rightOnly: String(localized: "Plays the right channel. Use for a device placed on the right.")
        }
    }
}

// MARK: - IO buffer choices

nonisolated enum IOBufferChoice {
    /// 0 means "device default". Matches the values `AppSettings` accepts.
    static let frames: [Int] = [0, 64, 128, 256, 512, 1024]

    /// "Default", "128 frames (≈2.7 ms)". The time is at 48 kHz.
    static func label(frames: Int, sampleRate: Double = 48_000) -> String {
        guard frames > 0 else { return String(localized: "Default") }
        let ms = Double(frames) / sampleRate * 1000
        return String(localized: "\(String(frames)) frames (≈\(String(format: "%.1f", ms)) ms)")
    }
}
