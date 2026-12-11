//
//  TabHeaderView.swift
//  Trop
//
//  Created by 686udjie on 18/08/2026.
//

import SwiftUI

/// Trailing toolbar items shared by the large-title Home, Library and Explore tabs
/// History sits in its own glass capsule; the account avatar stands alone
struct TabRootToolbar: ToolbarContent {
    var accountIsLoggedIn: Bool = false
    var accountImageUrl: String?
    var onHistory: () -> Void
    var onAccount: () -> Void
    /// Needed with a minimized toolbar search: once it expands, iOS draws an item without shared glass as a grey square
    var avatarHasGlass = false

    var body: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Button(action: onHistory) {
                Image(systemName: "clock.arrow.circlepath")
            }
            .accessibilityLabel("History")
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
