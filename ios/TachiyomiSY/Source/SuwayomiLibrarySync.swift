import Foundation
import SwiftData

/// Two-way library sync between the app's local library and the Suwayomi
/// server's library.
///
/// - Pull: server library entries are added to the local library (favorite),
///   with their chapters and read state.
/// - Push: locally favorited Suwayomi entries that are missing on the server are
///   added there.
/// - Removals are intentionally not propagated; unfavoriting locally leaves the
///   server entry alone (and vice versa), so no reading data is ever destroyed by
///   a sync.
@MainActor
enum SuwayomiLibrarySync {
    struct Result {
        var pulled = 0
        var pushed = 0
        var error: String?

        var summary: String {
            if let error { return error }
            return "Pulled \(pulled) · pushed \(pushed)"
        }
    }

    static func sync(in context: ModelContext) async -> Result {
        var result = Result()
        guard SuwayomiSettings.isConfigured else {
            result.error = "Configure your Suwayomi server in Settings first"
            return result
        }

        do {
            // 1. Pull: server library -> local library.
            var serverNodes: [[String: Any]] = []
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
                let nodes = (list["nodes"] as? [[String: Any]]) ?? []
                serverNodes.append(contentsOf: nodes)
                offset += nodes.count
                let total = list["totalCount"] as? Int ?? 0
                if nodes.isEmpty || offset >= total { break }
            }

            let serverIds = Set(serverNodes.compactMap { $0["id"] as? Int })
            for node in serverNodes {
                guard let id = node["id"] as? Int else { continue }
                let remote = SuwayomiSource.manga(from: node)
                let record = LibraryStore.upsertManga(
                    remote,
                    sourceId: SuwayomiSource.sourceId,
                    favorite: true,
                    in: context
                )
                // Fetch chapters for entries that don't have them yet; existing
                // entries get read-state updates when opened or updated.
                if record.chapters.isEmpty,
                   let chapters = try? await SuwayomiSource.fetchChapters(mangaId: id) {
                    LibraryStore.syncChapters(chapters, for: record, in: context)
                }
                result.pulled += 1
            }

            // 2. Push: local favorites missing on the server.
            let sourceId = SuwayomiSource.sourceId
            let localFavorites = try context.fetch(
                FetchDescriptor<MangaRecord>(predicate: #Predicate { $0.sourceId == sourceId && $0.favorite })
            )
            for manga in localFavorites {
                guard let id = Int(manga.url.components(separatedBy: "/").last ?? ""),
                      !serverIds.contains(id)
                else { continue }
                _ = try await SuwayomiAPI.graphQL(
                    "mutation { updateManga(input: {id: \(id), patch: {inLibrary: true}}) { manga { id inLibrary } } }"
                )
                result.pushed += 1
            }

            try context.save()
        } catch {
            result.error = error.localizedDescription
        }
        return result
    }
}
