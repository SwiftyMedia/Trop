//
//  DiscordSettingsView.swift
//  Trop
//

import AuthenticationServices
import SwiftUI

struct DiscordSettingsView: View {
    @Environment(\.webAuthenticationSession) private var browser
    @AppStorage("discordInfoDismissed") private var infoDismissed = false
    private var settings = DiscordSettings()
    private let manager = DiscordRpcManager.shared

    var body: some View {
        ThemedList {
            if !infoDismissed {
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        Label(
                            "You log in on Discord's own page. Trop keeps the login encrypted in your Keychain.",
                            systemImage: "info.circle"
                        )
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        Button("Dismiss") { infoDismissed = true }
                            .font(.footnote)
                    }
                }
            }

            Section("Account") {
                if manager.isLoggedIn {
                    profile
                } else {
                    loginRow
                }
                if let problem = manager.problem {
                    Text(problem.rawValue).font(.footnote).foregroundStyle(.red)
                }
            }

            Section("Options") {
                Toggle("Enable Discord RPC", isOn: settings.$isEnabled)
                Toggle("Advanced Mode", isOn: settings.$advancedMode)
            }

            if settings.advancedMode {
                Section("Presence") {
                    // Menu pickers only repaint their tint when rebuilt
                    HStack {
                        Picker("Activity Type", selection: settings.$activityType) {
                            Text("Playing").tag("0")
                            Text("Listening").tag("2")
                            Text("Watching").tag("3")
                            Text("Competing").tag("5")
                        }
                        .id(SettingsStore.shared.accentIdentity)
                        .transition(.identity)
                    }
                    TextSettingRow(title: "Activity Name", prompt: "Activity Name", whenEmpty: "Unknown Artist", text: settings.$activityName)
                    TextSettingRow(title: "State Template", prompt: "State Template", text: settings.$stateTemplate)
                    TextSettingRow(title: "Details Template", prompt: "Details Template", text: settings.$detailsTemplate)
                }

                Section("Buttons") {
                    Toggle("Button 1", isOn: settings.$button1Enabled)
                    if settings.button1Enabled {
                        TextSettingRow(title: "Label", prompt: "Button 1 Label", text: settings.$button1Label)
                        TextSettingRow(title: "URL", prompt: "Button 1 URL", text: settings.$button1Url)
                    }
                    Toggle("Button 2", isOn: settings.$button2Enabled)
                    if settings.button2Enabled {
                        TextSettingRow(title: "Label", prompt: "Button 2 Label", text: settings.$button2Label)
                        TextSettingRow(title: "URL", prompt: "Button 2 URL", text: settings.$button2Url)
                    }
                }

                Section {
                    HStack {
                        Picker("User Status", selection: settings.$userStatus) {
                            Text("Don't Change").tag("")
                            Text("Online").tag("online")
                            Text("Idle").tag("idle")
                            Text("DND").tag("dnd")
                        }
                        .id(SettingsStore.shared.accentIdentity)
                        .transition(.identity)
                    }
                } header: {
                    Text("Status")
                } footer: {
                    Text("While a song plays, this changes your status on all your devices.")
                }
            }

            Section("Preview") {
                RichPresencePreview()
            }
        }
        .navigationTitle("Discord")
        .navigationBarTitleDisplayMode(.inline)
        .task { await manager.loadUser() }
    }

    private var profile: some View {
        HStack(spacing: 14) {
            CachedAvatarView(url: manager.user?.avatarURL, size: 56)
            VStack(alignment: .leading, spacing: 2) {
                if let user = manager.user {
                    Text(user.name).font(.headline)
                    Text("@\(user.username)").font(.subheadline).foregroundStyle(.secondary)
                } else {
                    // The name can't load offline
                    Text("Logged in").font(.headline)
                }
            }
            Spacer()
            Button("Logout", role: .destructive) {
                Task { await manager.logOut() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(.red)
        }
        .padding(.vertical, 4)
    }

    private var loginRow: some View {
        HStack(spacing: 14) {
            Image(systemName: "person.crop.circle.badge.xmark")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Not logged in").font(.headline)
                Text("Connect to show listening activity").font(.caption).foregroundStyle(.secondary)
                if manager.isLoggingIn {
                    Text("Authorizing…").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if manager.isLoggingIn {
                ProgressView()
            } else {
                Button("Login") {
                    Task { await manager.logIn(with: browser) }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }
}

/// Shows a text setting and edits it in an alert
private struct TextSettingRow: View {
    let title: LocalizedStringKey
    let prompt: String
    var whenEmpty = ""
    @Binding var text: String
    @State private var isEditing = false

    var body: some View {
        Button {
            isEditing = true
        } label: {
            HStack {
                Text(title)
                Spacer()
                Text(text.nilIfEmpty ?? whenEmpty).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .textPrompt(prompt, isPresented: $isEditing, placeholder: prompt, text: $text)
    }
}

/// Shows the activity the way Discord does, with a made-up song when nothing plays
private struct RichPresencePreview: View {
    private var settings = DiscordSettings()

    var body: some View {
        let now = NowPlaying.shared
        let song = now.queueSongs.first { $0.videoId == now.videoId } ?? SongItem(
            videoId: "", title: "Song Title", artists: [YTArtist(name: "Artist Name", id: nil)], album: "Album",
            duration: 0, isExplicit: false
        )
        let duration = now.duration > 0 ? now.duration : 175
        let position = min(now.isPlaying ? now.currentTime : 5, duration)
        let activity = DiscordPresence.Activity(song: song, position: position, duration: duration, settings: settings)
        let tonalFill = Color.themed(\.tonalFill, else: Color(.tertiarySystemFill))

        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: "Listening to \(activity.name)").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
            HStack(alignment: .top, spacing: 14) {
                AsyncImageView(url: song.thumbnailUrl)
                    .frame(width: 86, height: 86)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 3) {
                    Text(activity.details ?? "").font(.system(size: 19, weight: .semibold))
                    Group {
                        Text(activity.state ?? "")
                        Text(song.album ?? "")
                    }
                    .font(.system(size: 15))
                    .foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .padding(.top, 2)
                Spacer(minLength: 0)
            }
            VStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(tonalFill)
                        Capsule().fill(.tint).frame(width: geo.size.width * max(position / duration, 0))
                            .overlay(Circle().fill(.tint).frame(width: 9, height: 9), alignment: .trailing)
                    }
                }
                .frame(height: 5)
                HStack {
                    Text(clock(position))
                    Spacer()
                    Text(clock(duration))
                }
                .font(.system(size: 13, design: .monospaced))
                .foregroundStyle(.secondary)
            }
            .padding(.top, 2)
            VStack(spacing: 10) {
                ForEach(Array((activity.buttons ?? []).enumerated()), id: \.offset) { _, label in
                    Text(label)
                        .font(.system(size: 15, weight: .medium))
                        .frame(maxWidth: .infinity).frame(height: 44)
                        .background(RoundedRectangle(cornerRadius: 22).fill(tonalFill))
                }
            }
            .padding(.top, 2)
        }
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 22).fill(Color.themed(\.groupedBackground, else: Color(.tertiarySystemGroupedBackground))))
        .overlay(RoundedRectangle(cornerRadius: 22).stroke(.primary.opacity(0.06), lineWidth: 1))
    }

    private func clock(_ seconds: TimeInterval) -> String {
        String(format: "%02d:%02d", Int(seconds) / 60, Int(seconds) % 60)
    }
}
