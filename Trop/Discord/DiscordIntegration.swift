//
//  DiscordIntegration.swift
//  Trop
//
//  Created by 686udjie on 31/08/2026.
//

import UIKit

/// Follows what's playing and passes it on to Discord
@MainActor
final class DiscordIntegration {
    private var pausedAt: Date?
    private var backgroundTask = UIBackgroundTaskIdentifier.invalid

    func start() {
        Task {
            while true {
                await sync()
                try? await Task.sleep(for: .seconds(1))
            }
        }
        // iOS may suspend the app before the next check
        Task {
            for await _ in NotificationCenter.default.notifications(named: UIApplication.didEnterBackgroundNotification) {
                await sync()
            }
        }
    }

    private func sync() async {
        let manager = DiscordRpcManager.shared
        let settings = DiscordSettings()
        guard settings.isEnabled, manager.isLoggedIn else { return await manager.disconnect() }
        let now = NowPlaying.shared
        guard now.isPlaying, let song = now.queueSongs.first(where: { $0.videoId == now.videoId }) else {
            return await stopShowing()
        }
        pausedAt = nil
        endBackgroundTask()
        await manager.connect()
        await manager.show(DiscordPresence.Activity(
            song: song,
            position: max(0, now.currentTime),
            duration: now.duration > 0 ? now.duration : TimeInterval(song.duration),
            settings: settings
        ), status: settings.pickedStatus)
    }

    private func stopShowing() async {
        if pausedAt == nil {
            pausedAt = .now
            // iOS suspends a paused app before the song could be cleared
            backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackgroundTask() }
        }
        // Playback also stops for a moment while a stream is fetched again
        guard let pausedAt, pausedAt < .now - 1.5 else { return }
        if UIApplication.shared.applicationState == .background {
            await DiscordRpcManager.shared.disconnect()
        } else {
            await DiscordRpcManager.shared.hide()
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
