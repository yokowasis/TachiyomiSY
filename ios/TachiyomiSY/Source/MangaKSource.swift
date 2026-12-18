import Foundation

/// Native iOS port of the Keiyoushi MangaK extension (mangak.io).
/// The Android extension is a Kotlin/JVM APK; this reimplements it with
/// URLSession + JSONSerialization so it can run inside the iOS app.
final class MangaKSource: Source {
    /// Matches the source id from the Keiyoushi extension index.
    let id: Int64 = 5_020_395_055_978_987_501
    let name = "MangaK"
    let lang = "en"

    private let baseURL = URL(string: "https://mangak.io")!
    private let apiURL = URL(string: "https://api.mangak.io")!
    private let pageLimit = 24
    private let session = URLSession.shared

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        try await search(page: page, query: nil, sort: "views_today")
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await search(page: page, query: nil, sort: "latest")
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await search(page: page, query: trimmed.isEmpty ? nil : String(trimmed.prefix(50)), sort: nil)
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let props = try await fetchPageProps(path: manga.url)
        guard let initial = props["initialManga"] as? [String: Any] else {
            throw SourceError.message("Could not find manga details")
        }
        var details = Self.parseManga(initial)
        details.url = manga.url
        return details
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let mangaId = try await resolveMangaId(for: manga)
        var components = URLComponents(url: apiURL.appendingPathComponent("titles/\(mangaId)/chapters"), resolvingAgainstBaseURL: false)!
        // The chapter list is edge-cached for a day; bust it like the extension does.
        components.queryItems = [URLQueryItem(name: "cv", value: String(Int(Date().timeIntervalSince1970 * 1000)))]
        let json = try await getJSON(components.url!)
        let data = json["data"] as? [String: Any]
        let items = data?["chapters"] as? [[String: Any]] ?? []
        return items.compactMap { item -> SourceChapter? in
            guard let name = item["name"] as? String else { return nil }
            let slug = item["slug"] as? String
            let url = item["url"] as? String ?? slug.map { "/\($0)" }
            guard let url else { return nil }
            return SourceChapter(
                url: url,
                name: name,
                chapterNumber: ChapterRecognition.parse(name: name).number,
                scanlator: nil,
                dateUpload: Self.parseDate(item["updated_at"] as? String)
            )
        }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        let props = try await fetchPageProps(path: chapter.url)
        guard let initial = props["initialChapter"] as? [String: Any] else {
            throw SourceError.message("Could not find pages")
        }
        var urls = (initial["images"] as? [String]) ?? []
        if urls.isEmpty {
            urls = (initial["pages"] as? [[String: Any]] ?? []).compactMap { $0["url"] as? String }
        }
        guard !urls.isEmpty else { throw SourceError.message("Could not find pages") }
        return urls.enumerated().compactMap { index, string in
            guard let url = URL(string: string) else { return nil }
            return SourcePage(index: index, image: .remote(url))
        }
    }

    // MARK: - Search

    private func search(page: Int, query: String?, sort: String?) async throws -> MangasPage {
        var components = URLComponents(url: apiURL.appendingPathComponent("titles/search"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "page", value: "\(page + 1)"),
            URLQueryItem(name: "limit", value: "\(pageLimit)"),
        ]
        if let sort { items.append(URLQueryItem(name: "sort", value: sort)) }
        if let query { items.append(URLQueryItem(name: "q", value: query)) }
        components.queryItems = items

        let json = try await getJSON(components.url!)
        let data = json["data"] as? [String: Any]
        let mangas = (data?["items"] as? [[String: Any]] ?? []).compactMap { item -> SourceManga? in
            guard let title = item["name"] as? String, let slug = item["slug"] as? String else { return nil }
            return SourceManga(
                url: item["url"] as? String ?? "/\(slug)",
                title: title,
                thumbnailUrl: item["cover"] as? String
            )
        }
        let hasNext = ((data?["pagination"] as? [String: Any])?["has_next"] as? Bool) ?? false
        return MangasPage(mangas: mangas, hasNextPage: hasNext)
    }

    // MARK: - Helpers

    /// Manga URLs are "/titles/<id>-<slug>"; the id is needed for the chapter API.
    private func resolveMangaId(for manga: SourceManga) async throws -> String {
        if let id = Self.idFromPath(manga.url) { return id }
        let props = try await fetchPageProps(path: manga.url)
        guard let initial = props["initialManga"] as? [String: Any], let id = initial["id"] as? String else {
            throw SourceError.message("Could not resolve manga id")
        }
        return id
    }

    private static func idFromPath(_ path: String) -> String? {
        let components = path.split(separator: "/").map(String.init)
        guard components.count >= 2, components[0] == "titles" else { return nil }
        return components[1].split(separator: "-").first.map(String.init)
    }

    private func fetchPageProps(path: String) async throws -> [String: Any] {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else { throw SourceError.notFound }
        let html = try await getHTML(url)
        guard let props = Self.extractNextPageProps(html) else {
            throw SourceError.message("Could not read Next.js page data")
        }
        return props
    }

    /// Extracts props.pageProps from the `__NEXT_DATA__` script, like
    /// `extractNextJs` in the extension helpers.
    static func extractNextPageProps(_ html: String) -> [String: Any]? {
        guard let regex = try? NSRegularExpression(
            pattern: #"<script id="__NEXT_DATA__" type="application/json"[^>]*>(.*?)</script>"#,
            options: [.dotMatchesLineSeparators]
        ),
            let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
            let range = Range(match.range(at: 1), in: html),
            let data = String(html[range]).data(using: .utf8),
            let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let props = (json["props"] as? [String: Any])?["pageProps"] as? [String: Any]
        else { return nil }
        return props
    }

    private static func parseManga(_ data: [String: Any]) -> SourceManga {
        let title = data["name"] as? String ?? "Unknown"
        let author = ((data["authors"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.joined(separator: ", ")
        let artist = ((data["artists"] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String }.joined(separator: ", ")

        var genres: [String] = []
        if let typeName = (data["type"] as? [String: Any])?["name"] as? String, typeName.lowercased() != "other" {
            genres.append(typeName.prefix(1).uppercased() + typeName.dropFirst())
        }
        for key in ["demographics", "formats", "genres"] {
            genres.append(contentsOf: ((data[key] as? [[String: Any]]) ?? []).compactMap { $0["name"] as? String })
        }
        var seen = Set<String>()
        genres = genres.filter { seen.insert($0.lowercased()).inserted }

        let status: MangaStatus
        switch (data["status"] as? String)?.lowercased() {
        case "ongoing": status = .ongoing
        case "completed": status = .completed
        case "hiatus": status = .onHiatus
        case "cancelled": status = .cancelled
        default: status = .unknown
        }

        return SourceManga(
            url: "/\(data["slug"] as? String ?? "")",
            title: title,
            artist: artist.isEmpty ? nil : artist,
            author: author.isEmpty ? nil : author,
            description: data["summary"] as? String,
            genre: genres,
            status: status,
            thumbnailUrl: data["cover"] as? String
        )
    }

    private static func parseDate(_ string: String?) -> Date? {
        guard let string else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: string) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: string)
    }

    // MARK: - Networking

    private func getJSON(_ url: URL) async throws -> [String: Any] {
        var request = URLRequest(url: url)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("TachiyomiSY-iOS/0.1", forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        try Self.validate(response)
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SourceError.invalidResponse
        }
        return json
    }

    private func getHTML(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("text/html", forHTTPHeaderField: "Accept")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        try Self.validate(response)
        guard let html = String(data: data, encoding: .utf8) else { throw SourceError.invalidResponse }
        return html
    }

    private static func validate(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw SourceError.notFound }
            throw SourceError.message("MangaK HTTP \(http.statusCode)")
        }
    }
}
