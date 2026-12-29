import SwiftData
import SwiftUI

/// Port of the manga detail screen: cover header, metadata, favorite toggle,
/// chapter list with filters, downloads and "continue reading".
struct MangaDetailView: View {
    @Environment(\.modelContext) private var context

    @State private var manga: MangaRecord?
    private let sourceId: Int64?
    private let remote: SourceManga?

    init(manga: MangaRecord) {
        _manga = State(initialValue: manga)
        self.sourceId = nil
        self.remote = nil
    }

    init(sourceId: Int64, remote: SourceManga) {
        _manga = State(initialValue: nil)
        self.sourceId = sourceId
        self.remote = remote
    }

    var body: some View {
        Group {
            if let manga {
                MangaDetailContent(manga: manga)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(manga?.title ?? remote?.title ?? "Manga")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if manga == nil, let sourceId, let remote {
                manga = LibraryStore.upsertManga(remote, sourceId: sourceId, in: context)
                try? context.save()
            }
        }
    }
}

private struct MangaDetailContent: View {
    @Bindable var manga: MangaRecord
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @AppStorage("chapterSortDescending") private var sortDescending = true
    @AppStorage("readerMode") private var readerModeRaw = ReaderMode.pagedLTR.rawValue

    @State private var readerRoute: ReaderRoute?
    @State private var refreshing = false
    @State private var errorText: String?
    @State private var showingCategories = false
    @State private var descriptionExpanded = false
    @State private var chapterFilter: ChapterFilter
    @State private var scanlatorFilter: String?
    @State private var downloadMessage: String?

    init(manga: MangaRecord) {
        self.manga = manga
        _chapterFilter = State(initialValue: MangaFilterPreferences.chapterFilter(for: manga.key))
        _scanlatorFilter = State(initialValue: MangaFilterPreferences.scanlatorFilter(for: manga.key))
    }

    private var downloadQueue: DownloadQueue { .shared }

    private var source: (any Source)? { SourceManager.shared.source(id: manga.sourceId) }

    private var scanlators: [String] {
        Array(
            Set(
                manga.chapters
                    .compactMap { $0.scanlator?.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
            )
        ).sorted()
    }

    /// Chapters matching the active filters, in reading order (ascending).
    private var filteredChapters: [ChapterRecord] {
        LibraryStore.filteredChapters(for: manga, filter: chapterFilter, scanlator: scanlatorFilter)
    }

    private var chapters: [ChapterRecord] {
        var items = filteredChapters
        if sortDescending { items.reverse() }
        return items
    }

    var body: some View {
        List {
            Section {
                header
                    .listRowSeparator(.hidden)
            }
            Section {
                ForEach(chapters) { chapter in
                    chapterRow(chapter)
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("chapterRow.\(chapter.key)")
                        .onTapGesture { open(chapter) }
                        .swipeActions(edge: .leading, allowsFullSwipe: true) {
                            Button {
                                LibraryStore.markRead(chapter, read: !chapter.read)
                                try? context.save()
                            } label: {
                                Label(chapter.read ? "Unread" : "Read", systemImage: chapter.read ? "circle" : "checkmark.circle")
                            }
                            .tint(chapter.read ? .gray : .blue)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button {
                                chapter.bookmark.toggle()
                                try? context.save()
                            } label: {
                                Label("Bookmark", systemImage: "bookmark")
                            }
                            .tint(.orange)
                            downloadButton(chapter)
                        }
                        .contextMenu {
                            Button {
                                open(chapter)
                            } label: { Label("Read", systemImage: "book") }
                            Button {
                                LibraryStore.markRead(chapter, read: !chapter.read)
                                try? context.save()
                            } label: {
                                Label(chapter.read ? "Mark as unread" : "Mark as read", systemImage: "checkmark.circle")
                            }
                            Button {
                                LibraryStore.markPreviousChaptersRead(manga: manga, chapter: chapter)
                                try? context.save()
                            } label: {
                                Label("Mark previous chapters as read", systemImage: "checkmark.circle.fill")
                            }
                            Button {
                                chapter.bookmark.toggle()
                                try? context.save()
                            } label: { Label("Bookmark", systemImage: "bookmark") }
                            downloadButton(chapter)
                            Button {
                                downloadQueue.enqueue(chaptersFrom(chapter), manga: manga)
                            } label: { Label("Download this & after", systemImage: "arrow.down.circle") }
                        }
                }
            } header: {
                HStack {
                    Text("Chapters (\(chapters.count))")
                    Spacer()
                    Menu {
                        Picker("Filter", selection: $chapterFilter) {
                            ForEach(ChapterFilter.allCases) { filter in
                                Text(filter.label).tag(filter)
                            }
                        }
                        if !scanlators.isEmpty {
                            Picker("Scanlator", selection: $scanlatorFilter) {
                                Text("All scanlators").tag(String?.none)
                                ForEach(scanlators, id: \.self) { scanlator in
                                    Text(scanlator).tag(String?.some(scanlator))
                                }
                            }
                        }
                        Divider()
                        Button {
                            sortDescending.toggle()
                        } label: {
                            Label(sortDescending ? "Oldest first" : "Newest first", systemImage: "arrow.up.arrow.down")
                        }
                        Divider()
                        Button {
                            manga.chapters.forEach { $0.read = true }
                            try? context.save()
                        } label: { Label("Mark all as read", systemImage: "checkmark.circle") }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
        .listStyle(.plain)
        .refreshable { await refresh() }
        .contentMargins(.bottom, 64, for: .scrollContent)
        .overlay(alignment: .bottomTrailing) {
            // Same floating button as the Android manga screen.
            if hasUnreadChapters {
                Button {
                    if let chapter = LibraryStore.continueChapter(for: manga, in: context) {
                        open(chapter)
                    }
                } label: {
                    Label(resumeLabel, systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .background(Color.accentColor, in: Capsule())
                        .foregroundStyle(.white)
                        .shadow(radius: 6, y: 3)
                }
                .padding(.trailing, 16)
                .padding(.bottom, 12)
                .accessibilityIdentifier("resumeReading")
            }
        }
        .task {
            // Tachiyomi refreshes details/chapters on open; this also keeps
            // scanlators and synced read state current.
            await refresh()
            validateScanlatorFilter()
        }
        .onChange(of: chapterFilter) { _, filter in
            MangaFilterPreferences.setChapterFilter(filter, for: manga.key)
        }
        .onChange(of: scanlatorFilter) { _, scanlator in
            MangaFilterPreferences.setScanlatorFilter(scanlator, for: manga.key)
        }
        .overlay {
            if refreshing, manga.chapters.isEmpty { ProgressView() }
        }
        .alert("Error", isPresented: Binding(get: { errorText != nil }, set: { if !$0 { errorText = nil } })) {
            Button("OK", role: .cancel) { errorText = nil }
        } message: {
            Text(errorText ?? "")
        }
        .alert("Download", isPresented: Binding(get: { downloadMessage != nil }, set: { if !$0 { downloadMessage = nil } })) {
            Button("OK", role: .cancel) { downloadMessage = nil }
        } message: {
            Text(downloadMessage ?? "")
        }
        .onChange(of: downloadQueue.lastError) { _, error in
            if let error { downloadMessage = error }
        }
        .sheet(isPresented: $showingCategories) {
            CategoryEditor(manga: manga)
        }
        .fullScreenCover(item: $readerRoute) { route in
            ReaderView(manga: route.manga, chapter: route.chapter, chapters: route.chapters)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 14) {
                MangaCoverImage(urlString: manga.thumbnailUrl)
                    .frame(width: 110, height: 158)
                    .clipShape(RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 6) {
                    Text(manga.title)
                        .font(.headline)
                        .fixedSize(horizontal: false, vertical: true)
                    if let author = manga.author, !author.isEmpty {
                        Text("Author: \(author)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    if let artist = manga.artist, !artist.isEmpty, artist != manga.author {
                        Text("Artist: \(artist)")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Text(statusText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !manga.genreList.isEmpty {
                        Text(manga.genreList.prefix(5).joined(separator: " · "))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                    }
                    Text(source?.name ?? "Unknown source")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            if let synopsis = manga.synopsis, !synopsis.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(synopsis.replacingOccurrences(of: "<br>", with: "\n").strippingHTML)
                        .font(.footnote)
                        .lineLimit(descriptionExpanded ? nil : 4)
                    Button(descriptionExpanded ? "Show less" : "Show more") {
                        descriptionExpanded.toggle()
                    }
                    .font(.caption.weight(.medium))
                }
            }

            HStack(spacing: 10) {
                Button {
                    if let chapter = LibraryStore.continueChapter(for: manga, in: context) {
                        open(chapter)
                    }
                } label: {
                    Label(continueLabel, systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(manga.chapters.isEmpty)

                Button {
                    manga.favorite.toggle()
                    try? context.save()
                } label: {
                    Image(systemName: manga.favorite ? "heart.fill" : "heart")
                        .frame(width: 34, height: 22)
                }
                .buttonStyle(.bordered)
                .tint(.pink)
                .accessibilityLabel(manga.favorite ? "Remove from library" : "Add to library")

                Menu {
                    Button {
                        Task { await refresh() }
                    } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                    Button {
                        showingCategories = true
                    } label: { Label("Categories", systemImage: "tag") }
                    if let source {
                        NavigationLink { SourceBrowseView(source: source) } label: {
                            Label("Open source", systemImage: "globe")
                        }
                    }
                    Divider()
                    Button {
                        downloadQueue.enqueue(filteredChapters, manga: manga)
                    } label: { Label("Download all", systemImage: "arrow.down.circle") }
                    Button {
                        downloadQueue.enqueue(filteredChapters.filter { !$0.read }, manga: manga)
                    } label: { Label("Download unread", systemImage: "arrow.down.circle.dotted") }
                    Button {
                        downloadQueue.enqueue(nextChapters(10), manga: manga)
                    } label: { Label("Download next 10", systemImage: "arrow.down.circle.dotted") }
                    if downloadQueue.isRunning {
                        Button(role: .destructive) {
                            downloadQueue.cancelAll()
                        } label: { Label("Cancel downloads", systemImage: "xmark.circle") }
                    }
                    Divider()
                    Button(role: .destructive) {
                        SuwayomiLibrarySync.recordDeletion(manga: manga)
                        if manga.favorite {
                            manga.favorite = false
                        } else {
                            context.delete(manga)
                        }
                        try? context.save()
                        dismiss()
                    } label: {
                        Label(manga.favorite ? "Remove from library" : "Delete", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 34, height: 22)
                }
                .buttonStyle(.bordered)
            }

            if downloadQueue.isRunning || !downloadQueue.pending.isEmpty {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(downloadStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button("Cancel") { downloadQueue.cancelAll() }
                        .font(.caption)
                }
            }
        }
    }

    private var downloadStatus: String {
        let remaining = downloadQueue.pending.count + (downloadQueue.active == nil ? 0 : 1)
        if let active = downloadQueue.active {
            return "Downloading \(active.chapter.name) · \(remaining) left"
        }
        return "\(remaining) chapter(s) queued"
    }

    private var continueLabel: String {
        let hasProgress = LibraryStore.lastReadChapter(for: manga, in: context) != nil
            || manga.chapters.contains { $0.read }
        guard hasProgress, let chapter = LibraryStore.continueChapter(for: manga, in: context) else {
            return "Start reading"
        }
        return "Continue · \(chapter.name)"
    }

    private var hasUnreadChapters: Bool {
        manga.chapters.contains { !$0.read }
    }

    /// Android's floating button says Resume once something has been read,
    /// Start otherwise.
    private var resumeLabel: String {
        manga.chapters.contains { $0.read } ? "Resume" : "Start"
    }

    private var statusText: String {
        switch MangaStatus(rawValue: manga.status) ?? .unknown {
        case .ongoing: return "Ongoing"
        case .completed: return "Completed"
        case .licensed: return "Licensed"
        case .publishingFinished: return "Publishing finished"
        case .cancelled: return "Cancelled"
        case .onHiatus: return "On hiatus"
        case .unknown: return manga.chapters.isEmpty ? "Unknown status" : "\(manga.chapters.count) chapters"
        }
    }

    // MARK: - Rows

    private func chapterRow(_ chapter: ChapterRecord) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .foregroundStyle(chapter.read ? .secondary : .primary)
                HStack(spacing: 6) {
                    if let date = chapter.dateUpload {
                        Text(date, format: .dateTime.year().month().day())
                    }
                    if let scanlator = chapter.scanlator, !scanlator.isEmpty {
                        Text(scanlator)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(.quaternary, in: Capsule())
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
            }
            Spacer()
            if DownloadStore.isDownloaded(manga: manga, chapter: chapter) {
                Image(systemName: "arrow.down.circle.fill")
                    .foregroundStyle(.green)
                    .font(.caption)
            } else if downloadQueue.isQueued(chapter.key) {
                ProgressView()
                    .controlSize(.small)
            }
            if chapter.bookmark {
                Image(systemName: "bookmark.fill")
                    .foregroundStyle(.orange)
                    .font(.caption)
            }
            if chapter.read {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
                    .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func downloadButton(_ chapter: ChapterRecord) -> some View {
        if DownloadStore.isDownloaded(manga: manga, chapter: chapter) {
            Button(role: .destructive) {
                DownloadStore.delete(manga: manga, chapter: chapter)
            } label: { Label("Delete download", systemImage: "trash") }
        } else if downloadQueue.isQueued(chapter.key) {
            Button(role: .destructive) {
                downloadQueue.cancel(chapterKey: chapter.key)
            } label: { Label("Cancel download", systemImage: "xmark.circle") }
        } else {
            Button {
                downloadQueue.enqueue([chapter], manga: manga)
            } label: { Label("Download", systemImage: "arrow.down.circle") }
        }
    }

    // MARK: - Actions

    private func open(_ chapter: ChapterRecord) {
        readerRoute = ReaderRoute(manga: manga, chapter: chapter, chapters: filteredChapters)
    }

    private func refresh() async {
        guard !refreshing, let source else { return }
        refreshing = true
        defer { refreshing = false }
        do {
            let details = try await source.mangaDetails(manga: manga.toSourceManga())
            let chapters = try await source.chapterList(manga: details)
            LibraryStore.upsertManga(details, sourceId: manga.sourceId, in: context)
            LibraryStore.syncChapters(chapters, for: manga, in: context)
            try? context.save()
            validateScanlatorFilter()
        } catch {
            errorText = error.localizedDescription
        }
    }

    /// Drops a persisted scanlator filter that no longer exists in the chapter list.
    private func validateScanlatorFilter() {
        if let scanlatorFilter, !scanlators.contains(scanlatorFilter) {
            self.scanlatorFilter = nil
        }
    }

    /// Chapters from the current reading position onwards within the active
    /// chapter/scanlator filters, for bulk downloads.
    private func nextChapters(_ count: Int) -> [ChapterRecord] {
        let ordered = filteredChapters
        guard !ordered.isEmpty else { return [] }
        let startIndex = LibraryStore.continueChapter(for: manga, in: context)
            .flatMap { target in ordered.firstIndex { $0.key == target.key } } ?? 0
        return Array(
            ordered[startIndex...]
                .filter { !DownloadStore.isDownloaded(manga: manga, chapter: $0) }
                .prefix(count)
        )
    }

    /// The chapter and every later filtered chapter, in reading order, for
    /// "Download this & after".
    private func chaptersFrom(_ chapter: ChapterRecord) -> [ChapterRecord] {
        let ordered = filteredChapters
        guard let index = ordered.firstIndex(where: { $0.key == chapter.key }) else { return [chapter] }
        return Array(ordered[index...])
    }
}

/// Persists the chapter/scanlator filters per manga so returning to a manga
/// keeps the list filtered as the user left it.
enum MangaFilterPreferences {
    private static func chapterKey(_ mangaKey: String) -> String {
        "mangaChapterFilter.\(mangaKey)"
    }

    private static func scanlatorKey(_ mangaKey: String) -> String {
        "mangaScanlatorFilter.\(mangaKey)"
    }

    static func chapterFilter(
        for mangaKey: String,
        defaults: UserDefaults = .standard
    ) -> ChapterFilter {
        defaults.string(forKey: chapterKey(mangaKey))
            .flatMap(ChapterFilter.init(rawValue:)) ?? .all
    }

    static func scanlatorFilter(
        for mangaKey: String,
        defaults: UserDefaults = .standard
    ) -> String? {
        guard let value = defaults.string(forKey: scanlatorKey(mangaKey)),
              !value.isEmpty else { return nil }
        return value
    }

    static func setChapterFilter(
        _ filter: ChapterFilter,
        for mangaKey: String,
        defaults: UserDefaults = .standard
    ) {
        defaults.set(filter.rawValue, forKey: chapterKey(mangaKey))
    }

    static func setScanlatorFilter(
        _ scanlator: String?,
        for mangaKey: String,
        defaults: UserDefaults = .standard
    ) {
        guard let scanlator, !scanlator.isEmpty else {
            defaults.removeObject(forKey: scanlatorKey(mangaKey))
            return
        }
        defaults.set(scanlator, forKey: scanlatorKey(mangaKey))
    }
}

enum ChapterFilter: String, CaseIterable, Identifiable {
    case all, unread, bookmarked, downloaded
    var id: String { rawValue }
    var label: String {
        switch self {
        case .all: return "All"
        case .unread: return "Unread"
        case .bookmarked: return "Bookmarked"
        case .downloaded: return "Downloaded"
        }
    }
}

struct CategoryEditor: View {
    @Bindable var manga: MangaRecord
    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \CategoryRecord.order) private var categories: [CategoryRecord]
    @State private var newCategory = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Categories") {
                    if categories.isEmpty {
                        Text("No categories yet").foregroundStyle(.secondary)
                    }
                    ForEach(categories) { category in
                        Button {
                            toggle(category.name)
                        } label: {
                            HStack {
                                Text(category.name).foregroundStyle(.primary)
                                Spacer()
                                if manga.categoryList.contains(category.name) {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                    }
                    .onDelete { indexSet in
                        for index in indexSet { context.delete(categories[index]) }
                        try? context.save()
                    }
                }
                Section("New category") {
                    HStack {
                        TextField("Name", text: $newCategory)
                        Button("Add") {
                            let name = newCategory.trimmingCharacters(in: .whitespaces)
                            guard !name.isEmpty else { return }
                            context.insert(CategoryRecord(name: name, order: categories.count))
                            newCategory = ""
                            try? context.save()
                        }
                        .disabled(newCategory.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            .navigationTitle("Categories")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    private func toggle(_ name: String) {
        var names = manga.categoryList
        if let index = names.firstIndex(of: name) {
            names.remove(at: index)
        } else {
            names.append(name)
        }
        manga.categories = names.joined(separator: ",")
        try? context.save()
    }
}

extension String {
    /// The app stores descriptions with simple HTML; render them as plain text.
    var strippingHTML: String {
        replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
