//
//  DiscordSettings.swift
//  Trop
//
//  Created by 686udjie on 24/12/2026.
//

import SwiftUI

/// What the Discord settings page stores, shared by the page, its preview and the activity
struct DiscordSettings: DynamicProperty {
    static let stateTemplate = "{artist.name}"
    static let detailsTemplate = "{song.name}"
    static let button1Label = "Listen on YouTube Music"
    static let button1Url = "https://music.youtube.com/watch?v={song.id}"
    static let button2Label = "Visit Trop"
    static let button2Url = "https://github.com/SwiftyMedia/Trop"

    @AppStorage("discordRPCEnable") var isEnabled = true
    @AppStorage("discordAdvancedMode") var advancedMode = false
    @AppStorage("discordActivityType") var activityType = "2"
    @AppStorage("discordActivityName") var activityName = ""
    @AppStorage("discordStateTemplate") var stateTemplate = Self.stateTemplate
    @AppStorage("discordDetailsTemplate") var detailsTemplate = Self.detailsTemplate
    @AppStorage("discordButton1Enabled") var button1Enabled = true
    @AppStorage("discordButton1Label") var button1Label = Self.button1Label
    @AppStorage("discordButton1Url") var button1Url = Self.button1Url
    @AppStorage("discordButton2Enabled") var button2Enabled = true
    @AppStorage("discordButton2Label") var button2Label = Self.button2Label
    @AppStorage("discordButton2Url") var button2Url = Self.button2Url
    /// Empty leaves the account's status alone
    @AppStorage("discordUserStatus") var userStatus = ""
    /// What Trop changed the account's status to, and what it was before
    @AppStorage("discordStatusSet") var statusSet = ""
    @AppStorage("discordStatusBefore") var statusBefore = ""

    var pickedStatus: String? { advancedMode ? userStatus.nilIfEmpty : nil }
}
