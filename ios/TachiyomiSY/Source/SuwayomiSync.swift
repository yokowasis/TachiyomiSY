import Foundation

/// Thin GraphQL client for a Suwayomi server, shared by the source and the
/// two-way read-state sync.
enum SuwayomiAPI {
    static func graphQL(_ query: String, variables: [String: Any] = [:]) async throws -> [String: Any] {
        guard let serverURL = SuwayomiSettings.serverURL else {
            throw SourceError.message("Configure your Suwayomi server in Settings")
        }
        var request = URLRequest(url: serverURL.appendingPathComponent("api/graphql"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let authorization = SuwayomiSettings.authorizationHeader {
            request.setValue(authorization, forHTTPHeaderField: "Authorization")
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        request.timeoutInterval = 60

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 401 { throw SourceError.message("Suwayomi login failed - check Settings") }
            throw SourceError.message("Suwayomi HTTP \(http.statusCode)")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.invalidResponse
        }
        if let errors = json["errors"] as? [[String: Any]],
           let message = errors.first?["message"] as? String {
            throw SourceError.message(message)
        }
        guard let payload = json["data"] as? [String: Any] else { throw SourceError.invalidResponse }
        return payload
    }
}

/// Pushes locally changed read state back to the Suwayomi server so multiple
/// devices stay in sync. Updates for one chapter are serialized so a slow request
/// can't overwrite a newer one.
@MainActor
enum SuwayomiSync {
    private final class Chain {
        var task: Task<Void, Never>?
        var token = 0
    }

    private static var chains: [Int: Chain] = [:]
    private static var nextToken = 0

    private static func makeToken() -> Int {
        nextToken += 1
        return nextToken
    }

    static func chapterChanged(chapterId: Int, isRead: Bool? = nil, lastPageRead: Int? = nil) {
        guard SuwayomiSettings.isConfigured else { return }
        var patch: [String] = []
        if let isRead { patch.append("isRead: \(isRead)") }
        if let lastPageRead { patch.append("lastPageRead: \(lastPageRead)") }
        guard !patch.isEmpty else { return }

        let mutation = "mutation { updateChapter(input: {id: \(chapterId), patch: {\(patch.joined(separator: ", "))}}) { chapter { id isRead lastPageRead } } }"
        let chain = chains[chapterId] ?? Chain()
        chains[chapterId] = chain
        let previous = chain.task
        let token = makeToken()
        chain.token = token
        let task = Task { @MainActor in
            _ = await previous?.value
            _ = try? await SuwayomiAPI.graphQL(mutation)
            if chain.token == token, chains[chapterId] === chain {
                chain.task = nil
                chains[chapterId] = nil
            }
        }
        chain.task = task
    }

    /// Bulk variant used when many chapters change at once (e.g. mark previous
    /// as read, or mark later chapters unread while resetting page progress).
    /// It waits for pending per-chapter writes and blocks later writes to the
    /// same chapters, so progress saves can't land out of order.
    static func chaptersChanged(chapterIds: [Int], isRead: Bool, lastPageRead: Int? = nil) {
        guard SuwayomiSettings.isConfigured, !chapterIds.isEmpty else { return }
        let ids = chapterIds.map(String.init).joined(separator: ", ")
        var patch = "isRead: \(isRead)"
        if let lastPageRead { patch += ", lastPageRead: \(lastPageRead)" }
        let mutation = "mutation { updateChapters(input: {ids: [\(ids)], patch: {\(patch)}}) { chapters { id isRead lastPageRead } } }"
        let previousTasks = chapterIds.compactMap { chains[$0]?.task }
        let token = makeToken()
        let task = Task { @MainActor in
            for previous in previousTasks {
                _ = await previous.value
            }
            _ = try? await SuwayomiAPI.graphQL(mutation)
            for id in chapterIds {
                if let chain = chains[id], chain.token == token {
                    chain.task = nil
                    chains[id] = nil
                }
            }
        }
        for id in chapterIds {
            let chain = chains[id] ?? Chain()
            chains[id] = chain
            chain.token = token
            chain.task = task
        }
    }
}
