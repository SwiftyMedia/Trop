//
//  QueueView.swift
//  Trop
//
//  Created by 686udjie on 16/07/2026.
//

import SwiftUI

struct QueueView: View {
    @Environment(\.settingsStore) private var settings
    private let np = NowPlaying.shared
    private let player = PlayerController.shared
    @ObservedObject private var likeStore = LikeStore.shared

    @Binding var showQueue: Bool
    @Binding var isShuffleOn: Bool
    @Binding var isRepeatOn: Bool
    let pendingRoute: Binding<DetailRoute?>
    /// Artwork, title and buttons morph into the header
    /// Video layout: no header, own transport
    let morphNamespace: Namespace.ID
    var isVideoMode: Bool = false
    var onSelectingChange: ((Bool) -> Void)?
    var onListFrameChange: ((CGRect) -> Void)?

    @State private var showSongMenu = false
    @State private var isScrolling = false
    @State private var isSelecting = false
    @State private var selection: Set<Int> = []
    @State private var listRevealed = false

    private var selectedSongs: [SongItem] {
        selection.sorted().compactMap { np.queueSongs.indices.contains($0) ? np.queueSongs[$0] : nil }
    }

    var body: some View {
        queueContent
            .simultaneousGesture(backSwipeGesture)
            .onChange(of: isSelecting) { _, newValue in onSelectingChange?(newValue) }
            // Select mode ends with the view, however it goes
            .onDisappear { onSelectingChange?(false) }
            .onAppear {
                // List rises in behind the header
                withAnimation(.playerQueueMorph.delay(0.06)) { listRevealed = true }
            }
    }

    /// Offset and fade while the pills and list rise in
    private var revealOffset: CGFloat { listRevealed || isVideoMode ? 0 : 48 }
    private var revealOpacity: Double { listRevealed || isVideoMode ? 1 : 0 }

    /// The queue as list rows. A queue can hold the same song twice, so a
    /// row's id is its videoId plus which copy it is: with the videoId alone
    /// SwiftUI couldn't tell the copies apart and stopped updating rows (the
    /// current-song highlight stayed on the previous track after a skip).
    private var queueEntries: [QueueEntry] {
        var copies: [String: Int] = [:]
        return np.queueSongs.enumerated().map { index, song in
            let copy = copies[song.videoId, default: 0]
            copies[song.videoId] = copy + 1
            return QueueEntry(index: index, song: song, id: "\(song.videoId)#\(copy)")
        }
    }

    private var backSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 16)
            .onChanged { _ in
                // Disable swipe if we're actively scrolling the list
                guard !isScrolling else { return }
            }
            .onEnded { value in
                let isHorizontal = abs(value.translation.width) > abs(value.translation.height)
                guard value.startLocation.x <= 28,
                      isHorizontal,
                      value.translation.width > 80,
                      !isScrolling else { return }
                withAnimation(isVideoMode ? .easeInOut(duration: 0.3) : .playerQueueMorph) {
                    if isVideoMode { np.leaveVideoMode() }
                    showQueue = false
                }
            }
    }

    // MARK: - Queue Content

    private var queueContent: some View {
        VStack(spacing: 0) {
            if !isVideoMode {
                queueHeader
                    .padding(.horizontal, 20)
                playbackPillsRow
                    .offset(y: revealOffset)
                    .opacity(revealOpacity)
            }

            queueListHeaderRow
                .offset(y: revealOffset)
                .opacity(revealOpacity)

            ScrollViewReader { proxy in
                List {
                    if np.queueSongs.isEmpty {
                        emptyQueueRow
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    } else {
                        if isSelecting {
                            ForEach(queueEntries) { entry in
                                selectableQueueRow(entry)
                            }
                        } else {
                            ForEach(queueEntries) { entry in
                                queueRow(song: entry.song, index: entry.index)
                            }
                            .onMove(perform: np.moveQueueSongs)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.colorScheme, .dark)
                .scrollIndicators(.hidden)
                .layoutPriority(1)
                .mask {
                    // Rows fade out above the scrubber instead of being cut off
                    VStack(spacing: 0) {
                        Color.white
                        LinearGradient(colors: [.white, .white.opacity(0)], startPoint: .top, endPoint: .bottom)
                            .frame(height: isVideoMode ? 0 : 28)
                    }
                }
                .offset(y: revealOffset)
                .opacity(revealOpacity)
                .onScrollPhaseChange { _, newPhase in
                    isScrolling = (newPhase == .tracking || newPhase == .interacting)
                }
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { onListFrameChange?($0) }
                .twoFingerSelection(
                    order: queueEntries.map(\.index),
                    selection: $selection,
                    isSelecting: isSelecting,
                    canSelect: { $0 != np.queueIndex },
                    onBegin: startSelecting
                )
                .onAppear {
                    let entries = queueEntries
                    if entries.indices.contains(np.queueIndex) {
                        proxy.scrollTo(entries[np.queueIndex].id, anchor: .center)
                    }
                }
            }

            if isSelecting {
                SongSelectionActionBar(
                    songs: selectedSongs,
                    removeTitle: "Remove",
                    onRemove: {
                        withAnimation(.spring(response: 0.3)) { np.removeQueueEntries(selection) }
                        endSelecting()
                    },
                    onFinish: endSelecting,
                    playNextAction: { np.moveQueueEntriesNext(selection) }
                )
                .environment(\.colorScheme, .dark)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if isVideoMode {
                playbackPillsRow
                PlayerTransportAirPlayFooter(
                    isPlaying: np.isPlaying,
                    hasPrevious: np.hasPrevious,
                    hasNext: np.hasNext,
                    onPrevious: { np.playPrevious() },
                    onPlayPause: { player.togglePlayPause() },
                    onNext: { np.playNext() }
                )
            }
        }
    }

    // MARK: - Queue Header

    private var queueHeader: some View {
        HStack(spacing: 12) {
            // The player's artwork lands here
            Color.clear
                .frame(width: 64, height: 64)
                .matchedGeometryEffect(id: QueueMorphID.queueArtwork, in: morphNamespace)

            PlayerTitleBlock(title: np.title, artist: np.displayArtist)
                .matchedGeometryEffect(id: QueueMorphID.title, in: morphNamespace, properties: .position, anchor: .leading)

            Spacer()

            if let song = np.queueSongs.indices.contains(np.queueIndex) ? np.queueSongs[np.queueIndex] : nil {
                HStack(spacing: 8) {
                    PlayerLikeButton(isLiked: likeStore.isLiked(videoId: song.videoId)) {
                        Task { await likeStore.toggle(song: song) }
                    }
                    PlayerOptionsButton {
                        showSongMenu = true
                    }
                }
                .matchedGeometryEffect(id: QueueMorphID.actions, in: morphNamespace, properties: .position, anchor: .trailing)
                .sheet(isPresented: $showSongMenu) {
                    SongMenuSheet(
                        song: song,
                        onNavigate: { pendingRoute.wrappedValue = $0 }
                    )
                }
            }
        }
        .padding(.top, 12)
        .padding(.bottom, 8)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(.playerQueueMorph) {
                showQueue = false
            }
        }
    }

    // MARK: - Queue Sub-Views

    private var playbackPillsRow: some View {
        HStack(spacing: 8) {
            pillButton(isOn: $isShuffleOn, icon: "shuffle") {
                if isShuffleOn {
                    np.shuffleQueue()
                } else {
                    np.disableShuffle()
                }
            }
            pillButton(isOn: $isRepeatOn, icon: "repeat")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private func pillButton(isOn: Binding<Bool>, icon: String, action: (() -> Void)? = nil) -> some View {
        Button {
            isOn.wrappedValue.toggle()
            action?()
        } label: {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 34)
                .background(
                    Capsule()
                        .fill(isOn.wrappedValue ? .white.opacity(0.15) : .white.opacity(0.07))
                )
        }
    }

    private var queueListHeaderRow: some View {
        HStack {
            Text("Queue")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .textCase(.uppercase)

            Spacer()

            if isSelecting, !np.queueSongs.isEmpty {
                let all = Set(np.queueSongs.indices).subtracting([np.queueIndex])
                let allSelected = !all.isEmpty && all.isSubset(of: selection)
                Button(allSelected ? "Deselect All" : "Select All") {
                    selection = allSelected ? [] : all
                }
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.8))
                .padding(.trailing, 12)

                Button(role: .confirm, action: endSelecting) {
                    Image(systemName: "checkmark")
                        .font(.subheadline.weight(.semibold))
                        .frame(width: 22, height: 22)
                }
                .buttonStyle(.glassProminent)
                .buttonBorderShape(.circle)
                .tint(settings.accentColor)
                .accessibilityLabel("Done")
                .transition(.scale.combined(with: .opacity))
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 8)
    }

    private var emptyQueueRow: some View {
        HStack {
            Spacer()
            Text("Queue is empty")
                .font(.subheadline)
                .foregroundStyle(.white.opacity(0.4))
            Spacer()
        }
        .padding(.vertical, 24)
    }

    // MARK: - Actions

    private func queueRow(song: SongItem, index: Int) -> some View {
        let isCurrent = index == np.queueIndex

        return Button {
            np.playQueueEntry(at: index)
        } label: {
            QueueSongRow(
                song: song,
                isCurrent: isCurrent,
                isPlayed: index < np.queueIndex
            )
        }
        .buttonStyle(.plain)
        .selectionRowFrame(index)
        .listRowInsets(EdgeInsets())
        .listRowBackground(
            Group {
                if isCurrent {
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color.white.opacity(0.08))
                        .padding(.horizontal, 12)
                }
            }
        )
        .listRowSeparator(.hidden)
        .onDrag {
            NSItemProvider(object: song.videoId as NSString)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                withAnimation(.spring(response: 0.3)) {
                    removeSong(at: index)
                }
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
    }

    private func selectableQueueRow(_ entry: QueueEntry) -> some View {
        let isCurrent = entry.index == np.queueIndex
        return SelectableRow(
            isSelected: selection.contains(entry.index),
            onToggle: {
                // The playing entry can't be moved or removed
                guard !isCurrent else { return }
                if selection.contains(entry.index) {
                    selection.remove(entry.index)
                } else {
                    selection.insert(entry.index)
                }
            },
            content: {
                QueueSongRow(song: entry.song, isCurrent: isCurrent, isPlayed: entry.index < np.queueIndex)
            }
        )
        .opacity(isCurrent ? 0.5 : 1)
        .selectionRowFrame(entry.index)
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func startSelecting() {
        guard !np.queueSongs.isEmpty else { return }
        withAnimation(SelectionAnimation.swap) {
            selection = []
            isSelecting = true
        }
    }

    private func endSelecting() {
        withAnimation(SelectionAnimation.swap) {
            isSelecting = false
            selection = []
        }
    }

    private func removeSong(at index: Int) {
        guard np.queueSongs.indices.contains(index) else { return }
        let wasCurrent = index == np.queueIndex
        np.queueSongs.remove(at: index)
        if wasCurrent {
            if np.queueSongs.isEmpty {
                np.queueIndex = 0
                np.isPlaying = false
                np.persistQueueState()
                Task { @MainActor in PlayerController.shared.setPaused(true) }
                return
            }
            let nextIndex = min(index, np.queueSongs.count - 1)
            np.queueIndex = nextIndex
            let song = np.queueSongs[nextIndex]
            np.update(with: song)
            loggedTask(Log.nowPlaying, "removeSong auto-play failed") {
                try await PlaybackManager.shared.resolveAndPlay(videoId: song.videoId)
            }
        } else {
            // The entries after the removed one, the current one included,
            // move up by one. Tracked by position: repairing by videoId alone
            // could land on another copy of the current song.
            if index < np.queueIndex { np.queueIndex -= 1 }
            np.repairQueueIndex()
        }
        np.persistQueueState()
    }
}

private struct QueueEntry: Identifiable {
    let index: Int
    let song: SongItem
    let id: String
}

// MARK: - Queue Song Row

struct QueueSongRow: View {
    let song: SongItem
    var isCurrent = false
    var isPlayed = false
    @Environment(\.isRowSelectionActive) private var isRowSelectionActive
    @Environment(\.isRowSelected) private var isRowSelected

    var body: some View {
        HStack(spacing: 12) {
            AsyncImageView(url: song.thumbnailUrl)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .opacity(isPlayed && !isRowSelectionActive ? 0.5 : 1)
                .selectionDimmedArtwork(active: isRowSelectionActive, selected: isRowSelected)

            VStack(alignment: .leading, spacing: 2) {
                MarqueeText(
                    text: song.title,
                    font: .subheadline.weight(isCurrent ? .semibold : .medium),
                    frameHeight: 20,
                    textColor: titleColor
                )

                let artistStr = song.artists.map(\.name).joined(separator: ", ")
                if !artistStr.isEmpty {
                    Text(artistStr)
                        .font(.caption)
                        .foregroundStyle(.white.opacity(isPlayed ? 0.35 : 0.6))
                        .lineLimit(1)
                }
            }

            Spacer()

            Image(systemName: "line.3.horizontal")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.white.opacity(0.65))
                .padding(.leading, 4)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.25), value: isCurrent)
    }

    private var titleColor: Color {
        isPlayed && !isCurrent ? Color.white.opacity(0.45) : .white
    }
}
