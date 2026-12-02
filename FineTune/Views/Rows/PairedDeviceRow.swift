// FineTune/Views/Rows/PairedDeviceRow.swift
import SwiftUI

/// A row for a paired-but-disconnected Bluetooth device.
/// Shows device icon, name, and a Connect button or spinner while connecting.
struct PairedDeviceRow: View {
    let device: PairedBluetoothDevice
    let isConnecting: Bool
    let errorMessage: String?
    /// Tells two paired devices with the same name apart (the end of the address).
    var subtitle: String?
    /// A plain running number in the lead column (no ordering meaning), so the column is not empty.
    var number: Int? = nil
    let onConnect: () -> Void

    var body: some View {
        // The same row frame as the other edit rows (padding, hover), so it lines up with them.
        ExpandableGlassRow(isExpanded: false) {
            header
        } expandedContent: {
            EmptyView()
        }
    }

    private var header: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            // DeviceBadge in unselected state — matches DeviceRow's leading
            // element so the name column stays aligned across paired and
            // connected device rows. Connect-in-progress dims the badge.
            Group {
                if let number {
                    Text(verbatim: "\(number)")
                        .font(.system(size: 11, weight: .medium, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .frame(width: DesignTokens.Dimensions.editHandleWidth)
                } else {
                    EditRowLeadSpacer()
                }
            }

            DeviceBadge(icon: device.icon, isSelected: false)
                .opacity(isConnecting ? 0.5 : 1.0)
                .rowIconSlot()

            // Device name
            VStack(alignment: .leading, spacing: 1) {
                Text(device.name)
                    .font(DesignTokens.Typography.rowName)
                    .foregroundStyle(isConnecting
                        ? DesignTokens.Colors.textSecondary
                        : DesignTokens.Colors.textPrimary)
                    .lineLimit(1)
                if let subtitle {
                    Text(subtitle)
                        .font(DesignTokens.Typography.rowSubtitle)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            // Inline error (between name and button)
            if let error = errorMessage {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
                    .fixedSize()
            }

            // Connect button or spinner
            if isConnecting {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: DesignTokens.Dimensions.editSlot, height: DesignTokens.Dimensions.editSlot)
            } else {
                Button("Connect") {
                    onConnect()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .padding(.horizontal, DesignTokens.Spacing.sm)
                .padding(.vertical, DesignTokens.Spacing.xxs + 1)
                .background(
                    RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                        .fill(.regularMaterial)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                        .strokeBorder(DesignTokens.Colors.glassRowBorder, lineWidth: 0.5)
                )
            }
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight)
    }
}

// MARK: - Previews

#Preview("Paired Device Row") {
    PreviewContainer {
        VStack(spacing: DesignTokens.Spacing.xs) {
            PairedDeviceRow(
                device: MockData.samplePairedDevices[0],
                isConnecting: false,
                errorMessage: nil,
                onConnect: {}
            )
            PairedDeviceRow(
                device: MockData.samplePairedDevices[1],
                isConnecting: true,
                errorMessage: nil,
                onConnect: {}
            )
            PairedDeviceRow(
                device: MockData.samplePairedDevices[0],
                isConnecting: false,
                errorMessage: "Connection timed out",
                onConnect: {}
            )
        }
    }
}
