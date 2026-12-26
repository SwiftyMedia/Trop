//
//  LoudnessCurve.swift
//  Trop
//
//  Created by 686udjie on 16/12/2026.
//

import Foundation

/// Loudness over time, measured as in ITU-R BS.1770-5: K-weighted power in 400 ms blocks, one every 100 ms
struct LoudnessCurve: Sendable {
    static let blockLength: TimeInterval = 0.4
    static let hop: TimeInterval = 0.1
    /// Blocks quieter than this count as silence (BS.1770 absolute gate)
    static let silencePower = power(ofLoudness: -70)

    /// Where the first block starts in the song
    let startTime: TimeInterval
    /// Mean square of each block
    let powers: [Double]

    init(samples: [Float], sampleRate: Double, startTime: TimeInterval) {
        self.startTime = startTime
        let hopLength = Int(sampleRate * Self.hop)
        let hopsPerBlock = Int((Self.blockLength / Self.hop).rounded())
        guard hopLength > 0 else {
            powers = []
            return
        }

        var shelf = Biquad.highShelf(sampleRate: sampleRate)
        var highPass = Biquad.highPass(sampleRate: sampleRate)
        var hopEnergies: [Double] = []
        hopEnergies.reserveCapacity(samples.count / hopLength)
        var energy = 0 as Double
        for (index, sample) in samples.enumerated() {
            let weighted = highPass.process(shelf.process(Double(sample)))
            energy += weighted * weighted
            if (index + 1) % hopLength == 0 {
                hopEnergies.append(energy)
                energy = 0
            }
        }

        let blockSamples = Double(hopLength * hopsPerBlock)
        powers = hopEnergies.count < hopsPerBlock ? [] : (0...(hopEnergies.count - hopsPerBlock)).map { first in
            hopEnergies[first..<(first + hopsPerBlock)].reduce(0, +) / blockSamples
        }
    }

    /// Middle of a block, the time its level stands for
    func centerTime(ofBlock index: Int) -> TimeInterval {
        startTime + Double(index) * Self.hop + Self.blockLength / 2
    }

    /// Power of the gated loudness: the mean of the blocks above silence and within 10 LU of their own mean
    func gatedPower(in range: Range<Int>? = nil) -> Double? {
        let audible = powers[range ?? powers.indices].filter { $0 > Self.silencePower }
        guard !audible.isEmpty else { return nil }
        let threshold = audible.reduce(0, +) / Double(audible.count) * Self.ratio(decibels: -10)
        let foreground = audible.filter { $0 > threshold }
        guard !foreground.isEmpty else { return nil }
        return foreground.reduce(0, +) / Double(foreground.count)
    }

    static func ratio(decibels: Double) -> Double {
        pow(10, decibels / 10)
    }

    /// Inverse of BS.1770's loudness = −0.691 + 10·log10(power)
    private static func power(ofLoudness loudness: Double) -> Double {
        ratio(decibels: loudness + 0.691)
    }
}

/// Second-order filter for the K-weighting; BS.1770 lists 48 kHz coefficients only, these are the same
/// analog filters solved for any sample rate, with libebur128's constants
private struct Biquad {
    let b0: Double, b1: Double, b2: Double, a1: Double, a2: Double
    var x1 = 0 as Double, x2 = 0 as Double, y1 = 0 as Double, y2 = 0 as Double

    /// Boost above about 1.7 kHz for the acoustics of the head
    static func highShelf(sampleRate: Double) -> Biquad {
        let quality = 0.7071752369554196
        let k = tan(.pi * 1681.974450955533 / sampleRate)
        let high = pow(10, 3.999843853973347 / 20)
        let band = pow(high, 0.4996667741545416)
        let a0 = 1 + k / quality + k * k
        return Biquad(
            b0: (high + band * k / quality + k * k) / a0,
            b1: 2 * (k * k - high) / a0,
            b2: (high - band * k / quality + k * k) / a0,
            a1: 2 * (k * k - 1) / a0,
            a2: (1 - k / quality + k * k) / a0
        )
    }

    /// Cut below about 38 Hz, where hearing is weak
    static func highPass(sampleRate: Double) -> Biquad {
        let quality = 0.5003270373238773
        let k = tan(.pi * 38.13547087602444 / sampleRate)
        let a0 = 1 + k / quality + k * k
        return Biquad(b0: 1, b1: -2, b2: 1, a1: 2 * (k * k - 1) / a0, a2: (1 - k / quality + k * k) / a0)
    }

    mutating func process(_ x: Double) -> Double {
        let y = b0 * x + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
        (x2, x1, y2, y1) = (x1, x, y1, y)
        return y
    }
}
