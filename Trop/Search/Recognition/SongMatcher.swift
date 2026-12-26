//
//  SongMatcher.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Foundation
import SwiftyTube

/// Finds the song Shazam named on YouTube Music
enum SongMatcher {
    struct Match: Equatable {
        let song: SongItem
        /// False for the closest thing found, such as the music video or another version
        let isExact: Bool
    }

    /// The same recording, else the closest version by the same artist, or nil when only other songs come up
    static func find(_ recognized: RecognizedSong) async -> Match? {
        let closest = best(for: recognized, in: await results(for: recognized))
        if closest?.isExact == true { return closest }
        // The general results leave out some songs; anything less than exact here is often by another artist
        let song = best(for: recognized, in: await results(for: recognized, params: YouTubeMusicSearchFilter.songs.searchParams()))
        return song?.isExact == true ? song : closest
    }

    @MainActor
    private static func results(for recognized: RecognizedSong, params: String? = nil) async -> [SongItem] {
        do {
            // SearchService would cancel this when the user searches, and the other way around
            let page = try await InnerTubeClient.tropShared.searchNode(query: recognized.searchQuery, params: params, client: .webRemix)
            let hideExplicit = SettingsStore.shared.hideExplicit
            return SearchParser.parseSearchResults(from: page).flatMap(\.items).compactMap { item in
                guard case .song(let song) = item, !(hideExplicit && song.isExplicit) else { return nil }
                return song
            }
        } catch {
            Log.recognition.error("Finding the song on YouTube Music failed: \(error)")
            return []
        }
    }

    static func best(for recognized: RecognizedSong, in songs: [SongItem]) -> Match? {
        let title = SongTitle(recognized.title)
        let artists = artistNames(recognized.artist)
        var closest: (song: SongItem, distance: Int)?
        for (index, song) in songs.enumerated() {
            guard let distance = distance(of: song, at: index, to: title, by: artists) else { continue }
            if distance == 0 { return Match(song: song, isExact: true) }
            if distance < closest?.distance ?? .max { closest = (song, distance) }
        }
        return closest.map { Match(song: $0.song, isExact: false) }
    }

    /// 0 for the same recording, more the further off it is, or nil for another song
    private static func distance(of song: SongItem, at index: Int, to title: SongTitle, by artists: Set<String>) -> Int? {
        let songTitle = SongTitle(song.title)
        let songArtists = Set(song.artists.flatMap { artistNames($0.name) })
        let hasSameName = !songTitle.names.isDisjoint(with: title.names)
        let hasSameArtist = !songArtists.isDisjoint(with: artists)
        var distance = 0
        switch (hasSameName, hasSameArtist) {
        case (true, true): break
        // Names in two scripts can't be compared, so the other half and YouTube Music's own ranking decide
        case (true, false) where song.musicVideoType != "MUSIC_VIDEO_TYPE_UGC" && areInTwoScripts(songArtists, artists): distance += 1
        case (false, true) where index == 0 && areInTwoScripts(songTitle.words, title.words): distance += 1
        default: return nil
        }
        if let type = song.musicVideoType, type != "MUSIC_VIDEO_TYPE_ATV" { distance += 2 }
        if songTitle.versions != title.versions {
            guard songTitle.hasVocals || !title.hasVocals else { return nil }
            distance += 4
        }
        return distance
    }

    /// "Simon & Garfunkel" as the whole credit and each name in it, since the two services split credits differently
    private static func artistNames(_ credit: String) -> Set<String> {
        let names = credit.replacingOccurrences(of: " - ", with: ",")
            .split { ",()[]".contains($0) }
            .flatMap { $0.description.plainWords.split { ["and", "x", "feat", "ft", "featuring", "with", "vs"].contains($0) } }
        // Sorted, as family names come first on one service and last on the other; unspaced, as "Kinoko Teikoku" can be one word
        return Set((names + [credit.plainWords[...]]).flatMap { [$0.sorted().joined(separator: " "), $0.joined()] }).subtracting([""])
    }

    private static func areInTwoScripts(_ one: Set<String>, _ other: Set<String>) -> Bool {
        let isLatin = [one, other].map { names in names.contains(where: \.hasLatinLetters) }
        let isOther = [one, other].map { names in names.contains(where: \.hasOtherLetters) }
        return (isLatin == [true, false] && isOther == [false, true]) || (isLatin == [false, true] && isOther == [true, false])
    }
}

/// A title split into its name and what sets this version apart, like "Remix" or "Live at Wembley"
struct SongTitle {
    /// More than one when the title comes with its translation, like "クリスマスソング - Christmas Song"
    let names: Set<[String]>
    let versions: Set<[String]>

    var words: Set<String> { Set(names.joined()) }
    var hasVocals: Bool { Set(versions.joined()).isDisjoint(with: ["instrumental", "karaoke"]) }

    init(_ title: String) {
        let brackets = #/[(\[](.*?)[)\]]/#
        var notes = title.matches(of: brackets).map { String($0.1) }
        var outside = title.replacing(brackets, with: " ")
        var translation: [String] = []
        // "Song - Remastered 2011" is another way to write "Song (Remastered 2011)"
        if let dash = outside.range(of: " - ") {
            let ending = String(outside[dash.upperBound...])
            outside = String(outside[..<dash.lowerBound])
            let words = ending.plainWords
            let versionWords = ["version", "ver", "remix", "mix", "edit", "live", "acoustic", "instrumental", "karaoke", "cover", "demo"]
            if outside.hasOtherLetters, !ending.hasOtherLetters, !Self.isSameRecording(words), Set(words).isDisjoint(with: versionWords) {
                translation = words
            } else {
                notes.append(ending)
            }
        }
        // A name made only of symbols, or fully in brackets, stands as written
        let name = [outside.plainWords, title.plainWords].first { !$0.isEmpty } ?? [title]
        names = Set([name, translation].filter { !$0.isEmpty })
        versions = Set(notes.map(\.plainWords).filter { !$0.isEmpty && !Self.isSameRecording($0) })
    }

    /// Notes that credit a guest, a film or a new master rather than name another version
    private static func isSameRecording(_ note: [String]) -> Bool {
        if let first = note.first, ["feat", "ft", "featuring", "with", "from"].contains(first) { return true }
        return !Set(note).isDisjoint(with: ["remaster", "remastered", "mono", "stereo", "explicit", "bonus"])
            || [["single"], ["album", "version"], ["single", "version"], ["original", "mix"]].contains(note)
    }
}

private extension String {
    /// Lowercase words without accents or punctuation, with Chinese in simplified characters
    var plainWords: [String] {
        let simplified = hasOtherLetters ? applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? self : self
        return simplified
            .folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .replacingOccurrences(of: "&", with: " and ")
            .filter { !"'’‘`".contains($0) }
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
    }

    var hasLatinLetters: Bool { unicodeScalars.contains { $0.properties.isAlphabetic && $0.isLatin } }
    var hasOtherLetters: Bool { unicodeScalars.contains { $0.properties.isAlphabetic && !$0.isLatin } }
}

private extension Unicode.Scalar {
    var isLatin: Bool { value < 0x250 || (0x1E00...0x1EFF).contains(value) }
}
