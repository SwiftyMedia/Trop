//
//  YouTubeMusicMapping.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import Foundation

// MARK: - Items

extension YTArtist {
    init(_ credit: ArtistCredit) {
        self.init(name: credit.name, id: credit.browseId)
    }
}

extension SongItem {
    init(_ song: YouTubeMusicSong) {
        self.init(
            videoId: song.videoId,
            title: song.title,
            artists: song.artists.map { YTArtist($0) },
            album: song.album,
            albumId: song.albumId,
            duration: song.duration,
            thumbnailUrl: song.thumbnailUrl,
            isExplicit: song.isExplicit,
            playlistId: song.playlistId,
            viewCount: song.viewCount,
            year: song.year,
            isVideo: song.isVideo ? true : nil,
            musicVideoType: song.musicVideoType,
            setVideoId: song.setVideoId
        )
    }
}

extension AlbumItem {
    init(_ album: YouTubeMusicAlbum) {
        self.init(
            browseId: album.browseId,
            title: album.title,
            artists: album.artists.map { YTArtist($0) },
            year: album.year,
            thumbnailUrl: album.thumbnailUrl,
            playlistId: album.playlistId,
            isExplicit: album.isExplicit
        )
    }
}

extension ArtistItem {
    init(_ artist: YouTubeMusicArtist) {
        self.init(browseId: artist.browseId, name: artist.name, thumbnailUrl: artist.thumbnailUrl, isSubscribed: false)
    }
}

extension PlaylistItem {
    init(_ playlist: YouTubeMusicPlaylist) {
        self.init(id: playlist.browseId, title: playlist.title, author: playlist.author, thumbnailUrl: playlist.thumbnailUrl)
    }
}

extension PodcastItem {
    init(_ podcast: YouTubeMusicPodcast) {
        self.init(browseId: podcast.browseId, title: podcast.title, thumbnailUrl: podcast.thumbnailUrl)
    }
}

extension EpisodeItem {
    init(_ episode: YouTubeMusicEpisode) {
        self.init(
            videoId: episode.videoId,
            title: episode.title,
            artists: [],
            duration: episode.duration,
            thumbnailUrl: episode.thumbnailUrl,
            publishDate: episode.publishDate,
            descriptionText: episode.descriptionText,
            viewsText: episode.viewsText
        )
    }
}

extension YTItem {
    init(_ item: YouTubeMusicItem) {
        switch item {
        case .song(let song): self = .song(SongItem(song))
        case .album(let album): self = .album(AlbumItem(album))
        case .artist(let artist): self = .artist(ArtistItem(artist))
        case .playlist(let playlist): self = .playlist(PlaylistItem(playlist))
        case .podcast(let podcast): self = .podcast(PodcastItem(podcast))
        case .episode(let episode): self = .episode(EpisodeItem(episode))
        }
    }
}

// MARK: - Home and Explore

extension HomePage {
    init(_ page: YouTubeMusicHomePage) {
        self.init(
            chips: page.chips.map { Chip(title: $0.title, params: $0.params) },
            sections: page.sections.map { Section(title: $0.title, items: $0.items.map { YTItem($0) }) },
            continuation: page.continuation
        )
    }
}

extension ExploreSection {
    init(_ section: YouTubeMusicExploreSection) {
        let kind: Kind = switch section.kind {
        case .rows: .rows
        case .cards: .cards
        case .moods: .moods
        }
        self.init(
            title: section.title,
            kind: kind,
            items: section.items.map { YTItem($0) },
            moods: section.moods.map { MoodItem(title: $0.title, params: $0.params) }
        )
    }
}

// MARK: - Detail pages

extension AlbumDetailInfo {
    init(_ page: YouTubeMusicAlbumPage, browseId: String) {
        self.init(
            title: page.title ?? "Unknown Album",
            artists: page.artists.map { YTArtist($0) },
            year: page.year,
            songCount: page.songCount,
            duration: page.duration,
            thumbnailUrl: page.thumbnailUrl,
            playlistId: page.playlistId,
            browseId: browseId,
            songs: page.songs.map { SongItem($0) }
        )
    }
}

extension PlaylistDetailInfo {
    init(_ page: YouTubeMusicPlaylistPage, playlistId: String) {
        self.init(
            title: page.title ?? "Unknown Playlist",
            authorName: page.authorName,
            authorBrowseId: page.authorBrowseId,
            authorAvatarUrl: page.authorAvatarUrl,
            descriptionText: page.descriptionText,
            songCount: page.songCount,
            duration: page.duration,
            thumbnailUrl: page.thumbnailUrl,
            playlistId: playlistId,
            songs: page.songs.map { SongItem($0) },
            isEditable: page.isEditable
        )
    }
}

extension PodcastDetailInfo {
    /// Episodes carry no artist, so each is credited to the show for queue rows, the mini player and menus
    init(_ page: YouTubeMusicPodcastPage, browseId: String) {
        let title = page.title ?? "Unknown Podcast"
        let show = YTArtist(name: page.author ?? title)
        self.init(
            title: title,
            author: page.author,
            descriptionText: page.descriptionText,
            thumbnailUrl: page.thumbnailUrl,
            browseId: browseId,
            isSubscribed: page.isSubscribed,
            episodes: page.episodes.map { episode in
                var item = EpisodeItem(episode)
                item.artists = [show]
                return item
            }
        )
    }
}
