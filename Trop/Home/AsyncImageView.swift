//
//  AsyncImageView.swift
//  Trop
//
//  Created by 686udjie on 01/07/2026.
//

import Nuke
import SwiftUI

struct AsyncImageView: View {
    let url: String?
    var contentMode: ContentMode = .fill
    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: UIImage?

    var body: some View {
        GeometryReader { geometry in
            Group {
                // A cover already in memory draws at once, with no placeholder or fade
                if let image = loadedImage ?? memoryCachedImage(for: geometry.size) {
                    Image(uiImage: image)
                        .resizable()
                        .aspectRatio(contentMode: contentMode)
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .center)
                        .clipped()
                } else {
                    placeholderView
                }
            }
            .task(id: url) {
                await loadImage(targetSize: geometry.size)
            }
        }
    }

    private func loadImage(targetSize: CGSize) async {
        guard let request = request(for: targetSize) else {
            loadedImage = nil
            return
        }
        do {
            let image = try await ImagePipeline.shared.image(for: request)
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                loadedImage = image
            }
        } catch {
            guard !Task.isCancelled else { return }
            loadedImage = nil
        }
    }

    private func memoryCachedImage(for targetSize: CGSize) -> UIImage? {
        guard let request = request(for: targetSize) else { return nil }
        return ImagePipeline.shared.cache.cachedImage(for: request, caches: .memory)?.image
    }

    private func request(for targetSize: CGSize) -> ImageRequest? {
        guard let urlString = url else { return nil }
        let scale = displayScale
        // Prevent zero-size layout passes from causing degenerate image cache requests.
        let minPixels: CGFloat = 120 * scale
        let displaySize = CGSize(
            width: max(targetSize.width * scale, minPixels),
            height: max(targetSize.height * scale, minPixels)
        )
        // Request the ladder rung covering this surface (BitChord-style),
        // so rows, cards and headers each share one cache entry.
        let rung = ArtworkURLs.rung(for: max(displaySize.width, displaySize.height))
        guard let url = URL(string: normalizeThumbnailURL(urlString, pixels: rung)) else { return nil }
        guard contentMode == .fill else { return ImageRequest(url: url) }
        return ImageRequest(url: url, processors: [.resize(size: displaySize, unit: .pixels, contentMode: .aspectFill)])
    }

    private var placeholderView: some View {
        Image(systemName: "music.note")
            .resizable()
            .scaledToFit()
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.themed(\.fill, else: Color(.systemGray6)))
    }
}

private func normalizeThumbnailURL(_ urlString: String, pixels: Int) -> String {
    var url = urlString

    url = url.replacingOccurrences(of: "(?<=[sh]\\d+)-c", with: "", options: .regularExpression)

    if url.contains("googleusercontent.com") || url.contains("ggpht.com") {
        if let match = try? NSRegularExpression(pattern: "w(\\d+)-h(\\d+)"),
           let result = match.firstMatch(in: url, range: NSRange(url.startIndex..., in: url)),
           let wRange = Range(result.range(at: 1), in: url),
           let hRange = Range(result.range(at: 2), in: url),
           let w = Int(url[wRange]),
           let h = Int(url[hRange]) {
            let size = "w\(pixels)-h\(pixels)"
            if size != "w\(w)-h\(h)" {
                url = url.replacingOccurrences(of: "w\(w)-h\(h)", with: size)
            }
        } else if let base = url.split(separator: "=").first {
            // Bare CDN URL with no size params: pin an explicit size instead
            // of trusting the server default.
            url = String(base) + "=w\(pixels)-h\(pixels)"
        }
    }

    return url
}
