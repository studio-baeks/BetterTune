// FineTune/Views/Effects/EffectsChainEditor.swift
// BetterTune: compact Audio Unit chain editor and plugin browser, used in the popup and in
// Settings.
import SwiftUI

struct EffectsChainEditor: View {
    let location: EffectsLocation
    /// App or device name, used in the plugin window title.
    let ownerName: String
    let model: EffectsUIModel
    /// Inside a panel line: the line's own label says "Effects", so the header is just the Add button.
    var inPanel = false

    @State private var showingBrowser = false
    @State private var renamingID: UUID?
    @State private var renameText = ""
    @State private var targetedID: UUID?
    @FocusState private var renameFocused: Bool

    private var controller: EffectsController { model.controller }
    private var enabled: Bool { model.controlsEnabled }

    private var addButton: some View {
        Button {
            showingBrowser = true
        } label: {
            Label("Add Effect", systemImage: "plus")
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        }
        .buttonStyle(.plain)
        .disabled(!controller.canAddPlugin(to: location))
        .popover(isPresented: $showingBrowser, arrowEdge: .bottom) {
            PluginBrowserView(controller: controller) { info in
                controller.addPlugin(info, to: location)
                showingBrowser = false
            }
        }
        .accessibilityLabel("Add effect")
    }

    private func quarantineNote(_ text: String) -> some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            Text(text)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                .lineLimit(2)
            Spacer(minLength: 0)
            Button { controller.dismissQuarantineNotice() } label: {
                Image(systemName: "xmark").font(.system(size: 8, weight: .semibold))
            }
            .buttonStyle(.plain)
            .help("Dismiss")
        }
    }

    private var bypassedBadge: some View {
        Text("Bypassed")
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.mutedIndicator)
    }

    @ViewBuilder
    private var slotList: some View {
        let slots = controller.slots(for: location)
        if slots.isEmpty {
            Text("No effects")
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .padding(.vertical, 2)
        } else {
            VStack(spacing: 2) {
                ForEach(slots) { slot in
                    row(for: slot)
                }
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            HStack {
                Text("Effects")
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                if controller.effectsBypassed { bypassedBadge }
                Spacer()
                addButton
            }
            if let reason = controller.effectsSuspendedReason {
                Text("Effects are temporarily off: \(reason)")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                    .lineLimit(2)
            }
            if let notice = controller.quarantineNotice { quarantineNote(notice) }
            if inPanel {
                if !controller.slots(for: location).isEmpty { slotList }
            } else {
                slotList
            }
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
    }

    @ViewBuilder
    private func row(for slot: AUSlotState) -> some View {
        let error = controller.editorErrors[slot.id]
        let missing = controller.isMissing(slot)
        let quarantined = controller.disabledReason(for: slot.component)
        let isOpen = controller.openEditorIDs.contains(slot.id)
        let failure = controller.slotFailures[slot.id]
        HStack(spacing: DesignTokens.Spacing.sm) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 9))
                .foregroundStyle(DesignTokens.Colors.textTertiary)
                .help("Drag to reorder")

            Button {
                controller.setBypassed(!slot.isBypassed, slotID: slot.id, in: location)
            } label: {
                Image(systemName: "power")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(slot.isBypassed ? DesignTokens.Colors.textTertiary : DesignTokens.Colors.accentPrimary)
            }
            .buttonStyle(.plain)
            .help(slot.isBypassed ? "Enable" : "Bypass")
            .accessibilityLabel(slot.isBypassed ? "Enable \(slot.name)" : "Bypass \(slot.name)")

            VStack(alignment: .leading, spacing: 0) {
                if renamingID == slot.id {
                    TextField("Name", text: $renameText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .focused($renameFocused)
                        .onSubmit { commitRename(slot.id) }
                        .onExitCommand { renamingID = nil }
                } else {
                    Text(slot.name.isEmpty ? slot.component.fourCCString : slot.name)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(slot.isBypassed || missing || quarantined != nil
                                         ? DesignTokens.Colors.textTertiary : DesignTokens.Colors.textPrimary)
                        .lineLimit(1)
                }
                if let note = error ?? quarantined.map({ String(localized: "Quarantined: \($0)") }) ?? (missing ? String(localized: "Not installed") : nil) {
                    Text(note)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                        .lineLimit(1)
                } else if !slot.manufacturerName.isEmpty {
                    Text(slot.manufacturerName)
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 4)

            if let failure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                    .help("Passing audio unchanged: \(failure)")
                    .accessibilityLabel("\(slot.name) failed: \(failure)")
                Button("Try again") { controller.retry(slotID: slot.id) }
                    .buttonStyle(.plain)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.accentPrimary)
                    .help("Rebuild this plugin from its saved state")
                    .accessibilityLabel("Try \(slot.name) again")
            } else if slot.isBypassed {
                Text("Bypassed")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }

            let latency = EffectsFormatting.latency(frames: slot.latencyFrames)
            if !latency.isEmpty {
                Text(latency)
                    .font(DesignTokens.Typography.eqLabel)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .help("Latency added by this plugin")
            }

            Button {
                if isOpen {
                    controller.closeEditor(slotID: slot.id)
                } else {
                    Task { await controller.openEditor(slotID: slot.id, in: location, ownerName: ownerName) }
                }
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11))
                    .foregroundStyle(isOpen ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.interactiveDefault)
            }
            .buttonStyle(.plain)
            .disabled(missing || quarantined != nil)
            .help("Open plugin window")
            .accessibilityLabel("Open \(slot.name) window")

            Button {
                controller.removeSlot(slot.id, from: location)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
            .buttonStyle(.plain)
            .help("Remove")
            .accessibilityLabel("Remove \(slot.name)")
        }
        .padding(.horizontal, DesignTokens.Spacing.sm)
        .padding(.vertical, 4)
        .background {
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.buttonRadius)
                .fill(targetedID == slot.id ? DesignTokens.Colors.pickerHover : DesignTokens.Colors.glassFill)
        }
        .contextMenu {
            Button("Rename\u{2026}") {
                renameText = slot.name
                renamingID = slot.id
                renameFocused = true
            }
        }
        .draggable(slot.id.uuidString)
        .dropDestination(for: String.self) { items, _ in
            guard let raw = items.first, let dragged = UUID(uuidString: raw) else { return false }
            controller.moveSlot(dragged, onto: slot.id, in: location)
            return true
        } isTargeted: { targeted in
            targetedID = targeted ? slot.id : (targetedID == slot.id ? nil : targetedID)
        }
    }

    private func commitRename(_ id: UUID) {
        controller.rename(id, to: renameText, in: location)
        renamingID = nil
    }
}

// MARK: - Browser

struct PluginBrowserView: View {
    let controller: EffectsController
    let onPick: (AUPluginInfo) -> Void

    @State private var query = ""

    var body: some View {
        let groups = PluginBrowserModel.groups(plugins: controller.plugins, query: query) {
            controller.disabledReason(for: $0)
        }
        VStack(spacing: 0) {
            TextField("Search plugins", text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(DesignTokens.Spacing.sm)
            if let notice = controller.quarantineNotice {
                Text(notice)
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
                    .padding(.bottom, DesignTokens.Spacing.xs)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            if !controller.catalogLoaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 80)
            } else if groups.isEmpty {
                Text(query.isEmpty ? "No effect plugins found" : "No matches")
                    .font(DesignTokens.Typography.pickerText)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                        ForEach(groups) { group in
                            Section {
                                ForEach(group.entries) { entry in
                                    entryRow(entry)
                                }
                            } header: {
                                Text(group.manufacturer)
                                    .font(DesignTokens.Typography.caption.weight(.semibold))
                                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                                    .padding(.horizontal, DesignTokens.Spacing.sm)
                                    .padding(.vertical, 3)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(.regularMaterial)
                            }
                        }
                    }
                }
            }
        }
        .frame(width: 300, height: 340)
        .task {
            if !controller.catalogLoaded { await controller.refreshCatalog() }
        }
    }

    private func entryRow(_ entry: PluginBrowserEntry) -> some View {
        Button {
            onPick(entry.info)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text(entry.info.name)
                    .font(.system(size: 12))
                    .foregroundStyle(entry.isDisabled ? DesignTokens.Colors.textTertiary : DesignTokens.Colors.textPrimary)
                if let reason = entry.disabledReason {
                    Text("Quarantined: \(reason)")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.mutedIndicator)
                        .lineLimit(2)
                }
            }
            .padding(.horizontal, DesignTokens.Spacing.md)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(entry.isDisabled)
    }
}

// MARK: - Sections

private struct GatingNote: View {
    var body: some View {
        Text(EffectsGating.requiresBusNote)
            .font(DesignTokens.Typography.caption)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
    }
}

/// Balance, leveler and effects of one app, as sub-rows of the row grid.
struct AppEffectsSection: View {
    let identifier: String
    let name: String
    let model: EffectsUIModel
    /// The popup's panels show the balance only; the leveler and the effects chain stay in
    /// the code and the settings but are hidden for now.
    var showsLevelerAndEffects = true

    private static func balanceText(_ value: Float) -> String {
        let percent = BalanceMapping.percent(for: value)
        if percent == 0 { return String(localized: "Center") }
        return percent < 0 ? String(localized: "L \(-percent)") : String(localized: "R \(percent)")
    }

    var body: some View {
        let enabled = model.controlsEnabled
        let balance = Binding(
            get: { model.settings.appBalance(for: identifier) },
            set: { model.settings.setAppBalance($0, for: identifier) })
        let fraction = Binding<Double>(
            get: { BalanceMapping.fraction(for: balance.wrappedValue) },
            set: { balance.wrappedValue = BalanceMapping.value(forFraction: $0) })
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                PanelLabel("Balance")
                    .frame(width: 52, alignment: .leading)
                LiquidGlassSlider(value: fraction, showUnityMarker: true, bipolar: true)
                    .onTapGesture(count: 2) { balance.wrappedValue = 0 }
                    .disabled(!enabled)
                    .opacity(enabled ? 1 : 0.4)
                    .accessibilityLabel("Balance")
                    .accessibilityValue(BalanceMapping.label(for: balance.wrappedValue))
                Text(Self.balanceText(balance.wrappedValue))
                    .font(DesignTokens.Typography.percentage)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(width: 48, alignment: .trailing)
            }
            .frame(height: DesignTokens.Dimensions.rowContentHeight - 6)
            .help("Double-click the slider to centre")
            if showsLevelerAndEffects {
            HStack {
                PanelSwitchLabel(title: "Leveler", isOn: Binding(
                    get: { model.settings.isAppLevelerEnabled(for: identifier) },
                    set: { model.settings.setAppLevelerEnabled($0, for: identifier) }))
                Spacer()
                Text("Evens out loud and quiet passages")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .lineLimit(1)
            }
            .disabled(!enabled)
            .opacity(enabled ? 1 : 0.45)
            EffectsChainEditor(location: .app(identifier), ownerName: name, model: model, inPanel: true)
            if !enabled { PanelNote(verbatim: EffectsGating.requiresBusNote) }
            }
        }
    }
}

/// Balance and effects of one output device, shown in the device inspector.
struct DeviceEffectsSection: View {
    let deviceUID: String
    let name: String
    let model: EffectsUIModel

    var body: some View {
        let enabled = model.controlsEnabled
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            BalanceRow(
                value: Binding(
                    get: { model.settings.deviceBalance(for: deviceUID) },
                    set: { model.settings.setDeviceBalance($0, for: deviceUID) }),
                isEnabled: enabled)
            EffectsChainEditor(location: .device(deviceUID), ownerName: name, model: model)
            if !enabled { GatingNote() }
        }
    }
}

/// Global bypass and the master chain, shown in Settings > Audio.
struct MasterEffectsSection: View {
    let model: EffectsUIModel

    var body: some View {
        let enabled = model.controlsEnabled
        SettingsSection("Master Effects") {
            SettingsRow("Bypass All Effects", description: "Compare with and without every plugin chain") {
                Toggle("", isOn: Binding(
                    get: { model.controller.effectsBypassed },
                    set: { model.controller.setEffectsBypassed($0) }))
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
                    .disabled(!enabled)
            }
            SettingsRowDivider()
            VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
                EffectsChainEditor(location: .master, ownerName: String(localized: "Master"), model: model)
                if !enabled { GatingNote() }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}
