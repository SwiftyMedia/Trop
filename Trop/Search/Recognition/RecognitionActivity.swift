//
//  RecognitionActivity.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import ActivityKit
import Foundation

/// What the Dynamic Island and the Lock Screen show about song recognition; built into the app and its widget extension
struct RecognitionActivity: ActivityAttributes {
    enum ContentState: Codable, Hashable {
        /// Quiet when the microphone hardly hears anything, such as while the song plays in headphones
        case listening(since: Date, isQuiet: Bool)
        /// The cover travels along as a tiny image, as a Live Activity can't download one
        case matched(title: String, artist: String, cover: Data?)
        /// Nothing was found, with the reason in the app's language
        case ended(title: String)
    }
}
