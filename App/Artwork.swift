import FetchrCore
import ImageIO
import QuickLookThumbnailing
import SwiftUI

actor ArtworkCache {
    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 3
        return URLSession(configuration: config, delegate: ArtworkRedirects(), delegateQueue: nil)
    }()
    private let cache: NSCache<NSURL, CGImage> = {
        let cache = NSCache<NSURL, CGImage>()
        cache.countLimit = 120
        cache.totalCostLimit = 14 * 1_024 * 1_024
        return cache
    }()
    private var active = 0

    func image(_ url: URL) async -> CGImage? {
        guard url.isFileURL || url.scheme == "https" || url.scheme == "http" else { return nil }
        if let cached = cache.object(forKey: url as NSURL) { return cached }
        while active >= 3 {
            do { try await Task.sleep(for: .milliseconds(150)) } catch { return nil }
        }
        active += 1
        defer { active -= 1 }
        if url.isFileURL {
            let request = QLThumbnailGenerator.Request(
                fileAt: url, size: CGSize(width: 124, height: 74), scale: 2, representationTypes: .thumbnail
            )
            guard let image = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request).cgImage,
                  !Task.isCancelled else {
                QLThumbnailGenerator.shared.cancel(request)
                return nil
            }
            cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            return image
        }
        do {
            let (bytes, response) = try await session.bytes(from: url)
            let limit = 2_000_000
            guard let response = response as? HTTPURLResponse, response.statusCode == 200,
                  response.expectedContentLength <= limit else { return nil }
            var data = Data()
            for try await byte in bytes {
                guard data.count < limit else { return nil }
                data.append(byte)
            }
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 248
                  ] as CFDictionary) else { return nil }
            cache.setObject(image, forKey: url as NSURL, cost: image.bytesPerRow * image.height)
            return image
        } catch { return nil }
    }
}

private final class ArtworkRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let url = request.url
        completionHandler(url?.scheme == "https" || url?.scheme == "http" ? request : nil)
    }
}

struct ArtworkView: View {
    var url: URL?
    var duration: Double?
    let audio: Bool
    var cache: ArtworkCache
    var width: CGFloat = 88
    var height: CGFloat = 52
    @State private var image: CGImage?

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Group {
                if let image {
                    Image(decorative: image, scale: 2).resizable().scaledToFill()
                } else {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.quaternary.opacity(0.6))
                        .overlay {
                            Image(systemName: audio ? "waveform" : "film")
                                .font(.system(size: 17, weight: .medium))
                                .foregroundStyle(.secondary)
                        }
                }
            }
            .frame(width: width, height: height)
            if let duration, duration.isFinite, (0...Double(Int32.max)).contains(duration) {
                let seconds = Int(duration)
                Text(seconds >= 3_600
                     ? String(format: "%d:%02d:%02d", seconds / 3_600, seconds / 60 % 60, seconds % 60)
                     : String(format: "%d:%02d", seconds / 60, seconds % 60))
                    .font(.system(size: 9, weight: .semibold))
                    .monospacedDigit()
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.73), in: RoundedRectangle(cornerRadius: 4))
                    .foregroundStyle(.white)
                    .padding(4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityHidden(true)
        .task(id: url) {
            image = nil
            if let url {
                let fetched = await cache.image(url)
                if !Task.isCancelled { image = fetched }
            }
        }
    }
}
