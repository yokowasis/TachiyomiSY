import Foundation

/// Native iOS port of the Keiyoushi Komiku extension (komiku.org, Indonesian).
final class KomikuSource: Source {
    let id: Int64 = 4_838_485_846_640_015_979
    let name = "Komiku"
    let lang = "id"

    private let baseURL = URL(string: "https://komiku.org")!
    private let apiURL = URL(string: "https://api.komiku.org")!
    private let session = URLSession.shared

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        var path = "other/hot/"
        if page > 0 { path += "page/\(page + 1)/" }
        return try await mangaList(path: path, query: [URLQueryItem(name: "orderby", value: "meta_value_num")])
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await mangaList(path: mangaPath(page), query: [URLQueryItem(name: "orderby", value: "modified")])
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        try await mangaList(
            path: mangaPath(page),
            query: query.isEmpty ? [] : [URLQueryItem(name: "s", value: query)]
        )
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let document = HTMLDocument.parse(try await getHTML(resolve(manga.url)))
        var result = manga

        var description = document.first(id: "Sinopsis")?.findAll(tag: "p").first?.textContent
            ?? document.first(tag: "p", classes: ["desc"], attribute: "itemprop", attributeValue: "description")?.textContent
        let table = document.first(tag: "table", classes: ["inftable"])
        if let alt = cell(after: ["Judul Indonesia", "Judul Alternatif"], in: table)?.textContent, !alt.isEmpty {
            description = [description, "Judul Alternatif: \(alt)"].compactMap { $0 }.joined(separator: "\n\n")
        }
        result.description = description
        result.author = cell(after: ["Pengarang", "Komikus", "Author"], in: table)?.textContent
        if let status = cell(after: ["Status"], in: table)?.textContent {
            result.status = Self.parseStatus(status)
        }
        result.genre = document.first(tag: "ul", classes: ["genre"])?
            .findAll(tag: "li", classes: ["genre"])
            .flatMap { $0.findAll(tag: "a").flatMap { $0.findAll(tag: "span") } }
            .compactMap { $0.textContent.isEmpty ? nil : $0.textContent } ?? []
        if let thumbnail = document.first(tag: "div", classes: ["ims"])?.first(tag: "img")?.attr("src")
            ?? document.first(tag: "img", attribute: "itemprop", attributeValue: "image")?.attr("src") {
            result.thumbnailUrl = thumbnail.removingQuery
        }
        return result
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let document = HTMLDocument.parse(try await getHTML(resolve(manga.url)))
        let rows = document.first(id: "Daftar_Chapter")?.findAll(tag: "tr") ?? []
        return rows
            .filter { $0.first(tag: "td", classes: ["judulseries"]) != nil }
            .compactMap { row -> SourceChapter? in
                guard let anchor = row.first(tag: "a"), let href = anchor.attr("href") else { return nil }
                let chapterName = anchor.textContent
                let dateText = row.first(tag: "td", classes: ["tanggalseries"])?.textContent
                return SourceChapter(
                    url: Self.path(from: href, base: baseURL),
                    name: chapterName,
                    chapterNumber: ChapterRecognition.parse(name: chapterName).number,
                    dateUpload: Self.parseDate(dateText)
                )
            }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        let chapterURL = resolve(chapter.url)
        let document = HTMLDocument.parse(try await getHTML(chapterURL))
        let images = document.first(id: "Baca_Komik")?.findAll(tag: "img", attribute: "data-src") ?? []
        return images
            .filter { !($0.attr("data-src") ?? "").contains("komiku-promosi") }
            .enumerated()
            .compactMap { index, image -> SourcePage? in
                guard let source = image.attr("data-src"),
                      let url = URL(string: source, relativeTo: chapterURL)?.absoluteURL
                else { return nil }
                return SourcePage(index: index, image: .remote(url))
            }
    }

    // MARK: - Helpers

    private func mangaPath(_ page: Int) -> String {
        page > 0 ? "manga/page/\(page + 1)" : "manga"
    }

    private func mangaList(path: String, query: [URLQueryItem]) async throws -> MangasPage {
        var components = URLComponents(url: URL(string: path, relativeTo: apiURL)!.absoluteURL, resolvingAgainstBaseURL: false)!
        components.queryItems = query.isEmpty ? nil : query
        let document = HTMLDocument.parse(try await getHTML(components.url!))

        let mangas = document.findAll(tag: "div", classes: ["bge"]).compactMap { node -> SourceManga? in
            guard let title = node.first(tag: "h3")?.textContent,
                  let anchor = node.findAll(tag: "a").first(where: { $0.first(tag: "h3") != nil }),
                  let href = anchor.attr("href")
            else { return nil }
            return SourceManga(
                url: Self.path(from: href, base: baseURL),
                title: title,
                thumbnailUrl: anchor.first(tag: "img")?.attr("src")?.removingQuery
            )
        }
        let hasNext = document.first(tag: "span", attribute: "hx-get") != nil || mangas.count >= 10
        return MangasPage(mangas: mangas, hasNextPage: hasNext)
    }

    private func cell(after labels: [String], in table: HTMLNode?) -> HTMLNode? {
        guard let table else { return nil }
        for row in table.findAll(tag: "tr") {
            let cells = row.children.filter { $0.tag == "td" || $0.tag == "th" }
            if let index = cells.firstIndex(where: { cell in
                labels.contains { cell.textContent.localizedCaseInsensitiveContains($0) }
            }), index + 1 < cells.count {
                return cells[index + 1]
            }
        }
        return nil
    }

    private func resolve(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)?.absoluteURL ?? baseURL
    }

    private static func path(from href: String, base: URL) -> String {
        guard let url = URL(string: href, relativeTo: base) else { return href }
        var path = url.path
        if href.hasSuffix("/"), !path.hasSuffix("/") { path += "/" }
        return path
    }

    static func parseStatus(_ text: String) -> MangaStatus {
        let value = text.lowercased()
        if value.contains("ongoing") || value.contains("on going") { return .ongoing }
        if value.contains("end") || value.contains("completed") || value.contains("tamat") { return .completed }
        return .unknown
    }

    /// Indonesian dates: "dd/MM/yyyy" or relative ("2 jam lalu").
    static func parseDate(_ text: String?) -> Date? {
        guard let text = text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        if text.contains("lalu") {
            let parts = text.components(separatedBy: " lalu")[0].split(separator: " ")
            guard parts.count >= 2, let amount = Int(parts[0]) else { return nil }
            let seconds: TimeInterval
            switch parts[1] {
            case "detik": seconds = 1
            case "menit": seconds = 60
            case "jam": seconds = 3600
            case "hari": seconds = 86_400
            case "minggu": seconds = 604_800
            case "bulan": seconds = 2_592_000
            case "tahun": seconds = 31_536_000
            default: return nil
            }
            return Date().addingTimeInterval(-Double(amount) * seconds)
        }
        let formatter = DateFormatter()
        formatter.dateFormat = "dd/MM/yyyy"
        formatter.timeZone = TimeZone(identifier: "Asia/Jakarta")
        return formatter.date(from: text)
    }

    // MARK: - Networking

    private func getHTML(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue("id-ID,id;q=0.9,en-US;q=0.8,en;q=0.7", forHTTPHeaderField: "Accept-Language")
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw SourceError.notFound }
            throw SourceError.message("Komiku HTTP \(http.statusCode)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}

extension String {
    var removingQuery: String {
        guard var components = URLComponents(string: self) else { return self }
        components.query = nil
        return components.url?.absoluteString ?? self
    }
}
