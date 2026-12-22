import Foundation
import Observation
import SwiftData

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

    /// Queue entries persisted across launches (records can't be encoded).
    private struct StoredItem: Codable {
        var manga: PersistentIdentifier
        var chapter: PersistentIdentifier
    }

    private static let storedItemsKey = "downloadQueuePending"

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
        persist()
        start()
    }

    func cancel(chapterKey: String) {
        pending.removeAll { $0.chapter.key == chapterKey }
        if active?.chapter.key == chapterKey {
            runTask?.cancel()
        }
        persist()
    }

    func cancelAll() {
        pending.removeAll()
        runTask?.cancel()
        persist()
    }

    /// Re-queues downloads interrupted by the app being terminated. Chapters
    /// that finished in the background are skipped (they're downloaded now).
    func restore(in context: ModelContext) {
        guard active == nil, pending.isEmpty else { return }
        guard let data = UserDefaults.standard.data(forKey: Self.storedItemsKey),
              let items = try? JSONDecoder().decode([StoredItem].self, from: data) else { return }
        UserDefaults.standard.removeObject(forKey: Self.storedItemsKey)
        for item in items {
            guard let manga = context.model(for: item.manga) as? MangaRecord,
                  let chapter = context.model(for: item.chapter) as? ChapterRecord else { continue }
            enqueue([chapter], manga: manga)
        }
    }

    private func persist() {
        let items = ([active].compactMap { $0 } + pending).map {
            StoredItem(manga: $0.manga.persistentModelID, chapter: $0.chapter.persistentModelID)
        }
        if items.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.storedItemsKey)
        } else if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.storedItemsKey)
        }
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
            persist()
            do {
                guard let source = SourceManager.shared.source(for: item.manga) else {
                    throw SourceError.notFound
                }
                let pages = try await withRetry { try await source.pageList(chapter: item.chapter.toSourceChapter()) }
                _ = try await withRetry {
                    try await DownloadStore.download(manga: item.manga, chapter: item.chapter, pages: pages)
                }
                completedCount += 1
            } catch is CancellationError {
                break
            } catch {
                failedCount += 1
                lastError = "\(item.chapter.name): \(error.localizedDescription)"
            }
            active = nil
            persist()
        }
        if Task.isCancelled {
            pending.removeAll()
        }
        active = nil
        isRunning = false
        runTask = nil
        persist()
    }

    /// Retries transient network failures (timeouts while the app was
    /// suspended, lost connections) before giving up on a chapter.
    private func withRetry<T>(attempts: Int = 3, _ operation: () async throws -> T) async throws -> T {
        var remaining = attempts
        while true {
            do {
                return try await operation()
            } catch {
                remaining -= 1
                guard remaining > 0, Self.isTransient(error) else { throw error }
                try await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private static func isTransient(_ error: Error) -> Bool {
        guard let urlError = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .notConnectedToInternet, .cannotConnectToHost]
            .contains(urlError.code)
    }
}
