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
    /// Scroll target that the scroll view is currently animating/restoring towards.
    /// Visible-page updates are ignored until the target reaches the viewport edge.
    @State private var pendingScrollTarget: Int?
    @State private var pendingScrollReset: Task<Void, Never>?
    @State private var saveTask: Task<Void, Never>?
    @State private var nextChapterPreload: Task<Void, Never>?
    @State private var preloadedNextChapterKey: String?
    @State private var chapterLoadTask: Task<Void, Never>?
    @State private var appendTask: Task<Void, Never>?
    /// Runs prefetch decodes serially. Kept as a reference type so queue
    /// bookkeeping never invalidates the view while scrolling.
    @State private var prefetcher = ReaderPrefetcher()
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

    private static let scrollSpace = "readerScroll"

    private var mode: ReaderMode { ReaderMode(rawValue: modeRaw) ?? .pagedLTR }

    /// Page index inside the chapter currently being read. In continuous modes `currentPage`
    /// is an index into the combined page list, while the slider/progress indicator should be
    /// scoped to the visible chapter so it never crosses into an appended chapter.
    private var currentChapterPageIndex: Int {
        guard mode.isContinuous, let span = span(for: currentPage) else { return currentPage }
        return max(0, min(currentPage - span.start, max(0, span.count - 1)))
    }

    /// Number of pages in the visible chapter (continuous) or in the loaded chapter (paged).
    private var currentChapterPageCount: Int {
        guard mode.isContinuous, let span = span(for: currentPage) else { return pages.count }
        return span.count
    }

    private var pageIndicatorText: String {
        guard !pages.isEmpty else { return " " }
        return "\(currentChapterPageIndex + 1) / \(currentChapterPageCount)"
    }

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
            prefetch(after: currentPage)
            if currentPage >= pages.count - 3 {
                preloadNextChapterIfNeeded()
            }
        }
    }

    private var continuousReader: some View {
        GeometryReader { viewport in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: mode == .webtoon ? 0 : 8) {
                        ForEach(pages) { page in
                            pageView(
                                page,
                                fitWidth: mode == .webtoon,
                                isActive: page.index >= currentPage - 1 && page.index <= currentPage + 3
                            )
                                .id(page.index)
                                .background(
                                    GeometryReader { pageGeometry in
                                        Color.clear.preference(
                                            key: VisiblePageFramesKey.self,
                                            value: [page.index: pageGeometry.frame(in: .named(Self.scrollSpace))]
                                        )
                                    }
                                )
                        }
                        continuousFooter
                    }
                }
                .coordinateSpace(name: Self.scrollSpace)
                .onPreferenceChange(VisiblePageFramesKey.self) { frames in
                    updateVisiblePage(from: frames, viewportHeight: viewport.size.height)
                }
                .onAppear {
                    syncSliderToCurrentPage()
                    if currentPage > 0 {
                        let target = currentPage
                        if pendingScrollTarget == nil {
                            markPendingScroll(target)
                        }
                        DispatchQueue.main.async { proxy.scrollTo(target, anchor: .top) }
                    }
                }
                .onChange(of: scrollTarget) { _, target in
                    guard let target else { return }
                    markPendingScroll(target)
                    if restoringScroll {
                        // Content above was dropped; keep the visible page at the top
                        // without animating.
                        proxy.scrollTo(target, anchor: .top)
                        restoringScroll = false
                    } else {
                        withAnimation { proxy.scrollTo(target, anchor: .top) }
                    }
                    scrollTarget = nil
                }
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

    private func pageView(_ page: SourcePage, fitWidth: Bool, isActive: Bool = true) -> some View {
        CachedImage(
            page: page.image,
            contentMode: .fit,
            loadedIdentifier: "readerPageImage",
            isActive: isActive
        ) {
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
                    in: 0 ... Double(max(1, currentChapterPageCount - 1)),
                    step: 1,
                    onEditingChanged: { editing in
                        if !editing { commitSliderSeek() }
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
            Text(pageIndicatorText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
                .accessibilityIdentifier("readerPageIndicator")
        }
        .padding(.horizontal)
        .padding(.bottom, 6)
        .onAppear { syncSliderToCurrentPage() }
        .onChange(of: currentPage) { _, _ in
            syncSliderToCurrentPage()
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
            goToChapter(previousChapter, next: false)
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
            goToChapter(nextChapter, next: true)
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
        guard let previousChapter else { return }
        goToChapter(previousChapter, next: false)
    }

    private func goToNextChapter() {
        guard let nextChapter else { return }
        goToChapter(nextChapter, next: true)
    }

    private func goToChapter(_ target: ChapterRecord, next: Bool) {
        if mode.isContinuous {
            skip(to: target, next: next)
        } else {
            openChapter(target, next: next)
        }
    }

    /// Applies the chapter read-state rules for moving to `target`:
    /// Next marks all earlier chapters read; Previous marks all later chapters
    /// unread and resets their saved page.
    private func applyReadStateTransition(to target: ChapterRecord, next: Bool) {
        if next {
            LibraryStore.markChaptersBeforeRead(manga: manga, chapter: target)
        } else {
            LibraryStore.markChaptersAfterUnread(manga: manga, chapter: target)
        }
        try? context.save()
    }

    /// Replaces the reader stack with `target` in continuous modes: everything
    /// in flight is cancelled, the current pages are dropped, and the new
    /// chapter loads at the top with no scrolling. Repeated presses keep
    /// skipping because `chapter` changes synchronously.
    private func skip(to target: ChapterRecord, next: Bool) {
        guard target.key != chapter.key else { return }
        saveTask?.cancel()
        saveTask = nil
        persistProgress()
        applyReadStateTransition(to: target, next: next)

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
            prefetch(after: currentPage)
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
        pendingScrollReset?.cancel()
        pendingScrollReset = nil
        pendingScrollTarget = nil
        preloadedNextChapterKey = nil
        prefetcher.cancel()
        loadingMore = false
    }

    /// Switches chapters in place (paged modes), applying the same Next/Previous
    /// read-state rules as continuous mode.
    private func openChapter(_ target: ChapterRecord, next: Bool) {
        guard target.key != chapter.key else { return }
        saveTask?.cancel()
        nextChapterPreload?.cancel()
        nextChapterPreload = nil
        preloadedNextChapterKey = nil
        persistProgress()
        applyReadStateTransition(to: target, next: next)

        chapter = target
        pages = []
        spans = []
        errorText = nil
        loading = true
        currentPage = 0
        sliderValue = 0
        Task { await loadInitialPages(resumeProgress: false) }
    }

    private func icon(for mode: ReaderMode) -> String {
        switch mode {
        case .pagedLTR, .pagedRTL: return "book"
        case .vertical: return "rectangle.portrait"
        case .webtoon: return "rectangle.portrait.fill"
        }
    }

    private func syncSliderToCurrentPage() {
        sliderValue = Double(currentChapterPageIndex)
    }

    private func commitSliderSeek() {
        guard !pages.isEmpty else { return }
        let requested = max(0, Int(sliderValue.rounded()))
        if mode.isContinuous {
            let span = span(for: currentPage)
            let start = span?.start ?? 0
            let count = span?.count ?? pages.count
            let local = min(requested, max(0, count - 1))
            let target = min(max(0, start + local), pages.count - 1)
            currentPage = target
            sliderValue = Double(target - start)
            scrollTarget = target
        } else {
            let target = min(requested, max(0, pages.count - 1))
            currentPage = target
            sliderValue = Double(target)
        }
        scheduleSave()
    }

    // MARK: - Continuous loading

    private func markPendingScroll(_ target: Int) {
        pendingScrollTarget = target
        pendingScrollReset?.cancel()
        pendingScrollReset = Task {
            try? await Task.sleep(nanoseconds: 800_000_000)
            guard !Task.isCancelled else { return }
            if pendingScrollTarget == target {
                pendingScrollTarget = nil
            }
        }
    }

    /// Tracks the top-most page actually visible in the scroll viewport. The old
    /// `onAppear` tracking jumped to the highest page LazyVStack happened to realize
    /// (so the first page could show "5"), and never moved backwards when scrolling up.
    private func updateVisiblePage(from frames: [Int: CGRect], viewportHeight: CGFloat) {
        guard mode.isContinuous, !pages.isEmpty, viewportHeight > 0 else { return }
        if let pending = pendingScrollTarget {
            guard let frame = frames[pending],
                  abs(frame.minY) <= 4 || abs(frame.maxY - viewportHeight) <= 4
            else { return }
            pendingScrollTarget = nil
            pendingScrollReset?.cancel()
            pendingScrollReset = nil
            if pending != currentPage {
                currentPage = pending
            }
            updateVisibleChapter()
            syncSliderToCurrentPage()
            prefetch(after: currentPage)
            if currentPage >= pages.count - 5 {
                appendNextChapterIfNeeded()
            }
            return
        }
        let tolerance: CGFloat = 1
        let visible = frames.filter { index, frame in
            index >= 0 && index < pages.count
                && frame.maxY > tolerance && frame.minY < viewportHeight - tolerance
        }
        guard let topIndex = visible.keys.min() else { return }
        if topIndex != currentPage {
            currentPage = topIndex
            updateVisibleChapter()
            syncSliderToCurrentPage()
            scheduleSave()
            prefetch(after: currentPage)
        }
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
            } catch {
                guard generation == loadGeneration, !Task.isCancelled else { return }
                errorText = "Could not load next chapter: \(error.localizedDescription)"
            }
        }
    }

    /// Warms upcoming pages nearest-first in one serial queue. A new page
    /// replaces the queue instead of stacking parallel decodes of huge pages.
    private func prefetch(after index: Int, count: Int = 4) {
        guard !pages.isEmpty, index >= 0, index < pages.count else { return }
        var targets: [Int] = []
        let upper = min(index + count, pages.count - 1)
        if index + 1 <= upper {
            targets.append(contentsOf: (index + 1) ... upper)
        }
        if index > 0 { targets.append(index - 1) }
        prefetcher.start(targets.map { pages[$0].image })
    }

    /// Warms up the next chapter only when the end of a paged chapter is
    /// close. The page list is kept in `pageListCache`, so pressing Next is
    /// then only an image load. Continuous modes append the next chapter
    /// through `appendNextChapterIfNeeded` instead.
    private func preloadNextChapterIfNeeded() {
        guard !mode.isContinuous, let nextChapter,
              preloadedNextChapterKey != nextChapter.key else { return }
        preloadedNextChapterKey = nextChapter.key
        nextChapterPreload?.cancel()
        nextChapterPreload = Task {
            defer { nextChapterPreload = nil }
            guard let loaded = try? await loadPages(for: nextChapter), !Task.isCancelled else { return }
            for page in loaded.prefix(3) {
                if Task.isCancelled { return }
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
        syncSliderToCurrentPage()
        restoringScroll = true
        markPendingScroll(currentPage)
        scrollTarget = currentPage
    }

    // MARK: - Data

    private func loadInitialPages(resumeProgress: Bool = true) async {
        loadGeneration += 1
        let generation = loadGeneration
        loading = true
        errorText = nil
        do {
            let loaded = try await loadPages(for: chapter)
            guard generation == loadGeneration, !Task.isCancelled else { return }
            pages = loaded
            spans = [ChapterSpan(chapter: chapter, start: 0, count: loaded.count)]
            let savedPage = resumeProgress ? chapter.lastPageRead : 0
            currentPage = min(max(0, savedPage), max(0, loaded.count - 1))
            syncSliderToCurrentPage()
            if mode.isContinuous, currentPage > 0 {
                markPendingScroll(currentPage)
            }
            prefetch(after: currentPage)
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

/// Page frames in the continuous reader's scroll coordinate space, keyed by page index.
private struct VisiblePageFramesKey: PreferenceKey {
    static var defaultValue: [Int: CGRect] = [:]

    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}


/// Serial prefetch queue for the reader. The task decodes at most one warm-up
/// image at a time and drops images the memory cache already holds; replacing
/// or cancelling it never writes SwiftUI state, so scrolling preference
/// updates cannot bounce back into another prefetch pass.
@MainActor
private final class ReaderPrefetcher {
    private var task: Task<Void, Never>?

    func start(_ images: [PageImage]) {
        task?.cancel()
        guard !images.isEmpty else {
            task = nil
            return
        }
        task = Task {
            for image in images {
                if Task.isCancelled { return }
                if PageImageLoader.shared.cachedImage(for: image) != nil { continue }
                _ = try? await PageImageLoader.shared.image(for: image)
            }
        }
    }

    func cancel() {
        task?.cancel()
        task = nil
    }
}
