// FineTune/Views/Metronome/MetronomeStrip.swift
// BetterTune: the Metronome tab body of the popup.
import SwiftUI

struct MetronomeTabView: View {
    let audioEngine: AudioEngine

    private var controller: MetronomeController { audioEngine.metronome }

    var body: some View {
        @Bindable var controller = audioEngine.metronome
        VStack(spacing: DesignTokens.Spacing.md) {
            VStack(spacing: DesignTokens.Spacing.sm) {
                HStack(spacing: DesignTokens.Spacing.lg) {
                    RepeatButton(diameter: 34, systemImage: "minus", help: "Slower") { controller.adjustBPM(by: -1) }
                    VStack(spacing: 0) {
                        Text("\(controller.settings.bpm)")
                            .font(.system(size: 48, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(DesignTokens.Colors.textPrimary)
                        Text("BPM")
                            .font(DesignTokens.Typography.caption)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                    }
                    .frame(width: 120)
                    RepeatButton(diameter: 34, systemImage: "plus", help: "Faster") { controller.adjustBPM(by: 1) }
                }
                beatDots
                    .frame(height: 12)
                HStack(spacing: DesignTokens.Spacing.sm) {
                    playButton
                    Button("Tap") { controller.tap() }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                        .help("Tap the tempo")
                }
            }
            .frame(maxWidth: .infinity)

            Divider()

            VStack(spacing: DesignTokens.Spacing.sm) {
                settingRow("Beats per bar") {
                    Menu {
                        Picker("Beats per bar", selection: $controller.settings.beatsPerBar) {
                            ForEach(MetronomeSettings.beatsRange, id: \.self) { Text("\($0) beats").tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text("\(controller.settings.beatsPerBar) beats")
                    }
                }
                settingRow("Subdivision") {
                    Menu {
                        Picker("Subdivision", selection: $controller.settings.subdivision) {
                            ForEach(MetronomeSubdivision.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(controller.settings.subdivision.displayName)
                    }
                }
                settingRow("Accent first beat") {
                    FooterToggleChip(
                        title: controller.settings.accentEnabled ? "On" : "Off",
                        help: "Accent the first beat of each bar",
                        isOn: controller.settings.accentEnabled
                    ) { controller.settings.accentEnabled = $0 }
                }
                settingRow("Sound") {
                    Menu {
                        Picker("Sound", selection: $controller.settings.sound) {
                            ForEach(MetronomeSound.allCases, id: \.self) { Text($0.displayName).tag($0) }
                        }
                        .pickerStyle(.inline)
                    } label: {
                        Text(controller.settings.sound.displayName)
                    }
                }
                settingRow("Volume") {
                    HStack(spacing: DesignTokens.Spacing.sm) {
                        Slider(value: $controller.settings.volume, in: 0...1)
                            .controlSize(.small)
                            .frame(width: 150)
                        Text("\(Int((controller.settings.volume * 100).rounded()))%")
                            .font(DesignTokens.Typography.percentage)
                            .foregroundStyle(DesignTokens.Colors.textSecondary)
                            .frame(width: 34, alignment: .trailing)
                    }
                }
                settingRow("Output") { outputMenu }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .font(DesignTokens.Typography.pickerText)
        }
        .padding(DesignTokens.Spacing.md)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: DesignTokens.Dimensions.rowRadius)
                .fill(DesignTokens.Colors.recessedBackground)
        )
    }

    private func settingRow<C: View>(_ title: String, @ViewBuilder control: () -> C) -> some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            Text(title)
                .font(DesignTokens.Typography.pickerText)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
            Spacer(minLength: DesignTokens.Spacing.sm)
            control()
                .fixedSize()
        }
        .frame(minHeight: 22)
    }

    private var playButton: some View {
        Button {
            controller.toggle()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: controller.isRunning ? "stop.fill" : "play.fill")
                Text(controller.isRunning ? "Stop" : "Start")
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(controller.isRunning ? Color.white : DesignTokens.Colors.textPrimary)
            .frame(width: 92, height: 28)
            .background(Capsule().fill(controller.isRunning ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textQuaternary.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .help(controller.isRunning ? "Stop the metronome" : "Start the metronome")
    }

    private var beatDots: some View {
        let beats = controller.settings.beatsPerBar
        return HStack(spacing: 7) {
            ForEach(0..<beats, id: \.self) { i in
                let on = controller.isRunning && controller.currentBeat == i
                Circle()
                    .fill(on ? (i == 0 && controller.settings.accentEnabled ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textPrimary)
                             : DesignTokens.Colors.textQuaternary.opacity(0.5))
                    .frame(width: i == 0 ? 11 : 9, height: i == 0 ? 11 : 9)
                    .scaleEffect(on ? 1.25 : 1)
                    .animation(.easeOut(duration: 0.08), value: on)
            }
        }
        .accessibilityHidden(true)
    }

    private var outputMenu: some View {
        @Bindable var controller = audioEngine.metronome
        let devices = audioEngine.outputDevices
        let current = controller.settings.outputDeviceUID
        let label = current.flatMap { uid in devices.first { $0.uid == uid }?.name } ?? "System Output"
        return Menu {
            Button {
                controller.settings.outputDeviceUID = nil
            } label: {
                Text("System Output")
                if current == nil { Image(systemName: "checkmark") }
            }
            Divider()
            ForEach(devices) { device in
                Button {
                    controller.settings.outputDeviceUID = device.uid
                } label: {
                    Text(device.name)
                    if current == device.uid { Image(systemName: "checkmark") }
                }
            }
        } label: {
            Text(label).lineLimit(1)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .font(DesignTokens.Typography.pickerText)
        .fixedSize()
        .help("Metronome output: System Output follows the macOS output, including an active group")
    }
}

/// Small round −/+ button: one step on press, then repeats while held.
private struct RepeatButton: View {
    var diameter: CGFloat = 24
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var repeatTask: Task<Void, Never>?
    @State private var pressed = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(DesignTokens.Colors.textPrimary)
            .frame(width: diameter, height: diameter)
            .background(Circle().fill(DesignTokens.Colors.textQuaternary.opacity(pressed ? 0.45 : 0.25)))
            .contentShape(Circle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard repeatTask == nil else { return }
                        pressed = true
                        action()
                        repeatTask = Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(400))
                            while !Task.isCancelled {
                                action()
                                try? await Task.sleep(for: .milliseconds(70))
                            }
                        }
                    }
                    .onEnded { _ in
                        repeatTask?.cancel()
                        repeatTask = nil
                        pressed = false
                    }
            )
            .onDisappear { repeatTask?.cancel(); repeatTask = nil }
            .help(help)
            .accessibilityLabel(help)
            .accessibilityAddTraits(.isButton)
    }
}
