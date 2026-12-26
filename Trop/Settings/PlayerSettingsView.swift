//
//  PlayerSettingsView.swift
//  Trop
//
//  Created by 686udjie on 20/08/2026.
//

import SwiftUI

struct PlayerSettingsView: View {
    @Environment(\.settingsStore) private var settings

    var body: some View {
        @Bindable var settings = settings

        ThemedList {
            Section {
                SettingsNavigationRow("Equalizer", icon: "slider.vertical.3") {
                    EqualizerView()
                }
            } header: {
                Text("Equalizer")
            } footer: {
                Text("Adjust the sound with presets or a custom curve.")
            }

            Section {
                SettingsPickerRow("Audio Quality", icon: "waveform", selection: $settings.audioQuality)
                SettingsToggleRow("Audio Normalization", icon: "speaker.wave.2", isOn: $settings.audioNormalization)
                SettingsToggleRow("Gapless Playback", icon: "arrow.right.arrow.left", isOn: $settings.gaplessPlayback)
            } header: {
                Text("Audio")
            }

            Section {
                SettingsNavigationRow("TV Sign-In", icon: "tv") {
                    TVSignInView()
                }
            } footer: {
                Text("For YouTube Premium audio quality.")
            }

            Section {
                CrossfadeSliderRow(seconds: $settings.crossfadeSeconds)
                if settings.crossfadeSeconds > 0 {
                    SettingsToggleRow("Smart Transitions", icon: "wand.and.stars", isOn: $settings.crossfadeSmart)
                    if settings.crossfadeSmart {
                        SettingsToggleRow("Match Beats", icon: "metronome", isOn: $settings.crossfadeMatchBeats)
                    }
                    SettingsToggleRow(
                        "Keep Albums Gapless",
                        icon: "square.stack",
                        isOn: $settings.crossfadeKeepAlbumsGapless
                    )
                }
            } header: {
                Text("Crossfade")
            } footer: {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Fades each song into the next. Keep Albums Gapless skips the fade between songs from one album.")
                    if settings.crossfadeSeconds > 0 {
                        Text("Smart Transitions skips silence and fits each fade to how the songs end and start, up to the length you set.")
                        if settings.crossfadeSmart {
                            Text("Match Beats brings songs of similar tempo into time with each other while they overlap.")
                        }
                    }
                }
            }

            Section {
                SettingsToggleRow("Autoplay Similar", icon: "infinity", isOn: $settings.autoplaySimilar)
                SettingsToggleRow("Persist Queue", icon: "clock.arrow.circlepath", isOn: $settings.persistQueue)
            } header: {
                Text("Queue")
            } footer: {
                Text("Persist Queue restores your queue, shuffle, and repeat state when the app relaunches.")
            }

            Section {
                SettingsToggleRow("Swipe Artwork to Skip", icon: "hand.draw", isOn: $settings.artworkSwipeNavigation)
            } header: {
                Text("Gestures")
            } footer: {
                Text("Swipe left or right on the artwork in the full player to play the next or previous song.")
            }
        }
        .navigationTitle("Player")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
    }
}

/// Crossfade length, 0 (off) to 12 seconds
private struct CrossfadeSliderRow: View {
    @Binding var seconds: Double

    private var valueText: String {
        seconds < 1
            ? String(localized: "Off")
            : String(format: String(localized: "%lld s"), Int(seconds))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Crossfade", systemImage: "wave.3.right")
                Spacer()
                Text(valueText)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Slider(value: $seconds, in: 0...12, step: 1) {
                Text("Crossfade")
            } minimumValueLabel: {
                Text("0")
            } maximumValueLabel: {
                Text("12")
            }
            .accessibilityValue(valueText)
        }
        .padding(.vertical, 4)
    }
}
