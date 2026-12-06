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

    /// The sync currently running, so overlapping callers (Home and Library
    /// appearing together, a tab switch mid-sync) wait for it instead of
    /// starting a second full sync. `forced` marks a pull-to-refresh sync.
    @MainActor private static var inFlight: (task: Task<Void, Never>, forced: Bool)?

    @MainActor static func checkAndSyncIfStale() async {
        if let inFlight {
            await inFlight.task.value
            return
        }
        let options = options
        await run(forced: false) {
            await incremental.checkAndSyncIfStale(options: options) {
                await LikeStore.shared.refresh()
            }
        }
    }

    @MainActor static func forceFullSync() async {
        if let inFlight, inFlight.forced {
            await inFlight.task.value
            return
        }
        let options = options
        await run(forced: true) {
            await incremental.forceFullSync(options: options) {
                await LikeStore.shared.refresh()
            }
        }
    }

    @MainActor private static func run(forced: Bool, _ work: @escaping @Sendable () async -> Void) async {
        let task = Task { await work() }
        inFlight = (task, forced)
        await task.value
        if inFlight?.task == task { inFlight = nil }
    }
}
