import Foundation
import Observation

/// Status values mirror `eu.kanade.tachiyomi.source.model.SManga` status constants.
enum MangaStatus: Int {
    case unknown = 0
    case ongoing = 1
    case completed = 2
    case licensed = 3
    case publishingFinished = 4
    case cancelled = 5
    case onHiatus = 6
}

/// Source-side manga model, mirroring `SManga` from source-api.
struct SourceManga {
    var url: String
    var title: String
    var artist: String?
    var author: String?
    var description: String?
    var genre: [String] = []
    var status: MangaStatus = .unknown
    var thumbnailUrl: String?
}

/// Source-side chapter model, mirroring `SChapter`.
struct SourceChapter {
    var url: String
    var name: String
    var chapterNumber: Double = -1
    var scanlator: String?
    var dateUpload: Date?
    /// Read state reported by the source (used for two-way sync), when available.
    var remoteRead: Bool?
    var remoteLastPageRead: Int?
}

/// Where a reader page's bytes come from.
enum PageImage: Equatable {
    case remote(URL)
    case file(URL)
    case archiveEntry(archive: URL, entry: String)

    /// Stable key for the image cache.
    var cacheKey: String {
        switch self {
        case let .remote(url): return "remote:\(url.absoluteString)"
        case let .file(url): return "file:\(url.path)"
        case let .archiveEntry(archive, entry): return "zip:\(archive.path)#\(entry)"
        }
    }
}

/// Source-side page, mirroring `Page`.
struct SourcePage: Identifiable {
    let index: Int
    let image: PageImage
    var id: Int { index }
}

struct MangasPage {
    let mangas: [SourceManga]
    let hasNextPage: Bool
}

/// One source's results in a global (cross-source) search.
struct SearchResultsSection: Identifiable {
    let sourceId: Int64
    let sourceName: String
    let mangas: [SourceManga]
    var id: String { "\(sourceId)-\(sourceName)" }
}

enum SourceError: LocalizedError {
    case notFound
    case invalidResponse
    case message(String)

    var errorDescription: String? {
        switch self {
        case .notFound: return "Not found"
        case .invalidResponse: return "Invalid response from source"
        case let .message(text): return text
        }
    }
}

/// Mirrors `eu.kanade.tachiyomi.source.Source`. On iOS there is no APK extension
/// system, so sources are compiled into the app.
protocol Source: Identifiable {
    var id: Int64 { get }
    var name: String { get }
    var lang: String { get }
    var supportsLatest: Bool { get }

    func popularManga(page: Int) async throws -> MangasPage
    func latestUpdates(page: Int) async throws -> MangasPage
    func searchManga(query: String, page: Int) async throws -> MangasPage
    func mangaDetails(manga: SourceManga) async throws -> SourceManga
    func chapterList(manga: SourceManga) async throws -> [SourceChapter]
    func pageList(chapter: SourceChapter) async throws -> [SourcePage]
}

extension Source {
    var lang: String { "" }
    var supportsLatest: Bool { true }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await popularManga(page: page)
    }
}

/// Mirrors the source registry. Sources are statically registered here; on iOS
/// there is no APK extension system, so "extensions" are native code. Visibility
/// can be toggled in Settings (stored in UserDefaults).
@Observable
final class SourceManager {
    static let shared = SourceManager()
    static let disabledSourceIdsKey = "disabledSourceIds"

    let allSources: [any Source]

    private init() {
        // Local source first, then online sources (a native replacement for the
        // Android extension ecosystem).
        self.allSources = [
            LocalSource(),
            MangaDexSource(),
            MangaKSource(),
            KomikuSource(),
            GodaSource(),
            WeebCentralSource(),
            SuwayomiSource(),
        ]
    }

    /// Sources visible in Browse, honoring the Settings toggles.
    var sources: [any Source] {
        let disabled = Self.disabledSourceIds()
        return allSources.filter { !disabled.contains($0.id) }
    }

    static func disabledSourceIds() -> Set<Int64> {
        let raw = UserDefaults.standard.string(forKey: disabledSourceIdsKey) ?? ""
        return Set(raw.split(separator: ",").compactMap { Int64($0) })
    }

    static func setEnabled(_ id: Int64, enabled: Bool) {
        var ids = disabledSourceIds()
        if enabled { ids.remove(id) } else { ids.insert(id) }
        let value = ids.map(String.init).sorted().joined(separator: ",")
        UserDefaults.standard.set(value, forKey: disabledSourceIdsKey)
    }

    func source(id: Int64) -> (any Source)? {
        allSources.first { $0.id == id }
    }

    func source(for manga: MangaRecord) -> (any Source)? {
        source(id: manga.sourceId)
    }
}
