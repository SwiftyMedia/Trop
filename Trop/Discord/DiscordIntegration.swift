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
    private var stoppedAt: Date?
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
        // Logging out already disconnected
        guard manager.isLoggedIn else { return endBackgroundTask() }
        let settings = DiscordSettings()
        guard settings.isEnabled else {
            await manager.leave()
            return endBackgroundTask()
        }
        let now = NowPlaying.shared
        let isCasting = CastController.shared.isCasting
        // iOS suspends Trop while a TV or speaker plays on
        guard now.isPlaying, !(isCasting && isInBackground),
              let song = now.queueSongs.first(where: { $0.videoId == now.videoId }) else { return await stopShowing() }
        stoppedAt = nil
        endBackgroundTask()
        // Connecting can take a while, so the next check looks again at what's playing
        guard manager.isOnline else { return await manager.connect() }
        // Cast devices always play at normal speed
        let speed = isCasting ? 1 : PlayerController.shared.playbackSpeed
        await manager.show(DiscordPresence.Activity(
            song: song,
            position: max(0, now.currentTime) / speed,
            duration: (now.duration > 0 ? now.duration : TimeInterval(song.duration)) / speed,
            settings: settings
        ), status: settings.pickedStatus)
    }

    private var isInBackground: Bool { UIApplication.shared.applicationState == .background }

    private func stopShowing() async {
        let manager = DiscordRpcManager.shared
        // iOS suspends a paused app before Discord could be told
        if stoppedAt == nil || isInBackground, manager.isOnline, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask { [weak self] in self?.endBackgroundTask() }
        }
        let stoppedAt = stoppedAt ?? .now
        self.stoppedAt = stoppedAt
        // Playback also stops for a moment while a stream is fetched again
        guard stoppedAt < .now - 1.5 else { return }
        if isInBackground {
            await manager.disconnect()
        } else if stoppedAt < .now - 60 {
            // The account looks online for as long as Trop is connected
            await manager.leave()
        } else {
            await manager.hide()
        }
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
