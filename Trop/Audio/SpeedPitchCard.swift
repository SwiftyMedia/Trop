//
//  SpeedPitchCard.swift
//  Trop
//
//  Created by 686udjie on 21/08/2026.
//

import SwiftUI

/// Song speed and pitch, shown under the equalizer
struct SpeedPitchCard: View {
    @Environment(\.settingsStore) private var settings

    private let player = PlayerController.shared

    var body: some View {
        let isCasting = CastController.shared.isCasting
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 16) {
                header
                speedRow
                pitchRow
                Toggle(
                    "Link Pitch to Speed",
                    isOn: Binding(get: { settings.songSpeedPitchLinked }, set: { player.setSongSpeedPitchLinked($0) })
                )
                .font(.subheadline)
            }
            .padding(16)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color.themed(\.groupedRow, else: Color(.secondarySystemGroupedBackground)))
            )
            .disabled(isCasting)

            note(isCasting: isCasting)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
        }
    }

    // MARK: - Rows

    private var header: some View {
        HStack {
            Text("Speed & Pitch")
                .font(.subheadline.weight(.semibold))
            Spacer()
            Button("Reset") {
                player.setSongSpeed(1)
                player.setSongPitch(0)
            }
            .font(.subheadline)
            .disabled(settings.songPlaybackSpeed == 1 && settings.songPitch == 0)
        }
    }

    private var speedRow: some View {
        let speed = settings.songPlaybackSpeed
        let range = PlayerController.songSpeedRange
        let step = PlayerController.songSpeedStep
        return AdjustRow(
            title: "Speed",
            value: PlaybackSpeedMenu.label(for: speed),
            decrementLabel: "Slower",
            incrementLabel: "Faster",
            canDecrement: speed > range.lowerBound,
            canIncrement: speed < range.upperBound,
            decrement: { player.setSongSpeed(speed - step) },
            increment: { player.setSongSpeed(speed + step) },
            slider: {
                Slider(
                    value: Binding(get: { settings.songPlaybackSpeed }, set: { player.setSongSpeed($0) }),
                    in: range,
                    step: step
                ) {
                    Text("Speed")
                }
            }
        )
    }

    private var pitchRow: some View {
        let linked = settings.songSpeedPitchLinked
        let pitch = settings.songPitch
        // While linked, the semitones the speed makes
        let shown = linked ? 12 * log2(settings.songPlaybackSpeed) : Double(pitch)
        let range = PlayerController.songPitchRange
        return AdjustRow(
            title: "Pitch",
            value: Self.pitchLabel(shown),
            decrementLabel: "Lower",
            incrementLabel: "Higher",
            canDecrement: pitch > range.lowerBound,
            canIncrement: pitch < range.upperBound,
            decrement: { player.setSongPitch(pitch - 1) },
            increment: { player.setSongPitch(pitch + 1) },
            slider: {
                Slider(
                    value: Binding(get: { shown }, set: { player.setSongPitch(Int($0.rounded())) }),
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    step: 1
                ) {
                    Text("Pitch")
                }
            }
        )
        .disabled(linked)
    }

    private func note(isCasting: Bool) -> Text {
        if isCasting { return Text("Not available while casting") }
        let base = settings.songSpeedPitchLinked
            ? Text("Pitch rises and falls with the speed, like a record. Nothing is time-stretched, so the sound stays clean.")
            : Text("Changes how fast songs play without changing their key.")
        // CrossfadeController skips fades unless the speed is 1×
        guard settings.crossfadeSeconds > 0, settings.songPlaybackSpeed != 1 else { return base }
        let crossfade = Text("Crossfade is off until the speed is back to 1×.")
        return Text("\(base) \(crossfade)")
    }

    /// Whole semitones as "+3", others to one decimal as "+3.9"
    private static func pitchLabel(_ semitones: Double) -> String {
        let tenths = (semitones * 10).rounded() / 10
        if tenths == 0 { return "0" }
        if tenths == tenths.rounded() { return String(format: "%+d", Int(tenths)) }
        return String(format: "%+.1f", tenths)
    }
}

/// A name and value above a slider between − and + buttons
private struct AdjustRow<SliderView: View>: View {
    let title: LocalizedStringKey
    let value: String
    let decrementLabel: LocalizedStringKey
    let incrementLabel: LocalizedStringKey
    let canDecrement: Bool
    let canIncrement: Bool
    let decrement: () -> Void
    let increment: () -> Void
    @ViewBuilder let slider: SliderView

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text(title)
                Spacer()
                Text(value)
                    .fontWeight(.semibold)
                    .monospacedDigit()
            }
            .font(.subheadline)
            HStack(spacing: 12) {
                stepButton("minus", label: decrementLabel, enabled: canDecrement, action: decrement)
                slider
                    .accessibilityValue(value)
                stepButton("plus", label: incrementLabel, enabled: canIncrement, action: increment)
            }
        }
    }

    private func stepButton(
        _ icon: String,
        label: LocalizedStringKey,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.footnote.weight(.semibold))
                .frame(width: 32, height: 32)
                .background(Circle().fill(Color(.tertiarySystemFill)))
                // A full-size target around the small circle
                .padding(6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(-6)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}
