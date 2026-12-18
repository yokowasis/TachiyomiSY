import Foundation

/// Native iOS port of the Keiyoushi Goda extension (manhuascans.org), based on
/// the `goda` multisrc library.
final class GodaSource: Source {
    let id: Int64 = 4_273_874_799_952_447_458
    let name = "Goda"
    let lang = "en"

    private let baseURL = URL(string: "https://manhuascans.org")!
    private let session = URLSession.shared

    // MARK: - Source

    func popularManga(page: Int) async throws -> MangasPage {
        try await parseMangaList(getHTML("/hots/page/\(page + 1)"))
    }

    func latestUpdates(page: Int) async throws -> MangasPage {
        try await parseMangaList(getHTML("/newss/page/\(page + 1)"))
    }

    func searchManga(query: String, page: Int) async throws -> MangasPage {
        if query.isEmpty {
            return try await popularManga(page: page)
        }
        let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query
        return try await parseMangaList(getHTML("/s/\(encoded)?page=\(page + 1)"))
    }

    func mangaDetails(manga: SourceManga) async throws -> SourceManga {
        let document = HTMLDocument.parse(try await getHTML(mangaURL(manga)))
        let main = document.first(tag: "main") ?? document
        let h1 = main.first(tag: "h1")

        let statusText = h1?.first(tag: "span")?.textContent.lowercased() ?? ""
        let status: MangaStatus
        switch true {
        case statusText.contains("ongoing"): status = .ongoing
        case statusText.contains("completed"): status = .completed
        case statusText.contains("hiatus"): status = .onHiatus
        case statusText.contains("cancelled"): status = .cancelled
        default: status = .unknown
        }

        let author = main.findAll(tag: "div")
            .first { $0.textContent.contains("Author:") }?
            .first(tag: "a")?.first(tag: "span")?.textContent

        let genres = main.findAll(tag: "div")
            .first { $0.textContent.contains("Genres:") }?
            .findAll(tag: "a")
            .compactMap { $0.first(tag: "span")?.textContent.trimmingCharacters(in: CharacterSet(charactersIn: " ,")) }
            .filter { !$0.isEmpty } ?? []

        let tags = main.findAll(tag: "a")
            .filter { ($0.attr("href") ?? "").contains("/manga-tag/") }
            .compactMap { $0.first(tag: "span")?.textContent.trimmingCharacters(in: .whitespacesAndNewlines) }
            .map { $0.hasPrefix("#") ? String($0.dropFirst()) : $0 }

        var result = manga
        result.title = h1?.ownTextContent ?? manga.title
        result.author = author
        result.description = main.first(tag: "p")?.textContent
        result.genre = genres + tags
        result.status = status
        result.thumbnailUrl = document.first(tag: "img", classes: ["object-cover"])?.attr("src")
        return result
    }

    func chapterList(manga: SourceManga) async throws -> [SourceChapter] {
        let document = HTMLDocument.parse(try await getHTML(mangaURL(manga)))
        guard let mangaId = document.first(id: "mangachapters")?.attr("data-mid") else {
            throw SourceError.message("Could not find manga id")
        }
        let chapterDocument = HTMLDocument.parse(
            try await getHTML("/manga/get?mid=\(mangaId)&mode=all", xhr: true)
        )
        return chapterDocument.findAll(tag: "div", classes: ["chapteritem"]).reversed().compactMap { item -> SourceChapter? in
            guard let anchor = item.first(tag: "a"), let href = anchor.attr("href") else { return nil }
            let chapterId = anchor.attr("data-cs") ?? ""
            let name = anchor.attr("data-ct") ?? anchor.textContent
            let key = href.components(separatedBy: "/manga/").last?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? href
            return SourceChapter(
                url: "\(key)#\(mangaId)/\(chapterId)",
                name: name,
                chapterNumber: ChapterRecognition.parse(name: name).number
            )
        }
    }

    func pageList(chapter: SourceChapter) async throws -> [SourcePage] {
        let pieces = chapter.url.components(separatedBy: "#")
        let ids = (pieces.count > 1 ? pieces[1] : "").components(separatedBy: "/")
        guard ids.count > 1, !ids[0].isEmpty, !ids[1].isEmpty else {
            throw SourceError.message("Refresh manga")
        }
        let html = try await getHTML("/chapter/getcontent?m=\(ids[0])&c=\(ids[1])", xhr: true)
        let document = HTMLDocument.parse(html)
        let images = document.first(id: "chapcontent")?.findAll(tag: "img") ?? []
        return images.compactMap { image -> URL? in
            let source = image.attr("data-src").flatMap { $0.isEmpty ? nil : $0 } ?? image.attr("src") ?? ""
            guard !source.isEmpty, !source.contains("/offer/"),
                  let url = URL(string: source, relativeTo: baseURL)?.absoluteURL
            else { return nil }
            return url
        }.enumerated().map { SourcePage(index: $0.offset, image: .remote($0.element)) }
    }

    // MARK: - Helpers

    private func mangaURL(_ manga: SourceManga) -> String {
        "/manga/\(manga.url)"
    }

    private func parseMangaList(_ html: String) -> MangasPage {
        let document = HTMLDocument.parse(html)
        let mangas = document.findAll(tag: "div", classes: ["cardlist"]).flatMap { list in
            list.findAll(tag: "a").compactMap { anchor -> SourceManga? in
                guard let href = anchor.attr("href"), href.contains("/manga/"),
                      let titleElement = anchor.first(tag: "h3"),
                      let image = anchor.first(tag: "img")
                else { return nil }
                let key = href.components(separatedBy: "/manga/").last?.trimmingCharacters(in: CharacterSet(charactersIn: "/")) ?? href
                var thumbnail = image.attr("src")
                if let src = thumbnail, src.contains("url="),
                   let components = URLComponents(string: src),
                   let target = components.queryItems?.first(where: { $0.name == "url" })?.value {
                    thumbnail = target
                }
                return SourceManga(url: key, title: titleElement.textContent, thumbnailUrl: thumbnail)
            }
        }
        let hasNext = document.first(tag: "a", attribute: "aria-label", attributeValue: "NEXT")?.first(tag: "button") != nil
        return MangasPage(mangas: mangas, hasNextPage: hasNext)
    }

    private func getHTML(_ path: String, xhr: Bool = false) async throws -> String {
        guard let url = URL(string: path, relativeTo: baseURL)?.absoluteURL else { throw SourceError.notFound }
        var request = URLRequest(url: url)
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1",
            forHTTPHeaderField: "User-Agent"
        )
        if xhr {
            request.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
            request.setValue(baseURL.absoluteString, forHTTPHeaderField: "Referer")
        }
        request.timeoutInterval = 30
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw SourceError.invalidResponse }
        guard (200 ..< 300).contains(http.statusCode) else {
            if http.statusCode == 404 { throw SourceError.notFound }
            throw SourceError.message("Goda HTTP \(http.statusCode)")
        }
        return String(data: data, encoding: .utf8) ?? ""
    }
}
