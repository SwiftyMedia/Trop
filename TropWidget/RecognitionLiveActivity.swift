//
//  RecognitionLiveActivity.swift
//  TropWidget
//
//  Created by 686udjie on 26/12/2026.
//

import ActivityKit
import SwiftUI
import WidgetKit

/// Song recognition in the Dynamic Island and on the Lock Screen
@main
struct RecognitionLiveActivity: Widget {
    /// Lines the sides up with the text, which iOS puts below the camera
    private static let belowCamera: CGFloat = 14

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecognitionActivity.self) { context in
            HStack(spacing: 12) {
                RecognitionSymbol(state: context.shownState, size: 48)
                RecognitionText(state: context.shownState)
                Spacer(minLength: 0)
                RecognitionDetail(state: context.shownState)
            }
            .padding(16)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    RecognitionSymbol(state: context.shownState, size: 52)
                        .padding(.leading, 6)
                        .padding(.top, Self.belowCamera)
                }
                DynamicIslandExpandedRegion(.center) {
                    RecognitionText(state: context.shownState)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RecognitionDetail(state: context.shownState)
                        .frame(minHeight: 52)
                        .padding(.trailing, 6)
                        .padding(.top, Self.belowCamera)
                }
            } compactLeading: {
                RecognitionSymbol(state: context.shownState, size: 24)
            } compactTrailing: {
                RecognitionDetail(state: context.shownState)
            } minimal: {
                RecognitionSymbol(state: context.shownState, size: 24)
            }
        }
    }
}

/// The cover of the song, or a symbol for how it's going
private struct RecognitionSymbol: View {
    let state: RecognitionActivity.ContentState
    let size: CGFloat

    var body: some View {
        if case .matched(_, _, let cover?) = state, let image = UIImage(data: cover) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size / 5, style: .continuous))
                .accessibilityHidden(true)
        } else {
            Image(systemName: symbol)
                .font(.system(size: size * 0.6, weight: .semibold))
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }

    private var symbol: String {
        switch state {
        case .listening: "waveform"
        case .matched: "music.note"
        case .ended: "waveform.slash"
        }
    }
}

private struct RecognitionText: View {
    let state: RecognitionActivity.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            switch state {
            case .listening(_, let isQuiet):
                Text(isQuiet ? "Can't Hear Any Music" : "Listening…")
                    .font(.headline)
                Text(isQuiet ? "Play it out loud, not in headphones." : "Play the song out loud.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            case .matched(let title, let artist, _):
                Text(title)
                    .font(.headline)
                Text(artist)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            case .ended(let title):
                Text(title)
                    .font(.headline)
            }
        }
        .lineLimit(1)
    }
}

/// How long the microphone has been on, or a hint that a tap opens the song
private struct RecognitionDetail: View {
    let state: RecognitionActivity.ContentState

    var body: some View {
        switch state {
        case .listening(let since, _):
            HStack(spacing: 4) {
                Image(systemName: "mic.fill")
                    .font(.caption2)
                    .accessibilityLabel("Microphone on")
                Text(since, style: .timer)
                    .monospacedDigit()
                    // A timer takes all the width it can get
                    .frame(width: 34)
            }
            .font(.footnote.weight(.semibold))
            .foregroundStyle(.red)
        case .matched:
            Image(systemName: "play.circle.fill")
                .font(.title2)
                .accessibilityLabel("Open in Trop")
        case .ended:
            EmptyView()
        }
    }
}

private extension ActivityViewContext<RecognitionActivity> {
    /// Listening that outlived its limit was cut short, such as when the user closed Trop in the app switcher
    var shownState: RecognitionActivity.ContentState {
        guard isStale, case .listening = state else { return state }
        return .ended(title: String(localized: "Listening Stopped"))
    }
}
