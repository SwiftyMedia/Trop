//
//  TropApp.swift
//  Trop
//
//  Created by 686udjie on 28/06/2026.
//

import Nuke
import SwiftUI

@main
struct TropApp: App {
    @State private var settings = SettingsStore.shared

    init() {
        configureNuke()
        ensureDirectories()
        Log.wireSwiftyTube()
        // Keep looked-up song lengths across launches
        if let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            DurationCache.persist(to: caches.appendingPathComponent("SwiftyTube/durations.json"))
        }
        PlayerController.registerRemoteControlSupport()
        observePlaybackSettings()
        Task { await InnerTubeClient.tropShared.syncTropLocale() }
        Task { @MainActor in DiscordIntegration.shared.start() }
        Task(priority: .utility) { await LyricsService.shared.pruneStored() }
        Task { @MainActor in await BlockList.shared.load() }
        // Not in a Task: refresh handler and notification delegate must be set before launch ends, or iOS drops what launched Trop
        UpdateCheckService.registerBackgroundTask()
        NotificationInbox.shared.start()
        UpdateCheckService.shared.start()
        // Warm up the PoToken WebView early so the first song doesn't wait on it
        Task(priority: .utility) {
            try? await Task.sleep(for: .seconds(1))
            PoTokenGenerator.shared.prewarm()
        }
    }

    /// Re-applies mpv playback settings whenever the user changes the
    /// equalizer or the audio filters from any screen.
    private func observePlaybackSettings() {
        Self.registerPlaybackSettingsObserver()
    }

    @MainActor
    private static func registerPlaybackSettingsObserver() {
        withObservationTracking {
            let settings = SettingsStore.shared
            _ = settings.equalizerEnabled
            _ = settings.equalizerGains
            _ = settings.audioNormalization
            _ = settings.gaplessPlayback
            _ = settings.crossfadeSeconds
        } onChange: {
            Task { @MainActor in
                PlayerController.shared.applyPlaybackSettings()
                registerPlaybackSettingsObserver()
            }
        }
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(settings.preferredColorScheme)
                .tint(settings.accentColor)
                .environment(settings)
                .environment(\.downloadManager, DownloadManager.shared)
        }
    }

    private func configureNuke() {
        let dataCache = try? DataCache(name: "com.trop.nuke")
        dataCache?.sizeLimit = 2 * 1024 * 1024 * 1024

        var config = ImagePipeline.Configuration()
        config.dataCache = dataCache
        config.imageCache = ImageCache(costLimit: 100 * 1024 * 1024)

        ImagePipeline.shared = ImagePipeline(configuration: config)
    }

    private func ensureDirectories() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Downloads"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: docs.appendingPathComponent("Player"), withIntermediateDirectories: true)
    }
}
