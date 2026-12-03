// FineTune/Views/Components/EditVolumeControls.swift
// The volume of a row in edit mode: [speaker][slider][%]. Same components and behaviour as the
// normal rows (mute button, LiquidGlassSlider, EditablePercentage), only the slider is shorter so
// the handle, icon, name and two slots still fit at the compact popup width.
import SwiftUI

extension DesignTokens.Dimensions {
    /// Slider of an edit-mode row (the normal rows use `rowSliderWidth`).
    static let editSliderWidth: CGFloat = 64
}

struct EditVolumeControls: View {
    /// Slider position 0...1, as the normal row shows it.
    let fraction: Double
    let isMuted: Bool
    /// Position the slider returns to when unmuting from 0 % (devices 0.5, apps 1).
    var unmuteFraction: Double = 1
    /// A microphone instead of a speaker (input devices).
    var isInput = false
    var showUnityMarker = false
    let onFraction: (Double) -> Void
    let setMuted: (Bool) -> Void

    @State private var dragOverride: Double?
    @State private var isDragging = false

    private var value: Double { dragOverride ?? fraction }
    private var percentage: Int { Int(round(value * 100)) }
    private var showMutedIcon: Bool { isMuted || percentage == 0 }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { value },
            set: { newValue in
                dragOverride = newValue
                onFraction(newValue)
                if isMuted && newValue > 0 { setMuted(false) }
            }
        )
    }

    private func muteTapped() {
        if showMutedIcon {
            if percentage == 0 { dragOverride = nil; onFraction(unmuteFraction) }
            if isMuted { setMuted(false) }
        } else {
            setMuted(true)
        }
    }

    var body: some View {
        HStack(spacing: DesignTokens.Spacing.sm) {
            if isInput {
                InputMuteButton(isMuted: showMutedIcon, action: muteTapped)
            } else {
                MuteButton(isMuted: showMutedIcon, levelFraction: value, action: muteTapped)
            }

            LiquidGlassSlider(
                value: sliderBinding,
                showUnityMarker: showUnityMarker,
                onEditingChanged: { editing in
                    isDragging = editing
                    if !editing { dragOverride = nil }
                }
            )
            .frame(width: DesignTokens.Dimensions.editSliderWidth)
            .opacity(showMutedIcon ? 0.5 : 1)
            .scrollWheelStep(sliderBinding, in: 0.0...1.0)
            .onChange(of: fraction) { _, new in
                // An outside change (keys, hotkeys) makes a leftover override stale.
                if !isDragging, let o = dragOverride, abs(o - new) > 0.02 { dragOverride = nil }
            }

            EditablePercentage(
                percentage: Binding(
                    get: { percentage },
                    set: { p in
                        dragOverride = nil
                        onFraction(Double(p) / 100)
                        if isMuted && p > 0 { setMuted(false) }
                    }
                ),
                range: 0...100
            )
        }
    }
}
