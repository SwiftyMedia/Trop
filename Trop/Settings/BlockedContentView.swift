//
//  BlockedContentView.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI

/// Lists blocked songs and artists so they can be allowed again
struct BlockedContentView: View {
    private let blockList = BlockList.shared

    var body: some View {
        ThemedList {
            if blockList.isEmpty {
                ContentUnavailableView(
                    "Nothing Blocked",
                    systemImage: "nosign",
                    description: Text("Use “Never Play This Song” or “Block Artist” in a song's menu.")
                )
                .listRowBackground(Color.clear)
            }

            if !blockList.artists.isEmpty {
                Section {
                    ForEach(blockList.artists, id: \.nameKey) { artist in
                        Text(artist.name)
                            .swipeActions { unblockButton { await blockList.unblock(artistKey: artist.nameKey) } }
                    }
                } header: {
                    Text("Artists")
                } footer: {
                    if blockList.songs.isEmpty { swipeHint }
                }
            }

            if !blockList.songs.isEmpty {
                Section {
                    ForEach(blockList.songs, id: \.videoId) { song in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title)
                            if let artist = song.artist, !artist.isEmpty {
                                Text(artist)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions { unblockButton { await blockList.unblock(videoId: song.videoId) } }
                    }
                } header: {
                    Text("Songs")
                } footer: {
                    swipeHint
                }
            }
        }
        .navigationTitle("Blocked")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
    }

    /// Goes under whichever section is last
    private var swipeHint: some View {
        Text("Swipe left to allow a song or artist again.")
    }

    private func unblockButton(_ unblock: @escaping () async -> Void) -> some View {
        Button("Unblock") {
            Task { await unblock() }
        }
        .tint(.green)
    }
}
