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

    /// The account's own, once Discord has said what it is
    var status = "online"
    let since = 0
    let afk = false
    var activities: [Activity] = []
}

extension DiscordPresence.Activity {
    /// Position and duration are in real time, so already divided by the speed; `largeImage` is the song's own cover
    /// here, and Discord's copy of it once sent
    init(song: SongItem, position: TimeInterval, duration: TimeInterval, settings: DiscordSettings) {
        let artist = song.artists.map(\.name).joined(separator: ", ").nilIfEmpty ?? "Unknown Artist"

        func fill(_ template: String, escape: (String) -> String = { $0 }) -> String {
            template
                .replacingOccurrences(of: "{song.name}", with: escape(song.title))
                .replacingOccurrences(of: "{song.id}", with: escape(song.videoId))
                .replacingOccurrences(of: "{artist.name}", with: escape(artist))
                .replacingOccurrences(of: "{album.name}", with: escape(song.album ?? "Unknown Album"))
        }
        /// Advanced Mode's own text, or the default when that's off or empty
        func template(_ custom: String, default standard: String) -> String {
            settings.advancedMode ? custom.nilIfEmpty ?? standard : standard
        }
        func text(_ custom: String, default standard: String) -> String {
            fill(template(custom, default: standard))
        }
        /// Nil unless it's a web link, as Discord drops the whole activity over a bad one
        func link(_ custom: String, default standard: String) -> String? {
            let filled = fill(template(custom, default: standard)) {
                $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-_"))) ?? $0
            }
            guard let url = URL(string: filled), ["http", "https"].contains(url.scheme), url.host() != nil,
                  url.absoluteString.count <= 512 else { return nil }
            return url.absoluteString
        }

        let buttons = [
            (isOn: settings.button1Enabled, label: text(settings.button1Label, default: DiscordSettings.button1Label),
             link: link(settings.button1Url, default: DiscordSettings.button1Url)),
            (isOn: settings.button2Enabled, label: text(settings.button2Label, default: DiscordSettings.button2Label),
             link: link(settings.button2Url, default: DiscordSettings.button2Url))
        ].compactMap { button -> (label: String, link: String)? in
            guard button.isOn || !settings.advancedMode, let link = button.link else { return nil }
            return (button.label.clipped(to: 32), link)
        }

        let start = Date.now.timeIntervalSince1970 - position
        self.init(
            name: text(settings.activityName, default: "{artist.name}").clipped(to: 128),
            type: settings.advancedMode ? Int(settings.activityType) ?? 2 : 2,
            details: text(settings.detailsTemplate, default: DiscordSettings.detailsTemplate).nilIfEmpty?.clipped(to: 128),
            state: text(settings.stateTemplate, default: DiscordSettings.stateTemplate).nilIfEmpty?.clipped(to: 128),
            timestamps: Timestamps(start: Int64(start * 1000), end: duration > 0 ? Int64((start + duration) * 1000) : nil),
            assets: song.thumbnailUrl.map { Assets(largeImage: $0, largeText: song.album?.nilIfEmpty?.clipped(to: 128)) },
            buttons: buttons.isEmpty ? nil : buttons.map(\.label),
            metadata: buttons.isEmpty ? nil : ["button_urls": buttons.map(\.link)]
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
