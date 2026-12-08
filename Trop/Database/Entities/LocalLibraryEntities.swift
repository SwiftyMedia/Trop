//
//  LocalLibraryEntities.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Foundation
import GRDB

/// Lyrics stored for offline use; `lyrics` is the LRC or plain text from `LyricsParsing.serializeLines`
struct LyricsCacheEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var videoId: String
    var lyrics: String
    var provider: String?
    var queryTitle: String?
    var queryArtist: String?
    var queryAlbum: String?
    var queryDuration: Int?
    var fetchedAt: Date

    static let databaseTableName = "lyrics_cache"

    enum CodingKeys: String, CodingKey {
        case videoId = "video_id"
        case lyrics
        case provider
        case queryTitle = "query_title"
        case queryArtist = "query_artist"
        case queryAlbum = "query_album"
        case queryDuration = "query_duration"
        case fetchedAt = "fetched_at"
    }
}

/// A song the listener never wants to hear again (local only)
struct BlockedSongEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var videoId: String
    var title: String
    var artist: String?
    var blockedAt: Date

    static let databaseTableName = "blocked_song"

    enum CodingKeys: String, CodingKey {
        case videoId = "video_id"
        case title
        case artist
        case blockedAt = "blocked_at"
    }
}

/// An artist whose songs are kept out of radio, autoplay and Home (local only)
struct BlockedArtistEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var nameKey: String
    var name: String
    var artistId: String?
    var blockedAt: Date

    static let databaseTableName = "blocked_artist"

    enum CodingKeys: String, CodingKey {
        case nameKey = "name_key"
        case name
        case artistId = "artist_id"
        case blockedAt = "blocked_at"
    }

    /// The name without YouTube's " - Topic" channel suffix
    static func displayName(for name: String) -> String {
        let suffix = " - topic"
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasSuffix(suffix) else { return trimmed }
        return String(trimmed.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Lowercased display name, not split on "&" as "Simon & Garfunkel" is one artist
    static func key(for name: String) -> String {
        displayName(for: name).lowercased()
    }
}

/// A device-only folder grouping library playlists
struct PlaylistFolderEntity: Codable, Hashable, Identifiable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var createdAt: Date

    static let databaseTableName = "playlist_folder"

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case createdAt = "created_at"
    }
}

/// Device-only settings for one playlist: its folder, whether it's hidden and a custom cover from Photos
struct PlaylistLocalMetaEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var playlistId: String
    var folderId: String?
    var isHidden: Bool = false
    var coverPath: String?

    static let databaseTableName = "playlist_local_meta"

    enum CodingKeys: String, CodingKey {
        case playlistId = "playlist_id"
        case folderId = "folder_id"
        case isHidden = "is_hidden"
        case coverPath = "cover_path"
    }

    /// True when nothing is set, so the row can be deleted
    var isEmpty: Bool { folderId == nil && !isHidden && coverPath == nil }
}
