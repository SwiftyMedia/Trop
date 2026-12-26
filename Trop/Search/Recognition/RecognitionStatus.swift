//
//  RecognitionStatus.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import ActivityKit
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Shows song recognition in the Dynamic Island and on the Lock Screen while Trop isn't on screen
@MainActor
final class RecognitionStatus {
    private var activity: Activity<RecognitionActivity>?

    /// Only an app on screen may start a Live Activity, so this comes first; iOS keeps it hidden until the user leaves
    func start(limit: TimeInterval) {
        clear()
        do {
            activity = try Activity.request(
                attributes: RecognitionActivity(),
                content: ActivityContent(state: .listening(since: .now, isQuiet: false), staleDate: .now.addingTimeInterval(limit))
            )
        } catch {
            Log.recognition.error("Starting the Live Activity failed: \(error)")
        }
    }

    /// Opens the island once to say that nothing can be heard
    func update(isQuiet: Bool) async {
        guard let activity, case .listening(let start, let wasQuiet) = activity.content.state, isQuiet != wasQuiet else { return }
        let alert = AlertConfiguration(title: "Can't Hear Any Music", body: "Play it out loud, not in headphones.", sound: .default)
        await activity.update(
            ActivityContent(state: .listening(since: start, isQuiet: isQuiet), staleDate: activity.content.staleDate),
            alertConfiguration: isQuiet ? alert : nil
        )
    }

    func finish(with song: RecognizedSong) async {
        let state = RecognitionActivity.ContentState.matched(
            title: String(song.title.prefix(80)),
            artist: String(song.artist.prefix(80)),
            cover: UIApplication.shared.isAway ? await Self.tinyCover(song.coverUrl) : nil
        )
        await finish(state, title: "\(song.title)", body: "\(song.artist)")
    }

    func finish(with title: LocalizedStringResource) async {
        await finish(.ended(title: String(localized: title)), title: title, body: "")
    }

    /// Ends every Live Activity, including one left over from a launch that was cut short
    func clear() {
        activity = nil
        for activity in Activity<RecognitionActivity>.activities {
            Task { await activity.end(nil, dismissalPolicy: .immediate) }
        }
    }

    /// Opens the island with the outcome, unless the user is already looking at it in the app
    private func finish(_ state: RecognitionActivity.ContentState, title: LocalizedStringResource, body: LocalizedStringResource) async {
        guard let activity else { return }
        let content = ActivityContent(state: state, staleDate: nil)
        if UIApplication.shared.isAway {
            await activity.update(content, alertConfiguration: AlertConfiguration(title: title, body: body, sound: .default))
        }
        // Ending it closes the island, so leave time to read and tap it
        let deadline = ContinuousClock.now + .seconds(15)
        while UIApplication.shared.isAway, !Task.isCancelled, ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(250))
        }
        // The Lock Screen keeps the outcome a little longer
        await activity.end(content, dismissalPolicy: UIApplication.shared.isAway ? .after(.now.addingTimeInterval(600)) : .immediate)
    }

    /// The cover in at most 2 KB, as everything in a Live Activity has to fit in 4 KB
    private static func tinyCover(_ address: String?) async -> Data? {
        guard let address, let url = URL(string: address),
              let (data, _) = try? await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 3)),
              let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 120] as CFDictionary
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return nil }
        for quality in [0.5, 0.3, 0.15, 0.05] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            if CGImageDestinationFinalize(destination), output.length <= 2000 { return output as Data }
        }
        return nil
    }
}

extension UIApplication {
    var isAway: Bool { applicationState == .background }
}
