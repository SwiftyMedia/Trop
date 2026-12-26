//
//  RecognizedSongEntry.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Foundation
import GRDB

/// A song recognized nearby; recognizing it again moves it back to the top of the list
struct RecognizedSongEntry: Codable, Identifiable, FetchableRecord, MutablePersistableRecord {
    var title: String
    var artist: String
    var coverUrl: String?
    /// The same or closest version on YouTube Music, or nil when only a search can find it
    var song: SongItem?
    var recognizedAt: Date

    /// Leaves out the date, so recognizing the song again doesn't close its open menu
    var id: [String] { [title, artist] }

    static let databaseTableName = "recognized_song"

    enum CodingKeys: String, CodingKey {
        case title
        case artist
        case coverUrl = "cover_url"
        case song
        case recognizedAt = "recognized_at"
    }

    mutating func willInsert(_ db: Database) throws {
        // Keeps the song found earlier when this time's lookup failed
        if song == nil { song = try Self.fetchOne(db, key: ["title": title, "artist": artist])?.song }
        // YouTube Music doesn't send a cover with every song
        if song?.thumbnailUrl == nil { song?.thumbnailUrl = coverUrl }
    }
}
