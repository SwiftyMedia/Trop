//
//  PlaybackControlsView.swift
//  Trop
//
//  Created by 686udjie on 2/07/2026.
//

import SwiftUI

/// Play / Shuffle (and optional ⋯) buttons for detail headers, like Apple Music's album page
/// Equal-width capsules with accent labels on a gray fill; plain fills, not glass, as they sit in the content layer
struct PlaybackControlsView: View {
    @Environment(\.settingsStore) private var settings

    var accent: Color?
    var showsShuffle: Bool = true
    var showsMore: Bool = false
    var onPlay: () -> Void
    var onShuffle: () -> Void = {}
    var onMore: () -> Void = {}

    private var tint: Color { accent ?? settings.accentColor }

    var body: some View {
        HStack(spacing: 12) {
            Button(action: onPlay) {
                Label("Play", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
            }
            .accessibilityLabel("Play all")

            if showsShuffle {
                Button(action: onShuffle) {
                    Label("Shuffle", systemImage: "shuffle")
                        .frame(maxWidth: .infinity)
                }
            }

            if showsMore {
                Button(action: onMore) {
                    Image(systemName: "ellipsis")
                        .frame(width: 22)
                }
                .accessibilityLabel("More options")
            }
        }
        .buttonStyle(CapsuleFillButtonStyle(tint: tint))
        .padding(.horizontal, 20)
        .padding(.top, 4)
    }
}

/// Apple Music header button: a capsule on a gray fill with a bold tinted label, dimming slightly when pressed
private struct CapsuleFillButtonStyle: ButtonStyle {
    var tint: Color

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(tint)
            .padding(.horizontal, 16)
            .frame(minHeight: 48)
            .background(Color.themed(\.tonalFill, else: Color(.tertiarySystemFill)), in: Capsule())
            .contentShape(Capsule())
            .opacity(configuration.isPressed ? 0.6 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(.snappy(duration: 0.2), value: configuration.isPressed)
    }
}
