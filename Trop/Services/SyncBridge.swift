//
//  SyncBridge.swift
//  Trop
//
//  Created by 686udjie on 09/10/2026.
//

enum SyncBridge {
    static let store = TropLibraryStore()
    static let librarySync = LibrarySyncService(client: InnerTubeClient.tropShared, store: store)
    static let playlistDetail = PlaylistDetailService(client: InnerTubeClient.tropShared, store: store)
    static let mutations = MutationService(client: InnerTubeClient.tropShared, store: store)
    static let incremental = IncrementalSyncService(client: InnerTubeClient.tropShared, librarySync: librarySync)

    static var options: LibrarySyncOptions {
        let settings = SettingsStore.shared
        return LibrarySyncOptions(
            syncArtists: settings.syncArtists,
            syncPlaylists: settings.syncPlaylists,
            syncAlbums: settings.syncAlbums,
            syncPodcasts: settings.syncPodcasts,
            syncSongs: settings.syncSongs
        )
    }

    private enum SyncKind { case stale, forced }

    /// Syncs running, one per kind, so overlapping callers (Home and Library
    /// appearing together, a tab switch mid-sync) wait instead of starting a
    /// second full sync. A forced (pull-to-refresh) sync may run alongside a
    /// stale one; each clears only its own entry when it finishes.
    @MainActor private static var running: [SyncKind: Task<Void, Never>] = [:]

    @MainActor static func checkAndSyncIfStale() async {
        let current = Array(running.values)
        if !current.isEmpty {
            for task in current { await task.value }
            return
        }
        let options = options
        await run(.stale) {
            await incremental.checkAndSyncIfStale(options: options) {
                await LikeStore.shared.refresh()
            }
        }
    }

    @MainActor static func forceFullSync() async {
        if let forced = running[.forced] {
            await forced.value
            return
        }
        let options = options
        await run(.forced) {
            await incremental.forceFullSync(options: options) {
                await LikeStore.shared.refresh()
            }
        }
    }

    @MainActor private static func run(_ kind: SyncKind, _ work: @escaping @Sendable () async -> Void) async {
        let task = Task { await work() }
        running[kind] = task
        await task.value
        if running[kind] == task { running[kind] = nil }
    }
}
