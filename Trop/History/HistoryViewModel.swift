//
//  HistoryViewModel.swift
//  Trop
//
//  Created by 686udjie on 13/07/2026.
//

import Foundation

enum HistorySource: String, CaseIterable, Sendable {
    case local = "Local"
    case remote = "Remote"
}

@MainActor
@Observable
final class HistoryView {
    var groupedEntries: [(title: String, entries: [DatabaseService.HistoryEntry])] = []
    var remoteSections: [(title: String, songs: [SongItem])] = []
    var source: HistorySource = .local
    var isLoading = true
    var isRemoteLoading = false
    var remoteError: Error?

    private let db = DatabaseService.shared

    func load() async {
        isLoading = true
        await loadLocal()
        isLoading = false
    }

    func loadLocal() async {
        do {
            let raw = try await db.fetchHistory(limit: 100)
            groupedEntries = Self.groupByDate(raw)
        } catch {
            Log.historyView.error("Failed to load local history: \(error)")
        }
    }

    func loadRemote() async {
        guard source == .remote else { return }
        isRemoteLoading = true
        remoteError = nil
        do {
            let page = try await InnerTubeClient.tropShared.musicHistory()
            let total = page.sections.reduce(0) { $0 + $1.items.count }
            Log.historyView.notice("Remote history: \(page.sections.count) sections, \(total) items")
            remoteSections = page.sections.map { section in
                (section.title, section.items.map { SongItem(history: $0.song) })
            }
        } catch {
            Log.historyView.error("Failed to load remote history: \(error)")
            remoteError = error
        }
        isRemoteLoading = false
    }

    // MARK: - Local group by date

    private static func groupByDate(_ entries: [DatabaseService.HistoryEntry]) -> [(String, [DatabaseService.HistoryEntry])] {
        guard !entries.isEmpty else { return [] }

        let calendar = Calendar.current
        let grouped = Dictionary(grouping: entries) { entry in
            calendar.startOfDay(for: entry.event.timestamp)
        }

        return grouped.keys
            .sorted(by: >)
            .compactMap { day -> (String, [DatabaseService.HistoryEntry])? in
                guard let dayEntries = grouped[day], !dayEntries.isEmpty else { return nil }
                let sorted = dayEntries.sorted { $0.event.timestamp > $1.event.timestamp }
                return (title(for: day), sorted)
            }
    }

    private static func title(for day: Date) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(day) { return "Today" }
        if cal.isDateInYesterday(day) { return "Yesterday" }
        return dayFormatter.string(from: day)
    }

    private static let dayFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale.current
        f.dateStyle = .medium
        f.timeStyle = .none
        return f
    }()

    func deleteEvents(_ events: [Event]) async {
        for event in events {
            _ = try? await db.delete(event)
        }
        await loadLocal()
    }
}

extension SongItem {
    /// A row of the account's YouTube Music history
    init(history song: ParsedSong) {
        self.init(
            videoId: song.videoId,
            title: song.title,
            artists: song.artists.enumerated().map { index, name in
                let id = song.artistIds.indices.contains(index) ? song.artistIds[index] : nil
                return YTArtist(name: name, id: id?.isEmpty == false ? id : nil)
            },
            album: song.album,
            albumId: song.albumId,
            duration: song.duration,
            thumbnailUrl: song.thumbnailUrl,
            isExplicit: false
        )
    }
}
