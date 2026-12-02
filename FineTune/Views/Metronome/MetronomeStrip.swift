// FineTune/Views/Metronome/MetronomeStrip.swift
// BetterTune: the Metronome tab body of the popup.
import SwiftUI

struct MetronomeTabView: View {
    @Environment(\.locale) private var locale
    let audioEngine: AudioEngine

    private var controller: MetronomeController { audioEngine.metronome }

    @State private var isEditingBPM = false
    @State private var bpmDraft = ""
    @FocusState private var bpmFieldFocused: Bool

    private static let sideButton: CGFloat = 34
    private static let playButtonSize: CGFloat = 44
    private static let readoutWidth: CGFloat = 120
    /// Spacing in the control row chosen so its outer buttons sit right under −/+:
    /// play/2 + s + side + s + side/2 == readoutWidth/2 + Spacing.lg + side/2  →  s = 10.
    private static let controlSpacing: CGFloat =
        (readoutWidth / 2 + DesignTokens.Spacing.lg + sideButton / 2 - playButtonSize / 2 - sideButton - sideButton / 2) / 2

    var body: some View {
        VStack(spacing: DesignTokens.Spacing.sm) {
            // A section title like Devices, Master EQ and Sounds.
            SectionHeader(title: "Metronome")
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.bottom, DesignTokens.Spacing.xs)
            outputAndVolume
            tempoReadout
            beatDots
            HStack(spacing: Self.controlSpacing) {
                beatsButton
                subdivisionButton
                playButton
                accentButton
                soundButton
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, DesignTokens.Spacing.sm)
    }

    // MARK: - Tempo

    /// Big tempo readout with −/+ steppers. Clicking the number lets you type a tempo.
    private var tempoReadout: some View {
        HStack(spacing: DesignTokens.Spacing.lg) {
            RepeatButton(diameter: Self.sideButton, systemImage: "minus", help: "Slower") { controller.adjustBPM(by: -1) }
            VStack(spacing: 0) {
                Group {
                    if isEditingBPM {
                        TextField("", text: $bpmDraft)
                            .textFieldStyle(.plain)
                            .multilineTextAlignment(.center)
                            .focused($bpmFieldFocused)
                            .onSubmit(commitBPM)
                            .onExitCommand { isEditingBPM = false }
                            .onChange(of: bpmFieldFocused) { _, focused in if !focused { commitBPM() } }
                    } else {
                        Text("\(controller.settings.bpm)")
                            .contentShape(Rectangle())
                            .onTapGesture(perform: beginBPMEdit)
                            .help("Click to type a tempo")
                    }
                }
                .font(.system(size: 48, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(DesignTokens.Colors.textPrimary)
                .frame(height: 58)
                Text("BPM")
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textSecondary)
            }
            .frame(width: Self.readoutWidth)
            RepeatButton(diameter: Self.sideButton, systemImage: "plus", help: "Faster") { controller.adjustBPM(by: 1) }
        }
    }

    private func beginBPMEdit() {
        bpmDraft = "\(controller.settings.bpm)"
        isEditingBPM = true
        DispatchQueue.main.async { bpmFieldFocused = true }
    }

    private func commitBPM() {
        guard isEditingBPM else { return }
        if let value = Int(bpmDraft.trimmingCharacters(in: .whitespaces)) { controller.setBPM(value) }
        isEditingBPM = false
    }

    private var beatDots: some View {
        let beats = controller.settings.beatsPerBar
        return HStack(spacing: 4) {
            ForEach(0..<beats, id: \.self) { i in
                let on = controller.isRunning && controller.currentBeat == i
                Circle()
                    .fill(on ? (i == 0 && controller.settings.accentEnabled ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textPrimary)
                             : DesignTokens.Colors.textQuaternary.opacity(0.5))
                    .frame(width: i == 0 ? 7 : 6, height: i == 0 ? 7 : 6)
                    .scaleEffect(on ? 1.3 : 1)
                    .animation(.easeOut(duration: 0.08), value: on)
            }
        }
        .accessibilityHidden(true)
    }

    // MARK: - Transport row: beats, subdivision, start, accent, sound

    private var playButton: some View {
        let running = controller.isRunning
        return Button {
            controller.toggle()
        } label: {
            Image(systemName: running ? "stop.fill" : "play.fill")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(running ? Color.white : DesignTokens.Colors.textPrimary)
                .frame(width: Self.playButtonSize, height: Self.playButtonSize)
                .background(Circle().fill(running ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.glassFillStrong))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(running ? "Stop the metronome" : "Start the metronome")
        .accessibilityLabel(running ? "Stop" : "Start")
    }

    /// Beats per bar: each click goes to the next count (1…12, then 1).
    private var beatsButton: some View {
        let beats = controller.settings.beatsPerBar
        return roundButton(help: "\(beats) beats per bar (click for the next, right-click to pick)") {
            controller.settings.beatsPerBar = beats >= MetronomeSettings.beatsRange.upperBound ? MetronomeSettings.beatsRange.lowerBound : beats + 1
        } label: {
            Text("\(beats)").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
        }
        .contextMenu {
            ForEach(MetronomeSettings.beatsRange, id: \.self) { n in
                Button("\(n) beats") { controller.settings.beatsPerBar = n }
            }
        }
    }

    /// Subdivision (the note value that clicks): quarter → 8ths → triplets → 16ths.
    private var subdivisionButton: some View {
        let current = controller.settings.subdivision
        return roundButton(help: "\(current.displayName(locale)) (click for the next, right-click to pick)") {
            controller.settings.subdivision = current.next
        } label: {
            Text(current.glyph).font(.system(size: current.glyphSize, weight: .medium))
        }
        .contextMenu {
            ForEach(MetronomeSubdivision.allCases, id: \.self) { s in
                Button(s.displayName(locale)) { controller.settings.subdivision = s }
            }
        }
    }

    /// Accent on the first beat of each bar, shown as two crossed drumsticks.
    private var accentButton: some View {
        let on = controller.settings.accentEnabled
        return roundButton(help: on ? "Accent on the first beat: on" : "Accent on the first beat: off", isActive: on) {
            controller.settings.accentEnabled.toggle()
        } label: {
            DrumsticksGlyph().frame(width: 15, height: 15)
        }
    }

    /// Click sound: Click → Wood → Beep.
    private var soundButton: some View {
        let sound = controller.settings.sound
        return roundButton(help: "Sound: \(sound.displayName(locale)) (click for the next, right-click to pick)") {
            controller.settings.sound = sound.next
        } label: {
            Image(systemName: sound.symbol).font(.system(size: 13, weight: .semibold))
        }
        .contextMenu {
            ForEach(MetronomeSound.allCases, id: \.self) { s in
                Button(s.displayName(locale)) { controller.settings.sound = s }
            }
        }
    }

    private func roundButton<Label: View>(
        help: LocalizedStringKey,
        isActive: Bool = false,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .foregroundStyle(isActive ? Color.white : DesignTokens.Colors.textPrimary)
                .frame(width: Self.sideButton, height: Self.sideButton)
                .background(Circle().fill(isActive ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textQuaternary.opacity(0.25)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
        .accessibilityLabel(help)
    }

    // MARK: - Output and volume

    /// "BetterTune Output ▾ · 🔈 ━━○ 100%": where the clicks go and how loud, on one line.
    private var outputAndVolume: some View {
        @Bindable var controller = audioEngine.metronome
        let volume = controller.settings.volume
        return HStack(spacing: DesignTokens.Spacing.sm) {
            outputMenu.hoverableControl()
            Text("·")
                .foregroundStyle(DesignTokens.Colors.textTertiary)
            Image(systemName: volume <= 0 ? "speaker.slash.fill" : volume < 0.5 ? "speaker.wave.1.fill" : "speaker.wave.2.fill")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 16)
            LiquidGlassSlider(value: $controller.settings.volume, in: 0...1)
                .frame(width: 72)
                .help("Metronome volume")
            Text("\(Int((volume * 100).rounded()))%")
                .font(DesignTokens.Typography.percentage)
                .foregroundStyle(DesignTokens.Colors.textSecondary)
                .frame(width: 38, alignment: .leading)
        }
    }

    private var outputMenu: some View {
        @Bindable var controller = audioEngine.metronome
        let devices = audioEngine.outputDevices
        let current = controller.settings.outputDeviceUID
        let label = current.flatMap { uid in devices.first { $0.uid == uid }?.name } ?? l10n("BetterTune Output", locale)
        return Menu {
            Button {
                controller.settings.outputDeviceUID = nil
            } label: {
                Text("BetterTune Output")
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
            HStack(spacing: 6) {
                Text(label).lineLimit(1).frame(maxWidth: 220)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
            }
            .font(DesignTokens.Typography.pickerText)
        }
        // `.borderlessButton` turns the label into a popup button title and moves the chevron
        // image in front of the text; `.button` + `.plain` draws the label as laid out.
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .font(DesignTokens.Typography.pickerText)
        .fixedSize()
        .help("Metronome output: BetterTune Output follows the macOS output, including an active group")
    }
}

/// Two drumsticks crossed in an X, beads at the top: the accent button's icon. The "\\"
/// stick lies on top, so the "/" stick is cut with a gap where they cross.
private struct DrumsticksGlyph: View {
    var body: some View {
        Canvas { ctx, size in
            let s = min(size.width, size.height)
            let width = s * 0.12
            func stick(butt: CGPoint, tip: CGPoint) -> Path {
                var path = Path()
                path.move(to: butt)
                path.addLine(to: tip)
                return path
            }
            func bead(at tip: CGPoint) -> Path {
                Path(ellipseIn: CGRect(x: tip.x - s * 0.1, y: tip.y - s * 0.1, width: s * 0.2, height: s * 0.2))
            }
            // About 65° between the sticks, crossing in the upper third.
            let underTip = CGPoint(x: s * 0.66, y: s * 0.1)
            let under = stick(butt: CGPoint(x: s * 0.14, y: s * 0.92), tip: underTip)      // "/"
            let overTip = CGPoint(x: s * 0.34, y: s * 0.1)
            let over = stick(butt: CGPoint(x: s * 0.86, y: s * 0.92), tip: overTip)        // "\\"
            ctx.stroke(under, with: .foreground, style: StrokeStyle(lineWidth: width, lineCap: .round))
            ctx.fill(bead(at: underTip), with: .foreground)
            ctx.blendMode = .destinationOut
            ctx.stroke(over, with: .foreground, style: StrokeStyle(lineWidth: width + s * 0.14, lineCap: .butt))
            ctx.blendMode = .normal
            ctx.stroke(over, with: .foreground, style: StrokeStyle(lineWidth: width, lineCap: .round))
            ctx.fill(bead(at: overTip), with: .foreground)
        }
        .accessibilityHidden(true)
    }
}

private extension MetronomeSubdivision {
    var next: MetronomeSubdivision {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    /// Music note for the button: quarter, beamed 8ths, triplet 8ths, beamed 16ths.
    var glyph: String {
        switch self {
        case .none: "\u{2669}"
        case .eighths: "\u{266B}"
        case .triplets: "\u{266B}\u{00B3}"
        case .sixteenths: "\u{266C}"
        }
    }

    /// The note glyphs have very different sizes in the font; these match their heights.
    var glyphSize: CGFloat {
        switch self {
        case .none: 24
        case .eighths, .triplets: 16
        case .sixteenths: 20
        }
    }
}

private extension MetronomeSound {
    var next: MetronomeSound {
        let all = Self.allCases
        return all[(all.firstIndex(of: self)! + 1) % all.count]
    }

    var symbol: String {
        switch self {
        case .click: "cursorarrow.click.2"
        case .wood: "tree.fill"
        case .beep: "waveform"
        }
    }
}

enum RepeatPolicy {
    static func shouldContinue(isCancelled: Bool, primaryButtonDown: Bool) -> Bool {
        !isCancelled && primaryButtonDown
    }
}

/// Small round −/+ button: one step on press, then repeats while held.
private struct RepeatButton: View {
    var diameter: CGFloat = 24
    let systemImage: String
    let help: LocalizedStringKey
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
                            // The release never arrives when the popup closes mid-press, so
                            // the held-button state is checked on every tick.
                            while RepeatPolicy.shouldContinue(isCancelled: Task.isCancelled, primaryButtonDown: NSEvent.pressedMouseButtons & 1 != 0) {
                                action()
                                try? await Task.sleep(for: .milliseconds(70))
                            }
                            guard !Task.isCancelled else { return }
                            repeatTask = nil
                            pressed = false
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
