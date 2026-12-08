//
//  Notifications+App.swift
//  Trop
//
//  Created by 686udjie on 13/09/2026.
//

import Foundation

extension Notification.Name {
    // durationDidUpdate comes from SwiftyTube's DurationCache.
    static let personalizationDataUpdated = Notification.Name("personalizationDataUpdated")
    static let nowPlayingDidChange = Notification.Name("nowPlayingDidChange")
    /// Object: the episode's videoId
    static let episodePlayedStateDidChange = Notification.Name("episodePlayedStateDidChange")
    /// The local block list changed (songs or artists)
    static let blockListDidChange = Notification.Name("blockListDidChange")
    /// Playlist folders, hidden flags or custom covers changed
    static let libraryOrganizationDidChange = Notification.Name("libraryOrganizationDidChange")
}
