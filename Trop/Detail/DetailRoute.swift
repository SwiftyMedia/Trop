//
//  DetailRoute.swift
//  Trop
//
//  Created by 686udjie on 03/07/2026.
//

import Foundation
import SwiftUI

/// Route destinations for detail view navigation.
/// Used with NavigationStack + NavigationPath to push detail screens.
enum DetailRoute: Hashable, Identifiable {
    var id: String {
        switch self {
        case .album(let browseId): return "album_\(browseId)"
        case .artist(let browseId): return "artist_\(browseId)"
        case .playlist(let playlistId, _): return "playlist_\(playlistId)"
        case .podcast(let browseId): return "podcast_\(browseId)"
        case .autoPlaylist(let route): return "autoPlaylist_\(String(describing: route))"
        case .history: return "history"
        case .settings: return "settings"
        case .downloads: return "downloads"
        case .playlistFolder(let id): return "playlistFolder_\(id)"
        }
    }

    case album(browseId: String)
    case artist(browseId: String)
    /// `title`, when the opener knows it, shows in the top bar before the playlist loads
    case playlist(playlistId: String, title: String? = nil)
    case podcast(browseId: String)
    case autoPlaylist(AutoPlaylistRoute)
    case history
    case settings
    case downloads
    case playlistFolder(id: String)
}

/// Shared view resolving a `DetailRoute` to its target destination view.
struct DetailRouteDestinationView: View {
    let route: DetailRoute

    var body: some View {
        Group {
            switch route {
            case .album(let browseId):
                AlbumDetailView(browseId: browseId)
            case .artist(let browseId):
                ArtistDetailView(browseId: browseId)
            case .playlist(let playlistId, let title):
                if let feed = PodcastEntity.episodeFeed(playlistId: playlistId) {
                    PodcastDetailView(browseId: feed)
                } else {
                    PlaylistDetailView(playlistId: playlistId, title: title)
                }
            case .podcast(let browseId):
                PodcastDetailView(browseId: browseId)
            case .autoPlaylist(let autoRoute):
                PlaylistDetailView(autoPlaylistRoute: autoRoute)
            case .history:
                HistoryScreenView()
            case .settings:
                SettingsView()
            case .downloads:
                DownloadsView()
            case .playlistFolder(let id):
                PlaylistFolderView(folderId: id)
            }
        }
        .themedBackground()
    }
}

enum AutoPlaylistRoute: Hashable {
    case likedSongs
    case topSongs(limit: Int)
    case uploaded
    case smart(SmartPlaylist)

    var title: String {
        switch self {
        case .likedSongs: "Liked Songs"
        case .topSongs(let limit): "My Top \(limit)"
        case .uploaded: "Uploaded"
        case .smart(let playlist): playlist.title
        }
    }
}

/// Dispatches a tapped `YTItem` to playback or a pushed detail route.
/// Collapses the per-tab `handleItemTap`/`openItem` switches (Home/Search/Explore).
enum YTItemRouter {
    /// The page a tile opens, or nil for items that play instead
    static func detailRoute(for item: YTItem) -> DetailRoute? {
        switch item {
        case .song, .episode: return nil
        case .album(let a): return .album(browseId: a.browseId)
        case .artist(let a): return .artist(browseId: a.browseId)
        case .playlist(let p):
            if let smart = SmartPlaylist(rawValue: p.id) { return .autoPlaylist(.smart(smart)) }
            return .playlist(playlistId: p.id, title: p.title)
        case .podcast(let p): return .podcast(browseId: p.browseId)
        }
    }

    static func route(
        _ item: YTItem,
        playSong: (SongItem) -> Void,
        appendRoute: (DetailRoute) -> Void
    ) {
        switch item {
        case .song(let s):
            playSong(s)
        case .episode(let e):
            playSong(e.toSongItem())
        case .album, .artist, .playlist, .podcast:
            if let route = detailRoute(for: item) { appendRoute(route) }
        }
    }
}

enum TopPeriod: String, CaseIterable, Hashable, Identifiable {
    case allTime = "All Time"
    case year = "Past Year"
    case month = "Past Month"
    case day = "Past 24 Hours"

    var id: String { rawValue }
    var displayName: String { rawValue }

    var dateFrom: Date {
        let now = Date()
        switch self {
        case .allTime: return Date.distantPast
        case .year: return Calendar.current.date(byAdding: .year, value: -1, to: now) ?? now
        case .month: return Calendar.current.date(byAdding: .month, value: -1, to: now) ?? now
        case .day: return Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now
        }
    }
}
