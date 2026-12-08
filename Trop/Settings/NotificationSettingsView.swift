//
//  NotificationSettingsView.swift
//  Trop
//
//  Created by 686udjie on 08/12/2026.
//

import SwiftUI
import UserNotifications

/// Which inbox entries also go out as system notifications
struct NotificationSettingsView: View {
    @Environment(\.settingsStore) private var settings
    @State private var showsNotificationsDenied = false
    /// iOS blocks Trop's notifications, whatever the toggles say
    @State private var isDenied = false

    var body: some View {
        List {
            if isDenied {
                Section {
                    Button("Open Settings", action: openNotificationSettings)
                } header: {
                    Text("Notifications Are Off")
                } footer: {
                    Text("Allow notifications for Trop in Settings to hear about new episodes and releases.")
                }
            }
            Section {
                SettingsToggleRow("New Episodes", icon: "mic", isOn: alertBinding(\.newEpisodeNotifications))
                SettingsToggleRow("New Releases", icon: "music.note", isOn: alertBinding(\.newReleaseNotifications))
            } footer: {
                Text("New episodes and releases show under the bell and send a notification. Turn one off to keep it to the bell.")
            }
        }
        .navigationTitle("Notifications")
        .navigationBarTitleDisplayMode(.inline)
        .miniPlayerTracksScroll()
        .task { await refreshAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshAuthorization() }
        }
        .alert("Notifications Are Off", isPresented: $showsNotificationsDenied) {
            Button("Open Settings", action: openNotificationSettings)
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Allow notifications for Trop in Settings to hear about new episodes and releases.")
        }
    }

    private func refreshAuthorization() async {
        isDenied = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus == .denied
    }

    private func openNotificationSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    /// Asks for permission when turned on; stays off if the user declines
    private func alertBinding(_ keyPath: ReferenceWritableKeyPath<SettingsStore, Bool>) -> Binding<Bool> {
        Binding(
            get: { settings[keyPath: keyPath] },
            set: { isOn in
                settings[keyPath: keyPath] = isOn
                guard isOn else { return }
                Task {
                    if await NotificationInbox.shared.requestAuthorization() { return }
                    settings[keyPath: keyPath] = false
                    showsNotificationsDenied = true
                }
            }
        )
    }
}
