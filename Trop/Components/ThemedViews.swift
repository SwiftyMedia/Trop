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

    /// Gives a sheet the artwork theme's background in place of the system glass
    func themedSheet() -> some View {
        modifier(ThemedSheetModifier())
    }
}

/// Modifiers take optional values so turning the theme on or off never rebuilds the screen
private struct ThemedBackgroundModifier: ViewModifier {
    @Environment(\.settingsStore) private var settings
    let grouped: Bool

    func body(content: Content) -> some View {
        let palette = settings.palette
        content
            // A small view such as a loading spinner would otherwise paint only a strip
            .frame(maxWidth: .infinity, maxHeight: .infinity)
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

/// Applied only while themed, as any presentation background replaces the glass
private struct ThemedSheetModifier: ViewModifier {
    @Environment(\.settingsStore) private var settings

    func body(content: Content) -> some View {
        if let palette = settings.palette {
            content.presentationBackground(palette.groupedBackground)
        } else {
            content
        }
    }
}

/// A Form whose background and rows follow the artwork theme
struct ThemedForm<Content: View>: View {
    @Environment(\.settingsStore) private var settings
    @ViewBuilder let content: Content

    var body: some View {
        Form {
            content
                .listRowBackground(settings.palette?.groupedRow)
        }
        .themedBackground(grouped: true)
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
