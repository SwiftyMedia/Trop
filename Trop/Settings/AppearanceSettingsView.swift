//
//  AppearanceSettingsView.swift
//  Trop
//
//  Created by 686udjie on 20/08/2026.
//

import SwiftUI

struct AppearanceSettingsView: View {
    @Environment(SettingsStore.self) private var settings

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 14), count: 6)

    var body: some View {
        @Bindable var settings = settings

        ThemedList {
            Section {
                SettingsPickerRow("Theme Mode", icon: "sun.max", selection: $settings.themeMode)
                SettingsToggleRow(
                    "Match Artwork",
                    icon: "paintpalette",
                    // A spring keeps its speed when a quick second tap turns it around
                    isOn: $settings.matchArtwork.animation(.smooth(duration: 0.5))
                )
            } header: {
                Text("Theme")
            } footer: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Choose how the app follows your device appearance.")
                    Text("Match Artwork colors the whole app from the playing song's artwork.")
                }
            }

            Section {
                LazyVGrid(columns: columns, spacing: 14) {
                    ForEach(AccentPreset.all) { preset in
                        Button {
                            settings.accentName = preset.name
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(preset.color)
                                    .frame(width: 34, height: 34)
                                if settings.accentName == preset.name {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 13, weight: .bold))
                                        .foregroundStyle(.white)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(preset.name)
                    }
                }
                .padding(.vertical, 4)
            } header: {
                Text("Accent Color")
            } footer: {
                Text(
                    settings.matchArtwork
                        ? LocalizedStringKey("Used when the artwork has no color.")
                        : LocalizedStringKey("Applies to buttons, highlights, and selected items.")
                )
            }

            Section {
                SettingsPickerRow("Player Background", icon: "photo", selection: $settings.playerBackgroundStyle)
            } header: {
                Text("Player")
            }

            Section {
                SettingsPickerRow("Lyrics Alignment", icon: settings.lyricsAlignment.iconName, selection: $settings.lyricsAlignment)
                Stepper(value: $settings.lyricsFontSize, in: 12...28) {
                    HStack(spacing: 0) {
                        Label("Lyrics Font Size", systemImage: "textformat.size")
                        Text(": \(Int(settings.lyricsFontSize))")
                    }
                }
            } header: {
                Text("Lyrics")
            }

            Section {
                HStack {
                    Picker("Default Tab", selection: $settings.defaultTab) {
                        Text("Home").tag(0)
                        Text("Library").tag(1)
                        Text("Explore").tag(2)
                        Text("Search").tag(3)
                    }
                    .id(settings.accentIdentity)
                    .transition(.identity)
                }
            } header: {
                Text("General")
            }
        }
        .id(settings.accentName)
        .tint(settings.accentColor)
        .navigationTitle("Appearance")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
    }
}
