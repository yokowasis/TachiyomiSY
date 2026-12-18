import Foundation
import SwiftData

/// Persistent manga entry. Mirrors `tachiyomi.domain.manga.model.Manga` from the
/// Android project, flattened for SwiftData. A manga becomes part of the library
/// when `favorite` is true.
@Model
final class MangaRecord {
    /// Stable identity: "<sourceId>:<url>".
    @Attribute(.unique) var key: String
    var sourceId: Int64
    var url: String

    var title: String
    var author: String?
    var artist: String?
    var synopsis: String?
    /// Comma separated tags (the Android app stores a list).
    var genre: String?
    var status: Int
    var thumbnailUrl: String?
    /// File name of a locally cached cover, if any.
    var coverPath: String?

    var favorite: Bool
    var dateAdded: Date
    var lastReadAt: Date?
    /// Comma separated category names.
    var categories: String
    var notes: String

    @Relationship(deleteRule: .cascade, inverse: \ChapterRecord.manga)
    var chapters: [ChapterRecord] = []

    init(
        sourceId: Int64,
        url: String,
        title: String,
        author: String? = nil,
        artist: String? = nil,
        synopsis: String? = nil,
        genre: String? = nil,
        status: Int = 0,
        thumbnailUrl: String? = nil,
        favorite: Bool = false,
        categories: String = ""
    ) {
        self.key = "\(sourceId):\(url)"
        self.sourceId = sourceId
        self.url = url
        self.title = title
        self.author = author
        self.artist = artist
        self.synopsis = synopsis
        self.genre = genre
        self.status = status
        self.thumbnailUrl = thumbnailUrl
        self.favorite = favorite
        self.dateAdded = Date()
        self.categories = categories
        self.notes = ""
    }

    var genreList: [String] {
        (genre ?? "").split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var categoryList: [String] {
        categories.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    var unreadCount: Int { chapters.filter { !$0.read }.count }

    var sortedChapters: [ChapterRecord] {
        chapters.sorted { lhs, rhs in
            if lhs.chapterNumber != rhs.chapterNumber { return lhs.chapterNumber < rhs.chapterNumber }
            return lhs.sourceOrder < rhs.sourceOrder
        }
    }

    func toSourceManga() -> SourceManga {
        SourceManga(
            url: url,
            title: title,
            artist: artist,
            author: author,
            description: synopsis,
            genre: genreList,
            status: MangaStatus(rawValue: status) ?? .unknown,
            thumbnailUrl: thumbnailUrl
        )
    }
}

/// Persistent chapter entry. Mirrors `tachiyomi.domain.chapter.model.Chapter`.
@Model
final class ChapterRecord {
    @Attribute(.unique) var key: String
    var url: String
    var name: String
    var chapterNumber: Double
    var scanlator: String?
    var dateUpload: Date?
    var dateFetch: Date
    var read: Bool
    var bookmark: Bool
    var lastPageRead: Int
    var sourceOrder: Int
    var manga: MangaRecord?

    init(
        mangaKey: String,
        url: String,
        name: String,
        chapterNumber: Double = -1,
        scanlator: String? = nil,
        dateUpload: Date? = nil,
        read: Bool = false,
        bookmark: Bool = false,
        lastPageRead: Int = 0,
        sourceOrder: Int = 0
    ) {
        self.key = "\(mangaKey):\(url)"
        self.url = url
        self.name = name
        self.chapterNumber = chapterNumber
        self.scanlator = scanlator
        self.dateUpload = dateUpload
        self.dateFetch = Date()
        self.read = read
        self.bookmark = bookmark
        self.lastPageRead = lastPageRead
        self.sourceOrder = sourceOrder
    }

    func toSourceChapter() -> SourceChapter {
        SourceChapter(
            url: url,
            name: name,
            chapterNumber: chapterNumber,
            scanlator: scanlator,
            dateUpload: dateUpload
        )
    }
}

/// Library category ("Dynamic category" in TachiyomiSY is a different feature;
/// this maps to the classic category concept).
@Model
final class CategoryRecord {
    @Attribute(.unique) var name: String
    var order: Int

    init(name: String, order: Int = 0) {
        self.name = name
        self.order = order
    }
}

/// Reading history entry.
@Model
final class HistoryRecord {
    @Attribute(.unique) var id: UUID
    var mangaKey: String
    var mangaTitle: String
    var chapterKey: String
    var chapterName: String
    var thumbnailUrl: String?
    var readAt: Date
    var lastPageRead: Int

    init(
        mangaKey: String,
        mangaTitle: String,
        chapterKey: String,
        chapterName: String,
        thumbnailUrl: String?,
        lastPageRead: Int
    ) {
        self.id = UUID()
        self.mangaKey = mangaKey
        self.mangaTitle = mangaTitle
        self.chapterKey = chapterKey
        self.chapterName = chapterName
        self.thumbnailUrl = thumbnailUrl
        self.readAt = Date()
        self.lastPageRead = lastPageRead
    }
}
