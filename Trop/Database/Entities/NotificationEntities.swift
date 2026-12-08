//
//  NotificationEntities.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Foundation
import GRDB

/// What a notification is about; the raw value is stored
enum NotificationKind: String, Codable, Sendable {
    case episode
    case album
    case single

    /// The page a notification of this kind opens
    func route(to targetId: String) -> DetailRoute {
        switch self {
        case .episode: .podcast(browseId: targetId)
        case .album, .single: .album(browseId: targetId)
        }
    }
}

/// One entry in the in-app notification inbox (the bell in the tab header)
struct NotificationItemEntity: Codable, Equatable, Identifiable, FetchableRecord, PersistableRecord, Sendable {
    /// "episode:<videoId>" or "release:<browseId>", so nothing is listed twice
    var id: String
    var kind: NotificationKind
    /// The podcast or artist name
    var title: String
    /// The episode or release title
    var body: String
    var thumbnailUrl: String?
    /// Podcast browse id for episodes, album browse id for releases
    var targetId: String
    var createdAt: Date
    var isRead: Bool

    static let databaseTableName = "notification_item"

    enum CodingKeys: String, CodingKey {
        case id
        case kind
        case title
        case body
        case thumbnailUrl = "thumbnail_url"
        case targetId = "target_id"
        case createdAt = "created_at"
        case isRead = "is_read"
    }

    static func episodeId(_ videoId: String) -> String { "episode:\(videoId)" }
    static func releaseId(_ browseId: String) -> String { "release:\(browseId)" }

    var route: DetailRoute { kind.route(to: targetId) }
}

/// A release already seen on a followed artist's page; only later ones count as new
struct KnownReleaseEntity: Codable, FetchableRecord, PersistableRecord, Sendable {
    var id: String
    var artistId: String
    var title: String
    var firstSeenAt: Date

    static let databaseTableName = "known_release"

    enum CodingKeys: String, CodingKey {
        case id
        case artistId = "artist_id"
        case title
        case firstSeenAt = "first_seen_at"
    }
}
