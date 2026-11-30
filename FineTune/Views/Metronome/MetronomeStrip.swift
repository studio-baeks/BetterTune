// FineTune/Views/Metronome/MetronomeStrip.swift
// BetterTune: popup header button and the compact metronome strip it toggles.
import SwiftUI

/// Header button next to the performance-mode button. Shows or hides the strip.
struct MetronomeHeaderButton: View {
    let audioEngine: AudioEngine

    var body: some View {
        let shown = audioEngine.settingsManager.metronomeSettings.showStrip
        let running = audioEngine.metronome.isRunning
        Button(shown ? "Hide metronome" : "Show metronome", systemImage: "metronome") {
            audioEngine.metronome.settings.showStrip.toggle()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.plain)
        .font(.system(size: 12, weight: shown || running ? .bold : .regular))
        .symbolRenderingMode(.hierarchical)
        .foregroundStyle(running ? Color.accentColor : (shown ? DesignTokens.Colors.textPrimary : DesignTokens.Colors.interactiveDefault))
        .frame(minWidth: DesignTokens.Dimensions.minTouchTarget, minHeight: DesignTokens.Dimensions.minTouchTarget)
        .contentShape(Rectangle())
        .help(shown ? "Hide the metronome" : "Show the metronome")
    }
}

struct MetronomeStrip: View {
    let audioEngine: AudioEngine

    private var controller: MetronomeController { audioEngine.metronome }

    var body: some View {
        @Bindable var controller = audioEngine.metronome
        VStack(alignment: .leading, spacing: DesignTokens.Spacing.sm) {
            HStack(spacing: DesignTokens.Spacing.sm) {
                playButton

                RepeatButton(systemImage: "minus", help: "Slower") { controller.adjustBPM(by: -1) }
                VStack(spacing: 0) {
                    Text("\(controller.settings.bpm)")
                        .font(.system(size: 26, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(DesignTokens.Colors.textPrimary)
                    Text("BPM")
                        .font(DesignTokens.Typography.caption)
                        .foregroundStyle(DesignTokens.Colors.textSecondary)
                }
                .frame(width: 58)
                RepeatButton(systemImage: "plus", help: "Faster") { controller.adjustBPM(by: 1) }

                Button("Tap") { controller.tap() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Tap the tempo")

                Spacer(minLength: DesignTokens.Spacing.sm)
                beatDots
            }

            HStack(spacing: DesignTokens.Spacing.sm) {
                Menu {
                    Picker("Beats per bar", selection: $controller.settings.beatsPerBar) {
                        ForEach(MetronomeSettings.beatsRange, id: \.self) { Text("\($0) beats").tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text("\(controller.settings.beatsPerBar) beats")
                }
                .help("Beats per bar")

                Menu {
                    Picker("Subdivision", selection: $controller.settings.subdivision) {
                        ForEach(MetronomeSubdivision.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(controller.settings.subdivision.displayName)
                }
                .help("Subdivision")

                Menu {
                    Picker("Sound", selection: $controller.settings.sound) {
                        ForEach(MetronomeSound.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .pickerStyle(.inline)
                } label: {
                    Text(controller.settings.sound.displayName)
                }
                .help("Click sound")

                Spacer(minLength: 0)

                FooterToggleChip(
                    title: "Accent",
                    help: "Accent the first beat of each bar",
                    isOn: controller.settings.accentEnabled
                ) { controller.settings.accentEnabled = $0 }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.visible)
            .font(DesignTokens.Typography.pickerText)
            .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: DesignTokens.Spacing.sm) {
                Image(systemName: "speaker.wave.2.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                Slider(value: $controller.settings.volume, in: 0...1)
                    .controlSize(.small)
                    .frame(maxWidth: 160)
                Text("\(Int((controller.settings.volume * 100).rounded()))%")
                    .font(DesignTokens.Typography.percentage)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
                    .frame(width: 34, alignment: .trailing)

                Spacer(minLength: DesignTokens.Spacing.sm)

                outputMenu
            }
        }
        .padding(.vertical, DesignTokens.Spacing.xs)
    }

    private var playButton: some View {
        Button {
            controller.toggle()
        } label: {
            Image(systemName: controller.isRunning ? "stop.fill" : "play.fill")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(controller.isRunning ? Color.white : DesignTokens.Colors.textPrimary)
                .frame(width: 30, height: 30)
                .background(Circle().fill(controller.isRunning ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textQuaternary.opacity(0.25)))
        }
        .buttonStyle(.plain)
        .help(controller.isRunning ? "Stop the metronome" : "Start the metronome")
    }

    private var beatDots: some View {
        let beats = controller.settings.beatsPerBar
        return HStack(spacing: 5) {
            ForEach(0..<beats, id: \.self) { i in
                let on = controller.isRunning && controller.currentBeat == i
                Circle()
                    .fill(on ? (i == 0 && controller.settings.accentEnabled ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textPrimary)
                             : DesignTokens.Colors.textQuaternary.opacity(0.5))
                    .frame(width: i == 0 ? 10 : 8, height: i == 0 ? 10 : 8)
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
    let systemImage: String
    let help: String
    let action: () -> Void

    @State private var repeatTask: Task<Void, Never>?
    @State private var pressed = false

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(DesignTokens.Colors.textPrimary)
            .frame(width: 24, height: 24)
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
