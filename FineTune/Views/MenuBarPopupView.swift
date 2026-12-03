// FineTune/Views/MenuBarPopupView.swift
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers
import os

struct MenuBarPopupView: View {
    @Environment(\.locale) private var locale
    /// BetterTune: macOS alert volume, shown as the first row of the Apps section.
    @State private var alertVolume = AlertVolumeController()
    @Bindable var audioEngine: AudioEngine
    @Bindable var deviceVolumeMonitor: DeviceVolumeMonitor
    @ObservedObject var updateManager: UpdateManager

    let permission: AudioRecordingPermission

    /// Accessibility trust state — forwarded to the Settings window for the
    /// media-keys section. Bindable so live re-renders occur when trust flips.
    @Bindable var accessibility: AccessibilityPermissionService

    /// Transient status (offline, suppressionDegraded) for the media-keys banner.
    @Bindable var mediaKeyStatus: MediaKeyStatus

    /// Shared popup visibility flag — mirrored to this service so `MediaKeyMonitor`
    /// can skip HUD display while the popup is the "HUD".
    @Bindable var popupVisibility: PopupVisibilityService

    /// Preview HUD button hook in Settings.
    let hudController: HUDWindowController

    /// Needed so the popup can reconcile the tap state when the user toggles
    /// `mediaKeyControlEnabled` inside Settings. Trust-flip reconciliation is
    /// handled globally via `AccessibilityPermissionService.onTrustChanged`
    /// wired in `FineTuneApp.init`.
    let mediaKeyMonitor: MediaKeyMonitor

    /// Memoized sorted output devices - only recomputed when device list or default changes
    @State private var sortedDevices: [AudioDevice] = []

    /// Memoized sorted input devices
    @State private var sortedInputDevices: [AudioDevice] = []

    /// Which tab is selected (Output / Input / EQ / Metronome)
    @State private var selectedTab: PopupTab = .output

    private var showingInputDevices: Bool {
        get { selectedTab == .input }
        nonmutating set { selectedTab = newValue ? .input : .output }
    }

    /// Track which app has its EQ panel expanded (only one at a time)
    /// Uses DisplayableApp.id (String) to work with both active and inactive apps
    @State private var expandedRowID: String?

    /// Debounce EQ toggle to prevent rapid clicks during animation
    @State private var isEQAnimating = false

    /// Track popup visibility to pause VU meter polling when hidden
    @State private var isPopupVisible = true

    /// Error message shown when AutoEQ profile import fails
    @State private var autoEQImportError: String?
    /// Task that auto-clears the import error after 3 seconds
    @State private var importErrorClearTask: Task<Void, Never>?

    /// Memoized paired Bluetooth devices
    @State private var pairedDevices: [PairedBluetoothDevice] = []

    /// Whether Bluetooth hardware is powered on
    @State private var isBluetoothOn = false

    /// Whether edit mode is active (affects both device priority and app visibility)
    @State private var isEditingDevicePriority = false
    /// Section currently highlighted as an app drop target (edit mode drag between Apps and Direct).
    @State private var appDropTarget: AppSection?
    /// Global frames of the Sounds and Direct sections, to tell where an app drag is let go.
    @State private var appSectionFrames: [AppSection: CGRect] = [:]

    /// Tracks which tab was active when edit mode started (for correct save on exit)
    @State private var wasEditingInputDevices = false

    /// Editable copy of device order for drag-and-drop reordering
    @State private var editableDeviceOrder: [AudioDevice] = []
    /// Live drag of one row of that list, and the measured row heights it is laid out with.
    @State private var reorderDrag: ReorderDragState?
    @State private var reorderRowHeights: [String: CGFloat] = [:]

    /// Device whose inline detail panel is expanded in edit mode (nil when
    /// collapsed). Mirrors the `expandedRowID` pattern used for per-app EQ.
    @State private var expandedDeviceUID: String?

    /// Namespace for device toggle animation
    @Namespace private var deviceToggleNamespace

    @State private var navModel = PopupKeyboardNavModel()
    /// Logical keyboard-nav selection. Plain @State (not @FocusState) so reads
    /// and writes are synchronous within a single event handler — using
    /// @FocusState here raced with SwiftUI's auto-focus-on-key-window claim
    /// (WWDC23 "SwiftUI cookbook for focus" calls this anti-pattern). A single
    /// focusable anchor on the popup body root receives key events; rows
    /// render their selection state purely from this @State value.
    @State private var selectedRow: PopupKeyboardNavModel.RowID? = nil
    /// True once the user presses any nav-vocabulary key. Gates the row-highlight
    /// visual so a fresh popup opens clean even though `selectedRow` may be set.
    @State private var hasKeyboardEngaged: Bool = false
    /// `.onKeyPress` only fires when the modifier-owning view (or a focused
    /// descendant) has focus, so the body root holds a focus anchor.
    @FocusState private var anchorFocused: Bool
    /// Owns keyboard percentage entry (buffer + commit/restore signals), broadcast to
    /// rows via the environment. First responder stays on the nav anchor throughout.
    @State private var textEntry = PopupTextEntryCoordinator()

    @Environment(\.openSettings) private var openSettings

    // MARK: - Resolved Dimensions

    private var popupDimensions: PopupDimensions {
        audioEngine.settingsManager.appSettings.popupSize.dimensions
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(alignment: .center) {
                deviceTabsHeader
                Spacer()
                if isEditingDevicePriority {
                    Text("Drag to reorder")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                } else {
                    defaultDevicesStatus
                }
                Spacer()
                editPriorityButton
                    .opacity(selectedTab.isDeviceTab ? 1 : 0)
                    .disabled(!selectedTab.isDeviceTab)
                settingsButton
            }
            .padding(.bottom, DesignTokens.Spacing.xs)

            ScrollViewReader { proxy in
                ScrollView {
                    mainContent(scrollProxy: proxy)
                }
                .scrollIndicators(.never)
                .frame(maxHeight: popupDimensions.maxContentHeight)
                .onChange(of: selectedRow) { _, newFocus in
                    guard let newFocus else { return }
                    withAnimation(DesignTokens.Animation.hover) {
                        proxy.scrollTo(newFocus, anchor: .center)
                    }
                }
            }
        }
        .padding(popupDimensions.contentPadding)
        .frame(width: popupDimensions.width)

        .background(
            WindowAppearanceBridge(appearance: audioEngine.settingsManager.appSettings.appearance.nsAppearance)
                .frame(width: 0, height: 0)
        )
        .darkGlassBackground()
        .preferredColorScheme(audioEngine.settingsManager.appSettings.appearance.swiftUIColorScheme)
        .environment(\.appearancePreference, audioEngine.settingsManager.appSettings.appearance)
        .environment(\.effectsUI, EffectsUIModel.shared(for: audioEngine.settingsManager))
        .onAppear {
            // Read the alert volume even when its row is hidden, so the placeholder 1 never stands in for it.
            alertVolume.refresh()
            updateSortedDevices()
            updateSortedInputDevices()
            pairedDevices = audioEngine.bluetoothDeviceMonitor.pairedDevices
            isBluetoothOn = audioEngine.bluetoothDeviceMonitor.isBluetoothOn
            // popupVisibility.isVisible is driven by the filtered NSWindow key
            // notifications below, not by .onAppear — SwiftUI mounts this view
            // before the popup is actually shown, and setting isVisible here
            // would suppress the HUD on the first media key at cold launch.
        }
        .onChange(of: audioEngine.outputDevices) { _, _ in
            if isEditingDevicePriority && !wasEditingInputDevices {
                mergeDeviceChanges(from: audioEngine.prioritySortedOutputEntries)
            }
            updateSortedDevices()
            syncNavOrder()
        }
        .onChange(of: audioEngine.inputDevices) { _, _ in
            if isEditingDevicePriority && wasEditingInputDevices {
                mergeDeviceChanges(from: audioEngine.inputDevices)
            }
            updateSortedInputDevices()
            syncNavOrder()
        }
        .onChange(of: selectedTab) { _, _ in
            exitEditModeSaving()
            syncNavOrder()
            if hasKeyboardEngaged {
                selectedRow = navModel.defaultFocus(defaultOutputUID: currentDefaultDeviceUID(), engagedGroupID: showingInputDevices ? nil : audioEngine.activeOutputGroup?.id)
            }
        }
        .onChange(of: audioEngine.apps) { _, _ in
            reconcileExpandedRow()
            syncNavOrder()
        }
        .onChange(of: audioEngine.outputGroups) { _, _ in
            if isEditingDevicePriority && !wasEditingInputDevices {
                mergeDeviceChanges(from: audioEngine.prioritySortedOutputEntries)
            }
            syncNavOrder()
        }
        .onChange(of: isEditingDevicePriority) { _, editing in
            if editing {
                selectedRow = nil
                hasKeyboardEngaged = false
            }
            syncNavOrder()
        }
        .onChange(of: audioEngine.bluetoothDeviceMonitor.pairedDevices) { _, newValue in
            pairedDevices = newValue
        }
        .onChange(of: audioEngine.bluetoothDeviceMonitor.isBluetoothOn) { _, newValue in
            isBluetoothOn = newValue
        }
        .onChange(of: deviceVolumeMonitor.defaultDeviceID) { _, _ in
            updateSortedDevices()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notification in
            // Global notification — fires for every window in the process. Filter to
            // FluidMenuBarExtra's popup window so unrelated windows (the HID-tap
            // primer, NSAlert panels, etc.) don't mark the popup as visible and
            // suppress the HUD.
            guard let window = notification.object as? NSWindow,
                  String(describing: type(of: window)).contains("FluidMenuBarExtra")
            else { return }
            isPopupVisible = true
            popupVisibility.isVisible = true
            audioEngine.bluetoothDeviceMonitor.refresh()
            // Settings may have changed while the popup was closed (reset, hidden devices).
            updateSortedDevices()
            updateSortedInputDevices()
            syncNavOrder()
            hasKeyboardEngaged = false
            selectedRow = nil
            anchorFocused = true
            textEntry.buffer = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { notification in
            guard let window = notification.object as? NSWindow,
                  String(describing: type(of: window)).contains("FluidMenuBarExtra")
            else { return }
            isPopupVisible = false
            popupVisibility.isVisible = false
            hasKeyboardEngaged = false
            selectedRow = nil
            // BetterTune: alignment test tones never outlive the popup.
            TestSignalPlayer.shared.stop()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            // SwiftUI Menu tracking (e.g. sample-rate picker in the device
            // inspector) makes the popup window resign key without deactivating
            // the app. Only treat app-level deactivation as a real dismiss so
            // in-popup pickers don't collapse edit mode.
            exitEditModeSaving()
        }
        // Single focus anchor on the body root. `.onKeyPress` only fires when
        // the modifier-owning view (or a focused descendant) has focus, so the
        // anchor must claim it on popup open. `.focusEffectDisabled` suppresses
        // the OS-drawn focus ring around the entire popup.
        .focusable()
        .focusEffectDisabled()
        .focused($anchorFocused)
        // [.down, .repeat] is required so holding a key keeps moving the
        // selection or adjusting volume — `.down` alone fires once per press.
        .onKeyPress(phases: [.down, .repeat]) { keyPress in
            handleKeyPress(keyPress)
        }
        .environment(textEntry)
        .onChange(of: textEntry.navRestoreNonce) { _, _ in
            // A mouse-driven field edit ended; reclaim nav focus so arrows/Return work.
            anchorFocused = true
        }
        .background {
            Button("") { handleEscape() }
                .keyboardShortcut(.escape, modifiers: [])
                .hidden()
        }
    }

    // MARK: - Edit Priority Button

    /// Edit priority button — pencil ↔ checkmark, styled to match settingsButton
    private var editPriorityButton: some View {
        Button(isEditingDevicePriority ? "Done reordering" : "Reorder devices",
               systemImage: isEditingDevicePriority ? "checkmark" : "pencil") {
            toggleDevicePriorityEdit()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: isEditingDevicePriority ? .bold : .regular))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        .frame(
            minWidth: DesignTokens.Dimensions.minTouchTarget,
            minHeight: DesignTokens.Dimensions.minTouchTarget
        )
        .contentShape(Rectangle())
        .animation(.spring(response: 0.3, dampingFraction: 0.75), value: isEditingDevicePriority)
        .help(isEditingDevicePriority ? "Done reordering" : "Reorder devices")
    }

    // MARK: - Settings Button

    private var settingsButton: some View {
        Button("Settings", systemImage: "gearshape.fill") {
            openSettingsWindow()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.system(size: 12))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        .frame(
            minWidth: DesignTokens.Dimensions.minTouchTarget,
            minHeight: DesignTokens.Dimensions.minTouchTarget
        )
        .contentShape(Rectangle())
    }

    /// Handles Escape key: closes EQ first, then dismisses the popup.
    /// Escape order: inline group editor → expanded device detail → edit mode → expanded app EQ →
    /// popup dismiss. Expanded device detail is checked before
    /// `isEditingDevicePriority` so Escape collapses the row first rather than
    /// tearing down edit mode entirely.
    private func handleEscape() {
        reconcileExpandedRow()
        // The hidden Escape keyboardShortcut button can win over `.onKeyPress`, so an
        // in-progress keyboard entry is cancelled here too.
        if textEntry.buffer != nil {
            textEntry.buffer = nil
            return
        }
        if expandedDeviceUID != nil {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expandedDeviceUID = nil
            }
        } else if isEditingDevicePriority {
            toggleDevicePriorityEdit()
        } else if expandedRowID != nil {
            // Collapse any expanded app EQ panel
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expandedRowID = nil
            }
        } else {
            NSApp.keyWindow?.resignKey()
        }
    }

    private func reconcileExpandedRow() {
        var valid = Set(audioEngine.visibleDisplayableApps.map(\.id))
        valid.insert(AudioApp.alertSourceIdentifier)
        expandedRowID = PopupKeyboardNavModel.reconcileExpanded(expandedRowID, validIDs: valid)
    }

    private func openSettingsWindow(groupID: UUID? = nil) {
        // BetterTune: group rows deep-link into Settings → Output Groups.
        if groupID != nil {
            SettingsNavigator.shared.showOutputGroups(groupID: groupID)
        }
        presentSettings()
    }

    /// Edit mode's "+ Add Group" (new: true) and gear: Settings → Output Groups.
    private func openOutputGroupSettings(newGroup: Bool) {
        SettingsNavigator.shared.showOutputGroups(newGroup: newGroup)
        presentSettings()
    }

    private func presentSettings() {
        exitEditModeSaving()
        NSApp.keyWindow?.resignKey()
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    // MARK: - Main Content

    @ViewBuilder
    private func mainContent(scrollProxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // Top section swaps per tab; Apps and Direct below stay on every tab.
            switch selectedTab {
            case .eq: MasterEQPanel(audioEngine: audioEngine)
            case .metronome: MetronomeTabView(audioEngine: audioEngine)
            case .output, .input: devicesSection
            }

            // Sounds (active + pinned inactive apps) on every tab.
            PopupSectionGap()
            appsSection(scrollProxy: scrollProxy)
                .appDropZone(.apps, target: appDropTarget, enabled: isEditingDevicePriority, frames: $appSectionFrames)

            // Direct apps (never tapped): while one is playing or pinned, and always in edit mode as the drop target.
            if isEditingDevicePriority || !audioEngine.normalDirectRows.isEmpty {
                PopupSectionGap()
                directSection
                    .appDropZone(.direct, target: appDropTarget, enabled: isEditingDevicePriority, frames: $appSectionFrames)
            }

            PopupDivider()

            // Footer: quick loudness switches (left), quit (right)
            HStack {
                PopupFooterToggles(audioEngine: audioEngine)

                Spacer()

                Button {
                    NSApplication.shared.terminate(nil)
                } label: {
                    HStack(spacing: 6) {
                        Text("Quit")
                        Text("⌘Q")
                            .foregroundStyle(DesignTokens.Colors.textTertiary)
                    }
                }
                .buttonStyle(.plain)
                .font(DesignTokens.Typography.caption)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .glassButtonStyle()
                .accessibilityLabel("Quit BetterTune")
                .help("Quit BetterTune (⌘Q)")
            }
        }
    }

    // MARK: - Default Devices Status

    /// Name of the current default output device
    private var defaultOutputDeviceName: String {
        // An engaged output group is the output: show it instead of its clock device.
        if audioEngine.isOutputGroupEngaged, let group = audioEngine.activeOutputGroup {
            return group.name
        }
        guard let uid = deviceVolumeMonitor.defaultDeviceUID,
              let device = sortedDevices.first(where: { $0.uid == uid }) else {
            return l10n("No Output", locale)
        }
        return device.name
    }

    /// Icon of the engaged output group, or nil when a single device is the output.
    private var engagedGroupSymbol: String? {
        guard audioEngine.isOutputGroupEngaged, let group = audioEngine.activeOutputGroup else { return nil }
        return group.iconSymbol ?? OutputGroup.defaultIconSymbol
    }

    /// Name of the current default input device
    private var defaultInputDeviceName: String {
        guard let uid = deviceVolumeMonitor.defaultInputDeviceUID,
              let device = sortedInputDevices.first(where: { $0.uid == uid }) else {
            return l10n("No Input", locale)
        }
        return device.name
    }

    /// Subtle display of both default devices in header
    private var defaultDevicesStatus: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            // Output device
            HStack(spacing: 3) {
                Image(systemName: engagedGroupSymbol ?? "speaker.wave.2.fill")
                    .font(.system(size: 9))
                Text(defaultOutputDeviceName)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }

            // Separator
            Text("·")

            // Input device
            HStack(spacing: 3) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 9))
                Text(defaultInputDeviceName)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(DesignTokens.Colors.textSecondary)
    }

    // MARK: - Device Toggle

    /// Icon-only tab group: Output, Input, EQ, Metronome
    private var deviceTabsHeader: some View {
        PopupTabBar(
            selection: $selectedTab,
            namespace: deviceToggleNamespace,
            eqEnabled: audioEngine.masterEQ.isEnabled,
            metronomeRunning: audioEngine.metronome.isRunning,
            metronomeBeat: audioEngine.metronome.currentBeat
        )
    }

    // MARK: - Subviews

    @ViewBuilder
    private var devicesSection: some View {
        // Same header as Sounds and Direct, so every list in the popup is labelled.
        PopupSection(title: "Devices", help: isEditingDevicePriority ? "Hidden devices and groups are never switched to automatically" : nil, trailing: {
            if isEditingDevicePriority && !showingInputDevices {
                GroupHeaderControls(
                    onAdd: { openOutputGroupSettings(newGroup: true) },
                    onOpenSettings: { openOutputGroupSettings(newGroup: false) }
                )
            }
        }) {
            devicesContent
        }
    }

    private var devicesContent: some View {
        VStack(spacing: 0) {
            if isEditingDevicePriority {
                // Edit mode: drag-and-drop reordering (works for both output and input)
                let defaultDeviceID = showingInputDevices
                    ? deviceVolumeMonitor.defaultInputDeviceID
                    : deviceVolumeMonitor.defaultDeviceID
                ForEach(visibleEditableOrder, id: \.uid) { device in
                    if let group = editableGroup(for: device) {
                        editableGroupRow(group: group, device: device)
                    } else {
                        editableDeviceRow(device: device, defaultDeviceID: defaultDeviceID)
                    }
                }
                // Hidden entries stay in this section, at the bottom, by name: no handle, no drag.
                ForEach(hiddenDeviceItems) { hiddenRow($0) }

                // Paired Bluetooth devices (output tab only)
                if !showingInputDevices {
                    if !isBluetoothOn {
                        Text("Turn on Bluetooth to connect devices")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.top, DesignTokens.Spacing.xs)
                    } else {
                        // Filter out any device already in the output list (handles
                        // IOBluetooth/CoreAudio timing desync where both report the device).
                        let connectedNames = Set(editableDeviceOrder.map(\.name))
                        let filteredPaired = pairedDevices.filter { !connectedNames.contains($0.name) }
                        if !filteredPaired.isEmpty {
                            PopupSectionGap()
                            PopupSection(title: "Paired") {
                                let duplicateNames = Set(Dictionary(grouping: filteredPaired, by: \.name).filter { $0.value.count > 1 }.keys)
                                ForEach(Array(filteredPaired.enumerated()), id: \.element.id) { index, device in
                                    PairedDeviceRow(
                                        device: device,
                                        isConnecting: audioEngine.bluetoothDeviceMonitor.connectingIDs.contains(device.id),
                                        errorMessage: audioEngine.bluetoothDeviceMonitor.connectionErrors[device.id],
                                        subtitle: duplicateNames.contains(device.name) ? "\u{2026}" + device.id.suffix(5) : nil,
                                        number: index + 1,
                                        onConnect: {
                                            audioEngine.bluetoothDeviceMonitor.connect(device: device)
                                        }
                                    )
                                }
                            }
                        }
                    }
                }
            } else if showingInputDevices {
                ForEach(sortedInputDevices) { device in
                    InputDeviceRow(
                        device: device,
                        isDefault: device.id == deviceVolumeMonitor.defaultInputDeviceID,
                        volume: deviceVolumeMonitor.inputVolumes[device.id] ?? 1.0,
                        isMuted: deviceVolumeMonitor.inputMuteStates[device.id] ?? false,
                        onSetDefault: {
                            audioEngine.setLockedInputDevice(device)
                        },
                        onVolumeChange: { volume in
                            deviceVolumeMonitor.setInputVolume(for: device.id, to: volume)
                        },
                        onMuteToggle: {
                            let currentMute = deviceVolumeMonitor.inputMuteStates[device.id] ?? false
                            deviceVolumeMonitor.setInputMute(for: device.id, to: !currentMute)
                        },
                        isFocused: hasKeyboardEngaged && selectedRow == .device(uid: device.uid),
                        iconOverrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid)
                    )
                    .id(PopupKeyboardNavModel.RowID.device(uid: device.uid))
                }
            } else {
                // While a group is engaged its row is the selected output. Its clock device is
                // technically the macOS default, but showing it as selected would hide that
                // clicking it turns the group off and plays on that device alone (GR-2).
                let isGroupEngaged = audioEngine.isOutputGroupEngaged
                ForEach(outputListRows) { row in
                  switch row {
                  case .group(let group):
                    OutputGroupRows(
                        audioEngine: audioEngine,
                        onlyGroupID: group.id,
                        focusedGroupID: focusedGroupID,
                        onOpenSettings: { openSettingsWindow(groupID: $0) },
                        autoEQImportError: autoEQImportError,
                        onAutoEQImport: { importAutoEQFile(for: $0) },
                        isPopupVisible: isPopupVisible
                    )
                  case .device(let device):
                    let selection = audioEngine.getAutoEQSelection(for: device.uid)
                    let profileName: String? = {
                        guard let sel = selection else { return nil }
                        return audioEngine.autoEQProfileManager.profile(for: sel.profileID)?.name
                            ?? audioEngine.autoEQProfileManager.catalogEntry(for: sel.profileID)?.name
                    }()

                    DeviceRow(
                        device: device,
                        isDefault: device.uid == audioEngine.displayedDefaultOutputUID && !isGroupEngaged,
                        volume: deviceVolumeMonitor.volumes[device.id] ?? 1.0,
                        isMuted: deviceVolumeMonitor.muteStates[device.id] ?? false,
                        volumeBackend: audioEngine.outputVolumeBackend(for: device.id),
                        onSetDefault: {
                            audioEngine.setDefaultOutputDevice(device.id)
                        },
                        onVolumeChange: { volume in
                            deviceVolumeMonitor.setVolume(for: device.id, to: volume)
                        },
                        onMuteToggle: {
                            let currentMute = deviceVolumeMonitor.muteStates[device.id] ?? false
                            deviceVolumeMonitor.setMute(for: device.id, to: !currentMute)
                        },
                        autoEQProfileName: profileName,
                        autoEQEnabled: selection?.isEnabled ?? false,
                        onAutoEQToggle: { enabled in
                            audioEngine.setAutoEQEnabled(for: device.uid, enabled: enabled)
                        },
                        autoEQProfileManager: audioEngine.autoEQProfileManager,
                        autoEQSelection: selection,
                        autoEQFavoriteIDs: audioEngine.settingsManager.favoriteAutoEQProfileIDs,
                        onAutoEQSelect: { profile in
                            audioEngine.setAutoEQProfile(for: device.uid, profileID: profile?.id)
                        },
                        onAutoEQImport: {
                            importAutoEQFile(for: device.uid)
                        },
                        onAutoEQToggleFavorite: { id in
                            if audioEngine.settingsManager.isAutoEQFavorite(id: id) {
                                audioEngine.settingsManager.unfavoriteAutoEQProfile(id: id)
                            } else {
                                audioEngine.settingsManager.favoriteAutoEQProfile(id: id)
                            }
                        },
                        autoEQImportError: autoEQImportError,
                        autoEQPreampEnabled: audioEngine.autoEQPreampEnabled,
                        onAutoEQPreampToggle: {
                            audioEngine.setAutoEQPreampEnabled(!audioEngine.autoEQPreampEnabled)
                        },
                        isFocused: hasKeyboardEngaged && selectedRow == .device(uid: device.uid),
                        iconOverrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid),
                        isGroupMember: isGroupEngaged && (audioEngine.activeOutputGroup?.memberUIDs.contains(device.uid) ?? false),
                        getLevel: { audioEngine.outputLevel(forDeviceUID: device.uid) },
                        isPopupVisible: isPopupVisible,
                        eqPanel: AnyView(DeviceEffectsPanel(audioEngine: audioEngine, deviceUID: device.uid,
                                                            importError: autoEQImportError,
                                                            onImport: { importAutoEQFile(for: $0) })),
                        isEQActive: audioEngine.isDeviceEffectActive(device.uid)
                    )
                    .id(PopupKeyboardNavModel.RowID.device(uid: device.uid))
                  }
                }

                if sortedDevices.count >= 2 && audioEngine.outputGroups.isEmpty {
                    GroupsHint()
                }
            }
        }
    }

    /// Normal-mode output rows: devices and visible groups in the merged priority order.
    /// Hidden groups stay out unless one is on; unavailable groups never show here.
    private var outputListRows: [OutputListRow] {
        let settings = audioEngine.settingsManager
        let groups = HiddenList.normalModeGroups(audioEngine.listedOutputGroups, activeID: settings.activeOutputGroupID) {
            settings.isOutputGroupHidden($0)
        }
        return OutputListRow.merge(devices: sortedDevices, groups: groups, priorityOrder: settings.devicePriorityOrder)
    }

    private func setReorderHeight(_ uid: String, _ height: CGFloat) {
        if reorderRowHeights[uid] != height { reorderRowHeights[uid] = height }
    }

    /// Live reorder: the dragged row follows the pointer, the rows it passes slide aside; on drop
    /// the order is committed and the dragged row eases from where it was released into its slot.
    private func handleReorderDrag(uid: String, _ event: ReorderDragEvent) {
        // Hidden entries are not rows here: the drag works on the visible list and the move is
        // mapped back so hidden entries keep their stored places.
        let order = visibleEditableOrder.map(\.uid)
        guard let from = order.firstIndex(of: uid) else { return }
        switch event {
        case .changed(let translation):
            reorderDrag = ReorderDragState(uid: uid, translation: translation)
        case .ended(let translation):
            let layout = ReorderLayout(heights: order.map { reorderRowHeights[$0] ?? 0 }, draggedIndex: from)
            let target = layout.targetIndex(translation: translation)
            let shift = layout.settleShift(target: target)
            // Commit without animation: the passed rows' layout moves by exactly what their
            // offsets were, and the dragged row keeps its on-screen position.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if target != from {
                    let full = HiddenList.moved(full: editableDeviceOrder.map(\.uid), visible: order, id: uid, visibleTarget: target)
                    let byUID = Dictionary(editableDeviceOrder.map { ($0.uid, $0) }, uniquingKeysWith: { a, _ in a })
                    editableDeviceOrder = full.compactMap { byUID[$0] }
                }
                reorderDrag = ReorderDragState(uid: uid, translation: translation - shift)
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { reorderDrag = nil }
        }
    }

    private func isEditEntryHidden(_ device: AudioDevice) -> Bool {
        let settings = audioEngine.settingsManager
        if !showingInputDevices, let id = OutputGroup.id(fromPriorityEntry: device.uid) {
            return settings.isOutputGroupHidden(id)
        }
        return showingInputDevices ? settings.isInputDeviceHidden(device.uid) : settings.isOutputDeviceHidden(device.uid)
    }

    /// The reorderable rows of the edit list: hidden entries live in the Hidden section.
    private var visibleEditableOrder: [AudioDevice] {
        editableDeviceOrder.filter { !isEditEntryHidden($0) }
    }

    private func toggleEditDeviceHidden(_ uid: String) {
        withAnimation(Self.hideAnimation) {
            if expandedDeviceUID == uid { expandedDeviceUID = nil }
            if showingInputDevices {
                audioEngine.settingsManager.toggleInputDeviceHidden(uid: uid)
            } else {
                audioEngine.settingsManager.toggleOutputDeviceHidden(uid: uid)
            }
        }
    }

    private static let hideAnimation = Animation.spring(response: 0.3, dampingFraction: 0.8)

    private func editableGroup(for device: AudioDevice) -> OutputGroup? {
        guard !showingInputDevices, let id = OutputGroup.id(fromPriorityEntry: device.uid) else { return nil }
        return audioEngine.outputGroups.first { $0.id == id }
    }

    /// Group row of the priority-edit list: same row and reorder behavior as a device.
    @ViewBuilder
    private func editableGroupRow(group: OutputGroup, device: AudioDevice) -> some View {
        OutputGroupEditEntry(
            audioEngine: audioEngine,
            group: group,
            onEdit: { openSettingsWindow(groupID: group.id) },
            onDrag: { handleReorderDrag(uid: device.uid, $0) }
        )
        .reorderRow(uid: device.uid, order: visibleEditableOrder.map(\.uid), drag: reorderDrag, heights: reorderRowHeights) { setReorderHeight(device.uid, $0) }
    }

    private var focusedGroupID: UUID? {
        guard hasKeyboardEngaged, case .group(let id)? = selectedRow else { return nil }
        return id
    }

    /// Builds a single row for the priority-edit list. Extracted from
    /// `devicesContent` because the inline expression exceeded Swift's
    /// type-check budget once hide + expand + drop-destination were combined.
    @ViewBuilder
    private func editableDeviceRow(
        device: AudioDevice,
        defaultDeviceID: AudioDeviceID
    ) -> some View {
        let isDeviceHidden = showingInputDevices
            ? audioEngine.settingsManager.isInputDeviceHidden(device.uid)
            : audioEngine.settingsManager.isOutputDeviceHidden(device.uid)

        DeviceEditRow(
            device: device,
            iconOverrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid),
            isDefault: device.id == defaultDeviceID && (showingInputDevices || !audioEngine.isOutputGroupEngaged),
            isGroupMember: !showingInputDevices && audioEngine.isOutputGroupEngaged
                && (audioEngine.activeOutputGroup?.memberUIDs.contains(device.uid) ?? false),
            isInputDevice: showingInputDevices,
            isExpanded: expandedDeviceUID == device.uid,
            isHidden: isDeviceHidden,
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expandedDeviceUID = (expandedDeviceUID == device.uid) ? nil : device.uid
                }
            },
            onToggleHidden: { toggleEditDeviceHidden(device.uid) },
            onIconSelect: { symbol in
                audioEngine.settingsManager.setDeviceIconOverride(for: device.uid, to: symbol)
            },
            volume: editDeviceVolume(device),
            onDrag: { handleReorderDrag(uid: device.uid, $0) },
            expandedContent: {
                if expandedDeviceUID == device.uid {
                    if showingInputDevices {
                        // Inputs get the inspector grid only; the volume-tier override is output-only.
                        DeviceDetailSheet(inputDevice: device, transportType: device.id.readTransportType())
                    } else {
                        DeviceDetailSheet(
                            device: device,
                            transportType: device.id.readTransportType(),
                            autoDetectedTier: deviceVolumeMonitor.autoDetectedOutputVolumeBackend(for: device.id),
                            currentOverride: audioEngine.settingsManager.getDeviceVolumeTierOverride(for: device.uid),
                            onOverrideChange: { newTier in
                                audioEngine.settingsManager.setDeviceVolumeTierOverride(for: device.uid, to: newTier)
                                deviceVolumeMonitor.applyTierOverrideChange(for: device.id)
                            },
                            onDismiss: {}
                        )
                    }
                }
            }
        )
        .reorderRow(uid: device.uid, order: visibleEditableOrder.map(\.uid), drag: reorderDrag, heights: reorderRowHeights) { setReorderHeight(device.uid, $0) }
    }

    /// Volume of a device row in edit mode, with the same bindings as its normal row.
    private func editDeviceVolume(_ device: AudioDevice) -> AnyView {
        let id = device.id
        if showingInputDevices {
            return AnyView(EditVolumeControls(
                fraction: Double(deviceVolumeMonitor.inputVolumes[id] ?? 1.0),
                isMuted: deviceVolumeMonitor.inputMuteStates[id] ?? false,
                unmuteFraction: 0.5,
                isInput: true,
                onFraction: { deviceVolumeMonitor.setInputVolume(for: id, to: Float($0)) },
                setMuted: { deviceVolumeMonitor.setInputMute(for: id, to: $0) }
            ))
        }
        let backend = audioEngine.outputVolumeBackend(for: id)
        return AnyView(EditVolumeControls(
            fraction: DeviceRow.volumeToSlider(deviceVolumeMonitor.volumes[id] ?? 1.0, backend: backend),
            isMuted: deviceVolumeMonitor.muteStates[id] ?? false,
            unmuteFraction: 0.5,
            onFraction: { deviceVolumeMonitor.setVolume(for: id, to: DeviceRow.sliderToVolume($0, backend: backend)) },
            setMuted: { deviceVolumeMonitor.setMute(for: id, to: $0) }
        ))
    }

    /// Volume of an app row in edit mode: the running app's, or the pinned app's stored one.
    private func editAppVolume(_ displayable: DisplayableApp) -> AnyView {
        let id = displayable.id
        if let app = displayable.activeApp {
            return AnyView(EditVolumeControls(
                fraction: VolumeMapping.gainToSlider(audioEngine.getVolume(for: app)),
                isMuted: audioEngine.getMute(for: app),
                onFraction: { audioEngine.setVolume(for: app, to: VolumeMapping.sliderToGain($0)) },
                setMuted: { audioEngine.setMute(for: app, to: $0) }
            ))
        }
        return AnyView(EditVolumeControls(
            fraction: VolumeMapping.gainToSlider(audioEngine.getVolumeForInactive(identifier: id)),
            isMuted: audioEngine.getMuteForInactive(identifier: id),
            onFraction: { audioEngine.setVolumeForInactive(identifier: id, to: VolumeMapping.sliderToGain($0)) },
            setMuted: { audioEngine.setMuteForInactive(identifier: id, to: $0) }
        ))
    }

    /// Hidden devices (or inputs) and groups of the edit list, by name. They stay in the Devices
    /// section, below the rows that can be dragged.
    private var hiddenDeviceItems: [HiddenItem] {
        let items = editableDeviceOrder.filter { isEditEntryHidden($0) }.compactMap { device -> HiddenItem? in
            if let group = editableGroup(for: device) {
                return HiddenItem(kind: .group, key: device.uid, name: group.name)
            }
            if !showingInputDevices && OutputGroup.id(fromPriorityEntry: device.uid) != nil { return nil }
            return HiddenItem(kind: .device, key: device.uid, name: device.name)
        }
        return HiddenList.sorted(items)
    }

    /// Hidden apps and the alert row, by name: the bottom of the Sounds section.
    private var hiddenSoundsItems: [HiddenItem] {
        HiddenList.sorted(audioEngine.hiddenSoundsItems(alertName: l10n("Alert Volume", locale)))
    }

    @ViewBuilder
    private func hiddenRow(_ item: HiddenItem) -> some View {
        switch item.kind {
        case .device:
            if let device = editableDeviceOrder.first(where: { $0.uid == item.key }) {
                let defaultID = showingInputDevices ? deviceVolumeMonitor.defaultInputDeviceID : deviceVolumeMonitor.defaultDeviceID
                HiddenEditRow(name: item.name, volume: editDeviceVolume(device), eyeInFirstSlot: true, onUnhide: { toggleEditDeviceHidden(device.uid) }) {
                    DeviceBadge(
                        icon: DeviceIconResolver.displayIcon(
                            overrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid),
                            automatic: device.icon, deviceName: device.name),
                        isSelected: device.id == defaultID && (showingInputDevices || !audioEngine.isOutputGroupEngaged),
                        fallbackSymbol: showingInputDevices ? "mic" : "speaker.wave.2.fill",
                        isGroupMember: !showingInputDevices && audioEngine.isOutputGroupEngaged
                            && (audioEngine.activeOutputGroup?.memberUIDs.contains(device.uid) ?? false))
                }
            }
        case .group:
            if let device = editableDeviceOrder.first(where: { $0.uid == item.key }),
               let group = editableGroup(for: device) {
                HiddenEditRow(
                    name: group.name,
                    subtitle: audioEngine.groupMemberSummary(group, locale: locale),
                    volume: AnyView(GroupEditVolume(audioEngine: audioEngine, group: group)),
                    eyeInFirstSlot: true,
                    onUnhide: { withAnimation(Self.hideAnimation) { audioEngine.settingsManager.toggleOutputGroupHidden(group.id) } }
                ) {
                    DeviceBadge(icon: nil,
                                isSelected: audioEngine.isOutputGroupEngaged && audioEngine.activeOutputGroup?.id == group.id,
                                fallbackSymbol: group.iconSymbol ?? OutputGroup.defaultIconSymbol)
                }
            }
        case .app:
            if let displayable = audioEngine.soundsRows.compactMap({ row -> DisplayableApp? in
                if case .app(let app) = row, app.id == item.key { return app }
                return nil
            }).first {
                let id = displayable.id
                HiddenEditRow(name: item.name, volume: editAppVolume(displayable), pinned: audioEngine.isPinned(identifier: id), onUnhide: { withAnimation(Self.hideAnimation) { toggleAppHidden(id) } }) {
                    Image(nsImage: displayable.icon)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                        .boostBadge(displayable.activeApp.map { audioEngine.getBoost(for: $0) } ?? audioEngine.getBoostForInactive(identifier: id),
                                    pinned: audioEngine.isPinned(identifier: id))
                }
            }
        case .alert:
            HiddenEditRow(
                name: item.name,
                volume: AnyView(AlertEditVolume(controller: alertVolume)),
                pinned: true,
                pinHelp: "Alert sounds are always listed",
                onUnhide: { withAnimation(Self.hideAnimation) { audioEngine.settingsManager.setAlertRowVisible(true) } }
            ) {
                AlertSoundsTile()
            }
        }
    }

    @ViewBuilder
    private func appsSection(scrollProxy: ScrollViewProxy) -> some View {
        PopupSection(title: "Sounds") {
            if permission.status != .authorized {
                PermissionBannerView(permission: permission)
            } else if isEditingDevicePriority {
                appEditModeContent
            } else {
                appsContent(scrollProxy: scrollProxy)
            }
        }
    }

    /// Edit mode content of Sounds: one column, apps and the alert row in one reorderable list.
    @ViewBuilder
    private var appEditModeContent: some View {
        let rows = audioEngine.visibleSoundsRows
        let order = rows.map(\.id)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                soundsEditRow(row)
                    .reorderRow(uid: row.id, order: order, drag: reorderDrag, heights: reorderRowHeights) { setReorderHeight(row.id, $0) }
            }
            // Hidden apps and the alert row: still in Sounds, at the bottom, by name, not draggable.
            ForEach(hiddenSoundsItems) { hiddenRow($0) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func soundsEditRow(_ row: SoundsRow) -> some View {
        switch row {
        case .alert:
            AlertEditRow(
                controller: alertVolume,
                isVisible: audioEngine.settingsManager.isAlertRowVisible,
                onToggleVisible: { withAnimation(Self.hideAnimation) { audioEngine.settingsManager.setAlertRowVisible(!audioEngine.settingsManager.isAlertRowVisible) } },
                onDrag: { handleSoundsDrag(id: row.id, $0, at: $1) }
            )
        case .app(let displayable):
            let id = displayable.id
            let pinned = audioEngine.isPinned(identifier: id)
            AppEditRow(
                icon: displayable.icon,
                name: displayable.displayName,
                isPinned: pinned,
                boost: displayable.activeApp.map { audioEngine.getBoost(for: $0) } ?? audioEngine.getBoostForInactive(identifier: id),
                isHidden: audioEngine.isAppHidden(identifier: id),
                volume: editAppVolume(displayable),
                onTogglePin: {
                    if pinned {
                        audioEngine.unpinApp(id)
                    } else if let app = displayable.activeApp {
                        audioEngine.pinApp(app)
                    }
                },
                onToggleHidden: { withAnimation(Self.hideAnimation) { toggleAppHidden(id) } },
                onDrag: { handleSoundsDrag(id: id, $0, at: $1) }
            )
        }
    }

    /// Live reorder of the Sounds list; dropping commits the order and pins the dragged app.
    /// One gesture drives both drags: while the pointer is inside Direct the row just follows it
    /// (the section lights up) and letting go there moves the app to Direct instead of reordering.
    /// The alert row is not an app, so it never counts as over Direct.
    private func handleSoundsDrag(id: String, _ event: ReorderDragEvent, at point: CGPoint) {
        let visibleRows = audioEngine.visibleSoundsRows
        let order = visibleRows.map(\.id)
        guard let from = order.firstIndex(of: id) else { return }
        let payload = visibleRows.first { $0.id == id }.flatMap(AppSectionDrop.payload(for:))
        let overDirect = payload != nil && AppSectionDrop.section(at: point, frames: appSectionFrames) == .direct
        switch event {
        case .changed(let translation):
            appDropTarget = overDirect ? .direct : nil
            reorderDrag = ReorderDragState(uid: id, translation: translation)
        case .ended(let translation):
            appDropTarget = nil
            if overDirect, let payload, handleAppDrop([payload], target: .direct) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { reorderDrag = nil }
                return
            }
            let layout = ReorderLayout(heights: order.map { reorderRowHeights[$0] ?? 0 }, draggedIndex: from)
            let target = layout.targetIndex(translation: translation)
            let shift = layout.settleShift(target: target)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if target != from { audioEngine.moveVisibleSoundsRow(id: id, visibleTarget: target) }
                reorderDrag = ReorderDragState(uid: id, translation: translation - shift)
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { reorderDrag = nil }
        }
    }

    /// Direct apps: never tapped by BetterTune. The normal popup lists the ones that play plus the
    /// pinned ones (hidden apps left out), like Sounds; edit mode lists every app with pin and
    /// eye, hidden ones dimmed at the bottom.
    @ViewBuilder
    private var directSection: some View {
        PopupSection(title: "Direct", help: "Not processed by BetterTune — plays exactly as macOS sends it") {
            if isEditingDevicePriority {
                directEditContent
            } else {
                ForEach(audioEngine.normalDirectRows) { row in
                    DirectAppRow(
                        icon: DisplayableApp.loadIcon(bundleID: row.info.bundleID),
                        name: row.info.displayName,
                        activity: directActivity(for: row.info),
                        isPinned: row.isPinned
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var directEditContent: some View {
        let rows = audioEngine.editDirectRows
        let hidden = audioEngine.hiddenDirectRows
        let order = rows.map(\.id)
        if rows.isEmpty && hidden.isEmpty {
            DirectEmptyState()
        }
        VStack(alignment: .leading, spacing: 0) {
            ForEach(rows) { row in
                DirectEditRow(
                    icon: DisplayableApp.loadIcon(bundleID: row.info.bundleID),
                    name: row.info.displayName,
                    isPinned: row.isPinned,
                    onTogglePin: { audioEngine.setDirectPinned(id: row.id, pinned: !row.isPinned) },
                    onToggleHidden: { withAnimation(Self.hideAnimation) { toggleAppHidden(row.id) } },
                    onDrag: { handleDirectDrag(id: row.id, $0, at: $1) }
                )
                .reorderRow(uid: row.id, order: order, drag: reorderDrag, heights: reorderRowHeights) { setReorderHeight(row.id, $0) }
            }
            // Hidden Direct apps: still in Direct, at the bottom, by name, not draggable.
            ForEach(hidden) { row in
                HiddenEditRow(name: row.info.displayName, pinned: row.isPinned, onUnhide: { withAnimation(Self.hideAnimation) { toggleAppHidden(row.id) } }) {
                    Image(nsImage: DisplayableApp.loadIcon(bundleID: row.info.bundleID))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                        .boostBadge(.x1, pinned: row.isPinned)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// A Direct row dragged by its handle. Inside Direct it reorders live and, on drop, pins the
    /// app and stores the order; while the pointer is inside Sounds that section lights up and
    /// letting go there returns the app to Sounds instead.
    private func handleDirectDrag(id: String, _ event: ReorderDragEvent, at point: CGPoint) {
        let order = audioEngine.editDirectRows.map(\.id)
        guard let from = order.firstIndex(of: id) else { return }
        let overApps = AppSectionDrop.section(at: point, frames: appSectionFrames) == .apps
        switch event {
        case .changed(let translation):
            appDropTarget = overApps ? .apps : nil
            reorderDrag = ReorderDragState(uid: id, translation: translation)
        case .ended(let translation):
            appDropTarget = nil
            if overApps, handleAppDrop([AppSectionDrop.payload(for: id)], target: .apps) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { reorderDrag = nil }
                return
            }
            let layout = ReorderLayout(heights: order.map { reorderRowHeights[$0] ?? 0 }, draggedIndex: from)
            let target = layout.targetIndex(translation: translation)
            let shift = layout.settleShift(target: target)
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                if target != from { audioEngine.moveVisibleDirectRow(id: id, visibleTarget: target) }
                reorderDrag = ReorderDragState(uid: id, translation: translation - shift)
            }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.82)) { reorderDrag = nil }
        }
    }

    /// Moves a dragged app between Sounds and Direct (returns false when it is already there).
    private func handleAppDrop(_ payloads: [String], target: AppSection) -> Bool {
        let directIDs = Set(audioEngine.settingsManager.getIgnoredAppInfo().map(\.persistenceIdentifier))
        guard let payload = payloads.first,
              let action = AppSectionDrop.resolve(payload: payload, target: target, directIDs: directIDs) else { return false }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            switch action {
            case .moveToDirect(let id): audioEngine.moveAppToDirect(id: id)
            case .moveToApps(let id): audioEngine.unignoreApp(id)
            }
        }
        return true
    }

    private func toggleAppHidden(_ id: String) {
        audioEngine.setAppHidden(identifier: id, hidden: !audioEngine.isAppHidden(identifier: id))
    }

    private func directActivity(for info: IgnoredAppInfo) -> String? {
        guard let app = audioEngine.apps.first(where: { $0.persistenceIdentifier == info.persistenceIdentifier }) else { return nil }
        return audioEngine.isAutoDirect(app) ? l10n("Using input", locale) : l10n("Playing", locale)
    }

    private func appsContent(scrollProxy: ScrollViewProxy) -> some View {
        let presets = audioEngine.settingsManager.getUserPresets()
        return VStack(alignment: .leading, spacing: 0) {
            // No empty-state notice: the alert row keeps the section from looking empty.
            ForEach(audioEngine.visibleSoundsRows) { row in
                switch row {
                case .alert:
                    alertRow
                case .app(let displayableApp):
                    switch displayableApp {
                    case .active(let app):
                        activeAppRow(app: app, displayableApp: displayableApp, userPresets: presets, scrollProxy: scrollProxy)
                            .environment(\.appIsPinned, audioEngine.isPinned(app))
                    case .pinnedInactive(let info):
                        inactiveAppRow(info: info, displayableApp: displayableApp, userPresets: presets, scrollProxy: scrollProxy)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// macOS alert sounds as the last source in the list, built like an app row.
    private var alertRow: some View {
        let alertID = AudioApp.alertSourceIdentifier
        return AlertVolumeRow(
            controller: alertVolume,
            deviceVolumeMonitor: deviceVolumeMonitor,
            devices: sortedDevices,
            deviceIconOverrides: audioEngine.settingsManager.deviceIconOverrides,
            boost: audioEngine.alertBoost,
            onBoostChange: { audioEngine.setAlertBoost($0) },
            eqSettings: audioEngine.alertEQSettings,
            userPresets: audioEngine.settingsManager.getUserPresets(),
            onEQChange: { audioEngine.setAlertEQSettings($0) },
            onUserPresetSelected: { userPreset in
                var current = audioEngine.alertEQSettings
                current.bandGains = userPreset.settings.bandGains
                audioEngine.setAlertEQSettings(current)
            },
            onSavePreset: { name, settings in
                audioEngine.settingsManager.createUserPreset(name: name, settings: settings)
            },
            onDeleteUserPreset: { audioEngine.settingsManager.deleteUserPreset(id: $0) },
            onRenameUserPreset: { audioEngine.settingsManager.updateUserPreset(id: $0, name: $1) },
            isEQExpanded: expandedRowID == alertID,
            onEQToggle: { toggleAlertEQ(alertID) }
        )
        .id(PopupKeyboardNavModel.RowID.app(persistenceID: alertID))
    }

    private func toggleAlertEQ(_ id: String) {
        guard !isEQAnimating else { return }
        isEQAnimating = true
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            expandedRowID = expandedRowID == id ? nil : id
        }
        Task {
            try? await Task.sleep(for: .seconds(0.4))
            isEQAnimating = false
        }
    }

    /// Row for an active app (currently producing audio)
    @ViewBuilder
    private func activeAppRow(app: AudioApp, displayableApp: DisplayableApp, userPresets: [UserEQPreset], scrollProxy: ScrollViewProxy) -> some View {
        // BetterTune: apps held direct (capturing input) were never routed; still list them.
        if let deviceUID = audioEngine.getDeviceUID(for: app)
            ?? (audioEngine.isAutoDirect(app) ? deviceVolumeMonitor.defaultDeviceUID : nil) {
            AppRowWithLevelPolling(
                app: app,
                volume: audioEngine.getVolume(for: app),
                isMuted: audioEngine.getMute(for: app),
                devices: audioEngine.appRouteChoices(devices: sortedDevices),
                deviceIconOverrides: audioEngine.settingsManager.deviceIconOverrides,
                selectedDeviceUID: audioEngine.groupRoute(for: app).flatMap { audioEngine.settingsManager.outputGroup(id: $0)?.priorityEntry } ?? deviceUID,
                selectedDeviceUIDs: audioEngine.getSelectedDeviceUIDs(for: app),
                isFollowingDefault: audioEngine.groupRoute(for: app) == nil && audioEngine.isFollowingDefault(for: app),
                defaultDeviceUID: deviceVolumeMonitor.defaultDeviceUID,
                routeHelp: audioEngine.routeHelp(for: app),
                deviceSelectionMode: audioEngine.getDeviceSelectionMode(for: app),
                boost: audioEngine.getBoost(for: app),
                onBoostChange: { boost in
                    audioEngine.setBoost(for: app, to: boost)
                },
                getAudioLevel: { audioEngine.getAudioLevel(for: app) },
                isPopupVisible: isPopupVisible,
                onVolumeChange: { volume in
                    audioEngine.setVolume(for: app, to: volume)
                },
                onMuteChange: { muted in
                    audioEngine.setMute(for: app, to: muted)
                },
                onDeviceSelected: { newDeviceUID in
                    if let groupID = OutputGroup.id(fromPriorityEntry: newDeviceUID) {
                        audioEngine.setGroupRoute(for: app, groupID: groupID)
                    } else {
                        audioEngine.setDevice(for: app, deviceUID: newDeviceUID)
                    }
                },
                onDevicesSelected: { uids in
                    audioEngine.setSelectedDeviceUIDs(for: app, to: uids)
                },
                onDeviceModeChange: { mode in
                    audioEngine.setDeviceSelectionMode(for: app, to: mode)
                },
                onSelectFollowDefault: {
                    audioEngine.setDevice(for: app, deviceUID: nil)
                },
                onAppActivate: {
                    activateApp(pid: app.id, bundleID: app.bundleID)
                },
                eqSettings: audioEngine.getEQSettings(for: app),
                userPresets: userPresets,
                onEQChange: { settings in
                    audioEngine.setEQSettings(settings, for: app)
                },
                onUserPresetSelected: { userPreset in
                    // Apply only bandGains — preserve app's current isEnabled state
                    var current = audioEngine.getEQSettings(for: app)
                    current.bandGains = userPreset.settings.bandGains
                    audioEngine.setEQSettings(current, for: app)
                },
                onSavePreset: { name, settings in
                    audioEngine.settingsManager.createUserPreset(name: name, settings: settings)
                },
                onDeleteUserPreset: { id in
                    audioEngine.settingsManager.deleteUserPreset(id: id)
                },
                onRenameUserPreset: { id, newName in
                    audioEngine.settingsManager.updateUserPreset(id: id, name: newName)
                },
                isEQExpanded: expandedRowID == displayableApp.id,
                onEQToggle: {
                    toggleEQ(for: displayableApp.id, scrollProxy: scrollProxy)
                },
                isFocused: hasKeyboardEngaged && selectedRow == .app(persistenceID: displayableApp.id),
                statusNote: AppStatusNote.resolve(for: app, engine: audioEngine, locale: locale),
                sendToGroups: audioEngine.offersSendToGroupsOverride(app)
                    ? SendToGroupsOption(
                        isOn: audioEngine.sendsToGroupsWhileInput(app),
                        onChange: { audioEngine.setSendsToGroupsWhileInput($0, for: app) })
                    : nil
            )
            .id(PopupKeyboardNavModel.RowID.app(persistenceID: displayableApp.id))
        }
    }

    /// Row for a pinned inactive app (not currently producing audio)
    @ViewBuilder
    private func inactiveAppRow(info: PinnedAppInfo, displayableApp: DisplayableApp, userPresets: [UserEQPreset], scrollProxy: ScrollViewProxy) -> some View {
        let identifier = info.persistenceIdentifier
        InactiveAppRow(
            appInfo: info,
            icon: displayableApp.icon,
            volume: audioEngine.getVolumeForInactive(identifier: identifier),
            devices: sortedDevices,
            deviceIconOverrides: audioEngine.settingsManager.deviceIconOverrides,
            selectedDeviceUID: audioEngine.getDeviceRoutingForInactive(identifier: identifier),
            selectedDeviceUIDs: audioEngine.getSelectedDeviceUIDsForInactive(identifier: identifier),
            isFollowingDefault: audioEngine.isFollowingDefaultForInactive(identifier: identifier),
            defaultDeviceUID: deviceVolumeMonitor.defaultDeviceUID,
            deviceSelectionMode: audioEngine.getDeviceSelectionModeForInactive(identifier: identifier),
            isMuted: audioEngine.getMuteForInactive(identifier: identifier),
            boost: audioEngine.getBoostForInactive(identifier: identifier),
            onBoostChange: { boost in
                audioEngine.setBoostForInactive(identifier: identifier, to: boost)
            },
            onVolumeChange: { volume in
                audioEngine.setVolumeForInactive(identifier: identifier, to: volume)
            },
            onMuteChange: { muted in
                audioEngine.setMuteForInactive(identifier: identifier, to: muted)
            },
            onDeviceSelected: { newDeviceUID in
                audioEngine.setDeviceRoutingForInactive(identifier: identifier, deviceUID: newDeviceUID)
            },
            onDevicesSelected: { uids in
                audioEngine.setSelectedDeviceUIDsForInactive(identifier: identifier, to: uids)
            },
            onDeviceModeChange: { mode in
                audioEngine.setDeviceSelectionModeForInactive(identifier: identifier, to: mode)
            },
            onSelectFollowDefault: {
                audioEngine.setDeviceRoutingForInactive(identifier: identifier, deviceUID: nil)
            },
            eqSettings: audioEngine.getEQSettingsForInactive(identifier: identifier),
            userPresets: userPresets,
            onEQChange: { settings in
                audioEngine.setEQSettingsForInactive(settings, identifier: identifier)
            },
            onUserPresetSelected: { userPreset in
                // Apply only bandGains — preserve app's current isEnabled state
                var current = audioEngine.getEQSettingsForInactive(identifier: identifier)
                current.bandGains = userPreset.settings.bandGains
                audioEngine.setEQSettingsForInactive(current, identifier: identifier)
            },
            onSavePreset: { name, settings in
                audioEngine.settingsManager.createUserPreset(name: name, settings: settings)
            },
            onDeleteUserPreset: { id in
                audioEngine.settingsManager.deleteUserPreset(id: id)
            },
            onRenameUserPreset: { id, newName in
                audioEngine.settingsManager.updateUserPreset(id: id, name: newName)
            },
            isEQExpanded: expandedRowID == displayableApp.id,
            onEQToggle: {
                toggleEQ(for: displayableApp.id, scrollProxy: scrollProxy)
            },
            isFocused: hasKeyboardEngaged && selectedRow == .app(persistenceID: displayableApp.id)
        )
        .id(PopupKeyboardNavModel.RowID.app(persistenceID: displayableApp.id))
    }

    /// Toggle EQ panel for an app (shared between active and inactive rows)
    private func toggleEQ(for appID: String, scrollProxy: ScrollViewProxy) {
        guard !isEQAnimating else { return }
        isEQAnimating = true

        let isExpanding = expandedRowID != appID
        withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
            if expandedRowID == appID {
                expandedRowID = nil
            } else {
                expandedRowID = appID
            }
            if isExpanding {
                scrollProxy.scrollTo(PopupKeyboardNavModel.RowID.app(persistenceID: appID), anchor: .top)
            }
        }

        Task {
            try? await Task.sleep(for: .seconds(0.4))
            isEQAnimating = false
        }
    }

    // MARK: - Device Priority Edit

    private func toggleDevicePriorityEdit() {
        if isEditingDevicePriority {
            // Exiting edit mode: persist to the correct priority list and
            // collapse any expanded device detail (the inline body only lives
            // inside edit mode, so it must collapse when the mode does).
            persistEditableOrder()
            isEditingDevicePriority = false
            expandedDeviceUID = nil
            if wasEditingInputDevices {
                updateSortedInputDevices()
            } else {
                updateSortedDevices()
            }
        } else {
            // Entering edit mode: use the full (unfiltered) device list so hidden devices are also shown.
            wasEditingInputDevices = showingInputDevices
            editableDeviceOrder = showingInputDevices
                ? audioEngine.prioritySortedInputDevices
                : audioEngine.prioritySortedOutputEntries
            isEditingDevicePriority = true
        }
    }

    /// Persists the editable order to the correct priority list, preserving disconnected device positions.
    private func persistEditableOrder() {
        let connectedOrder = editableDeviceOrder.map(\.uid)
        if wasEditingInputDevices {
            audioEngine.settingsManager.mergeInputDevicePriorityOrder(
                oldPriority: audioEngine.settingsManager.inputDevicePriorityOrder,
                connectedOrder: connectedOrder
            )
        } else {
            audioEngine.settingsManager.mergeDevicePriorityOrder(
                oldPriority: audioEngine.settingsManager.devicePriorityOrder,
                connectedOrder: connectedOrder
            )
        }
    }

    /// Exits edit mode, saving the current order. Called on edge cases like device changes.
    private func exitEditModeSaving() {
        guard isEditingDevicePriority else { return }
        persistEditableOrder()
        isEditingDevicePriority = false
        expandedDeviceUID = nil
        // Hides and reorders made in edit mode are saved already; rebuild the cached lists.
        updateSortedDevices()
        updateSortedInputDevices()
        syncNavOrder()
    }

    /// Merges device list changes into `editableDeviceOrder` while preserving the user's reordering.
    /// Existing devices are refreshed (CoreAudio may reassign AudioDeviceIDs), removed devices are
    /// dropped, and reconnecting devices are inserted at their saved priority position.
    private func mergeDeviceChanges(from latest: [AudioDevice]) {
        let latestByUID = Dictionary(latest.map { ($0.uid, $0) }, uniquingKeysWith: { _, new in new })
        let priorityOrder = wasEditingInputDevices
            ? audioEngine.settingsManager.inputDevicePriorityOrder
            : audioEngine.settingsManager.devicePriorityOrder

        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            // Remove devices that disappeared
            editableDeviceOrder.removeAll { latestByUID[$0.uid] == nil }

            // Refresh existing devices in case AudioDeviceID changed
            for i in editableDeviceOrder.indices {
                if let updated = latestByUID[editableDeviceOrder[i].uid] {
                    editableDeviceOrder[i] = updated
                }
            }

            // Insert reconnecting devices at their saved priority position
            let existingUIDs = Set(editableDeviceOrder.map(\.uid))
            let newDevices = latest.filter { !existingUIDs.contains($0.uid) }
            for device in newDevices {
                let index = Self.priorityInsertionIndex(
                    for: device.uid,
                    in: editableDeviceOrder.map(\.uid),
                    priorityOrder: priorityOrder
                )
                editableDeviceOrder.insert(device, at: index)
            }
        }
    }

    /// Finds the best insertion index for a reconnecting device based on saved priority order.
    ///
    /// Walks `priorityOrder` to find the UIDs that come before and after `uid`, then
    /// places the device between them in `currentOrder`. Falls back to appending at the end
    /// if the device isn't in the priority list or no neighbors are present.
    ///
    /// - Parameters:
    ///   - uid: The device UID to insert.
    ///   - currentOrder: The current list of device UIDs.
    ///   - priorityOrder: The saved full priority list.
    /// - Returns: The index at which to insert the device.
    static func priorityInsertionIndex(for uid: String, in currentOrder: [String], priorityOrder: [String]) -> Int {
        guard let priorityIndex = priorityOrder.firstIndex(of: uid) else {
            // Brand new device not in priority list — append at end
            return currentOrder.count
        }

        // Find the closest priority neighbor that exists in currentOrder and comes AFTER uid in priority.
        // Insert before that neighbor so uid takes its correct position.
        for i in (priorityIndex + 1)..<priorityOrder.count {
            let successor = priorityOrder[i]
            if let currentIndex = currentOrder.firstIndex(of: successor) {
                return currentIndex
            }
        }

        // No successor found — insert at end
        return currentOrder.count
    }

    // MARK: - Helpers

    /// Recomputes sorted output devices, filtering hidden ones.
    /// The current default output device is always kept visible even if hidden.
    /// Falls back to the unfiltered list if the filter produces an empty
    /// result — `defaultDeviceUID` can be briefly nil during device switchover
    /// and we don't want the main view to show zero rows in that window.
    private func updateSortedDevices() {
        let all = audioEngine.prioritySortedOutputDevices
        let defaultUID = deviceVolumeMonitor.defaultDeviceUID
        sortedDevices = HiddenList.normalModeDevices(all: all, defaultUID: defaultUID) {
            audioEngine.settingsManager.isOutputDeviceHidden($0)
        }
    }

    /// Recomputes sorted input devices, filtering hidden ones.
    /// The current default input device is always kept visible even if hidden.
    /// Empty-filter fallback mirrors `updateSortedDevices`.
    private func updateSortedInputDevices() {
        let all = audioEngine.prioritySortedInputDevices
        let defaultUID = deviceVolumeMonitor.defaultInputDeviceUID
        sortedInputDevices = HiddenList.normalModeDevices(all: all, defaultUID: defaultUID) {
            audioEngine.settingsManager.isInputDeviceHidden($0)
        }
    }

    /// Opens a file panel to import a ParametricEQ.txt for a device
    private func importAutoEQFile(for deviceUID: String) {
        // Dismiss the main popup so the file picker isn't obscured
        NSApp.keyWindow?.resignKey()

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = l10n("Select an AutoEQ ParametricEQ.txt file", locale)
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            let name = url.deletingPathExtension().lastPathComponent
            Task { @MainActor in
                let result = audioEngine.autoEQProfileManager.importProfileDetailed(from: url, name: name)
                switch result {
                case .success(let imported):
                    audioEngine.setAutoEQProfile(for: deviceUID, profileID: imported.profile.id)
                    autoEQImportError = imported.warning
                case .failure(let failure):
                    autoEQImportError = failure.message
                }
                importErrorClearTask?.cancel()
                if autoEQImportError != nil {
                    importErrorClearTask = Task {
                        try? await Task.sleep(for: .seconds(6))
                        guard !Task.isCancelled else { return }
                        withAnimation { autoEQImportError = nil }
                    }
                }
            }
        }
    }

    // MARK: - Keyboard Navigation

    private func syncNavOrder() {
        // EQ and Metronome tabs have no navigable rows.
        let onDeviceTab = selectedTab.isDeviceTab
        let activeDevices = !onDeviceTab ? [] : (showingInputDevices ? sortedInputDevices : sortedDevices)
        let navigableGroupIDs: [UUID] = (showingInputDevices || !onDeviceTab) ? [] : outputListRows.compactMap {
            if case .group(let group) = $0 { return group.id }
            return nil
        }
        navModel.syncOrder(
            groupIDs: navigableGroupIDs,
            priorityOrder: showingInputDevices ? [] : audioEngine.settingsManager.devicePriorityOrder,
            activeDevices: activeDevices,
            appPersistenceIDs: onDeviceTab ? audioEngine.visibleDisplayableApps.map(\.id) : [],
            isEditingPriority: isEditingDevicePriority
        )
    }

    private func currentDefaultDeviceUID() -> String? {
        showingInputDevices
            ? deviceVolumeMonitor.defaultInputDeviceUID
            : deviceVolumeMonitor.defaultDeviceUID
    }

    private func handleKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        // `.onKeyPress` also fires for focused descendants; yield while a TextField is editing so its Return commits via onSubmit instead of activating a row.
        if NSApp.keyWindow?.firstResponder is NSTextView { return .ignored }
        // Keyboard entry mode: the popup owns every key so the anchor keeps first responder.
        if textEntry.buffer != nil {
            return handleKeyboardEditKey(keyPress)
        }
        let mods = keyPress.modifiers
        // EQ and Metronome tabs have no rows: only Tab (cycling) is handled here.
        if !selectedTab.isDeviceTab {
            guard keyPress.key == .tab else { return .ignored }
            cycleTab(reverse: mods.contains(.shift))
            return .handled
        }
        let isM = keyPress.key == KeyEquivalent("m")
        let editSeed = digitSeed(for: keyPress)
        let isRecognized: Bool = {
            switch keyPress.key {
            case .upArrow, .downArrow, .leftArrow, .rightArrow, .return, .space, .tab:
                return true
            default:
                return isM || editSeed != nil
            }
        }()
        // Wake gate: compute target locally so first-press actions never read a
        // stale selection. ↑/↓ wake without moving; action keys wake and act on
        // the default in the same press.
        let target: PopupKeyboardNavModel.RowID?
        let wokeUp: Bool
        if !hasKeyboardEngaged && isRecognized {
            hasKeyboardEngaged = true
            target = navModel.defaultFocus(defaultOutputUID: currentDefaultDeviceUID(), engagedGroupID: showingInputDevices ? nil : audioEngine.activeOutputGroup?.id)
            selectedRow = target
            wokeUp = true
        } else {
            target = selectedRow
            wokeUp = false
        }
        switch keyPress.key {
        case .upArrow:
            if wokeUp { return target == nil ? .ignored : .handled }
            if let next = navModel.previous(before: target) {
                selectedRow = next
                return .handled
            }
            return .ignored
        case .downArrow:
            if wokeUp { return target == nil ? .ignored : .handled }
            if let next = navModel.next(after: target) {
                selectedRow = next
                return .handled
            }
            return .ignored
        case .leftArrow:
            return adjustVolume(at: target, direction: -1, shift: mods.contains(.shift))
        case .rightArrow:
            return adjustVolume(at: target, direction: +1, shift: mods.contains(.shift))
        case .return, .space:
            return activate(target)
        case .tab:
            switch target {
            case .device, .group: break
            default: return .ignored
            }
            cycleTab(reverse: mods.contains(.shift))
            return .handled
        default:
            if let editSeed, keyPress.phase == .down, let target, !isGroupRow(target) {
                textEntry.buffer = editSeed
                return .handled
            }
            return isM ? toggleMute(for: target) : .ignored
        }
    }

    /// Consumes every key while entry is active so editing keystrokes never leak to navigation.
    private func handleKeyboardEditKey(_ keyPress: KeyPress) -> KeyPress.Result {
        // The Mac ⌫ key arrives as DEL (U+007F), which `KeyEquivalent.delete` doesn't match.
        if keyPress.characters == "\u{7f}" || keyPress.key == .delete {
            let next = String((textEntry.buffer ?? "").dropLast())
            textEntry.buffer = next.isEmpty ? nil : next
            return .handled
        }
        switch keyPress.key {
        case .return:
            textEntry.commitNonce += 1
            return .handled
        case .escape:
            textEntry.buffer = nil
            return .handled
        default:
            if let digit = digitSeed(for: keyPress), keyPress.phase == .down {
                let current = textEntry.buffer ?? ""
                if current.count < 4 {
                    textEntry.buffer = current + digit
                }
            }
            return .handled
        }
    }

    /// The bare digit `0`–`9` for this key press, or nil (modifier combos excluded).
    private func digitSeed(for keyPress: KeyPress) -> String? {
        guard keyPress.modifiers.intersection([.command, .control, .option]).isEmpty,
              keyPress.characters.count == 1,
              let ch = keyPress.characters.first,
              ("0"..."9").contains(ch)
        else { return nil }
        return String(ch)
    }

    private func adjustVolume(at target: PopupKeyboardNavModel.RowID?, direction: Int, shift: Bool) -> KeyPress.Result {
        guard let target else { return .ignored }
        let baseStep = audioEngine.settingsManager.appSettings.volumeHotkeyStep.sliderDelta
        let step = shift ? baseStep * 2.0 : baseStep
        let delta = step * Double(direction)
        switch target {
        case .group(let id):
            // Only the engaged group's master volume is live.
            guard audioEngine.activeOutputGroup?.id == id else { return .handled }
            // The row shows the members' hardware volume, so the keys move that, not the
            // software master (which stays at 100 % while a group is on).
            audioEngine.stepGroupVolume(direction: direction, delta: delta)
            return .handled
        case .app(let persistenceID):
            if let app = audioEngine.apps.first(where: { $0.persistenceIdentifier == persistenceID }) {
                applyAppVolumeStep(
                    currentGain: audioEngine.currentVolume(for: app),
                    currentMute: audioEngine.isMuted(for: app),
                    direction: direction,
                    delta: delta,
                    setGain: { audioEngine.setVolume(for: app, to: $0) },
                    setMute: { audioEngine.setMute(for: app, to: $0) }
                )
                return .handled
            }
            applyAppVolumeStep(
                currentGain: audioEngine.getVolumeForInactive(identifier: persistenceID),
                currentMute: audioEngine.getMuteForInactive(identifier: persistenceID),
                direction: direction,
                delta: delta,
                setGain: { audioEngine.setVolumeForInactive(identifier: persistenceID, to: $0) },
                setMute: { audioEngine.setMuteForInactive(identifier: persistenceID, to: $0) }
            )
            return .handled
        case .device(let uid):
            if showingInputDevices {
                guard let device = sortedInputDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                let current = Double(deviceVolumeMonitor.inputVolumes[device.id] ?? 1.0)
                let next = Float(max(0.0, min(1.0, current + delta)))
                deviceVolumeMonitor.setInputVolume(for: device.id, to: next)
            } else {
                guard let device = sortedDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                let current = deviceVolumeMonitor.volumes[device.id] ?? 1.0
                let next = VolumeMapping.stepSystemGain(
                    current, delta: delta, tier: audioEngine.outputVolumeBackend(for: device.id)
                )
                deviceVolumeMonitor.setVolume(for: device.id, to: next)
            }
            return .handled
        }
    }

    /// Mirrors `ShortcutsRegistry.adjustTargetVolume`'s mute-edge semantics for
    /// both active and pinned-inactive app rows.
    private func applyAppVolumeStep(
        currentGain: Float,
        currentMute: Bool,
        direction: Int,
        delta: Double,
        setGain: (Float) -> Void,
        setMute: (Bool) -> Void
    ) {
        let step = VolumeMapping.stepAppGain(
            currentGain: currentGain, currentMute: currentMute, direction: direction, delta: delta
        )
        if let mute = step.mute { setMute(mute) }
        setGain(step.gain)
    }

    private func toggleMute(for target: PopupKeyboardNavModel.RowID?) -> KeyPress.Result {
        guard let target else { return .ignored }
        switch target {
        case .group(let id):
            guard audioEngine.activeOutputGroup?.id == id else { return .handled }
            audioEngine.toggleGroupMute()
            return .handled
        case .app(let persistenceID):
            if let app = audioEngine.apps.first(where: { $0.persistenceIdentifier == persistenceID }) {
                audioEngine.toggleMute(for: app)
                return .handled
            }
            let current = audioEngine.getMuteForInactive(identifier: persistenceID)
            audioEngine.setMuteForInactive(identifier: persistenceID, to: !current)
            return .handled
        case .device(let uid):
            if showingInputDevices {
                guard let device = sortedInputDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                let current = deviceVolumeMonitor.inputMuteStates[device.id] ?? false
                deviceVolumeMonitor.setInputMute(for: device.id, to: !current)
            } else {
                guard let device = sortedDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                let current = deviceVolumeMonitor.muteStates[device.id] ?? false
                deviceVolumeMonitor.setMute(for: device.id, to: !current)
            }
            return .handled
        }
    }

    private func activate(_ target: PopupKeyboardNavModel.RowID?) -> KeyPress.Result {
        guard let target else { return .ignored }
        switch target {
        case .group(let id):
            audioEngine.selectOutputGroup(id)
            NSApp.keyWindow?.resignKey()
            return .handled
        case .device(let uid):
            if showingInputDevices {
                guard let device = sortedInputDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                audioEngine.setLockedInputDevice(device)
            } else {
                guard let device = sortedDevices.first(where: { $0.uid == uid }) else {
                    return .ignored
                }
                audioEngine.setDefaultOutputDevice(device.id)
            }
            NSApp.keyWindow?.resignKey()
            return .handled
        case .app(let persistenceID):
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                expandedRowID = (expandedRowID == persistenceID) ? nil : persistenceID
            }
            return .handled
        }
    }

    private func isGroupRow(_ id: PopupKeyboardNavModel.RowID) -> Bool {
        if case .group = id { return true }
        return false
    }

    /// Tab / Shift-Tab: Output → Input → EQ → Metronome and back.
    private func cycleTab(reverse: Bool) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.75)) {
            selectedTab = selectedTab.next(reverse: reverse)
        }
    }

    /// Activates an app, bringing it to foreground and restoring minimized windows
    private func activateApp(pid: pid_t, bundleID: String?) {
        // Step 1: Always activate via NSRunningApplication (reliable for non-minimized)
        let runningApp = NSWorkspace.shared.runningApplications.first { $0.processIdentifier == pid }
        runningApp?.activate()

        // Step 2: Try to restore minimized windows via AppleScript
        if let bundleID = bundleID {
            // reopen + activate restores minimized windows for most apps
            let script = NSAppleScript(source: """
                tell application id "\(bundleID)"
                    reopen
                    activate
                end tell
                """)
            script?.executeAndReturnError(nil)
        }
    }
}

// MARK: - Previews

#Preview("Menu Bar Popup") {
    // Note: This preview requires mock AudioEngine and DeviceVolumeMonitor
    // For now, just show the structure
    PreviewContainer {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            SectionHeader(title: "Output Devices")
                .padding(.bottom, DesignTokens.Spacing.xs)

            ForEach(MockData.sampleDevices.prefix(2)) { device in
                DeviceRow(
                    device: device,
                    isDefault: device == MockData.sampleDevices[0],
                    volume: 0.75,
                    isMuted: false,
                    onSetDefault: {},
                    onVolumeChange: { _ in },
                    onMuteToggle: {}
                )
            }

            Divider()
                .padding(.vertical, DesignTokens.Spacing.xs)

            SectionHeader(title: "Apps")
                .padding(.bottom, DesignTokens.Spacing.xs)

            ForEach(MockData.sampleApps.prefix(3)) { app in
                AppRow(
                    app: app,
                    volume: Float.random(in: 0.5...1.5),
                    audioLevel: Float.random(in: 0...0.7),
                    devices: MockData.sampleDevices,
                    selectedDeviceUID: MockData.sampleDevices[0].uid,
                    isMuted: false,
                    onVolumeChange: { _ in },
                    onMuteChange: { _ in },
                    onDeviceSelected: { _ in }
                )
            }

            Divider()
                .padding(.vertical, DesignTokens.Spacing.xs)

            Button {} label: {
                HStack(spacing: 6) {
                    Text("Quit")
                    Text("⌘Q")
                        .foregroundStyle(DesignTokens.Colors.textTertiary)
                }
            }
            .buttonStyle(.plain)
            .foregroundStyle(DesignTokens.Colors.textTertiary)
            .font(DesignTokens.Typography.caption)
        }
    }
}

// MARK: - App drop zone

private extension View {
    /// Edit-mode zone an app can be dragged into: reports its global frame and, while an app
    /// hovers it, shows a soft accent fill. The fill sits behind the content (outset by a few
    /// points) so the rows keep the popup's column grid.
    func appDropZone(_ section: AppSection, target: AppSection?, enabled: Bool,
                     frames: Binding<[AppSection: CGRect]>) -> some View {
        let lit = enabled && target == section
        return self
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                    .fill(DesignTokens.Colors.accentPrimary.opacity(lit ? 0.10 : 0))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                            .strokeBorder(DesignTokens.Colors.accentPrimary.opacity(lit ? 0.7 : 0), lineWidth: 1.5)
                    )
                    .padding(-DesignTokens.Spacing.xs)
            )
            .animation(DesignTokens.Animation.quick, value: lit)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
                frames.wrappedValue[section] = frame
            }
    }
}
