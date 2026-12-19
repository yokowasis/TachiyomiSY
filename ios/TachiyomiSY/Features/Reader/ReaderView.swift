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
    @State private var saveTask: Task<Void, Never>?
    @State private var jumpToNextAfterLoad = false
    @State private var nextChapterPreload: Task<Void, Never>?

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

    private var nextChapter: ChapterRecord? {
        guard let index = orderedChapters.firstIndex(where: { $0.key == lastLoadedChapter.key }),
              index + 1 < orderedChapters.count
        else { return nil }
        return orderedChapters[index + 1]
    }

    private var previousChapter: ChapterRecord? {
        guard let index = orderedChapters.firstIndex(where: { $0.key == chapter.key }), index > 0 else { return nil }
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

                if loading {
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
                } else if pages.isEmpty {
                    Text("No pages found").foregroundStyle(.white)
                } else {
                    readerContent
                        .ignoresSafeArea()
                        .onTapGesture(coordinateSpace: .local) { location in
                            handleTap(location, width: geometry.size.width)
                        }
                }

                if showUI, !loading, !pages.isEmpty {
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
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: modeRaw) { _, _ in
            // Chapter spans only make sense within one mode; reload the visible chapter.
            let visible = chapter(at: currentPage)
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
                withAnimation { proxy.scrollTo(target, anchor: .top) }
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
        } else if nextChapter == nil, !pages.isEmpty {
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
                    goBackward()
                } label: {
                    Image(systemName: "chevron.left").foregroundStyle(.white)
                }
                .disabled(!canGoBackward)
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
                Button {
                    goForward()
                } label: {
                    Image(systemName: "chevron.right").foregroundStyle(.white)
                }
                .disabled(!canGoForward)
            }
            Text("\(currentPage + 1) / \(pages.count)")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.white.opacity(0.8))
            HStack {
                Button {
                    goToPreviousChapter()
                } label: {
                    Label("Prev chapter", systemImage: "chevron.left")
                }
                .disabled(!canGoPreviousChapter)
                Spacer()
                Button {
                    goToNextChapter()
                } label: {
                    Label("Next chapter", systemImage: "chevron.right")
                }
                .disabled(!canGoNextChapter)
            }
            .font(.caption)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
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
        if mode.isContinuous, let index = visibleSpanIndex, index > 0 { return true }
        return previousChapter != nil
    }

    private var canGoNextChapter: Bool {
        if mode.isContinuous, let index = visibleSpanIndex, index + 1 < spans.count { return true }
        return nextChapter != nil
    }

    private func goToPreviousChapter() {
        if mode.isContinuous, let index = visibleSpanIndex, index > 0 {
            let target = spans[index - 1].start
            currentPage = target
            scrollTarget = target
            updateVisibleChapter()
            scheduleSave()
            return
        }
        if let previousChapter { openChapter(previousChapter) }
    }

    private func goToNextChapter() {
        if mode.isContinuous, let index = visibleSpanIndex {
            if index + 1 < spans.count {
                let target = spans[index + 1].start
                currentPage = target
                scrollTarget = target
                updateVisibleChapter()
                scheduleSave()
            } else if nextChapter != nil {
                jumpToNextAfterLoad = true
                appendNextChapterIfNeeded(force: true)
            }
            return
        }
        if let nextChapter { openChapter(nextChapter) }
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
        prefetch(after: page.index)
        if page.index >= pages.count - 2 {
            appendNextChapterIfNeeded()
        }
    }

    /// Seamlessly appends the next chapter's pages in continuous modes.
    private func appendNextChapterIfNeeded(force: Bool = false) {
        guard mode.isContinuous, !loadingMore else { return }
        if !force, errorText != nil { return }
        guard let next = nextChapter else { return }
        loadingMore = true
        let previousChapterRecord = lastLoadedChapter
        Task {
            defer { loadingMore = false }
            do {
                let loaded = try await loadPages(for: next)
                guard !loaded.isEmpty else { return }
                let start = pages.count
                spans.append(ChapterSpan(chapter: next, start: start, count: loaded.count))
                pages.append(contentsOf: loaded.enumerated().map {
                    SourcePage(index: start + $0.offset, image: $0.element.image)
                })
                LibraryStore.markRead(previousChapterRecord, read: true)
                try? context.save()
                if jumpToNextAfterLoad, let last = spans.last {
                    currentPage = last.start
                    scrollTarget = last.start
                    updateVisibleChapter()
                    jumpToNextAfterLoad = false
                }
            } catch {
                jumpToNextAfterLoad = false
                errorText = "Could not load next chapter: \(error.localizedDescription)"
            }
        }
    }

    private func prefetch(after index: Int, count: Int = 8) {
        guard !pages.isEmpty else { return }
        var targets: [Int] = []
        if index > 0 { targets.append(index - 1) }
        let upper = min(index + count, pages.count - 1)
        if index + 1 <= upper {
            targets.append(contentsOf: (index + 1) ... upper)
        }
        for next in targets {
            let image = pages[next].image
            Task { _ = try? await PageImageLoader.shared.image(for: image) }
        }
    }

    private func preloadNeighbours() {
        let targets = [currentPage - 1, currentPage + 1, currentPage + 2, currentPage + 3]
            .filter { $0 >= 0 && $0 < pages.count }
        for index in targets {
            let image = pages[index].image
            Task { _ = try? await PageImageLoader.shared.image(for: image) }
        }
    }

    /// Warms up the next chapter while the end of the current one gets close,
    /// like the Android app's next-chapter preload.
    private func preloadNextChapterIfNeeded() {
        guard !mode.isContinuous, nextChapterPreload == nil, let nextChapter else { return }
        nextChapterPreload = Task {
            guard let loaded = try? await loadPages(for: nextChapter) else { return }
            for page in loaded.prefix(3) {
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
        guard let span = span(for: currentPage), span.chapter.key != chapter.key else { return }
        chapter = span.chapter
    }

    // MARK: - Data

    private func loadInitialPages() async {
        loading = true
        errorText = nil
        do {
            let loaded = try await loadPages(for: chapter)
            pages = loaded
            spans = [ChapterSpan(chapter: chapter, start: 0, count: loaded.count)]
            currentPage = min(max(0, chapter.lastPageRead), max(0, loaded.count - 1))
            sliderValue = Double(currentPage)
            preloadNeighbours()
        } catch {
            errorText = error.localizedDescription
        }
        loading = false
    }

    private func loadPages(for chapter: ChapterRecord) async throws -> [SourcePage] {
        if let local = DownloadStore.localPages(manga: manga, chapter: chapter) {
            return local
        }
        guard let source = SourceManager.shared.source(for: manga) else { throw SourceError.notFound }
        return try await source.pageList(chapter: chapter.toSourceChapter())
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
