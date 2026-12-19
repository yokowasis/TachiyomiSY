import Foundation
import Observation

/// Sequential download queue shared by the whole app, mirroring the Android
/// app's DownloadManager: chapters are queued and saved one at a time, so bulk
/// downloads keep running while you navigate away from the manga screen.
@MainActor
@Observable
final class DownloadQueue {
    static let shared = DownloadQueue()

    struct Item: Identifiable {
        let manga: MangaRecord
        let chapter: ChapterRecord
        var id: String { chapter.key }
    }

    private(set) var pending: [Item] = []
    private(set) var active: Item?
    private(set) var completedCount = 0
    private(set) var failedCount = 0
    private(set) var lastError: String?
    private(set) var isRunning = false

    @ObservationIgnored private var runTask: Task<Void, Never>?

    private init() {}

    func isQueued(_ chapterKey: String) -> Bool {
        active?.chapter.key == chapterKey || pending.contains { $0.chapter.key == chapterKey }
    }

    /// Queues chapters that aren't already downloaded or queued, in the given order.
    func enqueue(_ chapters: [ChapterRecord], manga: MangaRecord) {
        var added = 0
        for chapter in chapters
        where !isQueued(chapter.key) && !DownloadStore.isDownloaded(manga: manga, chapter: chapter) {
            pending.append(Item(manga: manga, chapter: chapter))
            added += 1
        }
        guard added > 0 else { return }
        start()
    }

    func cancel(chapterKey: String) {
        pending.removeAll { $0.chapter.key == chapterKey }
        if active?.chapter.key == chapterKey {
            runTask?.cancel()
        }
    }

    func cancelAll() {
        pending.removeAll()
        runTask?.cancel()
    }

    private func start() {
        guard runTask == nil else { return }
        isRunning = true
        runTask = Task { [weak self] in
            await self?.run()
        }
    }

    private func run() async {
        while !pending.isEmpty {
            if Task.isCancelled { break }
            let item = pending.removeFirst()
            active = item
            do {
                guard let source = SourceManager.shared.source(for: item.manga) else {
                    throw SourceError.notFound
                }
                let pages = try await source.pageList(chapter: item.chapter.toSourceChapter())
                _ = try await DownloadStore.download(manga: item.manga, chapter: item.chapter, pages: pages)
                completedCount += 1
            } catch is CancellationError {
                break
            } catch {
                failedCount += 1
                lastError = "\(item.chapter.name): \(error.localizedDescription)"
            }
            active = nil
        }
        if Task.isCancelled {
            pending.removeAll()
        }
        active = nil
        isRunning = false
        runTask = nil
    }
}
