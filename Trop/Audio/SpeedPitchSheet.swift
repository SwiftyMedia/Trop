//
//  SpeedPitchSheet.swift
//  Trop
//
//  Created by 686udjie on 21/08/2026.
//

import SwiftUI

/// Song speed and pitch, opened from the player's menu
struct SpeedPitchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsStore) private var settings

    private let player = PlayerController.shared

    var body: some View {
        NavigationStack {
            ThemedForm {
                speedSection
                pitchSection
                linkSection
                Section {
                    Button("Reset") {
                        player.setSongSpeed(1)
                        player.setSongPitch(0)
                    }
                    .disabled(settings.songPlaybackSpeed == 1 && settings.songPitch == 0)
                }
            }
            .navigationTitle("Speed & Pitch")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton { dismiss() }
                }
            }
        }
        .appSheetChrome()
    }

    // MARK: - Sections

    private var speedSection: some View {
        let speed = settings.songPlaybackSpeed
        let range = PlayerController.songSpeedRange
        let step = PlayerController.songSpeedStep
        return Section {
            AdjustRow(
                value: PlaybackSpeedMenu.label(for: speed),
                decrementLabel: "Slower",
                incrementLabel: "Faster",
                canDecrement: speed > range.lowerBound,
                canIncrement: speed < range.upperBound,
                decrement: { player.setSongSpeed(speed - step) },
                increment: { player.setSongSpeed(speed + step) }
            )
            Slider(
                value: Binding(get: { settings.songPlaybackSpeed }, set: { player.setSongSpeed($0) }),
                in: range,
                step: step
            ) {
                Text("Speed")
            } minimumValueLabel: {
                Text(PlaybackSpeedMenu.label(for: range.lowerBound))
            } maximumValueLabel: {
                Text(PlaybackSpeedMenu.label(for: range.upperBound))
            }
            .accessibilityValue(PlaybackSpeedMenu.label(for: speed))
        } header: {
            Text("Speed")
        } footer: {
            speedFooter(speed: speed)
        }
    }

    private func speedFooter(speed: Double) -> Text {
        let base = settings.songSpeedPitchLinked
            ? Text("Changes how fast songs play. The key moves with it.")
            : Text("Changes how fast songs play without changing their key.")
        // CrossfadeController skips fades unless the speed is 1×
        guard settings.crossfadeSeconds > 0, speed != 1 else { return base }
        let note = Text("Crossfade is off until the speed is back to 1×.")
        return Text("\(base) \(note)")
    }

    private var linkSection: some View {
        Section {
            Toggle(
                "Link Pitch to Speed",
                isOn: Binding(get: { settings.songSpeedPitchLinked }, set: { player.setSongSpeedPitchLinked($0) })
            )
        } footer: {
            Text("Pitch rises and falls with the speed, like a record. Nothing is time-stretched, so the sound stays clean.")
        }
    }

    private var pitchSection: some View {
        let linked = settings.songSpeedPitchLinked
        let pitch = settings.songPitch
        let shown = Self.shownSemitones(speed: settings.songPlaybackSpeed, pitch: pitch, linked: linked)
        let range = PlayerController.songPitchRange
        return Section {
            AdjustRow(
                value: Self.pitchLabel(shown),
                decrementLabel: "Lower",
                incrementLabel: "Higher",
                canDecrement: !linked && pitch > range.lowerBound,
                canIncrement: !linked && pitch < range.upperBound,
                decrement: { player.setSongPitch(pitch - 1) },
                increment: { player.setSongPitch(pitch + 1) }
            )
            Slider(
                value: Binding(get: { shown }, set: { player.setSongPitch(Int($0.rounded())) }),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            ) {
                Text("Pitch")
            } minimumValueLabel: {
                Text(Self.pitchLabel(Double(range.lowerBound)))
            } maximumValueLabel: {
                Text(Self.pitchLabel(Double(range.upperBound)))
            }
            .disabled(linked)
            .accessibilityValue(Self.pitchLabel(shown))
        } header: {
            Text("Pitch")
        } footer: {
            if linked {
                Text("Follows the speed while Link Pitch to Speed is on.")
            } else {
                Text("Changes the key in semitones (12 is an octave) without changing the speed.")
            }
        }
    }

    // MARK: - Labels

    /// Semitones heard: the saved pitch, or the one the speed makes while linked
    private static func shownSemitones(speed: Double, pitch: Int, linked: Bool) -> Double {
        linked ? 12 * log2(speed) : Double(pitch)
    }

    /// Whole semitones as "+3", others to one decimal as "+3.9"
    private static func pitchLabel(_ semitones: Double) -> String {
        let tenths = (semitones * 10).rounded() / 10
        if tenths == 0 { return "0" }
        if tenths == tenths.rounded() { return String(format: "%+d", Int(tenths)) }
        return String(format: "%+.1f", tenths)
    }

    /// The menu row's subtitle, such as "1.25× · Pitch +2"
    static func status(speed: Double, pitch: Int, linked: Bool) -> String {
        var parts: [String] = []
        if speed != 1 { parts.append(PlaybackSpeedMenu.label(for: speed)) }
        let semitones = shownSemitones(speed: speed, pitch: pitch, linked: linked)
        if pitchLabel(semitones) != "0" {
            parts.append(String(format: NSLocalizedString("Pitch %@", comment: "Speed & Pitch menu row"), pitchLabel(semitones)))
        }
        return parts.isEmpty ? NSLocalizedString("Normal", comment: "Speed & Pitch menu row") : parts.joined(separator: " · ")
    }
}

/// A value between − and + buttons
private struct AdjustRow: View {
    let value: String
    let decrementLabel: LocalizedStringKey
    let incrementLabel: LocalizedStringKey
    let canDecrement: Bool
    let canIncrement: Bool
    let decrement: () -> Void
    let increment: () -> Void

    var body: some View {
        HStack {
            stepButton("minus", label: decrementLabel, enabled: canDecrement, action: decrement)
            Spacer()
            Text(value)
                .font(.title.weight(.semibold).monospacedDigit())
            Spacer()
            stepButton("plus", label: incrementLabel, enabled: canIncrement, action: increment)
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
                .font(.body.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(Circle().fill(Color(.tertiarySystemFill)))
        }
        // Borderless so each button in the row takes its own taps
        .buttonStyle(.borderless)
        .disabled(!enabled)
        .accessibilityLabel(label)
    }
}
