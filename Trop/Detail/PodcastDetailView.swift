//
//  PodcastDetailView.swift
//  Trop
//
//  Created by 686udjie on 06/07/2026.
//

import SwiftUI

// MARK: - View Model

@MainActor
@Observable
final class PodcastDetailViewModel {
    let browseId: String
    var podcast: PodcastDetailInfo?
    var isLoading = true
    var error: Error?
    var isSubscribed = false

    private let innerTube = InnerTubeClient.tropShared

    init(browseId: String) {
        self.browseId = browseId
    }

    func load() async {
        isLoading = true
        error = nil

        do {
            let json = try await innerTube.browseNode(browseId: browseId)
            let parsed = PodcastDetailInfo(YouTubeMusicPodcastParser.page(in: json), browseId: browseId)
            Log.podcastDetail.debug("title=\(parsed.title) author=\(parsed.author ?? "nil") episodes=\(parsed.episodes.count)")
            podcast = parsed
            isLoading = false
            await refreshSubscribedState()
            // Seed from the remote subscribed state when nothing is stored locally yet.
            if parsed.isSubscribed {
                let local: PodcastEntity? = try? await DatabaseService.shared.fetchOne(PodcastEntity.self, key: browseId)
                if local?.subscribedAt == nil {
                    isSubscribed = true
                }
            }

            // Only shows record episodes, so each is filed under its own show rather than the "New Episodes" feed
            guard PodcastEntity.isShow(browseId) else { return }
            let fresh = await EpisodePlaybackStore.shared.syncKnownEpisodes(
                parsed.episodes, podcastId: browseId, podcastName: parsed.title
            )
            if SettingsStore.shared.autoDownloadNewEpisodes, !fresh.isEmpty {
                // Not one after another: the manager queues them, and each would otherwise wait for the one before's video
                for episode in fresh.prefix(10) {
                    let song = episode.toSongItem()
                    Task { await DownloadManager.shared.download(song: song) }
                }
            }
        } catch {
            self.error = error
            isLoading = false
        }
    }

    func refreshSubscribedState() async {
        let entity = try? await DatabaseService.shared.fetchOne(PodcastEntity.self, key: browseId)
        isSubscribed = entity?.subscribedAt != nil
    }

    func toggleSubscribe() async {
        guard let podcast else { return }
        let currentlySubscribed = isSubscribed
        isSubscribed = !currentlySubscribed
        do {
            if currentlySubscribed {
                try await SyncBridge.mutations.unsubscribePodcast(browseId: browseId)
            } else {
                try await SyncBridge.mutations.subscribePodcast(
                    browseId: browseId,
                    name: podcast.title,
                    thumbnailUrl: podcast.thumbnailUrl
                )
            }
        } catch {
            Log.podcastDetail.error("Toggle subscribe failed: \(error)")
        }
        await refreshSubscribedState()
    }
}

// MARK: - View

struct PodcastDetailView: View {
    let browseId: String
    @State private var viewModel: PodcastDetailViewModel
    @State private var pendingRoute: DetailRoute?
    @State private var showMoreSheet = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.settingsStore) private var settings

    init(browseId: String) {
        self.browseId = browseId
        _viewModel = State(initialValue: PodcastDetailViewModel(browseId: browseId))
    }

    var body: some View {
        ScrollView {
            DetailStateContainer(
                isLoading: viewModel.isLoading,
                error: viewModel.error,
                data: viewModel.podcast,
                noun: "podcast",
                emptyIcon: "antenna.radiowaves.left.and.right"
            ) { podcast in
                podcastContent(for: podcast)
            }
        }
        .scrollDisabled(viewModel.isLoading || viewModel.error != nil || viewModel.podcast == nil)
        .miniPlayerTracksScroll()
        .navigationTitle(viewModel.podcast?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard viewModel.isLoading else { return }
            await viewModel.load()
        }
        .sheet(isPresented: $showMoreSheet) {
            if let podcast = viewModel.podcast {
                PodcastMoreSheet(
                    podcast: podcast,
                    isSubscribed: viewModel.isSubscribed,
                    onToggleSubscribe: { Task { await viewModel.toggleSubscribe() } },
                    onPlayAll: { playAll(podcast) }
                )
            }
        }
        .detailRouteSheet(item: $pendingRoute)
    }

    @ViewBuilder
    private func podcastContent(for podcast: PodcastDetailInfo) -> some View {
        LazyVStack(spacing: 0) {
            header(for: podcast)
                .padding(.bottom, 8)

            if podcast.episodes.isEmpty {
                VStack(spacing: 8) {
                    Spacer().frame(height: 40)
                    Text("No episodes found")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
            } else {
                episodeList(for: podcast)
            }
        }
    }

    @ViewBuilder
    private func header(for podcast: PodcastDetailInfo) -> some View {
        // YouTube Music-style podcast header: artwork on top, show details
        // stacked underneath, then a Subscribe pill + playlist-style ⋮
        // overflow button. No big play button — playback starts per-episode.
        VStack(spacing: 10) {
            // A little smaller than album art, as in Apple Podcasts
            HeroArtworkView(url: podcast.thumbnailUrl, size: 220)

            Text(podcast.title)
                .font(.title2)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            if let author = podcast.author, !author.isEmpty {
                Text(author)
                    .font(.subheadline)
                    .fontWeight(.medium)
                    .foregroundColor(.secondary)
            }

            if !podcast.episodes.isEmpty {
                Text("\(podcast.episodes.count) episode\(podcast.episodes.count != 1 ? "s" : "")")
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }

            if let desc = podcast.descriptionText, !desc.isEmpty {
                ExpandableDescriptionText(text: desc, collapsedLimit: 160, alignment: .center)
                    .padding(.horizontal, 32)
                    .padding(.top, 2)
            }

            // Subscribe + overflow, matching the playlist header controls.
            HStack(spacing: 16) {
                Button(action: {
                    Task { await viewModel.toggleSubscribe() }
                }, label: {
                    Label(
                        viewModel.isSubscribed ? "Subscribed" : "Subscribe",
                        systemImage: viewModel.isSubscribed ? "bookmark.fill" : "bookmark"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(viewModel.isSubscribed ? settings.accentColor : Color.primary)
                    .padding(.horizontal, 20)
                    .frame(height: 44)
                    .background(
                        Capsule()
                            .fill(Color.themed(\.tonalFill, else: Color(.secondarySystemGroupedBackground)))
                    )
                })
                .buttonStyle(.plain)
                .accessibilityLabel(viewModel.isSubscribed ? "Unsubscribe from podcast" : "Subscribe to podcast")

                Button(action: { showMoreSheet = true }, label: {
                    VerticalEllipsis(font: .title3.weight(.bold))
                        .foregroundStyle(.primary)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(Color.themed(\.tonalFill, else: Color(.secondarySystemGroupedBackground))))
                })
                .buttonStyle(.plain)
                .accessibilityLabel("More options")
            }
            .padding(.top, 4)
        }
        .padding(.vertical, 16)
    }

    @ViewBuilder
    private func episodeList(for podcast: PodcastDetailInfo) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(podcast.episodes.enumerated()), id: \.offset) { index, episode in
                EpisodeRowView(
                    episode: episode,
                    onTap: { playEpisode(episode, in: podcast) },
                    onNavigate: { pendingRoute = $0 }
                )

                if index < podcast.episodes.count - 1 {
                    Divider()
                        .padding(.leading, 100)
                }
            }
        }
    }

    // MARK: - Actions

    private func playAll(_ podcast: PodcastDetailInfo) {
        PlaybackQueue.play(podcast.episodes.map { $0.toSongItem() }, log: Log.podcastDetail, context: "playAll")
    }

    private func playEpisode(_ episode: EpisodeItem, in podcast: PodcastDetailInfo) {
        let songs = podcast.episodes.map { $0.toSongItem() }
        let song = episode.toSongItem()
        Task {
            let saved = await EpisodePlaybackStore.shared.position(for: episode.videoId)
            let resumeAt: TimeInterval? = if let saved, saved.position > 10, !saved.isFinished {
                saved.position
            } else {
                nil
            }
            PlaybackQueue.play(song, in: songs, log: Log.podcastDetail, context: "playEpisode")
            guard let resumeAt else { return }
            // Wait until this episode's file is actually loaded before seeking.
            // A fixed delay races slow stream resolves (BotGuard etc.): the seek
            // lands on the old file (or nothing) and the fresh load starts at 0.
            for _ in 0..<75 {
                try? await Task.sleep(for: .milliseconds(200))
                if PlayerController.shared.currentVideoId == episode.videoId { break }
            }
            guard PlayerController.shared.currentVideoId == episode.videoId else { return }
            PlayerController.shared.seek(to: resumeAt, isUserAction: false)
        }
    }
}

// MARK: - Podcast More Sheet

/// Overflow menu matching PlaylistMoreSheet, with Subscribe as the
/// first row (mirrors podcast.subscribed_at).
struct PodcastMoreSheet: View {
    let podcast: PodcastDetailInfo
    let isSubscribed: Bool
    var onToggleSubscribe: (() -> Void)?
    var onPlayAll: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SheetChrome {
            MenuCard {
                MenuRow(
                    icon: isSubscribed ? "checkmark.circle.fill" : "plus.circle",
                    title: isSubscribed ? "Subscribed" : "Subscribe",
                    subtitle: isSubscribed ? "Unsubscribe from this podcast" : "Get new episodes in your library"
                ) {
                    onToggleSubscribe?()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "play.fill",
                    title: "Play All",
                    subtitle: "Play episodes from the top"
                ) {
                    onPlayAll?()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "list.bullet",
                    title: "Add to Queue",
                    subtitle: "Add to the end of the queue"
                ) {
                    addToQueue()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "square.and.arrow.down",
                    title: "Download",
                    subtitle: "Download episodes for offline playback"
                ) {
                    downloadAll()
                    dismiss()
                }
                MenuDivider()
                MenuRow(
                    icon: "square.and.arrow.up",
                    title: "Share",
                    subtitle: "Share this podcast with others"
                ) {
                    share()
                    dismiss()
                }
            }
        }
    }

    private func addToQueue() {
        let np = NowPlaying.shared
        np.queueSongs.append(contentsOf: podcast.episodes.map { $0.toSongItem() })
        np.persistQueueState()
    }

    private func downloadAll() {
        for episode in podcast.episodes {
            Task { await DownloadManager.shared.download(song: episode.toSongItem()) }
        }
    }

    private func share() {
        guard let url = URL(string: "https://music.youtube.com/browse/\(podcast.browseId)") else { return }
        presentShareSheet(items: [url])
        dismiss()
    }
}

// MARK: - Inline expandable description ("… More" right after the text)

/// Shows a truncated prefix with an inline tappable More suffix, expanding
/// to the full text with a Less suffix. The toggle sits immediately after
/// the text instead of on a separate row below it.
struct ExpandableDescriptionText: View {
    let text: String
    var collapsedLimit: Int = 140
    var alignment: TextAlignment = .leading
    /// Tapping non-truncated text falls through here (e.g. play the episode).
    var onInactiveTap: (() -> Void)?

    @State private var expanded = false
    @Environment(\.settingsStore) private var settings

    private var isTruncated: Bool { text.count > collapsedLimit }

    var body: some View {
        Text(styledText)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(alignment)
            .onTapGesture {
                if isTruncated {
                    expanded.toggle()
                } else {
                    onInactiveTap?()
                }
            }
            .accessibilityLabel(isTruncated ? (expanded ? "Show less" : "Show more") : "Description")
    }

    private var styledText: AttributedString {
        var str = AttributedString(displayText)
        guard isTruncated else { return str }
        var toggle = AttributedString(toggleLabel)
        toggle.foregroundColor = settings.accentColor
        toggle.font = .caption.weight(.semibold)
        str.append(toggle)
        return str
    }

    private var displayText: String {
        guard !expanded, isTruncated else { return text }
        return String(text.prefix(collapsedLimit)) + "… "
    }

    private var toggleLabel: String {
        guard isTruncated else { return "" }
        return expanded ? " Less" : "More"
    }
}

// MARK: - Episode row matching YouTube Music: thumbnail + title +
// description snippet + "views • date • duration" meta line.

private struct EpisodeRowView: View {
    let episode: EpisodeItem
    var onTap: () -> Void
    var onNavigate: ((DetailRoute) -> Void)?

    @ObservedObject private var downloadManager = DownloadManager.shared
    @State private var progress: Double = 0
    @State private var hasResume = false
    @State private var isPlayed = false
    @State private var showMenu = false
    @Environment(\.settingsStore) private var settings

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: 12) {
                AsyncImageView(url: episode.thumbnailUrl)
                    .frame(width: 72, height: 72)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .onTapGesture(perform: onTap)

                VStack(alignment: .leading, spacing: 4) {
                    Text(episode.title)
                        .font(.subheadline)
                        .fontWeight(.semibold)
                        .foregroundColor(isPlayed ? .secondary : .primary)
                        .lineLimit(2)
                        .onTapGesture(perform: onTap)

                    if let desc = episode.descriptionText, !desc.isEmpty {
                        // Own tap handling (expand/collapse) so toggling More
                        // never starts playback; short text still plays.
                        ExpandableDescriptionText(
                            text: desc,
                            collapsedLimit: 110,
                            alignment: .leading,
                            onInactiveTap: onTap
                        )
                    }

                    HStack(spacing: 4) {
                        if isPlayed {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Played")
                        }
                        if downloadManager.isDownloaded(videoId: episode.videoId) {
                            Image(systemName: "arrow.down.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .accessibilityLabel("Downloaded")
                        }
                        Text(episode.metaLine)
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                    .onTapGesture(perform: onTap)
                }

                Spacer(minLength: 0)

                MoreButton {
                    showMenu = true
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            if hasResume {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(Color.themed(\.fill, else: Color(.systemGray5)))
                        Capsule().fill(settings.accentColor)
                            .frame(width: max(4, geo.size.width * progress))
                    }
                }
                .frame(height: 3)
                .padding(.leading, 100)
                .padding(.trailing, 16)
                .padding(.bottom, 6)
            }
        }
        .contextMenu {
            Button {
                togglePlayed()
            } label: {
                if isPlayed {
                    Label("Mark as Unplayed", systemImage: "circle")
                } else {
                    Label("Mark as Played", systemImage: "checkmark.circle")
                }
            }
        }
        .sheet(isPresented: $showMenu) {
            SongMenuSheet(
                song: episode.toSongItem(),
                onNavigate: { onNavigate?($0) }
            )
        }
        .task(id: episode.videoId) {
            await loadPlaybackState()
        }
        .onReceive(NotificationCenter.default.publisher(for: .episodePlayedStateDidChange)) { note in
            guard note.object as? String == episode.videoId else { return }
            Task { await loadPlaybackState() }
        }
    }

    private func loadPlaybackState() async {
        isPlayed = await EpisodePlaybackStore.shared.isPlayed(videoId: episode.videoId)
        // Tracked progress drives the bar and auto-resume on tap
        if let saved = await EpisodePlaybackStore.shared.position(for: episode.videoId),
           !saved.isFinished, saved.position > 10 {
            progress = saved.progress
            hasResume = true
        } else {
            hasResume = false
        }
    }

    private func togglePlayed() {
        let song = episode.toSongItem()
        let markPlayed = !isPlayed
        isPlayed = markPlayed
        Task { await EpisodePlaybackStore.shared.setPlayed(markPlayed, episode: song) }
    }
}
