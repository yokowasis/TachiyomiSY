import SwiftData
import SwiftUI

/// Port of the library screen: grid of favorite manga with search, category
/// filters and sorting.
struct LibraryView: View {
    @Environment(\.modelContext) private var context
    @Query(sort: \MangaRecord.title) private var allManga: [MangaRecord]

    var onBrowseSources: (() -> Void)? = nil

    @AppStorage("libraryColumns") private var columns = 3
    @AppStorage("librarySort") private var sortRaw = LibrarySort.title.rawValue

    @State private var searchText = ""
    @State private var categoryFilter: String?
    @State private var showingFilters = false

    private var sort: LibrarySort { LibrarySort(rawValue: sortRaw) ?? .title }

    private var library: [MangaRecord] {
        var items = allManga.filter(\.favorite)
        if !searchText.isEmpty {
            items = items.filter {
                $0.title.localizedCaseInsensitiveContains(searchText)
                    || ($0.author ?? "").localizedCaseInsensitiveContains(searchText)
            }
        }
        if let categoryFilter {
            items = items.filter { $0.categoryList.contains(categoryFilter) }
        }
        switch sort {
        case .title: items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .lastRead: items.sort { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
        case .dateAdded: items.sort { $0.dateAdded > $1.dateAdded }
        case .unread: items.sort { $0.unreadCount > $1.unreadCount }
        }
        return items
    }

    private var categories: [String] {
        Array(Set(allManga.filter(\.favorite).flatMap(\.categoryList))).sorted()
    }

    private var gridColumns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: max(2, columns))
    }

    var body: some View {
        NavigationStack {
            Group {
                if library.isEmpty {
                    ContentUnavailableView {
                        Label("Your library is empty", systemImage: "books.vertical")
                    } description: {
                        Text("Browse sources and add manga to your library.")
                    } actions: {
                        Button("Browse sources") { onBrowseSources?() }
                    }
                } else {
                    ScrollView {
                        LazyVGrid(columns: gridColumns, spacing: 16) {
                            ForEach(library) { manga in
                                NavigationLink {
                                    MangaDetailView(manga: manga)
                                } label: {
                                    MangaGridItem(manga: manga)
                                }
                                .buttonStyle(.plain)
                                .accessibilityIdentifier("libraryManga.\(manga.key)")
                                .contextMenu {
                                    Button {
                                        SuwayomiLibrarySync.recordDeletion(manga: manga)
                                        manga.favorite = false
                                        try? context.save()
                                    } label: {
                                        Label("Remove from library", systemImage: "trash")
                                    }
                                    Button {
                                        manga.chapters.forEach { $0.read = true }
                                        try? context.save()
                                    } label: {
                                        Label("Mark all as read", systemImage: "checkmark.circle")
                                    }
                                }
                            }
                        }
                        .padding()
                    }
                    .refreshable {
                        _ = await SuwayomiLibrarySync.sync(in: context)
                    }
                }
            }
            .navigationTitle("Library")
            .searchable(text: $searchText, prompt: "Search library")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Picker("Sort", selection: $sortRaw) {
                            ForEach(LibrarySort.allCases) { sort in
                                Text(sort.label).tag(sort.rawValue)
                            }
                        }
                        Divider()
                        Button {
                            columns = columns == 6 ? 2 : columns + 1
                        } label: {
                            Label("Grid size \(columns)", systemImage: "square.grid.3x3")
                        }
                        if !categories.isEmpty {
                            Divider()
                            Picker("Category", selection: $categoryFilter) {
                                Text("All categories").tag(String?.none)
                                ForEach(categories, id: \.self) { category in
                                    Text(category).tag(String?.some(category))
                                }
                            }
                        }
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease.circle")
                    }
                }
            }
        }
    }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case title, lastRead, dateAdded, unread

    var id: String { rawValue }

    var label: String {
        switch self {
        case .title: return "Title"
        case .lastRead: return "Last read"
        case .dateAdded: return "Date added"
        case .unread: return "Unread chapters"
        }
    }
}

struct MangaGridItem: View {
    let manga: MangaRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            MangaCoverImage(urlString: manga.thumbnailUrl)
                .aspectRatio(0.7, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottomTrailing) {
                    if manga.unreadCount > 0 {
                        Text("\(manga.unreadCount)")
                            .font(.caption2.bold())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(.thinMaterial, in: Capsule())
                            .padding(6)
                    }
                }
            Text(manga.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
            if let author = manga.author, !author.isEmpty {
                Text(author)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}
