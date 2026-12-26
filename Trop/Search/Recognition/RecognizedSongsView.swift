//
//  RecognizedSongsView.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import GRDB
import SwiftUI

/// Every song recognized so far, the latest first
struct RecognizedSongsView: View {
    /// Closes the sheet around the list before a song plays or a search opens
    let onLeave: () -> Void
    let onSearch: (String) -> Void

    @Environment(SettingsStore.self) private var settings
    @ObservedObject private var router = AppRouter.shared
    @State private var entries: [RecognizedSongEntry]?

    private var days: [(title: String, entries: [RecognizedSongEntry])] {
        Dictionary(grouping: entries ?? []) { Calendar.current.startOfDay(for: $0.recognizedAt) }
            .sorted { $0.key > $1.key }
            .map { (HistoryView.title(for: $0.key), $0.value) }
    }

    var body: some View {
        Group {
            if entries?.isEmpty == true {
                ContentUnavailableView(
                    "No Recognized Songs",
                    systemImage: "waveform",
                    description: Text("Songs you recognize will appear here.")
                )
            } else {
                list
            }
        }
        .themedBackground(grouped: true)
        .navigationTitle("Recognized Songs")
        .navigationBarTitleDisplayMode(.inline)
        .task { await observeEntries() }
        // A similar song picked in a row's menu opens the player, which the sheet would cover
        .onChange(of: router.playerExpandToken) { onLeave() }
    }

    private var list: some View {
        List {
            ForEach(days, id: \.title) { day in
                Section {
                    ForEach(day.entries) { entry in
                        row(entry)
                            .listRowInsets(EdgeInsets())
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.clear)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(role: .destructive) {
                                    Task { await delete(entry) }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                            }
                    }
                } header: {
                    HistoryDayHeader(title: day.title)
                }
            }
        }
        .listStyle(.plain)
    }

    @ViewBuilder
    private func row(_ entry: RecognizedSongEntry) -> some View {
        if let song = entry.song {
            SongRowView(song: song, onTap: {
                onLeave()
                PlaybackQueue.playSingleWithRadio(song, log: Log.recognition)
            }, onNavigate: { route in
                onLeave()
                router.open(route)
            })
        } else {
            searchRow(entry)
        }
    }

    /// A song that wasn't clearly on YouTube Music opens the search instead of playing something else
    private func searchRow(_ entry: RecognizedSongEntry) -> some View {
        Button {
            onLeave()
            onSearch("\(entry.title) \(entry.artist)")
        } label: {
            HStack(spacing: DesignTokens.rowSpacing) {
                AsyncImageView(url: entry.coverUrl)
                    .frame(width: DesignTokens.thumbSmall, height: DesignTokens.thumbSmall)
                    .clipShape(RoundedRectangle(cornerRadius: DesignTokens.thumbRadius, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.title)
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Text(entry.artist)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                Spacer()
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(settings.accentColor)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Show Search Results")
            }
            .padding(.horizontal, DesignTokens.screenHPadding)
            .padding(.vertical, DesignTokens.rowVPadding)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Storage

    /// Follows the database, as a song can be recognized while the list is open
    private func observeEntries() async {
        do {
            let songs = try await DatabaseService.shared.observeAll(
                RecognizedSongEntry.self,
                sql: "SELECT * FROM recognized_song ORDER BY recognized_at DESC"
            )
            for try await latest in songs { entries = latest }
        } catch {
            Log.recognition.error("Loading the recognized songs failed: \(error)")
        }
    }

    private func delete(_ entry: RecognizedSongEntry) async {
        do {
            try await DatabaseService.shared.delete(entry)
        } catch {
            Log.recognition.error("Deleting a recognized song failed: \(error)")
        }
    }
}
