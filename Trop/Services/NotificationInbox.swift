//
//  NotificationInbox.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import Foundation
import GRDB
import SwiftyTube
import UIKit
import UserNotifications

/// Inbox behind the tab-header bell for new episodes and releases, also posted as system notifications when enabled
@MainActor
@Observable
final class NotificationInbox {
    static let shared = NotificationInbox()

    private(set) var items: [NotificationItemEntity] = []

    var unreadCount: Int {
        items.reduce(0) { $0 + ($1.isRead ? 0 : 1) }
    }

    /// Older entries beyond this many are dropped
    private nonisolated static let keepCount = 200

    private let tapHandler = NotificationTapHandler()
    /// Ids a `record` call is still saving; parallel artist checks can list the same release
    @ObservationIgnored private var savingIds: Set<String> = []

    private init() {}

    /// Call before launch finishes; a launching tap only reaches a delegate that's already set
    func start() {
        UNUserNotificationCenter.current().delegate = tapHandler
        Task {
            await askForPermissionIfNeeded()
            await load()
        }
    }

    /// New episodes and releases notify by default, so ask once at launch instead of waiting for a setting change
    private func askForPermissionIfNeeded() async {
        let settings = SettingsStore.shared
        guard settings.newEpisodeNotifications || settings.newReleaseNotifications else { return }
        guard await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .notDetermined else { return }
        let granted = await requestAuthorization()
        Log.notifications.info("Notification permission \(granted ? "allowed" : "declined")")
    }

    func load() async {
        do {
            items = try await DatabaseService.shared.read { db in
                try NotificationItemEntity
                    .order(Column("created_at").desc)
                    .limit(Self.keepCount)
                    .fetchAll(db)
            }
        } catch {
            Log.notifications.error("Loading notifications failed: \(error)")
        }
    }

    // MARK: - Changes

    /// Adds entries to the inbox and returns the ones it didn't list yet
    func record(_ entries: [NotificationItemEntity]) async -> [NotificationItemEntity] {
        let candidates = entries.filter { !savingIds.contains($0.id) }
        guard !candidates.isEmpty else { return [] }
        let ids = candidates.map(\.id)
        savingIds.formUnion(ids)
        defer { savingIds.subtract(ids) }

        let added: [NotificationItemEntity]
        do {
            added = try await DatabaseService.shared.read { db in
                let known = try NotificationItemEntity
                    .filter(keys: ids)
                    .select(Column("id"), as: String.self)
                    .fetchSet(db)
                return candidates.filter { !known.contains($0.id) }
            }
            guard !added.isEmpty else { return [] }
            try await DatabaseService.shared.write { db in
                for entry in added {
                    try entry.insert(db, onConflict: .ignore)
                }
                try db.execute(
                    sql: """
                    DELETE FROM notification_item WHERE id NOT IN (
                        SELECT id FROM notification_item ORDER BY created_at DESC LIMIT ?
                    )
                    """,
                    arguments: [Self.keepCount]
                )
            }
        } catch {
            Log.notifications.error("Saving \(entries.count) notification(s) failed: \(error)")
            return []
        }
        await load()
        return added
    }

    func markAllRead() async {
        guard unreadCount > 0 else { return }
        await update(sql: "UPDATE notification_item SET is_read = 1 WHERE is_read = 0", arguments: [])
    }

    func markRead(_ ids: [String]) async {
        // Skips only ids known to be read; a launch tap can name entries not loaded yet
        let unread = ids.filter { id in !items.contains { $0.id == id && $0.isRead } }
        guard !unread.isEmpty else { return }
        let placeholders = DatabaseService.placeholders(count: unread.count)
        await update(
            sql: "UPDATE notification_item SET is_read = 1 WHERE id IN (\(placeholders))",
            arguments: StatementArguments(unread)
        )
    }

    func remove(_ id: String) async {
        await update(sql: "DELETE FROM notification_item WHERE id = ?", arguments: [id])
    }

    private func update(sql: String, arguments: StatementArguments) async {
        do {
            try await DatabaseService.shared.write { db in
                try db.execute(sql: sql, arguments: arguments)
            }
        } catch {
            Log.notifications.error("Updating notifications failed: \(error)")
        }
        await load()
    }

    // MARK: - System notifications

    /// Asks for permission to notify; false when the user said no
    func requestAuthorization() async -> Bool {
        do {
            return try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch {
            Log.notifications.error("Notification permission request failed: \(error)")
            return false
        }
    }

    /// Posts one notification for `entries` of one podcast or artist
    func deliver(title: String, body: String, threadId: String, entries: [NotificationItemEntity]) async {
        guard let first = entries.first else { return }
        let center = UNUserNotificationCenter.current()
        // Checked first so no artwork is downloaded for a notification iOS won't show
        let status = await center.notificationSettings().authorizationStatus
        guard [.authorized, .provisional, .ephemeral].contains(status) else { return }

        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.threadIdentifier = threadId
        content.userInfo = NotificationTapHandler.userInfo(route: first, entryIds: entries.map(\.id))
        if let cover = await Self.artworkData(first.thumbnailUrl), let attachment = Self.attachment(cover) {
            content.attachments = [attachment]
        }
        let request = UNNotificationRequest(identifier: "trop.\(first.id)", content: content, trigger: nil)
        do {
            try await center.add(request)
        } catch {
            Log.notifications.error("Posting \(request.identifier) failed: \(error)")
        }
    }

    /// JPEG data for an artwork URL at the header size; nil when it can't load
    private static func artworkData(_ urlString: String?) async -> Data? {
        guard let sized = SwiftyTube.ArtworkURLs.artwork(urlString, at: SwiftyTube.ArtworkURLs.headerPx),
              let url = URL(string: sized) else { return nil }
        do {
            return try await ArtworkLoader.image(for: url).jpegData(compressionQuality: 0.85)
        } catch {
            Log.notifications.error("Loading notification artwork from \(url) failed: \(error)")
            return nil
        }
    }

    /// Cover attachment: a thumbnail on the banner, full size when expanded
    private static func attachment(_ jpeg: Data) -> UNNotificationAttachment? {
        // The system moves the file into its own store when the request is added
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("notification-art-\(UUID().uuidString).jpg")
        do {
            try jpeg.write(to: file)
            return try UNNotificationAttachment(identifier: "artwork", url: file)
        } catch {
            Log.notifications.error("Attaching notification artwork failed: \(error)")
            return nil
        }
    }
}

// MARK: - Tapping a notification

/// Shows alerts while Trop is open and opens the page a tapped alert is about
final class NotificationTapHandler: NSObject, UNUserNotificationCenterDelegate {
    private static let kindKey = "kind"
    private static let targetIdKey = "targetId"
    private static let entryIdsKey = "entryIds"

    static func userInfo(route entry: NotificationItemEntity, entryIds: [String]) -> [String: Any] {
        [kindKey: entry.kind.rawValue, targetIdKey: entry.targetId, entryIdsKey: entryIds]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        let info = response.notification.request.content.userInfo
        guard let kind = (info[Self.kindKey] as? String).flatMap(NotificationKind.init(rawValue:)),
              let targetId = info[Self.targetIdKey] as? String else {
            Log.notifications.warning("Tapped \(response.notification.request.identifier), which names nothing to open")
            return
        }
        let entryIds = info[Self.entryIdsKey] as? [String] ?? []
        await MainActor.run {
            AppRouter.shared.open(kind.route(to: targetId))
        }
        await NotificationInbox.shared.markRead(entryIds)
    }
}
