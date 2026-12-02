// FineTune/Views/Sheets/GroupInfoSheet.swift
// BetterTune: the group's counterpart of DeviceDetailSheet, opened from the (i) button of a
// group row in edit mode. One inspector section per connected member, plus the group's own facts.
import SwiftUI

@MainActor
struct GroupInfoSheet: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine
    let group: OutputGroup
    let onEdit: () -> Void

    @State private var isEditHovered = false

    var body: some View {
        let current = audioEngine.outputGroups.first { $0.id == group.id } ?? group
        let clock = audioEngine.resolvedClockUID(for: current)
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text("Base device")
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Spacer(minLength: 0)
                GroupBaseDeviceMenu(audioEngine: audioEngine, group: current)
            }

            ForEach(current.members) { member in
                separator
                if let device = audioEngine.deviceMonitor.device(for: member.deviceUID) {
                    GroupMemberInspector(
                        device: device,
                        member: member,
                        isClock: member.deviceUID == clock
                    )
                } else {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Text(audioEngine.memberName(for: member.deviceUID, locale: locale))
                            .font(DesignTokens.Typography.rowName)
                            .lineLimit(1)
                        Text("Not connected")
                            .font(DesignTokens.Typography.rowSubtitle)
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                        Spacer(minLength: 0)
                    }
                }
            }

            separator
            Button(action: onEdit) {
                HStack(spacing: 4) {
                    Image(systemName: "pencil")
                    Text("Edit group")
                }
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(isEditHovered ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.textSecondary)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { isEditHovered = $0 }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background {
            RoundedRectangle(cornerRadius: 10)
                .fill(DesignTokens.Colors.recessedBackground)
        }
        .padding(.horizontal, 2)
        .padding(.top, DesignTokens.Spacing.xs)
        .padding(.bottom, DesignTokens.Spacing.xs)
    }

    private var separator: some View {
        Rectangle()
            .fill(DesignTokens.Colors.separator)
            .frame(height: 0.5)
    }
}

/// One member's section: the device inspector grid plus what the group adds (latency, delay, channels).
@MainActor
private struct GroupMemberInspector: View {
    @Environment(\.locale) private var locale
    let device: AudioDevice
    let member: GroupMember
    let isClock: Bool

    @State private var viewModel: DeviceInspectorViewModel
    @State private var latency: DeviceLatencyReport?

    init(device: AudioDevice, member: GroupMember, isClock: Bool) {
        self.device = device
        self.member = member
        self.isClock = isClock
        let transport = device.id.readTransportType()
        self._viewModel = State(initialValue: DeviceInspectorViewModel(deviceID: device.id, uid: device.uid, transportType: transport))
        self._latency = State(initialValue: device.id.readOutputLatencyReport())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                Text(device.name)
                    .font(DesignTokens.Typography.rowName)
                    .lineLimit(1)
                if isClock {
                    Text("Clock")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(DesignTokens.Colors.glassFillStrong))
                }
                Spacer(minLength: 0)
            }

            DeviceInspectorInfoGrid(info: viewModel.info, onSampleRateSelected: { viewModel.selectSampleRate($0) })

            if let error = viewModel.sampleRateError {
                Text(error)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }

            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: DesignTokens.Spacing.md, verticalSpacing: 4) {
                if let latency {
                    GroupInfoRow(label: "Latency", value: String(format: "%.1f ms", latency.totalMs))
                }
                GroupInfoRow(label: "Delay", value: String(format: "%.1f ms", member.delayMs))
                GroupInfoRow(label: "Channels", value: member.channelMode.title(locale))
            }
        }
        .onAppear { viewModel.start() }
        .onDisappear { viewModel.stop() }
    }
}

/// Label and value in the inspector grid's style.
private struct GroupInfoRow: View {
    let label: LocalizedStringKey
    let value: String

    var body: some View {
        GridRow {
            Text(label)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .gridColumnAlignment(.leading)
            Text(value)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .lineLimit(1)
                .gridColumnAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
