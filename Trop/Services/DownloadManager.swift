//
//  DownloadManager.swift
//  Trop
//
//  Created by 686udjie on 19/07/2026.
//

import AVFoundation
import Combine
import Foundation
import GRDB
import Network
import Nuke
import SwiftUI
import UIKit
import ffmpegkit

@MainActor
final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    @Published private(set) var downloads: [String: DownloadState] = [:]
    /// Videos of saved songs, waiting for their turn or being fetched, by how far along; the song itself is already `.completed`
    @Published private(set) var videoDownloads: [String: Double] = [:]
    @Published private(set) var tracks: [DownloadedTrackEntity] = []
    @Published private(set) var persistedDownloadCount = 0
    @Published private(set) var isLoaded = false

    enum DownloadState: Equatable {
        case notStarted
        case downloading(Double)
        case completed
        case failed(String)
    }

    private static let minimumAudioBytes = 8_192

    private let fileManager = FileManager.default
    private let pathMonitor = NWPathMonitor()
    private var currentPath: NWPath?
    private var isReloading = false
    private var cancelledDownloadIds: Set<String> = []
    private var lastReportedProgress: [String: Double] = [:]
    private var activeFFmpegSessions: [String: FFmpegSession] = [:]
    /// Songs inside `download(song:)`, held from its first line to its return, so a second call for one returns at once
    private var reservedIds: Set<String> = []
    /// Audio and video fetches in flight, for `delete` to stop
    private var transferTasks: [String: Task<Void, Error>] = [:]
    /// Songs fetched at once; more only share the same bandwidth, so every one of them finishes later
    private static let maxActiveSongs = 4
    private var activeSongs = 0
    private var waitingSongs: [(videoId: String, start: CheckedContinuation<Bool, Never>)] = []
    /// One video is saved at a time, as a playlist would fetch dozens at once; the rest wait here
    private var isSavingVideo = false
    private var waitingVideos: [(videoId: String, start: CheckedContinuation<Bool, Never>)] = []

    private var tracksById: [String: DownloadedTrackEntity] = [:]

    private var downloadsDir: URL {
        let base = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        return base.appendingPathComponent("Downloads", isDirectory: true)
    }

    /// Unfinished videos, on their own so a launch can clear what a killed run left behind
    private var partialVideosDir: URL {
        fileManager.temporaryDirectory.appendingPathComponent("PartialVideos", isDirectory: true)
    }

    private init() {
        try? fileManager.removeItem(at: partialVideosDir)
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor [weak self] in
                self?.currentPath = path
            }
        }
        pathMonitor.start(queue: DispatchQueue(label: "com.trop.network"))

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reload()
            }
        }

        Task { await reload() }
    }

    private var isOnWiFi: Bool {
        // Until the first path update arrives, don't block downloads.
        guard let currentPath else { return true }
        return currentPath.usesInterfaceType(.wifi) == true
            || currentPath.usesInterfaceType(.wiredEthernet) == true
    }

    // MARK: - Paths

    func fileURL(for song: SongItem) async -> URL {
        await displayDestinationURL(
            title: song.title,
            artist: song.artists.map(\.name).joined(separator: ", "),
            videoId: song.videoId
        )
    }

    func displayDestinationURL(title: String, artist: String, videoId: String) async -> URL {
        ensureDirectories()
        let rawStem = title.isEmpty ? videoId : (artist.isEmpty ? title : "\(artist) - \(title)")
        let stem = Self.sanitizeFileName(rawStem)
        return downloadsDir.appendingPathComponent("\(stem) [\(videoId)].m4a")
    }

    /// Strips characters illegal on filesystems, trims whitespace/dots and
    /// caps length for APFS's 255-byte limit.
    nonisolated static func sanitizeFileName(_ name: String) -> String {
        var stem = name.replacingOccurrences(of: "/", with: "-")
        let illegal = CharacterSet(charactersIn: ":\\?%*|\"<>").union(.controlCharacters)
        stem = stem.components(separatedBy: illegal).joined(separator: "-")
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
        while stem.utf8.count > 150 { stem = String(stem.dropLast()) }
        stem = stem.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        return stem.isEmpty ? "Untitled" : stem
    }

    /// AAC transcode bitrate for the download quality preference.
    nonisolated static func transcodeBitrate(for quality: DownloadQuality) -> Int {
        switch quality {
        case .auto, .high: return 192_000
        case .standard: return 96_000
        }
    }

    @discardableResult
    func ensureDirectories() -> Bool {
        try? fileManager.createDirectory(at: downloadsDir, withIntermediateDirectories: true)
        return true
    }

    private func resolvedURL(for track: DownloadedTrackEntity) -> URL? {
        let stored = track.localPath
        let url: URL
        if stored.hasPrefix("/") {
            url = URL(fileURLWithPath: stored)
        } else {
            url = downloadsDir.appendingPathComponent(stored)
        }
        if fileManager.fileExists(atPath: url.path) { return url }

        let fileName = (stored as NSString).lastPathComponent
        if !fileName.isEmpty {
            let byName = downloadsDir.appendingPathComponent(fileName)
            if fileManager.fileExists(atPath: byName.path) { return byName }
        }

        return nil
    }

    private func storedPath(for url: URL) -> String {
        url.lastPathComponent
    }

    // MARK: - Reload / reconciliation

    /// Rebuilds the library from the database and the Downloads directory.
    /// Orphaned files are adopted, rows whose files vanished are dropped and
    /// stale absolute paths are rewritten relative to the current container.
    func reload() async {
        guard !isReloading else { return }
        isReloading = true
        defer { isReloading = false }

        ensureDirectories()
        let scanned = scanDownloadedFiles()

        var rebuilt: [String: DownloadedTrackEntity] = [:]
        let databaseTracks = await fetchAllFromDatabase()

        for track in databaseTracks {
            guard let url = resolvedURL(for: track) ?? scanned[track.id] else {
                _ = try? await DatabaseService.shared.delete(track)
                removeFiles(of: track.id)
                continue
            }
            var fixed = track
            fixed.localPath = storedPath(for: url)
            if fixed.localPath != track.localPath {
                try? await DatabaseService.shared.save(fixed)
            }
            rebuilt[fixed.id] = fixed
        }

        for (videoId, url) in scanned where rebuilt[videoId] == nil {
            let metadata = await songMetadata(for: videoId)
            let entity = DownloadedTrackEntity(
                id: videoId,
                title: metadata?.title ?? Self.displayTitle(from: url),
                artist: metadata?.artistName ?? "",
                duration: metadata?.duration ?? 0,
                thumbnailUrl: metadata?.thumbnailUrl,
                localPath: storedPath(for: url),
                downloadedAt: (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate) ?? Date()
            )
            _ = try? await DatabaseService.shared.insertOrReplace(entity)
            rebuilt[videoId] = entity
            Log.downloadManager.notice("Recovered orphaned download \(videoId) from \(url.lastPathComponent)")
        }

        apply(rebuilt)
        isLoaded = true
    }

    func reconcileDownloadedFiles() async {
        await reload()
    }

    private func apply(_ newTracks: [String: DownloadedTrackEntity]) {
        tracksById = newTracks
        let sorted = newTracks.values.sorted { $0.downloadedAt > $1.downloadedAt }
        if tracks != sorted { tracks = sorted }
        if persistedDownloadCount != newTracks.count { persistedDownloadCount = newTracks.count }
    }

    private func scanDownloadedFiles(withExtension fileExtension: String = "m4a") -> [String: URL] {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fileManager.contentsOfDirectory(
            at: downloadsDir,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        var found: [String: URL] = [:]
        var dates: [String: Date] = [:]

        for url in urls where url.pathExtension.lowercased() == fileExtension {
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard (values?.fileSize ?? 0) >= Self.minimumAudioBytes else { continue }
            guard let videoId = Self.videoId(from: url.lastPathComponent) else { continue }
            let modified = values?.contentModificationDate ?? .distantPast
            if let existingDate = dates[videoId], existingDate >= modified { continue }
            found[videoId] = url
            dates[videoId] = modified
        }
        return found
    }

    /// Extracts the video id from `Artist - Title [<id>].m4a`.
    nonisolated static func videoId(from fileName: String) -> String? {
        let base = (fileName as NSString).deletingPathExtension
        guard let range = base.range(of: #"\[([A-Za-z0-9_-]{6,})\]$"#, options: .regularExpression) else {
            return nil
        }
        let bracketed = base[range]
        return bracketed.dropFirst().dropLast().description
    }

    nonisolated private static func displayTitle(from url: URL) -> String {
        var base = (url.lastPathComponent as NSString).deletingPathExtension
        if let range = base.range(of: #"\s*\[[A-Za-z0-9_-]{6,}\]$"#, options: .regularExpression) {
            base.removeSubrange(range)
        }
        return base.isEmpty ? url.lastPathComponent : base
    }

    private func songMetadata(for videoId: String) async -> SongEntity? {
        try? await DatabaseService.shared.fetchOne(SongEntity.self, key: videoId)
    }
}

// MARK: - Download

extension DownloadManager {

    /// `first` puts the song ahead of the waiting ones, for a song the user picked on its own
    func download(song: SongItem, first: Bool = false) async {
        let videoId = song.videoId
        // Taken before the first await, so another call can't slip in while this one looks for the file
        guard reservedIds.insert(videoId).inserted else {
            Log.downloadManager.debug("Download already in progress for \(videoId)")
            return
        }
        defer { reservedIds.remove(videoId) }
        // A delete from before this call; one during it must stay, so this comes before the first await
        cancelledDownloadIds.remove(videoId)
        lastReportedProgress.removeValue(forKey: videoId)

        if let existing = await localURL(for: videoId),
           let size = try? existing.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size >= Self.minimumAudioBytes {
            downloads[videoId] = .completed
            if tracksById[videoId] == nil {
                await adoptExistingFile(at: existing, song: song)
            }
            return
        }

        var bgTask: UIBackgroundTaskIdentifier = .invalid
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "trop-download-\(videoId)") {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
        defer {
            if bgTask != .invalid { UIApplication.shared.endBackgroundTask(bgTask) }
        }

        let artist = song.artists.map(\.name).joined(separator: ", ")
        let downloadStart = CFAbsoluteTimeGetCurrent()
        Log.downloadManager.debug("Starting download: \(artist) - \(song.title) (\(videoId))")

        setProgress(0.02, for: videoId)
        // Deleted while waiting: `delete` already cleaned up
        guard await takeTurn(videoId, first: first) else { return }
        var hasTurn = true
        defer { if hasTurn { endTurn() } }

        if SettingsStore.shared.wifiOnlyDownloads, !isOnWiFi {
            downloads[videoId] = .failed("Wi-Fi Only is enabled and you are not on Wi-Fi.")
            return
        }

        let fileURL = await fileURL(for: song)
        do {
            if fileManager.fileExists(atPath: fileURL.path) {
                try? fileManager.removeItem(at: fileURL)
            }

            async let artworkData = prefetchArtwork(from: song.thumbnailUrl)

            setProgress(0.05, for: videoId)
            let resolveStart = CFAbsoluteTimeGetCurrent()
            let result = try await PlaybackManager.shared.resolve(
                videoId: videoId,
                forDownload: true
            )
            let resolveElapsed = CFAbsoluteTimeGetCurrent() - resolveStart
            let streamURL = result.streamUrl
            let isAACStream = result.mimeType.lowercased().contains("mp4a")
                || result.mimeType.lowercased().contains("aac")
            Log.downloadManager.debug("RESOLVE \(String(format: "%.1f", resolveElapsed))s codec=\(result.mimeType) isAAC=\(isAACStream)")

            guard let url = URL(string: streamURL) else {
                throw DownloadError.invalidStreamURL
            }

            // Deleted during the lookup
            if cancelledDownloadIds.contains(videoId) { throw CancellationError() }

            let savesVideo = await shouldSaveVideo(of: song, result: result)

            // Deleted during the video check, when there was no transfer yet for `delete` to stop
            if cancelledDownloadIds.contains(videoId) { throw CancellationError() }

            let tempDownload = fileManager.temporaryDirectory
                .appendingPathComponent("\(UUID().uuidString).\(isAACStream ? "m4a" : "webm")")
            defer { try? fileManager.removeItem(at: tempDownload) }
            let dlStart = CFAbsoluteTimeGetCurrent()
            try await fetchAudio(from: url, to: tempDownload, videoId: videoId)
            let dlElapsed = CFAbsoluteTimeGetCurrent() - dlStart
            let dlSize = (try? tempDownload.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            Log.downloadManager.debug("DOWNLOAD \(String(format: "%.1f", dlElapsed))s \(dlSize / 1024)KB")

            let artwork = await artworkData

            // Deleted after the transfer ended, with no ffmpeg run yet for `delete` to stop
            if cancelledDownloadIds.contains(videoId) { throw CancellationError() }

            ensureDirectories()
            setProgress(0.88, for: videoId)
            let ffmpegStart = CFAbsoluteTimeGetCurrent()
            if isAACStream {
                // AVFoundation can open AAC/MP4; validate before remux.
                let validateStart = CFAbsoluteTimeGetCurrent()
                try await validateDownloadedFile(at: tempDownload)
                Log.downloadManager.debug("VALIDATE \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - validateStart))s")

                Log.downloadManager.debug("FFMPEG remux (AAC passthrough)...")
                try await attachMetadata(
                    to: tempDownload,
                    title: song.title,
                    artist: artist,
                    artworkData: artwork,
                    videoId: videoId
                )
                try fileManager.moveItem(at: tempDownload, to: fileURL)
            } else {
                // WebM/Opus is not readable by AVFoundation — transcode first,
                // then validate the generated .m4a.
                Log.downloadManager.debug("FFMPEG transcode (Opus -> AAC)...")
                try await processAudio(
                    TranscodeRequest(
                        inputURL: tempDownload,
                        outputURL: fileURL,
                        title: song.title,
                        artist: artist,
                        artworkData: artwork
                    ),
                    videoId: videoId
                )
                let validateStart = CFAbsoluteTimeGetCurrent()
                do {
                    try await validateDownloadedFile(at: fileURL)
                } catch {
                    try? fileManager.removeItem(at: fileURL)
                    throw error
                }
                Log.downloadManager.debug("VALIDATE \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - validateStart))s")
            }
            Log.downloadManager.debug("FFMPEG \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - ffmpegStart))s")

            // Search songs lack a duration, so read it from the file, before the cancel check so a delete mid-read still wins
            var finished = song
            if finished.duration <= 0 {
                finished.duration = await audioDuration(at: fileURL)
            }

            if cancelledDownloadIds.contains(videoId) {
                cancelledDownloadIds.remove(videoId)
                lastReportedProgress.removeValue(forKey: videoId)
                try? fileManager.removeItem(at: fileURL)
                downloads[videoId] = .notStarted
                return
            }

            let entity = DownloadedTrackEntity(
                id: videoId,
                title: song.title,
                artist: artist,
                duration: finished.duration,
                thumbnailUrl: song.thumbnailUrl,
                localPath: storedPath(for: fileURL),
                downloadedAt: Date()
            )
            await register(entity)
            // Deleted while the row was saved: `delete` may have looked before it landed, so remove it again
            if cancelledDownloadIds.contains(videoId) {
                await delete(videoId: videoId)
                cancelledDownloadIds.remove(videoId)
                return
            }
            // Playable now, so it counts as downloaded and can be removed while its video waits
            downloads[videoId] = .completed
            lastReportedProgress.removeValue(forKey: videoId)
            // Keep lyrics with the file for offline use; the real duration lets providers check the length
            Task(priority: .utility) { await LyricsService.shared.prefetchForOffline(song: finished) }

            // Videos have their own queue, so the next song needn't wait for this one's
            endTurn()
            hasTurn = false
            if savesVideo {
                // Deleted meanwhile: `delete` already cleaned up
                guard await saveVideo(of: song, audioURL: fileURL, first: first) else { return }
            }

            let totalElapsed = CFAbsoluteTimeGetCurrent() - downloadStart
            Log.downloadManager.debug("DONE \(String(format: "%.1f", totalElapsed))s total: \(artist) - \(song.title)")
        } catch is CancellationError {
            cancelledDownloadIds.remove(videoId)
            lastReportedProgress.removeValue(forKey: videoId)
            try? fileManager.removeItem(at: fileURL)
            downloads[videoId] = .notStarted
        } catch {
            if cancelledDownloadIds.contains(videoId) || (error as? URLError)?.code == .cancelled {
                cancelledDownloadIds.remove(videoId)
                lastReportedProgress.removeValue(forKey: videoId)
                try? fileManager.removeItem(at: fileURL)
                downloads[videoId] = .notStarted
                return
            }
            if downloads[videoId] != .completed {
                try? fileManager.removeItem(at: fileURL)
            }
            downloads[videoId] = .failed(userFacingDownloadError(error))
            lastReportedProgress.removeValue(forKey: videoId)
            Log.downloadManager.error("Failed download \(videoId): \(error.localizedDescription)")
        }
    }

    private func adoptExistingFile(at url: URL, song: SongItem) async {
        let entity = DownloadedTrackEntity(
            id: song.videoId,
            title: song.title,
            artist: song.artists.map(\.name).joined(separator: ", "),
            duration: song.duration,
            thumbnailUrl: song.thumbnailUrl,
            localPath: storedPath(for: url),
            downloadedAt: (try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate) ?? Date()
        )
        await register(entity)
    }

    private func register(_ entity: DownloadedTrackEntity) async {
        tracksById[entity.id] = entity
        apply(tracksById)
        do {
            try await DatabaseService.shared.insertOrReplace(entity)
        } catch {
            Log.downloadManager.error("Failed to persist download \(entity.id): \(error)")
        }
    }

    // MARK: - Validation & Errors

    private func validateDownloadedFile(at url: URL) async throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        let size = values.fileSize ?? 0
        // Real audio streams are well above this; error/HTML bodies are not.
        guard size >= Self.minimumAudioBytes else {
            Log.downloadManager.error("Downloaded file too small (\(size) bytes) — likely a dead stream URL")
            throw DownloadError.invalidStreamURL
        }

        let asset = AVURLAsset(url: url)
        let audioTracks: [AVAssetTrack]
        do {
            audioTracks = try await asset.loadTracks(withMediaType: .audio)
        } catch {
            Log.downloadManager.error("Cannot open downloaded file as audio: \(error.localizedDescription)")
            throw DownloadError.invalidStreamURL
        }
        guard !audioTracks.isEmpty else {
            Log.downloadManager.error("Downloaded file has no audio track — rejecting as invalid stream")
            throw DownloadError.invalidStreamURL
        }
    }

    /// A finished file's length in whole seconds, or 0 if it can't be read
    private func audioDuration(at url: URL) async -> Int {
        do {
            let seconds = try await AVURLAsset(url: url).load(.duration).seconds
            return seconds.isFinite ? Int(seconds.rounded()) : 0
        } catch {
            Log.downloadManager.error("Reading the duration of \(url.lastPathComponent) failed: \(error.localizedDescription)")
            return 0
        }
    }

    private func userFacingDownloadError(_ error: Error) -> String {
        if let urlError = error as? URLError {
            if SettingsStore.shared.wifiOnlyDownloads, !isOnWiFi { return "Wi-Fi Only is enabled and you are not on Wi-Fi." }
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost:
                return "No internet connection."
            case .timedOut:
                return "The download timed out."
            default:
                break
            }
        }
        if let downloadError = error as? DownloadError {
            return downloadError.errorDescription ?? "Download failed. Try again."
        }
        let nsError = error as NSError
        if nsError.domain == AVFoundationErrorDomain {
            return "Could not process this track for offline playback. Try again."
        }
        return "Download failed. Try again."
    }

    // MARK: - State

    static func shouldRefreshPersistedLibrary(
        old: [String: DownloadState],
        new: [String: DownloadState]
    ) -> Bool {
        for (videoId, newState) in new {
            let oldState = old[videoId] ?? .notStarted
            if oldState == newState { continue }
            switch (oldState, newState) {
            case (.downloading, .completed), (.downloading, .failed),
                 (.completed, .notStarted), (.failed, .notStarted),
                 (.notStarted, .completed):
                return true
            default:
                continue
            }
        }
        for (videoId, oldState) in old where new[videoId] == nil {
            if case .completed = oldState { return true }
        }
        return false
    }

    private func cancelAllActiveDownloads() {
        for (videoId, state) in downloads {
            if case .downloading = state {
                cancelledDownloadIds.insert(videoId)
            }
        }
        // Started but not showing progress yet
        cancelledDownloadIds.formUnion(reservedIds)
        for (videoId, session) in activeFFmpegSessions {
            cancelledDownloadIds.insert(videoId)
            session.cancel()
        }
        activeFFmpegSessions.removeAll()
        waitingSongs.forEach { $0.start.resume(returning: false) }
        waitingSongs.removeAll()
        waitingVideos.forEach { $0.start.resume(returning: false) }
        waitingVideos.removeAll()
        transferTasks.values.forEach { $0.cancel() }
        transferTasks.removeAll()
    }

    private func setProgress(_ fraction: Double, for videoId: String) {
        let clamped = min(0.99, max(0, fraction))
        let last = lastReportedProgress[videoId] ?? -1
        guard clamped >= 0.99 || last < 0 || clamped - last >= 0.02 else { return }
        lastReportedProgress[videoId] = clamped
        downloads[videoId] = .downloading(clamped)
    }

    /// Only for a video still listed, so progress after a delete can't bring it back
    private func setVideoProgress(_ fraction: Double, for videoId: String) {
        let clamped = min(0.99, max(0, fraction))
        guard let last = videoDownloads[videoId], clamped >= 0.99 || clamped - last >= 0.02 else { return }
        videoDownloads[videoId] = clamped
    }

    private func prefetchArtwork(from thumbnailUrl: String?) async -> Data? {
        guard let thumbUrl = thumbnailUrl, let url = URL(string: thumbUrl) else { return nil }
        guard let image = try? await ArtworkLoader.image(for: url) else { return nil }
        return image.jpegData(compressionQuality: 0.9)
    }

    // MARK: - Queue

    /// Waits until fewer than `maxActiveSongs` are downloading; false when the song is deleted first
    private func takeTurn(_ videoId: String, first: Bool) async -> Bool {
        guard activeSongs >= Self.maxActiveSongs else {
            activeSongs += 1
            return true
        }
        return await withCheckedContinuation { waitingSongs.insert((videoId, $0), at: first ? 0 : waitingSongs.count) }
    }

    /// Hands the turn to the next waiting song
    private func endTurn() {
        if waitingSongs.isEmpty {
            activeSongs -= 1
        } else {
            waitingSongs.removeFirst().start.resume(returning: true)
        }
    }

    /// Waits for the video being saved; false when the song is deleted first
    private func takeVideoTurn(_ videoId: String, first: Bool) async -> Bool {
        guard isSavingVideo else {
            isSavingVideo = true
            return true
        }
        return await withCheckedContinuation { waitingVideos.insert((videoId, $0), at: first ? 0 : waitingVideos.count) }
    }

    /// Hands the video turn to the next waiting song
    private func endVideoTurn() {
        if waitingVideos.isEmpty {
            isSavingVideo = false
        } else {
            waitingVideos.removeFirst().start.resume(returning: true)
        }
    }

    private func stopWaiting(_ videoId: String) {
        if let index = waitingSongs.firstIndex(where: { $0.videoId == videoId }) {
            waitingSongs.remove(at: index).start.resume(returning: false)
        }
        if let index = waitingVideos.firstIndex(where: { $0.videoId == videoId }) {
            waitingVideos.remove(at: index).start.resume(returning: false)
        }
    }

    // MARK: - File Transfer

    private func fetchAudio(from url: URL, to file: URL, videoId: String) async throws {
        let task = Task {
            try await Self.fetchInPieces(from: url, to: file) { [self] fraction in
                // Reporting progress after a delete would bring the download back
                try Task.checkCancellation()
                setProgress(0.05 + 0.80 * fraction, for: videoId)
            }
        }
        transferTasks[videoId] = task
        let result = await task.result
        // Only while the entry is still this transfer's: a delete takes it, a newer download replaces it
        if transferTasks[videoId] == task { transferTasks.removeValue(forKey: videoId) }
        try result.get()
    }

    nonisolated private static let pieceBytes = 1024 * 1024
    nonisolated private static let piecesAtOnce = 3

    /// Writes `url` to `file` in Range requests, as googlevideo can hold a whole-file one to about playback speed;
    /// `onPiece` gets the fraction done and can stop it by throwing
    nonisolated private static func fetchInPieces(
        from url: URL,
        to file: URL,
        onPiece: @MainActor (Double) throws -> Void
    ) async throws {
        try Data().write(to: file)
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }

        // The first piece also tells the file's length
        let (first, total) = try await fetchPiece(of: url, at: 0)
        try handle.write(contentsOf: first)
        var done = first.count
        try await onPiece(Double(done) / Double(total))

        try await withThrowingTaskGroup(of: (offset: Int, data: Data).self) { group in
            var next = done
            func startNext() {
                guard next < total else { return }
                let offset = next
                next += pieceBytes
                group.addTask {
                    let data = try await fetchPiece(of: url, at: offset).data
                    guard data.count == min(pieceBytes, total - offset) else { throw URLError(.networkConnectionLost) }
                    return (offset, data)
                }
            }
            for _ in 0..<piecesAtOnce { startNext() }
            while let piece = try await group.next() {
                startNext()
                try handle.seek(toOffset: UInt64(piece.offset))
                try handle.write(contentsOf: piece.data)
                done += piece.data.count
                try await onPiece(Double(done) / Double(total))
            }
        }
    }

    nonisolated private static func fetchPiece(of url: URL, at offset: Int) async throws -> (data: Data, total: Int) {
        var request = URLRequest(url: url, timeoutInterval: 30)
        request.setValue("bytes=\(offset)-\(offset + pieceBytes - 1)", forHTTPHeaderField: "Range")
        request.allowsCellularAccess = !SettingsStore.shared.wifiOnlyDownloads
        let (data, response) = try await dataRetrying(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 206, !data.isEmpty,
              let total = http.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int($0) }) else {
            throw DownloadError.invalidStreamURL
        }
        return (data, total)
    }

    /// Tries again after a dropped connection, such as when Trop was in the background;
    /// the shared session still has the connection open that SwiftyTube checked the link on
    nonisolated private static func dataRetrying(_ request: URLRequest) async throws -> (Data, URLResponse) {
        for attempt in 1...3 {
            do {
                return try await URLSession.shared.data(for: request)
            } catch let error as URLError where error.code != .cancelled {
                try await Task.sleep(for: .seconds(attempt))
            }
        }
        return try await URLSession.shared.data(for: request)
    }

    /// Runs FFmpeg off the main actor via the async API.
    private func runFFmpeg(
        arguments: [String],
        videoId: String? = nil
    ) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let lock = NSLock()
            var finished = false
            let finish: (Result<Void, Error>) -> Void = { result in
                lock.lock()
                defer { lock.unlock() }
                guard !finished else { return }
                finished = true
                continuation.resume(with: result)
            }

            let session = FFmpegKit.execute(
                withArgumentsAsync: arguments,
                withCompleteCallback: { [weak self] session in
                    if let videoId {
                        Task { @MainActor in
                            self?.activeFFmpegSessions.removeValue(forKey: videoId)
                        }
                    }
                    let rc = session?.getReturnCode()
                    if ReturnCode.isSuccess(rc) {
                        finish(.success(()))
                    } else if ReturnCode.isCancel(rc) {
                        finish(.failure(CancellationError()))
                    } else {
                        let output = session?.getOutput() ?? "unknown"
                        Log.downloadManager.debug("FFmpeg output: \(output)")
                        finish(.failure(NSError(
                            domain: "DownloadManager",
                            code: -1,
                            userInfo: [NSLocalizedDescriptionKey: "FFmpeg processing failed"]
                        )))
                    }
                },
                withLogCallback: nil,
                withStatisticsCallback: nil
            )

            if let videoId, let session {
                Task { @MainActor in
                    self.activeFFmpegSessions[videoId] = session
                }
            }
        }
    }

}

// MARK: - Video

extension DownloadManager {
    /// The saved video, an .mp4 named like the song's audio file with "(Video)" in front
    func videoURL(for videoId: String) -> URL? {
        guard let track = tracksById[videoId], let audioURL = resolvedURL(for: track) else { return nil }
        let url = Self.videoURL(besideAudio: audioURL)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    /// `(Video) Artist - Title [id].mp4`: Files cuts long names in the middle, so the label goes first
    /// to tell it apart from the audio; the id stays last, where `videoId(from:)` and `removeFiles(of:)` look for it
    nonisolated private static func videoURL(besideAudio audioURL: URL) -> URL {
        let stem = audioURL.deletingPathExtension().lastPathComponent
        return audioURL.deletingLastPathComponent().appendingPathComponent("(Video) \(stem).mp4")
    }

    private func shouldSaveVideo(of song: SongItem, result: PlaybackResult) async -> Bool {
        guard SettingsStore.shared.downloadVideos else { return false }
        return await VideoAvailability.shared.hasVideo(
            videoId: song.videoId, rowType: song.musicVideoType, result: result, using: InnerTubeClient.tropShared
        )
    }

    /// Adds the video to a saved song, keeping just the audio if that fails; false when the song was deleted meanwhile
    private func saveVideo(of song: SongItem, audioURL: URL, first: Bool) async -> Bool {
        let videoId = song.videoId
        videoDownloads[videoId] = 0
        defer { videoDownloads.removeValue(forKey: videoId) }
        // Deleted while waiting: `delete` already cleaned up
        guard await takeVideoTurn(videoId, first: first) else { return false }
        defer { endVideoTurn() }
        // Deleted as its turn came, when there was no transfer yet for `delete` to stop
        if cancelledDownloadIds.contains(videoId) { return false }
        // Turned off while this one waited: keep just the audio
        guard SettingsStore.shared.downloadVideos else { return true }

        let task = Task { try await fetchVideo(of: song, audioURL: audioURL) }
        transferTasks[videoId] = task
        let result = await task.result
        if transferTasks[videoId] == task { transferTasks.removeValue(forKey: videoId) }
        guard !task.isCancelled else { return false }
        if case .failure(let error) = result {
            Log.downloadManager.error("Saving the video of \(videoId) failed, keeping the audio: \(error.localizedDescription)")
        }
        return true
    }

    private func fetchVideo(of song: SongItem, audioURL: URL) async throws {
        let videoId = song.videoId
        let start = CFAbsoluteTimeGetCurrent()
        let stream = try await PlaybackManager.shared.resolveVideoOnlyURL(videoId: videoId)
        guard let url = URL(string: stream) else { throw DownloadError.invalidStreamURL }

        try fileManager.createDirectory(at: partialVideosDir, withIntermediateDirectories: true)
        let picture = partialVideosDir.appendingPathComponent("\(UUID().uuidString).video")
        let merged = partialVideosDir.appendingPathComponent("\(UUID().uuidString).mp4")
        defer {
            try? fileManager.removeItem(at: picture)
            try? fileManager.removeItem(at: merged)
        }
        try await Self.fetchInPieces(from: url, to: picture) { [self] fraction in
            // Reporting progress after a delete would bring the download back
            try Task.checkCancellation()
            setVideoProgress(fraction, for: videoId)
        }

        // The sound goes in too, so the file also plays outside Trop
        var args = ["-y", "-i", picture.path, "-i", audioURL.path, "-map", "0:v:0", "-map", "1:a:0", "-c", "copy"]
        args += ffmpegMetadataArgs(title: song.title, artist: song.artists.map(\.name).joined(separator: ", "))
        args += ["-movflags", "+faststart", merged.path]
        try await runFFmpeg(arguments: args, videoId: videoId)

        try Task.checkCancellation()
        let destination = Self.videoURL(besideAudio: audioURL)
        try? fileManager.removeItem(at: destination)
        try fileManager.moveItem(at: merged, to: destination)
        // Playing it already: its verdict came before the file existed
        let nowPlaying = NowPlaying.shared
        if nowPlaying.videoId == videoId, !nowPlaying.hasVideo {
            nowPlaying.updateVideoAvailability(videoId: videoId, hasVideo: true)
        }
        Log.downloadManager.debug("VIDEO \(String(format: "%.1f", CFAbsoluteTimeGetCurrent() - start))s \(videoId)")
    }
}

// MARK: - Delete & queries

extension DownloadManager {
    func delete(videoId: String) async {
        cancelledDownloadIds.insert(videoId)
        stopWaiting(videoId)
        transferTasks.removeValue(forKey: videoId)?.cancel()
        if let session = activeFFmpegSessions.removeValue(forKey: videoId) {
            session.cancel()
        }
        lastReportedProgress.removeValue(forKey: videoId)
        downloads[videoId] = .notStarted
        videoDownloads.removeValue(forKey: videoId)
        tracksById.removeValue(forKey: videoId)

        if let entity = try? await DatabaseService.shared.fetchOne(DownloadedTrackEntity.self, key: videoId) {
            if let url = resolvedURL(for: entity) {
                try? fileManager.removeItem(at: url)
            }
            _ = try? await DatabaseService.shared.delete(entity)
        }
        removeFiles(of: videoId)

        apply(tracksById)
    }

    /// Removes a song's audio and video, including leftovers; matches names only, as a playlist delete runs this per song
    private func removeFiles(of videoId: String) {
        let names = (try? fileManager.contentsOfDirectory(atPath: downloadsDir.path)) ?? []
        for name in names where name.contains("[\(videoId)].") {
            try? fileManager.removeItem(at: downloadsDir.appendingPathComponent(name))
        }
    }

    func deleteAll() async {
        cancelAllActiveDownloads()

        // Remove files directly so orphaned downloads are cleaned too.
        for url in [scanDownloadedFiles(), scanDownloadedFiles(withExtension: "mp4")].flatMap(\.values) {
            try? fileManager.removeItem(at: url)
        }
        let tracks = await fetchAllFromDatabase()
        for track in tracks {
            _ = try? await DatabaseService.shared.delete(track)
        }

        tracksById.removeAll()
        downloads.removeAll()
        videoDownloads.removeAll()
        // Keep cancelledDownloadIds so in-flight download(song:) ops still see cancel.
        lastReportedProgress.removeAll()
        apply([:])
    }

    // MARK: - Local URL Resolution

    func localURL(for videoId: String) async -> URL? {
        if let track = tracksById[videoId], let url = resolvedURL(for: track) {
            repairStoredPathIfNeeded(track, url: url)
            return url
        }

        guard let entity = try? await DatabaseService.shared.fetchOne(
            DownloadedTrackEntity.self,
            key: videoId
        ) else {
            Log.downloadManager.debug("localURL: no DB entity for \(videoId)")
            return nil
        }

        guard let url = resolvedURL(for: entity) else {
            Log.downloadManager.debug("localURL: \(videoId) file not found (stored=\(entity.localPath))")
            return nil
        }

        var fixed = entity
        fixed.localPath = storedPath(for: url)
        tracksById[fixed.id] = fixed
        if fixed.localPath != entity.localPath {
            try? await DatabaseService.shared.save(fixed)
        }
        apply(tracksById)
        return url
    }

    private func repairStoredPathIfNeeded(_ track: DownloadedTrackEntity, url: URL) {
        let current = storedPath(for: url)
        guard track.localPath != current else { return }
        var fixed = track
        fixed.localPath = current
        tracksById[fixed.id] = fixed
        apply(tracksById)
        Task { try? await DatabaseService.shared.save(fixed) }
    }

    // MARK: - Query Helpers

    func isDownloaded(videoId: String) -> Bool {
        tracksById[videoId] != nil
    }

    func fetchAll() async -> [DownloadedTrackEntity] {
        Array(tracksById.values)
    }

    func fetchAllSorted() async -> [DownloadedTrackEntity] {
        tracks
    }

    private func fetchAllFromDatabase() async -> [DownloadedTrackEntity] {
        (try? await DatabaseService.shared.fetchAll(DownloadedTrackEntity.self)) ?? []
    }

    struct ActiveDownload {
        let videoId: String
        let progress: Double
        /// The video of a song that is already saved
        let isVideo: Bool
    }

    /// Songs downloading and videos of saved ones; a video only starts once its song is saved, so no id is in both
    var activeDownloads: [ActiveDownload] {
        let songs = downloads.compactMap { videoId, state -> ActiveDownload? in
            if case .downloading(let progress) = state {
                return ActiveDownload(videoId: videoId, progress: progress, isVideo: false)
            }
            return nil
        }
        let videos = videoDownloads.map { ActiveDownload(videoId: $0.key, progress: $0.value, isVideo: true) }
        return (songs + videos).sorted { $0.progress > $1.progress }
    }

    func totalStorageBytes() async -> Int64 {
        var total: Int64 = 0
        for track in tracksById.values {
            guard let url = resolvedURL(for: track) else { continue }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            total += Int64(size)
        }
        for (videoId, url) in scanDownloadedFiles(withExtension: "mp4") where tracksById[videoId] != nil {
            total += Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        }
        return total
    }

    func state(for videoId: String) -> DownloadState {
        if let state = downloads[videoId], state != .notStarted {
            return state
        }
        return tracksById[videoId] != nil ? .completed : .notStarted
    }

    private func ffmpegMetadataArgs(title: String, artist: String) -> [String] {
        ["-metadata", "title=\(title)", "-metadata", "artist=\(artist)"]
    }

    private func writeTempArtwork(_ data: Data?) throws -> URL? {
        guard let data else { return nil }
        let url = fileManager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).jpg")
        try data.write(to: url)
        return url
    }

    /// Uses ffmpeg to remux an existing AAC file with metadata (title/artist/artwork).
    /// `-c copy` avoids re-encoding — just copies the audio stream and injects metadata atoms.
    private func attachMetadata(
        to fileURL: URL,
        title: String,
        artist: String,
        artworkData: Data?,
        videoId: String
    ) async throws {
        let tempOutput = fileManager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        let artworkURL = try writeTempArtwork(artworkData)
        defer {
            try? fileManager.removeItem(at: tempOutput)
            if let artworkURL {
                try? fileManager.removeItem(at: artworkURL)
            }
        }

        var args = ["-y", "-i", fileURL.path]
        if let artworkURL {
            args += [
                "-i", artworkURL.path,
                "-map", "0:a",
                "-map", "1",
                "-c:a", "copy",
                "-c:v", "mjpeg",
                "-disposition:v", "attached_pic"
            ]
        } else {
            args += ["-c", "copy"]
        }
        args += ffmpegMetadataArgs(title: title, artist: artist)
        args.append(tempOutput.path)

        try await runFFmpeg(arguments: args, videoId: videoId)
        try? fileManager.removeItem(at: fileURL)
        try fileManager.moveItem(at: tempOutput, to: fileURL)
    }

    /// Transcodes a non-AAC stream (Opus, etc.) to AAC with metadata using ffmpeg.
    private func processAudio(_ request: TranscodeRequest, videoId: String) async throws {
        let bitrate = Self.transcodeBitrate(for: SettingsStore.shared.downloadQuality)
        let tempOutput = fileManager.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        let artworkURL = try writeTempArtwork(request.artworkData)
        defer {
            try? fileManager.removeItem(at: tempOutput)
            if let artworkURL {
                try? fileManager.removeItem(at: artworkURL)
            }
        }

        var args = ["-y", "-i", request.inputURL.path]
        if let artworkURL {
            args += [
                "-i", artworkURL.path,
                "-map", "0:a",
                "-map", "1",
                "-c:a", "aac",
                "-b:a", "\(bitrate)",
                "-c:v", "mjpeg",
                "-disposition:v", "attached_pic"
            ]
        } else {
            args += ["-c:a", "aac", "-b:a", "\(bitrate)"]
        }
        args += ffmpegMetadataArgs(title: request.title, artist: request.artist)
        args.append(tempOutput.path)

        try await runFFmpeg(arguments: args, videoId: videoId)
        try? fileManager.removeItem(at: request.outputURL)
        try fileManager.moveItem(at: tempOutput, to: request.outputURL)
    }

    private struct TranscodeRequest {
        let inputURL: URL
        let outputURL: URL
        let title: String
        let artist: String
        let artworkData: Data?
    }
}

enum DownloadError: Error, LocalizedError {
    case invalidStreamURL
    case transcodeFailed

    var errorDescription: String? {
        switch self {
        case .invalidStreamURL:
            return "The stream URL returned by the server was invalid"
        case .transcodeFailed:
            return "Could not convert this track for offline playback."
        }
    }
}

// MARK: - Environment

private struct DownloadManagerEnvironmentKey: EnvironmentKey {
    @MainActor static var defaultValue: DownloadManager { .shared }
}

extension EnvironmentValues {
    var downloadManager: DownloadManager {
        get { self[DownloadManagerEnvironmentKey.self] }
        set { self[DownloadManagerEnvironmentKey.self] = newValue }
    }
}
