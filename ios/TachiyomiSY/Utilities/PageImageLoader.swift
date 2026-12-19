import SwiftUI
import UIKit
import ImageIO

/// Loads and caches reader pages and covers. Handles remote URLs, local files and
/// entries inside CBZ/ZIP archives. Not main-actor isolated: decoding and network
/// work run off the main thread.
final class PageImageLoader {
    static let shared = PageImageLoader()

    private let cache = NSCache<NSString, UIImage>()

    private init() {
        cache.countLimit = 60
    }

    func image(for page: PageImage) async throws -> UIImage {
        let key = page.cacheKey as NSString
        if let cached = cache.object(forKey: key) { return cached }

        let image: UIImage?
        switch page {
        case let .remote(url):
            let data: Data
            do {
                data = try await Self.fetch(url)
            } catch {
                // qvzr image hosts are flaky; the extension retries on a fallback host.
                guard let fallback = Self.fallbackImageURL(for: url) else { throw error }
                data = try await Self.fetch(fallback)
            }
            image = Self.downsampledImage(from: data)
        case let .file(url):
            image = (try? Data(contentsOf: url)).flatMap { Self.downsampledImage(from: $0) }
        case let .archiveEntry(archiveURL, entryName):
            let archive = try ZipArchive(url: archiveURL)
            let data = try archive.read(entryNamed: entryName)
            image = Self.downsampledImage(from: data)
        }
        guard let image else { throw SourceError.message("Could not decode image") }
        cache.setObject(image, forKey: key)
        return image
    }

    /// Decodes once, at a bounded size, so huge webtoon pages don't stall scrolling.
    private static func downsampledImage(from data: Data, maxPixelSize: Int = 2048) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }

    func cachedImage(for page: PageImage) -> UIImage? {
        cache.object(forKey: page.cacheKey as NSString)
    }

    private static func fetch(_ url: URL) async throws -> Data {
        var request = URLRequest(url: url)
        if let referer = referer(for: url) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let authorization = SuwayomiSettings.authorization(for: url) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw SourceError.message("Image HTTP \(http.statusCode)")
        }
        return data
    }

    /// MangaK's image CDNs reject requests without the site as Referer.
    private static func referer(for url: URL) -> String? {
        guard let host = url.host else { return nil }
        let patterns = [
            #"^rx\.resmk\.org$"#,
            #"^rx\.qvzr[a-z]\.org$"#,
            #"^tx\.tvzk[a-z]\.org$"#,
            #"^rx\.rzyn\.net$"#,
        ]
        let isMangaKHost = patterns.contains { host.range(of: $0, options: .regularExpression) != nil }
        if isMangaKHost { return "https://mangak.io/" }
        if host.contains("komiku") { return "https://komiku.org/" }
        return nil
    }

    private static func fallbackImageURL(for url: URL) -> URL? {
        guard let host = url.host,
              host.range(of: #"^rx\.qvzr[a-z]\.org$"#, options: .regularExpression) != nil
        else { return nil }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.host = "rx.rzyn.net"
        return components?.url
    }

    /// Cover helper: accepts http(s) URLs and file:// URLs (used by the local source).
    func image(forURLString urlString: String) async throws -> UIImage {
        if urlString.hasPrefix("file://"), let url = URL(string: urlString) {
            return try await image(for: .file(url))
        }
        guard let url = URL(string: urlString) else { throw SourceError.notFound }
        return try await image(for: .remote(url))
    }
}

/// Async image view backed by `PageImageLoader`.
struct CachedImage<Placeholder: View>: View {
    let page: PageImage?
    var contentMode: ContentMode = .fill
    var loadedIdentifier: String?
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: UIImage?
    @State private var failed = false

    init(
        page: PageImage?,
        contentMode: ContentMode = .fill,
        loadedIdentifier: String? = nil,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.page = page
        self.contentMode = contentMode
        self.loadedIdentifier = loadedIdentifier
        self.placeholder = placeholder
    }

    var body: some View {
        Group {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .accessibilityIdentifier(loadedIdentifier ?? "")
            } else if failed {
                placeholder()
                    .overlay(Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary))
            } else {
                placeholder()
            }
        }
        .task(id: page?.cacheKey) {
            guard let page else { return }
            if let cached = PageImageLoader.shared.cachedImage(for: page) {
                image = cached
                return
            }
            do {
                image = try await PageImageLoader.shared.image(for: page)
            } catch {
                failed = true
            }
        }
    }
}

/// Convenience for covers: takes the stored thumbnail URL string.
struct MangaCoverImage: View {
    let urlString: String?
    var contentMode: ContentMode = .fill

    var body: some View {
        CachedImage(page: page, contentMode: contentMode) {
            Rectangle()
                .fill(Color.secondary.opacity(0.15))
                .overlay(Image(systemName: "book.closed").foregroundStyle(.secondary))
        }
    }

    private var page: PageImage? {
        guard let urlString, !urlString.isEmpty else { return nil }
        if urlString.hasPrefix("file://"), let url = URL(string: urlString) { return .file(url) }
        guard let url = URL(string: urlString) else { return nil }
        return .remote(url)
    }
}
