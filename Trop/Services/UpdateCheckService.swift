//
//  UpdateCheckService.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import BackgroundTasks
import Foundation
import GRDB
import UIKit

/// Checks subscribed podcasts and followed artists for new episodes and releases, in background refresh and on foregrounding
/// New items go to the inbox, plus system notifications and episode auto-downloads when those settings are on
@MainActor
final class UpdateCheckService {
    static let shared = UpdateCheckService()

    /// Read from Info.plist since sideloaders may rename the permitted ids, and iOS refuses unlisted ones
    nonisolated static let taskIdentifier: String = {
        let suffix = ".updateCheck"
        let permitted = Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String]
        return permitted?.first { $0.hasSuffix(suffix) } ?? "com.686udjie.Trop" + suffix
    }()
    /// iOS decides when a refresh runs; this only sets the earliest time
    private static let refreshInterval: TimeInterval = 4 * 60 * 60
    private static let foregroundCheckInterval: TimeInterval = 3 * 60 * 60
    private static let inboxCheckInterval: TimeInterval = 15 * 60
    private static let lastCheckKey = "updateCheck.lastCheck"
    private static let pendingDownloadsKey = "updateCheck.pendingDownloads"
    private static let checkedPodcastsKey = "updateCheck.checkedPodcasts"
    /// Same cap as opening a podcast page
    private static let autoDownloadLimit = 10
    /// Shelves list newest first; an unseen release further down is old catalogue YouTube started showing
    private static let newestReleasesPerShelf = 3
    /// Podcast or artist pages loaded at once (each kind)
    private static let concurrency = 4

    private var isChecking = false
    private var isDownloadingPending = false

    private init() {}

    // MARK: - Lifecycle

    /// Must run before the app finishes launching (BGTaskScheduler rule)
    nonisolated static func registerBackgroundTask() {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskIdentifier, using: nil) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                UpdateCheckService.shared.handle(refresh)
            }
        }
        if !registered {
            Log.updateChecks.error("Registering the refresh task \(taskIdentifier) failed: Info.plist doesn't permit it")
        }
    }

    /// Schedules the refresh and checks whenever Trop becomes active
    /// Not at launch: a refresh launch leaves the check to the task, and a normal launch becomes active anyway
    func start() {
        scheduleRefresh()
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in UpdateCheckService.shared.scheduleRefresh() }
        }
        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { _ in
            Task { @MainActor in await UpdateCheckService.shared.checkIfDue() }
        }
    }

    /// Background refresh only matters when something must happen with the app closed: a notification or queued download
    private var needsBackgroundRefresh: Bool {
        let settings = SettingsStore.shared
        return settings.newEpisodeNotifications || settings.newReleaseNotifications || settings.autoDownloadNewEpisodes
    }

    /// Runs on every move to the background, picking up setting changes
    private func scheduleRefresh() {
        guard needsBackgroundRefresh else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskIdentifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.taskIdentifier)
        request.earliestBeginDate = Date().addingTimeInterval(Self.refreshInterval)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            // Fails in the simulator and when Background App Refresh is off
            Log.updateChecks.notice("Scheduling the refresh task \(Self.taskIdentifier) failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Checking

    private func handle(_ task: BGAppRefreshTask) {
        scheduleRefresh()
        let work = Task {
            await check(allowDownloads: false)
            task.setTaskCompleted(success: !Task.isCancelled)
        }
        task.expirationHandler = {
            work.cancel()
        }
    }

    /// Called when the inbox opens; rechecks if the last check is 15+ minutes old, in its own task so leaving doesn't stop it
    func checkIfStale() {
        guard timeSinceLastCheck >= Self.inboxCheckInterval else { return }
        Task { [weak self] in await self?.check(allowDownloads: true) }
    }

    private func checkIfDue() async {
        downloadPending()
        guard timeSinceLastCheck >= Self.foregroundCheckInterval else { return }
        await check(allowDownloads: true)
    }

    private var timeSinceLastCheck: TimeInterval {
        let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date ?? .distantPast
        return Date().timeIntervalSince(last)
    }

    /// Checks every subscribed podcast and followed artist in parallel; a first look only records, so nothing floods the inbox
    /// Counts as done only when it finishes, so a check iOS cut short reruns the next time Trop opens
    private func check(allowDownloads: Bool) async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }
        let started = Date()

        async let podcasts: Void = checkPodcasts()
        async let artists: Void = checkArtists()
        _ = await (podcasts, artists)
        if allowDownloads { downloadPending() }
        guard !Task.isCancelled else { return }
        UserDefaults.standard.set(started, forKey: Self.lastCheckKey)
        Log.updateChecks.info("Checked for new episodes and releases in \(Int(Date().timeIntervalSince(started)))s")
    }

    /// Runs `body` for each item, `concurrency` at a time
    private func forEachConcurrently<Item: Sendable>(
        _ items: [Item],
        _ body: @escaping @MainActor (Item) async -> Void
    ) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, item) in items.enumerated() {
                if index >= Self.concurrency {
                    await group.next()
                }
                guard !Task.isCancelled else { return }
                group.addTask { await body(item) }
            }
        }
    }

    // MARK: Podcasts

    private func checkPodcasts() async {
        let podcasts: [PodcastEntity]
        do {
            podcasts = try await DatabaseService.shared.fetchAllPodcasts()
        } catch {
            Log.updateChecks.error("Loading subscribed podcasts failed: \(error)")
            return
        }
        // Skip the "New Episodes" feed: it would claim other shows' episodes before their show is checked, so no alert fires
        let shows = podcasts.filter { PodcastEntity.isShow($0.id) }
        await forEachConcurrently(shows) { [weak self] podcast in await self?.checkPodcast(podcast) }
    }

    private func checkPodcast(_ podcast: PodcastEntity) async {
        do {
            let json = try await InnerTubeClient.tropShared.browse(browseId: podcast.id)
            let parsed = PodcastDetailViewModel.parsePodcastDetail(from: json, browseId: podcast.id)
            let name = parsed.title.isEmpty ? podcast.name : parsed.title
            let fresh = await EpisodePlaybackStore.shared.syncKnownEpisodes(parsed.episodes, podcastId: podcast.id, podcastName: name)
            // Tracked separately: page visits also store episodes, so a show opened weeks ago would announce its whole backlog
            var checked = Set(UserDefaults.standard.stringArray(forKey: Self.checkedPodcastsKey) ?? [])
            guard checked.contains(podcast.id) else {
                checked.insert(podcast.id)
                UserDefaults.standard.set(Array(checked), forKey: Self.checkedPodcastsKey)
                return
            }
            guard !fresh.isEmpty else { return }
            Log.updateChecks.info("\(fresh.count) new episode(s) for \(name)")
            await announce(episodes: fresh, podcast: podcast, name: name)

            // Only queued, so downloads never hold up the check; foreground checks start the queue afterwards
            guard SettingsStore.shared.autoDownloadNewEpisodes else { return }
            queueForDownload(fresh.prefix(Self.autoDownloadLimit).map { $0.toSongItem() })
        } catch {
            Log.updateChecks.error("Checking \(podcast.id) for new episodes failed: \(error)")
        }
    }

    private func announce(episodes: [EpisodeItem], podcast: PodcastEntity, name: String) async {
        let now = Date()
        let entries = episodes.map { episode in
            NotificationItemEntity(
                id: NotificationItemEntity.episodeId(episode.videoId),
                kind: .episode,
                title: name,
                body: episode.title,
                thumbnailUrl: episode.thumbnailUrl ?? podcast.thumbnailUrl,
                targetId: podcast.id,
                createdAt: now,
                isRead: false
            )
        }
        let added = await NotificationInbox.shared.record(entries)
        guard SettingsStore.shared.newEpisodeNotifications, let first = added.first else { return }
        let body = added.count == 1
            ? first.body
            : String(format: NSLocalizedString("%d new episodes", comment: "New podcast episodes notification"), added.count)
        await NotificationInbox.shared.deliver(
            title: name, body: body, threadId: podcast.id, entries: added
        )
    }

    // MARK: Artists

    private func checkArtists() async {
        let artists: [ArtistEntity]
        do {
            artists = try await DatabaseService.shared.read { db in
                try ArtistEntity
                    .filter(Column("bookmarked_at") != nil && Column("is_podcast_channel") == false)
                    .order(Column("name").asc)
                    .fetchAll(db)
            }
        } catch {
            Log.updateChecks.error("Loading followed artists failed: \(error)")
            return
        }
        await forEachConcurrently(artists) { [weak self] artist in await self?.checkArtist(artist) }
    }

    private func checkArtist(_ artist: ArtistEntity) async {
        do {
            let json = try await InnerTubeClient.tropShared.browse(browseId: artist.id)
            let page = ArtistDetailViewModel.parseArtistDetail(from: json, browseId: artist.id)
            let releases = page.albums.map { (item: $0, kind: NotificationKind.album) }
                + page.singles.map { (item: $0, kind: NotificationKind.single) }
            guard !releases.isEmpty else { return }

            let ids = releases.map(\.item.browseId)
            let artistId = artist.id
            let (known, hasSeenArtist) = try await DatabaseService.shared.read { db in
                let known = try KnownReleaseEntity
                    .filter(keys: ids)
                    .select(Column("id"), as: String.self)
                    .fetchSet(db)
                let seen = try KnownReleaseEntity.filter(Column("artist_id") == artistId).fetchCount(db) > 0
                return (known, seen)
            }
            let unseen = releases.filter { !known.contains($0.item.browseId) }
            guard !unseen.isEmpty else { return }

            let now = Date()
            let rows = unseen.map {
                KnownReleaseEntity(id: $0.item.browseId, artistId: artistId, title: $0.item.title, firstSeenAt: now)
            }
            try await DatabaseService.shared.write { db in
                for row in rows {
                    try row.insert(db, onConflict: .ignore)
                }
            }
            guard hasSeenArtist else { return }

            let newest = Set(
                page.albums.prefix(Self.newestReleasesPerShelf).map(\.browseId)
                    + page.singles.prefix(Self.newestReleasesPerShelf).map(\.browseId)
            )
            let fresh = unseen.filter { newest.contains($0.item.browseId) }
            guard !fresh.isEmpty else { return }
            let name = page.name == "Unknown Artist" ? artist.name : page.name
            Log.updateChecks.info("\(fresh.count) new release(s) for \(name)")
            await announce(releases: fresh, artist: artist, name: name)
        } catch {
            Log.updateChecks.error("Checking \(artist.id) for new releases failed: \(error)")
        }
    }

    private func announce(releases: [(item: AlbumItem, kind: NotificationKind)], artist: ArtistEntity, name: String) async {
        let now = Date()
        let entries = releases.map { release in
            NotificationItemEntity(
                id: NotificationItemEntity.releaseId(release.item.browseId),
                kind: release.kind,
                title: name,
                body: release.item.title,
                thumbnailUrl: release.item.thumbnailUrl ?? artist.thumbnailUrl,
                targetId: release.item.browseId,
                createdAt: now,
                isRead: false
            )
        }
        let added = await NotificationInbox.shared.record(entries)
        guard SettingsStore.shared.newReleaseNotifications, let first = added.first else { return }
        let body: String
        if added.count > 1 {
            body = String(format: NSLocalizedString("%d new releases", comment: "New releases notification"), added.count)
        } else if first.kind == .single {
            body = String(format: NSLocalizedString("New single: %@", comment: "New single notification"), first.body)
        } else {
            body = String(format: NSLocalizedString("New album: %@", comment: "New album notification"), first.body)
        }
        await NotificationInbox.shared.deliver(
            title: name, body: body, threadId: artist.id, entries: added
        )
    }

    // MARK: - Queued downloads

    private func queueForDownload(_ songs: [SongItem]) {
        var pending = loadPending()
        let known = Set(pending.map(\.videoId))
        pending.append(contentsOf: songs.filter { !known.contains($0.videoId) })
        savePending(pending)
    }

    private func savePending(_ pending: [SongItem]) {
        guard !pending.isEmpty else {
            UserDefaults.standard.removeObject(forKey: Self.pendingDownloadsKey)
            return
        }
        do {
            let data = try JSONEncoder().encode(pending)
            UserDefaults.standard.set(data, forKey: Self.pendingDownloadsKey)
        } catch {
            Log.updateChecks.error("Saving queued episode downloads failed: \(error)")
        }
    }

    private func loadPending() -> [SongItem] {
        guard let data = UserDefaults.standard.data(forKey: Self.pendingDownloadsKey) else { return [] }
        do {
            return try JSONDecoder().decode([SongItem].self, from: data)
        } catch {
            Log.updateChecks.error("Reading queued episode downloads failed: \(error)")
            return []
        }
    }

    /// Downloads queued episodes one at a time; each stays queued until its file exists, so failures retry next time
    private func downloadPending() {
        guard !isDownloadingPending, !loadPending().isEmpty else { return }
        guard SettingsStore.shared.autoDownloadNewEpisodes else {
            UserDefaults.standard.removeObject(forKey: Self.pendingDownloadsKey)
            return
        }
        isDownloadingPending = true
        Task { [weak self] in
            var attempted: Set<String> = []
            while let self, let song = self.loadPending().first(where: { !attempted.contains($0.videoId) }) {
                attempted.insert(song.videoId)
                await DownloadManager.shared.download(song: song)
                if DownloadManager.shared.isDownloaded(videoId: song.videoId) {
                    self.savePending(self.loadPending().filter { $0.videoId != song.videoId })
                }
            }
            self?.isDownloadingPending = false
        }
    }
}
