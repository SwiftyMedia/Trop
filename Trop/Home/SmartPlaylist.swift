//
//  SmartPlaylist.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Foundation

/// Playlists that fill themselves from the play history, suggested on Home now and then
enum SmartPlaylist: String, CaseIterable {
    case mostPlayedThisMonth
    case notPlayedInAWhile

    var title: String {
        switch self {
        case .mostPlayedThisMonth: String(localized: "Most Played This Month")
        case .notPlayedInAWhile: String(localized: "Not Played in a While")
        }
    }

    var details: String {
        switch self {
        case .mostPlayedThisMonth: String(localized: "The songs you played most since the start of the month")
        case .notPlayedInAWhile: String(localized: "Songs you liked or replayed, but haven't played in two weeks")
        }
    }

    /// One list every fifth day, taking turns
    static var today: SmartPlaylist? {
        let start = Calendar.current.startOfDay(for: Date(timeIntervalSinceReferenceDate: 0))
        guard let day = Calendar.current.dateComponents([.day], from: start, to: .now).day, day.isMultiple(of: 5) else { return nil }
        return allCases[day / 5 % allCases.count]
    }

    /// Nil on most days, with too few songs, and with play history off, as the lists would be out of date
    @MainActor
    static func suggestion() async -> YTItem? {
        guard SettingsStore.shared.trackPlayHistory, let playlist = today else { return nil }
        do {
            let songs = try await playlist.fetchSongs()
            guard songs.count >= 5 else { return nil }
            return .playlist(PlaylistItem(id: playlist.rawValue, title: playlist.title, thumbnailUrl: songs.first?.thumbnailUrl))
        } catch {
            Log.homeViewModel.error("Loading the suggested playlist failed: \(error)")
            return nil
        }
    }

    @MainActor
    func fetchSongs() async throws -> [SongEntity] {
        let songs = switch self {
        case .mostPlayedThisMonth:
            try await DatabaseService.shared.fetchMostPlayed(
                since: Calendar.current.dateInterval(of: .month, for: .now)?.start ?? .distantPast
            )
        case .notPlayedInAWhile:
            try await DatabaseService.shared.fetchNotPlayed(
                since: Calendar.current.date(byAdding: .day, value: -14, to: .now) ?? .now
            )
        }
        return songs.filter { !BlockList.shared.isBlocked(SongItem(entity: $0)) }
    }
}
