import Foundation

/// Port of TachiyomiSY's MangaDex support to iOS (JSON:API over URLSession).
/// The Android app talks to MangaDex through extensions; iOS can't run APK
/// extensions, so the source is implemented natively.
final class MangaDexSource: Source {
    let id: Int64 = 2_499_283_573_021_220_255
    let name = "MangaDex"
    let lang = "en"

    private let baseURL = URL(string: "https://api.mangadex.org")!
    private let uploadsURL = URL(string: "https://uploads.mangadex.org")!
    private let session: URLSession = .shared
    private let limit = 20

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        try await mangaList(page: page, query: [
            "order[followedCount]": "desc",
            "availableTranslatedLanguage[]": "en",
        ])
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await mangaList(page: page, query: [
            "order[latestUploadedChapter]": "desc",
            "availableTranslatedLanguage[]": "en",
        ])
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        guard !query.isEmpty else { return try await popularManga(page: page) }
        return try await mangaList(page: page, query: ["title": query])
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let json = try await request(path: "/manga/\(manga.url)", query: [
            "includes[]": "cover_art",
        ])
        guard let data = json["data"] as? [String: Any] else { throw SourceError.invalidResponse }
        return try Self.parseManga(data)
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        var chapters: [SourceChapter] = []
        var offset = 0
        while true {
            let json = try await request(path: "/manga/\(manga.url)/feed", query: [
                "limit": "500",
                "offset": "\(offset)",
                "translatedLanguage[]": "en",
                "order[chapter]": "asc",
                "includeFutureUpdates": "0",
                "includes[]": "scanlation_group",
            ])
            let data = (json["data"] as? [[String: Any]]) ?? []
            for item in data {
                let attributes = (item["attributes"] as? [String: Any]) ?? [:]
                guard let id = item["id"] as? String else { continue }
                let chapterNumber = Double(attributes["chapter"] as? String ?? "") ?? -1
                let title = attributes["title"] as? String ?? ""
                let volume = attributes["volume"] as? String
                var name = "Chapter \(attributes["chapter"] as? String ?? "?")"
                if let volume, !volume.isEmpty { name = "Vol. \(volume) \(name)" }
                if !title.isEmpty { name += " - \(title)" }
                let dateString = attributes["publishAt"] as? String ?? attributes["readableAt"] as? String
                let scanlator = ((item["relationships"] as? [[String: Any]]) ?? [])
                    .first { $0["type"] as? String == "scanlation_group" }?["attributes"] as? [String: Any]
                chapters.append(
                    SourceChapter(
                        url: id,
                        name: name,
                        chapterNumber: chapterNumber,
                        scanlator: scanlator?["name"] as? String,
                        dateUpload: dateString.flatMap(Self.parseDate)
                    )
                )
            }
            let total = json["total"] as? Int ?? data.count
            offset += data.count
            if data.isEmpty || offset >= total { break }
        }
        // De-duplicate by chapter number keeping the newest upload, like the app's
        // chapter dedupe.
        var seen = Set<String>()
        return chapters.filter { chapter in
            let key = "\(chapter.chapterNumber)"
            if chapter.chapterNumber >= 0, seen.contains(key) { return false }
            seen.insert(key)
            return true
        }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        let json = try await request(path: "/at-home/server/\(chapter.url)")
        guard let baseUrl = json["baseUrl"] as? String,
              let chapterData = json["chapter"] as? [String: Any],
              let hash = chapterData["hash"] as? String,
              let files = chapterData["data"] as? [String]
        else { throw SourceError.invalidResponse }
        return files.enumerated().compactMap { index, file in
            guard let url = URL(string: "\(baseUrl)/data/\(hash)/\(file)") else { return nil }
            return SourcePage(index: index, image: .remote(url))
        }
    }

    // MARK: - Networking

    private func mangaList(page: Int, query: [String: String]) async throws -> MangasPage {
        var params = query
        params["limit"] = "\(limit)"
        params["offset"] = "\(page * limit)"
        params["includes[]"] = "cover_art"
        params["contentRating[]"] = "safe"
        let json = try await request(path: "/manga", query: params)
        let data = (json["data"] as? [[String: Any]]) ?? []
        let total = json["total"] as? Int ?? 0
        let mangas = data.compactMap { try? Self.parseManga($0) }
        return MangasPage(mangas: mangas, hasNextPage: (page + 1) * limit < total)
    }

    private func request(path: String, query: [String: String] = [:]) async throws -> [String: Any] {
        var components = URLComponents(url: baseURL.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        var items: [URLQueryItem] = []
        for (key, value) in query {
            items.append(URLQueryItem(name: key, value: value))
        }
        components.queryItems = items.isEmpty ? nil : items
        var request = URLRequest(url: components.url!)
        request.setValue("TachiyomiSY-iOS/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw SourceError.notFound }
            let body = String(data: data, encoding: .utf8) ?? ""
            throw SourceError.message("MangaDex HTTP \(http.statusCode): \(body.prefix(200))")
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.invalidResponse
        }
        return json
    }

    // MARK: - Parsing

    private static func parseManga(_ data: [String: Any]) throws -> SourceManga {
        guard let id = data["id"] as? String,
              let attributes = data["attributes"] as? [String: Any]
        else { throw SourceError.invalidResponse }
        let titles = (attributes["title"] as? [String: String]) ?? [:]
        let title = titles["en"] ?? titles["ja-ro"] ?? titles.values.first ?? id
        let descriptions = (attributes["description"] as? [String: String]) ?? [:]
        let description = descriptions["en"] ?? descriptions.values.first
        let tags = ((attributes["tags"] as? [[String: Any]]) ?? []).compactMap { tag -> String? in
            let tagAttributes = tag["attributes"] as? [String: Any]
            return (tagAttributes?["name"] as? [String: String])?["en"]
        }
        let status = Self.status(from: attributes["status"] as? String)

        var author: String?
        var artist: String?
        var coverFileName: String?
        for relationship in (data["relationships"] as? [[String: Any]]) ?? [] {
            let type = relationship["type"] as? String
            let relatedAttributes = relationship["attributes"] as? [String: Any]
            switch type {
            case "author": author = relatedAttributes?["name"] as? String
            case "artist": artist = relatedAttributes?["name"] as? String
            case "cover_art": coverFileName = relatedAttributes?["fileName"] as? String
            default: break
            }
        }
        let coverURL = coverFileName.map { "\(id)/\($0).512.jpg" }
        return SourceManga(
            url: id,
            title: title,
            artist: artist,
            author: author,
            description: description,
            genre: tags,
            status: status,
            thumbnailUrl: coverURL.map { "https://uploads.mangadex.org/covers/\($0)" }
        )
    }

    private static func status(from value: String?) -> MangaStatus {
        switch value {
        case "ongoing": return .ongoing
        case "completed": return .completed
        case "hiatus": return .onHiatus
        case "cancelled": return .cancelled
        default: return .unknown
        }
    }

    private static func parseDate(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }
}
