//
//  NotificationsView.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI

/// Inbox of new episodes and followed artists' releases, newest first; opening it clears the badge and rechecks if stale
struct NotificationsView: View {
    private let inbox = NotificationInbox.shared

    /// Ids unread when the screen opened; they keep their dot while it stays open, though opening marks them read
    @State private var unreadOnOpen: Set<String> = []

    var body: some View {
        List {
            ForEach(inbox.items) { item in
                Button {
                    AppRouter.shared.open(item.route)
                } label: {
                    NotificationRowView(item: item, isUnread: unreadOnOpen.contains(item.id))
                }
                .buttonStyle(.plain)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        Task { await inbox.remove(item.id) }
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.plain)
        .overlay {
            if inbox.items.isEmpty {
                ContentUnavailableView(
                    "No Notifications",
                    systemImage: "bell",
                    description: Text("New podcast episodes and releases from artists you follow show up here.")
                )
            }
        }
        .miniPlayerTracksScroll()
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            UpdateCheckService.shared.checkIfStale()
            markSeen(inbox.items)
        }
        // Entries arriving while the screen is open count as seen too
        .onChange(of: inbox.items) { _, items in
            markSeen(items)
        }
    }

    /// Marks `items` read but keeps their dot while the screen stays open
    private func markSeen(_ items: [NotificationItemEntity]) {
        let unread = items.filter { !$0.isRead }.map(\.id)
        guard !unread.isEmpty else { return }
        unreadOnOpen.formUnion(unread)
        Task { await inbox.markAllRead() }
    }
}

/// One inbox entry: artwork, what it is, the title and when it arrived
private struct NotificationRowView: View {
    @Environment(\.settingsStore) private var settings
    let item: NotificationItemEntity
    let isUnread: Bool

    private var kindLabel: LocalizedStringKey {
        switch item.kind {
        case .episode: "New episode"
        case .album: "New album"
        case .single: "New single"
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: DesignTokens.rowSpacing) {
            Circle()
                .fill(isUnread ? settings.accentColor : Color.clear)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            AsyncImageView(url: item.thumbnailUrl)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: DesignTokens.cardRadius, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(kindLabel)
                    Text(verbatim: "·")
                    Text(item.title)
                        .lineLimit(1)
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                Text(item.body)
                    .font(.subheadline.weight(isUnread ? .semibold : .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Text(item.createdAt, format: .relative(presentation: .named))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, DesignTokens.screenHPadding)
        .padding(.vertical, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isUnread ? Text("Unread") : Text(""))
    }
}
