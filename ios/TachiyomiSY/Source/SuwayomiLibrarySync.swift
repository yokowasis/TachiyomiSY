import Foundation
import SwiftData

/// Two-way library sync between the app's local library and the Suwayomi
/// server's library.
///
/// - Pull: server library entries are added/updated locally (favorite), with
///   chapters and read state for new entries.
/// - Push: locally favorited Suwayomi entries missing on the server are added.
/// - Deletions: an entry removed on either side is removed on the other side,
///   using the snapshot of the last successful sync so a brand-new local
///   favorite is never mistaken for a stale one.
@MainActor
enum SuwayomiLibrarySync {
    struct Result {
        var pulled = 0
        var pushed = 0
        var removedLocal = 0
        var removedServer = 0
        var error: String?

        var summary: String {
            if let error { return error }
            return "Pulled \(pulled) · pushed \(pushed) · removed \(removedLocal) local, \(removedServer) server"
        }
    }

    /// Manga ids known to be in the library after the last successful sync.
    private static let snapshotKey = "suwayomiLibrarySnapshot"

    /// Pure decision step, unit tested.
    struct Plan {
        /// In the snapshot and gone from the server: un-favorite locally.
        var unfavoriteLocal: Set<Int> = []
        /// In the snapshot and on the server, but gone locally: delete on server.
        var removeFromServer: Set<Int> = []
        /// New local favorites: add to the server.
        var pushAdditions: Set<Int> = []
    }

    static func plan(serverIds: Set<Int>, lastIds: Set<Int>, localFavorites: [Int: Bool]) -> Plan {
        var plan = Plan()
        // A device with no Suwayomi records at all (fresh install, cleared data)
        // must not interpret a stale snapshot as "everything was deleted
        // locally" and wipe the server library. Pull-only in that case.
        guard !localFavorites.isEmpty else { return plan }
        plan.unfavoriteLocal = lastIds.subtracting(serverIds).filter { localFavorites[$0] == true }
        // Only an explicit local removal (record still exists, unfavorited)
        // propagates to the server. A missing record is ambiguous - it could be
        // a wiped install - so it never deletes server data.
        plan.removeFromServer = lastIds.intersection(serverIds).filter { localFavorites[$0] == false }
        plan.pushAdditions = Set(
            localFavorites.filter { $0.value }.map(\.key)
                .filter { !serverIds.contains($0) && !lastIds.contains($0) }
        )
        return plan
    }

    static func sync(in context: ModelContext) async -> Result {
        var result = Result()
        guard SuwayomiSettings.isConfigured else {
            result.error = "Configure your Suwayomi server in Settings first"
            return result
        }

        do {
            let serverNodes = try await fetchServerLibrary()
            let serverIds = Set(serverNodes.compactMap { $0["id"] as? Int })
            let lastIds = Set(
                (UserDefaults.standard.string(forKey: snapshotKey) ?? "")
                    .split(separator: ",")
                    .compactMap { Int($0) }
            )

            let sourceId = SuwayomiSource.sourceId
            let local = try context.fetch(
                FetchDescriptor<MangaRecord>(predicate: #Predicate { $0.sourceId == sourceId })
            )
            var localById: [Int: MangaRecord] = [:]
            for record in local {
                if let id = Int(record.url.components(separatedBy: "/").last ?? "") {
                    localById[id] = record
                }
            }
            let localFavorites = localById.mapValues(\.favorite)
            let plan = Self.plan(serverIds: serverIds, lastIds: lastIds, localFavorites: localFavorites)

            // 1. Server deletions -> local.
            for id in plan.unfavoriteLocal {
                localById[id]?.favorite = false
                result.removedLocal += 1
            }

            // 2. Local deletions -> server.
            var removedOnServer: Set<Int> = []
            for id in plan.removeFromServer.sorted() {
                if (try? await setServerLibrary(id: id, inLibrary: false)) != nil {
                    removedOnServer.insert(id)
                    result.removedServer += 1
                }
            }

            // 3. Pull server library (skip entries deleted locally just now).
            for node in serverNodes {
                guard let id = node["id"] as? Int, !removedOnServer.contains(id) else { continue }
                let remote = SuwayomiSource.manga(from: node)
                let record = LibraryStore.upsertManga(
                    remote,
                    sourceId: sourceId,
                    favorite: true,
                    in: context
                )
                if record.chapters.isEmpty,
                   let chapters = try? await SuwayomiSource.fetchChapters(mangaId: id) {
                    LibraryStore.syncChapters(chapters, for: record, in: context)
                }
                result.pulled += 1
            }

            // 4. Push new local favorites.
            var addedOnServer: Set<Int> = []
            for id in plan.pushAdditions.sorted() {
                if (try? await setServerLibrary(id: id, inLibrary: true)) != nil {
                    addedOnServer.insert(id)
                    result.pushed += 1
                }
            }

            // 5. Remember what the server library holds now.
            let snapshot = serverIds.subtracting(removedOnServer).union(addedOnServer)
            UserDefaults.standard.set(
                snapshot.sorted().map(String.init).joined(separator: ","),
                forKey: snapshotKey
            )
            try context.save()
        } catch {
            result.error = error.localizedDescription
        }
        return result
    }

    // MARK: - Server

    private static func fetchServerLibrary() async throws -> [[String: Any]] {
        var nodes: [[String: Any]] = []
        var offset = 0
        let pageSize = 100
        while true {
            let data = try await SuwayomiAPI.graphQL(
                """
                query($offset: Int) {
                  mangas(condition: {inLibrary: true}, order: [{by: TITLE, byType: ASC}], first: \(pageSize), offset: $offset) {
                    totalCount
                    nodes { id title author artist description genre status thumbnailUrl sourceId url }
                  }
                }
                """,
                variables: ["offset": offset]
            )
            guard let list = data["mangas"] as? [String: Any] else { break }
            let page = (list["nodes"] as? [[String: Any]]) ?? []
            nodes.append(contentsOf: page)
            offset += page.count
            let total = list["totalCount"] as? Int ?? 0
            if page.isEmpty || offset >= total { break }
        }
        return nodes
    }

    private static func setServerLibrary(id: Int, inLibrary: Bool) async throws {
        _ = try await SuwayomiAPI.graphQL(
            "mutation { updateManga(input: {id: \(id), patch: {inLibrary: \(inLibrary)}}) { manga { id inLibrary } } }"
        )
    }
}
