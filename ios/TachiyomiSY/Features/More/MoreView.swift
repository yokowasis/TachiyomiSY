import SwiftData
import SwiftUI
import UniformTypeIdentifiers

/// Port of the "More" tab and settings.
struct MoreView: View {
    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        SettingsView()
                    } label: { Label("Settings", systemImage: "gear") }
                    NavigationLink {
                        DownloadsView()
                    } label: { Label("Downloads", systemImage: "arrow.down.circle") }
                    NavigationLink {
                        BackupView()
                    } label: { Label("Backup & restore", systemImage: "externaldrive") }
                }
                Section("About") {
                    LabeledContent("App", value: "TachiyomiSY iOS")
                    LabeledContent("Version", value: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1")
                    Link(destination: URL(string: "https://github.com/jobobby04/tachiyomisy")!) {
                        LabeledContent("Upstream", value: "jobobby04/tachiyomisy")
                    }
                    Text("This is a native iOS port of the TachiyomiSY Android app. Android APK extensions are not supported on iOS; sources are compiled into the app.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("More")
        }
    }
}

struct SettingsView: View {
    @Environment(\.modelContext) private var context
    @AppStorage("appTheme") private var appTheme = 0
    @AppStorage("libraryColumns") private var columns = 3
    @AppStorage("readerMode") private var readerMode = ReaderMode.pagedLTR.rawValue
    @AppStorage("keepScreenOn") private var keepScreenOn = true
    @AppStorage("chapterSortDescending") private var chapterSortDescending = true
    @AppStorage(SuwayomiSettings.serverURLKey) private var suwayomiServerURL = ""
    @AppStorage(SuwayomiSettings.usernameKey) private var suwayomiUsername = ""
    @AppStorage(SuwayomiSettings.passwordKey) private var suwayomiPassword = ""
    @AppStorage(SourceManager.disabledSourceIdsKey) private var disabledSourceIds = ""
    @AppStorage("suwayomiAutoSync") private var suwayomiAutoSync = false
    @State private var syncing = false
    @State private var syncMessage: String?

    var body: some View {
        Form {
            Section("Appearance") {
                Picker("Theme", selection: $appTheme) {
                    Text("System").tag(0)
                    Text("Light").tag(1)
                    Text("Dark").tag(2)
                }
                Stepper("Library columns: \(columns)", value: $columns, in: 2 ... 6)
            }
            Section("Reader") {
                Picker("Default reading mode", selection: $readerMode) {
                    ForEach(ReaderMode.allCases) { mode in
                        Text(mode.label).tag(mode.rawValue)
                    }
                }
                Toggle("Keep screen on while reading", isOn: $keepScreenOn)
                Toggle("Newest chapters first", isOn: $chapterSortDescending)
            }
            Section("Sources") {
                ForEach(SourceManager.shared.allSources, id: \.id) { source in
                    Toggle(source.name, isOn: Binding(
                        get: { !disabledSourceIds.split(separator: ",").map(String.init).contains("\(source.id)") },
                        set: { enabled in
                            var ids = Set(disabledSourceIds.split(separator: ",").map(String.init))
                            if enabled { ids.remove("\(source.id)") } else { ids.insert("\(source.id)") }
                            disabledSourceIds = ids.sorted().joined(separator: ",")
                        }
                    ))
                }
                Text("iOS has no installable extensions - sources are compiled into the app. Hide the ones you don't use here.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Suwayomi server") {
                TextField("Server URL", text: $suwayomiServerURL)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Username", text: $suwayomiUsername)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("Password", text: $suwayomiPassword)
                Button {
                    Task {
                        syncing = true
                        syncMessage = nil
                        let result = await SuwayomiLibrarySync.sync(in: context)
                        syncing = false
                        syncMessage = result.summary
                    }
                } label: {
                    HStack {
                        Label("Sync library now", systemImage: "arrow.triangle.2.circlepath")
                        if syncing {
                            Spacer()
                            ProgressView()
                        }
                    }
                }
                .disabled(syncing || suwayomiServerURL.isEmpty)
                Toggle("Auto sync on app start/resume", isOn: $suwayomiAutoSync)
                if let syncMessage {
                    Text(syncMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Text("Two-way sync: server library entries are added locally, and local Suwayomi favorites are added on the server. Nothing is deleted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Storage") {
                LabeledContent("Local manga", value: "Documents/LocalManga")
                LabeledContent("Downloads", value: "Documents/Downloads")
            }
        }
        .navigationTitle("Settings")
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct DownloadsView: View {
    @Query private var mangas: [MangaRecord]
    @State private var files: [DownloadedFile] = []

    private var queue: DownloadQueue { .shared }

    private struct DownloadedFile: Identifiable {
        let name: String
        let path: URL
        let size: Int64
        var id: String { path.path }
    }

    private struct DownloadedRow: Identifiable {
        let name: String
        let path: URL
        let size: Int64
        let chapter: ChapterRecord?
        var id: String { path.path }
    }

    /// Rebuilds chapter metadata on every render so read-state changes and
    /// late-loading SwiftData queries update the row actions immediately.
    private var downloads: [DownloadedRow] {
        var chaptersByPath: [String: ChapterRecord] = [:]
        for manga in mangas {
            for chapter in manga.chapters {
                let path = DownloadStore.directory(for: manga, chapter: chapter)
                chaptersByPath[DownloadStore.canonicalPath(path)] = chapter
            }
        }
        return files.map { file in
            DownloadedRow(
                name: file.name,
                path: file.path,
                size: file.size,
                chapter: chaptersByPath[DownloadStore.canonicalPath(file.path)]
            )
        }
    }

    var body: some View {
        List {
            if queue.isRunning || !queue.pending.isEmpty {
                Section("Downloading") {
                    Button("Cancel all downloads", role: .destructive) {
                        queue.cancelAll()
                    }
                    if let active = queue.active {
                        HStack(spacing: 8) {
                            ProgressView()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(active.manga.title).lineLimit(1)
                                Text(active.chapter.name)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    ForEach(queue.pending) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.manga.title).lineLimit(1)
                            Text(item.chapter.name)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if downloads.isEmpty {
                ContentUnavailableView(
                    "No downloads",
                    systemImage: "arrow.down.circle",
                    description: Text("Download chapters from a manga's chapter list.")
                )
                .listRowSeparator(.hidden)
            } else {
                ForEach(downloads) { item in
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.name).lineLimit(1)
                            HStack(spacing: 6) {
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                if item.chapter?.read == true {
                                    Text("Read")
                                        .foregroundStyle(.green)
                                }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if item.chapter?.read == true {
                            Button(role: .destructive) {
                                delete(item)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Delete download")
                            .accessibilityIdentifier("deleteDownload.\(item.chapter?.key ?? item.path.path)")
                        }
                    }
                }
                .onDelete { indexSet in
                    for index in indexSet {
                        delete(downloads[index])
                    }
                }
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    for item in downloads { delete(item) }
                } label: { Image(systemName: "trash") }
                .disabled(downloads.isEmpty)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: queue.completedCount) { _, _ in reload() }
    }

    private func delete(_ item: DownloadedRow) {
        try? FileManager.default.removeItem(at: item.path)
        reload()
    }

    private func reload() {
        files = DownloadStore.allDownloads().map { item in
            DownloadedFile(name: item.name, path: item.path, size: item.size)
        }
    }
}

struct BackupView: View {
    @Environment(\.modelContext) private var context
    @Query private var mangas: [MangaRecord]

    @State private var exportDocument: BackupDocument?
    @State private var showingExporter = false
    @State private var showingImporter = false
    @State private var message: String?

    var body: some View {
        Form {
            Section("Backup") {
                Button {
                    do {
                        let backup = BackupService.makeBackup(mangas: mangas)
                        exportDocument = BackupDocument(data: try BackupService.encode(backup))
                        showingExporter = true
                    } catch {
                        message = error.localizedDescription
                    }
                } label: {
                    Label("Export library as JSON", systemImage: "square.and.arrow.up")
                }
                Button {
                    showingImporter = true
                } label: {
                    Label("Restore from JSON", systemImage: "square.and.arrow.down")
                }
            }
            if let message {
                Section {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                Text("Backups include library entries, categories, chapter read state and reading progress.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Backup & restore")
        .navigationBarTitleDisplayMode(.inline)
        .fileExporter(
            isPresented: $showingExporter,
            document: exportDocument,
            contentType: .json,
            defaultFilename: "tachiyomisy-backup"
        ) { result in
            switch result {
            case .success: message = "Backup exported"
            case let .failure(error): message = error.localizedDescription
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.json]) { result in
            do {
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource()
                defer { if access { url.stopAccessingSecurityScopedResource() } }
                let backup = try BackupService.decode(Data(contentsOf: url))
                let count = BackupService.restore(backup, in: context)
                try? context.save()
                message = "Restored \(count) manga"
            } catch {
                message = error.localizedDescription
            }
        }
    }
}
