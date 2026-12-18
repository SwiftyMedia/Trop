//
//  YouTubeMusicLyricsProvider.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import Foundation
import SwiftyTube

/// YouTube Music's own Lyrics tab, found by the song's id so it can't pick the wrong song
struct YouTubeMusicLyricsProvider: LyricsProvider {
    let id = "youtubemusic"
    let name = "YouTube Music"

    func fetch(query: LyricsQuery) async throws -> [LyricLine] {
        guard let videoId = query.videoId, !videoId.isEmpty, !videoId.hasPrefix("local:"),
              let lyrics = try await InnerTubeClient.tropShared.youTubeMusicLyrics(videoId: videoId)
        else { throw LyricsError.notFound }
        if lyrics.isSynced {
            return lyrics.lines.map { LyricLine(text: $0.text.isEmpty ? LyricLine.placeholder.text : $0.text, startTime: $0.start) }
        }
        let lines = LyricsText.plainLines(lyrics.text)
        guard !lines.isEmpty else { throw LyricsError.notFound }
        return lines
    }
}
