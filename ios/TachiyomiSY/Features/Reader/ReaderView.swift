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
    var id: String { chapter.key }
}

/// Port of the reader: paged LTR/RTL, vertical and webtoon modes, tap zones,
/// progress saving and chapter completion.
struct ReaderView: View {
    let manga: MangaRecord
    let chapter: ChapterRecord

    @Environment(\.modelContext) private var context
    @Environment(\.dismiss) private var dismiss

    @AppStorage("readerMode") private var modeRaw = ReaderMode.pagedLTR.rawValue
    @AppStorage("keepScreenOn") private var keepScreenOn = true

    @State private var pages: [SourcePage] = []
    @State private var loading = true
    @State private var errorText: String?
    @State private var currentPage = 0
    @State private var sliderValue: Double = 0
    @State private var showUI = true
    @State private var scrollTarget: Int?
    @State private var saveTask: Task<Void, Never>?

    private var mode: ReaderMode { ReaderMode(rawValue: modeRaw) ?? .pagedLTR }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                Color.black.ignoresSafeArea()

                if loading {
                    ProgressView().tint(.white)
                } else if let errorText {
                    VStack(spacing: 12) {
                        Text("Could not load chapter")
                            .font(.headline)
                            .foregroundStyle(.white)
                        Text(errorText)
                            .font(.footnote)
                            .foregroundStyle(.white.opacity(0.7))
                            .multilineTextAlignment(.center)
                        Button("Retry") { Task { await loadPages() } }
                            .buttonStyle(.borderedProminent)
                        Button("Close") { dismiss() }
                            .tint(.gray)
                    }
                    .padding()
                } else if pages.isEmpty {
                    Text("No pages found")
                        .foregroundStyle(.white)
                } else {
                    readerContent
                        .ignoresSafeArea()
                        .onTapGesture(coordinateSpace: .local) { location in
                            handleTap(location, width: geometry.size.width)
                        }
                }

                if showUI, !loading, errorText == nil, !pages.isEmpty {
                    controls
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.2), value: showUI)
        }
        .task { await loadPages() }
        .onAppear {
            if keepScreenOn { UIApplication.shared.isIdleTimerDisabled = true }
        }
        .onDisappear {
            persistProgress()
            UIApplication.shared.isIdleTimerDisabled = false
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
        }
    }

    private var continuousReader: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: mode == .webtoon ? 0 : 8) {
                    ForEach(pages) { page in
                        pageView(page, fitWidth: mode == .webtoon)
                            .id(page.index)
                            .onAppear {
                                if page.index > currentPage {
                                    currentPage = page.index
                                    scheduleSave()
                                }
                            }
                    }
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

    private func pageView(_ page: SourcePage, fitWidth: Bool) -> some View {
        CachedImage(page: page.image, contentMode: fitWidth ? .fit : .fit, loadedIdentifier: "readerPageImage") {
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
                .opacity(showUI ? 1 : 0)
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
                .disabled(currentPage == 0)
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
                .disabled(currentPage >= pages.count - 1)
            }
            Text("\(currentPage + 1) / \(pages.count)")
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
        if currentPage > 0 {
            currentPage -= 1
            scheduleSave()
        }
    }

    private func goForward() {
        if currentPage < pages.count - 1 {
            currentPage += 1
            scheduleSave()
        }
    }

    private func icon(for mode: ReaderMode) -> String {
        switch mode {
        case .pagedLTR, .pagedRTL: return "book"
        case .vertical: return "rectangle.portrait"
        case .webtoon: return "rectangle.portrait.fill"
        }
    }

    // MARK: - Data

    private func loadPages() async {
        loading = true
        errorText = nil
        defer { loading = false }
        do {
            if let local = DownloadStore.localPages(manga: manga, chapter: chapter) {
                pages = local
            } else if let source = SourceManager.shared.source(for: manga) {
                pages = try await source.pageList(chapter: chapter.toSourceChapter())
            } else {
                throw SourceError.notFound
            }
            currentPage = min(max(0, chapter.lastPageRead), max(0, pages.count - 1))
            sliderValue = Double(currentPage)
            preloadNeighbours()
        } catch {
            errorText = error.localizedDescription
        }
    }

    private func preloadNeighbours() {
        let targets = [currentPage + 1, currentPage + 2].filter { $0 >= 0 && $0 < pages.count }
        for index in targets {
            let image = pages[index].image
            Task { _ = try? await PageImageLoader.shared.image(for: image) }
        }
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
        LibraryStore.saveProgress(
            manga: manga,
            chapter: chapter,
            pageIndex: currentPage,
            pageCount: pages.count,
            in: context
        )
        try? context.save()
    }
}
