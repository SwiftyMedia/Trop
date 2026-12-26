//
//  AudioExcerpt.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Foundation
import Libmpv

/// Decodes part of a song to mono samples with mpv, so any stream or file the player opens can be analysed
enum AudioExcerpt {
    private static let queue = DispatchQueue(label: "com.686udjie.Trop.audioExcerpt", qos: .utility)
    private static let timeout: TimeInterval = 30

    static func samples(url: String, start: TimeInterval, length: TimeInterval, sampleRate: Double) async -> [Float]? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: decode(url: url, start: start, length: length, sampleRate: sampleRate))
            }
        }
    }

    private static func decode(url: String, start: TimeInterval, length: TimeInterval, sampleRate: Double) -> [Float]? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("excerpt-\(UUID().uuidString).pcm")
        defer { try? FileManager.default.removeItem(at: file) }
        guard write(url: url, start: start, length: length, sampleRate: sampleRate, to: file),
              let data = try? Data(contentsOf: file)
        else { return nil }
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        guard start == 0 else { return samples }
        // AAC drops its first frame, so a song decoded from 0 starts a few ms late
        let missing = Int(length * sampleRate) - samples.count
        return (1...Int(sampleRate / 10)).contains(missing) ? [Float](repeating: 0, count: missing) + samples : samples
    }

    private static func write(
        url: String, start: TimeInterval, length: TimeInterval, sampleRate: Double, to file: URL
    ) -> Bool {
        guard let mpv = mpv_create() else {
            Log.crossfade.error("Excerpt mpv_create failed")
            return false
        }
        defer { mpv_terminate_destroy(mpv) }

        // The pcm output writes to a file as fast as it decodes and leaves the audio session alone
        let options = [
            "vo": "null", "vid": "no", "audio-display": "no", "msg-level": "all=error", "hwdec": "no",
            "ao": "pcm", "ao-pcm-file": file.path, "ao-pcm-waveheader": "no",
            "audio-format": "float", "audio-channels": "mono", "audio-samplerate": String(Int(sampleRate)),
            "start": String(format: "%.3f", start), "length": String(format: "%.3f", length), "hr-seek": "yes",
            // Read only what the excerpt needs
            "cache": "no"
        ]
        for (name, value) in options where mpv_set_option_string(mpv, name, value) < 0 {
            Log.crossfade.error("Excerpt option \(name) failed")
            return false
        }
        guard mpv_initialize(mpv) >= 0 else {
            Log.crossfade.error("Excerpt mpv_initialize failed")
            return false
        }
        PlayerController.applyPostInitProperties(mpv)
        return ["loadfile", url].withUnsafeCArg { mpv_command(mpv, $0) } >= 0 && waitForEnd(mpv)
    }

    private static func waitForEnd(_ mpv: OpaquePointer) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            guard let event = mpv_wait_event(mpv, 1) else { continue }
            switch event.pointee.event_id {
            case MPV_EVENT_END_FILE:
                let reason = event.pointee.data?.load(as: mpv_event_end_file.self).reason
                if reason != MPV_END_FILE_REASON_EOF { Log.crossfade.error("Excerpt failed to open or play") }
                return reason == MPV_END_FILE_REASON_EOF
            case MPV_EVENT_SHUTDOWN:
                return false
            default:
                break
            }
        }
        Log.crossfade.error("Excerpt timed out")
        return false
    }
}
