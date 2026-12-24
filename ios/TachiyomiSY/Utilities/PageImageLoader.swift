import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UIKit

/// Loads and caches reader pages and covers. Handles remote URLs, local files and
/// entries inside CBZ/ZIP archives.
///
/// Mirrors the Android app's Coil setup:
/// - bounded LRU-style memory cache (NSCache, cost = decoded bytes)
/// - disk cache for network images
/// - ZIP archives kept open instead of re-parsed per page
/// - decoding off the main thread at a bounded width
final class PageImageLoader {
    static let shared = PageImageLoader()

    private let cache = NSCache<NSString, UIImage>()
    private let archives = ArchiveCache()
    private let diskCache: PageDiskCache
    private let inflightLock = NSLock()
    private var inflight: [String: Task<UIImage, Error>] = [:]

    private init() {
        cache.countLimit = 150
        cache.totalCostLimit = 160 * 1024 * 1024
        diskCache = PageDiskCache()
    }

    func image(for page: PageImage) async throws -> UIImage {
        let key = page.cacheKey
        if let cached = cache.object(forKey: key as NSString) { return cached }

        // Coalesce callers asking for the same page (visible view + prefetch,
        // or repeated scroll ticks) into one decode instead of decoding the
        // same huge webtoon image several times in parallel.
        let load: Task<UIImage, Error> = {
            inflightLock.lock()
            defer { inflightLock.unlock() }
            if let existing = inflight[key] { return existing }
            let task = Task.detached(priority: .userInitiated) { [self] () throws -> UIImage in
                defer {
                    inflightLock.lock()
                    inflight[key] = nil
                    inflightLock.unlock()
                }
                guard let image = try await decodeImage(for: page) else {
                    throw SourceError.message("Could not decode image")
                }
                let cost = (image.cgImage?.bytesPerRow ?? 0) * (image.cgImage?.height ?? 0)
                cache.setObject(image, forKey: key as NSString, cost: cost)
                return image
            }
            inflight[key] = task
            return task
        }()
        return try await load.value
    }

    private func decodeImage(for page: PageImage) async throws -> UIImage? {
        switch page {
        case let .remote(url):
            let data: Data
            if let cached = diskCache.data(for: url) {
                data = cached
            } else {
                do {
                    data = try await Self.fetchData(url)
                } catch {
                    // qvzr image hosts are flaky; the extension retries on a fallback host.
                    guard let fallback = Self.fallbackImageURL(for: url) else { throw error }
                    data = try await Self.fetchData(fallback)
                }
                diskCache.store(data, for: url)
            }
            return Self.downsampledImage(from: data)
        case let .file(url):
            return (try? Data(contentsOf: url)).flatMap { Self.downsampledImage(from: $0) }
        case let .archiveEntry(archiveURL, entryName):
            let archive = try archives.archive(at: archiveURL)
            let data = try archive.read(entryNamed: entryName)
            return Self.downsampledImage(from: data)
        }
    }

    /// Decodes once at bounded width, so huge webtoon pages don't stall
    /// scrolling. Height is preserved proportionally - capping the largest
    /// dimension would destroy resolution on very tall pages.
    static func downsampledImage(from data: Data, maxWidth: Int = 2000) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0
        else {
            return UIImage(data: data)
        }
        let scale = min(1.0, Double(maxWidth) / Double(width))
        let maxPixelSize = max(1, Int(Double(max(width, height)) * scale))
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

    /// Raw bytes for a remote image, with the same Referer/Authorization
    /// handling the reader uses (Suwayomi and some CDNs reject anonymous
    /// requests).
    static func fetchData(_ url: URL) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(for: url))
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw SourceError.message("Image HTTP \(http.statusCode)")
        }
        return data
    }

    /// Request for a remote image, including the headers image hosts require.
    static func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if let referer = referer(for: url) {
            request.setValue(referer, forHTTPHeaderField: "Referer")
        }
        if let authorization = SuwayomiSettings.authorization(for: url) {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        return request
    }

    /// Whether the bytes are a decodable image (a server error page saved as
    /// .jpg would not be).
    static func isValidImage(_ data: Data) -> Bool {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
    }

    static func isValidImage(contentsOf url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return false }
        return CGImageSourceGetCount(source) > 0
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
}

/// Keeps ZIP archives open so reading page N doesn't re-parse the whole central
/// directory (O(n²) over a chapter).
private final class ArchiveCache {
    private let lock = NSLock()
    private var archives: [String: ZipArchive] = [:]

    func archive(at url: URL) throws -> ZipArchive {
        lock.lock()
        defer { lock.unlock() }
        if let existing = archives[url.path] { return existing }
        let archive = try ZipArchive(url: url)
        if archives.count >= 8 { archives.removeAll() }
        archives[url.path] = archive
        return archive
    }
}

/// Disk cache for downloaded page images, like Coil's network disk cache.
private final class PageDiskCache {
    private let directory: URL
    private let fileManager = FileManager.default

    init() {
        directory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PageImages", isDirectory: true)
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func fileURL(for url: URL) -> URL {
        let hash = SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent(hash)
    }

    func data(for url: URL) -> Data? {
        try? Data(contentsOf: fileURL(for: url))
    }

    func store(_ data: Data, for url: URL) {
        try? data.write(to: fileURL(for: url), options: .atomic)
    }
}

/// Async image view backed by `PageImageLoader`.
struct CachedImage<Placeholder: View>: View {
    let page: PageImage?
    var contentMode: ContentMode = .fill
    var loadedIdentifier: String?
    var isActive: Bool = true
    @ViewBuilder var placeholder: () -> Placeholder

    @State private var image: UIImage?
    @State private var failed = false
    /// Kept after the bitmap is released so an offscreen page keeps its
    /// height and the scroll position doesn't jump when its view is reused.
    @State private var aspectRatio: CGFloat?

    init(
        page: PageImage?,
        contentMode: ContentMode = .fill,
        loadedIdentifier: String? = nil,
        isActive: Bool = true,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.page = page
        self.contentMode = contentMode
        self.loadedIdentifier = loadedIdentifier
        self.isActive = isActive
        self.placeholder = placeholder
    }

    private var loadID: String {
        "\(page?.cacheKey ?? "none")|\(isActive ? 1 : 0)"
    }

    var body: some View {
        Group {
            if isActive, let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
                    .accessibilityIdentifier(loadedIdentifier ?? "")
            } else if failed, isActive {
                placeholder()
                    .overlay(Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary))
            } else if let aspectRatio, !isActive {
                placeholder()
                    .aspectRatio(aspectRatio, contentMode: .fit)
            } else {
                placeholder()
            }
        }
        .task(id: loadID) {
            guard isActive, let page else { return }
            if let cached = PageImageLoader.shared.cachedImage(for: page) {
                aspectRatio = cached.size.width / max(1, cached.size.height)
                image = cached
                return
            }
            do {
                let loaded = try await PageImageLoader.shared.image(for: page)
                guard isActive else { return }
                aspectRatio = loaded.size.width / max(1, loaded.size.height)
                image = loaded
                failed = false
            } catch {
                guard isActive else { return }
                failed = true
            }
        }
        .onChange(of: isActive) { _, active in
            if !active {
                image = nil
                failed = false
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
