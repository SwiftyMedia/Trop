//
//  SessionCookiesView.swift
//  Trop
//
//  Created by 686udjie on 30/11/2026.
//

import SwiftUI

struct SessionCookiesView: View {
    @State private var cookieString: String?
    @State private var didLoad = false
    @State private var copied = false

    private let cookieStore = CookieStore()

    var body: some View {
        List {
            Section {
                if let cookieString, !cookieString.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(cookieString)
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        Button {
                            UIPasteboard.general.string = cookieString
                            copied = true
                            Task {
                                try? await Task.sleep(nanoseconds: 1_500_000_000)
                                copied = false
                            }
                        } label: {
                            Label(copied ? "Copied" : "Copy Cookies", systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(.vertical, 4)
                } else if didLoad {
                    Text("No active session. Sign in first.")
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView()
                }
            } header: {
                Text("Session Cookies")
            } footer: {
                Text("The raw cookie string for the signed-in YouTube session. Treat it like a password — anyone with it can use your account.")
            }
        }
        .navigationTitle("Session")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
        .task {
            cookieString = await cookieStore.cookieString()
            didLoad = true
        }
    }
}
