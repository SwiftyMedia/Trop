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
    /// Pitch while its slider moves; applied once it settles, as each change rebuilds the audio filters
    @State private var draftPitch: Int?

    private let player = PlayerController.shared

    var body: some View {
        NavigationStack {
            Form {
                speedSection
                pitchSection
                Section {
                    Button("Reset") {
                        draftPitch = nil
                        player.setSongSpeed(1)
                        player.setSongPitch(0)
                    }
                    .disabled(settings.songPlaybackSpeed == 1 && settings.songPitch == 0 && draftPitch == nil)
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
        .task(id: draftPitch) {
            guard let draftPitch else { return }
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
            player.setSongPitch(draftPitch)
            self.draftPitch = nil
        }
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
            // CrossfadeController skips fades unless the speed is 1×
            if settings.crossfadeSeconds > 0, speed != 1 {
                Text("Changes how fast songs play without changing their key. Crossfade is off until the speed is back to 1×.")
            } else {
                Text("Changes how fast songs play without changing their key.")
            }
        }
    }

    private var pitchSection: some View {
        let pitch = settings.songPitch
        let shown = draftPitch ?? pitch
        let range = PlayerController.songPitchRange
        return Section {
            AdjustRow(
                value: Self.pitchLabel(shown),
                decrementLabel: "Lower",
                incrementLabel: "Higher",
                canDecrement: shown > range.lowerBound,
                canIncrement: shown < range.upperBound,
                decrement: { setPitchNow(shown - 1) },
                increment: { setPitchNow(shown + 1) }
            )
            Slider(
                value: Binding(get: { Double(draftPitch ?? pitch) }, set: { draftPitch = Int($0.rounded()) }),
                in: Double(range.lowerBound)...Double(range.upperBound),
                step: 1
            ) {
                Text("Pitch")
            } minimumValueLabel: {
                Text(Self.pitchLabel(range.lowerBound))
            } maximumValueLabel: {
                Text(Self.pitchLabel(range.upperBound))
            }
            .accessibilityValue(Self.pitchLabel(shown))
        } header: {
            Text("Pitch")
        } footer: {
            Text("Changes the key in semitones (12 is an octave) without changing the speed.")
        }
    }

    private func setPitchNow(_ semitones: Int) {
        draftPitch = nil
        player.setSongPitch(semitones)
    }

    // MARK: - Labels

    private static func pitchLabel(_ semitones: Int) -> String {
        semitones == 0 ? "0" : String(format: "%+d", semitones)
    }

    /// The menu row's subtitle, such as "1.25× · Pitch +2"
    static func status(speed: Double, pitch: Int) -> String {
        var parts: [String] = []
        if speed != 1 { parts.append(PlaybackSpeedMenu.label(for: speed)) }
        if pitch != 0 {
            parts.append(String(format: NSLocalizedString("Pitch %@", comment: "Speed & Pitch menu row"), pitchLabel(pitch)))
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
