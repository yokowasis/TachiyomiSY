import Foundation
import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Downloads chapters for offline reading into
/// Documents/Downloads/<manga>/<chapter>/001.jpg, mirroring the app's download
/// cache layout.
enum DownloadStore {
    /// Written last inside a chapter folder; only marked folders count as
    /// downloaded, so a partial or failed download is never used.
    private static let markerName = ".complete"
    private static let imageExtensions: Set<String> = ["jpg", "jpeg", "png", "webp", "gif"]

    static var rootDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
    }

    static func directory(for manga: MangaRecord, chapter: ChapterRecord) -> URL {
        rootDirectory
            .appendingPathComponent(safeName(manga.title), isDirectory: true)
            .appendingPathComponent(safeName(chapter.name), isDirectory: true)
    }

    static func isDownloaded(manga: MangaRecord, chapter: ChapterRecord) -> Bool {
        FileManager.default.fileExists(atPath: directory(for: manga, chapter: chapter).appendingPathComponent(markerName).path)
    }

    /// Locally saved pages, if the chapter has been fully downloaded.
    static func localPages(manga: MangaRecord, chapter: ChapterRecord) -> [SourcePage]? {
        guard isDownloaded(manga: manga, chapter: chapter) else { return nil }
        let directory = directory(for: manga, chapter: chapter)
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        let images = files
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !images.isEmpty else { return nil }
        return images.enumerated().map { SourcePage(index: $0.offset, image: .file($0.element)) }
    }

    static func download(manga: MangaRecord, chapter: ChapterRecord, pages: [SourcePage]) async throws -> Int {
        let destination = directory(for: manga, chapter: chapter)
        // Write into a hidden temp folder and move it into place at the end, so
        // a cancelled or failed download never leaves a half-saved chapter that
        // would look complete.
        let temp = rootDirectory
            .appendingPathComponent(".tmp", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        do {
            var remote: [(index: Int, url: URL)] = []
            for page in pages {
                try Task.checkCancellation()
                switch page.image {
                case let .remote(url):
                    remote.append((page.index, url))
                case let .file(url):
                    try save(try Data(contentsOf: url), page: page, to: temp)
                case let .archiveEntry(archiveURL, entryName):
                    try save(try ZipArchive(url: archiveURL).read(entryNamed: entryName), page: page, to: temp)
                }
            }
            if remote.isEmpty {
                try finishDownload(temp: temp, destination: destination)
            } else {
                // Remote pages go through the background session so the
                // chapter finishes even if the app gets suspended or killed.
                try await BackgroundDownloadSession.shared.download(
                    destination: destination,
                    temp: temp,
                    pages: remote,
                    pageCount: pages.count
                )
            }
            return pages.count
        } catch {
            discardDownload(temp: temp)
            throw error
        }
    }

    private static func save(_ data: Data, page: SourcePage, to temp: URL) throws {
        // Sources sometimes answer with an error page; never store that as a
        // page image.
        guard PageImageLoader.isValidImage(data) else {
            throw SourceError.message("Page \(page.index + 1) is not an image")
        }
        let filename = String(format: "%03d.jpg", page.index + 1)
        try data.write(to: temp.appendingPathComponent(filename))
    }

    /// Marks the temp folder complete and moves it into place.
    static func finishDownload(temp: URL, destination: URL) throws {
        try Data().write(to: temp.appendingPathComponent(markerName))
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try FileManager.default.moveItem(at: temp, to: destination)
    }

    static func discardDownload(temp: URL) {
        try? FileManager.default.removeItem(at: temp)
    }

    /// One-time cleanup of downloads written before pages were validated: keeps
    /// folders whose first page is a real image (and marks them complete) and
    /// removes the rest.
    static func migrateLegacyDownloads() {
        let fileManager = FileManager.default
        let mangaDirs = (try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? []
        for mangaDir in mangaDirs where !mangaDir.lastPathComponent.hasPrefix(".") {
            let chapterDirs = (try? fileManager.contentsOfDirectory(at: mangaDir, includingPropertiesForKeys: nil)) ?? []
            for chapterDir in chapterDirs {
                let marker = chapterDir.appendingPathComponent(markerName)
                if fileManager.fileExists(atPath: marker.path) { continue }
                let files = (try? fileManager.contentsOfDirectory(at: chapterDir, includingPropertiesForKeys: nil)) ?? []
                let firstImage = files
                    .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
                    .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
                    .first
                if let firstImage, PageImageLoader.isValidImage(contentsOf: firstImage) {
                    try? Data().write(to: marker)
                } else {
                    try? fileManager.removeItem(at: chapterDir)
                }
            }
        }
        // Leftovers of downloads that never completed (app killed mid-way).
        let tmp = rootDirectory.appendingPathComponent(".tmp", isDirectory: true)
        let leftovers = (try? fileManager.contentsOfDirectory(at: tmp, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for item in leftovers {
            let modified = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if Date().timeIntervalSince(modified) > 24 * 60 * 60 {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    static func delete(manga: MangaRecord, chapter: ChapterRecord) {
        try? FileManager.default.removeItem(at: directory(for: manga, chapter: chapter))
    }

    struct DownloadedChapter: Equatable, Sendable {
        let name: String
        let path: URL
        let size: Int64
    }

    struct DownloadSummary: Equatable, Sendable {
        var totalCount = 0
        var totalBytes: Int64 = 0
        var readCount = 0
        var readBytes: Int64 = 0
        var unreadCount: Int { totalCount - readCount }
        var unreadBytes: Int64 { totalBytes - readBytes }
    }

    /// Sendable snapshot of the chapter read state used by background scans.
    struct DownloadChapterState: Sendable {
        let mangaTitle: String
        let chapterName: String
        let read: Bool
    }

    struct DownloadScanResult: Sendable {
        let downloads: [DownloadedChapter]
        let summary: DownloadSummary
        let readPaths: [URL]
    }

    /// Downloaded chapter folders with their sizes.
    static func allDownloads() -> [DownloadedChapter] {
        var results: [DownloadedChapter] = []
        let mangaDirs = (try? FileManager.default.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: nil)) ?? []
        for mangaDir in mangaDirs where !mangaDir.lastPathComponent.hasPrefix(".") {
            let chapterDirs = (try? FileManager.default.contentsOfDirectory(at: mangaDir, includingPropertiesForKeys: nil)) ?? []
            for chapterDir in chapterDirs
            where FileManager.default.fileExists(atPath: chapterDir.appendingPathComponent(markerName).path) {
                let files = (try? FileManager.default.contentsOfDirectory(at: chapterDir, includingPropertiesForKeys: [.fileSizeKey])) ?? []
                let size = files.reduce(Int64(0)) { total, file in
                    total + Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                }
                results.append(
                    DownloadedChapter(
                        name: "\(mangaDir.lastPathComponent) / \(chapterDir.lastPathComponent)",
                        path: chapterDir,
                        size: size
                    )
                )
            }
        }
        return results.sorted { $0.name < $1.name }
    }

    static func chapterStates(for mangas: [MangaRecord]) -> [DownloadChapterState] {
        var states: [DownloadChapterState] = []
        for manga in mangas {
            let title = manga.title
            for chapter in manga.chapters {
                states.append(
                    DownloadChapterState(
                        mangaTitle: title,
                        chapterName: chapter.name,
                        read: chapter.read
                    )
                )
            }
        }
        return states
    }

    private static func downloadKey(mangaDir: String, chapterDir: String) -> String {
        "\(mangaDir)/\(chapterDir)"
    }

    private static func downloadKey(for url: URL) -> String {
        downloadKey(
            mangaDir: url.deletingLastPathComponent().lastPathComponent,
            chapterDir: url.lastPathComponent
        )
    }

    private static func readByDownloadKey(for states: [DownloadChapterState]) -> [String: Bool] {
        var result: [String: Bool] = [:]
        result.reserveCapacity(states.count)
        for state in states {
            let key = downloadKey(
                mangaDir: safeName(state.mangaTitle),
                chapterDir: safeName(state.chapterName)
            )
            if state.read {
                result[key] = true
            } else if result[key] == nil {
                result[key] = false
            }
        }
        return result
    }

    static func summary(
        for states: [DownloadChapterState],
        downloads: [DownloadedChapter]
    ) -> DownloadSummary {
        let readByKey = readByDownloadKey(for: states)
        var summary = DownloadSummary()
        for item in downloads {
            summary.totalCount += 1
            summary.totalBytes += item.size
            if readByKey[downloadKey(for: item.path)] == true {
                summary.readCount += 1
                summary.readBytes += item.size
            }
        }
        return summary
    }

    static func readDownloadPaths(
        for states: [DownloadChapterState],
        downloads: [DownloadedChapter]
    ) -> [URL] {
        let readByKey = readByDownloadKey(for: states)
        return downloads.compactMap { item in
            readByKey[downloadKey(for: item.path)] == true ? item.path : nil
        }
    }

    /// Scans the downloads directory and matches it against the chapter state.
    /// Runs off the main thread because it touches every downloaded page file.
    static func scan(states: [DownloadChapterState]) -> DownloadScanResult {
        let downloads = allDownloads()
        let readByKey = readByDownloadKey(for: states)
        var summary = DownloadSummary()
        var readPaths: [URL] = []
        for item in downloads {
            summary.totalCount += 1
            summary.totalBytes += item.size
            if readByKey[downloadKey(for: item.path)] == true {
                summary.readCount += 1
                summary.readBytes += item.size
                readPaths.append(item.path)
            }
        }
        return DownloadScanResult(downloads: downloads, summary: summary, readPaths: readPaths)
    }

    private static func safeName(_ name: String) -> String {
        let invalid = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        let cleaned = name.components(separatedBy: invalid).joined(separator: "_").trimmingCharacters(in: .whitespaces)
        return cleaned.isEmpty ? "Untitled" : cleaned
    }
}

// MARK: - Backup

/// JSON backup of the library, analogous to the app's backup feature (simplified).
enum BackupService {
    struct Backup: Codable {
        var version: Int = 1
        var createdAt: Date = Date()
        var mangas: [BackupManga]
    }

    struct BackupManga: Codable {
        var sourceId: Int64
        var url: String
        var title: String
        var author: String?
        var artist: String?
        var synopsis: String?
        var genre: String?
        var status: Int
        var thumbnailUrl: String?
        var favorite: Bool
        var categories: String
        var notes: String
        var chapters: [BackupChapter]
    }

    struct BackupChapter: Codable {
        var url: String
        var name: String
        var chapterNumber: Double
        var scanlator: String?
        var dateUpload: Date?
        var read: Bool
        var bookmark: Bool
        var lastPageRead: Int
        var sourceOrder: Int
    }

    static func makeBackup(mangas: [MangaRecord]) -> Backup {
        Backup(
            mangas: mangas.map { manga in
                BackupManga(
                    sourceId: manga.sourceId,
                    url: manga.url,
                    title: manga.title,
                    author: manga.author,
                    artist: manga.artist,
                    synopsis: manga.synopsis,
                    genre: manga.genre,
                    status: manga.status,
                    thumbnailUrl: manga.thumbnailUrl,
                    favorite: manga.favorite,
                    categories: manga.categories,
                    notes: manga.notes,
                    chapters: manga.sortedChapters.map { chapter in
                        BackupChapter(
                            url: chapter.url,
                            name: chapter.name,
                            chapterNumber: chapter.chapterNumber,
                            scanlator: chapter.scanlator,
                            dateUpload: chapter.dateUpload,
                            read: chapter.read,
                            bookmark: chapter.bookmark,
                            lastPageRead: chapter.lastPageRead,
                            sourceOrder: chapter.sourceOrder
                        )
                    }
                )
            }
        )
    }

    static func encode(_ backup: Backup) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(backup)
    }

    static func decode(_ data: Data) throws -> Backup {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Backup.self, from: data)
    }

    /// Restores a backup into the database, merging with existing entries.
    @discardableResult
    static func restore(_ backup: Backup, in context: ModelContext) -> Int {
        var restored = 0
        for item in backup.mangas {
            let remote = SourceManga(
                url: item.url,
                title: item.title,
                artist: item.artist,
                author: item.author,
                description: item.synopsis,
                genre: item.genre.map { $0.split(separator: ",").map(String.init) } ?? [],
                status: MangaStatus(rawValue: item.status) ?? .unknown,
                thumbnailUrl: item.thumbnailUrl
            )
            let manga = LibraryStore.upsertManga(remote, sourceId: item.sourceId, favorite: item.favorite, in: context)
            manga.categories = item.categories
            manga.notes = item.notes
            for chapter in item.chapters {
                let remoteChapter = SourceChapter(
                    url: chapter.url,
                    name: chapter.name,
                    chapterNumber: chapter.chapterNumber,
                    scanlator: chapter.scanlator,
                    dateUpload: chapter.dateUpload
                )
                LibraryStore.syncChapters([remoteChapter], for: manga, in: context)
                if let record = manga.chapters.first(where: { $0.url == chapter.url }) {
                    record.read = chapter.read
                    record.bookmark = chapter.bookmark
                    record.lastPageRead = chapter.lastPageRead
                    record.sourceOrder = chapter.sourceOrder
                }
            }
            restored += 1
        }
        return restored
    }
}

/// Small FileDocument wrapper so backups can be exported with `fileExporter`.
struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }

    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
