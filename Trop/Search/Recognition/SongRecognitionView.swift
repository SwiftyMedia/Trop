//
//  SongRecognitionView.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import SwiftUI

/// Sheet that listens to a song playing nearby and offers to play it
struct SongRecognitionView: View {
    /// Runs a normal search, for when the song isn't clearly on YouTube Music
    let onSearch: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @Environment(SettingsStore.self) private var settings
    @State private var recognizer = SongRecognizer()
    /// Raised by Retry to start another run
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        SheetCloseButton { dismiss() }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        NavigationLink {
                            recognizedSongs
                        } label: {
                            Image(systemName: "clock.arrow.circlepath")
                        }
                        .accessibilityLabel("Recognized Songs")
                    }
                }
        }
        .appSheetChrome()
        .task(id: attempt) { await recognizer.run() }
        .onDisappear { recognizer.cancel() }
    }

    private var recognizedSongs: some View {
        RecognizedSongsView(
            onLeave: {
                // Gives the sound back first, so the song from the list isn't replaced by the one that was paused
                recognizer.cancel()
                dismiss()
            },
            onSearch: onSearch
        )
    }

    @ViewBuilder
    private var content: some View {
        switch recognizer.phase {
        case .starting:
            ProgressView()
        case .listening:
            listeningView
        case .matched(let song, let lookup):
            matchView(song, lookup)
        case .noMatch:
            messageView(
                systemImage: "waveform.slash",
                description: recognizer.isQuiet ? "Play it out loud, not in headphones." : "Move closer to the music and try again."
            )
        case .microphoneOff:
            microphoneOffView
        case .offline:
            messageView(systemImage: "wifi.slash", description: "Connect to the internet to recognize songs.")
        case .busy:
            messageView(systemImage: "hourglass", description: "Wait a minute, then try again.")
        case .stopped:
            messageView(systemImage: "mic.slash", description: "A call or music in Trop took over the sound.")
        case .failed:
            messageView(systemImage: "exclamationmark.triangle", description: "Something went wrong. Try again.")
        }
    }

    // MARK: - Listening

    private var listeningView: some View {
        VStack(spacing: 24) {
            Image(systemName: "waveform")
                .font(.system(size: 56, weight: .semibold))
                .foregroundStyle(settings.accentColor)
                .symbolEffect(.variableColor.iterative, options: .repeating)
                .frame(width: 144, height: 144)
                .background(Circle().fill(settings.accentColor.opacity(0.15)))
                .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(recognizer.isQuiet ? "Can't Hear Any Music" : "Listening…")
                    .font(.title2.bold())
                Text(
                    recognizer.isQuiet
                        ? "Play it out loud, not in headphones."
                        : "Hold your device near the music. You can leave Trop while it listens."
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .padding(DesignTokens.screenHPadding)
    }

    // MARK: - Match

    private func matchView(_ song: RecognizedSong, _ lookup: SongRecognizer.Lookup) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                AsyncImageView(url: song.coverUrl)
                    .frame(width: 168, height: 168)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.tileRadius, style: .continuous))
                    .accessibilityHidden(true)
                VStack(spacing: 4) {
                    Text(song.title)
                        .font(.title3.bold())
                    Text(song.artist)
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                matchActions(song, lookup)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 16)
            .frame(maxWidth: .infinity)
        }
        .scrollBounceBehavior(.basedOnSize)
    }

    @ViewBuilder
    private func matchActions(_ song: RecognizedSong, _ lookup: SongRecognizer.Lookup) -> some View {
        switch lookup {
        case .searching:
            ProgressView()
                .frame(minHeight: 50)
        case .found(let match):
            VStack(spacing: 12) {
                if !match.isExact { closestVersion(match.song) }
                Button {
                    dismiss()
                    PlaybackQueue.playSingleWithRadio(match.song, log: Log.recognition)
                } label: {
                    Label("Play Song", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                if !match.isExact {
                    searchButton(song)
                        .buttonStyle(.bordered)
                }
            }
            .controlSize(.large)
        case .unclear:
            VStack(spacing: 12) {
                Text("This exact song wasn't found on YouTube Music.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                searchButton(song)
                    .buttonStyle(.borderedProminent)
            }
            .controlSize(.large)
        }
    }

    private func closestVersion(_ song: SongItem) -> some View {
        VStack(spacing: 2) {
            Text("Closest version on YouTube Music")
                .foregroundStyle(.secondary)
            Text(verbatim: "\(song.title) • \(song.artists.map(\.name).joined(separator: ", "))")
        }
        .font(.footnote)
        .multilineTextAlignment(.center)
    }

    private func searchButton(_ song: RecognizedSong) -> some View {
        Button {
            dismiss()
            onSearch(song.searchQuery)
        } label: {
            Label("Show Search Results", systemImage: "magnifyingglass")
                .frame(maxWidth: .infinity)
        }
    }

    // MARK: - Messages

    private var microphoneOffView: some View {
        ContentUnavailableView {
            Label("Microphone Access Is Off", systemImage: "mic.slash")
        } description: {
            Text("Allow the microphone in Settings to recognize songs playing nearby.")
        } actions: {
            Button("Open Settings") {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                openURL(url)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private func messageView(systemImage: String, description: LocalizedStringKey) -> some View {
        ContentUnavailableView {
            Label(recognizer.phase.title, systemImage: systemImage)
        } description: {
            Text(description)
        } actions: {
            Button("Retry") { attempt += 1 }
                .buttonStyle(.borderedProminent)
        }
    }
}
