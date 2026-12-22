import Foundation
import UIKit

/// Downloads reader pages with a background `URLSession`, so a chapter keeps
/// downloading while the app is suspended (screen locked) or terminated by the
/// system. Jobs are persisted: after a relaunch the outstanding tasks are
/// delivered to the new session and the chapter is finalized without any UI.
final class BackgroundDownloadSession: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let shared = BackgroundDownloadSession()
    static let identifier = "eu.kanade.tachiyomisy.ios.downloads"
    private static let jobsKey = "backgroundDownloadJobs"

    private struct StoredJob: Codable {
        var id: String
        var destination: String
        var temp: String
        var pageCount: Int
        var done: Set<Int>
    }

    private struct PageInfo: Codable {
        var job: String
        var index: Int
        var file: String
    }

    private let lock = NSLock()
    private var jobs: [String: StoredJob] = [:]
    private var waiters: [String: CheckedContinuation<Void, Error>] = [:]
    private var finished: [String: Result<Void, Error>] = [:]
    private var completionHandler: (() -> Void)?
    private var session: URLSession!

    private override init() {
        super.init()
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.isDiscretionary = false
        configuration.sessionSendsLaunchEvents = true
        configuration.httpMaximumConnectionsPerHost = 3
        // A suspended app can leave a page transferring for a long time; the
        // 60 s defaults would fail it with "The request timed out".
        configuration.timeoutIntervalForRequest = 3600
        configuration.timeoutIntervalForResource = 60 * 60 * 24 * 7
        configuration.waitsForConnectivity = true
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        if let data = UserDefaults.standard.data(forKey: Self.jobsKey),
           let stored = try? JSONDecoder().decode([StoredJob].self, from: data) {
            jobs = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
        }
    }

    func setCompletionHandler(_ handler: @escaping () -> Void) {
        lock.lock()
        completionHandler = handler
        lock.unlock()
    }

    /// Downloads `pages` into `temp`, then moves the finished chapter to
    /// `destination`. The transfer continues in the background; after a
    /// relaunch the move happens without anyone awaiting it.
    func download(destination: URL, temp: URL, pages: [(index: Int, url: URL)], pageCount: Int) async throws {
        // A job left over from a previous process may have lost its tasks
        // (e.g. the app was force-quit): finish or drop it instead of waiting
        // forever.
        if let existing = existingJobID(for: destination) {
            let tasks = await allTasks()
            if !tasks.contains(where: { Self.pageInfo($0)?.job == existing }) {
                let complete = isComplete(existing)
                finalize(existing, error: complete ? nil : CancellationError())
                if complete { return }
            }
        }
        let jobID = prepare(destination: destination, temp: temp, pages: pages, pageCount: pageCount)
        try await wait(for: jobID)
    }

    private func existingJobID(for destination: URL) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return jobs.values.first { $0.destination == destination.path }?.id
    }

    private func isComplete(_ jobID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return jobs[jobID].map { $0.done.count >= $0.pageCount } ?? true
    }

    private func allTasks() async -> [URLSessionTask] {
        await withCheckedContinuation { continuation in
            session.getAllTasks { continuation.resume(returning: $0) }
        }
    }

    private func prepare(destination: URL, temp: URL, pages: [(index: Int, url: URL)], pageCount: Int) -> String {
        lock.lock()
        if let existing = jobs.values.first(where: { $0.destination == destination.path }) {
            let id = existing.id
            lock.unlock()
            return id
        }
        let job = StoredJob(
            id: UUID().uuidString,
            destination: destination.path,
            temp: temp.path,
            pageCount: pageCount,
            done: Self.savedIndices(in: temp)
        )
        jobs[job.id] = job
        persistLocked()
        lock.unlock()

        for page in pages {
            let task = session.downloadTask(with: PageImageLoader.request(for: page.url))
            let info = PageInfo(job: job.id, index: page.index, file: String(format: "%03d.jpg", page.index + 1))
            task.taskDescription = (try? JSONEncoder().encode(info)).flatMap { String(data: $0, encoding: .utf8) }
            task.resume()
        }
        return job.id
    }

    private static func savedIndices(in directory: URL) -> Set<Int> {
        let files = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return Set(files.compactMap { Int($0.deletingPathExtension().lastPathComponent).map { $0 - 1 } })
    }

    private func wait(for jobID: String) async throws {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if let result = finished.removeValue(forKey: jobID) {
                    lock.unlock()
                    continuation.resume(with: result)
                } else {
                    waiters[jobID] = continuation
                    lock.unlock()
                }
            }
        } onCancel: {
            cancel(jobID: jobID)
        }
    }

    private func cancel(jobID: String) {
        lock.lock()
        guard jobs[jobID] != nil else {
            lock.unlock()
            return
        }
        lock.unlock()
        finalize(jobID, error: CancellationError())
        session.getAllTasks { tasks in
            for task in tasks where Self.pageInfo(task)?.job == jobID {
                task.cancel()
            }
        }
    }

    /// Removes the job, finishes or discards the chapter, and resumes whoever
    /// was waiting for it.
    private func finalize(_ jobID: String, error: Error?) {
        lock.lock()
        guard let job = jobs.removeValue(forKey: jobID) else {
            lock.unlock()
            return
        }
        persistLocked()
        let waiter = waiters.removeValue(forKey: jobID)
        lock.unlock()

        let temp = URL(fileURLWithPath: job.temp)
        let destination = URL(fileURLWithPath: job.destination)
        let result: Result<Void, Error>
        if let error {
            DownloadStore.discardDownload(temp: temp)
            result = .failure(error)
        } else {
            do {
                try DownloadStore.finishDownload(temp: temp, destination: destination)
                result = .success(())
            } catch {
                DownloadStore.discardDownload(temp: temp)
                result = .failure(error)
            }
        }
        if let waiter {
            waiter.resume(with: result)
        } else {
            lock.lock()
            finished[jobID] = result
            lock.unlock()
        }
    }

    private func persistLocked() {
        let stored = Array(jobs.values)
        if stored.isEmpty {
            UserDefaults.standard.removeObject(forKey: Self.jobsKey)
        } else if let data = try? JSONEncoder().encode(stored) {
            UserDefaults.standard.set(data, forKey: Self.jobsKey)
        }
    }

    private static func pageInfo(_ task: URLSessionTask) -> PageInfo? {
        guard let description = task.taskDescription?.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(PageInfo.self, from: description)
    }

    // MARK: - URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let info = Self.pageInfo(downloadTask) else { return }
        lock.lock()
        guard let job = jobs[info.job] else {
            lock.unlock()
            return
        }
        lock.unlock()

        do {
            guard PageImageLoader.isValidImage(contentsOf: location) else {
                throw SourceError.message("Page \(info.index + 1) is not an image")
            }
            let temp = URL(fileURLWithPath: job.temp)
            try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
            let target = temp.appendingPathComponent(info.file)
            try? FileManager.default.removeItem(at: target)
            try FileManager.default.moveItem(at: location, to: target)

            lock.lock()
            jobs[info.job]?.done.insert(info.index)
            let complete = jobs[info.job].map { $0.done.count >= $0.pageCount } ?? false
            lock.unlock()
            if complete { finalize(info.job, error: nil) }
        } catch {
            finalize(info.job, error: error)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let info = Self.pageInfo(task) else { return }
        finalize(info.job, error: error)
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        lock.lock()
        let handler = completionHandler
        completionHandler = nil
        lock.unlock()
        if let handler {
            DispatchQueue.main.async(execute: handler)
        }
    }
}

/// Hands the background-session relaunch callback back to `BackgroundDownloadSession`.
final class DownloadAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == BackgroundDownloadSession.identifier else {
            completionHandler()
            return
        }
        BackgroundDownloadSession.shared.setCompletionHandler(completionHandler)
    }
}
