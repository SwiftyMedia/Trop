//
//  PlayerComponents.swift
//  Trop
//
//  Created by 686udjie on 13/07/2026.
//

import SwiftUI
import AVKit

// MARK: - ProgressBar
struct ProgressBar: View {
    @Binding var progress: Float
    let accentColor: Color
    let isPlaying: Bool
    let onEditingChanged: (Bool) -> Void

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let elapsedWidth = max(0, min(width, width * CGFloat(progress)))

            ZStack(alignment: .leading) {
                // Remaining track (unwatched)
                Capsule()
                    .fill(.white.opacity(0.15))
                    .frame(height: 6)

                // Elapsed track (watched, marked)
                Capsule()
                    .fill(.white.opacity(0.8))
                    .frame(width: elapsedWidth, height: 6)
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        onEditingChanged(true)
                        let loc = value.location.x
                        let percent = max(0, min(1, loc / width))
                        progress = Float(percent)
                    }
                    .onEnded { _ in
                        onEditingChanged(false)
                    }
            )
        }
        .frame(height: 12)
    }
}

// MARK: - PlaybackControlsRow
struct PlayerPlayPauseButton: View {
    let isPlaying: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 42))
                .foregroundStyle(.white)
                .contentTransition(.symbolEffect(.replace))
        }
        .frame(width: 80, height: 80)
        .accessibilityLabel(isPlaying ? "Pause" : "Play")
    }
}

struct PlaybackControlsRow: View {
    let isPlaying: Bool
    let hasPrevious: Bool
    let hasNext: Bool

    let onPrevious: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void
    /// Podcast episodes add 15 s back / 30 s forward around play/pause
    var onSkip: ((TimeInterval) -> Void)?

    var body: some View {
        // Previous/next shrink to make room for the skip buttons
        let trackFont: Font = onSkip == nil ? .title : .title3
        HStack(spacing: 0) {
            controlButton(icon: "backward.fill", label: "Previous", font: trackFont, enabled: hasPrevious, action: onPrevious)

            if let onSkip {
                controlButton(icon: "gobackward.15", label: "Back 15 seconds") {
                    onSkip(-PlayerController.skipBackwardSeconds)
                }
            }

            PlayerPlayPauseButton(isPlaying: isPlaying, action: onPlayPause)
            .frame(maxWidth: .infinity)

            if let onSkip {
                controlButton(icon: "goforward.30", label: "Forward 30 seconds") {
                    onSkip(PlayerController.skipForwardSeconds)
                }
            }

            controlButton(icon: "forward.fill", label: "Next", font: trackFont, enabled: hasNext, action: onNext)
        }
        .padding(.horizontal, 24)
    }

    private func controlButton(
        icon: String,
        label: LocalizedStringKey,
        font: Font = .title,
        enabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(font)
                .foregroundStyle(.white)
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.3)
        .frame(maxWidth: .infinity)
        .accessibilityLabel(label)
    }
}

/// Speed picker for podcast episodes (0.5–3×, pitch kept)
struct PlaybackSpeedMenu: View {
    @Environment(SettingsStore.self) private var settings

    var body: some View {
        Menu {
            Picker("Playback Speed", selection: Binding(
                get: { settings.podcastPlaybackSpeed },
                set: { PlayerController.shared.setPodcastSpeed($0) }
            )) {
                ForEach(PlayerController.podcastSpeeds, id: \.self) { speed in
                    Text(Self.label(for: speed)).tag(speed)
                }
            }
        } label: {
            Text(Self.label(for: settings.podcastPlaybackSpeed))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Capsule().fill(.white.opacity(0.15)))
        }
        .accessibilityLabel("Playback Speed")
        .accessibilityValue(Self.label(for: settings.podcastPlaybackSpeed))
    }

    private static let formatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.minimumFractionDigits = 0
        formatter.maximumFractionDigits = 2
        return formatter
    }()

    private static func label(for speed: Double) -> String {
        (formatter.string(from: NSNumber(value: speed)) ?? "\(speed)") + "×"
    }
}

struct PlayerTransportAirPlayFooter: View {
    let isPlaying: Bool
    let hasPrevious: Bool
    let hasNext: Bool
    let onPrevious: () -> Void
    let onPlayPause: () -> Void
    let onNext: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PlaybackControlsRow(
                isPlaying: isPlaying,
                hasPrevious: hasPrevious,
                hasNext: hasNext,
                onPrevious: onPrevious,
                onPlayPause: onPlayPause,
                onNext: onNext
            )
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: isPlaying)

            HStack {
                Spacer()
                PlayerAirPlayControl()
                Spacer()
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.bottom, 16)
    }
}

// MARK: - SecondaryActionsRow
struct SecondaryActionsRow: View {
    @Binding var showQueue: Bool
    @Binding var isRepeatOn: Bool
    var showsSpeed = false

    var body: some View {
        HStack(spacing: 0) {
            PlayerAirPlayControl()
                .frame(maxWidth: .infinity)

            if showsSpeed {
                PlaybackSpeedMenu()
                    .frame(maxWidth: .infinity)
            }

            // Queue + Repeat stacked like Apple Music
            ZStack(alignment: .topTrailing) {
                Button {
                    showQueue.toggle()
                } label: {
                    Image(systemName: "list.bullet")
                        .font(.title3)
                        .foregroundStyle(showQueue ? .white : .white.opacity(0.7))
                        .padding(10)
                        .background(showQueue ? Circle().fill(.white.opacity(0.15)) : Circle().fill(.clear))
                }
                .accessibilityLabel("Queue")

                if !showQueue {
                    Button {
                        isRepeatOn.toggle()
                    } label: {
                        Image(systemName: isRepeatOn ? "repeat.1" : "repeat")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(isRepeatOn ? .white : .white.opacity(0.7))
                            .padding(4)
                    }
                    .offset(x: 2, y: -2)
                    .accessibilityLabel(isRepeatOn ? "Repeat one" : "Repeat all")
                }
            }
            .frame(maxWidth: .infinity)
        }
        .padding(.vertical, 16)
    }
}

/// Output button: a menu to play through AirPlay or on a Google Cast device
struct PlayerAirPlayControl: View {
    @State private var routePicker = AirPlayRoutePicker()
    private var cast: CastController { .shared }

    var body: some View {
        Menu {
            Button {
                routePicker.present()
            } label: {
                Label("AirPlay", systemImage: "airplayaudio")
            }
            Button {
                CastController.shared.presentPicker()
            } label: {
                // Google's Cast icon, as shipped in the Cast SDK
                Label {
                    if let device = cast.deviceName { Text(device) } else { Text("Google Cast") }
                } icon: {
                    Image(cast.isCasting ? "GoogleCastConnected" : "GoogleCast")
                }
            }
        } label: {
            Group {
                if cast.isCasting {
                    Image("GoogleCastConnected")
                        .frame(width: 24, height: 24)
                } else {
                    Image(systemName: "airplayaudio")
                        .font(.title3)
                }
            }
            .foregroundStyle(cast.isCasting ? .white : .white.opacity(0.7))
            .padding(10)
            .contentShape(Circle())
        }
        // The system picker needs a view on screen to present from
        .background(AirPlayButton(picker: routePicker.view).allowsHitTesting(false))
        .accessibilityLabel(cast.isCasting ? "Google Cast" : "AirPlay")
    }
}

/// Holds an AVRoutePickerView so a menu item can open the AirPlay picker
@MainActor
final class AirPlayRoutePicker {
    let view: AVRoutePickerView = {
        let picker = AVRoutePickerView()
        picker.tintColor = .clear
        picker.activeTintColor = .clear
        picker.prioritizesVideoDevices = false
        return picker
    }()

    /// Taps the picker's own button, as AVRoutePickerView has no call to open it; waits for the menu to close first
    func present() {
        Task { @MainActor [view] in
            try? await Task.sleep(for: .milliseconds(350))
            guard let control = Self.firstControl(in: view) else {
                Log.player.error("AirPlay picker has no button to tap")
                return
            }
            // iOS 26 wires the picker to the primary action; older systems to touch up
            let event: UIControl.Event = control.allControlEvents.contains(.primaryActionTriggered) ? .primaryActionTriggered : .touchUpInside
            control.sendActions(for: event)
        }
    }

    private static func firstControl(in view: UIView) -> UIControl? {
        for subview in view.subviews {
            if let control = subview as? UIControl { return control }
            if let control = firstControl(in: subview) { return control }
        }
        return nil
    }
}

// MARK: - AirPlayButton
struct AirPlayButton: UIViewRepresentable {
    let picker: AVRoutePickerView

    func makeUIView(context: UIViewRepresentableContext<Self>) -> AVRoutePickerView {
        picker
    }

    func updateUIView(_ uiView: AVRoutePickerView, context: UIViewRepresentableContext<Self>) {}
}
