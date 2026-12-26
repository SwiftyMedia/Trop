//
//  SearchParser.swift
//  Trop
//
//  Created by 686udjie on 03/07/2026.
//

import Foundation

struct SearchSection: Identifiable {
    let id = UUID()
    var title: String
    var items: [YTItem]
}

enum SearchParser {

    static func parseSearchResults(from page: JSONNode) -> [SearchSection] {
        let contents = page["contents"]
        let tab = (contents?.at("tabbedSearchResultsRenderer", "tabs")).elements.first
        let sectionList = tab?.at("tabRenderer", "content", "sectionListRenderer") ?? contents?["sectionListRenderer"]

        var allSections: [SearchSection] = []

        for section in (sectionList?["contents"]).elements {

            // MARK: Top result
            if let cardShelf = section["musicCardShelfRenderer"] {

                let title = firstRun(cardShelf.at("header", "musicCardShelfHeaderBasicRenderer", "title")) ?? "Top result"

                var items: [YTItem] = []

                if let top = parseTopResult(from: cardShelf) {
                    items.append(top)
                }

                for item in listItems(cardShelf) where items.first?.id != item.id {
                    items.append(item)
                }

                if !items.isEmpty {
                    allSections.append(SearchSection(title: title, items: items))
                }
            }

            // MARK: Shelf
            if let shelf = section["musicShelfRenderer"] {

                let items = listItems(shelf)

                guard !items.isEmpty else { continue }

                if let title = firstRun(shelf["title"]) {
                    allSections.append(SearchSection(title: title, items: items))
                } else {
                    allSections.append(contentsOf: groupItemsByType(items))
                }
            }

            // MARK: Fallback section
            if let itemSection = section["itemSectionRenderer"] {

                let items = listItems(itemSection)

                if !items.isEmpty {
                    allSections.append(contentsOf: groupItemsByType(items))
                }
            }
        }

        let sectionOrder = [
            "Top result",
            "Songs",
            "Albums",
            "Artists",
            "Videos",
            "Playlists",
            "Podcasts",
            "Episodes",
            "Profiles"
        ]

        let grouped = Dictionary(grouping: allSections, by: { $0.title })

        let merged = grouped.map { key, value in
            SearchSection(title: key, items: value.flatMap { $0.items })
        }
        .sorted {
            (sectionOrder.firstIndex(of: $0.title) ?? 999) <
            (sectionOrder.firstIndex(of: $1.title) ?? 999)
        }
        return merged
    }

    // MARK: - Private

    private static func listItems(_ shelf: JSONNode) -> [YTItem] {
        shelf["contents"].elements.compactMap { $0["musicResponsiveListItemRenderer"].flatMap(YTItem.fromResponsiveListItem) }
    }

    private static func groupItemsByType(_ items: [YTItem]) -> [SearchSection] {
        var groups: [String: [YTItem]] = [:]

        for item in items {
            let key: String

            switch item {
            case .song(let s): key = s.isMusicVideo ? "Videos" : "Songs"
            case .album: key = "Albums"
            case .artist: key = "Artists"
            case .playlist: key = "Playlists"
            case .podcast: key = "Podcasts"
            case .episode: key = "Episodes"
            }

            groups[key, default: []].append(item)
        }

        return ["Songs", "Albums", "Artists", "Videos", "Playlists", "Podcasts", "Episodes"].compactMap { name in
            guard let items = groups[name], !items.isEmpty else { return nil }
            return SearchSection(title: name, items: items)
        }
    }

    private static func parseTopResult(from cardShelf: JSONNode) -> YTItem? {
        let nav = cardShelf["onTap"] ?? cardShelf["navigationEndpoint"]
        let title = firstRun(cardShelf["title"]) ?? "Unknown"
        let thumbnailUrl = cardShelf.thumbnailURL
        let isExplicit = YouTubeMusicItemParser.isExplicit(cardShelf)

        if let watch = nav?["watchEndpoint"], let videoId = watch["videoId"]?.string {
            // "Song • Artist • 3:22", with the type in the app's language
            let subtitle = Array(cardShelf.at("subtitle", "runs").elements)
            let parts = subtitle.split { $0["text"]?.string?.trimmingCharacters(in: .whitespaces) == "•" }
            let credits = parts.count > 1 ? ArtistCredits.parse(runs: parts[1]) : []
            return .song(SongItem(
                videoId: videoId,
                title: title,
                artists: credits.map { YTArtist(name: $0.name, id: $0.browseId) },
                album: nil,
                duration: subtitle.last?["text"]?.string.flatMap(DurationFormat.parseClock) ?? 0,
                thumbnailUrl: thumbnailUrl,
                isExplicit: isExplicit,
                playlistId: watch["playlistId"]?.string,
                musicVideoType: watch.at(
                    "watchEndpointMusicSupportedConfigs", "watchEndpointMusicConfig", "musicVideoType"
                )?.string
            ))
        }

        guard let browse = nav?["browseEndpoint"], let browseId = browse["browseId"]?.string else { return nil }

        let pageType = browse.at(
            "browseEndpointContextSupportedConfigs", "browseEndpointContextMusicConfig", "pageType"
        )?.string

        switch pageType {
        case "MUSIC_PAGE_TYPE_ALBUM", "MUSIC_PAGE_TYPE_AUDIOBOOK":
            return .album(AlbumItem(
                browseId: browseId,
                title: title,
                artists: [],
                year: nil,
                thumbnailUrl: thumbnailUrl,
                playlistId: nil,
                isExplicit: isExplicit
            ))

        case "MUSIC_PAGE_TYPE_ARTIST", "MUSIC_PAGE_TYPE_USER_CHANNEL":
            return .artist(ArtistItem(
                browseId: browseId,
                name: title,
                thumbnailUrl: thumbnailUrl,
                isSubscribed: false
            ))

        case "MUSIC_PAGE_TYPE_PLAYLIST":
            return .playlist(PlaylistItem(
                id: LibraryBrowseParser.normalizePlaylistId(browseId),
                title: title,
                author: nil,
                thumbnailUrl: thumbnailUrl,
                songCount: nil
            ))

        case "MUSIC_PAGE_TYPE_PODCAST_SHOW_DETAIL_PAGE":
            return .podcast(PodcastItem(
                browseId: browseId,
                title: title,
                author: nil,
                thumbnailUrl: thumbnailUrl
            ))

        default:
            if browseId.hasPrefix("VL") {
                return .playlist(PlaylistItem(
                    id: LibraryBrowseParser.normalizePlaylistId(browseId),
                    title: title,
                    author: nil,
                    thumbnailUrl: thumbnailUrl,
                    songCount: nil
                ))
            } else if browseId.hasPrefix("UC") || browseId.hasPrefix("MPCH") {
                return .artist(ArtistItem(
                    browseId: browseId,
                    name: title,
                    thumbnailUrl: thumbnailUrl,
                    isSubscribed: false
                ))
            } else if browseId.hasPrefix("MPREb_") {
                return .album(AlbumItem(
                    browseId: browseId,
                    title: title,
                    artists: [],
                    year: nil,
                    thumbnailUrl: thumbnailUrl,
                    playlistId: nil,
                    isExplicit: isExplicit
                ))
            }

            return nil
        }
    }

    private static func firstRun(_ text: JSONNode?) -> String? {
        (text?["runs"]).elements.first?["text"]?.string
    }
}
