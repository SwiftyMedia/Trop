//
//  ThemedViews.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import SwiftUI

extension View {
    /// Paints the artwork theme behind a screen, or the system background while the theme is off
    func themedBackground(grouped: Bool = false) -> some View {
        modifier(ThemedBackgroundModifier(grouped: grouped))
    }

    /// Gives a sheet the artwork theme's background in place of the system glass
    func themedSheet() -> some View {
        modifier(ThemedSheetModifier())
    }
}

extension EnvironmentValues {
    /// Inside a sheet, whose system glass shows while the theme is off
    @Entry var isThemedSheet = false
}

/// Screens always paint a color, the system's while the theme is off, so turning it on or off fades one color into another instead of swapping views
private struct ThemedBackgroundModifier: ViewModifier {
    @Environment(\.settingsStore) private var settings
    @Environment(\.isThemedSheet) private var isSheet
    let grouped: Bool

    func body(content: Content) -> some View {
        let fill = settings.palette.map { grouped ? $0.groupedBackground : $0.background }
            ?? (isSheet ? nil : Color(uiColor: grouped ? .systemGroupedBackground : .systemBackground))
        content
            // A small view such as a loading spinner would otherwise paint only a strip
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .scrollContentBackground(fill == nil ? .automatic : .hidden)
            .background { (fill ?? .clear).ignoresSafeArea() }
    }
}

/// Grouped rows paint the system's row color while the theme is off, so they fade with the screen instead of swapping backgrounds
private struct ThemedRowBackgroundModifier: ViewModifier {
    @Environment(\.settingsStore) private var settings
    @Environment(\.isThemedSheet) private var isSheet

    func body(content: Content) -> some View {
        content.listRowBackground(
            settings.palette?.groupedRow ?? (isSheet ? nil : Color(uiColor: .secondarySystemGroupedBackground))
        )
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
        Group {
            if let palette = settings.palette {
                content.presentationBackground(palette.groupedBackground)
            } else {
                content
            }
        }
        .environment(\.isThemedSheet, true)
    }
}

/// A Form whose background and rows follow the artwork theme
struct ThemedForm<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Form {
            content
                .modifier(ThemedRowBackgroundModifier())
        }
        .themedBackground(grouped: true)
    }
}

/// A grouped List whose background and rows follow the artwork theme
struct ThemedList<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        List {
            content
                .modifier(ThemedRowBackgroundModifier())
        }
        .themedBackground(grouped: true)
    }
}
