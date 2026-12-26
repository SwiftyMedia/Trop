//
//  DiscordRpcManager.swift
//  Trop
//
//  Created by 686udjie on 31/08/2026.
//

import AuthenticationServices
import SwiftUI
import SwiftyTube

struct DiscordUser: Decodable {
    let id: String
    let username: String
    let globalName: String?
    let avatar: String?

    var name: String { globalName?.nilIfEmpty ?? username }
    var avatarURL: URL? { avatar.flatMap { URL(string: "https://cdn.discordapp.com/avatars/\(id)/\($0).png") } }
}

/// Owns the Discord login and what the account shows as playing
@MainActor
@Observable
final class DiscordRpcManager {
    static let shared = DiscordRpcManager()

    enum Problem: LocalizedStringKey {
        case loginFailed = "Couldn't log in to Discord. Please try again."
        case loginExpired = "Your Discord login expired. Please log in again."
        case refused = "Discord isn't accepting Trop's connection, so your songs won't show there for now."
    }

    /// Discord's copy of a cover
    private enum CoverCopy { case loading, ready(String), failed(Date) }

    private(set) var problem: Problem?
    private(set) var user: DiscordUser?
    private(set) var isLoggingIn = false
    var isLoggedIn: Bool { login != nil }

    private var login = DiscordLogin.load() { didSet { DiscordLogin.save(login) } }
    private let gateway = DiscordGateway()
    /// Connected, or trying to be
    private(set) var isOnline = false
    private var shown: DiscordPresence.Activity?
    private var sendTimes: [Date] = []
    /// By the cover's own address
    private var covers: [String: CoverCopy] = [:]
    /// The account's own status, as Discord last reported it
    private var accountStatus: String?
    /// Set while the last try to change it failed
    private var statusRetryAfter: Date?
    private var retryAfter = Date.distantPast
    private var lastRenewal = Date.distantPast
    private var renewal: Task<String, Error>?

    private init() {
        Task {
            for await event in gateway.events { await handle(event) }
        }
    }

    // MARK: - Connection

    /// Does nothing while already connected or connecting
    func connect(renewing: Bool = false) async {
        guard !isOnline, isLoggedIn, .now >= retryAfter else { return }
        isOnline = true
        accountStatus = nil
        let token = await currentToken(renewing: renewing)
        // Logging out or turning Discord off during a renewal wins
        guard isOnline, let token else { return await disconnect() }
        await gateway.connect(token: token)
    }

    /// Clears the song and puts the status back too
    func disconnect(token: String? = nil) async {
        guard isOnline else { return }
        isOnline = false
        shown = nil
        await gateway.disconnect()
        await setStatus(to: nil, token: token ?? login?.accessToken)
    }

    /// Disconnects once the status is back to what it was, trying again until then
    func leave() async {
        if DiscordSettings().statusSet.isEmpty { await disconnect() } else { await hide() }
    }

    private func handle(_ event: DiscordGateway.Event) async {
        // Anything still arriving after a disconnect is old news
        guard isOnline else { return }
        switch event {
        case .ready:
            problem = nil
            Task { await loadUser() }
        case .status(let status):
            // The same one again means Trop's change still hasn't arrived
            if status != accountStatus { statusRetryAfter = nil }
            accountStatus = status
            let settings = DiscordSettings()
            // Changed in Discord itself, so that one stays
            if status != settings.statusSet, status != settings.statusBefore { settings.statusBefore = "" }
        case .tokenRejected(let token):
            let user: DiscordUser? = await call("users/@me", token: token)
            // Turned off, or already connected again with another login
            guard await !gateway.isRunning, isOnline else { return }
            let isCurrent = login?.accessToken == token
            // The login works elsewhere or is brand new, so it's Trop's connection Discord won't take
            if isCurrent, user != nil || lastRenewal > .now - 60 { return await stopAfterRefusal() }
            isOnline = false
            await connect(renewing: isCurrent)
        case .refused:
            await stopAfterRefusal()
        }
    }

    /// Tries again on the next launch or login
    private func stopAfterRefusal() async {
        Log.discord.error("Discord refused the connection")
        retryAfter = .distantFuture
        problem = .refused
        await disconnect()
    }

    // MARK: - Login

    func logIn(with browser: WebAuthenticationSession) async {
        isLoggingIn = true
        defer { isLoggingIn = false }
        problem = nil
        do {
            let new = try await DiscordAuth.logIn(with: browser)
            await logOut()
            login = new
            await loadUser()
        } catch ASWebAuthenticationSessionError.canceledLogin {
            Log.discord.info("Login cancelled")
        } catch {
            Log.discord.error("Login failed: \(error)")
            problem = .loginFailed
        }
    }

    func logOut(because problem: Problem? = nil) async {
        let token = login?.accessToken
        login = nil
        user = nil
        self.problem = problem
        retryAfter = .distantPast
        // A status that couldn't go back now does after the next login
        await disconnect(token: token)
    }

    /// Renews the login when it has less than a day left, or when Discord rejected it
    private func currentToken(renewing: Bool = false) async -> String? {
        guard let login else { return nil }
        let secondsLeft = login.expiresAt == 0 ? .infinity : Double(login.expiresAt) - Date.now.timeIntervalSince1970
        guard renewing || secondsLeft < 86_400 else { return login.accessToken }
        // Refresh tokens work once, so overlapping calls share one request
        let task = renewal ?? Task {
            defer { renewal = nil }
            let new = try await DiscordAuth.renew(login)
            // Logged out while waiting
            guard self.login == login else { throw CancellationError() }
            self.login = new
            lastRenewal = .now
            return new.accessToken
        }
        renewal = task
        do {
            return try await task.value
        } catch {
            Log.discord.info("Renewal failed: \(error)")
            // Logged out while waiting
            guard self.login == login else { return nil }
            if !renewing, secondsLeft > 0 { return login.accessToken }
            if case DiscordAuth.Failure.invalidGrant = error {
                await logOut(because: .loginExpired)
            } else {
                retryAfter = .now + 30
            }
            return nil
        }
    }

    // MARK: - Requests

    func loadUser() async {
        guard user == nil, let token = await currentToken(),
              let user: DiscordUser = await call("users/@me", token: token), login?.accessToken == token else { return }
        self.user = user
    }

    /// Nil when Discord says no or can't be reached
    private func call<Answer: Decodable>(
        _ path: String, token: String, method: String = "GET", body: (any Encodable)? = nil
    ) async -> Answer? {
        guard let url = URL(string: "https://discord.com/api/v10/\(path)") else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 5)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpMethod = method
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONEncoder().encode(body)
        }
        guard let (data, response) = try? await HttpClient.data(for: request) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let answer = try? decoder.decode(Answer.self, from: data)
        if answer == nil { Log.discord.info("No answer from \(path) status=\(response.statusCode)") }
        return answer
    }

    // MARK: - Activity

    /// Sends the activity when it differs from the one already shown
    func show(_ activity: DiscordPresence.Activity, status: String?) async {
        guard isOnline, let token = login?.accessToken else { return }
        if let activity = withDiscordCover(activity, token: token), shown?.isSamePlayback(as: activity) != true {
            // Skipped updates go out on the next check, a second later
            sendTimes.removeAll { $0 < .now - 20 }
            if sendTimes.count < 5 {
                sendTimes.append(.now)
                shown = activity
                await gateway.update(activity)
            }
        }
        await setStatus(to: status, token: token)
    }

    /// Discord only shows images it hosts. Nil while it copies one, which nothing waits for: by then another song may play
    private func withDiscordCover(_ activity: DiscordPresence.Activity, token: String) -> DiscordPresence.Activity? {
        guard let address = activity.assets?.largeImage else { return activity }
        var activity = activity
        switch covers[address] {
        case .ready(let path):
            activity.assets?.largeImage = path
        case .failed(let date) where date > .now - 30:
            activity.assets = nil
        case .loading:
            return nil
        case .failed, nil:
            covers[address] = .loading
            Task { covers[address] = await copyCover(at: address, token: token).map(CoverCopy.ready) ?? .failed(.now) }
            return nil
        }
        return activity
    }

    private func copyCover(at address: String, token: String) async -> String? {
        struct Asset: Decodable { let externalAssetPath: String }
        // Discord can only fetch it from the web
        guard address.hasPrefix("http") else { return nil }
        let path = "applications/\(DiscordAuth.appId)/external-assets"
        let assets: [Asset]? = await call(path, token: token, method: "POST", body: ["urls": [address]])
        return assets?.first.map { "mp:\($0.externalAssetPath)" }
    }

    /// Clears the song but stays connected
    func hide() async {
        // Still set when iOS closed Trop during a song, and only a connection can tell if it still applies
        if !DiscordSettings().statusSet.isEmpty { await connect() }
        if shown != nil {
            shown = nil
            await gateway.update(nil)
        }
        await setStatus(to: nil, token: login?.accessToken)
    }

    /// Discord's apps all follow the account's status, so that's what changes while a song shows. Nil puts it back
    private func setStatus(to picked: String?, token: String?) async {
        struct Account: Decodable { let status: String }
        let settings = DiscordSettings()
        guard let token, let accountStatus, picked ?? "" != settings.statusSet || statusRetryAfter != nil,
              .now >= statusRetryAfter ?? .distantPast else { return }
        if let picked {
            // Saved first, so it can still be put back if iOS closes Trop
            settings.statusBefore = settings.statusBefore.nilIfEmpty ?? accountStatus
            settings.statusSet = picked
        }
        if let status = picked ?? settings.statusBefore.nilIfEmpty {
            let account: Account? = await call("users/@me/settings", token: token, method: "PATCH", body: ["status": status])
            guard account?.status == status else {
                statusRetryAfter = .now + 30
                return
            }
            self.accountStatus = status
            statusRetryAfter = nil
        }
        if picked == nil { settings.statusSet = "" }
    }
}
