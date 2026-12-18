import SwiftData
import SwiftUI

/// Port of the "History" tab.
struct HistoryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \HistoryRecord.readAt, order: .reverse) private var history: [HistoryRecord]

    @State private var readerRoute: ReaderRoute?

    var body: some View {
        NavigationStack {
            Group {
                if history.isEmpty {
                    ContentUnavailableView(
                        "No history",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("Chapters you read will show up here.")
                    )
                } else {
                    List {
                        ForEach(history) { entry in
                            Button {
                                open(entry)
                            } label: {
                                HStack(spacing: 10) {
                                    MangaCoverImage(urlString: entry.thumbnailUrl)
                                        .frame(width: 38, height: 54)
                                        .clipShape(RoundedRectangle(cornerRadius: 6))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(entry.mangaTitle)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(1)
                                        Text(entry.chapterName)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                        Text(entry.readAt, format: .relative(presentation: .named))
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                }
                            }
                            .accessibilityIdentifier("history.\(entry.chapterKey)")
                        }
                        .onDelete { indexSet in
                            for index in indexSet { context.delete(history[index]) }
                            try? context.save()
                        }
                    }
                }
            }
            .navigationTitle("History")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .destructive) {
                        history.forEach { context.delete($0) }
                        try? context.save()
                    } label: {
                        Image(systemName: "trash")
                    }
                    .disabled(history.isEmpty)
                }
            }
            .fullScreenCover(item: $readerRoute) { route in
                ReaderView(manga: route.manga, chapter: route.chapter)
            }
        }
    }

    private func open(_ entry: HistoryRecord) {
        let mangaKey = entry.mangaKey
        let chapterKey = entry.chapterKey
        var mangaDescriptor = FetchDescriptor<MangaRecord>(predicate: #Predicate { $0.key == mangaKey })
        mangaDescriptor.fetchLimit = 1
        var chapterDescriptor = FetchDescriptor<ChapterRecord>(predicate: #Predicate { $0.key == chapterKey })
        chapterDescriptor.fetchLimit = 1
        guard let manga = try? context.fetch(mangaDescriptor).first,
              let chapter = try? context.fetch(chapterDescriptor).first
        else {
            context.delete(entry)
            try? context.save()
            return
        }
        readerRoute = ReaderRoute(manga: manga, chapter: chapter)
    }
}
