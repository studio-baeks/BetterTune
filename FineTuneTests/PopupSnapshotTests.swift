// FineTuneTests/PopupSnapshotTests.swift
// Test-only snapshot harness for the popup rows. Skipped unless SNAPSHOT_DIR is set
// (pass it to xcodebuild as TEST_RUNNER_SNAPSHOT_DIR). Writes PNGs for light/dark,
// normal/edit mode and compact/wide widths.

import Testing
import Foundation
import AppKit
import SwiftUI
@testable import FineTune

@MainActor
final class SnapshotBox { var taps: [pid_t: RecordingProcessTapController] = [:] }

/// Stand-in for the popup footer, so the divider above it is measured too.
struct PopupFooterSample: View {
    var body: some View {
        Text("Footer").font(DesignTokens.Typography.caption)
            .frame(maxWidth: .infinity, minHeight: 24, alignment: .leading)
    }
}

@MainActor
struct SnapshotScene: View {
    /// SNAPSHOT_LIGHT_BACKDROP=fafafa paints light renders with that colour instead of the window
    /// grey, closer to the near-white popover material. Unset keeps the default.
    private static let lightBackdrop: Color = {
        guard let hex = ProcessInfo.processInfo.environment["SNAPSHOT_LIGHT_BACKDROP"],
              let v = UInt32(hex, radix: 16) else { return Color(nsColor: .windowBackgroundColor) }
        return Color(red: Double((v >> 16) & 0xFF) / 255, green: Double((v >> 8) & 0xFF) / 255, blue: Double(v & 0xFF) / 255)
    }()

    let engine: AudioEngine
    let group: OutputGroup
    let app: AudioApp
    let devices: [AudioDevice]
    let isEditing: Bool
    var tab: PopupTab?
    var grid = false
    var panel = false
    var devPanel = false
    var groupInfo = false
    var emptyDirect = false
    @Environment(\.colorScheme) private var scheme
    private static var snapshotLocale: Locale { PopupSnapshotTests.locale }
    @Namespace private var ns
    @State private var selection: PopupTab = .output

    private func vol(_ fraction: Double, muted: Bool = false) -> AnyView {
        AnyView(EditVolumeControls(fraction: fraction, isMuted: muted, onFraction: { _ in }, setMuted: { _ in }))
    }

    private func headerIcon(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 12))
            .symbolRenderingMode(.hierarchical)
            .foregroundStyle(DesignTokens.Colors.interactiveDefault)
            .frame(minWidth: DesignTokens.Dimensions.minTouchTarget, minHeight: DesignTokens.Dimensions.minTouchTarget)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if grid {
                ForEach(Array(devices.enumerated()), id: \.element.uid) { index, device in
                    DeviceRow(
                        device: device, isDefault: index == 0, volume: 0.62, isMuted: false,
                        onSetDefault: {}, onVolumeChange: { _ in }, onMuteToggle: {},
                        getLevel: index == 0 ? { 0.55 } : nil,
                        eqPanel: AnyView(DeviceEffectsPanel(audioEngine: engine, deviceUID: device.uid)),
                        isEQActive: index == 0, startsOpen: devPanel && index == 1
                    )
                }
                OutputGroupRows(audioEngine: engine, onlyGroupID: group.id,
                                initiallyExpandedGroupID: devPanel ? group.id : nil,
                                onOpenSettings: { _ in }, initiallyEQMemberUID: devPanel ? "hp" : nil)
                PopupSectionGap()
                PopupSection(title: "Sounds") {
                AppRow(
                    app: app, volume: 0.8, audioLevel: 0.6, devices: devices,
                    selectedDeviceUID: devices[0].uid, boost: panel ? .x2 : .x3, onVolumeChange: { _ in },
                    onMuteChange: { _ in }, onDeviceSelected: { _ in }, isEQExpanded: panel
                )
                .environment(\.effectsUI, EffectsUIModel(settings: engine.settingsManager, busRunning: false))
                AlertVolumeRow(
                    controller: AlertVolumeController(read: { 70 }, write: { _ in }),
                    deviceVolumeMonitor: DeviceVolumeMonitor(deviceMonitor: AudioDeviceMonitor(), settingsManager: engine.settingsManager),
                    devices: devices, boost: .x4, onBoostChange: { _ in },
                    eqSettings: EQSettings(), userPresets: [], onEQChange: { _ in },
                    onUserPresetSelected: { _ in }, onSavePreset: { _, _ in },
                    onDeleteUserPreset: { _ in }, onRenameUserPreset: { _, _ in },
                    isEQExpanded: panel, onEQToggle: {}
                )
                .environment(\.effectsUI, EffectsUIModel(settings: engine.settingsManager, busRunning: true))
                }
            } else if let tab {
                HStack(alignment: .center) {
                    PopupTabBar(selection: $selection, namespace: ns, eqEnabled: true, metronomeRunning: true, metronomeBeat: 1)
                    Spacer()
                    Text("MacBook Air Speakers · MacBook Air Mic")
                        .font(.system(size: 11))
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                    Spacer()
                    headerIcon("guitars")
                    headerIcon("pencil").opacity(tab.isDeviceTab ? 1 : 0)
                    headerIcon("gearshape.fill")
                }
                .padding(.bottom, DesignTokens.Spacing.xs)
                .onAppear { selection = tab }
                switch tab {
                case .eq: MasterEQPanel(audioEngine: engine)
                case .metronome: MetronomeTabView(audioEngine: engine)
                default: EmptyView()
                }
            }
            if grid {
                EmptyView()
            } else if tab?.isDeviceTab == false {
                PopupSectionGap()
                PopupSection(title: "Sounds") {
                    AppRow(
                        app: app, volume: 0.8, audioLevel: 0.4, devices: devices,
                        selectedDeviceUID: devices[0].uid, onVolumeChange: { _ in },
                        onMuteChange: { _ in }, onDeviceSelected: { _ in }
                    )
                }
                PopupSectionGap()
                PopupSection(title: "Direct") {
                    DirectAppRow(icon: app.icon, name: "AmpliTube 5", activity: "Playing", isPinned: true)
                    DirectAppRow(icon: app.icon, name: "Zoom", activity: "Playing")
                }
                PopupDivider()
                PopupFooterSample()
            } else if isEditing {
                let entries = [AudioDevice.groupPlaceholder(group), devices[0]]
                PopupSection(title: "Devices", help: "Hidden devices and groups are never switched to automatically", trailing: {
                    GroupHeaderControls(onAdd: {}, onOpenSettings: {})
                }) {
                ForEach(Array(entries.enumerated()), id: \.element.uid) { index, entry in
                    if OutputGroup.id(fromPriorityEntry: entry.uid) != nil {
                        OutputGroupEditEntry(audioEngine: engine, group: group, onEdit: {},
                                             initiallyShowsInfo: groupInfo)
                    } else {
                        DeviceEditRow(
                            device: entry, isDefault: false,
                            isInputDevice: false, isExpanded: false,
                            isHidden: false, onToggleExpand: {}, onToggleHidden: {},
                            volume: vol(0.62)
                        ) { EmptyView() }
                    }
                }
                ForEach(HiddenList.sorted([
                    HiddenItem(kind: .device, key: devices[1].uid, name: devices[1].name),
                    HiddenItem(kind: .group, key: "group:studio", name: "Studio"),
                ])) { item in
                    if item.kind == .group {
                        HiddenEditRow(name: item.name, subtitle: "MacBook Air Speakers, USB DAC", volume: vol(0.4), onUnhide: {}) {
                            DeviceBadge(icon: nil, isSelected: false, fallbackSymbol: OutputGroup.defaultIconSymbol)
                        }
                    } else {
                        HiddenEditRow(name: item.name, volume: vol(0.25), onUnhide: {}) {
                            DeviceBadge(icon: nil, isSelected: false, fallbackSymbol: "airpodspro")
                        }
                    }
                }
                }
                PopupSectionGap()
                PopupSection(title: "Sounds") {
                AlertEditRow(controller: AlertVolumeController(read: { 70 }, write: { _ in }),
                             isVisible: true, onToggleVisible: {})
                AppEditRow(icon: app.icon, name: app.name, isPinned: true, boost: .x2,
                           volume: vol(0.8), onTogglePin: {}, onToggleHidden: {})
                AppEditRow(icon: app.icon, name: app.name + " (2)", isPinned: true,
                           volume: vol(0, muted: true), onTogglePin: {}, onToggleHidden: {})
                ForEach(HiddenList.sorted([
                    HiddenItem(kind: .app, key: "safari", name: "Safari"),
                    HiddenItem(kind: .app, key: "memo", name: "메모"),
                    HiddenItem(kind: .alert, key: SoundsOrdering.alertID, name: l10n("Alert Volume", Self.snapshotLocale)),
                ])) { item in
                    if item.kind == .alert {
                        HiddenEditRow(name: item.name, volume: AnyView(AlertEditVolume(controller: AlertVolumeController(read: { 70 }, write: { _ in }))), pinned: true, pinHelp: "Alert sounds are always listed", onUnhide: {}) { AlertSoundsTile() }
                    } else {
                        HiddenEditRow(name: item.name, volume: vol(0.5), pinned: false, onUnhide: {}) {
                            Image(nsImage: app.icon).resizable().aspectRatio(contentMode: .fit)
                                .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                        }
                    }
                }
                }
                PopupSectionGap()
                PopupSection(title: "Direct") {
                if emptyDirect {
                    DirectEmptyState()
                } else {
                    DirectEditRow(icon: app.icon, name: "AmpliTube 5", isPinned: true)
                    DirectEditRow(icon: app.icon, name: "Zoom")
                    HiddenEditRow(name: "Discord", pinned: false, onUnhide: {}) {
                        Image(nsImage: app.icon).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: DesignTokens.Dimensions.rowIconSlot, height: DesignTokens.Dimensions.rowIconSlot)
                    }
                }
                }
                PopupDivider()
                PopupFooterSample()
            } else {
                PopupSection(title: "Devices") {
                ForEach(Array(devices.enumerated()), id: \.element.uid) { index, device in
                    DeviceRow(
                        device: device, isDefault: index == 0, volume: 0.62, isMuted: false,
                        onSetDefault: {}, onVolumeChange: { _ in }, onMuteToggle: {}
                    )
                }
                OutputGroupRows(
                    audioEngine: engine, initiallyExpandedGroupID: group.id,
                    onOpenSettings: { _ in }
                )
                }
                PopupSectionGap()
                PopupSection(title: "Sounds") {
                AppRow(
                    app: app, volume: 0.8, audioLevel: 0.4, devices: devices,
                    selectedDeviceUID: devices[0].uid, boost: .x2, onVolumeChange: { _ in },
                    onMuteChange: { _ in }, onDeviceSelected: { _ in }
                )
                .environment(\.appIsPinned, true)
                AppRow(
                    app: app, volume: 0.5, audioLevel: 0.2, devices: devices,
                    selectedDeviceUID: devices[0].uid, onVolumeChange: { _ in },
                    onMuteChange: { _ in }, onDeviceSelected: { _ in }
                )
                .environment(\.appIsPinned, true)
                }
                PopupSectionGap()
                PopupSection(title: "Direct") {
                DirectAppRow(icon: app.icon, name: "AmpliTube 5", activity: "Playing")
                }
                PopupDivider()
                PopupFooterSample()
            }
        }
        .padding(DesignTokens.Dimensions.contentPadding)
        .background(scheme == .light ? Self.lightBackdrop : Color(nsColor: .windowBackgroundColor))
    }
}

@Suite("Popup snapshots")
@MainActor
struct PopupSnapshotTests {
    nonisolated(unsafe) static let outputDir = ProcessInfo.processInfo.environment["SNAPSHOT_DIR"]
    /// Set TEST_RUNNER_SNAPSHOT_LOCALE=ko to render literals in Korean; also run xcodebuild with
    /// `-testLanguage ko -testRegion KR` so strings built with `String(localized:)` follow.
    nonisolated(unsafe) static let locale = ProcessInfo.processInfo.environment["SNAPSHOT_LOCALE"].map { Locale(identifier: $0) } ?? .current

    struct Rig {
        let settings: SettingsManager
        let engine: AudioEngine
        let group: OutputGroup
        let app: AudioApp
        let spk: AudioDevice
        let hp: AudioDevice
        let box: SnapshotBox
    }

    static func makeRig() -> Rig {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("BTSnap-\(UUID().uuidString)")
        let settings = SettingsManager(directory: tmp)
        let monitor = MockAudioDeviceMonitor()
        let spk = AudioDevice(id: 10, uid: "spk", name: "MacBook Air Speakers", icon: nil, supportsAutoEQ: false)
        let hp = AudioDevice(id: 11, uid: "hp", name: "Jaewon's AirPods Pro", icon: nil, supportsAutoEQ: true)
        monitor.addOutputDevice(spk)
        monitor.addOutputDevice(hp)
        let volume = MockDeviceVolumeProviding(deviceMonitor: monitor)
        volume.defaultDeviceUID = "spk"
        volume.defaultDeviceID = 10
        volume.volumes[10] = 0.25
        volume.volumes[11] = 0.25
        let appIcon = NSImage(size: NSSize(width: 32, height: 32), flipped: false) { rect in
            NSColor.systemPink.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 7, yRadius: 7).fill()
            return true
        }
        let app = AudioApp(id: 4242, processObjectIDs: [], name: "Music", icon: appIcon, bundleID: "com.apple.Music")
        let processes = StubProcessMonitor()
        processes.activeApps = [app]
        let permission = AudioRecordingPermission()
        permission.status = .authorized
        let box = SnapshotBox()
        let engine = AudioEngine(
            permission: permission, settingsManager: settings,
            autoEQProfileManager: AutoEQProfileManager(), deviceProvider: monitor,
            processMonitor: processes, deviceVolumeMonitor: volume,
            tapFactory: { app, uids, _ in
                let tap = RecordingProcessTapController(app: app, deviceUIDs: uids)
                box.taps[app.id] = tap
                return tap
            },
            isAlive: { _ in true },
            startMonitorsAutomatically: false
        )
        let group = OutputGroup(name: "Desk", members: [
            GroupMember(deviceUID: "spk", trimDB: -3),
            GroupMember(deviceUID: "hp", delayMs: 23.4),
        ])
        engine.saveOutputGroup(group)
        engine.saveOutputGroup(OutputGroup(name: "Studio", members: [
            GroupMember(deviceUID: "spk"), GroupMember(deviceUID: "usb", deviceName: "USB DAC"),
        ]))
        return Rig(settings: settings, engine: engine, group: group, app: app, spk: spk, hp: hp, box: box)
    }

    @Test("render popup rows to PNG", .enabled(if: PopupSnapshotTests.outputDir != nil))
    func render() async throws {
        let dir = URL(fileURLWithPath: Self.outputDir!)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let rig = Self.makeRig()
        let (settings, engine, group, app, spk, hp) = (rig.settings, rig.engine, rig.group, rig.app, rig.spk, rig.hp)

        settings.appSettings.engineMode = .bus  // lets the Alert panel show its effects enabled
        let tabs: [String: PopupTab] = ["tab-output": .output, "tab-input": .input, "tab-eq": .eq, "tab-metronome": .metronome]
        for (edit, label) in [(false, "normal"), (true, "edit"), (true, "edit-group-info"), (true, "edit-empty-direct"), (false, "tab-output"), (false, "tab-input"), (false, "tab-eq"), (false, "tab-metronome"), (false, "grid"), (false, "panel"), (false, "devpanel")] {
            for (width, wlabel) in [(CGFloat(470), "compact"), (CGFloat(510), "wide")] {
                for dark in [false, true] {
                    let scene = SnapshotScene(engine: engine, group: group, app: app, devices: [spk, hp],
                                              isEditing: edit, tab: tabs[label], grid: ["grid", "panel", "devpanel"].contains(label), panel: label == "panel", devPanel: label == "devpanel", groupInfo: label == "edit-group-info", emptyDirect: label == "edit-empty-direct")
                        .frame(width: width)
                        .environment(\.colorScheme, dark ? .dark : .light)
                        .environment(\.locale, Self.locale)
                    let host = NSHostingView(rootView: scene)
                    host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: width, height: 900),
                                          styleMask: [.borderless], backing: .buffered, defer: false)
                    window.appearance = host.appearance
                    window.contentView = host
                    window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
                    window.orderBack(nil)
                    for _ in 0..<5 { try await Task.sleep(for: .milliseconds(100)) }
                    let size = host.fittingSize
                    window.setContentSize(NSSize(width: width, height: max(size.height, 100)))
                    host.layoutSubtreeIfNeeded()
                    try await Task.sleep(for: .milliseconds(300))
                    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
                    host.cacheDisplay(in: host.bounds, to: rep)
                    let png = rep.representation(using: .png, properties: [:])!
                    try png.write(to: dir.appendingPathComponent("\(label)-\(wlabel)-\(dark ? "dark" : "light").png"))
                    window.orderOut(nil)
                }
            }
        }

        // Settings tabs (the window is 720 pt wide).
        let settingsTabs: [(String, AnyView)] = [
            ("settings-general", AnyView(GeneralTab(settings: settings, onResetAll: {}))),
            ("settings-audio", AnyView(AudioTab(settings: settings, audioEngine: engine))),
            ("settings-groups", AnyView(OutputGroupsTab(settings: settings, audioEngine: engine))),
            // The sheet is drawn over the tab by hand: sheets do not render in the offscreen window.
            ("settings-groups-new", AnyView(ZStack {
                OutputGroupsTab(settings: settings, audioEngine: engine)
                Color.black.opacity(0.25)
                NewGroupSheet(audioEngine: engine, draft: GroupCreation.newDraft(engine, Self.locale), onCreate: { _ in }, onCancel: {})
                    .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor)))
                    .shadow(radius: 12)
            })),
            ("settings-about", AnyView(AboutTab())),
        ]
        for (label, tab) in settingsTabs {
            let host = NSHostingView(rootView: tab.frame(width: 720, height: 560).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light).environment(\.locale, Self.locale))
            host.appearance = NSAppearance(named: .aqua)
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 720, height: 560),
                                  styleMask: [.borderless], backing: .buffered, defer: false)
            window.appearance = host.appearance
            window.contentView = host
            window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
            window.orderBack(nil)
            for _ in 0..<5 { try await Task.sleep(for: .milliseconds(100)) }
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { continue }
            host.cacheDisplay(in: host.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])!.write(to: dir.appendingPathComponent("\(label).png"))
            window.orderOut(nil)
        }
    }
}
