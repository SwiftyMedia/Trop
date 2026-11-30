//
//  PlaylistDetailView.swift
//  Trop
//
//  Created by 686udjie on 03/07/2026.
//

import SwiftUI
import GRDB

// MARK: - View Model

@MainActor
@Observable
final class PlaylistDetailViewModel {
    let playlistId: String
    var playlist: PlaylistDetailInfo?
    var isLoading = true
    var error: Error?

    let autoRoute: AutoPlaylistRoute?
    var autoSongSort: LibrarySongSort = .recentlyAdded
    var autoTopPeriod: TopPeriod = .allTime

    init(playlistId: String) {
        self.playlistId = playlistId
        self.autoRoute = nil
    }

    init(autoPlaylistRoute: AutoPlaylistRoute) {
        self.playlistId = ""
        self.autoRoute = autoPlaylistRoute
    }

    /// Fetches every playlist page from InnerTube and parses the response.
    /// Prependes "VL" to the playlistId if not already present (required by the browse endpoint).
    func load() async {
        if let route = autoRoute {
            await loadAutoPlaylist(route: route)
            return
        }

        isLoading = true
        error = nil

        // Check if this is a local-only playlist
        if let entity = try? await DatabaseService.shared.fetchOne(PlaylistEntity.self, key: playlistId),
           entity.browseId == nil {
            await loadLocalPlaylist(entity: entity)
            return
        }

        do {
            let browseId = playlistId.hasPrefix("VL") ? playlistId : "VL\(playlistId)"
            let (firstPage, rows) = try await SyncBridge.playlistDetail.fetchPlaylistRows(playlistId: playlistId)
            let parsed = Self.parsePlaylistDetail(firstPage: firstPage, rows: rows, playlistId: playlistId)
            print("[PlaylistDetail] load playlistId=\(playlistId) parsed.isEditable=\(parsed.isEditable) songs=\(parsed.songs.count)")
            if !parsed.isEditable, let path = PlaylistDetailView.dumpPageJSON(firstPage, playlistId: playlistId) {
                print("[PlaylistDetail] page dumped to \(path)")
            }
            if !parsed.songs.isEmpty, parsed.songs.allSatisfy({ $0.setVideoId == nil }),
               let row = rows.first,
               let path = PlaylistDetailView.dumpPageJSON(["row": row], playlistId: "\(playlistId)-row") {
                print("[PlaylistDetail] first row dumped to \(path) (no setVideoId extracted)")
            }

            // Persist songs to the song table so they become searchable in the library
            let pid = playlistId
            let songs = parsed.songs
            let title = parsed.title
            try await DatabaseService.shared.write { db in
                let existing = try PlaylistEntity.fetchOne(db, key: pid)
                var entity = PlaylistEntity.merging(
                    existing: existing,
                    id: pid,
                    browseId: browseId,
                    name: title,
                    remoteSongCount: songs.count,
                    thumbnailUrl: parsed.thumbnailUrl
                )
                // Remote editability comes from the page's editable header —
                // merging preserves whatever was already stored.
                entity.isEditable = entity.isEditable || parsed.isEditable
                try entity.save(db)

                try db.execute(sql: "DELETE FROM playlist_song_map WHERE playlist_id = ?", arguments: [pid])
                for (index, song) in songs.enumerated() {
                    let existingSong = try SongEntity.fetchOne(db, key: song.videoId)
                    let songEntity = SongEntity.merging(
                        existing: existingSong,
                        id: song.videoId,
                        title: song.title,
                        artistName: song.artists.first?.name,
                        albumName: song.album,
                        duration: song.duration,
                        thumbnailUrl: song.thumbnailUrl
                    )
                    try songEntity.save(db)

                    let map = PlaylistSongMap(
                        id: nil,
                        playlistId: pid,
                        songId: song.videoId,
                        position: index,
                        setVideoId: song.setVideoId
                    )
                    try map.insert(db, onConflict: .ignore)
                }
            }

            playlist = parsed
            isLoading = false
        } catch {
            self.error = error
            isLoading = false
        }
    }

    private func loadLocalPlaylist(entity: PlaylistEntity) async {
        do {
            // Fetch songs from playlist_song_map joined with song table
            let songs = try await DatabaseService.shared.fetchAll(
                SongEntity.self,
                sql: """
                    SELECT s.* FROM song s
                    INNER JOIN playlist_song_map m ON m.song_id = s.id
                    WHERE m.playlist_id = ?
                    ORDER BY m.position, m.id
                    """,
                arguments: [playlistId]
            )
            let songItems = songs.toSongItems()
            let totalDuration = songItems.reduce(0) { $0 + $1.duration }
            playlist = PlaylistDetailInfo(
                title: entity.name,
                authorName: nil,
                authorBrowseId: nil,
                authorAvatarUrl: nil,
                descriptionText: nil,
                songCount: songItems.count,
                duration: totalDuration,
                thumbnailUrl: entity.thumbnailUrl,
                playlistId: playlistId,
                songs: songItems
            )
            isLoading = false
        } catch {
            self.error = error
            isLoading = false
        }
    }

    private func loadAutoPlaylist(route: AutoPlaylistRoute) async {
        isLoading = true
        error = nil
        do {
            let entities: [SongEntity]
            let title: String
            switch route {
            case .likedSongs:
                title = "Liked Songs"
                entities = try await DatabaseService.shared.fetchAllLikedSongs(sort: autoSongSort)
            case .topSongs(let limit):
                title = "My Top \(limit)"
                await SyncBridge.mutations.repairOrphanSongs()
                if autoTopPeriod == .allTime {
                    entities = try await DatabaseService.shared.fetchTopSongs(limit: limit)
                } else {
                    entities = try await DatabaseService.shared.fetchTopSongs(limit: limit, from: autoTopPeriod.dateFrom, to: Date())
                }
            }
            var songs = entities.toSongItems()

            // Resolve missing durations in background
            let emptyDurationIds = songs.filter { $0.duration <= 0 }.map { $0.videoId }
            if !emptyDurationIds.isEmpty {
                await withTaskGroup(of: (String, Int).self) { group in
                    for videoId in emptyDurationIds {
                        guard !DurationCache.isPending(videoId) else { continue }
                        if let cached = DurationCache.get(videoId), cached > 0 { continue }
                        group.addTask {
                            let duration = await InnerTubeClient.tropShared.resolveDuration(videoId: videoId) ?? 0
                            return (videoId, duration)
                        }
                    }
                }
                for i in songs.indices where songs[i].duration <= 0 {
                    if let cached = DurationCache.get(songs[i].videoId), cached > 0 {
                        songs[i].duration = cached
                    }
                }
            }

            let totalDuration = songs.reduce(0) { $0 + $1.duration }

            playlist = PlaylistDetailInfo(
                title: title,
                authorName: nil,
                authorBrowseId: nil,
                authorAvatarUrl: nil,
                descriptionText: nil,
                songCount: songs.count,
                duration: totalDuration,
                thumbnailUrl: nil,
                playlistId: "",
                songs: songs
            )
            isLoading = false
        } catch {
            self.error = error
            isLoading = false
        }
    }
}

// MARK: - Parser

extension PlaylistDetailViewModel {
    /// Parses InnerTube browse JSON into a PlaylistDetailInfo.
    /// Extracts header metadata (title, author, song count, duration, thumbnail, description)
    /// from musicDetailHeaderRenderer on the first page, and songs from the
    /// track rows collected across every continuation page.
    /// Branch count is inherent to tolerant InnerTube JSON parsing.
    static func parsePlaylistDetail(firstPage json: [String: Any], rows: [[String: Any]], playlistId: String) -> PlaylistDetailInfo {
        var title = "Unknown Playlist"
        var authorName: String?
        var authorBrowseId: String?
        var authorAvatarUrl: String?
        var descriptionText: String?
        var songCount = 0
        var duration = 0
        var thumbnailUrl: String?
        var songs: [SongItem] = []

        let firstTabSectionInner = BrowseLens.firstSectionItem(json)
        let firstTabSection = firstTabSectionInner
            .flatMap { $0["itemSectionRenderer"] as? [String: Any] }
            .flatMap { ($0["contents"] as? [[String: Any]])?.first }
            ?? firstTabSectionInner

        // YTM serves musicEditablePlaylistDetailHeaderRenderer only for
        // playlists the signed-in user owns — the editability signal. The
        // header isn't guaranteed to be the first item of the first
        // section, so search the whole page.
        let isEditable = Self.containsEditablePlaylistHeader(in: json)

        let headerRenderer: [String: Any]? =
            firstTabSection?["musicResponsiveHeaderRenderer"] as? [String: Any]
            ?? (firstTabSection?["musicEditablePlaylistDetailHeaderRenderer"] as? NSDictionary)
                .flatMap { ($0 as? [String: Any]) }
                .flatMap { ($0["header"] as? NSDictionary) as? [String: Any] }
                .flatMap {
                    ($0["musicDetailHeaderRenderer"] as? [String: Any])
                        ?? $0["musicResponsiveHeaderRenderer"] as? [String: Any]
                }
            ?? (json["header"] as? [String: Any]).flatMap {
                $0["musicDetailHeaderRenderer"] as? [String: Any]
                ?? $0["musicResponsiveHeaderRenderer"] as? [String: Any]
            }

        if let detailHeader = headerRenderer {
            title = InnerTubeJSON.runsText(detailHeader["title"] as? [String: Any]) ?? title
            thumbnailUrl = InnerTubeJSON.musicThumbnailURL(detailHeader)

            descriptionText = detailHeader["description"]
                .flatMap { $0 as? [String: Any] }
                .flatMap { InnerTubeJSON.runsText($0) }

            // Author from straplineTextOne
            if let strapline = detailHeader["straplineTextOne"] as? [String: Any],
               let runs = strapline["runs"] as? [[String: Any]],
               let firstRun = runs.first,
               let text = firstRun["text"] as? String {
                authorName = text
                authorBrowseId = (firstRun["navigationEndpoint"] as? [String: Any])
                    .flatMap { $0["browseEndpoint"] as? [String: Any] }
                    .flatMap { $0["browseId"] as? String }
            }

            // Author from facepile (editable/self-authored playlists)
            if authorName == nil,
               let facepile = detailHeader["facepile"] as? [String: Any],
               let stack = facepile["avatarStackViewModel"] as? [String: Any] {
                authorName = (stack["text"] as? [String: Any])?["content"] as? String
                authorBrowseId = (stack["rendererContext"] as? [String: Any])
                    .flatMap { $0["commandContext"] as? [String: Any] }
                    .flatMap { $0["onTap"] as? [String: Any] }
                    .flatMap { $0["innertubeCommand"] as? [String: Any] }
                    .flatMap { $0["browseEndpoint"] as? [String: Any] }
                    .flatMap { $0["browseId"] as? String }
                if let avatars = stack["avatars"] as? [[String: Any]],
                   let firstAvatar = avatars.first,
                   let vm = firstAvatar["avatarViewModel"] as? [String: Any],
                   let image = vm["image"] as? [String: Any],
                   let sources = image["sources"] as? [[String: Any]],
                   let firstSource = sources.first,
                   let url = firstSource["url"] as? String {
                    authorAvatarUrl = url
                } else {
                    Log.parser.debug("facepile found but failed to extract avatar URL")
                    Log.parser.debug("facepile stack keys: \(stack.keys)")
                    if let avatars = stack["avatars"] {
                        Log.parser.debug("avatars type: \(type(of: avatars))")
                    }
                }
            }

            // Author from subtitle runs (fallback)
            if authorName == nil,
               let subtitle = detailHeader["subtitle"] as? [String: Any],
               let runs = subtitle["runs"] as? [[String: Any]] {
                for run in runs {
                    guard let text = run["text"] as? String else { continue }
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    if trimmed.isEmpty || trimmed == "•" { continue }
                    if let navEndpoint = run["navigationEndpoint"] as? [String: Any],
                       let bind = navEndpoint["browseEndpoint"] as? [String: Any],
                       let bid = bind["browseId"] as? String {
                        authorName = trimmed; authorBrowseId = bid; break
                    } else if authorName == nil {
                        authorName = trimmed
                    }
                }
            }

            // Song count / duration from secondSubtitle
            if let secondSubtitle = detailHeader["secondSubtitle"] as? [String: Any],
               let runs = secondSubtitle["runs"] as? [[String: Any]] {
                for run in runs {
                    guard let text = run["text"] as? String else { continue }
                    let trimmed = text.trimmingCharacters(in: .whitespaces)
                    if trimmed.contains("song") || trimmed.contains("Song") ||
                       trimmed.contains("track") || trimmed.contains("Track") ||
                       trimmed.contains("video") || trimmed.contains("Video") {
                        if let count = trimmed.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init).first {
                            songCount = count
                        }
                    } else if trimmed.contains(":") {
                        duration = DurationFormat.parseClock(trimmed) ?? 0
                    } else {
                        let lower = trimmed.lowercased()
                        if lower.hasSuffix("min") || lower.hasSuffix("mins") || lower.hasSuffix("minute") || lower.hasSuffix("minutes") {
                            let nums = trimmed.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
                            if let minutes = nums.first {
                                duration = minutes * 60
                            }
                        } else if lower.hasSuffix("hour") || lower.hasSuffix("hours") || lower.hasSuffix("hr") || lower.hasSuffix("hrs") {
                            let nums = trimmed.components(separatedBy: CharacterSet.decimalDigits.inverted).compactMap(Int.init)
                            if let hours = nums.first {
                                duration = hours * 3600
                            }
                        }
                    }
                }
            }
        }

        // --- Songs ---
        // Rows were collected across every continuation page by the caller;
        // continuation markers are already stripped.
        for itemDict in rows {
            if let renderer = itemDict["musicResponsiveListItemRenderer"] as? [String: Any],
               let song = SongItem.from(renderer) {
                songs.append(song)
            }
        }

        // Use actual song data for total duration (more precise than header)
        if songCount == 0 { songCount = songs.count }
        let songDuration = songs.reduce(0) { $0 + $1.duration }
        if songDuration > 0 {
            duration = songDuration
        }

        return PlaylistDetailInfo(
            title: title,
            authorName: authorName,
            authorBrowseId: authorBrowseId,
            authorAvatarUrl: authorAvatarUrl,
            descriptionText: descriptionText,
            songCount: songCount,
            duration: duration,
            thumbnailUrl: thumbnailUrl,
            playlistId: playlistId,
            songs: songs,
            isEditable: isEditable
        )
    }

    /// True when `musicEditablePlaylistDetailHeaderRenderer` appears anywhere
    /// in the page JSON — YTM only sends it for playlists the user owns.
    static func containsEditablePlaylistHeader(in value: Any) -> Bool {
        var stack: [Any] = [value]
        while let node = stack.popLast() {
            if let dict = node as? [String: Any] {
                if dict["musicEditablePlaylistDetailHeaderRenderer"] != nil { return true }
                stack.append(contentsOf: dict.values)
            } else if let array = node as? [Any] {
                stack.append(contentsOf: array)
            }
        }
        return false
    }
}

// MARK: - View

struct PlaylistDetailView: View {
    let playlistId: String
    @State private var viewModel: PlaylistDetailViewModel
    @State private var playlistEntity: PlaylistEntity?
    @State private var showAddSongs = false
    @State private var showMoreSheet = false
    @State private var pendingRoute: DetailRoute?

    @Environment(\.dismiss) private var dismiss

    init(playlistId: String) {
        self.playlistId = playlistId
        _viewModel = State(initialValue: PlaylistDetailViewModel(playlistId: playlistId))
    }

    init(autoPlaylistRoute: AutoPlaylistRoute) {
        self.playlistId = ""
        _viewModel = State(initialValue: PlaylistDetailViewModel(autoPlaylistRoute: autoPlaylistRoute))
    }

    var isEditable: Bool {
        playlistEntity?.isEditable == true && viewModel.autoRoute == nil
    }

    var body: some View {
        Group {
            if let playlist = viewModel.playlist, viewModel.error == nil, !viewModel.isLoading {
                playlistList(for: playlist)
            } else {
                ScrollView {
                    DetailStateContainer(
                        isLoading: viewModel.isLoading,
                        error: viewModel.error,
                        data: viewModel.playlist,
                        noun: "playlist",
                        emptyIcon: "music.note.list"
                    ) { _ in
                        EmptyView()
                    }
                }
                .scrollDisabled(true)
            }
        }
        .miniPlayerTracksScroll()
        .navigationTitle(viewModel.playlist?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if isEditable {
                ToolbarItem(placement: .primaryAction) {
                                        Button(action: { showAddSongs = true }, label: {
                        Image(systemName: "plus")
                    })
                }
            }
        }
        .sheet(isPresented: $showAddSongs) {
            AddSongToPlaylistView(playlistId: playlistId) {
                await viewModel.load()
            }
        }
        .task {
            guard viewModel.isLoading else { return }
            // load() first: it persists remote editability detected from the
            // page header, which fetchEntity then picks up for this visit.
            await viewModel.load()
            await fetchEntity()
        }
        .detailRouteSheet(item: $pendingRoute)
    }

    private func fetchEntity() async {
        guard !playlistId.isEmpty else { return }
        playlistEntity = try? await DatabaseService.shared.fetchOne(PlaylistEntity.self, key: playlistId)
        print("[PlaylistDetail] entity id=\(playlistId) isEditable=\(playlistEntity?.isEditable ?? false) browseId=\(playlistEntity?.browseId ?? "nil")")
    }

    /// List-based page so songs get QueueView-style long-press drag reorder.
    @ViewBuilder
    private func playlistList(for playlist: PlaylistDetailInfo) -> some View {
        List {
            header(for: playlist)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)

            if viewModel.autoRoute != nil {
                sortControls
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }

            if playlist.songs.isEmpty {
                VStack(spacing: 8) {
                    Spacer().frame(height: 40)
                    Text("No songs found")
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .listRowInsets(EdgeInsets())
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
            } else if isEditable {
                ForEach(Array(playlist.songs.enumerated()), id: \.offset) { index, song in
                    songRow(song: song, index: index, in: playlist, editable: true)
                }
                .onMove { moveSongs($0, to: $1, in: playlist) }
            } else {
                ForEach(Array(playlist.songs.enumerated()), id: \.offset) { index, song in
                    songRow(song: song, index: index, in: playlist, editable: false)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
    }

    @ViewBuilder
    private func songRow(song: SongItem, index: Int, in playlist: PlaylistDetailInfo, editable: Bool) -> some View {
        let row = SongRowView(song: song, onTap: { playSong(song, in: playlist) }, onNavigate: { pendingRoute = $0 })
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
            .overlay(alignment: .bottom) {
                if index < playlist.songs.count - 1 {
                    Divider()
                        .padding(.leading, 68)
                }
            }
        if editable {
            row.onDrag {
                NSItemProvider(object: song.videoId as NSString)
            }
        } else {
            row
        }
    }

    /// Drag-reorder commit: optimistic local reorder, then remote
    /// `playlist/edit` move (or local map rewrite for device playlists).
    private func moveSongs(_ source: IndexSet, to destination: Int, in playlist: PlaylistDetailInfo) {
        guard let movedFrom = source.first,
              playlist.songs.indices.contains(movedFrom) else { return }
        var songs = playlist.songs
        songs.move(fromOffsets: source, toOffset: destination)
        guard let movedTo = songs.firstIndex(of: playlist.songs[movedFrom]) else { return }

        let moved = songs[movedTo]
        let successor = movedTo + 1 < songs.count ? songs[movedTo + 1] : nil
        let predecessor = movedTo > 0 ? songs[movedTo - 1] : nil
        let reordered = songs
        viewModel.playlist?.songs = songs
        print("[PlaylistDetail] move \(movedFrom)→\(destination) movedTo=\(movedTo) "
            + "movedSetId=\(moved.setVideoId ?? "nil") "
            + "succSetId=\(successor?.setVideoId ?? "nil") predSetId=\(predecessor?.setVideoId ?? "nil") "
            + "entityBrowseId=\(playlistEntity?.browseId ?? "nil")")

        Task {
            do {
                if playlistEntity?.browseId == nil {
                    // Local playlist: rewrite map positions.
                    try await DatabaseService.shared.write { db in
                        try db.execute(
                            sql: "DELETE FROM playlist_song_map WHERE playlist_id = ?",
                            arguments: [playlistId]
                        )
                        for (i, song) in reordered.enumerated() {
                            try PlaylistSongMap(
                                id: nil, playlistId: playlistId, songId: song.videoId,
                                position: i, setVideoId: song.setVideoId
                            ).insert(db, onConflict: .ignore)
                        }
                    }
                    return
                }
                guard let movedSetId = moved.setVideoId, !movedSetId.isEmpty else {
                    await viewModel.load()
                    return
                }
                if let successorSetId = successor?.setVideoId {
                    try await SyncBridge.mutations.moveInPlaylistBefore(
                        playlistId: playlistId,
                        setVideoId: movedSetId,
                        successorSetVideoId: successorSetId
                    )
                } else if successor == nil {
                    // Landed at the end — a nil successor means "move to end".
                    try await SyncBridge.mutations.moveInPlaylistBefore(
                        playlistId: playlistId,
                        setVideoId: movedSetId
                    )
                } else if let predecessorSetId = predecessor?.setVideoId {
                    try await SyncBridge.mutations.moveInPlaylistAfter(
                        playlistId: playlistId,
                        setVideoId: movedSetId,
                        predecessorSetVideoId: predecessorSetId
                    )
                } else {
                    await viewModel.load()
                    return
                }
                await viewModel.load()
            } catch {
                print("[PlaylistDetail] move failed: \(error)")
                await viewModel.load()
            }
        }
    }

    /// Dumps the first playlist page JSON to the app container for debugging
    /// parser misses (e.g. a header renderer we don't recognize).
    static func dumpPageJSON(_ json: [String: Any], playlistId: String) -> String? {
        do {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            let dir = docs.appendingPathComponent("playlist-debug", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("\(playlistId)-\(Int(Date().timeIntervalSince1970)).json")
            let data = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            try data.write(to: fileURL)
            return fileURL.path
        } catch {
            return nil
        }
    }

    @ViewBuilder
    private func header(for playlist: PlaylistDetailInfo) -> some View {
        VStack(spacing: 12) {
            // Playlist artwork
            if let thumbnailUrl = playlist.thumbnailUrl {
                HeroArtworkView(url: thumbnailUrl)
            } else {
                let songArtwork = playlist.songs.compactMap(\.thumbnailUrl)
                if songArtwork.count >= 4 {
                    ArtworkMosaicView(urls: songArtwork)
                } else if let firstArtwork = songArtwork.first {
                    HeroArtworkView(url: firstArtwork)
                } else {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
                        .frame(width: 200, height: 200)
                        .overlay(
                            Image(systemName: "music.note.list")
                                .font(.system(size: 60))
                                .foregroundColor(.white.opacity(0.8))
                        )
                        .shadow(color: .black.opacity(0.2), radius: 12, y: 4)
                }
            }

            // Playlist title
            Text(playlist.title)
                .font(.title2)
                .fontWeight(.bold)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)

            // Metadata: song count | duration
            let metaParts = metaStrings(for: playlist)
            if !metaParts.isEmpty {
                Text(metaParts.joined(separator: " | "))
                    .font(.subheadline)
                    .foregroundStyle(.tertiary)
            }

            // Author row: avatar + name, clickable → artist detail
            if let authorName = playlist.authorName {
                Group {
                    if let authorId = playlist.authorBrowseId {
                        NavigationLink(value: DetailRoute.artist(browseId: authorId)) {
                            authorRow(name: authorName, avatarUrl: playlist.authorAvatarUrl)
                        }
                        .buttonStyle(.plain)
                    } else {
                        authorRow(name: authorName, avatarUrl: playlist.authorAvatarUrl)
                    }
                }
            }

            // Description (only if fetched, no fallback)
            if let desc = playlist.descriptionText, !desc.isEmpty {
                Text(desc)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(3)
                    .padding(.horizontal, 32)
                    .padding(.top, 4)
            }

            // Action buttons: shuffle, play
            PlaybackControlsView(
                showsMore: true,
                onPlay: { playAll(playlist) },
                onShuffle: { shufflePlay(playlist) },
                onMore: { showMoreSheet = true }
            )
        }
        .padding(.vertical, 16)
        .sheet(isPresented: $showMoreSheet) {
            PlaylistMoreSheet(
                playlist: playlist,
                onSync: { Task { await viewModel.load() } }
            )
        }
    }

    @ViewBuilder
    private func authorRow(name: String, avatarUrl: String?) -> some View {
        HStack(spacing: 8) {
            if let avatarUrl {
                AsyncImageView(url: avatarUrl)
                    .frame(width: 24, height: 24)
                    .clipShape(Circle())
            } else {
                Image(systemName: "person.circle.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Text(name)
                .font(.subheadline)
                .fontWeight(.medium)
                .foregroundColor(.secondary)
        }
    }

    @ViewBuilder
    private var sortControls: some View {
        HStack {
            Spacer()
            switch viewModel.autoRoute {
            case .likedSongs:
                Picker("Sort", selection: Binding(
                    get: { viewModel.autoSongSort },
                    set: { viewModel.autoSongSort = $0 }
                )) {
                    ForEach(LibrarySongSort.allCases) { sort in
                        Text(sort.displayName).tag(sort)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: viewModel.autoSongSort) {
                    Task { await viewModel.load() }
                }
            case .topSongs:
                Picker("Period", selection: Binding(
                    get: { viewModel.autoTopPeriod },
                    set: { viewModel.autoTopPeriod = $0 }
                )) {
                    ForEach(TopPeriod.allCases) { period in
                        Text(period.displayName).tag(period)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: viewModel.autoTopPeriod) {
                    Task { await viewModel.load() }
                }
            case nil:
                EmptyView()
            }
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
    }

    // MARK: - Actions

    private func playAll(_ playlist: PlaylistDetailInfo) {
        PlaybackQueue.play(playlist.songs, log: Log.playlistDetail, context: "playAll")
    }

    private func shufflePlay(_ playlist: PlaylistDetailInfo) {
        PlaybackQueue.playShuffled(playlist.songs, log: Log.playlistDetail, context: "shufflePlay")
    }

    private func playSong(_ song: SongItem, in playlist: PlaylistDetailInfo) {
        PlaybackQueue.play(song, in: playlist.songs, log: Log.playlistDetail, context: "playSong")
    }

    // MARK: - Helpers

    /// Builds metadata strings like "50 songs • 3:25:10"
    private func metaStrings(for playlist: PlaylistDetailInfo) -> [String] {
        var parts: [String] = []
        if playlist.songCount > 0 { parts.append("\(playlist.songCount) song\(playlist.songCount != 1 ? "s" : "")") }
        if playlist.duration > 0 { parts.append(playlist.duration.formattedDuration) }
        return parts
    }
}

// MARK: - Add Song to Playlist Sheet

struct AddSongToPlaylistView: View {
    let playlistId: String
    let onDone: () async -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var songs: [SongEntity] = []
    @State private var searchText = ""
    @State private var isLoading = true
    @State private var addingIds = Set<String>()

    private var filteredSongs: [SongEntity] {
        if searchText.isEmpty { return songs }
        let q = searchText.lowercased()
        return songs.filter {
            $0.title.lowercased().contains(q) ||
            ($0.artistName?.lowercased().contains(q) ?? false)
        }
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView(LocalizedStringKey("Loading songs..."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if songs.isEmpty {
                    ContentUnavailableView(
                        "No songs found",
                        systemImage: "music.note",
                        description: Text("Songs you like will appear here")
                    )
                } else {
                    List {
                        ForEach(filteredSongs, id: \.id) { song in
                            HStack(spacing: 12) {
                                AsyncImageView(url: song.thumbnailUrl)
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 4))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(song.title)
                                        .font(.subheadline)
                                        .fontWeight(.medium)
                                        .lineLimit(1)
                                    if let artist = song.artistName {
                                        Text(artist)
                                            .font(.caption)
                                            .foregroundColor(.secondary)
                                            .lineLimit(1)
                                    }
                                }

                                Spacer()

                                if addingIds.contains(song.id) {
                                    ProgressView()
                                } else {
                                    Button("Add") {
                                        Task { await addSong(song) }
                                    }
                                    .font(.subheadline)
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                    .searchable(text: $searchText, prompt: "Search songs")
                }
            }
            .navigationTitle("Add Songs")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task {
                await loadSongs()
            }
        }
    }

    private func loadSongs() async {
        defer { isLoading = false }
        do {
            // Fetch songs that have actual titles
            songs = try await DatabaseService.shared.fetchAll(
                SongEntity.self,
                sql: "SELECT * FROM song WHERE title != '' ORDER BY create_date DESC LIMIT 200"
            )
        } catch {
            Log.addSong.error("Failed to load songs: \(error)")
        }
    }

    private func addSong(_ song: SongEntity) async {
        addingIds.insert(song.id)
        do {
            try await SyncBridge.mutations.addToPlaylist(playlistId: playlistId, songId: song.id)
            await onDone()
            dismiss()
        } catch {
            Log.addSong.error("Failed to add song: \(error)")
        }
        addingIds.remove(song.id)
    }
}
