import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Port of the "Browse" tab: list of available sources.
struct BrowseView: View {
    var body: some View {
        NavigationStack {
            BrowseSourcesList()
                .navigationTitle("Browse")
        }
    }
}

struct BrowseSourcesList: View {
    @AppStorage(SourceManager.disabledSourceIdsKey) private var disabledSourceIds = ""
    @State private var searchText = ""
    private var sources: [any Source] {
        let disabled = Set(disabledSourceIds.split(separator: ",").compactMap { Int64($0) })
        let all = SourceManager.shared.allSources.filter { !disabled.contains($0.id) }
        guard !searchText.isEmpty else { return all }
        return all.filter {
            $0.name.localizedCaseInsensitiveContains(searchText)
                || $0.lang.localizedCaseInsensitiveContains(searchText)
        }
    }

    var body: some View {
        List {
            Section("Sources") {
                ForEach(sources, id: \.id) { source in
                    NavigationLink {
                        SourceBrowseView(source: source)
                    } label: {
                        SourceRow(source: source)
                    }
                    .accessibilityIdentifier("source.\(source.id)")
                }
            }
            Section {
                Text("Tachiyomi extensions are Android APKs and can't run on iOS. Sources are implemented natively inside the app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    GlobalSearchView()
                } label: {
                    Image(systemName: "magnifyingglass")
                }
                .accessibilityIdentifier("globalSearchButton")
            }
        }
    }
}

struct SourceRow: View {
    let source: any Source

    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 8)
                .fill(source.id == 0 ? Color.green.gradient : Color.orange.gradient)
                .frame(width: 38, height: 38)
                .overlay(
                    Image(systemName: source.id == 0 ? "folder" : "globe")
                        .foregroundStyle(.white)
                )
            VStack(alignment: .leading) {
                Text(source.name).font(.body.weight(.medium))
                Text(source.id == 0 ? "On-device files" : "Native source · \(source.lang.uppercased())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Manga list for a single source with popular/latest/search modes.
struct SourceBrowseView: View {
    let source: any Source

    @Environment(\.modelContext) private var context
    @State private var mangas: [SourceManga] = []
    @State private var page = 0
    @State private var hasNextPage = false
    @State private var loading = false
    @State private var errorText: String?
    @State private var query = ""
    @State private var mode: BrowseMode = .popular
    @State private var showingImporter = false
    @State private var importMessage: String?

    private let columns = [GridItem(.adaptive(minimum: 105), spacing: 12)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 16) {
                ForEach(mangas, id: \.url) { manga in
                    NavigationLink {
                        MangaDetailView(sourceId: source.id, remote: manga)
                    } label: {
                        browseCell(manga)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("browseManga.\(manga.url)")
                    .onAppear {
                        if manga.url == mangas.last?.url, hasNextPage, !loading {
                            Task { await load(reset: false) }
                        }
                    }
                }
            }
            .padding()
            if loading {
                ProgressView().padding()
            }
            if let errorText {
                ContentUnavailableView("Could not load", systemImage: "exclamationmark.triangle", description: Text(errorText))
                    .padding()
            }
        }
        .navigationTitle(source.name)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: "Search \(source.name)")
        .onSubmit(of: .search) {
            mode = query.isEmpty ? .popular : .search
            Task { await load(reset: true) }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if source.supportsLatest {
                    Picker("Mode", selection: $mode) {
                        Text("Popular").tag(BrowseMode.popular)
                        Text("Latest").tag(BrowseMode.latest)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 170)
                    .onChange(of: mode) { _, newValue in
                        if newValue != .search { Task { await load(reset: true) } }
                    }
                }
            }
            if source.id == 0 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showingImporter = true
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
        }
        .task { await load(reset: true) }
        .fileImporter(
            isPresented: $showingImporter,
            allowedContentTypes: [.zip, .folder, .image],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case let .success(urls):
                do {
                    let count = try LocalSource().importItems(urls)
                    importMessage = "Imported \(count) item(s)"
                    Task { await load(reset: true) }
                } catch {
                    importMessage = error.localizedDescription
                }
            case let .failure(error):
                importMessage = error.localizedDescription
            }
        }
        .alert("Import", isPresented: Binding(get: { importMessage != nil }, set: { if !$0 { importMessage = nil } })) {
            Button("OK", role: .cancel) { importMessage = nil }
        } message: {
            Text(importMessage ?? "")
        }
    }

    private func browseCell(_ manga: SourceManga) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            MangaCoverImage(urlString: manga.thumbnailUrl)
                .aspectRatio(0.7, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            Text(manga.title)
                .font(.footnote.weight(.medium))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
                .foregroundStyle(.primary)
        }
    }

    private func load(reset: Bool) async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        if reset {
            page = 0
            mangas = []
            errorText = nil
        }
        do {
            let result: MangasPage
            switch mode {
            case .popular: result = try await source.popularManga(page: page)
            case .latest: result = try await source.latestUpdates(page: page)
            case .search: result = try await source.searchManga(query: query, page: page)
            }
            mangas.append(contentsOf: result.mangas.filter { remote in !mangas.contains { $0.url == remote.url } })
            hasNextPage = result.hasNextPage
            page += 1
        } catch {
            errorText = error.localizedDescription
            hasNextPage = false
        }
    }
}

enum BrowseMode: Hashable {
    case popular, latest, search
}
