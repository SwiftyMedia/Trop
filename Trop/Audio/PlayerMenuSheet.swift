//
//  PlayerMenuSheet.swift
//  Trop
//
//  Created by 686udjie on 21/08/2026.
//

import SwiftUI
import Foundation

/// library/download/details rows.
struct PlayerMenuSheet: View {
    let song: SongItem
    /// Collapses the Big Player so the pushed page is visible underneath.
    var onCollapseRequest: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsStore) private var settings

    enum Destination: Hashable {
        case equalizer
        case details
        case similar
    }

    // Loaded state
    @State private var pin = PinState()
    @State private var showPlaylistPicker = false
    @State private var showArtistPicker = false
    @State private var showRadioOptions = false
    @State private var showSleepTimer = false
    @State private var showSpeedPitch = false
    @State private var showShareDialog = false
    @State private var showComments = false
    @State private var isResolvingArtist = false
    @ObservedObject private var downloadManager = DownloadManager.shared
    @Bindable private var sleepTimer = SleepTimerController.shared

    var body: some View {
        SheetChrome {
            Group {
                eqVolumeCard
                actionGrid
                MenuCard {
                    viewArtistRow
                    if let albumId = song.firstAlbumBrowseId {
                        MenuDivider()
                        MenuRow(icon: "record.circle", title: "View Album", subtitle: song.album) {
                            navigate(.album(browseId: albumId))
                        }
                    }
                    MenuDivider()
                    pinRow
                    MenuDivider()
                    downloadRow
                    if UploadLibrary.shared.canDelete(song) {
                        MenuDivider()
                        DeleteUploadRow(song: song) { dismiss() }
                    }
                }
                MenuCard {
                    MenuRow(
                        icon: "bubble.left.and.bubble.right",
                        title: "Comments",
                        subtitle: "Top & newest from YouTube"
                    ) { showComments = true }
                    MenuDivider()
                    NavigationLink(value: Destination.details) {
                        MenuRowLabel(icon: "info.circle", title: "Details", subtitle: "Metadata & stream information")
                    }
                    .buttonStyle(.plain)
                    MenuDivider()
                    NavigationLink(value: Destination.similar) {
                        MenuRowLabel(
                            icon: "dot.radiowaves.left.and.right",
                            title: "Similar to this song",
                            subtitle: String(format: NSLocalizedString("More like “%@”", comment: "Similar songs subtitle"), song.title)
                        )
                    }
                    .buttonStyle(.plain)
                    MenuDivider()
                    MenuRow(
                        icon: "slider.horizontal.3",
                        title: "Customize Radio",
                        subtitle: "Style, size & explicit filter"
                    ) { showRadioOptions = true }
                    MenuDivider()
                    // Episodes keep their own speed button in the player
                    if !NowPlaying.shared.isPodcastEpisode {
                        let isCasting = CastController.shared.isCasting
                        MenuRow(
                            icon: "gauge.with.dots.needle.67percent",
                            title: "Speed & Pitch",
                            subtitle: isCasting ? "Not available while casting" : SpeedPitchSheet.status(
                                speed: settings.songPlaybackSpeed,
                                pitch: settings.songPitch,
                                linked: settings.songSpeedPitchLinked
                            )
                        ) { showSpeedPitch = true }
                        .disabled(isCasting)
                        MenuDivider()
                    }
                    MenuRow(
                        icon: "moon.zzz",
                        title: "Sleep Timer",
                        subtitle: sleepTimer.statusText
                    ) { showSleepTimer = true }
                }
                SongFeedbackCard(song: song, onDone: { dismiss() })
            }
            .navigationDestination(for: Destination.self) { dest in
                switch dest {
                case .equalizer:
                    EqualizerView()
                case .details:
                    SongDetailsView(song: song)
                case .similar:
                    SimilarSongsView(
                        song: song,
                        onNavigate: { navigate($0) },
                        onPlaySong: { similar, songs in
                            dismiss()
                            PlaybackQueue.play(similar, in: songs, log: Log.search, context: "SimilarTo tap")
                            AppRouter.shared.expandPlayer()
                        }
                    )
                }
            }
        }
        .confirmationDialog("View Artist", isPresented: $showArtistPicker, titleVisibility: .visible) {
            ForEach(song.artists.filter { !$0.name.isEmpty }, id: \.self) { artist in
                Button(artist.name) {
                    openArtist(artist)
                }
            }
        }
        .sheet(isPresented: $showPlaylistPicker) {
            AddSongToPlaylistSheet(song: song)
        }
        .sheet(isPresented: $showRadioOptions) {
            RadioOptionsSheet(song: song)
        }
        .sheet(isPresented: $showSleepTimer) {
            SleepTimerSheet()
        }
        .sheet(isPresented: $showSpeedPitch) {
            SpeedPitchSheet()
        }
        .sheet(isPresented: $showComments) {
            CommentsSheet(
                videoId: song.videoId,
                songTitle: song.title,
                onNavigate: { navigate($0) }
            )
        }
        .confirmationDialog("Share", isPresented: $showShareDialog, titleVisibility: .visible) {
            Button("Copy Link") {
                UIPasteboard.general.string = song.webUrl
                dismiss()
            }
            Button("Share with Other Apps") {
                shareSong(song, downloadManager: downloadManager, afterDismiss: { dismiss() })
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(song.title)
        }
        .task { await pin.load(videoId: song.videoId) }
    }

    // MARK: - EQ + App Volume

    private var eqVolumeCard: some View {
        MenuCard {
            eqVolumeRow
                .padding(16)
        }
    }

    private var eqVolumeRow: some View {
        HStack(spacing: 12) {
            NavigationLink(value: Destination.equalizer) {
                Label("EQ", systemImage: "slider.horizontal.3")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Capsule().fill(SheetSurface.fill))
                    .foregroundStyle(Color(uiColor: .label))
            }
            .tint(Color(uiColor: .label))

            Image(systemName: volumeIconName)
                .font(.callout)
                .foregroundStyle(.secondary)
                .contentTransition(.symbolEffect(.replace))
                .frame(width: 24)

            VolumeSlider(
                value: Binding(
                    get: { settings.playerVolume },
                    set: { newValue in
                        settings.playerVolume = newValue.clamped01
                        SleepTimerController.shared.noteUserInteraction()
                        PlayerController.shared.applyPlayerVolume()
                    }
                )
            )
            .accessibilityLabel("App volume")
        }
    }

    private var volumeIconName: String {
        switch settings.playerVolume {
        case ..<0.01: return "speaker.slash.fill"
        case ..<0.34: return "speaker.wave.1.fill"
        case ..<0.67: return "speaker.wave.2.fill"
        default: return "speaker.wave.3.fill"
        }
    }

    // MARK: - Quick Actions

    private var actionGrid: some View {
        SheetActionTiles {
            SheetActionTile(icon: "dot.radiowaves.left.and.right", label: "Start Radio") {
                startRadio()
            }
            SheetActionTile(icon: "music.note.list", label: "Playlist") {
                showPlaylistPicker = true
            }
            SheetActionTile(icon: "square.and.arrow.up", label: "Share") {
                showShareDialog = true
            }
        }
    }

    // MARK: - Download Row

    private var downloadRow: some View {
        let state = downloadManager.state(for: song.videoId)
        return Group {
            switch state {
            case .completed:
                MenuRow(icon: "checkmark.circle.fill", title: "Remove Download", destructive: true) {
                    Task { await downloadManager.delete(videoId: song.videoId) }
                }
            case .downloading:
                MenuRow(icon: "arrow.down.circle", title: "Downloading…") {}
                    .disabled(true)
            case .notStarted, .failed:
                MenuRow(icon: "arrow.down.circle", title: "Download") {
                    Task { await downloadManager.download(song: song, first: true) }
                }
            }
        }
    }

    // MARK: - Library Rows

    private var viewArtistRow: some View {
        Button {
            handleViewArtist()
        } label: {
            HStack(spacing: 14) {
                if isResolvingArtist {
                    ProgressView()
                        .frame(width: 26)
                } else {
                    Image(systemName: "music.mic")
                        .font(.system(size: 18))
                        .foregroundStyle(settings.accentColor)
                        .frame(width: 26)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text("View Artist")
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text(song.artistNamesDisplay)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(song.artists.isEmpty || isResolvingArtist)
    }

    private var pinRow: some View {
        MenuRow(
            icon: pin.isPinned ? "pin.fill" : "pin",
            title: pin.isPinned ? "Unpin from Quick Picks" : "Pin to Quick Picks"
        ) {
            Task { await pin.toggle(song: song) }
        }
    }

    // MARK: - State

    private func startRadio() {
        PlaybackQueue.startRadio(for: song)
        dismiss()
    }

    private func navigate(_ route: DetailRoute) {
        dismiss()
        onCollapseRequest?()
        // Appends directly to the selected tab's NavigationPath — plain state
        // mutation, so it lands even while the player is tearing down.
        AppRouter.shared.open(route)
    }

    private func handleViewArtist() {
        guard !isResolvingArtist else { return }
        let namedArtists = song.artists.filter { !$0.name.isEmpty }
        if namedArtists.count > 1 {
            showArtistPicker = true
            return
        }
        guard let artist = namedArtists.first else { return }
        openArtist(artist)
    }

    private func openArtist(_ artist: YTArtist) {
        if let id = artist.id {
            navigate(.artist(browseId: id))
            return
        }
        resolveArtistByName(artist.name)
    }

    private func resolveArtistByName(_ name: String) {
        guard !name.isEmpty else { return }
        isResolvingArtist = true
        Task {
            defer { isResolvingArtist = false }
            var browseId: String?
            do {
                let json = try await SearchService.shared.search(query: name)
                browseId = SearchParser.parseSearchResults(from: json)
                    .flatMap(\.items)
                    .compactMap { item -> String? in
                        if case .artist(let artist) = item { return artist.browseId }
                        return nil
                    }
                    .first
            } catch {
                browseId = nil
            }
            if let browseId {
                navigate(.artist(browseId: browseId))
            }
        }
    }
}

// MARK: - Details (Nerdy Metadata)

struct SongDetailsView: View {
    let song: SongItem

    @State private var stream: PlaybackResult?
    @State private var formatEntity: FormatEntity?
    /// The live stream's size, asked of YouTube since the stream result doesn't carry it
    @State private var streamSize: Int64?
    @State private var viewCountText: String?
    @State private var resolvedDuration: Int = 0

    private var effectiveDuration: Int {
        song.duration > 0 ? song.duration : resolvedDuration
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                trackSection
                streamSection
                statsSection
            }
            .padding(16)
        }
        .navigationTitle("Details")
        .navigationBarTitleDisplayMode(.inline)
        .task { await loadMetadata() }
    }

    // MARK: Sections

    private var trackSection: some View {
        section("Track") {
            row("Title", song.title)
            row("Artists", song.artistNamesDisplay)
            if let album = song.album {
                row("Album", album)
            }
            row("Duration", effectiveDuration.formattedDuration)
            row("Video ID", song.videoId, monospaced: true)
        }
    }

    @ViewBuilder
    private var streamSection: some View {
        section("Stream") {
            if let s = stream {
                row("Client", s.clientName)
                row("ITAG", "\(s.itag)", monospaced: true)
                row("Bitrate", "\(s.bitrate / 1000) kbps")
                row("Audio quality", s.audioQuality.replacingOccurrences(of: "AUDIO_QUALITY_", with: ""))
                if let loudness = s.loudnessDb {
                    row("Loudness", String(format: "%.1f dB", loudness))
                }
                if let size = streamSize {
                    row("Size", ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                }
                row("Expires in", "\(s.expiresInSeconds)s")
            } else if let f = formatEntity {
                row("Source", "Cached format")
                row("ITAG", "\(f.itag)", monospaced: true)
                row("Bitrate", "\(f.bitrate / 1000) kbps")
                if f.contentLength > 0 {
                    row("Size", ByteCountFormatter.string(fromByteCount: f.contentLength, countStyle: .file))
                }
            } else {
                row("Status", "Not resolved yet")
            }
        }
    }

    private var statsSection: some View {
        section("Stats") {
            row("Views", viewCountText ?? "Loading…")
        }
    }

    // MARK: Building Blocks

    private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(LocalizedStringKey(title))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            MenuCard {
                content()
            }
        }
    }

    private func row(_ label: String, _ value: String, monospaced: Bool = false) -> some View {
        HStack(alignment: .top) {
            Text(LocalizedStringKey(label))
                .font(.callout)
                .foregroundStyle(.secondary)
            Spacer(minLength: 16)
            Text(value.isEmpty ? "—" : value)
                .font(monospaced ? .footnote.monospaced() : .callout)
                .multilineTextAlignment(.trailing)
                .lineLimit(3)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    // MARK: Helpers

    private func loadMetadata() async {
        if song.duration <= 0 {
            if let duration = await InnerTubeClient.tropShared.resolveDuration(videoId: song.videoId) {
                resolvedDuration = duration
            }
        }
        stream = await StreamCache.shared.get(videoId: song.videoId)
        formatEntity = try? await DatabaseService.shared.fetchOne(FormatEntity.self, key: song.videoId)
        if let url = stream.flatMap({ URL(string: $0.streamUrl) }) {
            streamSize = await InnerTubeClient.tropShared.mediaContentLength(of: url)
        }
        if let response: PlayerResponse = try? await InnerTubeClient.tropShared.playerResponse(videoId: song.videoId),
           let raw = response.videoDetails?.viewCount,
           let count = Int(raw) {
            viewCountText = count.formattedViews()
        } else {
            viewCountText = "Unavailable"
        }
    }
}

// MARK: - Volume Slider 

/// Thin knobless bar like the Music volume slider, thickening while dragged
private struct VolumeSlider: View {
    @Binding var value: Double
    @GestureState private var isDragging = false

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let barHeight: CGFloat = isDragging ? 12 : 7
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color(uiColor: .label).opacity(0.18))
                Capsule()
                    .fill(Color(uiColor: .label))
                    .frame(width: width * value)
            }
            .frame(height: barHeight)
            .clipShape(Capsule())
            .frame(maxHeight: .infinity)
            .animation(.spring(response: 0.3, dampingFraction: 0.8), value: isDragging)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, state, _ in state = true }
                    .onChanged { gesture in
                        value = (gesture.location.x / width).clamped01
                    }
            )
        }
        .frame(height: 28)
    }
}
