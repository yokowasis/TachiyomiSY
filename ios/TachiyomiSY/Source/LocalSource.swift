import Foundation

/// Port of the Android "Local source": reads manga stored on-device.
/// Layout (mirrors Tachiyomi's local source):
///   Documents/LocalManga/<Manga title>/<Chapter archive, image folder or image>
/// Each subfolder of `LocalManga` is a manga, each archive/image inside is a chapter.
final class LocalSource: Source {
    let id: Int64 = 0
    let name = "Local source"
    let lang = ""

    private let fileManager = FileManager.default

    var rootDirectory: URL {
        let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return documents.appendingPathComponent("LocalManga", isDirectory: true)
    }

    private var archiveExtensions: Set<String> {
        ["cbz", "zip", "cbr", "rar", "epub"]
    }

    private var imageExtensions: Set<String> {
        ["jpg", "jpeg", "png", "webp", "gif", "bmp", "heic", "avif"]
    }

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        guard page <= 1 else { return MangasPage(mangas: [], hasNextPage: false) }
        return MangasPage(mangas: listMangas(), hasNextPage: false)
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await popularManga(page: page)
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        guard page <= 1 else { return MangasPage(mangas: [], hasNextPage: false) }
        let all = listMangas()
        guard !query.isEmpty else { return MangasPage(mangas: all, hasNextPage: false) }
        let filtered = all.filter { $0.title.localizedCaseInsensitiveContains(query) }
        return MangasPage(mangas: filtered, hasNextPage: false)
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let folder = rootDirectory.appendingPathComponent(manga.url, isDirectory: true)
        guard fileManager.fileExists(atPath: folder.path) else { throw SourceError.notFound }
        var result = manga
        result.title = manga.url
        result.genre = ["Local"]
        result.status = .unknown
        result.thumbnailUrl = coverURL(for: folder)?.absoluteString ?? archiveCover(for: folder)?.absoluteString
        result.description = "Local manga stored at Documents/LocalManga/\(manga.url)"
        return result
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let folder = rootDirectory.appendingPathComponent(manga.url, isDirectory: true)
        guard fileManager.fileExists(atPath: folder.path) else { throw SourceError.notFound }
        let items = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey])) ?? []
        var chapters: [SourceChapter] = []
        for (index, item) in items.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }).enumerated() {
            let ext = item.pathExtension.lowercased()
            let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            guard isDirectory || archiveExtensions.contains(ext) || imageExtensions.contains(ext) else { continue }
            let modDate = (try? item.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date()
            let baseName = item.deletingPathExtension().lastPathComponent
            let recognized = ChapterRecognition.parse(name: item.lastPathComponent)
            chapters.append(
                SourceChapter(
                    url: "\(manga.url)/\(item.lastPathComponent)",
                    name: isDirectory ? item.lastPathComponent : baseName,
                    chapterNumber: recognized.number,
                    scanlator: nil,
                    dateUpload: modDate
                )
            )
            _ = index
        }
        return chapters
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        // `chapter.url` is relative to the manga folder; the caller passes the full
        // path through `LocalSourcePath`, encoded as "<manga>/<chapter>".
        let parts = chapter.url.split(separator: "/", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { throw SourceError.notFound }
        let item = rootDirectory.appendingPathComponent(parts[0], isDirectory: true).appendingPathComponent(parts[1])
        return try pages(of: item)
    }

    // MARK: - Helpers

    /// Chapter URLs for the local source carry the manga folder: "<manga>/<chapter>".
    func chapterURL(mangaFolder: String, chapterFile: String) -> String {
        "\(mangaFolder)/\(chapterFile)"
    }

    private func pages(of item: URL) throws -> [SourcePage] {
        let isDirectory = (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        if isDirectory {
            let files = try fileManager.contentsOfDirectory(at: item, includingPropertiesForKeys: nil)
                .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            return files.enumerated().map { SourcePage(index: $0.offset, image: .file($0.element)) }
        }
        if imageExtensions.contains(item.pathExtension.lowercased()) {
            return [SourcePage(index: 0, image: .file(item))]
        }
        let archive = try ZipArchive(url: item)
        return archive.imageEntries.enumerated().map {
            SourcePage(index: $0.offset, image: .archiveEntry(archive: item, entry: $0.element.name))
        }
    }

    private func listMangas() -> [SourceManga] {
        let folders = (try? fileManager.contentsOfDirectory(at: rootDirectory, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .map { SourceManga(url: $0.lastPathComponent, title: $0.lastPathComponent) }
    }

    private func coverURL(for folder: URL) -> URL? {
        let contents = (try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        if let cover = contents.first(where: { ["cover", "folder"].contains($0.deletingPathExtension().lastPathComponent.lowercased()) && imageExtensions.contains($0.pathExtension.lowercased()) }) {
            return cover
        }
        return contents
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .first
    }

    /// Extracts the first image of the first archive into a cache file so the
    /// library has a cover for archive-only local manga.
    private func archiveCover(for folder: URL) -> URL? {
        let cacheDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalCovers", isDirectory: true)
        let cached = cacheDirectory.appendingPathComponent(folder.lastPathComponent + ".cover")
        if fileManager.fileExists(atPath: cached.path) { return cached }

        let archives = ((try? fileManager.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { archiveExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard let archiveURL = archives.first,
              let archive = try? ZipArchive(url: archiveURL),
              let entry = archive.imageEntries.first,
              let data = try? archive.read(entry)
        else { return nil }
        try? fileManager.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try? data.write(to: cached)
        return cached
    }

    // MARK: - Import

    func ensureRootExists() {
        try? fileManager.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
    }

    /// Imports picked archives / folders into the local source root.
    /// Returns the number of imported items.
    @discardableResult
    func importItems(_ urls: [URL]) throws -> Int {
        ensureRootExists()
        var imported = 0
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let name = url.deletingPathExtension().lastPathComponent
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                let destination = rootDirectory.appendingPathComponent(url.lastPathComponent, isDirectory: true)
                if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
                try fileManager.copyItem(at: url, to: destination)
            } else {
                let folder = rootDirectory.appendingPathComponent(name, isDirectory: true)
                try fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
                let destination = folder.appendingPathComponent(url.lastPathComponent)
                if fileManager.fileExists(atPath: destination.path) { try fileManager.removeItem(at: destination) }
                try fileManager.copyItem(at: url, to: destination)
            }
            imported += 1
        }
        return imported
    }

    /// Copies the bundled sample CBZ on first launch so the simulator has something
    /// readable without network access.
    func seedSampleIfNeeded(bundle: Bundle = .main) {
        ensureRootExists()
        let folder = rootDirectory.appendingPathComponent("Sample Manga", isDirectory: true)
        let destination = folder.appendingPathComponent("Chapter 1.cbz")
        guard !fileManager.fileExists(atPath: destination.path) else { return }
        guard let sample = bundle.url(forResource: "SampleManga", withExtension: "cbz") else { return }
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try? fileManager.copyItem(at: sample, to: destination)
    }
}
