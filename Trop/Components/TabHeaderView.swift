//
//  TabHeaderView.swift
//  Trop
//
//  Created by 686udjie on 18/08/2026.
//

import SwiftUI

/// Trailing toolbar items shared by the large-title Home, Library and Explore tabs
/// History and notifications share one glass capsule; the account avatar stands alone
struct TabRootToolbar: ToolbarContent {
    var accountIsLoggedIn: Bool = false
    var accountImageUrl: String?
    var onHistory: () -> Void
    var onNotifications: () -> Void
    var onAccount: () -> Void
    /// Needed with a minimized toolbar search: once it expands, iOS draws an item without shared glass as a grey square
    var avatarHasGlass = false

    var body: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button(action: onHistory) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .accessibilityLabel("History")

            NotificationBellButton(action: onNotifications)
        }

        ToolbarSpacer(.fixed, placement: .topBarTrailing)

        ToolbarItem(placement: .topBarTrailing) {
            AccountButtonView(
                isLoggedIn: accountIsLoggedIn,
                accountImageUrl: accountImageUrl,
                size: 36,
                onTap: onAccount
            )
            .accessibilityLabel("Account")
        }
        .sharedBackgroundVisibility(avatarHasGlass ? .automatic : .hidden)
    }
}

/// Bell that opens the notification inbox, with the unread count on it
struct NotificationBellButton: View {
    @Environment(\.settingsStore) private var settings
    private let inbox = NotificationInbox.shared
    let action: () -> Void

    private var badgeText: String {
        inbox.unreadCount > 99 ? "99+" : "\(inbox.unreadCount)"
    }

    var body: some View {
        Button(action: action) {
            Image(systemName: inbox.unreadCount > 0 ? "bell.fill" : "bell")
                .symbolEffect(.wiggle, value: inbox.unreadCount)
                .overlay(alignment: .topTrailing) {
                    if inbox.unreadCount > 0 {
                        Text(badgeText)
                            .font(.caption2.weight(.bold))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                            .padding(.horizontal, 4)
                            .frame(minWidth: 17, minHeight: 17)
                            .background(Capsule().fill(settings.accentColor))
                            .offset(x: 11, y: -9)
                    }
                }
        }
        .accessibilityLabel("Notifications")
        .accessibilityValue(inbox.unreadCount > 0 ? Text("\(inbox.unreadCount) unread") : Text(""))
    }
}
