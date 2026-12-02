// FineTune/Views/Groups/GroupControls.swift
// BetterTune: reusable controls for per-member delay and trim (popup and settings).
import AppKit
import SwiftUI

// MARK: - Number field

/// A value that reads like text and turns into a field when clicked (same behaviour as
/// `EditablePercentage`): Return commits, Escape or a click elsewhere cancels.
struct GroupNumberField: View {
    /// Text shown while idle, without the unit.
    let displayText: String
    let unit: String
    let width: CGFloat
    let accessibilityLabel: LocalizedStringKey
    /// Called with the typed text. Return false to reject it (the field just closes).
    let onCommit: (String) -> Bool

    @State private var isEditing = false
    @State private var inputText = ""
    @State private var isHovered = false
    @State private var cursorTracker = PointingHandCursorTracker()
    @FocusState private var isFocused: Bool
    @State private var coordinator = ClickOutsideCoordinator()
    @State private var componentFrame: CGRect = .zero
    @Environment(PopupTextEntryCoordinator.self) private var textEntry: PopupTextEntryCoordinator?

    private var textColor: Color {
        isEditing ? DesignTokens.Colors.accentPrimary : DesignTokens.Colors.textSecondary
    }

    var body: some View {
        HStack(spacing: 3) {
            if isEditing {
                TextField("", text: $inputText)
                    .textFieldStyle(.plain)
                    .font(DesignTokens.Typography.percentage)
                    .foregroundStyle(textColor)
                    .multilineTextAlignment(.trailing)
                    .focused($isFocused)
                    .onSubmit { commit() }
                    .onExitCommand { cancel() }
                    .frame(minWidth: 28)
                    .fixedSize()
            } else {
                Text(displayText)
                    .font(DesignTokens.Typography.percentage)
                    .foregroundStyle(isHovered ? DesignTokens.Colors.textPrimary : textColor)
            }
            if !unit.isEmpty {
                Text(unit)
                    .font(DesignTokens.Typography.percentage)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
            }
        }
        .padding(.horizontal, isEditing ? 6 : 4)
        .padding(.vertical, isEditing ? 2 : 1)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame in
            componentFrame = screenFrame(from: frame)
        }
        .background {
            if isEditing {
                RoundedRectangle(cornerRadius: 4)
                    .fill(DesignTokens.Colors.accentPrimary.opacity(0.12))
                    .overlay {
                        RoundedRectangle(cornerRadius: 4)
                            .strokeBorder(DesignTokens.Colors.accentPrimary.opacity(0.4), lineWidth: 1)
                    }
            } else if isHovered {
                RoundedRectangle(cornerRadius: 4)
                    .fill(Color.primary.opacity(0.08))
            }
        }
        .frame(width: width, alignment: .trailing)
        .contentShape(Rectangle())
        .onTapGesture { if !isEditing { startEditing() } }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue("\(displayText) \(unit)")
        .onHover { hovering in
            isHovered = hovering
            cursorTracker.hoverChanged(hovering)
        }
        .onChange(of: isEditing) { _, editing in
            if !editing {
                coordinator.removeMonitors()
                textEntry?.navRestoreNonce += 1
            }
        }
        .onDisappear {
            coordinator.removeMonitors()
            cursorTracker.disappeared()
        }
        .animation(.easeOut(duration: 0.15), value: isEditing)
        .animation(.easeOut(duration: 0.1), value: isHovered)
    }

    private func startEditing() {
        textEntry?.buffer = nil
        inputText = displayText
        isEditing = true
        coordinator.install(excludingFrame: componentFrame, onClickOutside: { cancel() })
        Task { @MainActor in isFocused = true }
    }

    private func commit() {
        _ = onCommit(inputText)
        isEditing = false
    }

    private func cancel() {
        isEditing = false
    }
}

// MARK: - Scroll wheel for delay

/// Scroll-wheel adjustment for a delay in milliseconds: a notch is 0.1 ms, 1 ms with Shift,
/// one sample with Option.
struct DelayScrollModifier: ViewModifier {
    @Binding var delayMs: Double
    let sampleRate: Double
    @State private var handle = ScrollMonitorHandle()
    @State private var owner = OwnerWindowBox()
    /// The monitor closure outlives the body evaluation that installed it, so it reads the
    /// latest value and setter through this box instead of a captured snapshot.
    @State private var live = LiveDelay()
    @State private var gateBox = ScrollClaimGateBox()

    final class LiveDelay {
        var delayMs = 0.0
        var sampleRate = 48_000.0
        var set: (Double) -> Void = { _ in }
    }

    func body(content: Content) -> some View {
        live.delayMs = delayMs
        live.sampleRate = sampleRate
        live.set = { [_delayMs] in _delayMs.wrappedValue = $0 }
        ScrollActivityTracker.shared.start()
        return content
            .onHover { hovering in
                if hovering { install() } else { uninstall() }
            }
            .onDisappear { uninstall() }
            .captureOwnerWindow(owner)
    }

    private func install() {
        let live = live
        let owner = owner
        let gateBox = gateBox
        gateBox.gate = ScrollClaimGate(priorScrollTime: ScrollActivityTracker.shared.lastEventTime)
        handle.install { event in
            guard ScrollMonitorHandle.shouldConsume(eventWindow: event.window, ownerWindow: owner.window) else {
                return event
            }
            ScrollActivityTracker.shared.record(event.timestamp)
            let decision = gateBox.gate.decide(
                phase: event.phase, momentumPhase: event.momentumPhase, timestamp: event.timestamp)
            guard decision == .consume else { return event }
            let flags = event.modifierFlags
            let size = DelayStepSize.from(option: flags.contains(.option), shift: flags.contains(.shift))
            // Shift turns a vertical wheel into a horizontal one on some mice; read both axes.
            let deltaY = event.scrollingDeltaY != 0 ? event.scrollingDeltaY : event.scrollingDeltaX
            DelayMath.applyScroll(
                deltaY: deltaY,
                hasPreciseDeltas: event.hasPreciseScrollingDeltas,
                isDirectionInverted: event.isDirectionInvertedFromDevice,
                isMomentumTail: event.momentumPhase != [],
                size: size,
                sampleRate: live.sampleRate,
                current: { live.delayMs },
                set: { value in
                    live.delayMs = value
                    live.set(value)
                }
            )
            return nil
        }
    }

    private func uninstall() {
        handle.uninstall()
    }
}

extension View {
    func delayScrollWheel(_ delayMs: Binding<Double>, sampleRate: Double) -> some View {
        modifier(DelayScrollModifier(delayMs: delayMs, sampleRate: sampleRate))
    }
}

// MARK: - Delay control

/// Slider, − / + buttons, numeric field and distance readout for one member's delay.
///
/// Buttons step 0.1 ms (Option: 1 sample, Shift: 1 ms) and repeat while held. The field
/// accepts "12.5", "12.5 ms", "4.3 m" or "430 cm". The slider is a cubic curve in 0.1 ms
/// steps so the useful 0…50 ms range gets most of the travel.
struct DelayControl: View {
    let delayMs: Double
    let sampleRate: Double
    let onChange: (Double) -> Void
    var showsDistance: Bool = true
    /// Lay out as a sub-row of the row grid (a group member card) instead of one inline line.
    var asSubRow = false

    @State private var dragPosition: Double?

    private var position: Double {
        dragPosition ?? DelayMath.sliderPosition(forMs: delayMs)
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { position },
            set: { newValue in
                dragPosition = newValue
                let ms = DelayMath.ms(forSliderPosition: newValue)
                if ms != delayMs { onChange(ms) }
            }
        )
    }

    private var scrollBinding: Binding<Double> {
        Binding(get: { delayMs }, set: { onChange(DelayMath.clamp($0)) })
    }

    var body: some View {
        if asSubRow { gridBody } else { inlineBody }
    }

    /// A group member card line: label, − / + around the bar, the value with its unit. The
    /// distance the delay stands for goes into the tooltip.
    private var gridBody: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            PanelLabel("Delay").frame(width: 40, alignment: .leading)
            stepButton(symbol: "minus", direction: -1)
            LiquidGlassSlider(value: sliderBinding, onEditingChanged: { editing in
                if !editing { dragPosition = nil }
            })
            .delayScrollWheel(scrollBinding, sampleRate: sampleRate)
            .accessibilityLabel("Delay")
            .accessibilityValue("\(DelayMath.fieldText(forMs: delayMs)) milliseconds")
            stepButton(symbol: "plus", direction: 1)
            delayField
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight - 6)
        .help("Distance sound travels in this time: \(DelayMath.distanceText(forMs: delayMs)) (1 ms = 34.3 cm)")
    }

    private var delayField: some View {
        GroupNumberField(
            displayText: DelayMath.fieldText(forMs: delayMs),
            unit: "ms",
            width: 74,
            accessibilityLabel: "Edit delay",
            onCommit: { text in
                guard let ms = DelayMath.parseDelay(text) else { return false }
                onChange(ms)
                return true
            }
        )
    }

    private var inlineBody: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            stepButton(symbol: "minus", direction: -1)

            LiquidGlassSlider(value: sliderBinding, onEditingChanged: { editing in
                if !editing { dragPosition = nil }
            })
            .frame(minWidth: 80)
            .delayScrollWheel(scrollBinding, sampleRate: sampleRate)
            .accessibilityLabel("Delay")
            .accessibilityValue("\(DelayMath.fieldText(forMs: delayMs)) milliseconds")

            stepButton(symbol: "plus", direction: 1)

            GroupNumberField(
                displayText: DelayMath.fieldText(forMs: delayMs),
                unit: "ms",
                width: 74,
                accessibilityLabel: "Edit delay",
                onCommit: { text in
                    guard let ms = DelayMath.parseDelay(text) else { return false }
                    onChange(ms)
                    return true
                }
            )

            if showsDistance {
                Text(DelayMath.distanceText(forMs: delayMs))
                    .font(DesignTokens.Typography.caption)
                    .foregroundStyle(DesignTokens.Colors.textTertiary)
                    .monospacedDigit()
                    .frame(width: DesignTokens.Dimensions.delayDistanceWidth, alignment: .leading)
                    .lineLimit(1)
                    .help("Distance sound travels in this time (1 ms = 34.3 cm)")
            }
        }
    }

    private func stepButton(symbol: String, direction: Int) -> some View {
        Button {
            let flags = NSEvent.modifierFlags
            let size = DelayStepSize.from(option: flags.contains(.option), shift: flags.contains(.shift))
            onChange(DelayMath.stepped(delayMs, direction: direction, size: size, sampleRate: sampleRate))
        } label: {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .bold))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .buttonRepeatBehavior(.enabled)
        .foregroundStyle(DesignTokens.Colors.interactiveDefault)
        .help(direction < 0
              ? "Earlier: 0.1 ms. Option: 1 sample. Shift: 1 ms."
              : "Later: 0.1 ms. Option: 1 sample. Shift: 1 ms.")
        .accessibilityLabel(direction < 0 ? "Decrease delay" : "Increase delay")
    }
}

// MARK: - Trim control

/// Slider and numeric field for a member's level trim (−24…+6 dB in 0.5 dB steps).
struct TrimControl: View {
    let trimDB: Float
    /// Horizontal inset of the slider, so it lines up with a `DelayControl` row above it.
    var sliderInset: CGFloat = 0
    /// Empty space after the field, matching the distance readout of a `DelayControl` row.
    var trailingWidth: CGFloat = 0
    /// Lay out as a sub-row of the row grid (a group member card) instead of one inline line.
    var asSubRow = false
    let onChange: (Float) -> Void

    @State private var dragValue: Double?

    private var value: Double { dragValue ?? Double(trimDB) }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { value },
            set: { newValue in
                dragValue = newValue
                let snapped = DelayMath.snappedTrim(Float(newValue))
                if snapped != trimDB { onChange(snapped) }
            }
        )
    }

    var body: some View {
        if asSubRow { gridBody } else { inlineBody }
    }

    /// A group member card line: label, the bar, the value with its unit.
    private var gridBody: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            PanelLabel("Trim").frame(width: 40, alignment: .leading)
            Color.clear.frame(width: 16, height: 1)
            LiquidGlassSlider(
                value: sliderBinding,
                in: Double(GroupMember.minTrimDB)...Double(GroupMember.maxTrimDB),
                onEditingChanged: { editing in
                    if !editing { dragValue = nil }
                }
            )
            .accessibilityLabel("Trim")
            .accessibilityValue("\(DelayMath.trimText(trimDB)) decibels")
            Color.clear.frame(width: 16, height: 1)
            GroupNumberField(
                displayText: DelayMath.trimText(trimDB),
                unit: "dB",
                width: 74,
                accessibilityLabel: "Edit trim",
                onCommit: { text in
                    guard let db = DelayMath.parseTrim(text) else { return false }
                    onChange(db)
                    return true
                }
            )
        }
        .frame(height: DesignTokens.Dimensions.rowContentHeight - 6)
    }

    private var inlineBody: some View {
        HStack(spacing: DesignTokens.Spacing.xs) {
            LiquidGlassSlider(
                value: sliderBinding,
                in: Double(GroupMember.minTrimDB)...Double(GroupMember.maxTrimDB),
                onEditingChanged: { editing in
                    if !editing { dragValue = nil }
                }
            )
            .frame(minWidth: 80)
            .padding(.horizontal, sliderInset)
            .accessibilityLabel("Trim")
            .accessibilityValue("\(DelayMath.trimText(trimDB)) decibels")

            GroupNumberField(
                displayText: DelayMath.trimText(trimDB),
                unit: "dB",
                width: 74,
                accessibilityLabel: "Edit trim",
                onCommit: { text in
                    guard let db = DelayMath.parseTrim(text) else { return false }
                    onChange(db)
                    return true
                }
            )

            if trailingWidth > 0 {
                Color.clear.frame(width: trailingWidth, height: 1)
            }
        }
    }
}

// MARK: - Mute / solo chips

/// A small lettered toggle ("M", "S") for a member lane.
struct GroupLaneChip: View {
    let title: LocalizedStringKey
    let isOn: Bool
    let tint: Color
    let help: LocalizedStringKey
    var isEnabled: Bool = true
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .foregroundStyle(isOn ? tint : (isHovered ? DesignTokens.Colors.interactiveHover : DesignTokens.Colors.interactiveDefault))
                .frame(width: 22, height: 22)
                .background(RoundedRectangle(cornerRadius: 6).fill(isOn ? tint.opacity(0.18) : Color.clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .rowButtonHover(width: 22, height: 22)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : 0.4)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
