import Foundation
import SwiftData

/// Database operations shared by the feature screens. Mirrors the repository /
/// interactor role of `domain` + `data` in the Android project.
enum LibraryStore {
    // MARK: - Manga

    static func manga(sourceId: Int64, url: String, in context: ModelContext) -> MangaRecord? {
        let key = "\(sourceId):\(url)"
        var descriptor = FetchDescriptor<MangaRecord>(predicate: #Predicate { $0.key == key })
        descriptor.fetchLimit = 1
        return try? context.fetch(descriptor).first
    }

    @discardableResult
    static func upsertManga(
        _ remote: SourceManga,
        sourceId: Int64,
        favorite: Bool? = nil,
        in context: ModelContext
    ) -> MangaRecord {
        if let existing = manga(sourceId: sourceId, url: remote.url, in: context) {
            existing.title = remote.title
            existing.author = remote.author ?? existing.author
            existing.artist = remote.artist ?? existing.artist
            existing.synopsis = remote.description ?? existing.synopsis
            if !remote.genre.isEmpty { existing.genre = remote.genre.joined(separator: ", ") }
            existing.status = remote.status.rawValue
            existing.thumbnailUrl = remote.thumbnailUrl ?? existing.thumbnailUrl
            if let favorite { existing.favorite = favorite }
            return existing
        }
        let record = MangaRecord(
            sourceId: sourceId,
            url: remote.url,
            title: remote.title,
            author: remote.author,
            artist: remote.artist,
            synopsis: remote.description,
            genre: remote.genre.isEmpty ? nil : remote.genre.joined(separator: ", "),
            status: remote.status.rawValue,
            thumbnailUrl: remote.thumbnailUrl,
            favorite: favorite ?? false
        )
        context.insert(record)
        return record
    }

    // MARK: - Chapters

    /// Adds/updates chapters from a source while preserving local state
    /// (read flag, bookmark, progress), like the app's chapter sync.
    @discardableResult
    static func syncChapters(_ remoteChapters: [SourceChapter], for manga: MangaRecord, in context: ModelContext) -> Int {
        var added = 0
        let existing = Dictionary(manga.chapters.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        for (index, remote) in remoteChapters.enumerated() {
            if let chapter = existing[remote.url] {
                chapter.name = remote.name
                chapter.chapterNumber = remote.chapterNumber
                chapter.scanlator = remote.scanlator
                chapter.dateUpload = remote.dateUpload ?? chapter.dateUpload
                chapter.sourceOrder = index
                // Two-way sync: merge server read state (read is monotonic).
                if remote.remoteRead == true { chapter.read = true }
                if let remoteLastPage = remote.remoteLastPageRead {
                    chapter.lastPageRead = max(chapter.lastPageRead, remoteLastPage)
                }
            } else {
                let chapter = ChapterRecord(
                    mangaKey: manga.key,
                    url: remote.url,
                    name: remote.name,
                    chapterNumber: remote.chapterNumber,
                    scanlator: remote.scanlator,
                    dateUpload: remote.dateUpload,
                    sourceOrder: index
                )
                chapter.manga = manga
                context.insert(chapter)
                added += 1
            }
        }
        return added
    }

    static func markRead(_ chapter: ChapterRecord, read: Bool) {
        chapter.read = read
        if !read { chapter.lastPageRead = 0 }
        pushChapterState(chapter, isRead: read, lastPageRead: chapter.lastPageRead)
    }

    /// Marks every chapter in [chapters] read and pushes the changed Suwayomi
    /// entries to the server in one mutation.
    static func markChaptersRead(_ chapters: [ChapterRecord]) {
        var changedIds: [Int] = []
        for chapter in chapters where !chapter.read {
            chapter.read = true
            if let id = syncChapterId(chapter) { changedIds.append(id) }
        }
        guard !changedIds.isEmpty else { return }
        Task { @MainActor in
            SuwayomiSync.chaptersChanged(chapterIds: changedIds, isRead: true)
        }
    }

    /// Marks every chapter in [chapters] unread, resets its saved page and
    /// pushes that state to the server in one mutation.
    static func markChaptersUnread(_ chapters: [ChapterRecord]) {
        var changedIds: [Int] = []
        for chapter in chapters where chapter.read || chapter.lastPageRead != 0 {
            chapter.read = false
            chapter.lastPageRead = 0
            if let id = syncChapterId(chapter) { changedIds.append(id) }
        }
        guard !changedIds.isEmpty else { return }
        Task { @MainActor in
            SuwayomiSync.chaptersChanged(chapterIds: changedIds, isRead: false, lastPageRead: 0)
        }
    }

    /// Saves reader progress and records history. Marks the chapter read when the
    /// last page has been reached.
    static func saveProgress(
        manga: MangaRecord,
        chapter: ChapterRecord,
        pageIndex: Int,
        pageCount: Int,
        in context: ModelContext
    ) {
        chapter.lastPageRead = max(0, pageIndex)
        manga.lastReadAt = Date()
        if pageCount > 0, pageIndex >= pageCount - 1 {
            chapter.read = true
        }
        recordHistory(manga: manga, chapter: chapter, pageIndex: pageIndex, in: context)
        pushChapterState(chapter, isRead: chapter.read, lastPageRead: pageIndex)
    }

    static func recordHistory(manga: MangaRecord, chapter: ChapterRecord, pageIndex: Int, in context: ModelContext) {
        let chapterKey = chapter.key
        var descriptor = FetchDescriptor<HistoryRecord>(predicate: #Predicate { $0.chapterKey == chapterKey })
        descriptor.fetchLimit = 1
        if let existing = try? context.fetch(descriptor).first {
            existing.readAt = Date()
            existing.lastPageRead = pageIndex
            existing.mangaTitle = manga.title
            existing.chapterName = chapter.name
        } else {
            let history = HistoryRecord(
                mangaKey: manga.key,
                mangaTitle: manga.title,
                chapterKey: chapter.key,
                chapterName: chapter.name,
                thumbnailUrl: manga.thumbnailUrl,
                lastPageRead: pageIndex
            )
            context.insert(history)
        }
    }

    static func markPreviousChaptersRead(manga: MangaRecord, chapter: ChapterRecord) {
        let ordered = manga.sortedChapters
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }) else { return }
        markChaptersRead(Array(ordered[..<index]))
    }

    /// Reader Next semantics: every chapter before [chapter] is marked read.
    static func markChaptersBeforeRead(manga: MangaRecord, chapter: ChapterRecord) {
        let ordered = manga.sortedChapters
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }) else { return }
        markChaptersRead(Array(ordered[..<index]))
    }

    /// Reader Previous semantics: every chapter after [chapter] is marked
    /// unread and has its progress reset.
    static func markChaptersAfterUnread(manga: MangaRecord, chapter: ChapterRecord) {
        let ordered = manga.sortedChapters
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }),
              index + 1 < ordered.count
        else { return }
        markChaptersUnread(Array(ordered[(index + 1)...]))
    }

    /// Chapters matching the active filters, in reading order (ascending).
    /// This list also drives next/previous chapter navigation in the reader.
    static func filteredChapters(for manga: MangaRecord, filter: ChapterFilter, scanlator: String?) -> [ChapterRecord] {
        var items = manga.sortedChapters
        switch filter {
        case .all: break
        case .unread: items = items.filter { !$0.read }
        case .bookmarked: items = items.filter(\.bookmark)
        case .downloaded: items = items.filter { DownloadStore.isDownloaded(manga: manga, chapter: $0) }
        }
        if let scanlator {
            items = items.filter { ($0.scanlator ?? "") == scanlator }
        }
        return items
    }

    /// Chapter id when the chapter belongs to the Suwayomi source.
    private static func syncChapterId(_ chapter: ChapterRecord) -> Int? {
        guard chapter.manga?.sourceId == SuwayomiSource.sourceId else { return nil }
        return SuwayomiSource.chapterId(from: chapter.url)
    }

    private static func pushChapterState(_ chapter: ChapterRecord, isRead: Bool?, lastPageRead: Int?) {
        guard let chapterId = syncChapterId(chapter) else { return }
        Task { @MainActor in
            SuwayomiSync.chapterChanged(chapterId: chapterId, isRead: isRead, lastPageRead: lastPageRead)
        }
    }

    /// Most recently read chapter (from history), if any.
    static func lastReadChapter(for manga: MangaRecord, in context: ModelContext) -> ChapterRecord? {
        let mangaKey = manga.key
        var descriptor = FetchDescriptor<HistoryRecord>(predicate: #Predicate { $0.mangaKey == mangaKey })
        descriptor.sortBy = [SortDescriptor(\.readAt, order: .reverse)]
        descriptor.fetchLimit = 1
        guard let history = try? context.fetch(descriptor).first else { return nil }
        return manga.chapters.first { $0.key == history.chapterKey }
    }

    /// Chapter the "Continue" button opens: the last read one while it isn't
    /// finished, else the next unread chapter (or where you left off when
    /// everything is read).
    static func continueChapter(for manga: MangaRecord, in context: ModelContext) -> ChapterRecord? {
        let lastRead = lastReadChapter(for: manga, in: context)
        if let lastRead, !lastRead.read {
            return lastRead
        }
        return manga.sortedChapters.first { !$0.read }
            ?? lastRead
            ?? manga.sortedChapters.last
    }
}
