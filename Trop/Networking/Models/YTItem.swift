//
//  YTItem.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import Foundation

struct YTArtist: Codable, Hashable {
    var name: String
    var id: String?
}

/// Bare 4-digit release year segment.
private func parseYear(_ text: String) -> Int? {
    let trimmed = text.trimmingCharacters(in: .whitespaces)
    guard trimmed.count == 4, let year = Int(trimmed), year > 1900, year < 2100 else { return nil }
    return year
}

/// Subtitle stats scraped from a result's runs.
private struct ItemStats {
    var viewCount: Int64?
    var year: Int?
    var startsWithVideo = false
}

/// Scans subtitle segments for view counts and years.
private func extractItemStats(from segments: [[String]]) -> ItemStats {
    var stats = ItemStats()
    for seg in segments {
        for text in seg {
            if stats.viewCount == nil, let v = CountFormat.parseCompactCount(text) { stats.viewCount = v }
            if stats.year == nil, let y = parseYear(text) { stats.year = y }
        }
    }
    stats.startsWithVideo = segments.first?.first?
        .trimmingCharacters(in: .whitespaces).lowercased() == "video"
    return stats
}

enum YTItem {
    case song(SongItem)
    case album(AlbumItem)
    case artist(ArtistItem)
    case playlist(PlaylistItem)
    case podcast(PodcastItem)
    case episode(EpisodeItem)

    var id: String {
        switch self {
        case .song(let s): return s.videoId
        case .album(let a): return a.browseId
        case .artist(let a): return a.browseId
        case .playlist(let p): return p.id
        case .podcast(let p): return p.browseId
        case .episode(let e): return e.videoId
        }
    }

    var title: String {
        switch self {
        case .song(let s): return s.title
        case .album(let a): return a.title
        case .artist(let a): return a.name
        case .playlist(let p): return p.title
        case .podcast(let p): return p.title
        case .episode(let e): return e.title
        }
    }

    var thumbnailUrl: String? {
        switch self {
        case .song(let s): return s.thumbnailUrl
        case .album(let a): return a.thumbnailUrl
        case .artist(let a): return a.thumbnailUrl
        case .playlist(let p): return p.thumbnailUrl
        case .podcast(let p): return p.thumbnailUrl
        case .episode(let e): return e.thumbnailUrl
        }
    }

    var videoId: String? {
        switch self {
        case .song(let s): return s.videoId
        case .episode(let e): return e.videoId
        default: return nil
        }
    }

    var isExplicit: Bool {
        switch self {
        case .song(let s): return s.isExplicit
        case .album(let a): return a.isExplicit
        default: return false
        }
    }

    static func fromResponsiveListItem(_ renderer: JSONNode) -> YTItem? {
        guard renderer["flexColumns"].elements.first != nil else { return nil }

        let title = flexText(renderer, index: 0) ?? "Unknown"
        let thumbnailUrl = renderer.thumbnailURL
        let pageType = HomePageParser.extractPageType(renderer)
        let hasWatch = HomePageParser.hasWatchEndpoint(renderer)

        // Determine isEpisode
        let isNonMusicAudioTrack = (pageType == "MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE")
        let subtitleRuns = flexTextRuns(renderer, index: 1)
        let isFirstSubtitleEpisode = subtitleRuns.first?["text"]?.string?.trimmingCharacters(in: .whitespaces) == "Episode"
        let hasPodcastLink = subtitleRuns.contains {
            HomePageParser.extractPageType($0) == "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE"
        }
        let isEpisode = isNonMusicAudioTrack || isFirstSubtitleEpisode || hasPodcastLink

        if isEpisode {
            let videoId = extractVideoId(renderer) ?? ""
            if !videoId.isEmpty {
                let segments = splitRunsBySeparator(subtitleRuns)
                var podcastName: String?
                if let lastSeg = segments.last {
                    podcastName = lastSeg.joined(separator: " ")
                }

                let episodeItem = EpisodeItem(
                    videoId: videoId,
                    title: title,
                    artists: podcastName.map { [YTArtist(name: ArtistCredits.cleanedName($0))] } ?? [],
                    duration: DurationFormat.parseRendererDuration(renderer),
                    thumbnailUrl: thumbnailUrl,
                    publishDate: nil
                )
                return .episode(episodeItem)
            }
        }

        if hasWatch || pageType == nil {
            if let song = SongItem.from(renderer) {
                return .song(song)
            }
        }

        guard let browseId = renderer.browseId else {
            if hasWatch, let song = SongItem.from(renderer) {
                return .song(song)
            }
            return nil
        }

        switch pageType {
        case "MUSIC_PAGE_TYPE_ALBUM", "MUSIC_PAGE_TYPE_AUDIOBOOK":
            let segments = splitRunsBySeparator(subtitleRuns)
            var year: Int?

            for seg in segments {
                if let firstWord = seg.first,
                   let y = Int(firstWord), y > 1900 && y < 2100 {
                    year = y
                }
            }
            let artists = ArtistCredits.parse(runs: subtitleRuns).map {
                YTArtist(name: $0.name, id: $0.browseId)
            }

            let albumItem = AlbumItem(
                browseId: browseId,
                title: title,
                artists: artists,
                year: year,
                thumbnailUrl: thumbnailUrl,
                playlistId: extractPlaylistId(renderer),
                isExplicit: YouTubeMusicItemParser.isExplicit(renderer)
            )
            return .album(albumItem)

        case "MUSIC_PAGE_TYPE_ARTIST":
            let artistItem = ArtistItem(
                browseId: browseId,
                name: title,
                thumbnailUrl: thumbnailUrl,
                isSubscribed: false
            )
            return .artist(artistItem)

        case "MUSIC_PAGE_TYPE_PLAYLIST":
            let segments = splitRunsBySeparator(subtitleRuns)
            var author: String?
            if let firstSeg = segments.first {
                author = firstSeg.joined(separator: " ")
            }
            let playlistItem = PlaylistItem(
                id: browseId,
                title: title,
                author: author,
                thumbnailUrl: thumbnailUrl,
                songCount: nil
            )
            return .playlist(playlistItem)

        case "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE":
            let podcastItem = PodcastItem(
                browseId: browseId,
                title: title,
                author: nil,
                thumbnailUrl: thumbnailUrl
            )
            return .podcast(podcastItem)

        case "MUSIC_PAGE_TYPE_NON_MUSIC_AUDIO_TRACK_PAGE":
            if let episode = EpisodeItem.from(renderer) {
                return .episode(episode)
            }

        default:
            if browseId.hasPrefix("FElike_") || browseId.hasPrefix("VL") {
                let playlistItem = PlaylistItem(
                    id: browseId,
                    title: title,
                    author: nil,
                    thumbnailUrl: thumbnailUrl,
                    songCount: nil
                )
                return .playlist(playlistItem)
            } else if browseId.hasPrefix("UC") {
                let artistItem = ArtistItem(
                    browseId: browseId,
                    name: title,
                    thumbnailUrl: thumbnailUrl,
                    isSubscribed: false
                )
                return .artist(artistItem)
            } else if browseId.hasPrefix("MPREb_") {
                let albumItem = AlbumItem(
                    browseId: browseId,
                    title: title,
                    artists: [],
                    year: nil,
                    thumbnailUrl: thumbnailUrl,
                    playlistId: nil,
                    isExplicit: YouTubeMusicItemParser.isExplicit(renderer)
                )
                return .album(albumItem)
            }
        }

        return nil
    }
}

struct SongItem: Codable, Hashable {
    var videoId: String
    var title: String
    var artists: [YTArtist]
    var album: String?
    var albumId: String?
    var duration: Int
    var thumbnailUrl: String?
    var isExplicit: Bool
    var playlistId: String?
    var likeStatus: String?
    /// Parsed subtitle stats (search results only; nil when absent).
    /// Optional so previously persisted queues keep decoding.
    var viewCount: Int64?
    var year: Int?
    var isVideo: Bool?
    /// Watch-endpoint music type (`MUSIC_VIDEO_TYPE_ATV` for auto-generated
    /// art-tracks), when the row carried one. Nil for stored rows parsed
    /// before this existed — previously persisted queues keep decoding.
    var musicVideoType: String?
    /// Playlist-entry id (`watchEndpoint.playlistSetVideoId`) — required by
    /// `playlist/edit` remove/move actions. Only present on playlist rows.
    var setVideoId: String?

    /// True for music-video results (subtitle starts with "Video").
    var isMusicVideo: Bool { isVideo == true }

    static func from(_ renderer: JSONNode) -> SongItem? {
        guard let videoId = extractVideoId(renderer) else {
            return nil
        }
        let duration = DurationFormat.parseRendererDuration(renderer)
        let playlistId = extractPlaylistId(renderer)

        var song: SongItem?
        if renderer["flexColumns"] != nil {
            song = fromResponsiveListItem(renderer: renderer, videoId: videoId, duration: duration, playlistId: playlistId)
        } else {
            song = fromTwoRowItem(renderer: renderer, videoId: videoId, duration: duration, playlistId: playlistId)
        }
        song?.setVideoId = extractSetVideoId(renderer)
        return song
    }

    private static func fromResponsiveListItem(
        renderer: JSONNode,
        videoId: String,
        duration: Int,
        playlistId: String?
    ) -> SongItem? {
        let title = flexText(renderer, index: 0) ?? "Unknown"
        let runs = flexTextRuns(renderer, index: 1)
        let segments = splitRunsBySeparator(runs)
        let artists: [YTArtist]
        var album: String?
        var albumId: String?

        // Try flexColumns[2] first — dedicated album column with navigation endpoint (like Metrolist)
        if let link = flexTextRuns(renderer, index: 2).first, let name = link["text"]?.string, let bid = link.browseId {
            album = name
            albumId = bid
        }

        if !segments.isEmpty {
            let artistSegments = segments.drop { seg in seg.allSatisfy { !ArtistCredits.isArtistName($0) } }
            let credits = ArtistCredits.parse(runs: runs)
            func creditId(for rawText: String) -> String? {
                let cleaned = ArtistCredits.cleanedName(rawText)
                return credits.first { $0.name == cleaned }?.browseId
            }
            if artistSegments.isEmpty {
                artists = segments[0].filter { ArtistCredits.isArtistName($0) }.map {
                    YTArtist(name: ArtistCredits.cleanedName($0), id: creditId(for: $0))
                }
                if album == nil && segments.count > 1 {
                    album = segments[1].first
                }
            } else {
                var collected: [YTArtist] = []
                for seg in artistSegments {
                    collected.append(contentsOf: seg.filter { ArtistCredits.isArtistName($0) }.map {
                        YTArtist(name: ArtistCredits.cleanedName($0), id: creditId(for: $0))
                    })
                }
                artists = collected
                if album == nil {
                    album = artistSegments.dropFirst().first?.first
                }
            }
        } else {
            artists = []
        }
        let thumbnailUrl = renderer.thumbnailURL
        let stats = extractItemStats(from: segments)
        return SongItem(
            videoId: videoId, title: title, artists: artists, album: album, albumId: albumId,
            duration: duration, thumbnailUrl: thumbnailUrl,
            isExplicit: YouTubeMusicItemParser.isExplicit(renderer), playlistId: playlistId,
            viewCount: stats.viewCount, year: stats.year, isVideo: stats.startsWithVideo ? true : nil,
            musicVideoType: VideoAvailability.rowMusicVideoType(renderer)
        )
    }

    private static func fromTwoRowItem(renderer: JSONNode, videoId: String, duration: Int, playlistId: String?) -> SongItem? {
        let title = renderer["title"]?.text ?? "Unknown"
        let thumbnailUrl = extractTwoRowThumbnail(renderer)
        var album: String?
        var albumId: String?
        let runs = Array(renderer.at("subtitle", "runs").elements)
        for run in runs {
            let trimmed = run["text"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
            if trimmed.isEmpty || trimmed == "•" { continue }
            if let bid = run.browseId, bid.hasPrefix("MPREb_") {
                album = trimmed
                albumId = bid
            }
        }
        let artists = ArtistCredits.parse(runs: runs).map { YTArtist(name: $0.name, id: $0.browseId) }
        let subTexts = runs.compactMap { $0["text"]?.string?.trimmingCharacters(in: .whitespaces) }
        var subSegments: [[String]] = [[]]
        for text in subTexts {
            if text == "•" || text == "·" {
                subSegments.append([])
            } else if !text.isEmpty {
                subSegments[subSegments.count - 1].append(text)
            }
        }
        let stats = extractItemStats(from: subSegments)
        return SongItem(
            videoId: videoId, title: title, artists: artists, album: album, albumId: albumId,
            duration: duration, thumbnailUrl: thumbnailUrl,
            isExplicit: YouTubeMusicItemParser.isExplicit(renderer), playlistId: playlistId,
            viewCount: stats.viewCount, year: stats.year, isVideo: stats.startsWithVideo ? true : nil,
            musicVideoType: VideoAvailability.rowMusicVideoType(renderer)
        )
    }
}

struct AlbumItem {
    var browseId: String
    var title: String
    var artists: [YTArtist]
    var year: Int?
    var thumbnailUrl: String?
    var playlistId: String?
    var isExplicit: Bool

    static func from(_ renderer: JSONNode) -> AlbumItem? {
        guard let browseId = renderer.browseId else { return nil }
        let title = renderer["title"]?.text ?? "Unknown"
        let thumbnailUrl = extractTwoRowThumbnail(renderer)
        return AlbumItem(
            browseId: browseId,
            title: title,
            artists: [],
            thumbnailUrl: thumbnailUrl,
            playlistId: extractPlaylistId(renderer),
            isExplicit: YouTubeMusicItemParser.isExplicit(renderer)
        )
    }
}

struct ArtistItem {
    var browseId: String
    var name: String
    var thumbnailUrl: String?
    var isSubscribed: Bool

    static func from(_ renderer: JSONNode) -> ArtistItem? {
        guard let browseId = renderer.browseId else { return nil }
        let name = renderer["title"]?.text ?? "Unknown"
        let thumbnailUrl = extractTwoRowThumbnail(renderer)
        return ArtistItem(browseId: browseId, name: name, thumbnailUrl: thumbnailUrl, isSubscribed: false)
    }
}

struct PlaylistItem {
    var id: String
    var title: String
    var author: String?
    var thumbnailUrl: String?
    var songCount: Int?

    static func from(_ renderer: JSONNode) -> PlaylistItem? {
        guard let browseId = renderer.browseId else { return nil }
        let title = renderer["title"]?.text ?? "Unknown"
        let thumbnailUrl = extractTwoRowThumbnail(renderer)
        return PlaylistItem(
            id: browseId,
            title: title,
            author: runTexts(renderer["subtitle"]).first,
            thumbnailUrl: thumbnailUrl
        )
    }
}

struct PodcastItem {
    var browseId: String
    var title: String
    var author: String?
    var thumbnailUrl: String?
}

struct EpisodeItem {
    var videoId: String
    var title: String
    var artists: [YTArtist]
    var duration: Int
    var thumbnailUrl: String?
    var publishDate: String?
    var descriptionText: String?
    var viewsText: String?

    static func from(_ renderer: JSONNode) -> EpisodeItem? {
        guard let videoId = extractVideoId(renderer) else { return nil }
        let title = renderer["title"]?.text ?? "Unknown"
        let thumbnailUrl = extractTwoRowThumbnail(renderer)
        var duration = DurationFormat.parseRendererDuration(renderer)
        if duration == 0,
           let durationText = renderer.at("playbackProgress", "musicPlaybackProgressRenderer", "durationText")?.text {
            duration = DurationFormat.parseClock(durationText)
                ?? DurationFormat.parseSpoken(durationText)
                ?? 0
        }
        // Subtitle runs carry "views • date" alongside the duration.
        var publishDate: String?
        var viewsText: String?
        for run in flexTextRuns(renderer, index: 1) {
            let trimmed = run["text"]?.string?.trimmingCharacters(in: .whitespaces) ?? ""
            if trimmed.isEmpty || trimmed == "•" || trimmed.contains(":") { continue }
            let lower = trimmed.lowercased()
            if lower.contains("view") || lower.contains("listening") || lower.contains("download") {
                viewsText = viewsText ?? trimmed
            } else if publishDate == nil {
                publishDate = trimmed
            }
        }
        return EpisodeItem(
            videoId: videoId,
            title: title,
            artists: [],
            duration: duration,
            thumbnailUrl: thumbnailUrl,
            publishDate: publishDate,
            descriptionText: renderer["description"]?.text,
            viewsText: viewsText
        )
    }

    /// "17k views • 4 hr ago • 1 hr 23 mins" meta line under each episode.
    var metaLine: String {
        var parts: [String] = []
        if let views = viewsText, !views.isEmpty { parts.append(views) }
        if let date = publishDate, !date.isEmpty { parts.append(date) }
        let durationStr = duration.wordsDuration
        if !durationStr.isEmpty { parts.append(durationStr) }
        return parts.joined(separator: " • ")
    }
}

// MARK: - Web URL

extension SongItem {
    var webUrl: String {
        "https://music.youtube.com/watch?v=\(videoId)"
    }

    var artistNamesDisplay: String {
        artists.filter { !$0.name.isEmpty }.map(\.name).joined(separator: ", ")
    }

    /// "Artists • m:ss" subtitle line used by song rows.
    func subtitleLine(duration: Int) -> String {
        let durationStr = duration.formattedDuration
        if artistNamesDisplay.isEmpty { return durationStr }
        if durationStr.isEmpty { return artistNamesDisplay }
        return "\(artistNamesDisplay) • \(durationStr)"
    }

    var firstAlbumBrowseId: String? {
        albumId
    }
}

extension EpisodeItem {
    var webUrl: String {
        "https://music.youtube.com/watch?v=\(videoId)"
    }
}

extension YTItem {
    var firstAlbumBrowseId: String? {
        switch self {
        case .song(let s): return s.firstAlbumBrowseId
        default: return nil
        }
    }

    var webUrl: String? {
        switch self {
        case .song(let s): return s.webUrl
        case .episode(let e): return e.webUrl
        case .album(let a):
            return a.playlistId.flatMap { URL.playlistShareURL(id: $0)?.absoluteString }
        case .artist(let a):
            return "https://music.youtube.com/channel/\(a.browseId)"
        case .playlist(let p):
            return URL.playlistShareURL(id: p.id)?.absoluteString
        case .podcast:
            return nil
        }
    }
}

// MARK: - Convenience Conversions

extension EpisodeItem {
    func toSongItem() -> SongItem {
        SongItem(
            videoId: videoId,
            title: title,
            artists: artists,
            album: nil,
            albumId: nil,
            duration: duration,
            thumbnailUrl: thumbnailUrl,
            isExplicit: false,
            playlistId: nil,
            likeStatus: nil,
            musicVideoType: NowPlaying.podcastEpisodeType
        )
    }
}

// MARK: - Convenience Init from Entities

extension SongItem {
    init(entity: SongEntity) {
        self.videoId = entity.id
        self.title = entity.title.isEmpty ? "Unknown" : entity.title
        self.artists = entity.artistName.map { [YTArtist(name: ArtistCredits.cleanedName($0))] } ?? []
        self.album = entity.albumName
        self.albumId = nil
        self.duration = entity.duration
        self.thumbnailUrl = entity.thumbnailUrl
        self.isExplicit = false
        self.playlistId = nil
        self.likeStatus = nil
        // Uploads only play through the signed-in web client
        if entity.isUploaded { self.musicVideoType = MusicUploads.musicVideoType }
    }

    init(entity: DownloadedTrackEntity) {
        self.videoId = entity.id
        self.title = entity.title
        self.artists = entity.artist
            .split(separator: ",")
            .map { YTArtist(name: ArtistCredits.cleanedName(String($0).trimmingCharacters(in: .whitespaces))) }
            .filter { !$0.name.isEmpty }
        self.album = nil
        self.albumId = nil
        self.duration = entity.duration
        self.thumbnailUrl = entity.thumbnailUrl
        self.isExplicit = false
        self.playlistId = nil
        self.likeStatus = nil
    }
}

extension AlbumItem {
    init(entity: AlbumEntity) {
        self.browseId = entity.id
        self.title = entity.title
        self.artists = []
        self.year = nil
        self.thumbnailUrl = entity.thumbnailUrl
        self.playlistId = entity.playlistId
        self.isExplicit = false
    }
}

extension ArtistItem {
    init(entity: ArtistEntity) {
        self.browseId = entity.id
        self.name = entity.name
        self.thumbnailUrl = entity.thumbnailUrl
        self.isSubscribed = entity.bookmarkedAt != nil
    }
}

extension PlaylistItem {
    init(entity: PlaylistEntity) {
        self.id = entity.id
        self.title = entity.name
        self.author = nil
        self.thumbnailUrl = entity.thumbnailUrl
        self.songCount = entity.remoteSongCount
    }
}

extension Sequence where Element == SongEntity {
    /// Maps stored songs to player items.
    func toSongItems() -> [SongItem] {
        map { SongItem(entity: $0) }
    }
}

// MARK: - Extract Helpers

/// The row itself, its playlist data, title link, play button, then its own link
private func extractVideoId(_ renderer: JSONNode) -> String? {
    renderer["videoId"]?.string
        ?? renderer.at("playlistItemData", "videoId")?.string
        ?? flexTextRuns(renderer, index: 0).first?.at("navigationEndpoint", "watchEndpoint", "videoId")?.string
        ?? renderer.at(
            "overlay", "musicItemThumbnailOverlayRenderer", "content", "musicPlayButtonRenderer",
            "playNavigationEndpoint", "watchEndpoint", "videoId"
        )?.string
        ?? renderer.at("navigationEndpoint", "watchEndpoint", "videoId")?.string
}

private func extractPlaylistId(_ renderer: JSONNode) -> String? {
    renderer.at("navigationEndpoint", "watchEndpoint", "playlistId")?.string
}

/// `playlistSetVideoId` — the per-entry id `playlist/edit` actions address.
/// Its exact location varies by row shape, so search the renderer.
private func extractSetVideoId(_ renderer: JSONNode) -> String? {
    renderer.firstString("playlistSetVideoId").flatMap { $0.isEmpty ? nil : $0 }
}

private func extractTwoRowThumbnail(_ renderer: JSONNode) -> String? {
    renderer.at("thumbnailRenderer", "musicThumbnailRenderer")?.thumbnailURL ?? renderer.thumbnailURL
}

/// Run texts, without blanks and separators
func runTexts(_ text: JSONNode?) -> [String] {
    (text?["runs"]).elements.compactMap { $0["text"]?.string }
        .filter { $0 != " • " && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
}

// MARK: - Responsive List Item Helpers

private func flexText(_ renderer: JSONNode, index: Int) -> String? {
    flexTextRuns(renderer, index: index).first?["text"]?.string
}

private func flexTextRuns(_ renderer: JSONNode, index: Int) -> [JSONNode] {
    Array((renderer.flexColumn(index)?["runs"]).elements)
}

private func splitRunsBySeparator(_ runs: [JSONNode]) -> [[String]] {
    let separators: Set<String> = ["•", "·", ",", "&", "and", "feat.", "ft.", "featuring"]
    var segments: [[String]] = []
    var current: [String] = []
    for run in runs {
        guard let text = run["text"]?.string else { continue }
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        if separators.contains(trimmed.lowercased()) {
            if !current.isEmpty {
                segments.append(current)
                current = []
            }
        } else if !trimmed.isEmpty {
            current.append(trimmed)
        }
    }
    if !current.isEmpty {
        segments.append(current)
    }
    return segments
}
