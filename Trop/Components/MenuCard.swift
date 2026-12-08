//
//  MenuCard.swift
//  Trop
//
// Created by 686udjie on 12/09/2026.
//

import SwiftUI

/// Menu-sheet chrome like iOS 26 Music and Podcasts: the system glass sheet (no opaque fill, so partial detents float)
/// with padded translucent sections, medium/large detents and a drag indicator
/// Content needing `navigationDestination` should wrap itself in a `Group`
/// carrying that modifier (it must live inside the NavigationStack).
struct SheetChrome<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    content
                }
                .padding(.horizontal, DesignTokens.screenHPadding)
                .padding(.top, 8)
                .padding(.bottom, 16)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Translucent fill for sections and tiles on a glass sheet, letting the glass show through
enum SheetSurface {
    static let fill = Color(.tertiarySystemFill)
}

/// Rounded section of menu rows with no spacing, like an iOS 26 inset-grouped list; separate rows with `MenuDivider`
struct MenuCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(spacing: 0) {
            content
        }
        .background(SheetSurface.fill)
        .clipShape(.rect(cornerRadius: DesignTokens.sheetRadius, style: .continuous))
    }
}

/// Row separator inset to the row text, past the leading symbol like system list separators
struct MenuDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, MenuRowLabel.textInset)
    }
}

/// Tappable menu row: leading symbol + title + optional subtitle
struct MenuRow: View {
    let icon: String
    let title: String
    var subtitle: String?
    var destructive: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            MenuRowLabel(icon: icon, title: title, subtitle: subtitle, destructive: destructive)
        }
        .buttonStyle(.plain)
    }
}

/// The label half of `MenuRow`, for rows embedded in a `NavigationLink`.
/// Symbols are monochrome like system menus; destructive rows are red
struct MenuRowLabel: View {
    static let iconWidth: CGFloat = 26
    /// Leading edge of the row text, used to inset separators
    static let textInset = DesignTokens.screenHPadding + iconWidth + DesignTokens.menuRowSpacing

    let icon: String
    let title: String
    var subtitle: String?
    var destructive: Bool = false

    var body: some View {
        HStack(spacing: DesignTokens.menuRowSpacing) {
            Image(systemName: icon)
                .font(.system(size: 18))
                .foregroundStyle(destructive ? Color.red : Color.primary)
                .frame(width: Self.iconWidth)
            VStack(alignment: .leading, spacing: 2) {
                Text(LocalizedStringKey(title))
                    .font(.body)
                    .foregroundStyle(destructive ? Color.red : Color.primary)
                if let subtitle, !subtitle.isEmpty {
                    Text(LocalizedStringKey(subtitle))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
        .padding(.horizontal, DesignTokens.screenHPadding)
        .padding(.vertical, 12)
        .contentShape(Rectangle())
    }
}

/// Music/Podcasts-style sheet header: artwork, title and subtitle on the sheet (no card), plus a glass close button
struct SheetHeader: View {
    let artworkURL: String?
    let title: String
    let subtitle: String
    let onClose: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            AsyncImageView(url: artworkURL)
                .frame(width: 56, height: 56)
                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(.white.opacity(0.08), lineWidth: 0.5)
                }

            VStack(alignment: .leading, spacing: 2) {
                MarqueeText(
                    text: title,
                    font: .headline,
                    frameHeight: 22,
                    textColor: .primary
                )
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(role: .close, action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .tint(.primary)
            .accessibilityLabel("Close")
        }
        .padding(.horizontal, 4)
        .padding(.top, 4)
    }
}

/// Sheet close button: the system xmark in the label colour like Music and Podcasts, not the accent tint
struct SheetCloseButton: View {
    let action: () -> Void

    var body: some View {
        Button(role: .close, action: action)
            .tint(Color(uiColor: .label))
    }
}

/// Row of quick-action tiles (Start Radio, Playlist, Share…), symbol above label, like the top of the Music menus
struct SheetActionTiles<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: 10) {
            content
        }
    }
}

/// One tile in `SheetActionTiles`
struct SheetActionTile: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .frame(height: 24)
                Text(LocalizedStringKey(label))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(
                RoundedRectangle(cornerRadius: DesignTokens.tileRadius + 4, style: .continuous)
                    .fill(SheetSurface.fill)
            )
            .contentShape(.rect(cornerRadius: DesignTokens.tileRadius + 4, style: .continuous))
        }
        .buttonStyle(.plain)
    }
}
