//
//  TVSignInStore.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import Foundation
import Observation
import SwiftyTube

/// The TV sign-in: its tokens live in the keychain, and stream resolution asks it for a current access token
@MainActor
@Observable
final class TVSignInStore {
    static let shared = TVSignInStore()

    enum Phase: Equatable {
        case signedOut
        case requestingCode
        case waiting(code: String, url: URL)
        case signedIn
    }

    private(set) var phase: Phase = .signedOut
    private(set) var errorMessage: String?

    @ObservationIgnored private var tokens: TVSignIn.Tokens?
    @ObservationIgnored private var waitTask: Task<Void, Never>?
    @ObservationIgnored private var refreshTask: Task<TVSignIn.Tokens?, Never>?
    @ObservationIgnored private var restoring: Task<Void, Never>?
    @ObservationIgnored private let signIn = TVSignIn()
    @ObservationIgnored private let keychain = KeychainStorage()
    private static let keychainKey = "tvSignInTokens"

    private init() {
        restoring = Task { await restore() }
    }

    /// Asks for a code and waits for the user to enter it
    func start() {
        waitTask?.cancel()
        errorMessage = nil
        phase = .requestingCode
        waitTask = Task {
            do {
                let code = try await signIn.requestCode()
                try Task.checkCancellation()
                phase = .waiting(code: code.userCode, url: code.verificationURL)
                let tokens = try await signIn.waitForTokens(code)
                keep(tokens)
                // Streams cached for an earlier TV account aren't this one's
                await StreamCache.shared.removeSignedInStreams()
                phase = .signedIn
                Log.tvSignIn.info("Signed in")
            } catch {
                // A cancelled wait leaves the screen to cancel() or the next start()
                guard !Task.isCancelled else { return }
                Log.tvSignIn.error("Sign-in failed: \(error)")
                errorMessage = error.localizedDescription
                phase = .signedOut
            }
        }
    }

    func cancel() {
        waitTask?.cancel()
        waitTask = nil
        phase = tokens == nil ? .signedOut : .signedIn
    }

    func signOut() {
        guard let tokens else { return }
        forget()
        Task { await signIn.revoke(tokens) }
    }

    /// A current access token, refreshed shortly before it expires; nil when signed out
    func accessToken() async -> String? {
        // The first song after launch can ask before the keychain has been read
        await restoring?.value
        guard let tokens else { return nil }
        if !tokens.isExpiring() { return tokens.accessToken }
        if let refreshTask { return await refreshTask.value?.accessToken }
        let task = Task { () -> TVSignIn.Tokens? in
            do {
                let fresh = try await signIn.refresh(tokens)
                // A sign-out or a new sign-in while this was in flight wins
                guard self.tokens?.refreshToken == tokens.refreshToken else { return nil }
                keep(fresh)
                return fresh
            } catch TVSignIn.Failure.signedOut {
                guard self.tokens?.refreshToken == tokens.refreshToken else { return nil }
                Log.tvSignIn.notice("Google ended the TV sign-in")
                forget()
                return nil
            } catch {
                Log.tvSignIn.error("Refreshing the TV sign-in failed: \(error)")
                return nil
            }
        }
        refreshTask = task
        defer { if refreshTask == task { refreshTask = nil } }
        return await task.value?.accessToken
    }

    private func restore() async {
        guard let stored: TVSignIn.Tokens = try? await keychain.load(for: Self.keychainKey) else { return }
        tokens = stored
        if phase == .signedOut { phase = .signedIn }
    }

    private func keep(_ fresh: TVSignIn.Tokens) {
        tokens = fresh
        do {
            try keychain.save(fresh, for: Self.keychainKey)
        } catch {
            Log.tvSignIn.error("Saving the TV sign-in failed: \(error)")
        }
    }

    private func forget() {
        refreshTask?.cancel()
        refreshTask = nil
        tokens = nil
        try? keychain.delete(for: Self.keychainKey)
        phase = .signedOut
        Task { await StreamCache.shared.removeSignedInStreams() }
    }
}
