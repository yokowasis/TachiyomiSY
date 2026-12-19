import Foundation

/// Client for a Suwayomi/Tachidesk server (GraphQL API). The server runs the real
/// Android extensions, so this source exposes its library without any per-site
/// porting.
final class SuwayomiSource: Source {
    static let sourceId: Int64 = 7_300_000_000_000_000_001
    let id: Int64 = SuwayomiSource.sourceId
    let name = "Suwayomi"
    let lang = ""

    private let pageSize = 24
    private let session = URLSession.shared

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        try await libraryPage(page: page, orderBy: "TITLE", orderType: "ASC")
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await libraryPage(page: page, orderBy: "LAST_FETCHED_AT", orderType: "DESC")
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return try await popularManga(page: page) }
        // Title filtering is done client-side: the server's filter is exact-match.
        let all = try await allLibraryMangas()
        let filtered = all.filter { (($0["title"] as? String) ?? "").localizedCaseInsensitiveContains(trimmed) }
        let start = page * pageSize
        guard start < filtered.count else { return MangasPage(mangas: [], hasNextPage: false) }
        let slice = Array(filtered[start ..< min(start + pageSize, filtered.count)])
        return MangasPage(mangas: slice.map(Self.manga(from:)), hasNextPage: start + pageSize < filtered.count)
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let mangaId = try mangaId(from: manga.url)
        var node = try await mangaNode(id: mangaId)
        if (node["initialized"] as? Bool) != true {
            // Search results are stubs on the server; opening them fetches details.
            _ = try? await Self.fetchMangaAndChapters(id: mangaId, fetchManga: true, fetchChapters: true)
            node = try await mangaNode(id: mangaId)
        }
        var details = Self.manga(from: node)
        details.url = manga.url
        return details
    }

    private func mangaNode(id: Int) async throws -> [String: Any] {
        let data = try await SuwayomiAPI.graphQL(
            """
            query($id: Int!) {
              manga(id: $id) {
                id title author artist description genre status thumbnailUrl sourceId url initialized
              }
            }
            """,
            variables: ["id": id]
        )
        guard let node = data["manga"] as? [String: Any] else { throw SourceError.notFound }
        return node
    }

    static func fetchMangaAndChapters(id: Int, fetchManga: Bool, fetchChapters: Bool) async throws {
        _ = try await SuwayomiAPI.graphQL(
            """
            mutation($id: Int!) {
              fetchMangaAndChapters(input: {id: $id, fetchManga: \(fetchManga), fetchChapters: \(fetchChapters)}) {
                manga { id }
              }
            }
            """,
            variables: ["id": id]
        )
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let mangaId = try mangaId(from: manga.url)
        var chapters = try await Self.fetchChapters(mangaId: mangaId)
        if chapters.isEmpty {
            // The server hasn't fetched this entry's chapters yet.
            _ = try? await Self.fetchMangaAndChapters(id: mangaId, fetchManga: false, fetchChapters: true)
            chapters = try await Self.fetchChapters(mangaId: mangaId)
        }
        return chapters
    }

    static func fetchChapters(mangaId: Int) async throws -> [SourceChapter] {        let data = try await SuwayomiAPI.graphQL(
            """
            query($mangaId: Int!) {
              chapters(condition: {mangaId: $mangaId}, order: [{by: SOURCE_ORDER, byType: DESC}]) {
                nodes { id name chapterNumber uploadDate isRead lastPageRead pageCount scanlator }
              }
            }
            """,
            variables: ["mangaId": mangaId]
        )
        let nodes = ((data["chapters"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
        return nodes.compactMap { node -> SourceChapter? in
            guard let chapterId = node["id"] as? Int else { return nil }
            return SourceChapter(
                url: "/chapter/\(chapterId)#manga/\(mangaId)",
                name: node["name"] as? String ?? "Chapter \(chapterId)",
                chapterNumber: node["chapterNumber"] as? Double ?? -1,
                scanlator: (node["scanlator"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                dateUpload: Self.date(fromMillis: node["uploadDate"]),
                remoteRead: node["isRead"] as? Bool,
                remoteLastPageRead: node["lastPageRead"] as? Int
            )
        }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        guard let chapterId = Int(chapter.url.components(separatedBy: "#").first?.components(separatedBy: "/").last ?? "") else {
            throw SourceError.notFound
        }
        let data = try await SuwayomiAPI.graphQL(
            """
            mutation($chapterId: Int!) {
              fetchChapterPages(input: {chapterId: $chapterId}) {
                pages
              }
            }
            """,
            variables: ["chapterId": chapterId]
        )
        guard let payload = data["fetchChapterPages"] as? [String: Any],
              let paths = payload["pages"] as? [String],
              let serverURL = SuwayomiSettings.serverURL
        else { throw SourceError.invalidResponse }
        return paths.enumerated().compactMap { index, path in
            guard let url = URL(string: path, relativeTo: serverURL)?.absoluteURL else { return nil }
            return SourcePage(index: index, image: .remote(url))
        }
    }

    // MARK: - Library

    private func libraryPage(page: Int, orderBy: String, orderType: String) async throws -> MangasPage {
        let data = try await SuwayomiAPI.graphQL(
            """
            query($first: Int, $offset: Int) {
              mangas(
                condition: {inLibrary: true},
                order: [{by: \(orderBy), byType: \(orderType)}],
                first: $first,
                offset: $offset
              ) {
                totalCount
                nodes { id title author artist description genre status thumbnailUrl sourceId url }
              }
            }
            """,
            variables: ["first": pageSize, "offset": page * pageSize]
        )
        guard let list = data["mangas"] as? [String: Any] else { throw SourceError.invalidResponse }
        let nodes = (list["nodes"] as? [[String: Any]]) ?? []
        let total = list["totalCount"] as? Int ?? 0
        return MangasPage(
            mangas: nodes.map(Self.manga(from:)),
            hasNextPage: (page + 1) * pageSize < total
        )
    }

    private func allLibraryMangas() async throws -> [[String: Any]] {
        let data = try await SuwayomiAPI.graphQL(
            """
            query {
              mangas(condition: {inLibrary: true}, order: [{by: TITLE, byType: ASC}], first: 500) {
                nodes { id title author artist description genre status thumbnailUrl sourceId url }
              }
            }
            """
        )
        return ((data["mangas"] as? [String: Any])?["nodes"] as? [[String: Any]]) ?? []
    }

    // MARK: - Mapping

    static func manga(from node: [String: Any]) -> SourceManga {
        let title = node["title"] as? String ?? "Untitled"
        let thumbnail = (node["thumbnailUrl"] as? String).flatMap { path -> String? in
            guard let serverURL = SuwayomiSettings.serverURL else { return nil }
            return URL(string: path, relativeTo: serverURL)?.absoluteURL.absoluteString
        }
        let status: MangaStatus
        switch node["status"] as? String {
        case "ONGOING": status = .ongoing
        case "COMPLETED": status = .completed
        case "LICENSED": status = .licensed
        case "PUBLISHING_FINISHED": status = .publishingFinished
        case "CANCELLED": status = .cancelled
        case "ON_HIATUS": status = .onHiatus
        default: status = .unknown
        }
        return SourceManga(
            url: "/manga/\(node["id"] as? Int ?? 0)",
            title: title,
            artist: node["artist"] as? String,
            author: node["author"] as? String,
            description: node["description"] as? String,
            genre: node["genre"] as? [String] ?? [],
            status: status,
            thumbnailUrl: thumbnail
        )
    }

    private static func date(fromMillis value: Any?) -> Date? {
        guard let raw = value as? String ?? (value as? Int).map(String.init),
              let millis = Double(raw), millis > 0
        else { return nil }
        return Date(timeIntervalSince1970: millis / 1000)
    }

    /// Chapter URLs are "/chapter/<id>#manga/<mangaId>".
    static func chapterId(from url: String) -> Int? {
        let first = url.components(separatedBy: "#").first ?? url
        return Int(first.components(separatedBy: "/").last ?? "")
    }

    private func mangaId(from url: String) throws -> Int {
        guard let value = Int(url.components(separatedBy: "/").last ?? "") else { throw SourceError.notFound }
        return value
    }

    // MARK: - Global search

    /// Searches every source installed on the server, like the web UI's
    /// "search all sources" page. Results open through this source because the
    /// server stores each entry as a manga.
    func globalSearch(query: String) async -> [SearchResultsSection] {
        guard let data = try? await SuwayomiAPI.graphQL("{ sources { nodes { id displayName } } }"),
              let nodes = (data["sources"] as? [String: Any])?["nodes"] as? [[String: Any]]
        else { return [] }

        let searchable = nodes.compactMap { node -> (id: String, name: String)? in
            guard let raw = node["id"] as? String, raw != "0", let name = node["displayName"] as? String else { return nil }
            return (raw, name)
        }

        var sections: [SearchResultsSection] = []
        await withTaskGroup(of: SearchResultsSection?.self) { group in
            var iterator = searchable.makeIterator()
            let limit = 4
            var running = 0
            while running < limit, let next = iterator.next() {
                running += 1
                group.addTask { await Self.searchServer(query: query, source: next) }
            }
            for await result in group {
                if let result, !result.mangas.isEmpty { sections.append(result) }
                if let next = iterator.next() {
                    group.addTask { await Self.searchServer(query: query, source: next) }
                }
            }
        }
        return sections.sorted { $0.sourceName.localizedStandardCompare($1.sourceName) == .orderedAscending }
    }

    private static func searchServer(query: String, source: (id: String, name: String)) async -> SearchResultsSection? {
        let escaped = query
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        guard let data = try? await SuwayomiAPI.graphQL(
            "mutation { fetchSourceManga(input: {source: \"\(source.id)\", type: SEARCH, query: \"\(escaped)\", page: 1}) { mangas { id title thumbnailUrl } } }"
        ),
            let payload = data["fetchSourceManga"] as? [String: Any],
            let mangas = payload["mangas"] as? [[String: Any]]
        else { return nil }

        let mapped = mangas.compactMap { node -> SourceManga? in
            guard let id = node["id"] as? Int, let title = node["title"] as? String else { return nil }
            let thumbnail = (node["thumbnailUrl"] as? String).flatMap { path -> String? in
                guard let serverURL = SuwayomiSettings.serverURL else { return nil }
                return URL(string: path, relativeTo: serverURL)?.absoluteURL.absoluteString
            }
            return SourceManga(url: "/manga/\(id)", title: title, thumbnailUrl: thumbnail)
        }
        return SearchResultsSection(sourceId: SuwayomiSource.sourceId, sourceName: source.name, mangas: mapped)
    }
}
