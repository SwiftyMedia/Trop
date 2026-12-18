//
//  ThemedViews.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import SwiftUI

extension View {
    /// Paints the artwork theme behind a screen; leaves the system background while the theme is off
    func themedBackground(grouped: Bool = false) -> some View {
        modifier(ThemedBackgroundModifier(grouped: grouped))
    }
}

/// Modifiers take optional values so turning the theme on or off never rebuilds the screen
private struct ThemedBackgroundModifier: ViewModifier {
    @Environment(\.settingsStore) private var settings
    let grouped: Bool

    func body(content: Content) -> some View {
        let palette = settings.palette
        content
            .scrollContentBackground(palette == nil ? .automatic : .hidden)
            .background {
                if let palette {
                    (grouped ? palette.groupedBackground : palette.background)
                        .ignoresSafeArea()
                }
            }
    }
}

extension Color {
    /// The artwork theme's color for a role, or the given system color while the theme is off; read it in `body` so views follow changes
    static func themed(_ role: KeyPath<ThemePalette, Color>, else fallback: Color) -> Color {
        SettingsStore.shared.palette?[keyPath: role] ?? fallback
    }
}

/// A grouped List whose background and rows follow the artwork theme
struct ThemedList<Content: View>: View {
    @Environment(\.settingsStore) private var settings
    @ViewBuilder let content: Content

    var body: some View {
        List {
            content
                .listRowBackground(settings.palette?.groupedRow)
        }
        .themedBackground(grouped: true)
    }
}
