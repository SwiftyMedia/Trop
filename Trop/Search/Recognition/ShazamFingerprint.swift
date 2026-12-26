//
//  ShazamFingerprint.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Accelerate
import Foundation

/// Ported from SongRec (GPLv3): https://github.com/marin-m/SongRec
enum ShazamFingerprint {
    static let sampleRate = 16_000

    private static let hop = 128
    private static let window = 2048
    private static let bins = 1025
    /// Passes a peak needs after it, so its neighbours are complete
    private static let lookahead = 46

    private struct Peak {
        let pass: Int
        let magnitude: UInt16
        let bin: UInt16
    }

    /// The fingerprint of 16 kHz mono samples (-1...1), or nil when they are too short to hold one
    static func make(from samples: [Float]) -> Data? {
        let passes = samples.count / hop
        guard passes >= lookahead, let power = powerSpectra(of: samples, passes: passes) else { return nil }
        let bands = peaks(in: power, spread: spreadPeaks(power, passes: passes), passes: passes)
        return encode(bands, sampleCount: samples.count)
    }

    // MARK: - Spectra

    /// One row of `bins` powers per 128 new samples, each over the latest 2048
    private static func powerSpectra(of samples: [Float], passes: Int) -> [Float]? {
        guard let dft = vDSP_DFT_zrop_CreateSetup(nil, vDSP_Length(window), .FORWARD) else { return nil }
        defer { vDSP_DFT_DestroySetup(dft) }
        let half = window / 2
        let hann = (0..<window).map { Float(0.5 * (1 - cos(2 * Double.pi * Double($0 + 1) / Double(window + 1)))) }
        // Silence before the start fills the first windows; Shazam works in 16-bit steps
        let padded = [Float](repeating: 0, count: window - hop)
            + samples.map { (max(-1, min(1, $0)) * Float(Int16.max)).rounded(.towardZero) }

        var power = [Float](repeating: 0, count: passes * bins)
        var frame = [Float](repeating: 0, count: window)
        var evens = [Float](repeating: 0, count: half)
        var odds = evens
        var real = evens
        var imaginary = evens
        for pass in 0..<passes {
            let start = pass * hop
            vDSP.multiply(padded[start..<start + window], hann, result: &frame)
            for index in 0..<half {
                evens[index] = frame[2 * index]
                odds[index] = frame[2 * index + 1]
            }
            vDSP_DFT_Execute(dft, evens, odds, &real, &imaginary)
            let row = pass * bins
            // The real transform comes out doubled, with the last bin packed into the first imaginary part
            let scale = Float(1 << 17) * 4
            power[row] = real[0] * real[0] / scale
            power[row + half] = imaginary[0] * imaginary[0] / scale
            for bin in 1..<half {
                power[row + bin] = (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]) / scale
            }
        }
        return power
    }

    /// Spreads each value over its neighbours in pitch and time, as the bar a peak has to clear
    private static func spreadPeaks(_ power: [Float], passes: Int) -> [Float] {
        var spread = power
        spread.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for pass in 0..<passes {
                let row = base + pass * bins
                for bin in 0..<bins - 2 {
                    row[bin] = max(row[bin], row[bin + 1], row[bin + 2])
                }
                for back in [1, 3, 6] where pass >= back {
                    let earlier = row - back * bins
                    vDSP_vmax(earlier, 1, row, 1, earlier, 1, vDSP_Length(bins))
                }
            }
        }
        return spread
    }

    // MARK: - Peaks

    /// Peaks louder than everything around them, in four pitch bands
    private static func peaks(in power: [Float], spread: [Float], passes: Int) -> [[Peak]] {
        var bands = [[Peak]](repeating: [], count: 4)
        let nearbyBins = [-10, -7, -4, -3, 1, 2, 5, 8]
        let nearbyPasses = [-45, -38, -31, -24, -17, -10, -7, 1, 4, 11, 18, 25, 32, 39]
        for pass in 0...(passes - lookahead) {
            let row = pass * bins
            for bin in 10...1014 {
                let value = power[row + bin]
                guard value >= 1 / 64 else { continue }
                // Three passes earlier, or silence before the start
                func earlier(_ bin: Int) -> Float { pass >= 3 ? spread[row - 3 * bins + bin] : 0 }
                guard value >= earlier(bin - 1), nearbyBins.allSatisfy({ value > earlier(bin + $0) }) else { continue }
                guard nearbyPasses.allSatisfy({ pass + $0 < 0 || value > spread[row + $0 * bins + bin - 1] }) else { continue }

                let magnitude = loudness(value)
                let before = loudness(power[row + bin - 1])
                let after = loudness(power[row + bin + 1])
                let sharpness = magnitude * 2 - before - after
                guard sharpness > 0 else { continue }
                let exactBin = bin * 64 + Int((after - before) * 32 / sharpness)
                let band: Int
                switch Int(Double(exactBin) * Double(sampleRate) / 2 / 1024 / 64) {
                case 250..<520: band = 0
                case 520..<1450: band = 1
                case 1450..<3500: band = 2
                case 3500...5500: band = 3
                default: continue
                }
                bands[band].append(Peak(pass: pass, magnitude: UInt16(clamping: Int(magnitude)), bin: UInt16(clamping: exactBin)))
            }
        }
        return bands
    }

    private static func loudness(_ power: Float) -> Float {
        max(log(power), 1 / 64) * 1477.3 + 6144
    }

    // MARK: - Encoding

    private static func encode(_ bands: [[Peak]], sampleCount: Int) -> Data {
        var body = Data()
        for (index, peaks) in bands.enumerated() where !peaks.isEmpty {
            var list = Data()
            var lastPass = 0
            for peak in peaks {
                // One byte holds the distance to the last peak; 255 announces a full pass number instead
                if peak.pass - lastPass >= 255 {
                    list.append(255)
                    list.append(littleEndian: UInt32(peak.pass))
                    lastPass = peak.pass
                }
                list.append(UInt8(peak.pass - lastPass))
                list.append(littleEndian: peak.magnitude)
                list.append(littleEndian: peak.bin)
                lastPass = peak.pass
            }
            body.append(littleEndian: UInt32(0x6003_0040 + index))
            body.append(littleEndian: UInt32(list.count))
            body.append(list)
            body.append(Data(count: (4 - list.count % 4) % 4))
        }

        let size = UInt32(body.count + 8)
        var content = Data()
        content.append(littleEndian: size)
        content.append(littleEndian: UInt32(0x9411_9c00))
        content.append(Data(count: 12))
        // Sample rate 3 means 16 kHz
        content.append(littleEndian: UInt32(3 << 27))
        content.append(Data(count: 8))
        content.append(littleEndian: UInt32(sampleCount + sampleRate * 24 / 100))
        content.append(littleEndian: UInt32((15 << 19) + 0x40000))
        content.append(littleEndian: UInt32(0x4000_0000))
        content.append(littleEndian: size)
        content.append(body)

        var fingerprint = Data()
        fingerprint.append(littleEndian: UInt32(0xcafe_2580))
        fingerprint.append(littleEndian: crc32(content))
        fingerprint.append(content)
        return fingerprint
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(~UInt32(0)) { crc, byte in
            (0..<8).reduce(crc ^ UInt32(byte)) { value, _ in
                (value >> 1) ^ (value & 1 == 1 ? 0xedb8_8320 : 0)
            }
        }
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
