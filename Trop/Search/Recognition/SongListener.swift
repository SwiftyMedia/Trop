//
//  SongListener.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import AVFoundation
import Synchronization

/// Records the microphone as the 16 kHz mono samples a fingerprint is made from
@MainActor
final class SongListener {
    enum Failure: Error {
        case noMicrophone
    }

    /// While set, the player leaves the audio session alone, as taking it back would cut off the microphone
    private(set) static var isOn = false

    /// The most a fingerprint is made from
    private static let window = 12

    private let engine = AVAudioEngine()
    private let sound = RecordedSound()
    private var input: AVAudioInputNode?

    func start() throws {
        Self.isOn = true
        let session = AVAudioSession.sharedInstance()
        // Mixing lets the song play in another app on this device, which would otherwise end the recording
        try session.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers, .defaultToSpeaker, .allowBluetoothA2DP])
        try session.setActive(true)
        try startEngine()
    }

    private func startEngine() throws {
        let input = engine.inputNode
        self.input = input
        let format = input.outputFormat(forBus: 0)
        // Installing a tap without an input format crashes
        guard format.sampleRate > 0, format.channelCount > 0, let recorder = SoundConverter(from: format, into: sound) else {
            throw Failure.noMicrophone
        }
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { @Sendable buffer, _ in
            recorder.append(buffer)
        }
        try engine.start()
    }

    func stop() {
        stopEngine()
        Self.isOn = false
    }

    private func stopEngine() {
        input?.removeTap(onBus: 0)
        engine.stop()
    }

    /// Leaves the sound to other apps until Trop plays again
    static func releaseSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            try session.setCategory(.playback, mode: .default, policy: .longFormAudio)
        } catch {
            Log.recognition.error("Releasing the audio session failed: \(error)")
        }
    }

    /// Waits until this much was recorded in all and returns the latest part; nil when stopped, cancelled or when a call took the microphone
    func samples(seconds: Int) async -> [Float]? {
        var recorded = sound.count
        var lastSound = ContinuousClock.now
        while sound.count < seconds * ShazamFingerprint.sampleRate {
            // Restarting the engine after `stop()` would crash
            guard Self.isOn, !Task.isCancelled, ContinuousClock.now - lastSound < .seconds(3) else { return nil }
            // Headphones or another app's sound can change the input, which stops the engine
            if !engine.isRunning, !restartEngine() { return nil }
            try? await Task.sleep(for: .milliseconds(100))
            if sound.count > recorded {
                recorded = sound.count
                lastSound = .now
            }
        }
        return sound.latest(Self.window * ShazamFingerprint.sampleRate)
    }

    private func restartEngine() -> Bool {
        stopEngine()
        do {
            try startEngine()
            return true
        } catch {
            Log.recognition.error("Restarting the microphone failed: \(error)")
            return false
        }
    }
}

/// Samples shared between the audio thread and the main actor
private final class RecordedSound: Sendable {
    private let samples = Mutex<[Float]>([])

    var count: Int { samples.withLock { $0.count } }

    func latest(_ limit: Int) -> [Float] { samples.withLock { Array($0.suffix(limit)) } }

    func append(_ new: UnsafeBufferPointer<Float>) { samples.withLock { $0.append(contentsOf: new) } }
}

/// Resamples microphone buffers; used only from the audio thread once recording starts
private final class SoundConverter: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let sound: RecordedSound

    init?(from input: AVAudioFormat, into sound: RecordedSound) {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(ShazamFingerprint.sampleRate), channels: 1),
              let converter = AVAudioConverter(from: input, to: format) else { return nil }
        self.converter = converter
        self.sound = sound
    }

    func append(_ buffer: AVAudioPCMBuffer) {
        let format = converter.outputFormat
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return }
        var isUsed = false
        converter.convert(to: output, error: nil) { _, status in
            status.pointee = isUsed ? .noDataNow : .haveData
            defer { isUsed = true }
            return isUsed ? nil : buffer
        }
        guard let channel = output.floatChannelData?[0] else { return }
        sound.append(UnsafeBufferPointer(start: channel, count: Int(output.frameLength)))
    }
}
