// FineTune/Views/Settings/NewGroupSheet.swift
// BetterTune: the quick "New Group" sheet of Settings › Output Groups: a name and the devices to
// play on. Everything else (clock, delays, policy, alignment) is set in the group's own editor,
// which the tab shows right after Create.
import SwiftUI

/// Pure parts of group creation, kept out of the view so they can be tested.
@MainActor
enum GroupCreation {
    /// Default name and starting members, like the old one-tap flow: the current default device
    /// first, then the next one in priority order.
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

    /// Saves the group the draft describes and returns its id (the one to select), or nil while
    /// the draft is not valid (blank name, fewer than two devices).
    @discardableResult
    static func create(_ draft: GroupDraft, in audioEngine: AudioEngine) -> UUID? {
        guard let group = draft.makeGroup() else { return nil }
        audioEngine.saveOutputGroup(group)
        return group.id
    }
}

@MainActor
struct NewGroupSheet: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    @State var draft: GroupDraft
    let onCreate: (GroupDraft) -> Void
    let onCancel: () -> Void

    @FocusState private var nameFocused: Bool

    private var devices: [AudioDevice] { audioEngine.prioritySortedOutputDevices }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Group")
                .font(.system(size: 15, weight: .semibold))

            SettingsSection("Group") {
                SettingsRow("Name") {
                    TextField("Group name", text: $draft.name)
                        .textFieldStyle(.roundedBorder)
                        .focused($nameFocused)
                        .onSubmit(create)
                        .frame(width: 220)
                }
            }

            SettingsSection("Devices") {
                ForEach(Array(devices.enumerated()), id: \.element.uid) { index, device in
                    if index > 0 { SettingsRowDivider() }
                    deviceRow(device)
                }
                if devices.isEmpty {
                    SettingsRow("No output devices") { EmptyView() }
                }
            }

            if let message = draft.validationMessage(locale) {
                Text(message)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Create", action: create)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.canSave)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { nameFocused = true }
    }

    private func create() {
        guard draft.canSave else { return }
        onCreate(draft)
    }

    private func deviceRow(_ device: AudioDevice) -> some View {
        HStack(spacing: 10) {
            Toggle(isOn: Binding(
                get: { draft.member(for: device.uid) != nil },
                set: { draft.setMember(device.uid, included: $0) }
            )) {
                HStack(spacing: 10) {
                    icon(for: device)
                    Text(device.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                }
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: 8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .frame(minHeight: 40)
    }

    @ViewBuilder
    private func icon(for device: AudioDevice) -> some View {
        let image = DeviceIconResolver.displayIcon(
            overrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid),
            automatic: device.icon, deviceName: device.name)
        Group {
            if let image {
                Image(nsImage: image).resizable().aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "speaker.wave.2.fill").resizable().aspectRatio(contentMode: .fit)
            }
        }
        .frame(width: 18, height: 18)
        .foregroundStyle(.secondary)
    }
}
