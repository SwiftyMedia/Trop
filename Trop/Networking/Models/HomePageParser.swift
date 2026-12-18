//
//  HomePageParser.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import Foundation

/// Row helpers still used by the artist, search and personalization parsing; page parsing lives in SwiftyTube
enum HomePageParser {
    static func extractPageType(_ renderer: [String: Any]) -> String? {
        YouTubeMusicItemParser.pageType(of: renderer)
    }

    static func hasWatchEndpoint(_ renderer: [String: Any]) -> Bool {
        YouTubeMusicItemParser.hasWatchEndpoint(renderer)
    }
}
