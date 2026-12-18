import SwiftData
import SwiftUI

/// Port of the "Updates" tab: unread chapters across the library.
struct UpdatesView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \MangaRecord.title) private var allManga: [MangaRecord]

    @State private var updating = false
    @State private var updateError: String?
    @State private var readerRoute: ReaderRoute?

    private var favorites: [MangaRecord] { allManga.filter(\.favorite) }

    private var sections: [(manga: MangaRecord, chapters: [ChapterRecord])] {
        favorites
            .compactMap { manga -> (MangaRecord, [ChapterRecord])? in
                let unread = manga.chapters
                    .filter { !$0.read }
                    .sorted { lhs, rhs in
                        if lhs.chapterNumber != rhs.chapterNumber { return lhs.chapterNumber > rhs.chapterNumber }
                        return (lhs.dateUpload ?? .distantPast) > (rhs.dateUpload ?? .distantPast)
                    }
                return unread.isEmpty ? nil : (manga, unread)
            }
            .sorted { lhs, rhs in
                (lhs.1.first?.dateUpload ?? .distantPast) > (rhs.1.first?.dateUpload ?? .distantPast)
            }
    }

    var body: some View {
        NavigationStack {
            Group {
                if favorites.isEmpty {
                    ContentUnavailableView(
                        "No library manga",
                        systemImage: "books.vertical",
                        description: Text("Add manga to your library to see updates here.")
                    )
                } else if sections.isEmpty {
                    ContentUnavailableView(
                        "No unread chapters",
                        systemImage: "checkmark.circle",
                        description: Text("Run an update to check for new chapters.")
                    )
                } else {
                    List {
                        ForEach(sections, id: \.manga.key) { section in
                            Section {
                                ForEach(section.chapters) { chapter in
                                    Button {
                                        readerRoute = ReaderRoute(manga: section.manga, chapter: chapter)
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(chapter.name)
                                                    .lineLimit(1)
                                                    .foregroundStyle(.primary)
                                                Text(section.manga.title)
                                                    .font(.caption)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                            }
                                            Spacer()
                                            if let date = chapter.dateUpload {
                                                Text(date, format: .relative(presentation: .named))
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text(section.manga.title)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Updates")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await updateLibrary() }
                    } label: {
                        if updating {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(updating || favorites.isEmpty)
                }
            }
            .fullScreenCover(item: $readerRoute) { route in
                ReaderView(manga: route.manga, chapter: route.chapter)
            }
            .alert("Update failed", isPresented: Binding(get: { updateError != nil }, set: { if !$0 { updateError = nil } })) {
                Button("OK", role: .cancel) { updateError = nil }
            } message: {
                Text(updateError ?? "")
            }
        }
    }

    private func updateLibrary() async {
        updating = true
        var failures: [String] = []
        for manga in favorites {
            guard let source = SourceManager.shared.source(for: manga) else { continue }
            do {
                let details = try await source.mangaDetails(manga: manga.toSourceManga())
                let chapters = try await source.chapterList(manga: details)
                LibraryStore.upsertManga(details, sourceId: manga.sourceId, in: context)
                LibraryStore.syncChapters(chapters, for: manga, in: context)
            } catch {
                failures.append("\(manga.title): \(error.localizedDescription)")
            }
        }
        try? context.save()
        updating = false
        if !failures.isEmpty {
            updateError = failures.joined(separator: "\n")
        }
    }
}
