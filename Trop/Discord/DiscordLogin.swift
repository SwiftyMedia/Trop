//
//  DiscordLogin.swift
//  Trop
//
//  Created by 686udjie on 31/08/2026.
//

import Foundation
import SwiftyTube

/// The Discord login, kept in the Keychain
struct DiscordLogin: Equatable {
    let accessToken: String
    let refreshToken: String
    /// Seconds since 1970, or 0 when unknown
    let expiresAt: Int64

    private static let store = SecureStore(service: "com.trop.discord.token")

    static func load() -> Self? {
        func string(_ key: String) -> String? {
            (try? store.load(for: key)).flatMap { String(data: $0, encoding: .utf8)?.nilIfEmpty }
        }
        guard let accessToken = string("access_token") else { return nil }
        let expiry = (try? store.load(for: "expires_at")).flatMap { $0.count == 8 ? $0 : nil }
        return Self(
            accessToken: accessToken,
            refreshToken: string("refresh_token") ?? "",
            expiresAt: expiry?.withUnsafeBytes { $0.loadUnaligned(as: Int64.self) } ?? 0
        )
    }

    /// Saving nil logs out
    static func save(_ login: Self?) {
        guard let login else {
            // Older versions also kept two ids
            for key in ["access_token", "refresh_token", "expires_at", "device_vendor_id", "client_uuid"] {
                try? store.delete(for: key)
            }
            return
        }
        try? store.save(Data(login.accessToken.utf8), for: "access_token")
        try? store.save(Data(login.refreshToken.utf8), for: "refresh_token")
        try? store.save(withUnsafeBytes(of: login.expiresAt) { Data($0) }, for: "expires_at")
    }
}
