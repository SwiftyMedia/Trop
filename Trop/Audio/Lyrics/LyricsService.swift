//
//  LyricsService.swift
//  Trop
//
//  Created by 686udjie on 16/07/2026.
//

import Foundation
import GRDB

extension Notification.Name {
    static let tropLyricsDidUpdate = Notification.Name("TropLyricsDidUpdate")
}

struct LyricLine: Identifiable, Equatable, Sendable {
    let id = UUID()
    let text: String
    let startTime: TimeInterval?

    static let placeholder = LyricLine(text: "♪", startTime: nil)
}

@MainActor
@Observable
final class LyricsState {
    static let shared = LyricsState()

    /// Songs with confirmed lyrics. Populated by preload/fetch.
    var availableVideoIds: Set<String> = []
    var providerName: String?
    var refreshToken: Int = 0

    private init() {}
}

actor LyricsService {
    static let shared = LyricsService()

    private var cache: [String: [LyricLine]] = [:]
    /// Provider that produced each cached lookup, so the "Lyrics from …"
    /// label survives cache hits and is not lost after a view reload.
    private var providerNames: [String: String] = [:]
    private var customs: [String: (lines: [LyricLine], providerName: String)] = [:]
    private var inFlight: [String: Task<FetchResult, Error>] = [:]
    /// Identifies which task currently owns `inFlight[videoId]`, so a
    /// cancelled lookup can't remove the replacement started by `refresh`.
    private var inFlightToken: [String: UUID] = [:]
    private var cachedQueries: [String: QueryKey] = [:]
    private var recentMisses: [String: Miss] = [:]
    private var inFlightQueries: [String: QueryKey] = [:]
    /// Songs looked up outside the queue, such as downloads prefetching offline lyrics
    private var queryHints: [String: SongItem] = [:]
    private static let missTTL: TimeInterval = 5 * 60
    /// Lifetime of stored lyrics for songs that aren't downloaded
    private static let storedTTL: TimeInterval = 180 * 24 * 60 * 60

    private struct Miss {
        let at: Date
        let query: QueryKey
        let providers: [String]

        func matches(_ query: QueryKey, providers: [String]) -> Bool {
            self.query == query && self.providers == providers
                && Date().timeIntervalSince(at) < LyricsService.missTTL
        }
    }

    private struct QueryKey: Equatable, Sendable {
        let title: String
        let artist: String
        let album: String?
        let duration: Int?

        init(_ query: LyricsQuery) {
            title = query.title
            artist = query.artist
            album = query.album
            duration = query.durationSeconds
        }

        init?(stored: LyricsCacheEntity) {
            guard let title = stored.queryTitle, let artist = stored.queryArtist else { return nil }
            self.title = title
            self.artist = artist
            album = stored.queryAlbum
            duration = stored.queryDuration
        }
    }

    private struct StoredLyrics: Sendable {
        let lines: [LyricLine]
        let providerName: String?
        let query: QueryKey?
    }

    private init() {}

    private static func customKey(_ videoId: String) -> String { "lyrics.custom.\(videoId)" }
    private static func customProviderKey(_ videoId: String) -> String { "lyrics.customProvider.\(videoId)" }

    private struct FetchResult: Sendable {
        let lines: [LyricLine]
        let providerName: String?
    }

    func fetchLyrics(videoId: String) async throws -> [LyricLine] {
        try await fetchLyrics(videoId: videoId, skipStored: false)
    }

    /// `skipStored` re-asks providers despite stored lyrics (a refresh with better metadata), keeping them as the fallback
    private func fetchLyrics(videoId: String, skipStored: Bool) async throws -> [LyricLine] {
        if let custom = customEntry(for: videoId) {
            await updateAvailability(videoId: videoId, available: true, providerName: custom.providerName)
            return custom.lines
        }
        if let cached = cache[videoId] {
            await updateAvailability(
                videoId: videoId,
                available: !cached.isEmpty,
                providerName: providerNames[videoId]
            )
            return cached
        }
        if let flight = inFlight[videoId] {
            return try await flight.value.lines
        }
        if !skipStored, let stored = await adoptStored(videoId: videoId) {
            return stored
        }
        // From here stored lyrics are only a fallback, after `skipStored` passed them over
        guard let query = await resolveQuery(videoId: videoId) else {
            if skipStored, let stored = await adoptStored(videoId: videoId) { return stored }
            await updateAvailability(videoId: videoId, available: false)
            throw LyricsError.notFound
        }
        let queryKey = QueryKey(query)
        let providers = await LyricsManager.shared.enabledProviderIDs()
        if let miss = recentMisses[videoId], miss.matches(queryKey, providers: providers) {
            if skipStored, let stored = await adoptStored(videoId: videoId) { return stored }
            await updateAvailability(videoId: videoId, available: false)
            throw LyricsError.notFound
        }
        // Another caller may have started the lookup during the awaits above.
        if let flight = inFlight[videoId] {
            return try await flight.value.lines
        }
        let flight = Task<FetchResult, Error> {
            let (lines, providerName) = try await LyricsManager.shared.fetchLyricsReturningProvider(query: query)
            return FetchResult(lines: lines, providerName: providerName)
        }
        let token = UUID()
        inFlight[videoId] = flight
        inFlightToken[videoId] = token
        inFlightQueries[videoId] = queryKey
        do {
            let result = try await flight.value
            if inFlightToken[videoId] == token {
                inFlight.removeValue(forKey: videoId)
                inFlightToken.removeValue(forKey: videoId)
                inFlightQueries.removeValue(forKey: videoId)
            }
            // Only cache successful lookups — empty results should be retried later
            // since lyrics can be matched/published after playback starts.
            if !result.lines.isEmpty {
                cache[videoId] = result.lines
                cachedQueries[videoId] = queryKey
                recentMisses.removeValue(forKey: videoId)
                if let provider = result.providerName {
                    providerNames[videoId] = provider
                }
                await persist(videoId: videoId, lines: result.lines, providerName: result.providerName, query: queryKey)
            } else {
                recentMisses[videoId] = Miss(at: Date(), query: queryKey, providers: providers)
                if skipStored, let stored = await adoptStored(videoId: videoId) { return stored }
            }
            await updateAvailability(videoId: videoId, available: !result.lines.isEmpty, providerName: result.providerName)
            // Lyrics may finish after LyricsView's initial task. Notify the
            // view once for this network result; cached reads do not notify,
            // so this cannot create a reload loop. Only the per-video
            // notification is sent: bumping the global `refreshToken` too made
            // every open lyrics view reload twice, including for preloads of
            // other tracks (`refreshToken` stays for manual edits/refetch).
            if !result.lines.isEmpty {
                await MainActor.run {
                    NotificationCenter.default.post(
                        name: .tropLyricsDidUpdate,
                        object: videoId
                    )
                }
            }
            return result.lines
        } catch {
            if inFlightToken[videoId] == token {
                inFlight.removeValue(forKey: videoId)
                inFlightToken.removeValue(forKey: videoId)
                inFlightQueries.removeValue(forKey: videoId)
            }
            if !(error is CancellationError) {
                // Only a search every provider answered; `.unavailable`
                // (offline, timeout) retries on the next lookup.
                if case LyricsError.notFound = error {
                    recentMisses[videoId] = Miss(at: Date(), query: queryKey, providers: providers)
                }
                if skipStored, let stored = await adoptStored(videoId: videoId) { return stored }
                await updateAvailability(videoId: videoId, available: false)
            }
            throw error
        }
    }

    // MARK: - Manual Manipulations (edit / refetch / search selection / copy)

    /// Raw text of the active lyrics for the editor.
    func editableText(videoId: String) -> String {
        if let custom = customEntry(for: videoId) {
            return LyricsParsing.serializeLines(custom.lines)
        }
        if let cached = cache[videoId] {
            return LyricsParsing.serializeLines(cached)
        }
        return ""
    }

    /// Plain text without timestamps for the clipboard.
    func plainTextForCopy(videoId: String) -> String? {
        if let custom = customEntry(for: videoId) {
            return LyricsParsing.plainText(custom.lines)
        }
        if let cached = cache[videoId] {
            return LyricsParsing.plainText(cached)
        }
        return nil
    }

    /// Stores edited or search-selected lyrics and signals the view to reload.
    func saveCustom(videoId: String, rawText: String, providerName: String?) {
        let lines = LyricsParsing.parseStoredText(rawText)
        guard !lines.isEmpty else { return }
        // Edits keep the existing provider; fresh selections pass their own.
        let provider = providerName
            ?? customs[videoId]?.providerName
            ?? UserDefaults.standard.string(forKey: Self.customProviderKey(videoId))
            ?? "Manual"
        customs[videoId] = (lines, provider)
        UserDefaults.standard.set(rawText, forKey: Self.customKey(videoId))
        UserDefaults.standard.set(provider, forKey: Self.customProviderKey(videoId))
        cache.removeValue(forKey: videoId)
        Task {
            await MainActor.run {
                LyricsState.shared.availableVideoIds.insert(videoId)
                LyricsState.shared.providerName = provider
                LyricsState.shared.refreshToken += 1
            }
        }
    }

    /// Re-fetches from providers; replaces any manual override with the fresh
    /// result (explicit user intent), like Metrolist's refetchLyrics.
    func refetch(videoId: String) async {
        cache.removeValue(forKey: videoId)
        recentMisses.removeValue(forKey: videoId)
        func signalReload() {
            Task { await MainActor.run { LyricsState.shared.refreshToken += 1 } }
        }
        guard let query = await resolveQuery(videoId: videoId),
              let (fetchedLines, fetchedProvider) = try? await LyricsManager.shared.fetchLyricsReturningProvider(query: query),
              !fetchedLines.isEmpty else {
            await updateAvailability(videoId: videoId, available: false)
            signalReload()
            return
        }
        cache[videoId] = fetchedLines
        providerNames[videoId] = fetchedProvider ?? "Manual"
        let raw = LyricsParsing.serializeLines(fetchedLines)
        let provider = fetchedProvider ?? "Manual"
        customs[videoId] = (fetchedLines, provider)
        UserDefaults.standard.set(raw, forKey: Self.customKey(videoId))
        UserDefaults.standard.set(provider, forKey: Self.customProviderKey(videoId))
        await updateAvailability(videoId: videoId, available: true, providerName: provider)
        signalReload()
    }

    private func customEntry(for videoId: String) -> (lines: [LyricLine], providerName: String)? {
        if let entry = customs[videoId] { return entry }
        guard let raw = UserDefaults.standard.string(forKey: Self.customKey(videoId)) else { return nil }
        let lines = LyricsParsing.parseStoredText(raw)
        guard !lines.isEmpty else { return nil }
        let provider = UserDefaults.standard.string(forKey: Self.customProviderKey(videoId)) ?? "Manual"
        let entry = (lines, provider)
        customs[videoId] = entry
        return entry
    }

    func preload(videoId: String, upcoming: [String] = []) async {
        _ = try? await fetchLyrics(videoId: videoId)
        for id in upcoming where cache[id] == nil && customEntry(for: id) == nil {
            _ = try? await fetchLyrics(videoId: id)
        }
    }

    /// Re-runs a lookup after playback resolves authoritative title, artist,
    /// and duration metadata. A first lookup may have started from stale queue
    /// metadata before the player response arrived.
    func refresh(videoId: String) async {
        // Skip the refetch when the authoritative metadata matches what the
        // cached result (or recent miss) was looked up with. Previously every
        // network-resolved play dropped the cache and re-ran the providers,
        // throwing away the lyrics preloaded for that very track.
        if let query = await resolveQuery(videoId: videoId) {
            let key = QueryKey(query)
            if cache[videoId] != nil, cachedQueries[videoId] == key { return }
            if cache[videoId] == nil, let stored = await loadStored(videoId: videoId), stored.query == key {
                await adopt(stored, videoId: videoId)
                return
            }
            if inFlight[videoId] != nil, inFlightQueries[videoId] == key { return }
            let providers = await LyricsManager.shared.enabledProviderIDs()
            if let miss = recentMisses[videoId], miss.matches(key, providers: providers) { return }
        }
        recentMisses.removeValue(forKey: videoId)
        inFlight[videoId]?.cancel()
        inFlight.removeValue(forKey: videoId)
        inFlightToken.removeValue(forKey: videoId)
        cache.removeValue(forKey: videoId)
        providerNames.removeValue(forKey: videoId)
        _ = try? await fetchLyrics(videoId: videoId, skipStored: true)
    }

    // MARK: - Offline storage

    /// Stores lyrics for a downloaded song so they show offline; `song` supplies metadata as it's usually not queued
    func prefetchForOffline(song: SongItem) async {
        let videoId = song.videoId
        if customEntry(for: videoId) != nil { return }
        if let lines = cache[videoId] {
            if await loadStored(videoId: videoId) == nil {
                await persist(
                    videoId: videoId,
                    lines: lines,
                    providerName: providerNames[videoId],
                    query: cachedQueries[videoId]
                )
            }
            return
        }
        if await loadStored(videoId: videoId) != nil { return }
        queryHints[videoId] = song
        defer { queryHints.removeValue(forKey: videoId) }
        do {
            _ = try await fetchLyrics(videoId: videoId, skipStored: true)
        } catch {
            Log.lyrics.debug("Offline lyrics prefetch found nothing for \(videoId): \(error)")
        }
    }

    /// Drops stored lyrics older than `storedTTL` unless the song is downloaded
    func pruneStored() async {
        let cutoff = Date().addingTimeInterval(-Self.storedTTL)
        do {
            try await DatabaseService.shared.write { db in
                try db.execute(
                    sql: """
                        DELETE FROM lyrics_cache
                        WHERE fetched_at < ?
                        AND video_id NOT IN (SELECT id FROM downloaded_track)
                        """,
                    arguments: [cutoff]
                )
            }
        } catch {
            Log.lyrics.error("Pruning stored lyrics failed: \(error)")
        }
    }

    private func loadStored(videoId: String) async -> StoredLyrics? {
        let entity: LyricsCacheEntity?
        do {
            entity = try await DatabaseService.shared.fetchOne(LyricsCacheEntity.self, key: videoId)
        } catch {
            Log.lyrics.error("Reading stored lyrics failed for \(videoId): \(error)")
            return nil
        }
        guard let entity else { return nil }
        let lines = LyricsParsing.parseStoredText(entity.lyrics)
        guard !lines.isEmpty else { return nil }
        return StoredLyrics(lines: lines, providerName: entity.provider, query: QueryKey(stored: entity))
    }

    /// Serves stored lyrics as if just fetched
    private func adoptStored(videoId: String) async -> [LyricLine]? {
        guard let stored = await loadStored(videoId: videoId) else { return nil }
        await adopt(stored, videoId: videoId)
        return stored.lines
    }

    private func adopt(_ stored: StoredLyrics, videoId: String) async {
        cache[videoId] = stored.lines
        if let query = stored.query { cachedQueries[videoId] = query }
        if let provider = stored.providerName { providerNames[videoId] = provider }
        recentMisses.removeValue(forKey: videoId)
        await updateAvailability(videoId: videoId, available: true, providerName: stored.providerName)
    }

    private func persist(videoId: String, lines: [LyricLine], providerName: String?, query: QueryKey?) async {
        let entity = LyricsCacheEntity(
            videoId: videoId,
            lyrics: LyricsParsing.serializeLines(lines),
            provider: providerName,
            queryTitle: query?.title,
            queryArtist: query?.artist,
            queryAlbum: query?.album,
            queryDuration: query?.duration,
            fetchedAt: Date()
        )
        do {
            try await DatabaseService.shared.insertOrReplace(entity)
        } catch {
            Log.lyrics.error("Storing lyrics failed for \(videoId): \(error)")
        }
    }

    private func updateAvailability(videoId: String, available: Bool, providerName: String? = nil) async {
        await MainActor.run {
            if available {
                LyricsState.shared.availableVideoIds.insert(videoId)
            } else {
                LyricsState.shared.availableVideoIds.remove(videoId)
            }
        }
        let currentId = await MainActor.run { NowPlaying.shared.videoId }
        guard currentId == videoId else { return }
        await MainActor.run {
            if available { LyricsState.shared.providerName = providerName }
        }
    }

    private func resolveQuery(videoId: String) async -> LyricsQuery? {
        let info = await MainActor.run {
            let np = NowPlaying.shared
            return (
                title: np.title,
                artist: np.displayArtist,
                album: np.albumTitle.isEmpty ? nil : np.albumTitle,
                duration: np.duration,
                currentId: np.videoId,
                queue: np.queueSongs
            )
        }

        let (npTitle, npArtist, npAlbum, npDuration, currentId, queue) = info

        let title: String
        let artist: String
        let album: String?
        let duration: TimeInterval

        if currentId == videoId, !npTitle.isEmpty, !npArtist.isEmpty {
            title = npTitle
            artist = npArtist
            album = npAlbum
            duration = npDuration
        } else if let song = queryHints[videoId] ?? queue.first(where: { $0.videoId == videoId }) {
            title = song.title
            artist = song.artists.map(\.name).joined(separator: ", ")
            album = song.album?.isEmpty == false ? song.album : nil
            let dur = song.duration > 0 ? song.duration : (DurationCache.get(videoId) ?? 0)
            duration = TimeInterval(dur)
        } else {
            return nil
        }

        guard !title.isEmpty, !artist.isEmpty else { return nil }
        let cleaned = cleanQuery(title: title, artist: artist, album: album)
        return LyricsQuery(
            title: cleaned.title,
            artist: cleaned.artist,
            album: cleaned.album,
            duration: duration > 0 ? duration : 0,
            videoId: videoId
        )
    }

    private struct CleanedQuery {
        let title: String
        let artist: String
        let album: String?
    }

    private func cleanQuery(title: String, artist: String, album: String?) -> CleanedQuery {
        let (extractedTitle, extractedArtist) = Self.extractArtistTitle(from: title, channelArtist: artist)
        let cleanedTitle = Self.cleanTitle(extractedTitle)
        let cleanedArtist = Self.cleanArtist(extractedArtist ?? artist)
        let cleanedAlbum = album.map { Self.cleanAlbum($0) }
        return CleanedQuery(title: cleanedTitle, artist: cleanedArtist, album: cleanedAlbum)
    }

    private static func extractArtistTitle(from rawTitle: String, channelArtist: String) -> (title: String, artist: String?) {
        guard isChannelLike(channelArtist) else { return (rawTitle, nil) }
        let separators = [" - ", " – ", " — "]
        for sep in separators {
            if let range = rawTitle.range(of: sep) {
                let left = String(rawTitle[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                let right = String(rawTitle[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !left.isEmpty, !right.isEmpty else { break }
                // left = real artist, right = real title
                return (right, left)
            }
        }
        return (rawTitle, nil)
    }

    private static func isChannelLike(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !lower.isEmpty else { return false }
        let channelWords = ["music", "channel", "official", "records", "record",
                           "tv", "studio", "entertainment", "4k", "中文", "古风",
                           "chinese", "ort", "ehp", "vip", "lyrics", "mv",
                           "topic", "vevo", "remix", "dj", "radio"]
        return channelWords.contains(where: { lower.contains($0) })
    }

    private static func cleanTitle(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"【[^】]*】"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"「[^」]*」"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"『[^』]*』"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        // Only remove a trailing video/lyrics decorator. Searching for `mv`
        // anywhere corrupts perfectly valid titles such as “Move”.
        s = s.replacingOccurrences(
            of: #"(?i)\s*(?:\||♪|\b(?:official(?:\s+(?:music\s+)?video|audio|lyrics?)?|lyrics?|歌詞|歌词|動態|动态)\b).*$"#,
            with: "",
            options: .regularExpression
        )
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanArtist(_ raw: String) -> String {
        let parts = raw
            .components(separatedBy: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .map { part -> String in
                var p = part
                if let range = p.range(of: " - ") {
                    p = String(p[..<range.lowerBound])
                }
                p = p.replacingOccurrences(of: " - Topic", with: "")
                p = p.replacingOccurrences(of: "-Topic", with: "")
                p = p.replacingOccurrences(of: "Topic", with: "")
                return p.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { !$0.isEmpty }
        return parts.joined(separator: ", ")
    }

    private static func cleanAlbum(_ raw: String) -> String {
        var s = raw
        s = s.replacingOccurrences(of: #"\[[^\]]*\]"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\([^)]*\)"#, with: "", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
