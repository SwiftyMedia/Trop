//
//  HistoryView.swift
//  Trop
//
//  Created by 686udjie on 13/07/2026.
//

import SwiftUI

struct HistoryScreenView: View {
    @State private var viewModel = HistoryView()
    @State private var isSelecting = false
    @State private var selectedEvents: Set<Event> = []

    private var displayableSections: [(title: String, entries: [DatabaseService.HistoryEntry])] {
        viewModel.groupedEntries.filter { !$0.entries.isEmpty }
    }

    private var allEvents: [Event] {
        displayableSections.flatMap(\.entries).map(\.event)
    }

    private var allDisplayableSongs: [SongItem] {
        displayableSections.flatMap(\.entries).map { Self.song(for: $0) }
    }

    /// Selected songs in list order
    private var selectedSongs: [SongItem] {
        displayableSections.flatMap(\.entries)
            .filter { selectedEvents.contains($0.event) }
            .map { Self.song(for: $0) }
    }

    private static func song(for entry: DatabaseService.HistoryEntry) -> SongItem {
        if let entity = entry.song {
            return SongItem(entity: entity)
        }
        return SongItem(
            videoId: entry.event.songId,
            title: entry.event.songId,
            artists: [],
            album: nil,
            albumId: nil,
            duration: 0,
            thumbnailUrl: ArtworkURLs.fallback(for: entry.event.songId),
            isExplicit: false,
            playlistId: nil
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Source", selection: $viewModel.source) {
                ForEach(HistorySource.allCases, id: \.self) { source in
                    Text(source.rawValue).tag(source)
                }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            Group {
                if viewModel.isLoading {
                    LoadingStateView("Loading history...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if viewModel.source == .local {
                    localHistoryContent
                } else {
                    remoteHistoryContent
                }
            }
            .frame(maxHeight: .infinity)
        }
        .navigationTitle(isSelecting ? SelectionTitle.text(count: selectedEvents.count) : Text("History"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isSelecting {
                SelectionTopBarItems(selection: $selectedEvents, selectableIDs: allEvents, onDone: endSelecting)
            }
        }
        .songSelectionToolbar(
            isSelecting: isSelecting,
            songs: selectedSongs,
            removeTitle: "Remove from History",
            onRemove: deleteSelected,
            onFinish: endSelecting
        )
        .onChange(of: viewModel.source) { _, newSource in
            if isSelecting {
                endSelecting()
            }
            if newSource == .remote {
                Task { await viewModel.loadRemote() }
            }
        }
        .task { await viewModel.load() }
    }

    private func startSelecting() {
        guard viewModel.source == .local, !displayableSections.isEmpty else { return }
        withAnimation(SelectionAnimation.swap) {
            selectedEvents.removeAll()
            isSelecting = true
        }
    }

    private func endSelecting() {
        withAnimation(SelectionAnimation.swap) {
            isSelecting = false
            selectedEvents.removeAll()
        }
    }

    private func deleteSelected() {
        let events = Array(selectedEvents)
        endSelecting()
        guard !events.isEmpty else { return }
        Task { await viewModel.deleteEvents(events) }
    }

    // MARK: - Local

    private var localHistoryContent: some View {
        Group {
            if displayableSections.isEmpty {
                ContentUnavailableView(
                    "No History",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Songs you play will appear here.")
                )
            } else {
                localList
            }
        }
    }

    private var localList: some View {
        List {
            ForEach(displayableSections.indices, id: \.self) { sectionIndex in
                let section = displayableSections[sectionIndex]
                Section {
                    ForEach(section.entries, id: \.event) { entry in
                        localRow(entry)
                            .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                            .listRowSeparator(.hidden)
                            // Plain rows are opaque; clear lets the screen's background, themed or not, show
                            .listRowBackground(Color.clear)
                    }
                } header: {
                    Text(LocalizedStringKey(section.title))
                        .font(.title3)
                        .fontWeight(.bold)
                        .foregroundColor(.primary)
                        .textCase(nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .listStyle(.plain)
        .miniPlayerTracksScroll()
        .twoFingerSelection(
            order: allEvents,
            selection: $selectedEvents,
            isSelecting: isSelecting,
            onBegin: startSelecting
        )
    }

    @ViewBuilder
    private func localRow(_ entry: DatabaseService.HistoryEntry) -> some View {
        let song = Self.song(for: entry)
        if isSelecting {
            SelectableRow(
                isSelected: selectedEvents.contains(entry.event),
                onToggle: { selectedEvents.toggle(entry.event) },
                content: { SongRowView(song: song, onTap: {}) }
            )
            .selectionRowFrame(entry.event)
        } else {
            SongRowView(song: song, onTap: {
                PlaybackQueue.play(song, in: allDisplayableSongs, log: Log.historyView, context: "History play")
            })
            .selectionRowFrame(entry.event)
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) {
                    Task { await viewModel.deleteEvents([entry.event]) }
                } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }

    // MARK: - Remote

    private var remoteHistoryContent: some View {
        Group {
            if viewModel.isRemoteLoading {
                LoadingStateView("Loading history...")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let error = viewModel.remoteError {
                ContentUnavailableView(
                    "Couldn't load history",
                    systemImage: "exclamationmark.circle",
                    description: Text(error.localizedDescription)
                )
            } else if viewModel.remoteSections.isEmpty {
                ContentUnavailableView(
                    "No History",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Sign in to see your YouTube Music history.")
                )
            } else {
                remoteList
            }
        }
    }

    private var remoteList: some View {
        List {
            ForEach(viewModel.remoteSections.indices, id: \.self) { sectionIndex in
                let section = viewModel.remoteSections[sectionIndex]
                Section {
                    ForEach(section.songs, id: \.videoId) { song in
                        SongRowView(song: song, onTap: {
                            PlaybackQueue.play(song, in: section.songs, log: Log.historyView, context: "History play")
                        })
                        .listRowInsets(EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)
                    }
                } header: {
                    Text(LocalizedStringKey(section.title))
                        .font(.title3)
                        .fontWeight(.bold)
                        .foregroundColor(.primary)
                        .textCase(nil)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .listStyle(.plain)
        .miniPlayerTracksScroll()
    }

}
