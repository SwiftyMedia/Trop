//
//  PodcastEntity.swift
//  Trop
//
//  Created by 686udjie on 05/07/2026.
//

import Foundation
import GRDB

struct PodcastEntity: Codable, Hashable, FetchableRecord, PersistableRecord {
    var id: String
    var name: String
    var thumbnailUrl: String?
    var subscribedAt: Date?

    static let databaseTableName = "podcast"

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case thumbnailUrl = "thumbnail_url"
        case subscribedAt = "subscribed_at"
    }

    /// True for a podcast show, not YouTube's "New Episodes" feed (VLRDPN) the library also syncs
    static func isShow(_ browseId: String) -> Bool {
        browseId.hasPrefix("MPSP")
    }

    /// Page of YouTube's "New Episodes" or "Episodes for Later", playlists that hold podcast episodes; nil for any other
    static func episodeFeed(playlistId: String) -> String? {
        let id = playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId
        return ["RDPN", "SE"].contains(id) ? "VL\(id)" : nil
    }
}
