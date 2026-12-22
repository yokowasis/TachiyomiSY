import SwiftData
import SwiftUI

@main
struct TachiyomiSYApp: App {
    @AppStorage("appTheme") private var appTheme = 0
    @UIApplicationDelegateAdaptor(DownloadAppDelegate.self) private var appDelegate

    private let container: ModelContainer

    init() {
        if ProcessInfo.processInfo.arguments.contains("-uitest-reset") {
            Self.resetPersistentState()
        }
        do {
            container = try ModelContainer(
                for: MangaRecord.self,
                ChapterRecord.self,
                CategoryRecord.self,
                HistoryRecord.self
            )
        } catch {
            fatalError("Could not create the model container: \(error)")
        }
        LocalSource().seedSampleIfNeeded()
        // Cleans up chapters saved before page data was validated.
        Task.detached(priority: .utility) { DownloadStore.migrateLegacyDownloads() }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(colorScheme)
        }
        .modelContainer(container)
    }

    private var colorScheme: ColorScheme? {
        switch appTheme {
        case 1: return .light
        case 2: return .dark
        default: return nil
        }
    }

    /// Removes the SwiftData store and local files so UI tests start clean.
    private static func resetPersistentState() {
        let fileManager = FileManager.default
        if let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
           let items = try? fileManager.contentsOfDirectory(at: support, includingPropertiesForKeys: nil) {
            for item in items where item.lastPathComponent.hasPrefix("default.store") {
                try? fileManager.removeItem(at: item)
            }
        }
        if let documents = fileManager.urls(for: .documentDirectory, in: .userDomainMask).first {
            for name in ["LocalManga", "Downloads"] {
                try? fileManager.removeItem(at: documents.appendingPathComponent(name))
            }
        }
        // Sync state belongs to the deleted database; keeping it would make the
        // next sync look like every server entry was deleted locally.
        for key in ["suwayomiLibrarySnapshot", "suwayomiLastAutoSync", "suwayomiPendingDeletions", "downloadQueuePending", "backgroundDownloadJobs"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }
}

struct RootView: View {
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("suwayomiAutoSync") private var autoSync = false
    @AppStorage("suwayomiLastAutoSync") private var lastAutoSync: Double = 0

    @State private var selection = 0

    var body: some View {
        TabView(selection: $selection) {
            LibraryView(onBrowseSources: { selection = 2 })
                .tabItem { Label("Library", systemImage: "books.vertical") }
                .tag(0)
            UpdatesView()
                .tabItem { Label("Updates", systemImage: "arrow.triangle.2.circlepath") }
                .tag(1)
            BrowseView()
                .tabItem { Label("Browse", systemImage: "globe") }
                .tag(2)
            HistoryView()
                .tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(3)
            MoreView()
                .tabItem { Label("More", systemImage: "ellipsis.circle") }
                .tag(4)
        }
        .task {
            DownloadQueue.shared.restore(in: context)
            await autoSyncIfNeeded()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await autoSyncIfNeeded() }
            }
        }
    }

    /// Mirrors TachiyomiSY's "sync on app start/resume" triggers: runs at most
    /// every 15 minutes, and only when enabled in Settings.
    private func autoSyncIfNeeded() async {
        guard autoSync, SuwayomiSettings.isConfigured else { return }
        let now = Date().timeIntervalSince1970
        guard now - lastAutoSync > 900 else { return }
        lastAutoSync = now
        _ = await SuwayomiLibrarySync.sync(in: context)
    }
}
