//
//  OnsetEnvelope.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Accelerate
import Foundation

/// How strongly new sounds start at each instant, from Ellis, "Beat Tracking by Dynamic Programming" (2007), §3.1:
/// rises in level, in dB, summed over 40 mel bands
struct OnsetEnvelope: Sendable {
    static let sampleRate: Double = 16_000
    /// 4 ms between frames
    static let hopLength = 64
    static var hop: TimeInterval { Double(hopLength) / sampleRate }
    /// Frames are timed at the middle of their window
    static var firstFrameTime: TimeInterval { Double(windowLength) / 2 / sampleRate }
    /// 32 ms windows
    private static let log2Window = 9
    private static let windowLength = 1 << log2Window
    private static let bandCount = 40
    /// Upper edge of the band used to tell strong beats from weak ones
    private static let lowBandLimit: Double = 1500

    /// Zero mean, unit standard deviation
    let strengths: [Float]
    /// Power below 1.5 kHz in each frame
    let lowPowers: [Float]

    init?(samples: ArraySlice<Float>) {
        let length = Self.windowLength
        let frameCount = samples.count < length ? 0 : (samples.count - length) / Self.hopLength + 1
        guard frameCount > 1,
              let fft = vDSP.FFT(log2n: vDSP_Length(Self.log2Window), radix: .radix2, ofType: DSPSplitComplex.self)
        else { return nil }

        let window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: length, isHalfWindow: false)
        let filters = Self.melFilters()
        let binCount = length / 2
        let lowBinCount = Int(Self.lowBandLimit / Self.sampleRate * Double(length))
        var bands = [Float](repeating: 0, count: frameCount * Self.bandCount)
        var lowPowers = [Float](repeating: 0, count: frameCount)
        var real = [Float](repeating: 0, count: binCount)
        var imaginary = [Float](repeating: 0, count: binCount)

        for frame in 0..<frameCount {
            let first = samples.startIndex + frame * Self.hopLength
            let windowed = vDSP.multiply(samples[first..<(first + length)], window)
            let powers = Self.powerSpectrum(of: windowed, fft: fft, real: &real, imaginary: &imaginary)
            lowPowers[frame] = vDSP.sum(powers[0..<lowBinCount])
            for (band, filter) in filters.enumerated() {
                let bins = filter.firstBin..<(filter.firstBin + filter.weights.count)
                bands[frame * Self.bandCount + band] = vDSP.dot(powers[bins], filter.weights)
            }
        }
        guard let strengths = Self.strengths(ofBands: bands, frameCount: frameCount) else { return nil }
        self.strengths = strengths
        self.lowPowers = lowPowers
    }

    // MARK: - Spectrum

    private static func powerSpectrum(
        of frame: [Float], fft: vDSP.FFT<DSPSplitComplex>, real: inout [Float], imaginary: inout [Float]
    ) -> [Float] {
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                guard let realBase = real.baseAddress, let imaginaryBase = imaginary.baseAddress else { return [] }
                var split = DSPSplitComplex(realp: realBase, imagp: imaginaryBase)
                frame.withUnsafeBytes { bytes in
                    let pairs = bytes.bindMemory(to: DSPComplex.self)
                    guard let base = pairs.baseAddress else { return }
                    vDSP_ctoz(base, 2, &split, 1, vDSP_Length(real.count))
                }
                fft.forward(input: split, output: &split)
                // The first imaginary slot packs the Nyquist bin
                imaginary[0] = 0
                var powers = [Float](repeating: 0, count: real.count)
                vDSP.squareMagnitudes(split, result: &powers)
                return powers
            }
        }
    }

    private struct MelFilter {
        let firstBin: Int
        let weights: [Float]
    }

    /// Triangular bands evenly spaced on the mel scale, mel = 2595·log10(1 + f/700)
    private static func melFilters() -> [MelFilter] {
        let nyquist = sampleRate / 2
        let topMel = 2595 * log10(1 + nyquist / 700)
        let edges = (0...(bandCount + 1)).map { index in
            700 * (pow(10, topMel * Double(index) / Double(bandCount + 1) / 2595) - 1)
        }
        let binWidth = sampleRate / Double(windowLength)
        return (0..<bandCount).map { band in
            let (low, center, high) = (edges[band], edges[band + 1], edges[band + 2])
            let firstBin = Int((low / binWidth).rounded(.up))
            let lastBin = max(firstBin, min(windowLength / 2 - 1, Int(high / binWidth)))
            let weights = (firstBin...lastBin).map { bin -> Float in
                let frequency = Double(bin) * binWidth
                return Float(max(0, min((frequency - low) / (center - low), (high - frequency) / (high - center))))
            }
            return MelFilter(firstBin: firstBin, weights: weights)
        }
    }

    // MARK: - Onsets

    private static func strengths(ofBands bands: [Float], frameCount: Int) -> [Float]? {
        // dB, floored 80 dB under the loudest band so noise in near silence doesn't count as onsets
        let floor = vDSP.maximum(bands) * 1e-8
        guard floor > 0 else { return nil }
        let levels = vDSP.powerToDecibels(vDSP.threshold(bands, to: floor, with: .clampToThreshold), zeroReference: 1)

        var rises = [Float](repeating: 0, count: frameCount)
        for frame in 1..<frameCount {
            let current = levels[(frame * bandCount)..<((frame + 1) * bandCount)]
            let previous = levels[((frame - 1) * bandCount)..<(frame * bandCount)]
            let difference = vDSP.subtract(current, previous)
            rises[frame] = vDSP.sum(vDSP.threshold(difference, to: 0, with: .clampToThreshold))
        }

        // 0.4 Hz high-pass
        var filtered = [Float](repeating: 0, count: frameCount)
        for frame in 1..<frameCount {
            filtered[frame] = rises[frame] - rises[frame - 1] + 0.99 * filtered[frame - 1]
        }

        // Gaussian about 20 ms wide
        let halfWidth = 5
        let deviation = 0.01 / hop
        let kernel = (-halfWidth...halfWidth).map { Float(exp(-0.5 * pow(Double($0) / deviation, 2))) }
        let padding = [Float](repeating: 0, count: halfWidth)
        let smoothed = vDSP.convolve(padding + filtered + padding, withKernel: kernel)

        let deviationOfAll = vDSP.standardDeviation(smoothed)
        guard deviationOfAll > 0 else { return nil }
        return vDSP.divide(vDSP.add(-vDSP.mean(smoothed), smoothed), deviationOfAll)
    }
}
