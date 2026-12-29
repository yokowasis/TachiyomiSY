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
    @State private var downloads: [DownloadStore.DownloadedChapter] = []
    @State private var summary = DownloadStore.DownloadSummary()
    @State private var readPaths: [URL] = []
    @State private var isScanning = true
    @State private var pendingAction: PendingAction?
    @State private var scanTask: Task<Void, Never>?

    private var queue: DownloadQueue { .shared }

    private enum PendingAction: String, Identifiable {
        case deleteRead
        case deleteAll
        case cancelAll

        var id: String { rawValue }

        var title: String {
            switch self {
            case .deleteRead: return "Delete read downloads?"
            case .deleteAll: return "Delete all downloads?"
            case .cancelAll: return "Cancel all downloads?"
            }
        }

        var confirmLabel: String {
            switch self {
            case .deleteRead: return "Delete read downloads"
            case .deleteAll: return "Delete all downloads"
            case .cancelAll: return "Cancel downloads"
            }
        }
    }

    var body: some View {
        List {
            if queue.isRunning || queue.active != nil || !queue.pending.isEmpty {
                Section("Downloading") {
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
                    if !queue.pending.isEmpty {
                        LabeledContent("Queued chapters", value: "\(queue.pending.count)")
                    }
                }
            }

            Section("Summary") {
                if isScanning && summary.totalCount == 0 {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Scanning downloads…")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    LabeledContent("Downloaded chapters", value: "\(summary.totalCount)")
                    LabeledContent("Storage used", value: formatBytes(summary.totalBytes))
                    LabeledContent(
                        "Read",
                        value: "\(summary.readCount) · \(formatBytes(summary.readBytes))"
                    )
                    LabeledContent(
                        "Unread",
                        value: "\(summary.unreadCount) · \(formatBytes(summary.unreadBytes))"
                    )
                    if isScanning {
                        HStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.small)
                            Text("Refreshing…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section("Actions") {
                Button(role: .destructive) {
                    pendingAction = .deleteRead
                } label: {
                    Label("Delete read downloads", systemImage: "trash")
                }
                .disabled(isScanning || summary.readCount == 0)

                Button(role: .destructive) {
                    pendingAction = .deleteAll
                } label: {
                    Label("Delete all downloads", systemImage: "trash.fill")
                }
                .disabled(isScanning || summary.totalCount == 0)

                Button(role: .destructive) {
                    pendingAction = .cancelAll
                } label: {
                    Label("Cancel all downloads", systemImage: "xmark.circle")
                }
                .disabled(!queue.isRunning && queue.active == nil && queue.pending.isEmpty)
            }
        }
        .navigationTitle("Downloads")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            reload()
        }
        .onDisappear {
            scanTask?.cancel()
        }
        .onChange(of: queue.completedCount) { _, _ in reload() }
        .onChange(of: mangas.count) { _, _ in reload() }
        .alert(
            pendingAction?.title ?? "",
            isPresented: Binding(
                get: { pendingAction != nil },
                set: { if !$0 { pendingAction = nil } }
            ),
            presenting: pendingAction
        ) { action in
            Button(action.confirmLabel, role: .destructive) {
                perform(action)
            }
            Button("Cancel", role: .cancel) {}
        } message: { action in
            Text(message(for: action))
        }
    }

    private func message(for action: PendingAction) -> String {
        switch action {
        case .deleteRead:
            return "Delete \(summary.readCount) downloaded read chapter(s), freeing \(formatBytes(summary.readBytes))?"
        case .deleteAll:
            return "Delete all \(summary.totalCount) downloaded chapter(s), freeing \(formatBytes(summary.totalBytes))?"
        case .cancelAll:
            return "Stop the active download and clear \(queue.pending.count) queued chapter(s)?"
        }
    }

    private func perform(_ action: PendingAction) {
        switch action {
        case .deleteRead:
            removeDownloads(readPaths)
        case .deleteAll:
            removeDownloads(downloads.map(\.path))
        case .cancelAll:
            queue.cancelAll()
        }
    }

    private func removeDownloads(_ paths: [URL]) {
        guard !paths.isEmpty else { return }
        scanTask?.cancel()
        isScanning = true
        Task {
            await Task.detached(priority: .userInitiated) {
                for path in paths {
                    try? FileManager.default.removeItem(at: path)
                }
            }.value
            reload()
        }
    }

    private func reload() {
        scanTask?.cancel()
        isScanning = true
        let states = DownloadStore.chapterStates(for: mangas)
        scanTask = Task {
            let result = await Task.detached(priority: .userInitiated) {
                DownloadStore.scan(states: states)
            }.value
            guard !Task.isCancelled else { return }
            downloads = result.downloads
            summary = result.summary
            readPaths = result.readPaths
            isScanning = false
        }
    }

    private func formatBytes(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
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
