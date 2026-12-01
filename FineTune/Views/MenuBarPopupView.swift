// FineTune/Views/MenuBarPopupView.swift
import AudioToolbox
import SwiftUI
import UniformTypeIdentifiers

struct MenuBarPopupView: View {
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
    @State private var groupEditorTarget: GroupEditorTarget?

    /// Tracks which tab was active when edit mode started (for correct save on exit)
    @State private var wasEditingInputDevices = false

    /// Editable copy of device order for drag-and-drop reordering
    @State private var editableDeviceOrder: [AudioDevice] = []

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
    /// The popup window and its content size, outside SwiftUI state so updating them
    /// does not re-render the popup.
    @State private var popupWindowBox = PopupWindowBox()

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
                    Text("Drag or type a number to set priority")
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
            GeometryReader { geometry in
                Color.clear.onChange(of: geometry.size, initial: true) { _, size in
                    popupWindowBox.contentSize = size
                    if let window = popupWindowBox.window, window.isVisible {
                        Self.snapPopup(window, toContentSize: size)
                    }
                }
            }
        )
        .background(
            WindowAppearanceBridge(appearance: audioEngine.settingsManager.appSettings.appearance.nsAppearance)
                .frame(width: 0, height: 0)
        )
        .darkGlassBackground()
        .preferredColorScheme(audioEngine.settingsManager.appSettings.appearance.swiftUIColorScheme)
        .environment(\.appearancePreference, audioEngine.settingsManager.appSettings.appearance)
        .environment(\.effectsUI, EffectsUIModel.shared(for: audioEngine.settingsManager))
        .onAppear {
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
            syncNavOrder()
        }
        .onChange(of: audioEngine.outputGroups) { _, _ in
            if isEditingDevicePriority && !wasEditingInputDevices {
                mergeDeviceChanges(from: audioEngine.prioritySortedOutputEntries)
            }
            syncNavOrder()
        }
        .onChange(of: isEditingDevicePriority) { _, editing in
            if !editing { groupEditorTarget = nil }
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
            popupWindowBox.window = window
            Self.snapPopup(window, toContentSize: popupWindowBox.contentSize)
            isPopupVisible = true
            popupVisibility.isVisible = true
            audioEngine.bluetoothDeviceMonitor.refresh()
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
        // The hidden Escape keyboardShortcut button can win over `.onKeyPress`, so an
        // in-progress keyboard entry is cancelled here too.
        if textEntry.buffer != nil {
            textEntry.buffer = nil
            return
        }
        if groupEditorTarget != nil {
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                groupEditorTarget = nil
            }
        } else if expandedDeviceUID != nil {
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

    private func openSettingsWindow(groupID: UUID? = nil) {
        // BetterTune: group rows deep-link into Settings → Output Groups.
        if groupID != nil {
            SettingsNavigator.shared.showOutputGroups(groupID: groupID)
        }
        exitEditModeSaving()
        NSApp.keyWindow?.resignKey()
        NSApp.activate(ignoringOtherApps: true)
        openSettings()
    }

    // MARK: - Main Content

    @ViewBuilder
    private func mainContent(scrollProxy: ScrollViewProxy) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            // Top section swaps per tab; Apps and Direct below stay on every tab.
            switch selectedTab {
            case .eq: MasterEQPanel(audioEngine: audioEngine)
            case .metronome: MetronomeTabView(audioEngine: audioEngine)
            case .output, .input: devicesSection
            }

            // Apps section (active + pinned inactive in edit mode too); hideable outside edit mode
            if isEditingDevicePriority || audioEngine.settingsManager.isAppsSectionVisible {
                Divider()
                    .padding(.vertical, DesignTokens.Spacing.xs)

                appsSection(scrollProxy: scrollProxy)
                    .appDropTarget(.apps, active: $appDropTarget, enabled: isEditingDevicePriority, handler: handleAppDrop)
                    .opacity(isEditingDevicePriority && !audioEngine.settingsManager.isAppsSectionVisible ? 0.5 : 1)
            }

            // Direct apps (never tapped)
            if isEditingDevicePriority
                || (audioEngine.settingsManager.isDirectSectionVisible && !audioEngine.settingsManager.getIgnoredAppInfo().isEmpty) {
                Divider()
                    .padding(.vertical, DesignTokens.Spacing.xs)

                directSection
                    .appDropTarget(.direct, active: $appDropTarget, enabled: isEditingDevicePriority, handler: handleAppDrop)
            }

            Divider()
                .padding(.vertical, DesignTokens.Spacing.xs)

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
            return "No Output"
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
            return "No Input"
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
        devicesContent
    }

    private var devicesContent: some View {
        VStack(spacing: 0) {
            if isEditingDevicePriority {
                // Edit mode: drag-and-drop reordering (works for both output and input)
                let defaultDeviceID = showingInputDevices
                    ? deviceVolumeMonitor.defaultInputDeviceID
                    : deviceVolumeMonitor.defaultDeviceID
                ForEach(Array(editableDeviceOrder.enumerated()), id: \.element.uid) { index, device in
                    if let group = editableGroup(for: device) {
                        editableGroupRow(group: group, device: device, index: index)
                    } else {
                        editableDeviceRow(device: device, index: index, defaultDeviceID: defaultDeviceID)
                    }
                }

                // Paired Bluetooth devices (output tab only)
                if !showingInputDevices {
                    NewGroupRow(audioEngine: audioEngine, editorTarget: $groupEditorTarget)

                    UnavailableGroupsSection(audioEngine: audioEngine, editorTarget: $groupEditorTarget)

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
                            SectionHeader(title: "Paired")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, DesignTokens.Spacing.xs)

                            ForEach(filteredPaired) { device in
                                PairedDeviceRow(
                                    device: device,
                                    isConnecting: audioEngine.bluetoothDeviceMonitor.connectingIDs.contains(device.id),
                                    errorMessage: audioEngine.bluetoothDeviceMonitor.connectionErrors[device.id],
                                    onConnect: {
                                        audioEngine.bluetoothDeviceMonitor.connect(device: device)
                                    }
                                )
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
                        onAutoEQImport: { importAutoEQFile(for: $0) }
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
                        isGroupMember: isGroupEngaged && (audioEngine.activeOutputGroup?.memberUIDs.contains(device.uid) ?? false)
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
        let groups = audioEngine.listedOutputGroups.filter {
            !settings.isOutputGroupHidden($0.id) || settings.activeOutputGroupID == $0.id
        }
        return OutputListRow.merge(devices: sortedDevices, groups: groups, priorityOrder: settings.devicePriorityOrder)
    }

    private func editableGroup(for device: AudioDevice) -> OutputGroup? {
        guard !showingInputDevices, let id = OutputGroup.id(fromPriorityEntry: device.uid) else { return nil }
        return audioEngine.outputGroups.first { $0.id == id }
    }

    /// Group row of the priority-edit list: same row and reorder behavior as a device.
    @ViewBuilder
    private func editableGroupRow(group: OutputGroup, device: AudioDevice, index: Int) -> some View {
        OutputGroupEditEntry(
            audioEngine: audioEngine,
            group: group,
            index: index,
            count: editableDeviceOrder.count,
            editorTarget: $groupEditorTarget,
            onReorder: { newIndex in
                guard let fromIndex = editableDeviceOrder.firstIndex(where: { $0.uid == device.uid }) else { return }
                guard newIndex != fromIndex, newIndex >= 0, newIndex < editableDeviceOrder.count else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    editableDeviceOrder.move(
                        fromOffsets: IndexSet(integer: fromIndex),
                        toOffset: newIndex > fromIndex ? newIndex + 1 : newIndex
                    )
                }
            }
        )
        .draggable(device.uid) {
            Text(device.name)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { droppedUIDs, _ in
            guard let droppedUID = droppedUIDs.first,
                  let fromIndex = editableDeviceOrder.firstIndex(where: { $0.uid == droppedUID }),
                  let toIndex = editableDeviceOrder.firstIndex(where: { $0.uid == device.uid }),
                  fromIndex != toIndex else { return false }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                editableDeviceOrder.move(fromOffsets: IndexSet(integer: fromIndex), toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex)
            }
            return true
        }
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
        index: Int,
        defaultDeviceID: AudioDeviceID
    ) -> some View {
        let isDeviceHidden = showingInputDevices
            ? audioEngine.settingsManager.isInputDeviceHidden(device.uid)
            : audioEngine.settingsManager.isOutputDeviceHidden(device.uid)

        DeviceEditRow(
            device: device,
            iconOverrideSymbol: audioEngine.settingsManager.getDeviceIconOverride(for: device.uid),
            priorityIndex: index,
            isDefault: device.id == defaultDeviceID && (showingInputDevices || !audioEngine.isOutputGroupEngaged),
            isInputDevice: showingInputDevices,
            deviceCount: editableDeviceOrder.count,
            isExpanded: expandedDeviceUID == device.uid,
            isHidden: isDeviceHidden,
            onReorder: { newIndex in
                guard let fromIndex = editableDeviceOrder.firstIndex(where: { $0.uid == device.uid }) else { return }
                guard newIndex != fromIndex, newIndex >= 0, newIndex < editableDeviceOrder.count else { return }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                    editableDeviceOrder.move(
                        fromOffsets: IndexSet(integer: fromIndex),
                        toOffset: newIndex > fromIndex ? newIndex + 1 : newIndex
                    )
                }
            },
            onToggleExpand: {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                    expandedDeviceUID = (expandedDeviceUID == device.uid) ? nil : device.uid
                }
            },
            onToggleHidden: {
                if showingInputDevices {
                    audioEngine.settingsManager.toggleInputDeviceHidden(uid: device.uid)
                } else {
                    audioEngine.settingsManager.toggleOutputDeviceHidden(uid: device.uid)
                }
            },
            onIconSelect: { symbol in
                audioEngine.settingsManager.setDeviceIconOverride(for: device.uid, to: symbol)
            },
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
        .draggable(device.uid) {
            Text(device.name)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 6))
        }
        .dropDestination(for: String.self) { droppedUIDs, _ in
            guard let droppedUID = droppedUIDs.first,
                  let fromIndex = editableDeviceOrder.firstIndex(where: { $0.uid == droppedUID }),
                  let toIndex = editableDeviceOrder.firstIndex(where: { $0.uid == device.uid }),
                  fromIndex != toIndex else { return false }
            withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                editableDeviceOrder.move(fromOffsets: IndexSet(integer: fromIndex), toOffset: toIndex > fromIndex ? toIndex + 1 : toIndex)
            }
            return true
        }
    }

    @ViewBuilder
    private func appsSection(scrollProxy: ScrollViewProxy) -> some View {
        let isShown = audioEngine.settingsManager.isAppsSectionVisible
        HStack {
            SectionHeader(title: "Sounds")
            Spacer()
            if isEditingDevicePriority {
                SectionVisibilityButton(isVisible: isShown, sectionName: "Sounds") {
                    audioEngine.settingsManager.setAppsSectionVisible(!isShown)
                }
                .padding(.trailing, DesignTokens.Spacing.sm)
            }
        }
        .padding(.bottom, DesignTokens.Spacing.xs)

        if permission.status != .authorized {
            PermissionBannerView(permission: permission)
        } else if isEditingDevicePriority {
            appEditModeContent
        } else if audioEngine.displayableApps.isEmpty {
            // No empty-state notice: the alert row keeps the section from looking empty.
            alertRow
        } else {
            appsContent(scrollProxy: scrollProxy)
        }
    }

    /// Edit mode content for apps: simplified rows with eye toggle + hidden section at bottom.
    private let appEditColumns = [
        GridItem(.flexible(), spacing: DesignTokens.Spacing.xs),
        GridItem(.flexible(), spacing: DesignTokens.Spacing.xs)
    ]

    @ViewBuilder
    private var appEditModeContent: some View {
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.xs) {
            // Visible apps in 2-column grid
            LazyVGrid(columns: appEditColumns, spacing: DesignTokens.Spacing.xs) {
                ForEach(audioEngine.displayableApps) { displayableApp in
                    switch displayableApp {
                    case .active(let app):
                        AppEditRow(
                            icon: app.icon,
                            name: app.name,
                            isIgnored: false,
                            isPinned: audioEngine.isPinned(app),
                            persistenceID: app.persistenceIdentifier,
                            onMove: { audioEngine.ignoreApp(app) },
                            onTogglePin: {
                                if audioEngine.isPinned(app) {
                                    audioEngine.unpinApp(app.persistenceIdentifier)
                                } else {
                                    audioEngine.pinApp(app)
                                }
                            }
                        )
                    case .pinnedInactive(let info):
                        AppEditRow(
                            icon: displayableApp.icon,
                            name: info.displayName,
                            isIgnored: false,
                            isPinned: true,
                            persistenceID: info.persistenceIdentifier,
                            onMove: { moveToDirect(id: info.persistenceIdentifier) },
                            onTogglePin: {
                                audioEngine.unpinApp(info.persistenceIdentifier)
                            }
                        )
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// Direct apps: never tapped by BetterTune. Compact rows in the normal popup, removable
    /// rows in edit mode.
    @ViewBuilder
    private var directSection: some View {
        let ignoredApps = audioEngine.settingsManager.getIgnoredAppInfo()
            .sorted { $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending }
        let isShown = audioEngine.settingsManager.isDirectSectionVisible
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                SectionHeader(title: "Direct")
                    .help("Not processed by BetterTune — plays exactly as macOS sends it")
                Spacer()
                if isEditingDevicePriority {
                    SectionVisibilityButton(isVisible: isShown, sectionName: "Direct") {
                        audioEngine.settingsManager.setDirectSectionVisible(!isShown)
                    }
                    .padding(.trailing, DesignTokens.Spacing.sm)
                }
            }
            .padding(.bottom, DesignTokens.Spacing.xs)

            if ignoredApps.isEmpty {
                Text("No direct apps")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .padding(.horizontal, DesignTokens.Spacing.sm)
            }
            ForEach(ignoredApps, id: \.persistenceIdentifier) { info in
                if isEditingDevicePriority {
                    AppEditRow(
                        icon: DisplayableApp.loadIcon(bundleID: info.bundleID),
                        name: info.displayName,
                        isIgnored: true,
                        isPinned: false,
                        persistenceID: info.persistenceIdentifier,
                        onMove: { audioEngine.unignoreApp(info.persistenceIdentifier) },
                        onTogglePin: {}
                    )
                } else {
                    DirectAppRow(
                        icon: DisplayableApp.loadIcon(bundleID: info.bundleID),
                        name: info.displayName,
                        activity: directActivity(for: info)
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .opacity(isEditingDevicePriority && !isShown ? 0.5 : 1)
    }

    private func moveToDirect(id: String) {
        for displayable in audioEngine.displayableApps {
            switch displayable {
            case .active(let app) where app.persistenceIdentifier == id:
                audioEngine.ignoreApp(app)
                return
            case .pinnedInactive(let info) where info.persistenceIdentifier == id:
                let hiddenInfo = IgnoredAppInfo(
                    persistenceIdentifier: info.persistenceIdentifier,
                    displayName: info.displayName,
                    bundleID: info.bundleID
                )
                audioEngine.settingsManager.ignoreApp(id, info: hiddenInfo)
                return
            default:
                continue
            }
        }
    }

    private func handleAppDrop(_ payloads: [String], target: AppSection) -> Bool {
        let directIDs = Set(audioEngine.settingsManager.getIgnoredAppInfo().map(\.persistenceIdentifier))
        guard let payload = payloads.first,
              let action = AppSectionDrop.resolve(payload: payload, target: target, directIDs: directIDs) else { return false }
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            switch action {
            case .moveToDirect(let id): moveToDirect(id: id)
            case .moveToApps(let id): audioEngine.unignoreApp(id)
            }
        }
        return true
    }

    private func directActivity(for info: IgnoredAppInfo) -> String? {
        guard let app = audioEngine.apps.first(where: { $0.persistenceIdentifier == info.persistenceIdentifier }) else { return nil }
        return audioEngine.isAutoDirect(app) ? "Using input" : "Playing"
    }

    private func appsContent(scrollProxy: ScrollViewProxy) -> some View {
        let presets = audioEngine.settingsManager.getUserPresets()
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(audioEngine.displayableApps) { displayableApp in
                switch displayableApp {
                case .active(let app):
                    activeAppRow(app: app, displayableApp: displayableApp, userPresets: presets, scrollProxy: scrollProxy)

                case .pinnedInactive(let info):
                    inactiveAppRow(info: info, displayableApp: displayableApp, userPresets: presets, scrollProxy: scrollProxy)
                }
            }
            alertRow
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
                statusNote: AppStatusNote.resolve(for: app, engine: audioEngine)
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
        let filtered = all.filter { device in
            device.uid == defaultUID || !audioEngine.settingsManager.isOutputDeviceHidden(device.uid)
        }
        sortedDevices = filtered.isEmpty ? all : filtered
    }

    /// Recomputes sorted input devices, filtering hidden ones.
    /// The current default input device is always kept visible even if hidden.
    /// Empty-filter fallback mirrors `updateSortedDevices`.
    private func updateSortedInputDevices() {
        let all = audioEngine.prioritySortedInputDevices
        let defaultUID = deviceVolumeMonitor.defaultInputDeviceUID
        let filtered = all.filter { device in
            device.uid == defaultUID || !audioEngine.settingsManager.isInputDeviceHidden(device.uid)
        }
        sortedInputDevices = filtered.isEmpty ? all : filtered
    }

    /// Opens a file panel to import a ParametricEQ.txt for a device
    private func importAutoEQFile(for deviceUID: String) {
        // Dismiss the main popup so the file picker isn't obscured
        NSApp.keyWindow?.resignKey()

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [UTType.plainText]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "Select an AutoEQ ParametricEQ.txt file"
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
            priorityOrder: audioEngine.settingsManager.devicePriorityOrder,
            activeDevices: activeDevices,
            appPersistenceIDs: onDeviceTab ? audioEngine.displayableApps.map(\.id) : [],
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
            applyAppVolumeStep(
                currentGain: audioEngine.masterVolume,
                currentMute: audioEngine.isMasterMuted,
                direction: direction,
                delta: delta,
                setGain: { audioEngine.setMasterVolume($0) },
                setMute: { audioEngine.setMasterMuted($0) }
            )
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
                let current = Double(deviceVolumeMonitor.volumes[device.id] ?? 1.0)
                let next = Float(max(0.0, min(1.0, current + delta)))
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
        let currentSlider = VolumeMapping.gainToSlider(currentGain)
        let nextSlider = max(0.0, min(1.0, currentSlider + delta))
        let nextGain = VolumeMapping.sliderToGain(nextSlider)
        let willBeSilent = nextSlider <= 0.001
        if direction > 0 {
            if currentMute { setMute(false) }
        } else if currentMute && !willBeSilent {
            setMute(false)
        } else if !currentMute && willBeSilent {
            setMute(true)
        }
        setGain(nextGain)
    }

    private func toggleMute(for target: PopupKeyboardNavModel.RowID?) -> KeyPress.Result {
        guard let target else { return .ignored }
        switch target {
        case .group(let id):
            guard audioEngine.activeOutputGroup?.id == id else { return .handled }
            audioEngine.setMasterMuted(!audioEngine.isMasterMuted)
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

// MARK: - App drop target

private extension View {
    /// Edit-mode drop target for app rows with an accent outline while a drag hovers.
    func appDropTarget(
        _ section: AppSection,
        active: Binding<AppSection?>,
        enabled: Bool,
        handler: @escaping ([String], AppSection) -> Bool
    ) -> some View {
        self
            .padding(DesignTokens.Spacing.xs)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                    .fill(DesignTokens.Colors.accentPrimary.opacity(enabled && active.wrappedValue == section ? 0.10 : 0))
                    .overlay(
                        RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                            .strokeBorder(DesignTokens.Colors.accentPrimary.opacity(enabled && active.wrappedValue == section ? 0.7 : 0), lineWidth: 1.5)
                    )
            )
            .animation(DesignTokens.Animation.quick, value: active.wrappedValue)
            .dropDestination(for: String.self) { items, _ in
                active.wrappedValue = nil
                return enabled && handler(items, section)
            } isTargeted: { targeted in
                if targeted { active.wrappedValue = section } else if active.wrappedValue == section { active.wrappedValue = nil }
            }
    }
}

/// Holds the popup window and the last measured content size.
@MainActor
final class PopupWindowBox {
    weak var window: NSWindow?
    var contentSize: CGSize = .zero
}

extension MenuBarPopupView {
    /// FluidMenuBarExtra resizes its window to the content with an animated setFrame, and
    /// AppKit draws the content bottom-aligned while that runs, so a shrinking popup (leaving
    /// edit mode, the last app stopping) showed a blank band at the top. Set the new height
    /// at once, top edge fixed; FluidMenuBarExtra's own resize then finds nothing to change.
    @MainActor
    static func snapPopup(_ window: NSWindow, toContentSize size: CGSize) {
        guard size.width > 50, size.height > 50, size.height < 4000 else { return }
        let frame = window.frame
        guard abs(frame.width - size.width) < 0.5, abs(frame.height - size.height) > 0.5 else { return }
        var snapped = frame
        snapped.origin.y = frame.maxY - size.height
        snapped.size.height = size.height
        window.setFrame(snapped, display: true, animate: false)
    }
}
