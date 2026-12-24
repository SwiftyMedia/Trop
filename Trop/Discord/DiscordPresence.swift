//
//  DiscordPresence.swift
//  Trop
//
//  Created by 686udjie on 31/08/2026.
//

import Foundation

/// What Discord's Gateway expects in a presence update, sent with snake case keys
struct DiscordPresence: Encodable, Sendable {
    struct Activity: Encodable, Equatable, Sendable {
        struct Timestamps: Encodable, Equatable, Sendable {
            var start: Int64
            var end: Int64?
        }

        struct Assets: Encodable, Equatable, Sendable {
            var largeImage: String
            var largeText: String?
        }

        let applicationId = DiscordAuth.appId
        var name: String
        var type: Int
        var details: String?
        var state: String?
        var timestamps: Timestamps
        var assets: Assets?
        /// Only the labels; their links go in `metadata` in the same order
        var buttons: [String]?
        var metadata: [String: [String]]?
    }

    /// Filled in with the account's own when sent
    var status = "online"
    let since = 0
    let afk = false
    var activities: [Activity] = []
}

extension DiscordPresence.Activity {
    /// `largeImage` is the song's own cover here, and Discord's copy of it once sent
    init(song: SongItem, position: TimeInterval, duration: TimeInterval, settings: DiscordSettings) {
        let artist = song.artists.map(\.name).joined(separator: ", ").nilIfEmpty ?? "Unknown Artist"

        func fill(_ template: String) -> String {
            template
                .replacingOccurrences(of: "{song.name}", with: song.title)
                .replacingOccurrences(of: "{song.id}", with: song.videoId)
                .replacingOccurrences(of: "{artist.name}", with: artist)
                .replacingOccurrences(of: "{album.name}", with: song.album ?? "Unknown Album")
        }
        /// Advanced Mode's own text, or the default when that's off or empty
        func text(_ custom: String, default standard: String) -> String {
            fill(settings.advancedMode ? custom.nilIfEmpty ?? standard : standard)
        }

        let buttons = [
            (isOn: settings.button1Enabled, label: text(settings.button1Label, default: DiscordSettings.button1Label),
             url: text(settings.button1Url, default: DiscordSettings.button1Url)),
            (isOn: settings.button2Enabled, label: text(settings.button2Label, default: DiscordSettings.button2Label),
             url: text(settings.button2Url, default: DiscordSettings.button2Url))
        ].filter { $0.isOn || !settings.advancedMode }

        let start = Date.now.timeIntervalSince1970 - position
        self.init(
            name: text(settings.activityName, default: "{artist.name}").clipped(to: 128),
            type: settings.advancedMode ? Int(settings.activityType) ?? 2 : 2,
            details: text(settings.detailsTemplate, default: DiscordSettings.detailsTemplate).nilIfEmpty?.clipped(to: 128),
            state: text(settings.stateTemplate, default: DiscordSettings.stateTemplate).nilIfEmpty?.clipped(to: 128),
            timestamps: Timestamps(start: Int64(start * 1000), end: duration > 0 ? Int64((start + duration) * 1000) : nil),
            assets: song.thumbnailUrl.map { Assets(largeImage: $0, largeText: song.album?.nilIfEmpty?.clipped(to: 128)) },
            buttons: buttons.isEmpty ? nil : buttons.map { $0.label.clipped(to: 32) },
            metadata: buttons.isEmpty ? nil : ["button_urls": buttons.map(\.url)]
        )
    }

    /// Ignores the small drift in start times between checks, but not a seek
    func isSamePlayback(as other: Self) -> Bool {
        var copy = other
        copy.timestamps = timestamps
        return copy == self && abs(timestamps.start - other.timestamps.start) < 3000
            && abs((timestamps.end ?? 0) - (other.timestamps.end ?? 0)) < 3000
    }
}

private extension String {
    /// Discord drops the whole activity when a field is too long
    func clipped(to limit: Int) -> String {
        count > limit ? prefix(limit - 1) + "…" : self
    }
}
