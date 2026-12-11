//
//  LogServices.swift
//  Trop
//
//  Created by 686udjie on 26/11/2026.
//

extension Log {
    static var discord: AppLogger { make("DiscordSvc", file: "services") }
    static var lyrics: AppLogger { make("Lyrics", file: "services", redact: false) }
    static var blockList: AppLogger { make("BlockList", file: "services") }
    static var libraryOrganizer: AppLogger { make("LibraryOrganizer", file: "services") }
    static var personalization: AppLogger { make("Personalization", file: "services") }
}
