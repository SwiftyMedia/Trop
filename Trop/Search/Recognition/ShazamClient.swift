//
//  ShazamClient.swift
//  Trop
//
//  Created by 686udjie on 26/12/2026.
//

import Foundation

/// A song as Shazam names it
struct RecognizedSong: Equatable {
    let title: String
    let artist: String
    let coverUrl: String?

    var searchQuery: String { "\(title) \(artist)" }
}

/// Asks the servers behind the Shazam app; ShazamKit needs a paid developer account, which sideloaded copies don't have
enum ShazamClient {
    enum Failure: Error {
        case busy
        case badResponse(status: Int)
    }

    private struct Response: Decodable {
        struct Track: Decodable {
            let title: String
            let subtitle: String
            let images: Images?
        }

        struct Images: Decodable {
            let coverart: String?
        }

        let track: Track?
    }

    /// The song in 16 kHz mono samples, or nil when Shazam doesn't know it
    static func recognize(_ samples: [Float]) async throws -> RecognizedSong? {
        let fingerprint = await Task.detached(priority: .userInitiated) { ShazamFingerprint.make(from: samples) }.value
        guard let fingerprint, let request = try request(for: fingerprint, sampleCount: samples.count) else { return nil }
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status != 429 else { throw Failure.busy }
        guard status == 200 else { throw Failure.badResponse(status: status) }
        guard let track = try JSONDecoder().decode(Response.self, from: data).track else { return nil }
        return RecognizedSong(
            title: track.title,
            artist: track.subtitle,
            coverUrl: track.images?.coverart
        )
    }

    private static func request(for fingerprint: Data, sampleCount: Int) throws -> URLRequest? {
        // Fresh ids each time, so requests can't be tied to one person
        let path = "https://amp.shazam.com/discovery/v5/en/US/android/-/tag/\(UUID().uuidString)/\(UUID().uuidString)"
        guard let url = URL(string: path + "?sync=true&webv3=true&sampling=true&shazamapiversion=v3&video=v3") else { return nil }
        let now = Int(Date().timeIntervalSince1970 * 1000)
        let signature: [String: Any] = [
            "uri": "data:audio/vnd.shazam.sig;base64," + fingerprint.base64EncodedString(),
            "samplems": sampleCount * 1000 / ShazamFingerprint.sampleRate,
            "timestamp": now
        ]
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["signature": signature, "timestamp": now, "timezone": "UTC"] as [String: Any]
        )
        return request
    }
}
