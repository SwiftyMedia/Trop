//
//  UploadLibrary.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import Foundation
import GRDB
import Observation
import UniformTypeIdentifiers

/// The account's YouTube Music uploads, stored as library songs behind Library › Uploaded
@MainActor
@Observable
final class UploadLibrary {
    static let shared = UploadLibrary()

    /// A short message shown after an upload, like a toast
    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let text: String
    }

    /// File types YouTube Music accepts for upload
    nonisolated static let uploadTypes: [UTType] = MusicUploads.supportedExtensions.sorted()
        .compactMap { UTType(filenameExtension: $0) }

    nonisolated static func isUploadedTrack(_ song: SongItem?) -> Bool {
        song?.musicVideoType == MusicUploads.musicVideoType
    }

    /// Bumped whenever the stored uploads change, so open lists reload
    private(set) var revision = 0
    /// Picked files not sent yet, the one sending included
    private var pendingUploads = 0
    /// Sent files YouTube Music hasn't listed yet, as it processes each one first
    private var processingUploads = 0
    private(set) var notice: Notice?
    /// Uploads the account gained elsewhere since the app last looked
    private(set) var hasNewUploads = UserDefaults.standard.bool(forKey: Keys.hasNewUploads)

    private var uploadedIds: Set<String> = []
    @ObservationIgnored private var entityIds: [String: String] = [:]
    /// Deleted here but maybe still listed until YouTube Music catches up
    @ObservationIgnored private var deletedIds: Set<String> = []
    @ObservationIgnored private var refreshTask: Task<[UploadedSong], Error>?
    @ObservationIgnored private var uploadChain: Task<Void, Never>?
    @ObservationIgnored private var checkedAccounts: Set<String> = []
    @ObservationIgnored private var processingPoll: Task<Void, Never>?
    @ObservationIgnored private var processingDeadline = Date.distantPast

    private static let processingInterval: Duration = .seconds(3)
    private static let processingTimeout: TimeInterval = 180

    private var tube: InnerTubeClient { InnerTubeClient.tropShared }

    private enum Keys {
        static let hasNewUploads = "uploads.hasNew"
        static let knownIds = "uploads.knownIdsByAccount"
    }

    private init() {
        Task { await loadStoredIds() }
    }

    /// What uploads are doing right now, for a spinner's label
    var statusText: String? {
        if pendingUploads > 0 { return String(localized: "Uploading…") }
        if processingUploads > 0 { return String(localized: "Processing…") }
        return nil
    }

    var count: Int { uploadedIds.count }

    /// Whether any uploads were stored, known before the Uploaded list loads
    var hasStoredUploads: Bool { !uploadedIds.isEmpty }

    /// Whether a song is one of the account's uploads
    func isUploaded(_ videoId: String) -> Bool {
        uploadedIds.contains(videoId)
    }

    func canDelete(_ song: SongItem) -> Bool {
        AccountSheetState.shared.isLoggedIn && (Self.isUploadedTrack(song) || isUploaded(song.videoId))
    }

    private func loadStoredIds() async {
        let stored = (try? await DatabaseService.shared.fetchUploadedSongs()) ?? []
        uploadedIds.formUnion(stored.map(\.id))
    }

    // MARK: - Refresh

    /// Fetches the uploads and stores them as library songs
    @discardableResult
    func refresh() async throws -> [UploadedSong] {
        if let refreshTask { return try await refreshTask.value }
        let task = Task<[UploadedSong], Error> {
            let uploads = try await tube.uploadedSongs()
            await synchronize(uploads)
            return uploads
        }
        refreshTask = task
        defer { refreshTask = nil }
        do {
            return try await task.value
        } catch {
            Log.uploadLibrary.error("Loading uploads failed: \(error.localizedDescription)")
            throw error
        }
    }

    /// Stores the listed uploads and takes the rest out of the library
    private func synchronize(_ listed: [UploadedSong]) async {
        deletedIds.formIntersection(listed.map(\.videoId))
        let current = listed.filter { !deletedIds.contains($0.videoId) }
        entityIds = Dictionary(current.compactMap { upload in upload.entityId.map { (upload.videoId, $0) } }) { first, _ in first }
        do {
            try await DatabaseService.shared.write { db in
                let now = Date()
                for upload in current {
                    let existing = try SongEntity.fetchOne(db, key: upload.videoId)
                    var entity = SongEntity.merging(
                        existing: existing,
                        id: upload.videoId,
                        title: upload.title,
                        artistName: upload.artists.first,
                        albumName: upload.album,
                        duration: upload.duration,
                        thumbnailUrl: upload.thumbnailUrl
                    )
                    entity.isUploaded = true
                    entity.inLibrary = existing?.inLibrary ?? now
                    try entity.save(db)
                }
                let ids = current.map(\.videoId)
                let keep = ids.isEmpty ? "" : "AND id NOT IN (\(DatabaseService.placeholders(count: ids.count)))"
                try db.execute(
                    sql: "UPDATE song SET in_library = NULL WHERE is_uploaded = 1 AND in_library IS NOT NULL \(keep)",
                    arguments: StatementArguments(ids)
                )
            }
        } catch {
            Log.uploadLibrary.error("Storing uploads failed: \(error.localizedDescription)")
        }
        uploadedIds = Set(current.map(\.videoId))
        revision &+= 1
    }

    // MARK: - Uploading

    /// Queues picked files; they go up one at a time, and picking again adds to the queue
    func upload(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        pendingUploads += urls.count
        let previous = uploadChain
        uploadChain = Task {
            await previous?.value
            for url in urls {
                await send(url)
                pendingUploads -= 1
            }
        }
    }

    private func send(_ url: URL) async {
        do {
            try await upload(url)
            show(String(localized: "Uploaded song to YouTube Music"))
            watchProcessing()
        } catch {
            Log.uploadLibrary.error("Uploading \(url.lastPathComponent) failed: \(error.localizedDescription)")
            show(Self.message(for: error))
        }
    }

    /// Shows a message for a few seconds, longer ones for longer
    private func show(_ text: String) {
        let shown = Notice(text: text)
        notice = shown
        Task {
            try? await Task.sleep(for: .seconds(text.count > 60 ? 5 : 2.5))
            if notice == shown { notice = nil }
        }
    }

    /// A failed upload in the app's language
    nonisolated static func message(for error: Error) -> String {
        guard let error = error as? MusicUploadError else { return String(localized: "Upload failed") }
        switch error {
        case .signInRequired: return String(localized: "Sign in to YouTube Music before uploading songs.")
        case .unsupportedFileType:
            return String(localized: """
                YouTube Music does not support this file format. Convert it to MP3, M4A, WMA, FLAC, or OGG \
                before uploading. Ogg Opus files (.opus) are also supported.
                """)
        case .emptyFile: return String(localized: "The selected file is empty or its size is unavailable.")
        case .fileTooLarge: return String(localized: "YouTube Music uploads must be smaller than 300 MB.")
        case .alreadyUploaded: return String(localized: "This song is already in your YouTube Music uploads.")
        case .httpError(let status): return String(format: String(localized: "Upload failed (%lld)."), status)
        case .fileUnreadable, .missingUploadURL, .invalidUploadURL: return String(localized: "Upload failed")
        }
    }

    private func upload(_ picked: URL) async throws {
        let scoped = picked.startAccessingSecurityScopedResource()
        defer { if scoped { picked.stopAccessingSecurityScopedResource() } }
        let byteCount = Int64((try? picked.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        try MusicUploads.validate(fileName: picked.lastPathComponent, byteCount: byteCount)
        // A coordinated copy brings down files that are still in iCloud
        let staged = try await Task.detached(priority: .userInitiated) { try Self.stagedCopy(of: picked) }.value
        defer { try? FileManager.default.removeItem(at: staged.deletingLastPathComponent()) }
        try await tube.uploadSong(fileURL: staged)
    }

    nonisolated private static func stagedCopy(of source: URL) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(source.lastPathComponent)
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: source, options: .withoutChanges, error: &coordinatorError) { readable in
            do {
                try FileManager.default.copyItem(at: readable, to: destination)
            } catch {
                copyError = error
            }
        }
        if let error = coordinatorError ?? copyError { throw error }
        return destination
    }

    /// YouTube Music lists a new upload only after processing it, so check often until every sent file shows up
    private func watchProcessing() {
        processingUploads += 1
        processingDeadline = Date().addingTimeInterval(Self.processingTimeout)
        guard processingPoll == nil else { return }
        processingPoll = Task {
            var known = uploadedIds
            while processingUploads > 0, Date() < processingDeadline {
                try? await Task.sleep(for: Self.processingInterval)
                guard let listed = try? await refresh() else { continue }
                let fresh = Set(listed.map(\.videoId)).subtracting(known).subtracting(deletedIds)
                guard !fresh.isEmpty else { continue }
                known.formUnion(fresh)
                processingUploads = max(0, processingUploads - fresh.count)
            }
            processingUploads = 0
            processingPoll = nil
        }
    }

    // MARK: - Deleting

    /// Deletes an upload from the account for good; false when that failed
    func delete(_ song: SongItem) async -> Bool {
        var entityId = entityIds[song.videoId]
        if entityId == nil {
            guard let listed = try? await refresh() else { return false }
            guard let upload = listed.first(where: { $0.videoId == song.videoId }) else {
                // Already gone from YouTube Music
                await forget(song.videoId)
                return true
            }
            entityId = upload.entityId
        }
        guard let entityId else { return false }
        do {
            try await tube.deleteUpload(entityId: entityId)
        } catch {
            Log.uploadLibrary.error("Deleting upload failed: \(error.localizedDescription)")
            return false
        }
        await forget(song.videoId)
        return true
    }

    private func forget(_ videoId: String) async {
        deletedIds.insert(videoId)
        entityIds.removeValue(forKey: videoId)
        uploadedIds.remove(videoId)
        do {
            try await DatabaseService.shared.write { db in
                try db.execute(sql: "UPDATE song SET in_library = NULL WHERE id = ?", arguments: [videoId])
            }
        } catch {
            Log.uploadLibrary.error("Removing deleted upload failed: \(error.localizedDescription)")
        }
        revision &+= 1
    }

    // MARK: - New uploads

    /// Flags uploads added since the last check, once per account each launch
    func checkForNewUploads(accountKey: String) async {
        let key = accountKey.trimmingCharacters(in: .whitespaces).lowercased()
        guard !key.isEmpty, checkedAccounts.insert(key).inserted else { return }
        guard let listed = try? await refresh() else { return }
        let currentIds = Array(Set(listed.map(\.videoId)))
        guard !currentIds.isEmpty else { return }
        var knownByAccount = (UserDefaults.standard.dictionary(forKey: Keys.knownIds) as? [String: [String]]) ?? [:]
        let knownIds = Set(knownByAccount[key] ?? [])
        if !knownIds.isEmpty, currentIds.contains(where: { !knownIds.contains($0) }) {
            hasNewUploads = true
            UserDefaults.standard.set(true, forKey: Keys.hasNewUploads)
        }
        knownByAccount[key] = currentIds
        UserDefaults.standard.set(knownByAccount, forKey: Keys.knownIds)
    }

    func markSeen() {
        hasNewUploads = false
        UserDefaults.standard.set(false, forKey: Keys.hasNewUploads)
    }
}
