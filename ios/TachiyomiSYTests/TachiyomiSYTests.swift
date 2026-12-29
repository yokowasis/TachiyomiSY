import SwiftData
import XCTest
@testable import TachiyomiSY

final class TachiyomiSYTests: XCTestCase {
    func testChapterRecognition() {
        XCTAssertEqual(ChapterRecognition.parse(name: "Chapter 12.5").number, 12.5)
        XCTAssertEqual(ChapterRecognition.parse(name: "Ch. 3").number, 3)
        XCTAssertEqual(ChapterRecognition.parse(name: "Vol. 2 Chapter 10").number, 10)
        XCTAssertEqual(ChapterRecognition.parse(name: "Vol. 2 Chapter 10").volume, 2)
        XCTAssertEqual(ChapterRecognition.parse(name: "12").number, 12)
        XCTAssertEqual(ChapterRecognition.parse(name: "Extra").number, -1)
    }

    func testZipArchiveReadsBundledSample() throws {
        guard let url = Bundle.main.url(forResource: "SampleManga", withExtension: "cbz") else {
            return XCTFail("Sample CBZ missing from app bundle")
        }
        let archive = try ZipArchive(url: url)
        XCTAssertEqual(archive.imageEntries.count, 6)
        let firstPage = try archive.read(archive.imageEntries[0])
        XCTAssertEqual(Array(firstPage.prefix(4)), [0x89, 0x50, 0x4E, 0x47], "First page should be a PNG")
        XCTAssertTrue(archive.imageEntries.map(\.name) == archive.imageEntries.map(\.name).sorted { $0.localizedStandardCompare($1) == .orderedAscending })
    }

    @MainActor
    func testBackupRoundTrip() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let remote = SourceManga(
            url: "m1",
            title: "Test Manga",
            artist: "Artist",
            author: "Author",
            description: "Synopsis",
            genre: ["Action", "Drama"],
            status: .ongoing
        )
        let manga = LibraryStore.upsertManga(remote, sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([
            SourceChapter(url: "c1", name: "Chapter 1", chapterNumber: 1),
            SourceChapter(url: "c2", name: "Chapter 2", chapterNumber: 2),
        ], for: manga, in: context)

        let data = try BackupService.encode(BackupService.makeBackup(mangas: [manga]))
        let decoded = try BackupService.decode(data)
        XCTAssertEqual(decoded.mangas.count, 1)
        XCTAssertEqual(decoded.mangas[0].title, "Test Manga")
        XCTAssertEqual(decoded.mangas[0].chapters.count, 2)

        let secondContainer = try makeContainer()
        let restored = BackupService.restore(decoded, in: secondContainer.mainContext)
        XCTAssertEqual(restored, 1)
        let restoredManga = try secondContainer.mainContext.fetch(FetchDescriptor<MangaRecord>())
        XCTAssertEqual(restoredManga.first?.title, "Test Manga")
        XCTAssertEqual(restoredManga.first?.chapters.count, 2)
    }

    @MainActor
    func testProgressMarksChapterReadAndHistory() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "m", title: "M"), sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([SourceChapter(url: "c", name: "Chapter 1")], for: manga, in: context)
        let chapter = try XCTUnwrap(manga.chapters.first)
        chapter.lastPageRead = 0
        LibraryStore.saveProgress(manga: manga, chapter: chapter, pageIndex: 4, pageCount: 5, in: context)
        XCTAssertTrue(chapter.read)
        XCTAssertEqual(chapter.lastPageRead, 4)
        let history = try context.fetch(FetchDescriptor<HistoryRecord>())
        XCTAssertEqual(history.count, 1)
        XCTAssertEqual(history.first?.lastPageRead, 4)

        // Progress updates the same history entry instead of duplicating it.
        LibraryStore.saveProgress(manga: manga, chapter: chapter, pageIndex: 2, pageCount: 5, in: context)
        XCTAssertEqual(try context.fetch(FetchDescriptor<HistoryRecord>()).count, 1)
    }

    @MainActor
    func testContinueReadingUsesMostRecentHistory() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "m", title: "M"), sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([
            SourceChapter(url: "c0", name: "Chapter 0"),
            SourceChapter(url: "c1", name: "Chapter 1"),
            SourceChapter(url: "c2", name: "Chapter 2"),
        ], for: manga, in: context)
        let chapters = manga.sortedChapters
        XCTAssertNil(LibraryStore.lastReadChapter(for: manga, in: context))
        XCTAssertEqual(LibraryStore.continueChapter(for: manga, in: context)?.key, chapters[0].key)

        for chapter in chapters {
            LibraryStore.saveProgress(manga: manga, chapter: chapter, pageIndex: 1, pageCount: 5, in: context)
            try context.save()
        }
        // The label must show the most recently read chapter, not the first one ever read.
        XCTAssertEqual(LibraryStore.lastReadChapter(for: manga, in: context)?.key, chapters[2].key)
        // A partially read chapter is resumed.
        XCTAssertEqual(LibraryStore.continueChapter(for: manga, in: context)?.key, chapters[2].key)

        // Once it's finished, Continue moves to the next unread chapter instead of
        // reopening a read one (the server may have marked later chapters read).
        LibraryStore.saveProgress(manga: manga, chapter: chapters[2], pageIndex: 4, pageCount: 5, in: context)
        XCTAssertTrue(chapters[2].read)
        XCTAssertEqual(LibraryStore.continueChapter(for: manga, in: context)?.key, chapters[0].key)

        // Re-reading an older chapter makes it the most recent one again.
        LibraryStore.saveProgress(manga: manga, chapter: chapters[0], pageIndex: 2, pageCount: 5, in: context)
        XCTAssertEqual(LibraryStore.lastReadChapter(for: manga, in: context)?.key, chapters[0].key)
        XCTAssertEqual(LibraryStore.continueChapter(for: manga, in: context)?.key, chapters[0].key)
    }

    @MainActor
    func testDownloadQueueSavesChapterPages() async throws {
        let queue = DownloadQueue.shared
        queue.cancelAll()

        let container = try makeContainer()
        let context = container.mainContext
        // A local manga backed by the bundled sample archive.
        let local = LocalSource()
        local.ensureRootExists()
        let folder = local.rootDirectory.appendingPathComponent("Queue Test", isDirectory: true)
        try? FileManager.default.removeItem(at: folder)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sample = try XCTUnwrap(Bundle.main.url(forResource: "SampleManga", withExtension: "cbz"))
        try FileManager.default.copyItem(at: sample, to: folder.appendingPathComponent("Chapter 1.cbz"))
        defer { try? FileManager.default.removeItem(at: folder) }

        let manga = LibraryStore.upsertManga(SourceManga(url: "Queue Test", title: "Queue Test"), sourceId: 0, favorite: true, in: context)
        LibraryStore.syncChapters([SourceChapter(url: "Queue Test/Chapter 1.cbz", name: "Chapter 1")], for: manga, in: context)
        let chapter = try XCTUnwrap(manga.chapters.first)
        DownloadStore.delete(manga: manga, chapter: chapter)
        defer { DownloadStore.delete(manga: manga, chapter: chapter) }

        let completedBefore = queue.completedCount
        let failedBefore = queue.failedCount
        queue.enqueue([chapter], manga: manga)
        XCTAssertTrue(queue.isRunning)

        let deadline = Date().addingTimeInterval(30)
        while queue.isRunning, Date() < deadline {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertFalse(queue.isRunning, "Download queue timed out")
        XCTAssertEqual(queue.failedCount - failedBefore, 0, queue.lastError ?? "")
        XCTAssertEqual(queue.completedCount - completedBefore, 1)
        XCTAssertTrue(DownloadStore.isDownloaded(manga: manga, chapter: chapter))
        let pages = try XCTUnwrap(DownloadStore.localPages(manga: manga, chapter: chapter))
        XCTAssertEqual(pages.count, 6)
    }

    @MainActor
    func testDownloadRejectsNonImagePages() async throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "Bad Download", title: "Bad Download"), sourceId: 0, favorite: true, in: context)
        LibraryStore.syncChapters([SourceChapter(url: "c1", name: "Chapter 1")], for: manga, in: context)
        let chapter = try XCTUnwrap(manga.chapters.first)
        DownloadStore.delete(manga: manga, chapter: chapter)
        defer { DownloadStore.delete(manga: manga, chapter: chapter) }

        // A server error page saved with a .jpg name must not count as a page.
        let bogus = FileManager.default.temporaryDirectory.appendingPathComponent("bogus-page.jpg")
        try Data("<html>404 Not Found</html>".utf8).write(to: bogus)
        defer { try? FileManager.default.removeItem(at: bogus) }

        do {
            _ = try await DownloadStore.download(
                manga: manga,
                chapter: chapter,
                pages: [SourcePage(index: 0, image: .file(bogus))]
            )
            XCTFail("Expected the download to fail")
        } catch {}
        XCTAssertFalse(DownloadStore.isDownloaded(manga: manga, chapter: chapter))
        XCTAssertNil(DownloadStore.localPages(manga: manga, chapter: chapter))
    }

    @MainActor
    func testChapterSyncAppliesRemoteReadState() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "m", title: "M"), sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([SourceChapter(url: "c", name: "Chapter 1")], for: manga, in: context)
        let chapter = try XCTUnwrap(manga.chapters.first)
        XCTAssertFalse(chapter.read)
        XCTAssertEqual(chapter.lastPageRead, 0)

        // Pull: server read state is merged into the local record.
        LibraryStore.syncChapters(
            [SourceChapter(url: "c", name: "Chapter 1", remoteRead: true, remoteLastPageRead: 5)],
            for: manga,
            in: context
        )
        XCTAssertTrue(chapter.read)
        XCTAssertEqual(chapter.lastPageRead, 5)

        // Read state is monotonic: stale server values don't regress local progress.
        LibraryStore.syncChapters(
            [SourceChapter(url: "c", name: "Chapter 1", remoteRead: false, remoteLastPageRead: 2)],
            for: manga,
            in: context
        )
        XCTAssertTrue(chapter.read)
        XCTAssertEqual(chapter.lastPageRead, 5)
    }

    @MainActor
    func testFilteredChapterListDrivesReaderNavigation() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "m", title: "M"), sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([
            SourceChapter(url: "c3a", name: "Chapter 3", chapterNumber: 3, scanlator: "official"),
            SourceChapter(url: "c3b", name: "Chapter 3", chapterNumber: 3, scanlator: "unofficial"),
            SourceChapter(url: "c4", name: "Chapter 4", chapterNumber: 4, scanlator: "official"),
        ], for: manga, in: context)

        // With the official scanlator selected, the hidden duplicate Chapter 3
        // must not appear between Chapter 3 and Chapter 4 in reader navigation.
        let filtered = LibraryStore.filteredChapters(for: manga, filter: .all, scanlator: "official")
        XCTAssertEqual(filtered.map(\.url), ["c3a", "c4"])
        XCTAssertEqual(filtered.map(\.name), ["Chapter 3", "Chapter 4"])

        // Unfiltered list keeps both variants.
        XCTAssertEqual(LibraryStore.filteredChapters(for: manga, filter: .all, scanlator: nil).count, 3)
    }

    func testDownloadLookupResolvesSymlinkedPaths() throws {
        let fileManager = FileManager.default
        let base = fileManager.temporaryDirectory
            .appendingPathComponent("DownloadPathTests-\(UUID().uuidString)", isDirectory: true)
        let real = base.appendingPathComponent("real", isDirectory: true)
        let link = base.appendingPathComponent("link", isDirectory: true)
        try fileManager.createDirectory(at: real, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: base) }
        try fileManager.createSymbolicLink(at: link, withDestinationURL: real)

        // Directory enumeration may resolve the symlink to "/private/var"
        // while the Documents-based path keeps "/var". Both must match.
        XCTAssertEqual(
            DownloadStore.canonicalPath(link.appendingPathComponent("Chapter 1")),
            DownloadStore.canonicalPath(real.appendingPathComponent("Chapter 1"))
        )
    }

    @MainActor
    func testDownloadSummarySplitsReadAndUnread() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(
            SourceManga(url: "m", title: "Download Summary"),
            sourceId: 1,
            favorite: true,
            in: context
        )
        LibraryStore.syncChapters([
            SourceChapter(url: "c1", name: "Chapter 1", chapterNumber: 1),
            SourceChapter(url: "c2", name: "Chapter 2", chapterNumber: 2),
            SourceChapter(url: "c3", name: "Chapter 3", chapterNumber: 3),
        ], for: manga, in: context)
        let chapters = manga.sortedChapters
        chapters[0].read = true
        try context.save()

        let downloads: [DownloadStore.DownloadedChapter] = [
            (name: "Chapter 1", path: DownloadStore.directory(for: manga, chapter: chapters[0]), size: 100),
            (name: "Chapter 2", path: DownloadStore.directory(for: manga, chapter: chapters[1]), size: 200),
            (name: "Chapter 3", path: DownloadStore.directory(for: manga, chapter: chapters[2]), size: 300),
        ]
        let summary = DownloadStore.summary(for: [manga], downloads: downloads)
        XCTAssertEqual(summary.totalCount, 3)
        XCTAssertEqual(summary.totalBytes, 600)
        XCTAssertEqual(summary.readCount, 1)
        XCTAssertEqual(summary.readBytes, 100)
        XCTAssertEqual(summary.unreadCount, 2)
        XCTAssertEqual(summary.unreadBytes, 500)

        let readPaths = DownloadStore.readDownloadPaths(for: [manga], downloads: downloads)
        XCTAssertEqual(readPaths.count, 1)
        XCTAssertEqual(
            readPaths.first.map(DownloadStore.canonicalPath),
            DownloadStore.canonicalPath(downloads[0].path)
        )
    }

    func testMangaFiltersPersistPerManga() throws {
        let suiteName = "MangaFilterPreferencesTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertEqual(MangaFilterPreferences.chapterFilter(for: "1:m", defaults: defaults), .all)
        XCTAssertNil(MangaFilterPreferences.scanlatorFilter(for: "1:m", defaults: defaults))

        MangaFilterPreferences.setChapterFilter(.unread, for: "1:m", defaults: defaults)
        MangaFilterPreferences.setScanlatorFilter("kayn", for: "1:m", defaults: defaults)

        // Reopening the same manga restores both filters.
        XCTAssertEqual(MangaFilterPreferences.chapterFilter(for: "1:m", defaults: defaults), .unread)
        XCTAssertEqual(MangaFilterPreferences.scanlatorFilter(for: "1:m", defaults: defaults), "kayn")

        // Another manga keeps its own defaults.
        XCTAssertEqual(MangaFilterPreferences.chapterFilter(for: "1:other", defaults: defaults), .all)
        XCTAssertNil(MangaFilterPreferences.scanlatorFilter(for: "1:other", defaults: defaults))

        // Clearing the scanlator removes the persisted value.
        MangaFilterPreferences.setScanlatorFilter(nil, for: "1:m", defaults: defaults)
        XCTAssertNil(MangaFilterPreferences.scanlatorFilter(for: "1:m", defaults: defaults))
    }

    func testTallWebtoonImageKeepsItsWidth() throws {
        // A tall webtoon page must not be shrunk by a largest-dimension cap:
        // width is preserved when it's below the limit.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let tall = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 4000), format: format).image { context in
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 4000))
        }
        let data = try XCTUnwrap(tall.pngData())
        let decoded = try XCTUnwrap(PageImageLoader.downsampledImage(from: data, maxWidth: 2000))
        XCTAssertEqual(decoded.cgImage?.width, 800)
        XCTAssertEqual(decoded.cgImage?.height, 4000)

        // Very wide images are still capped by width.
        let wide = UIGraphicsImageRenderer(size: CGSize(width: 4000, height: 1000), format: format).image { _ in }
        let wideData = try XCTUnwrap(wide.pngData())
        let wideDecoded = try XCTUnwrap(PageImageLoader.downsampledImage(from: wideData, maxWidth: 2000))
        XCTAssertEqual(wideDecoded.cgImage?.width, 2000)
        XCTAssertEqual(wideDecoded.cgImage?.height, 500)
    }

    @MainActor
    func testLibrarySyncPlanHandlesDeletions() {
        let plan = SuwayomiLibrarySync.plan(
            serverIds: [1, 2, 3],
            lastIds: [1, 2, 4],
            localFavorites: [1: true, 2: false, 4: true, 5: true],
            pendingDeletions: [2]
        )
        // 4 was synced before and is gone from the server -> un-favorite locally.
        XCTAssertEqual(plan.unfavoriteLocal, [4])
        // 2 has an explicit local deletion tombstone -> delete on server.
        XCTAssertEqual(plan.removeFromServer, [2])
        // 5 is a brand-new local favorite -> add to server.
        XCTAssertEqual(plan.pushAdditions, [5])

        // Without a tombstone, un-favoriting locally doesn't delete on the server.
        let noTombstone = SuwayomiLibrarySync.plan(
            serverIds: [1, 2, 3],
            lastIds: [1, 2, 4],
            localFavorites: [1: true, 2: false, 4: true, 5: true],
            pendingDeletions: []
        )
        XCTAssertTrue(noTombstone.removeFromServer.isEmpty)

        // A wiped database must never delete the server library.
        let fresh = SuwayomiLibrarySync.plan(serverIds: [1, 2], lastIds: [1, 2], localFavorites: [:], pendingDeletions: [])
        XCTAssertTrue(fresh.removeFromServer.isEmpty)
        XCTAssertTrue(fresh.unfavoriteLocal.isEmpty)

        // A missing local record (e.g. partial stale DB) doesn't delete server data.
        let missing = SuwayomiLibrarySync.plan(serverIds: [1, 7], lastIds: [1, 7], localFavorites: [1: true], pendingDeletions: [])
        XCTAssertTrue(missing.removeFromServer.isEmpty)
    }


    @MainActor
    func testReaderNextAndPreviousReadStateTransitions() throws {
        let container = try makeContainer()
        let context = container.mainContext
        let manga = LibraryStore.upsertManga(SourceManga(url: "m", title: "M"), sourceId: 1, favorite: true, in: context)
        LibraryStore.syncChapters([
            SourceChapter(url: "c1", name: "Chapter 1", chapterNumber: 1),
            SourceChapter(url: "c2", name: "Chapter 2", chapterNumber: 2),
            SourceChapter(url: "c3", name: "Chapter 3", chapterNumber: 3),
            SourceChapter(url: "c4", name: "Chapter 4", chapterNumber: 4),
        ], for: manga, in: context)
        let ordered = manga.sortedChapters
        XCTAssertEqual(ordered.map(\.url), ["c1", "c2", "c3", "c4"])

        // Next to Chapter 3 marks every earlier chapter read.
        LibraryStore.markChaptersBeforeRead(manga: manga, chapter: ordered[2])
        XCTAssertEqual(ordered.map(\.read), [true, true, false, false])

        // Prepare later progress, then Previous to Chapter 2 marks every
        // chapter after it unread and resets saved pages, leaving Chapter 2 alone.
        ordered[1].read = true
        ordered[1].lastPageRead = 3
        ordered[2].read = true
        ordered[2].lastPageRead = 4
        ordered[3].read = true
        ordered[3].lastPageRead = 9
        LibraryStore.markChaptersAfterUnread(manga: manga, chapter: ordered[1])
        XCTAssertTrue(ordered[0].read)
        XCTAssertTrue(ordered[1].read)
        XCTAssertEqual(ordered[1].lastPageRead, 3)
        XCTAssertFalse(ordered[2].read)
        XCTAssertEqual(ordered[2].lastPageRead, 0)
        XCTAssertFalse(ordered[3].read)
        XCTAssertEqual(ordered[3].lastPageRead, 0)
    }

    @MainActor
    private func makeContainer() throws -> ModelContainer {
        try ModelContainer(
            for: MangaRecord.self,
            ChapterRecord.self,
            CategoryRecord.self,
            HistoryRecord.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: true)
        )
    }
}
