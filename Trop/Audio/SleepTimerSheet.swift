//
//  SleepTimerSheet.swift
//  Trop
//
// Created by lawrence-millard  on 09/11/2026
//

import SwiftUI

struct SleepTimerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsStore) private var settings
    @Bindable private var timer = SleepTimerController.shared

    @State private var selection: Selection

    init() {
        let defaults = SettingsStore.shared
        _selection = State(
            initialValue: Selection(
                totalMinutes: defaults.sleepTimerDefaultMinutes,
                finishCurrentSong: defaults.sleepTimerFinishCurrentSong,
                fadeOut: defaults.sleepTimerFadeOut
            )
        )
    }

    private var savedSelection: Selection {
        Selection(
            totalMinutes: settings.sleepTimerDefaultMinutes,
            finishCurrentSong: settings.sleepTimerFinishCurrentSong,
            fadeOut: settings.sleepTimerFadeOut
        )
    }

    var body: some View {
        NavigationStack {
            ThemedForm {
                if timer.isActive {
                    activeSection
                }

                durationSection
                endOfTrackSection
                optionsSection
                defaultSection
            }
            .navigationTitle("Sleep Timer")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SheetCloseButton { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start") { apply() }
                        .disabled(!selection.isValid)
                }
            }
        }
        .appSheetChrome()
        .onAppear(perform: loadCurrentSelection)
    }

    // MARK: - Sections

    private var activeSection: some View {
        Section {
            LabeledContent("Sleep Timer") {
                Text(timer.statusText)
                    .monospacedDigit()
            }

            Button("Turn Off", role: .destructive) {
                timer.turnOff()
                dismiss()
            }
        }
    }

    private var durationSection: some View {
        Section("Duration") {
            HStack(spacing: 8) {
                wheelColumn("Hour", range: 0..<24, selection: $selection.hours)

                Text(":")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .offset(y: -8)

                wheelColumn("Minute", range: 0..<60, selection: $selection.minutes)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 8, trailing: 12))
        }
    }

    private func wheelColumn(
        _ title: LocalizedStringKey,
        range: Range<Int>,
        selection: Binding<Int>
    ) -> some View {
        VStack(spacing: 2) {
            Picker(title, selection: selection) {
                ForEach(range, id: \.self) { value in
                    Text(String(format: "%02d", value))
                        .font(.title2.monospacedDigit())
                        .tag(value)
                }
            }
            .pickerStyle(.wheel)
            .labelsHidden()
            .frame(maxWidth: .infinity)
            .frame(height: 130)
            .clipped()

            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }

    private var endOfTrackSection: some View {
        Section {
            Button {
                timer.startEndOfTrack(fadeOut: selection.fadeOut)
                dismiss()
            } label: {
                Label("End of Track", systemImage: "music.note")
            }
        }
    }

    private var optionsSection: some View {
        Section("Options") {
            Toggle("Stop at end of current song", isOn: $selection.finishCurrentSong)
            Toggle("Fade out in final minute", isOn: $selection.fadeOut)
        }
    }

    private var defaultSection: some View {
        Section {
            Button(action: saveAsDefault) {
                HStack {
                    Text("Set as default")
                    Spacer()
                    if selection == savedSelection {
                        Image(systemName: "checkmark")
                            .fontWeight(.semibold)
                            .foregroundStyle(settings.accentColor)
                    }
                }
            }
            .disabled(!selection.isValid)

            Button("Reset", action: loadDefaults)
        }
    }

    // MARK: - Actions

    private func loadCurrentSelection() {
        if case .duration(let minutes) = timer.mode {
            selection = Selection(
                totalMinutes: minutes,
                finishCurrentSong: timer.finishCurrentSong,
                fadeOut: timer.fadeOut
            )
        } else {
            loadDefaults()
        }
    }

    private func loadDefaults() {
        selection = savedSelection
    }

    private func saveAsDefault() {
        guard selection.isValid else { return }
        settings.sleepTimerDefaultMinutes = selection.totalMinutes
        settings.sleepTimerFinishCurrentSong = selection.finishCurrentSong
        settings.sleepTimerFadeOut = selection.fadeOut
    }

    private func apply() {
        guard selection.isValid else { return }
        timer.start(
            minutes: selection.totalMinutes,
            finishCurrentSong: selection.finishCurrentSong,
            fadeOut: selection.fadeOut
        )
        dismiss()
    }
}

// MARK: - Selection

private extension SleepTimerSheet {
    struct Selection: Equatable {
        var hours: Int
        var minutes: Int
        var finishCurrentSong: Bool
        var fadeOut: Bool

        init(totalMinutes: Int, finishCurrentSong: Bool, fadeOut: Bool) {
            let clamped = SleepTimerController.clamped(minutes: totalMinutes)
            hours = clamped / 60
            minutes = clamped % 60
            self.finishCurrentSong = finishCurrentSong
            self.fadeOut = fadeOut
        }

        var totalMinutes: Int { hours * 60 + minutes }
        var isValid: Bool { totalMinutes > 0 }
    }
}
