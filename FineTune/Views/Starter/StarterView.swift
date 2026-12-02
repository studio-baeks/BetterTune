// FineTune/Views/Starter/StarterView.swift
// The first-run Starter: one short screen per step, Back / Continue and a page indicator.
// Content sits in the same recessed PanelCard the popup's panels use.
import SwiftUI
import AppKit

enum StarterMetrics {
    static let width: CGFloat = 440
    static let height: CGFloat = 380
    static let margin: CGFloat = 28
}

@MainActor
struct StarterView: View {
    @Environment(\.locale) private var locale
    let flow: StarterFlow
    @Bindable var settings: SettingsManager
    let permission: AudioRecordingPermission
    @Bindable var accessibility: AccessibilityPermissionService
    let onFinish: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .padding(.bottom, DesignTokens.Spacing.lg)
            footer
        }
        .padding(.horizontal, StarterMetrics.margin)
        .padding(.top, StarterMetrics.margin)
        .padding(.bottom, DesignTokens.Spacing.xl)
        .frame(width: StarterMetrics.width, height: StarterMetrics.height)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Pages

    @ViewBuilder
    private var page: some View {
        switch flow.step {
        case .welcome: welcome
        case .permission: permissionPage
        case .importSettings: importPage
        case .options: optionsPage
        case .done: donePage
        }
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .interpolation(.high)
                .frame(width: 64, height: 64)
                .accessibilityHidden(true)
            StarterHeader(
                title: "Welcome to BetterTune",
                text: "Control the volume, output and EQ of every app from your menu bar."
            )
            Spacer(minLength: 0)
            Text("Based on FineTune by Ronit Singh")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
        }
    }

    private var permissionPage: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            StarterHeader(
                title: "System audio access",
                text: "BetterTune listens to each app's audio so it can change its volume and send it to the output you pick. Nothing is recorded or saved."
            )
            PanelCard {
                PanelGroup { permissionRow }
            }
        }
    }

    @ViewBuilder
    private var permissionRow: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: permissionSymbol)
                .font(.system(size: PanelMenuStyle.iconSize - 2))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(permissionTint)
                .frame(width: PanelMenuStyle.iconSize)
            VStack(alignment: .leading, spacing: 2) {
                switch permission.status {
                case .authorized:
                    Text("Granted").font(PanelMenuStyle.font)
                case .denied:
                    Text("Denied").font(PanelMenuStyle.font)
                case .unknown:
                    Text("Not allowed yet").font(PanelMenuStyle.font)
                }
                if permission.status == .denied {
                    Text("Enable in System Settings \u{2192} Privacy & Security \u{2192} Screen & System Audio Recording")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            switch permission.status {
            case .authorized:
                EmptyView()
            case .denied:
                Button("Open System Settings") { permission.openSystemSettings() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            case .unknown:
                Button("Grant Access") { permission.request() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
        }
        .panelRow()
    }

    private var permissionSymbol: String {
        switch permission.status {
        case .authorized: "checkmark.circle.fill"
        case .denied: "exclamationmark.circle.fill"
        case .unknown: "circle.dashed"
        }
    }

    private var permissionTint: Color {
        switch permission.status {
        case .authorized: DesignTokens.Colors.vuGreen
        case .denied: DesignTokens.Colors.mutedIndicator
        case .unknown: DesignTokens.Colors.textTertiary
        }
    }

    private var importPage: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            StarterHeader(
                title: "Bring over your FineTune settings",
                text: "BetterTune found FineTune settings on this Mac. You can bring over app volumes, EQ, presets, devices and preferences."
            )
            PanelCard {
                PanelGroup { importRow }
            }
        }
    }

    @ViewBuilder
    private var importRow: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                switch flow.importState {
                case .ready:
                    Text("FineTune settings found").font(PanelMenuStyle.font)
                case .alreadyDone, .done:
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: PanelMenuStyle.iconSize - 2))
                        .foregroundStyle(DesignTokens.Colors.vuGreen)
                    Text("Imported your FineTune settings").font(PanelMenuStyle.font)
                case .failed:
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: PanelMenuStyle.iconSize - 2))
                        .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                    Text("Import failed").font(PanelMenuStyle.font)
                }
                Spacer(minLength: DesignTokens.Spacing.sm)
                Button(importButtonTitle) { flow.runImport(locale) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .panelRow()

            switch flow.importState {
            case .ready:
                note("This replaces matching per-app and device settings. Output groups and other BetterTune-only settings are kept.")
            case .alreadyDone:
                note("They were brought over when BetterTune first started.")
            case .done(let lines):
                if lines.isEmpty {
                    note("Nothing to import.")
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(lines, id: \.self) { line in
                            Text(verbatim: "\u{2022} \(line)")
                                .font(DesignTokens.Typography.caption)
                                .foregroundStyle(DesignTokens.Colors.textSecondary)
                        }
                        Text("Restart BetterTune to apply everything.")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                            .padding(.top, 4)
                    }
                }
            case .failed(let message):
                Text(verbatim: message)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
        }
    }

    private var importButtonTitle: LocalizedStringKey {
        switch flow.importState {
        case .ready: "Import"
        case .alreadyDone, .done: "Import Again"
        case .failed: "Try Again"
        }
    }

    private func note(_ key: LocalizedStringKey) -> some View {
        Text(key)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var optionsPage: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            StarterHeader(
                title: "Options",
                text: "You can change these later in Settings."
            )
            PanelCard {
                PanelGroup {
                    optionRow(
                        title: "Launch at Login",
                        detail: "Start BetterTune when you log in",
                        isOn: $settings.appSettings.launchAtLogin
                    )
                }
                PanelGroup {
                    optionRow(
                        title: "Media Keys Control",
                        detail: "Use F11/F12 (or volume keys) to control BetterTune",
                        isOn: $settings.appSettings.mediaKeyControlEnabled
                    )
                    if settings.appSettings.mediaKeyControlEnabled && !accessibility.isTrustedCached {
                        AccessibilityPromptStrip(accessibility: accessibility)
                            .padding(.horizontal, -DesignTokens.Spacing.md)
                    }
                }
            }
        }
    }

    private func optionRow(title: LocalizedStringKey, detail: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
        HStack(spacing: DesignTokens.Spacing.md) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(PanelMenuStyle.font)
                Text(detail)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: DesignTokens.Spacing.sm)
            Toggle("", isOn: isOn)
                .toggleStyle(.paperSwitch)
                .labelsHidden()
        }
        .panelRow()
    }

    private var donePage: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.lg) {
            StarterHeader(
                title: "You're all set",
                text: "Click the BetterTune icon in the menu bar to open it."
            )
            menuBarGlyph
        }
    }

    private var menuBarGlyph: some View {
        let state = MenuBarIconState.baseline(style: settings.appSettings.menuBarIconStyle, volume: 1, muted: false)
        return Group {
            if let image = state.image.nsImage() {
                Image(nsImage: image)
                    .renderingMode(.template)
                    .foregroundStyle(.primary)
            }
        }
        .frame(width: 56, height: 30)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                .fill(DesignTokens.Colors.recessedBackground)
        }
        .accessibilityHidden(true)
    }

    // MARK: - Footer

    private var footer: some View {
        ZStack {
            HStack {
                Button("Back") { flow.back() }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .opacity(flow.isFirst ? 0 : 1)
                    .disabled(flow.isFirst)
                Spacer()
                if flow.isLast {
                    Button("Done") { onFinish() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Continue") { flow.next() }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            }
            pageDots
        }
    }

    private var pageDots: some View {
        HStack(spacing: 6) {
            ForEach(flow.steps.indices, id: \.self) { i in
                Circle()
                    .fill(i == flow.index ? DesignTokens.Colors.hudDotActive : DesignTokens.Colors.hudDotInactive)
                    .frame(width: 6, height: 6)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(flow.index + 1) of \(flow.steps.count)")
    }
}

/// Title and one short paragraph at the top of a step.
private struct StarterHeader: View {
    let title: LocalizedStringKey
    let text: LocalizedStringKey

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(DesignTokens.Colors.textPrimary)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
