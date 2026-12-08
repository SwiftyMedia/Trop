//
//  NowPlayingMeshBackground.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI

/// Apple Music-style backdrop: a drifting mesh of the artwork's colors, darker at the bottom for the controls
struct NowPlayingMeshBackground: View {
    let colors: [Color]
    /// Stops the drift while the video covers it
    var isPaused = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / 30, paused: reduceMotion || isPaused)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            MeshGradient(
                width: 3,
                height: 3,
                points: Self.points(at: time),
                colors: meshColors,
                smoothsColors: true
            )
        }
        .overlay(Color.black.opacity(0.22))
        .animation(.easeInOut(duration: 0.8), value: colors)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    /// Top row brightest, bottom row mostly black
    private var meshColors: [Color] {
        let palette = colors.isEmpty ? [Color(red: 0.15, green: 0.15, blue: 0.2)] : colors
        func color(_ index: Int, darkened amount: Double = 0) -> Color {
            palette[index % palette.count].mix(with: .black, by: amount)
        }
        return [
            color(0), color(1), color(0),
            color(1, darkened: 0.25), color(2, darkened: 0.15), color(0, darkened: 0.3),
            color(1, darkened: 0.7), color(0, darkened: 0.75), color(1, darkened: 0.7)
        ]
    }

    /// Corners pinned; edge midpoints and the center drift on slow sines
    private static func points(at time: TimeInterval) -> [SIMD2<Float>] {
        // Sine taken in Double: wrapping the time instead made the mesh jump
        func wobble(_ speed: Double, _ amount: Float, _ phase: Double) -> Float {
            amount * Float(sin(time * speed + phase))
        }
        return [
            [0, 0], [0.5 + wobble(0.35, 0.2, 0), 0], [1, 0],
            [0, 0.5 + wobble(0.30, 0.15, 1)],
            [0.5 + wobble(0.40, 0.15, 2), 0.5 + wobble(0.33, 0.15, 3)],
            [1, 0.5 + wobble(0.37, 0.15, 4)],
            [0, 1], [0.5 + wobble(0.32, 0.2, 5), 1], [1, 1]
        ]
    }
}
