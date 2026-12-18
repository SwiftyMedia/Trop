//
//  PersonalizationService.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import Foundation
import GRDB

actor PersonalizationService {
    nonisolated static let shared = PersonalizationService()
    private let db = DatabaseService.shared
    private let innerTube = InnerTubeClient.tropShared

    private var enrichmentTasks: [Task<Void, Never>] = []

    /// Today's Quick Picks, kept across launches; only pull to refresh deals new ones
    private struct QuickPicksHand: Codable {
        var day: String
        var ids: [String]
    }

    private static let quickPicksHandKey = "personalization.quickPicksHand"

    /// Today's Daily Discover, shared by overlapping Home loads so radios are fetched once
    private var dailyDiscover: (day: String, task: Task<[SongItem], Never>)?

    // MARK: - Phase 1: Local sections (fast, load immediately)

    func reshuffleQuickPicks() {
        UserDefaults.standard.removeObject(forKey: Self.quickPicksHandKey)
    }

    func buildQuickPicks(limit: Int = 12) async -> HomeSection {
        guard let songs = try? await db.fetchLikedSongs(), !songs.isEmpty else {
            return .quickPicks(items: [])
        }
        let picked = await todaysQuickPicks(pool: songs, limit: max(limit, 1))
        let section = HomeSection.quickPicks(items: picked.toSongItems().map(YTItem.song))
        let task = Task { [weak self] in
            guard let self else { return }
            await self.enrichLikedSongs(songs: picked)
        }
        recordEnrichment(task)
        return section
    }

    /// Stored, not re-dealt: the pool (most-played liked songs) shifts with every play
    private func todaysQuickPicks(pool: [SongEntity], limit: Int) async -> [SongEntity] {
        let day = SeededGenerator.dayKey()
        var hand: [SongEntity] = []
        if let data = UserDefaults.standard.data(forKey: Self.quickPicksHandKey),
           let stored = try? JSONDecoder().decode(QuickPicksHand.self, from: data),
           stored.day == day {
            do {
                // Read back by id: songs may have left the pool; unliked ones drop out
                let rows = try await db.read { db in
                    try SongEntity.filter(keys: stored.ids).filter(Column("liked") == true).fetchAll(db)
                }
                let byId = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                hand = stored.ids.compactMap { byId[$0] }
            } catch {
                Log.personalization.error("Quick Picks: reading today's songs failed: \(error)")
            }
        }
        guard hand.count < limit else { return Array(hand.prefix(limit)) }
        let held = Set(hand.map(\.id))
        hand += pool.filter { !held.contains($0.id) }.shuffled().prefix(limit - hand.count)
        if let data = try? JSONEncoder().encode(QuickPicksHand(day: day, ids: hand.map(\.id))) {
            UserDefaults.standard.set(data, forKey: Self.quickPicksHandKey)
        }
        return hand
    }

    /// Recent songs come from the account's YouTube Music history when `remoteHistory`, else from local plays
    func buildKeepListening(remoteHistory: Bool) async -> HomeSection {
        var items: [YTItem] = []
        var recentSongs: [SongEntity] = []

        if remoteHistory {
            items = await remoteRecentSongs(limit: 6).map(YTItem.song)
        } else if let fetched = try? await db.fetchRecentSongs(days: 30, limit: 6) {
            recentSongs = fetched
            items = fetched.map { .song(SongItem(entity: $0)) }
        }

        if let albums = try? await db.fetchAlbums(limit: 4) {
            for album in albums where items.count < 12 {
                items.append(.album(AlbumItem(entity: album)))
            }
        }

        if let artists = try? await db.fetchArtists(limit: 4) {
            for artist in artists where items.count < 16 {
                items.append(.artist(ArtistItem(entity: artist)))
            }
        }

        let section = HomeSection.keepListening(items: items)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.enrichLikedSongs(songs: recentSongs)
        }
        recordEnrichment(task)
        return section
    }

    /// The latest distinct songs in the account's YouTube Music history
    private func remoteRecentSongs(limit: Int) async -> [SongItem] {
        do {
            let page = try await innerTube.musicHistory()
            var seen = Set<String>()
            let songs = page.sections.flatMap(\.items).map { SongItem(history: $0.song) }
            return Array(songs.filter { seen.insert($0.videoId).inserted }.prefix(limit))
        } catch {
            Log.personalization.error("Keep Listening: remote history failed: \(error)")
            return []
        }
    }

    private func enrichLikedSongs(songs: [SongEntity]) async {
        for entity in songs where entity.title.isEmpty {
            guard let metadata = try? await fetchSongMetadata(videoId: entity.id),
                  !metadata.title.isEmpty else { continue }
            let enriched = SongEntity(sync: SyncSong.merging(entity.toSync(), with: metadata))
            try? await db.save(enriched)
        }
    }

    func buildForgottenFavorites() async -> HomeSection {
        guard let songs = try? await db.fetchForgottenFavorites(days: 60, limit: 10), !songs.isEmpty else {
            return .forgottenFavorites(items: [])
        }
        let initialItems = songs.toSongItems().map(YTItem.song)
        let section = HomeSection.forgottenFavorites(items: initialItems)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.enrichForgottenFavorites()
        }
        recordEnrichment(task)
        return section
    }

    private func enrichForgottenFavorites() async {
        guard let songs = try? await db.fetchForgottenFavorites(days: 60, limit: 10) else { return }
        let toEnrich = songs.filter { $0.title.isEmpty }.prefix(3)
        guard !toEnrich.isEmpty else { return }
        var didEnrich = false
        for entity in toEnrich {
            guard let metadata = try? await fetchSongMetadata(videoId: entity.id),
                  !metadata.title.isEmpty else { continue }
            let enriched = SongEntity(sync: SyncSong.merging(entity.toSync(), with: metadata))
            try? await db.save(enriched)
            didEnrich = true
        }
        if didEnrich {
            await MainActor.run {
                NotificationCenter.default.post(name: .personalizationDataUpdated, object: nil)
            }
        }
    }

    // MARK: - Phase 2: API-based sections (load in background)

    func buildAccountPlaylists() async -> HomeSection {
        guard await isLoggedIn() else { return .accountPlaylists(items: []) }
        do {
            let json = try await innerTube.browse(browseId: "FEmusic_liked_playlists")
            let playlists = LibraryBrowseParser.parsePlaylists(from: json)
            let items = playlists.map {
                YTItem.playlist(PlaylistItem(
                    id: $0.browseId, title: $0.title,
                    author: nil, thumbnailUrl: $0.thumbnailUrl,
                    songCount: $0.songCount
                ))
            }
            return .accountPlaylists(items: items)
        } catch {
            return .accountPlaylists(items: [])
        }
    }

    /// Built once per local day and saved; needs liked songs, not an account
    func buildDailyDiscover() async -> HomeSection {
        let day = SeededGenerator.dayKey()
        let task: Task<[SongItem], Never>
        if let current = dailyDiscover, current.day == day {
            task = current.task
        } else {
            task = Task { [weak self] in await self?.loadOrMixDailyDiscover(day: day) ?? [] }
            dailyDiscover = (day, task)
        }
        let songs = await task.value
        // Nothing yet (offline, no likes): retry on the next load
        if songs.isEmpty, dailyDiscover?.task == task { dailyDiscover = nil }
        return .dailyDiscover(items: songs.map(YTItem.song))
    }

    func buildSimilarRecommendations() async -> [HomeSection] {
        guard await isLoggedIn() else { return [] }
        guard let topArtists = try? await db.fetchArtists(limit: 3), !topArtists.isEmpty else {
            return []
        }

        var sections: [HomeSection] = []
        for artist in topArtists.prefix(3) {
            guard sections.count < 3 else { break }
            guard let page = try? await innerTube.browse(browseId: artist.id),
                  let items = parseRelatedArtists(from: page, excluding: artist.id) else { continue }
            let title = String(
                format: NSLocalizedString("Similar to %@", comment: "Similar artist section title"),
                artist.name
            )
            sections.append(.similarRecommendation(items: items, title: title))
        }
        return sections
    }

    func buildFromTheCommunity() async -> HomeSection {
        guard await isLoggedIn() else { return .fromTheCommunity(items: []) }
        guard let topArtists = try? await db.fetchArtists(limit: 3), !topArtists.isEmpty else {
            return .fromTheCommunity(items: [])
        }

        var seenIds = Set<String>()
        var communityPlaylists: [YTItem] = []

        for artist in topArtists {
            guard communityPlaylists.count < 5 else { break }
            guard let json = try? await innerTube.browse(browseId: artist.id) else { continue }
            let playlists = LibraryBrowseParser.extractCommunityPlaylists(from: json)
            for playlist in playlists {
                let pid = LibraryBrowseParser.normalizePlaylistId(playlist.browseId)
                guard !seenIds.contains(pid) else { continue }
                seenIds.insert(pid)
                communityPlaylists.append(.playlist(PlaylistItem(
                    id: pid, title: playlist.title,
                    author: nil, thumbnailUrl: playlist.thumbnailUrl,
                    songCount: playlist.songCount
                )))
                if communityPlaylists.count >= 5 { break }
            }
        }

        return .fromTheCommunity(items: communityPlaylists)
    }

    // MARK: - Helpers

    /// Tracks a background enrichment task so `drainEnrichments()` can
    /// wait for it to complete.
    private func recordEnrichment(_ task: Task<Void, Never>) {
        enrichmentTasks.append(task)
        Task { [weak self] in
            await task.value
            await self?.removeEnrichment(task)
        }
    }

    private func removeEnrichment(_ task: Task<Void, Never>) {
        enrichmentTasks.removeAll { $0 == task }
    }

    /// Awaits all in-flight background enrichment tasks. Use this before
    /// re-reading derived state so the next query sees freshly-saved data.
    func drainEnrichments() async {
        let tasks = enrichmentTasks
        for task in tasks { await task.value }
    }

    private func fetchSongMetadata(videoId: String) async throws -> SongMetadata? {
        let json: [String: Any]
        do {
            json = try await innerTube.player(videoId: videoId)
        } catch {
            return nil
        }
        guard let videoDetails = json["videoDetails"] as? [String: Any] else { return nil }
        let title = videoDetails["title"] as? String ?? ""
        let author = videoDetails["author"] as? String
        let lengthSeconds = videoDetails["lengthSeconds"] as? String
        let duration = lengthSeconds.flatMap { Int($0) } ?? 0
        var thumbnailUrl: String?
        if let thumbs = videoDetails["thumbnail"] as? [String: Any],
           let list = thumbs["thumbnails"] as? [[String: Any]] {
            thumbnailUrl = list.last?["url"] as? String
        }
        guard !title.isEmpty else { return nil }
        return SongMetadata(title: title, artistName: author, thumbnailUrl: thumbnailUrl, duration: duration, albumName: nil)
    }

    private func isLoggedIn() async -> Bool {
        let store = CookieStore()
        return await store.isLoggedIn()
    }

    func fetchRadio(videoId: String) async throws -> (songs: [SongItem], currentIndex: Int) {
        try await fetchRadio(videoId: videoId, options: .default)
    }

    func fetchRadio(videoId: String, options: RadioOptions) async throws -> (songs: [SongItem], currentIndex: Int) {
        let playlistId = "RDAMVM\(videoId)"
        let json = try await innerTube.next(videoId: videoId, playlistId: playlistId)
        let panel = try extractPlaylistPanel(from: json)
        var songs: [(SongItem, Bool)] = []
        for entry in panel.contents {
            guard songs.count < 50 else { break }
            if let renderer = entry["playlistPanelVideoRenderer"] as? [String: Any],
               let song = parsePlaylistPanelVideoRenderer(renderer) {
                songs.append((song, renderer["selected"] as? Bool ?? false))
            }
        }
        guard !songs.isEmpty else { throw NSError(domain: "fetchRadio", code: 1, userInfo: [:]) }
        let currentIndex = songs.firstIndex(where: { $0.1 }) ?? 0
        var resultSongs = songs.map(\.0)
        if let automixItems = await tryResolveAutomix(from: panel) {
            let deduped = automixItems.filter { a in !resultSongs.contains(where: { $0.videoId == a.videoId }) }
            resultSongs += deduped
        }
        switch options.style {
        case .similar:
            break
        case .variety:
            if resultSongs.count > 2 {
                let head = Array(resultSongs.prefix(2))
                let tail = Array(resultSongs.dropFirst(2)).shuffled()
                resultSongs = head + tail
            }
        case .deepCuts:
            if resultSongs.count > 5 {
                resultSongs = Array(resultSongs.dropFirst(3))
            }
        }
        if !options.allowExplicit {
            resultSongs = resultSongs.filter { !$0.isExplicit }
        }
        resultSongs = Array(resultSongs.prefix(max(1, options.limit)))
        guard !resultSongs.isEmpty else { throw NSError(domain: "fetchRadio", code: 1, userInfo: [:]) }
        let clampedIndex = min(currentIndex, resultSongs.count - 1)
        return (resultSongs, clampedIndex)
    }

    private struct PlaylistPanel { let contents: [[String: Any]] }

    private func extractPlaylistPanel(from json: [String: Any]) throws -> PlaylistPanel {
        guard let contents = json["contents"] as? [String: Any],
              let singleColumn = contents["singleColumnMusicWatchNextResultsRenderer"] as? [String: Any],
              let tabbed = singleColumn["tabbedRenderer"] as? [String: Any],
              let watchNext = tabbed["watchNextTabbedResultsRenderer"] as? [String: Any],
              let tabs = watchNext["tabs"] as? [[String: Any]],
              let firstTab = tabs.first,
              let tabRenderer = firstTab["tabRenderer"] as? [String: Any],
              let content = tabRenderer["content"] as? [String: Any],
              let queueRenderer = content["musicQueueRenderer"] as? [String: Any],
              let queueContent = queueRenderer["content"] as? [String: Any],
              let playlistPanel = queueContent["playlistPanelRenderer"] as? [String: Any],
              let panelContents = playlistPanel["contents"] as? [[String: Any]] else {
            throw NSError(domain: "fetchRadio", code: 2, userInfo: [:])
        }
        return PlaylistPanel(contents: panelContents)
    }

    private func tryResolveAutomix(from panel: PlaylistPanel) async -> [SongItem]? {
        guard let lastEntry = panel.contents.last,
              let automix = lastEntry["automixPreviewVideoRenderer"] as? [String: Any],
              let content = automix["content"] as? [String: Any],
              let autoRenderer = content["automixPlaylistVideoRenderer"] as? [String: Any],
              let navEndpoint = autoRenderer["navigationEndpoint"] as? [String: Any],
              let watchPlaylist = navEndpoint["watchPlaylistEndpoint"] as? [String: Any],
              let playlistId = watchPlaylist["playlistId"] as? String else { return nil }
        let autoVideoId = watchPlaylist["videoId"] as? String
        guard let autoJson = try? await innerTube.next(videoId: autoVideoId, playlistId: playlistId),
              let autoPanel = try? extractPlaylistPanel(from: autoJson) else { return nil }
        var songs: [SongItem] = []
        for entry in autoPanel.contents {
            guard songs.count < 50 else { break }
            if let renderer = entry["playlistPanelVideoRenderer"] as? [String: Any],
               let song = parsePlaylistPanelVideoRenderer(renderer) { songs.append(song) }
        }
        return songs.isEmpty ? nil : songs
    }

    private func parsePlaylistPanelVideoRenderer(_ renderer: [String: Any]) -> SongItem? {
        guard let vid = renderer["videoId"] as? String else { return nil }
        let title = InnerTubeJSON.runsText(renderer["title"] as? [String: Any]) ?? "Unknown"
        let bylineRuns = InnerTubeJSON.rawRuns(renderer["longBylineText"] as? [String: Any] ?? renderer["shortBylineText"] as? [String: Any])
        let artists = parseArtists(from: bylineRuns)
        let thumbnail = InnerTubeJSON.nestedThumbnailURL(renderer)
        let duration = DurationFormat.parseRendererDuration(renderer)
        return SongItem(
            videoId: vid, title: title, artists: artists, duration: duration,
            thumbnailUrl: thumbnail, isExplicit: InnerTubeBadges.isExplicit(renderer), musicVideoType: VideoAvailability.rowMusicVideoType(renderer)
        )
    }

    private func parseArtists(from bylineRuns: [[String: Any]]) -> [YTArtist] {
        ArtistCredits.parse(runs: bylineRuns).map { YTArtist(name: $0.name, id: $0.browseId) }
    }

    /// Artists from an artist page's "Fans might also like" shelf
    private func parseRelatedArtists(from json: [String: Any], excluding artistId: String) -> [YTItem]? {
        guard let sections = BrowseLens.browseSections(json) else { return nil }
        var items: [YTItem] = []
        var seen: Set<String> = [artistId]
        for section in sections {
            guard let carousel = section["musicCarouselShelfRenderer"] as? [String: Any],
                  let contents = carousel["contents"] as? [[String: Any]] else { continue }
            for entry in contents where items.count < 10 {
                guard let twoRow = entry["musicTwoRowItemRenderer"] as? [String: Any] else { continue }
                let pageType = HomePageParser.extractPageType(twoRow)
                guard pageType == "MUSIC_PAGE_TYPE_ARTIST" || pageType == "MUSIC_PAGE_TYPE_USER_CHANNEL",
                      let artist = ArtistItem.from(twoRow),
                      seen.insert(artist.browseId).inserted else { continue }
                items.append(.artist(artist))
            }
        }
        return items.isEmpty ? nil : items
    }
}

// MARK: - Daily Discover

extension PersonalizationService {
    private static let dailyDiscoverSize = 25
    /// Below this many new songs, known ones top up the mix
    private static let dailyDiscoverMinimum = 15
    private static let dailyDiscoverSeedCount = 3
    private static let dailyDiscoverPerArtist = 2

    fileprivate struct DailyDiscoverMix: Codable {
        let day: String
        let songs: [SongItem]
    }

    private func loadOrMixDailyDiscover(day: String) async -> [SongItem] {
        if let saved = loadDailyDiscover(), saved.day == day, !saved.songs.isEmpty {
            return saved.songs
        }
        let songs = await mixDailyDiscover(day: day)
        if !songs.isEmpty { saveDailyDiscover(DailyDiscoverMix(day: day, songs: songs)) }
        return songs
    }

    /// Radios from three day-seeded picks of the most-played liked songs, interleaved so no seed dominates
    fileprivate func mixDailyDiscover(day: String) async -> [SongItem] {
        let favourites: [SongEntity]
        let knownIds: Set<String>
        do {
            favourites = try await db.fetchLikedSongs()
            let liked = try await db.fetchAllLikedSongs()
            let recent = try await db.fetchRecentSongs(days: 14, limit: 500)
            knownIds = Set(liked.map(\.id)).union(recent.map(\.id))
        } catch {
            Log.personalization.error("Daily Discover: reading the library failed: \(error)")
            return []
        }
        guard !favourites.isEmpty else { return [] }

        var generator = SeededGenerator(seed: "daily-discover-\(day)")
        let seedIds = favourites.map(\.id).sorted()
            .shuffled(using: &generator)
            .prefix(Self.dailyDiscoverSeedCount)
        let radios = await withTaskGroup(of: (Int, [SongItem]).self) { group in
            for (index, seedId) in seedIds.enumerated() {
                group.addTask { [weak self] in
                    guard let self else { return (index, []) }
                    do {
                        return (index, try await self.fetchRadio(videoId: seedId).songs)
                    } catch {
                        Log.personalization.error("Daily Discover: radio for \(seedId) failed: \(error)")
                        return (index, [])
                    }
                }
            }
            var byIndex: [Int: [SongItem]] = [:]
            for await (index, songs) in group { byIndex[index] = songs }
            return (0..<seedIds.count).map { byIndex[$0] ?? [] }
        }
        return Self.pickDailyDiscover(from: radios, seedIds: Set(seedIds), knownIds: knownIds)
    }

    /// Radios in turns; new songs first (not a seed, not liked, unplayed for two weeks, two per artist at most)
    private static func pickDailyDiscover(
        from radios: [[SongItem]],
        seedIds: Set<String>,
        knownIds: Set<String>
    ) -> [SongItem] {
        var fresh: [SongItem] = []
        var known: [SongItem] = []
        var seen = seedIds
        var perArtist: [String: Int] = [:]
        let longest = radios.map(\.count).max() ?? 0
        for position in 0..<longest {
            for radio in radios where position < radio.count {
                let song = radio[position]
                guard seen.insert(song.videoId).inserted else { continue }
                if knownIds.contains(song.videoId) {
                    known.append(song)
                    continue
                }
                let artist = song.artists.first?.name.lowercased() ?? ""
                if !artist.isEmpty {
                    guard perArtist[artist, default: 0] < dailyDiscoverPerArtist else { continue }
                    perArtist[artist, default: 0] += 1
                }
                fresh.append(song)
            }
        }
        var mix = Array(fresh.prefix(dailyDiscoverSize))
        if mix.count < dailyDiscoverMinimum {
            mix += known.prefix(dailyDiscoverMinimum - mix.count)
        }
        return mix
    }

    private static var dailyDiscoverURL: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("daily-discover.json")
    }

    fileprivate func loadDailyDiscover() -> DailyDiscoverMix? {
        guard let url = Self.dailyDiscoverURL, FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        do {
            return try JSONDecoder().decode(DailyDiscoverMix.self, from: Data(contentsOf: url))
        } catch {
            Log.personalization.error("Daily Discover: reading the saved mix failed: \(error)")
            return nil
        }
    }

    fileprivate func saveDailyDiscover(_ mix: DailyDiscoverMix) {
        guard let url = Self.dailyDiscoverURL else { return }
        do {
            try JSONEncoder().encode(mix).write(to: url, options: .atomic)
        } catch {
            Log.personalization.error("Daily Discover: saving the mix failed: \(error)")
        }
    }
}
