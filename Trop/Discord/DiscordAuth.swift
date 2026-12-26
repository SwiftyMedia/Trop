//
//  DiscordAuth.swift
//  Trop
//
//  Created by 686udjie on 31/08/2026.
//

import AuthenticationServices
import CryptoKit
import SwiftUI
import SwiftyTube

/// Logs in with OAuth and PKCE on Discord's own page
@MainActor
enum DiscordAuth {
    enum Failure: Error { case invalidGrant, declined(String) }

    nonisolated static let appId = "1563551993652445258"
    /// Has to match a redirect listed for the app in Discord's Developer Portal
    private static let redirectScheme = "discord-\(appId)"
    private static let redirectUri = "\(redirectScheme):/authorize/callback"

    static func logIn(with browser: WebAuthenticationSession) async throws -> DiscordLogin {
        let verifier = randomString()
        let state = randomString()
        guard let page = URL(string: "https://discord.com/oauth2/authorize") else { throw URLError(.badURL) }
        let url = page.appending(queryItems: [
            URLQueryItem(name: "client_id", value: appId),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "redirect_uri", value: redirectUri),
            // Showing activity and reading the profile, nothing else in the account
            URLQueryItem(name: "scope", value: "openid sdk.social_layer_presence"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))),
            URLQueryItem(name: "code_challenge_method", value: "S256")
        ])
        let callback = try await browser.authenticate(using: url, callback: .customScheme(redirectScheme), additionalHeaderFields: [:])

        let items = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { items.first { $0.name == name }?.value }
        if let error = value("error") {
            throw error == "access_denied" ? ASWebAuthenticationSessionError(.canceledLogin) : Failure.declined(error)
        }
        guard value("state") == state, let code = value("code") else { throw Failure.declined("bad callback") }
        return try await requestToken("authorization_code", [
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "code_verifier", value: verifier),
            URLQueryItem(name: "redirect_uri", value: redirectUri)
        ])
    }

    static func renew(_ login: DiscordLogin) async throws -> DiscordLogin {
        try await requestToken("refresh_token", [URLQueryItem(name: "refresh_token", value: login.refreshToken)])
    }

    private static func requestToken(_ grant: String, _ fields: [URLQueryItem]) async throws -> DiscordLogin {
        guard let url = URL(string: "https://discord.com/api/v10/oauth2/token") else { throw URLError(.badURL) }
        var form = URLComponents()
        form.queryItems = fields + [URLQueryItem(name: "client_id", value: appId), URLQueryItem(name: "grant_type", value: grant)]
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }

        let (data, response) = try await HttpClient.data(for: request)
        let json = try? JSONNode(data)
        guard let accessToken = json?["access_token"]?.string, let refreshToken = json?["refresh_token"]?.string,
              let lifetime = json?["expires_in"]?.int else {
            let error = json?["error"]?.string ?? "unknown"
            Log.discord.error("Token request failed grant=\(grant) status=\(response.statusCode) error=\(error)")
            let isFinal = ["invalid_grant", "invalid_client", "invalid_request", "unauthorized_client"].contains(error)
            throw isFinal ? Failure.invalidGrant : Failure.declined(error)
        }
        let expiresAt = Int64(Date.now.timeIntervalSince1970) + Int64(lifetime)
        return DiscordLogin(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt)
    }

    private static func randomString() -> String {
        base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max) }))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
