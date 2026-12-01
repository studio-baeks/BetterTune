// FineTune/Views/Groups/GroupInlineEditor.swift
// BetterTune: compact group editor shown inside the popup's edit mode. Works on a draft;
// nothing is saved until Save. Alignment and the test sounds stay in Settings.
import SwiftUI

struct GroupInlineEditor: View {
    @State var draft: GroupDraft
    let audioEngine: AudioEngine
    let onSave: (OutputGroup) -> Void
    let onCancel: () -> Void
    let onDelete: () -> Void

    @FocusState private var nameFocused: Bool
    @State private var confirmingDelete = false

    private struct DeviceRow: Identifiable {
        let uid: String
        let name: String
        let isConnected: Bool
        var id: String { uid }
    }

    private func name(for uid: String) -> String {
        audioEngine.deviceMonitor.device(for: uid)?.name
            ?? audioEngine.deviceDisplayName(for: uid)
            ?? GroupDeviceNames.name(for: uid)
            ?? String(localized: "Disconnected device")
    }

    private var rows: [DeviceRow] {
        let settings = audioEngine.settingsManager
        let connected = audioEngine.prioritySortedOutputDevices.filter {
            !settings.isOutputDeviceHidden($0.uid) || draft.member(for: $0.uid) != nil
        }
        var result = connected.map { DeviceRow(uid: $0.uid, name: $0.name, isConnected: true) }
        let known = Set(connected.map(\.uid))
        for member in draft.members where !known.contains(member.deviceUID) {
            result.append(DeviceRow(uid: member.deviceUID, name: name(for: member.deviceUID), isConnected: false))
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.md) {
            TextField("Group name", text: $draft.name)
                .textFieldStyle(.roundedBorder)
                .font(DesignTokens.Typography.rowName)
                .focused($nameFocused)
                .onSubmit { save() }

            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { row in deviceRow(row) }
                if rows.isEmpty {
                    Text("No output devices")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                }
            }

            // The base device's clock drives the group; the other members follow it.
            optionRow("Base device (clock)") {
                Picker("", selection: Binding<String?>(
                    get: { draft.clockDeviceUID },
                    set: { draft.setClock($0) }
                )) {
                    Text("Auto").tag(String?.none)
                    ForEach(draft.members) { member in
                        Text(name(for: member.deviceUID)).tag(Optional(member.deviceUID))
                    }
                }
            }
            .help("The group plays on this device's clock and the other members follow it. Auto picks built-in speakers first, then a wired device, and Bluetooth last.")
            optionRow("When a device disconnects") {
                Picker("", selection: Binding(get: { draft.onMemberLoss }, set: { draft.onMemberLoss = $0 })) {
                    ForEach(MemberLossPolicy.allCases, id: \.self) { Text($0.title).tag($0) }
                }
            }
            optionRow("Turn on automatically") {
                Toggle("", isOn: Binding(get: { draft.autoActivate }, set: { draft.autoActivate = $0 }))
                    .toggleStyle(.switch)
                    .controlSize(.mini)
            }

            if let message = draft.validationMessage {
                Text(message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                if !draft.isNew { deleteControls }
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                Button(draft.isNew ? "Create" : "Save") { save() }
                    .buttonStyle(.plain)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(draft.canSave ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textTertiary)
                    .glassButtonStyle()
                    .disabled(!draft.canSave)
            }
        }
        .padding(.horizontal, DesignTokens.Spacing.md)
        .padding(.vertical, DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                .fill(DesignTokens.Colors.recessedBackground)
        )
        .padding(.vertical, DesignTokens.Spacing.xs)
        .onAppear { if draft.isNew { nameFocused = true } }
    }

    private func save() {
        let latest = audioEngine.outputGroups.first { $0.id == draft.id }
        if let group = draft.makeGroup(merging: latest) { onSave(group) }
    }

    private func deviceRow(_ row: DeviceRow) -> some View {
        let member = draft.member(for: row.uid)
        return HStack(spacing: DesignTokens.Spacing.sm) {
            Toggle(isOn: Binding(
                get: { member != nil },
                set: { draft.setMember(row.uid, included: $0) }
            )) {
                HStack(spacing: 4) {
                    Text(row.name)
                        .font(DesignTokens.Typography.rowName)
                        .lineLimit(1)
                    if !row.isConnected {
                        Text("not connected")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                    }
                }
            }
            .toggleStyle(.checkbox)
            Spacer(minLength: DesignTokens.Spacing.sm)
            if let member {
                Text("Required")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Toggle("", isOn: Binding(
                    get: { member.isRequired },
                    set: { draft.setRequired(row.uid, $0) }
                ))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .help("A required device must be connected for the group to be available.")
            }
        }
        .frame(minHeight: 24)
    }

    private func optionRow<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        HStack {
            Text(title)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Spacer()
            content()
                .labelsHidden()
                .pickerStyle(.menu)
                .controlSize(.small)
                .fixedSize()
        }
    }

    @ViewBuilder
    private var deleteControls: some View {
        if confirmingDelete {
            Text("Delete this group?")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Button("Delete", role: .destructive, action: onDelete)
                .buttonStyle(.plain)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.red)
            Button("Keep") { confirmingDelete = false }
                .buttonStyle(.plain)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
        } else {
            Button("Delete…") { confirmingDelete = true }
                .buttonStyle(.plain)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(.red)
        }
    }
}
