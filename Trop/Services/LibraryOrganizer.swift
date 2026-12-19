//
//  LibraryOrganizer.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Foundation
import GRDB
import UIKit

/// Library organisation kept on this device (folders, hidden playlists, custom covers); own playlists' covers also go to YouTube Music
struct LibraryOrganization: Sendable {
    var folders: [PlaylistFolderEntity] = []
    /// Keyed by `LibraryOrganizer.key(for:)`
    var meta: [String: PlaylistLocalMetaEntity] = [:]

    func meta(for playlistId: String) -> PlaylistLocalMetaEntity? {
        meta[LibraryOrganizer.key(for: playlistId)]
    }

    func folderId(for playlistId: String) -> String? {
        meta(for: playlistId)?.folderId
    }

    func isHidden(_ playlistId: String) -> Bool {
        meta(for: playlistId)?.isHidden ?? false
    }

    /// Stored keys of the playlists filed in `folderId`
    func playlistKeys(inFolder folderId: String) -> Set<String> {
        Set(meta.values.filter { $0.folderId == folderId }.map(\.playlistId))
    }

    /// File URL string of the custom cover, ready for `AsyncImageView`
    func coverURLString(for playlistId: String) -> String? {
        meta(for: playlistId)?.coverPath.flatMap { LibraryOrganizer.coverURL(fileName: $0)?.absoluteString }
    }
}

enum LibraryOrganizer {
    enum OrganizerError: LocalizedError {
        case unreadableImage
        case coverNotSynced
        case coverOnlyOnYouTubeMusic

        var errorDescription: String? {
            switch self {
            case .unreadableImage: String(localized: "The selected image could not be read.")
            case .coverNotSynced: String(localized: "Couldn't change the cover on YouTube Music.")
            case .coverOnlyOnYouTubeMusic:
                String(localized: "The cover changed on YouTube Music, but couldn't be saved on this device. Try again.")
            }
        }
    }

    /// The bare playlist id settings are keyed by; library rows store remote playlists as "VL…" browse ids
    static func key(for playlistId: String) -> String {
        playlistId.hasPrefix("VL") ? String(playlistId.dropFirst(2)) : playlistId
    }

    /// Runs an edit started from a menu or prompt, logging any failure
    static func perform(_ edit: @escaping @Sendable () async throws -> Void) {
        Task {
            do {
                try await edit()
            } catch {
                Log.libraryOrganizer.error("Library edit failed: \(error)")
            }
        }
    }

    // MARK: - Reading

    static func load() async -> LibraryOrganization {
        do {
            return try await DatabaseService.shared.read { db in
                let folders = try PlaylistFolderEntity
                    .order(Column("name").collating(.localizedCaseInsensitiveCompare).asc)
                    .fetchAll(db)
                let meta = try PlaylistLocalMetaEntity.fetchAll(db)
                return LibraryOrganization(
                    folders: folders,
                    meta: Dictionary(uniqueKeysWithValues: meta.map { ($0.playlistId, $0) })
                )
            }
        } catch {
            Log.libraryOrganizer.error("Loading library organisation failed: \(error)")
            return LibraryOrganization()
        }
    }

    static func meta(for playlistId: String) async -> PlaylistLocalMetaEntity? {
        do {
            return try await DatabaseService.shared.fetchOne(PlaylistLocalMetaEntity.self, key: key(for: playlistId))
        } catch {
            Log.libraryOrganizer.error("Reading playlist settings failed: \(error)")
            return nil
        }
    }

    // MARK: - Folders

    @discardableResult
    static func createFolder(name: String) async throws -> PlaylistFolderEntity {
        let folder = PlaylistFolderEntity(
            id: UUID().uuidString,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: Date()
        )
        try await DatabaseService.shared.insert(folder)
        await announce()
        return folder
    }

    static func renameFolder(id: String, to name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try await DatabaseService.shared.write { db in
            try db.execute(sql: "UPDATE playlist_folder SET name = ? WHERE id = ?", arguments: [trimmed, id])
        }
        await announce()
    }

    /// Deletes the folder; its playlists go back to the top level
    static func deleteFolder(id: String) async throws {
        try await DatabaseService.shared.write { db in
            // Rows that only filed a playlist here would be left empty
            try db.execute(
                sql: "DELETE FROM playlist_local_meta WHERE folder_id = ? AND is_hidden = 0 AND cover_path IS NULL",
                arguments: [id]
            )
            try db.execute(sql: "UPDATE playlist_local_meta SET folder_id = NULL WHERE folder_id = ?", arguments: [id])
            _ = try PlaylistFolderEntity.deleteOne(db, key: id)
        }
        await announce()
    }

    static func move(playlistId: String, toFolder folderId: String?) async throws {
        try await updateMeta(playlistId: playlistId) { $0.folderId = folderId }
    }

    static func setHidden(_ hidden: Bool, playlistId: String) async throws {
        try await updateMeta(playlistId: playlistId) { $0.isHidden = hidden }
    }

    // MARK: - Covers

    /// Saves a downscaled JPEG of the picked image as the cover, under a new file name so caches never serve the old one
    static func setCover(imageData: Data, playlistId: String) async throws {
        // Decoding a full-size photo is slow; keep it off the caller's actor
        let jpeg = try await Task.detached(priority: .userInitiated) {
            try LibraryOrganizer.coverJPEG(from: imageData)
        }.value
        // YouTube Music first, so a refused image changes nothing here
        let synced = await syncsCover(playlistId: playlistId)
        if synced {
            try await syncCover { try await $0.setPlaylistCover(playlistId: key(for: playlistId), imageData: jpeg) }
        }
        try await saveOnDevice(afterSync: synced) {
            let fileName = "\(UUID().uuidString).jpg"
            try FileManager.default.createDirectory(at: coversDirectory, withIntermediateDirectories: true)
            try jpeg.write(to: coversDirectory.appending(path: fileName), options: .atomic)
            let previous = await meta(for: playlistId)?.coverPath
            do {
                try await updateMeta(playlistId: playlistId) { $0.coverPath = fileName }
            } catch {
                removeCoverFile(named: fileName)
                throw error
            }
            if let previous { removeCoverFile(named: previous) }
        }
    }

    /// Back to the playlist's own artwork; on YouTube Music too for the account's own playlists
    static func removeCover(playlistId: String) async throws {
        let synced = await syncsCover(playlistId: playlistId)
        if synced {
            try await syncCover { try await $0.removePlaylistCover(playlistId: key(for: playlistId)) }
            // The stored artwork may be the cover just removed, so read what YouTube Music shows now
            await refreshPlaylistArtwork(playlistId: playlistId)
        }
        try await saveOnDevice(afterSync: synced) {
            let previous = await meta(for: playlistId)?.coverPath
            try await updateMeta(playlistId: playlistId) { $0.coverPath = nil }
            if let previous { removeCoverFile(named: previous) }
        }
    }

    private static func saveOnDevice(afterSync synced: Bool, _ save: () async throws -> Void) async throws {
        do {
            try await save()
        } catch {
            guard synced else { throw error }
            Log.libraryOrganizer.error("Saving the cover on this device failed after YouTube Music took it: \(error)")
            throw OrganizerError.coverOnlyOnYouTubeMusic
        }
    }

    /// Drops a deleted playlist's folder, hidden flag and custom cover
    static func forget(playlistId: String) async throws {
        let previous = await meta(for: playlistId)?.coverPath
        let storedKey = key(for: playlistId)
        try await DatabaseService.shared.write { db in
            _ = try PlaylistLocalMetaEntity.deleteOne(db, key: storedKey)
        }
        if let previous { removeCoverFile(named: previous) }
        await announce()
    }

    /// Whether the cover also changes on YouTube Music: signed in, and the playlist is the account's own
    static func syncsCover(playlistId: String) async -> Bool {
        guard await InnerTubeClient.tropShared.canManageUploads else { return false }
        let remote = await storedPlaylists(playlistId).filter { $0.browseId != nil }
        guard !remote.isEmpty else { return false }
        if remote.contains(where: \.isEditable) { return true }
        return await resolveOwnership(playlistId: playlistId)
    }

    /// The playlist's own artwork as last stored, shown when it has no custom cover
    static func playlistArtworkURL(playlistId: String) async -> String? {
        await storedPlaylists(playlistId).lazy.compactMap(\.thumbnailUrl).first
    }

    /// Library rows keep the `VL` browse id, other callers the bare one
    private static func storedIds(_ playlistId: String) -> [String] {
        ["VL" + key(for: playlistId), key(for: playlistId)]
    }

    private static func storedPlaylists(_ playlistId: String) async -> [PlaylistEntity] {
        let ids = storedIds(playlistId)
        let rows = (try? await DatabaseService.shared.read { db in try PlaylistEntity.fetchAll(db, keys: ids) }) ?? []
        return rows.sorted { $0.isEditable && !$1.isEditable }
    }

    private static func resolveOwnership(playlistId: String) async -> Bool {
        let page: PlaylistDetailInfo
        do {
            page = try await playlistPage(playlistId)
        } catch {
            Log.libraryOrganizer.error("Reading whether the playlist is the account's own failed: \(error)")
            return false
        }
        guard page.isEditable else { return false }
        await updateStoredPlaylists(playlistId) { $0.isEditable = true }
        return true
    }

    /// Stores the artwork YouTube Music shows for the playlist now; keeps the old one if the page can't be read
    private static func refreshPlaylistArtwork(playlistId: String) async {
        do {
            guard let artwork = try await playlistPage(playlistId).thumbnailUrl else { return }
            await updateStoredPlaylists(playlistId) { $0.thumbnailUrl = artwork }
        } catch {
            Log.libraryOrganizer.error("Reading the playlist's YouTube Music artwork failed: \(error)")
        }
    }

    private static func playlistPage(_ playlistId: String) async throws -> PlaylistDetailInfo {
        let bareId = key(for: playlistId)
        let page = try await InnerTubeClient.tropShared.browse(browseId: "VL" + bareId)
        return PlaylistDetailInfo(YouTubeMusicPlaylistParser.page(firstPage: page, rows: []), playlistId: bareId)
    }

    private static func updateStoredPlaylists(
        _ playlistId: String,
        _ change: @escaping @Sendable (inout PlaylistEntity) -> Void
    ) async {
        let ids = storedIds(playlistId)
        do {
            try await DatabaseService.shared.write { db in
                for var playlist in try PlaylistEntity.fetchAll(db, keys: ids) {
                    change(&playlist)
                    try playlist.update(db)
                }
            }
        } catch {
            Log.libraryOrganizer.error("Updating the stored playlist failed: \(error)")
        }
    }

    static func coverURL(fileName: String) -> URL? {
        let url = coversDirectory.appending(path: fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: - Private

    private static let coversDirectory = URL.applicationSupportDirectory
        .appending(path: "PlaylistCovers", directoryHint: .isDirectory)

    /// Applies `change` to the playlist's row, deleting the row once nothing is set
    private static func updateMeta(
        playlistId: String,
        _ change: @escaping @Sendable (inout PlaylistLocalMetaEntity) -> Void
    ) async throws {
        let storedKey = key(for: playlistId)
        try await DatabaseService.shared.write { db in
            var meta = try PlaylistLocalMetaEntity.fetchOne(db, key: storedKey)
                ?? PlaylistLocalMetaEntity(playlistId: storedKey)
            change(&meta)
            if meta.isEmpty {
                _ = try PlaylistLocalMetaEntity.deleteOne(db, key: storedKey)
            } else {
                try meta.save(db)
            }
        }
        await announce()
    }

    private static func syncCover(_ change: (InnerTubeClient) async throws -> Void) async throws {
        do {
            try await change(InnerTubeClient.tropShared)
        } catch {
            Log.libraryOrganizer.error("Changing the cover on YouTube Music failed: \(error)")
            throw OrganizerError.coverNotSynced
        }
    }

    private static func removeCoverFile(named name: String) {
        guard let url = coverURL(fileName: name) else { return }
        do {
            try FileManager.default.removeItem(at: url)
        } catch {
            Log.libraryOrganizer.error("Removing old cover failed: \(error)")
        }
    }

    /// A JPEG of the image, at most 1200 pixels on its long side
    private static func coverJPEG(from data: Data) throws -> Data {
        guard let image = UIImage(data: data) else { throw OrganizerError.unreadableImage }
        let pixelSize = CGSize(width: image.size.width * image.scale, height: image.size.height * image.scale)
        let scale = min(1, 1200 / max(pixelSize.width, pixelSize.height))
        var output = image
        if scale < 1 {
            let target = CGSize(width: pixelSize.width * scale, height: pixelSize.height * scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            output = UIGraphicsImageRenderer(size: target, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: target))
            }
        }
        guard let jpeg = output.jpegData(compressionQuality: 0.85) else { throw OrganizerError.unreadableImage }
        return jpeg
    }

    @MainActor
    private static func announce() {
        NotificationCenter.default.post(name: .libraryOrganizationDidChange, object: nil)
    }
}
