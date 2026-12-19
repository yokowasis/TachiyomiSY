import SwiftUI

/// Searches every source at once, grouped by source - the equivalent of
/// Suwayomi's "search all sources" page.
@MainActor
struct GlobalSearchView: View {
    @State private var query = ""
    @State private var searching = false
    @State private var sections: [SearchResultsSection] = []
    @State private var failedSources: [String] = []

    var body: some View {
        Group {
            if searching, sections.isEmpty {
                ProgressView("Searching…")
            } else if sections.isEmpty {
                ContentUnavailableView(
                    query.isEmpty ? "Search all sources" : "No results",
                    systemImage: "magnifyingglass",
                    description: Text(
                        query.isEmpty
                            ? "Enter a title to search every source at once."
                            : "Nothing matched \"\(query)\"."
                    )
                )
            } else {
                List {
                    ForEach(sections) { section in
                        Section(section.sourceName) {
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 12) {
                                    ForEach(section.mangas, id: \.url) { manga in
                                        NavigationLink {
                                            MangaDetailView(sourceId: section.sourceId, remote: manga)
                                        } label: {
                                            VStack(alignment: .leading, spacing: 4) {
                                                MangaCoverImage(urlString: manga.thumbnailUrl)
                                                    .frame(width: 100, height: 143)
                                                    .clipShape(RoundedRectangle(cornerRadius: 8))
                                                Text(manga.title)
                                                    .font(.caption)
                                                    .lineLimit(2)
                                                    .frame(width: 100, alignment: .leading)
                                                    .foregroundStyle(.primary)
                                            }
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityIdentifier("globalResult.\(section.id).\(manga.url)")
                                    }
                                }
                                .padding(.vertical, 4)
                            }
                        }
                    }
                    if !failedSources.isEmpty {
                        Section {
                            Text("Some sources failed: \(failedSources.joined(separator: ", "))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .navigationTitle("Global search")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search all sources")
        .onSubmit(of: .search) { Task { await runSearch() } }
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !searching else { return }
        searching = true
        sections = []
        failedSources = []
        let sources = SourceManager.shared.sources

        await withTaskGroup(of: (sections: [SearchResultsSection], failure: String?).self) { group in
            for source in sources {
                group.addTask {
                    if let suwayomi = source as? SuwayomiSource {
                        return (await suwayomi.globalSearch(query: text), nil)
                    }
                    do {
                        let page = try await source.searchManga(query: text, page: 0)
                        guard !page.mangas.isEmpty else { return ([], nil) }
                        return (
                            [SearchResultsSection(sourceId: source.id, sourceName: source.name, mangas: page.mangas)],
                            nil
                        )
                    } catch {
                        return ([], source.name)
                    }
                }
            }
            for await outcome in group {
                if !outcome.sections.isEmpty {
                    sections.append(contentsOf: outcome.sections)
                    sections.sort { $0.sourceName.localizedStandardCompare($1.sourceName) == .orderedAscending }
                }
                if let failure = outcome.failure, !failedSources.contains(failure) {
                    failedSources.append(failure)
                }
            }
        }
        searching = false
    }
}
