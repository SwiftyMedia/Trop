//
//  TVSignInView.swift
//  Trop
//
//  Created by 686udjie on 18/12/2026.
//

import SwiftUI
import UIKit

/// Signing in as a TV with a code entered on another device
struct TVSignInView: View {
    @Environment(SettingsStore.self) private var settings
    @State private var store = TVSignInStore.shared

    var body: some View {
        List {
            switch store.phase {
            case .signedOut:
                Section {
                    Button("Sign In with a Code") { store.start() }
                } footer: {
                    explanation
                }
            case .requestingCode:
                Section {
                    HStack {
                        ProgressView()
                        Text("Getting a code…")
                    }
                }
            case .waiting(let code, let url):
                waitingSection(code: code, url: url)
            case .signedIn:
                Section {
                    Label("Signed In", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(settings.accentColor)
                    Button("Sign Out", role: .destructive) { store.signOut() }
                } footer: {
                    explanation
                }
            }
            if let error = store.errorMessage {
                Section {
                    Text(error).foregroundStyle(.red)
                }
            }
        }
        .navigationTitle("TV Sign-In")
        .navigationBarTitleDisplayMode(.inline)
    }

    /// The sign-in page as people type it, such as www.google.com/device
    private static func address(of url: URL) -> String {
        guard let host = url.host() else { return url.absoluteString }
        return host + url.path()
    }

    private var explanation: Text {
        Text("""
        Trop also asks the YouTube TV app for each song and plays its stream when it sounds better. \
        A YouTube Premium account can get higher-quality audio this way.
        """)
    }

    private func waitingSection(code: String, url: URL) -> some View {
        Section {
            Text(code)
                .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            Button("Copy Code", systemImage: "doc.on.doc") { UIPasteboard.general.string = code }
            Link(destination: url) {
                Label("Open Sign-In Page", systemImage: "safari")
            }
            Button("Cancel", role: .cancel) { store.cancel() }
        } header: {
            Text("Waiting for You")
        } footer: {
            Text("Open \(Self.address(of: url)) on any device, sign in to your Google account, and enter this code.")
        }
    }
}
