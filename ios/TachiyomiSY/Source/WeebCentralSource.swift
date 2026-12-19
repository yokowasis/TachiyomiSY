import Foundation

/// Native iOS port of the Keiyoushi Weeb Central extension (weebcentral.com).
final class WeebCentralSource: Source {
    let id: Int64 = 2_131_019_126_180_322_627
    let name = "Weeb Central"
    let lang = "en"

    private let baseURL = URL(string: "https://weebcentral.com")!
    private let session = URLSession.shared
    private let fetchLimit = 32

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        try await search(page: page, text: "", sort: "Popularity")
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await search(page: page, text: "", sort: "Latest Updates")
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        try await search(page: page, text: query, sort: "")
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let document = HTMLDocument.parse(try await getHTML(resolve(manga.url)))
        let sections = document.findAll(tag: "section", attribute: "x-data").first?
            .children.filter { $0.tag == "section" } ?? []
        var result = manga

        if let left = sections.first {
            result.thumbnailUrl = sourceImage(left) ?? result.thumbnailUrl
            let author = listValue(in: left, label: "Author", element: "a").joined(separator: ", ")
            result.author = author.isEmpty ? result.author : author
            result.genre = listValue(in: left, label: "Tag", element: "a")
                + listValue(in: left, label: "Type", element: "a")
            if let status = listValue(in: left, label: "Status", element: "a").first {
                result.status = Self.parseStatus(status)
            }
        }
        if sections.count > 1 {
            let right = sections[1]
            result.title = right.first(tag: "h1")?.textContent ?? result.title
            result.description = right.findAll(tag: "li")
                .first { $0.first(tag: "strong")?.textContent.contains("Description") == true }?
                .first(tag: "p")?.textContent
        }
        return result
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let document = HTMLDocument.parse(try await getHTML(resolve(manga.url)))
        var items = chapterAnchors(in: document)

        // The series page only renders recent chapters; the full list fragment
        // completes it when the server returns it.
        let seriesId = manga.url.split(separator: "/").dropFirst().first.map(String.init) ?? ""
        if !seriesId.isEmpty,
           let full = try? HTMLDocument.parse(await getHTML(resolve("/series/\(seriesId)/full-chapter-list"))) {
            items.append(contentsOf: chapterAnchors(in: full))
        }

        var seen = Set<String>()
        let unique = items.filter { seen.insert($0.href).inserted }
        let names = unique.map(\.name)
        let useIndexing = names.contains {
            $0.range(of: #"\b(Season|S)\s*\d+"#, options: [.regularExpression, .caseInsensitive]) != nil
        }
        return unique.enumerated().map { index, item in
            SourceChapter(
                url: item.href,
                name: item.name,
                chapterNumber: useIndexing ? Double(unique.count - index) : ChapterRecognition.parse(name: item.name).number,
                scanlator: item.scanlator,
                dateUpload: item.date
            )
        }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        guard var components = URLComponents(url: resolve(chapter.url + "/images"), resolvingAgainstBaseURL: false) else {
            throw SourceError.invalidResponse
        }
        components.queryItems = [
            URLQueryItem(name: "is_prev", value: "False"),
            URLQueryItem(name: "reading_style", value: "long_strip"),
        ]
        let document = HTMLDocument.parse(try await getHTML(components.url!))
        let container = document.findAll(tag: "section")
            .first { ($0.attr("x-data") ?? "").contains("scroll") } ?? document
        let images = container.findAll(tag: "img").compactMap { $0.attr("src") }
        guard !images.isEmpty else { throw SourceError.message("No pages found") }
        return images.enumerated().compactMap { index, source in
            guard let url = URL(string: source, relativeTo: baseURL)?.absoluteURL else { return nil }
            return SourcePage(index: index, image: .remote(url))
        }
    }

    // MARK: - Parsing

    private func search(page: Int, text: String, sort: String) async throws -> MangasPage {
        var components = URLComponents(url: baseURL.appendingPathComponent("search/data"), resolvingAgainstBaseURL: false)!
        var items = [
            URLQueryItem(name: "text", value: text.replacingOccurrences(of: "[!#:(),-]", with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)),
            URLQueryItem(name: "limit", value: "\(fetchLimit)"),
            URLQueryItem(name: "offset", value: "\(page * fetchLimit)"),
            URLQueryItem(name: "display_mode", value: "Full Display"),
        ]
        if !sort.isEmpty { items.append(URLQueryItem(name: "sort", value: sort)) }
        components.queryItems = items

        let document = HTMLDocument.parse(try await getHTML(components.url!))
        let mangas = document.findAll(tag: "article").flatMap { article -> [SourceManga] in
            article.children.filter { $0.tag == "section" }.flatMap { section in
                section.children.filter { $0.tag == "a" }.compactMap { anchor -> SourceManga? in
                    guard let href = anchor.attr("href") else { return nil }
                    let title = anchor.children
                        .filter { $0.tag == "div" && $0.attributes["class"] == nil }
                        .last?.textContent ?? "Untitled"
                    return SourceManga(
                        url: Self.path(from: href, base: baseURL),
                        title: title,
                        thumbnailUrl: sourceImage(anchor)
                    )
                }
            }
        }
        return MangasPage(mangas: mangas, hasNextPage: document.first(tag: "button") != nil)
    }

    private struct ChapterAnchor {
        let href: String
        let name: String
        let date: Date?
        let scanlator: String?
    }

    private func chapterAnchors(in document: HTMLNode) -> [ChapterAnchor] {
        document.findAll(tag: "a").compactMap { anchor -> ChapterAnchor? in
            guard let href = anchor.attr("href"), href.contains("/chapters/") else { return nil }
            let spans = anchor.findAll(tag: "span")
            let name = spans.first { $0.textContent.hasPrefix("Chapter") }?.textContent
                ?? spans.first { $0.classes.contains("grow") }?.findAll(tag: "span").first?.textContent
            guard let name else { return nil }
            let isOfficial = anchor.findAll(tag: "img").contains {
                ($0.attr("src") ?? "").lowercased().contains("official")
            }
            return ChapterAnchor(
                href: Self.path(from: href, base: baseURL),
                name: name,
                date: anchor.first(tag: "time")?.attr("datetime").flatMap(Self.parseDate),
                scanlator: isOfficial ? "Official" : nil
            )
        }
    }

    private func listValue(in node: HTMLNode, label: String, element: String) -> [String] {
        guard let item = node.findAll(tag: "li").first(where: {
            $0.first(tag: "strong")?.textContent.contains(label) == true
        }) else { return [] }
        return item.findAll(tag: element).map(\.textContent)
    }

    private func sourceImage(_ element: HTMLNode) -> String? {
        if let srcset = element.first(tag: "source")?.attr("srcset") {
            return srcset.replacingOccurrences(of: "small", with: "normal")
        }
        return element.first(tag: "img")?.attr("src")
    }

    private static func parseStatus(_ text: String) -> MangaStatus {
        switch text.lowercased() {
        case "ongoing": return .ongoing
        case "complete", "completed": return .completed
        case "hiatus": return .onHiatus
        case "canceled", "cancelled": return .cancelled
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

    private static func path(from href: String, base: URL) -> String {
        guard let url = URL(string: href, relativeTo: base) else { return href }
        var path = url.path
        if href.hasSuffix("/"), !path.hasSuffix("/") { path += "/" }
        return path
    }

    // MARK: - Networking

    private func resolve(_ path: String) -> URL {
        URL(string: path, relativeTo: baseURL)?.absoluteURL ?? baseURL
    }

    private func getHTML(_ url: URL) async throws -> String {
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw SourceError.notFound }
            throw SourceError.message("Weeb Central HTTP \(http.statusCode)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
