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
    private static var chains: [Int: Task<Void, Never>] = [:]

    static func chapterChanged(chapterId: Int, isRead: Bool? = nil, lastPageRead: Int? = nil) {
        guard SuwayomiSettings.isConfigured else { return }
        var patch: [String] = []
        if let isRead { patch.append("isRead: \(isRead)") }
        if let lastPageRead { patch.append("lastPageRead: \(lastPageRead)") }
        guard !patch.isEmpty else { return }

        let mutation = "mutation { updateChapter(input: {id: \(chapterId), patch: {\(patch.joined(separator: ", "))}}) { chapter { id isRead lastPageRead } } }"
        let previous = chains[chapterId]
        chains[chapterId] = Task { @MainActor in
            _ = await previous?.value
            _ = try? await SuwayomiAPI.graphQL(mutation)
            chains[chapterId] = nil
        }
    }

    /// Bulk variant used when many chapters change at once (e.g. mark previous as read).
    static func chaptersChanged(chapterIds: [Int], isRead: Bool) {
        guard SuwayomiSettings.isConfigured, !chapterIds.isEmpty else { return }
        let ids = chapterIds.map(String.init).joined(separator: ", ")
        let mutation = "mutation { updateChapters(input: {ids: [\(ids)], patch: {isRead: \(isRead)}}) { chapters { id isRead } } }"
        Task { @MainActor in
            _ = try? await SuwayomiAPI.graphQL(mutation)
        }
    }
}
