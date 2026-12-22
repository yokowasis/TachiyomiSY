import SwiftData
import SwiftUI
import UIKit

enum ReaderMode: String, CaseIterable, Identifiable {
    case pagedLTR
    case pagedRTL
    case vertical
    case webtoon

    var id: String { rawValue }

    var label: String {
        switch self {
        case .pagedLTR: return "Left to right"
        case .pagedRTL: return "Right to left"
        case .vertical: return "Vertical"
        case .webtoon: return "Webtoon"
        }
    }

    var isContinuous: Bool { self == .vertical || self == .webtoon }

    var isRTL: Bool { self == .pagedRTL }
}

struct ReaderRoute: Identifiable {
    let manga: MangaRecord
    let chapter: ChapterRecord
    /// The filtered chapter list the reader was opened from (reading order).
    var chapters: [ChapterRecord]?
    var id: String { chapter.key }
}

/// Port of the reader: paged LTR/RTL, vertical and webtoon modes, tap zones,
/// progress saving, chapter completion and seamless next-chapter loading in
/// continuous modes (like the Android app).
@MainActor
struct ReaderView: View {
    let manga: MangaRecord
    @State private var chapter: ChapterRecord
    @State private var navigationChapters: [ChapterRecord]

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @AppStorage("readerMode") private var modeRaw = ReaderMode.pagedLTR.rawValue
    @AppStorage("keepScreenOn") private var keepScreenOn = true

    @State private var pages: [SourcePage] = []
    /// Chapter ranges inside `pages` (continuous modes can span chapters).
    @State private var spans: [ChapterSpan] = []
    @State private var loading = true
    @State private var loadingMore = false
    @State private var errorText: String?
    @State private var currentPage = 0
    @State private var sliderValue: Double = 0
    @State private var showUI = true
    @State private var scrollTarget: Int?
    @State private var restoringScroll = false
    @State private var saveTask: Task<Void, Never>?
    @State private var nextChapterPreload: Task<Void, Never>?
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var appendTask: Task<Void, Never>?
    @State private var prefetchTasks: [String: Task<Void, Never>] = [:]
    /// Page lists already fetched this session, so switching back and forth
    /// doesn't hit the source again.
    @State private var pageListCache: [String: [SourcePage]] = [:]
    /// Bumped whenever a chapter switch supersedes the running load; older
    /// loads check it before touching the reader state.
    @State private var loadGeneration = 0
    /// A Next/Previous press is loading a chapter in place (controls stay up).
    @State private var switchingChapter = false

    struct ChapterSpan {
        let chapter: ChapterRecord
        let start: Int
        let count: Int
    }

    init(manga: MangaRecord, chapter: ChapterRecord, chapters: [ChapterRecord]? = nil) {
        self.manga = manga
        _chapter = State(initialValue: chapter)
        _navigationChapters = State(initialValue: chapters ?? manga.sortedChapters)
    }

    private var mode: ReaderMode { ReaderMode(rawValue: modeRaw) ?? .pagedLTR }

    private var orderedChapters: [ChapterRecord] { navigationChapters }

    private var lastLoadedChapter: ChapterRecord { spans.last?.chapter ?? chapter }

    /// Chapter after the one being read - what Next opens.
    private var nextChapter: ChapterRecord? { chapterNeighbour(after: chapter) }

    /// Chapter before the one being read - what Previous opens.
    private var previousChapter: ChapterRecord? { chapterNeighbour(before: chapter) }

    /// Chapter after the last loaded one - what continuous mode appends.
    private var appendChapter: ChapterRecord? { chapterNeighbour(after: lastLoadedChapter) }

    private func chapterNeighbour(after target: ChapterRecord) -> ChapterRecord? {
        guard let index = orderedChapters.firstIndex(where: { $0.key == target.key }),
              index + 1 < orderedChapters.count
        else { return nil }
        return orderedChapters[index + 1]
    }

    private func chapterNeighbour(before target: ChapterRecord) -> ChapterRecord? {
        guard let index = orderedChapters.firstIndex(where: { $0.key == target.key }), index > 0 else { return nil }
        return orderedChapters[index - 1]
    }

    private var canGoBackward: Bool {
        mode.isContinuous ? currentPage > 0 : (currentPage > 0 || previousChapter != nil)
    }

    private var canGoForward: Bool {
        mode.isContinuous ? currentPage < pages.count - 1 : (currentPage < pages.count - 1 || nextChapter != nil)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                if loading, !switchingChapter {
                    ProgressView().tint(.white)
                } else if let errorText, pages.isEmpty {
                    VStack(spacing: 12) {
                        Text("Could not load chapter")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await loadInitialPages() } }
                            .buttonStyle(.borderedProminent)
                        Button("Close") { dismiss() }
                            .tint(.gray)
                    }
                    .padding()
                } else if pages.isEmpty, !switchingChapter {
                    Text("No pages found").foregroundStyle(.white)
                } else {
                    readerContent
                        .ignoresSafeArea()
                        .onTapGesture(coordinateSpace: .local) { location in
                            handleTap(location, width: geometry.size.width)
                        }
                }

                if switchingChapter {
                    VStack(spacing: 8) {
                        ProgressView().tint(.white)
                        Text("Loading \(chapter.name)…")
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                    }
                }

                if showUI, !(errorText != nil && pages.isEmpty) {
                    controls
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showUI)
        }
        .task { await loadInitialPages() }
        .onAppear {
            if keepScreenOn { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onDisappear {
            persistProgress()
            cancelInFlightWork()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: modeRaw) { _, _ in
            // Chapter spans only make sense within one mode; reload the visible chapter.
            let visible = chapter(at: currentPage)
            cancelInFlightWork()
            loadGeneration += 1
            switchingChapter = false
            chapter = visible
            pages = []
            spans = []
            currentPage = 0
            Task { await loadInitialPages() }
        }
        .statusBarHidden(!showUI)
    }

    // MARK: - Content

    @ViewBuilder
    private var readerContent: some View {
        if mode.isContinuous {
            continuousReader
        } else {
            pagedReader
        }
    }

    private var pagedReader: some View {
        let displayOrder: [SourcePage] = mode.isRTL ? pages.reversed() : pages
        return TabView(selection: $currentPage) {
            ForEach(displayOrder) { page in
                pageView(page, fitWidth: false)
                    .tag(page.index)
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onChange(of: currentPage) { _, _ in
            scheduleSave()
            preloadNeighbours()
            if currentPage >= pages.count - 3 {
                preloadNextChapterIfNeeded()
            }
        }
    }

    private var continuousReader: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: mode == .webtoon ? 0 : 8) {
                    ForEach(pages) { page in
                        pageView(page, fitWidth: mode == .webtoon)
                            .id(page.index)
                            .onAppear { pageAppeared(page) }
                    }
                    continuousFooter
                }
            }
            .onAppear {
                if currentPage > 0 {
                    DispatchQueue.main.async { proxy.scrollTo(currentPage, anchor: .top) }
                }
                sliderValue = Double(currentPage)
            }
            .onChange(of: scrollTarget) { _, target in
                guard let target else { return }
                if restoringScroll {
                    // Content above was dropped; put the page back without animating.
                    proxy.scrollTo(target, anchor: .bottom)
                    restoringScroll = false
                } else {
                    withAnimation { proxy.scrollTo(target, anchor: .top) }
                }
                scrollTarget = nil
            }
        }
    }

    @ViewBuilder
    private var continuousFooter: some View {
        if loadingMore {
            HStack(spacing: 8) {
                ProgressView().tint(.white)
                Text("Loading next chapter…")
                    .font(.footnote)
                    .foregroundStyle(.white.opacity(0.8))
            }
            .padding()
        } else if appendChapter == nil, !pages.isEmpty {
            Text("End of series")
                .font(.footnote)
                .foregroundStyle(.white.opacity(0.6))
                .padding()
        }
    }

    private func pageView(_ page: SourcePage, fitWidth: Bool) -> some View {
        CachedImage(page: page.image, contentMode: .fit, loadedIdentifier: "readerPageImage") {
            ZStack {
                Color.black
                ProgressView().tint(.white)
            }
            .frame(maxWidth: .infinity, minHeight: fitWidth ? 200 : 0)
        }
        .frame(maxWidth: .infinity, maxHeight: fitWidth ? nil : .infinity)
        .clipped()
    }

    // MARK: - Controls

    private var controls: some View {
        VStack {
            topBar
            Spacer()
            bottomBar
        }
        .background(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 120)
                .ignoresSafeArea()
        }
        .background(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .frame(height: 140)
                .ignoresSafeArea()
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.35), in: Circle())
            }
            .accessibilityLabel("Close reader")
            VStack(alignment: .leading, spacing: 2) {
                Text(chapter.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Text(manga.title)
                    .font(.caption)
                    .opacity(0.7)
                    .lineLimit(1)
            }
            .foregroundStyle(.white)
            Spacer()
            Menu {
                Picker("Reading mode", selection: $modeRaw) {
                    ForEach(ReaderMode.allCases) { readerMode in
                        Label(readerMode.label, systemImage: icon(for: readerMode)).tag(readerMode.rawValue)
                    }
                }
                Toggle("Keep screen on", isOn: $keepScreenOn)
                    .onChange(of: keepScreenOn) { _, value in
                        UIApplication.shared.isIdleTimerDisabled = value
                    }
            } label: {
                Image(systemName: "textformat.size")
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(10)
                    .background(.black.opacity(0.35), in: Circle())
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    private var bottomBar: some View {
        VStack(spacing: 8) {
            HStack(spacing: 14) {
                Button {
                    goToPreviousChapter()
                } label: {
                    Image(systemName: "chevron.left").foregroundStyle(.white)
                }
                .disabled(!canGoPreviousChapter)
                Slider(
                    value: $sliderValue,
                    in: 0 ... Double(max(1, pages.count - 1)),
                    step: 1,
                    onEditingChanged: { editing in
                        if !editing {
                            let target = Int(sliderValue)
                            currentPage = target
                            if mode.isContinuous { scrollTarget = target }
                            scheduleSave()
                        }
                    }
                )
                .tint(.white)
                .disabled(pages.isEmpty)
                Button {
                    goToNextChapter()
                } label: {
                    Image(systemName: "chevron.right").foregroundStyle(.white)
                }
                .disabled(!canGoNextChapter)
            }
            Text(pages.isEmpty ? " " : "\(currentPage + 1) / \(pages.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
        }
        .padding(.horizontal)
        .padding(.bottom, 6)
        .onChange(of: currentPage) { _, value in
            sliderValue = Double(value)
        }
    }

    // MARK: - Actions

    private func handleTap(_ location: CGPoint, width: CGFloat) {
        if mode.isContinuous {
            withAnimation { showUI.toggle() }
            return
        }
        let third = width / 3
        if location.x < third {
            mode.isRTL ? goForward() : goBackward()
        } else if location.x > width - third {
            mode.isRTL ? goBackward() : goForward()
        } else {
            withAnimation { showUI.toggle() }
        }
    }

    private func goBackward() {
        if mode.isContinuous {
            let target = max(0, currentPage - 1)
            currentPage = target
            scrollTarget = target
            scheduleSave()
            return
        }
        if currentPage > 0 {
            currentPage -= 1
            scheduleSave()
        } else if let previousChapter {
            openChapter(previousChapter)
        }
    }

    private func goForward() {
        if mode.isContinuous {
            let target = min(pages.count - 1, currentPage + 1)
            currentPage = target
            scrollTarget = target
            scheduleSave()
            return
        }
        if currentPage < pages.count - 1 {
            currentPage += 1
            scheduleSave()
        } else if let nextChapter {
            openChapter(nextChapter)
        }
    }

    private var visibleSpanIndex: Int? {
        guard let span = span(for: currentPage) else { return nil }
        return spans.firstIndex { $0.chapter.key == span.chapter.key }
    }

    private var canGoPreviousChapter: Bool {
        previousChapter != nil
    }

    private var canGoNextChapter: Bool {
        mode.isContinuous ? nextChapter != nil : (currentPage < pages.count - 1 || nextChapter != nil)
    }

    private func goToPreviousChapter() {
        if mode.isContinuous {
            if let previousChapter { skip(to: previousChapter) }
            return
        }
        if let previousChapter { openChapter(previousChapter) }
    }

    private func goToNextChapter() {
        if mode.isContinuous {
            if let nextChapter { skip(to: nextChapter) }
            return
        }
        if let nextChapter { openChapter(nextChapter) }
    }

    /// Replaces the reader stack with `target` in continuous modes: everything
    /// in flight is cancelled, the current pages are dropped, and the new
    /// chapter loads at the top with no scrolling. Repeated presses keep
    /// skipping because `chapter` changes synchronously.
    private func skip(to target: ChapterRecord) {
        guard target.key != chapter.key else { return }
        saveTask?.cancel()
        saveTask = nil
        persistProgress()
        // Skipping past a chapter counts as reading it.
        LibraryStore.markRead(chapter(at: currentPage), read: true)
        try? context.save()

        cancelInFlightWork()
        loadGeneration += 1
        let generation = loadGeneration

        chapter = target
        pages = []
        spans = []
        errorText = nil
        loading = true
        switchingChapter = true
        currentPage = 0
        sliderValue = 0
        scrollTarget = nil

        chapterLoadTask = Task {
            await loadChapter(target, generation: generation)
        }
    }

    private func loadChapter(_ target: ChapterRecord, generation: Int) async {
        defer {
            if generation == loadGeneration {
                loading = false
                switchingChapter = false
            }
        }
        do {
            let loaded = try await loadPages(for: target)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            guard !loaded.isEmpty else {
                errorText = "No pages found"
                return
            }
            pages = loaded
            spans = [ChapterSpan(chapter: target, start: 0, count: loaded.count)]
            currentPage = 0
            sliderValue = 0
            preloadNeighbours()
            preloadNextChapterIfNeeded()
        } catch {
            guard generation == loadGeneration, !Task.isCancelled else { return }
            errorText = error.localizedDescription
        }
    }

    private func cancelInFlightWork() {
        chapterLoadTask?.cancel()
        chapterLoadTask = nil
        appendTask?.cancel()
        appendTask = nil
        nextChapterPreload?.cancel()
        nextChapterPreload = nil
        for task in prefetchTasks.values { task.cancel() }
        prefetchTasks.removeAll()
        loadingMore = false
    }

    /// Switches chapters in place (paged modes). The chapter being left is marked
    /// read, matching the Android behavior when moving to the next chapter.
    private func openChapter(_ target: ChapterRecord) {
        guard target.key != chapter.key else { return }
        saveTask?.cancel()
        nextChapterPreload?.cancel()
        nextChapterPreload = nil
        persistProgress()
        LibraryStore.markRead(chapter, read: true)
        try? context.save()

        chapter = target
        pages = []
        spans = []
        errorText = nil
        loading = true
        currentPage = 0
        sliderValue = 0
        Task { await loadInitialPages() }
    }

    private func icon(for mode: ReaderMode) -> String {
        switch mode {
        case .pagedLTR, .pagedRTL: return "book"
        case .vertical: return "rectangle.portrait"
        case .webtoon: return "rectangle.portrait.fill"
        }
    }

    // MARK: - Continuous loading

    private func pageAppeared(_ page: SourcePage) {
        if page.index > currentPage {
            currentPage = page.index
            updateVisibleChapter()
            scheduleSave()
        }
        prefetch(after: currentPage)
        if currentPage >= pages.count - 5 {
            appendNextChapterIfNeeded()
        }
    }

    /// Seamlessly appends the next chapter's pages in continuous modes.
    private func appendNextChapterIfNeeded() {
        guard mode.isContinuous, !loadingMore, !switchingChapter else { return }
        if errorText != nil { return }
        guard let next = appendChapter else { return }
        loadingMore = true
        let generation = loadGeneration
        let previousChapterRecord = lastLoadedChapter
        appendTask = Task {
            defer { loadingMore = false }
            do {
                let loaded = try await loadPages(for: next)
                guard generation == loadGeneration, !Task.isCancelled, !loaded.isEmpty else { return }
                let start = pages.count
                spans.append(ChapterSpan(chapter: next, start: start, count: loaded.count))
                pages.append(contentsOf: loaded.enumerated().map {
                    SourcePage(index: start + $0.offset, image: $0.element.image)
                })
                LibraryStore.markRead(previousChapterRecord, read: true)
                try? context.save()
                preloadNextChapterIfNeeded()
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                errorText = "Could not load next chapter: \(error.localizedDescription)"
            }
        }
    }

    private func prefetch(after index: Int, count: Int = 8) {
        guard !pages.isEmpty, index >= 0, index < pages.count else { return }
        var targets: [Int] = []
        if index > 0 { targets.append(index - 1) }
        let upper = min(index + count, pages.count - 1)
        if index + 1 <= upper {
            targets.append(contentsOf: (index + 1) ... upper)
        }
        for next in targets {
            prefetchImage(pages[next].image)
        }
    }

    private func prefetchImage(_ image: PageImage) {
        let key = image.cacheKey
        guard prefetchTasks[key] == nil else { return }
        prefetchTasks[key] = Task {
            _ = try? await PageImageLoader.shared.image(for: image)
            prefetchTasks[key] = nil
        }
    }

    private func preloadNeighbours() {
        let targets = [currentPage - 1, currentPage + 1, currentPage + 2, currentPage + 3]
            .filter { $0 >= 0 && $0 < pages.count }
        for index in targets {
            prefetchImage(pages[index].image)
        }
    }

    /// Warms up the next chapter while the end of the current one gets close,
    /// like the Android app's next-chapter preload. The page list is kept in
    /// `pageListCache`, so pressing Next is then only an image load.
    private func preloadNextChapterIfNeeded() {
        guard nextChapterPreload == nil, let nextChapter else { return }
        nextChapterPreload = Task {
            guard let loaded = try? await loadPages(for: nextChapter) else { return }
            for page in loaded.prefix(5) {
                _ = try? await PageImageLoader.shared.image(for: page.image)
            }
        }
    }

    // MARK: - Chapter spans

    private func span(for index: Int) -> ChapterSpan? {
        spans.last { $0.start <= index }
    }

    private func chapter(at index: Int) -> ChapterRecord {
        span(for: index)?.chapter ?? chapter
    }

    private func updateVisibleChapter() {
        guard let span = span(for: currentPage) else { return }
        if span.chapter.key != chapter.key {
            chapter = span.chapter
        }
        trimScrollback()
    }

    /// Continuous modes append chapters forever. Keep at most one chapter
    /// behind the visible one, so `pages` (and the reader's memory) doesn't
    /// grow without bound.
    private func trimScrollback() {
        guard mode.isContinuous, let visible = visibleSpanIndex, visible > 1 else { return }
        let dropCount = visible - 1
        let removedCount = spans.prefix(dropCount).reduce(0) { $0 + $1.count }
        guard removedCount > 0 else { return }
        spans.removeFirst(dropCount)
        pages.removeFirst(removedCount)
        pages = pages.enumerated().map { SourcePage(index: $0.offset, image: $0.element.image) }
        spans = spans.map { ChapterSpan(chapter: $0.chapter, start: $0.start - removedCount, count: $0.count) }
        currentPage = max(0, currentPage - removedCount)
        sliderValue = Double(currentPage)
        restoringScroll = true
        scrollTarget = currentPage
    }

    // MARK: - Data

    private func loadInitialPages() async {
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        errorText = nil
        do {
            let loaded = try await loadPages(for: chapter)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            pages = loaded
            spans = [ChapterSpan(chapter: chapter, start: 0, count: loaded.count)]
            currentPage = min(max(0, chapter.lastPageRead), max(0, loaded.count - 1))
            sliderValue = Double(currentPage)
            preloadNeighbours()
            preloadNextChapterIfNeeded()
        } catch {
            guard generation == loadGeneration else { return }
            errorText = error.localizedDescription
        }
        if generation == loadGeneration {
            loading = false
        }
    }

    private func loadPages(for chapter: ChapterRecord) async throws -> [SourcePage] {
        if let cached = pageListCache[chapter.key] {
            return cached
        }
        let loaded: [SourcePage]
        if let local = DownloadStore.localPages(manga: manga, chapter: chapter) {
            loaded = local
        } else {
            guard let source = SourceManager.shared.source(for: manga) else { throw SourceError.notFound }
            loaded = try await source.pageList(chapter: chapter.toSourceChapter())
        }
        if pageListCache.count > 20 { pageListCache.removeAll() }
        pageListCache[chapter.key] = loaded
        return loaded
    }

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            persistProgress()
        }
    }

    private func persistProgress() {
        guard !pages.isEmpty else { return }
        let target = chapter(at: currentPage)
        let span = span(for: currentPage)
        let localIndex = currentPage - (span?.start ?? 0)
        LibraryStore.saveProgress(
            manga: manga,
            chapter: target,
            pageIndex: localIndex,
            pageCount: span?.count ?? pages.count,
            in: context
        )
        try? context.save()
    }
}
