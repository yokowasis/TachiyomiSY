import XCTest

final class TachiyomiSYUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        var arguments = ["-uitest-reset", "-disabledSourceIds", ""]
        if let config = SuwayomiTestConfig.config {
            arguments += [
                "-suwayomiServerURL", config.serverURL,
                "-suwayomiUsername", config.username,
                "-suwayomiPassword", config.password,
            ]
        }
        app.launchArguments = arguments
        app.launch()
    }

    private func requireSuwayomiConfig() throws {
        try XCTSkipIf(SuwayomiTestConfig.config == nil, "SuwayomiTestConfig.swift missing")
    }

    func testBrowseFavoriteReadHistoryFlow() {
        attach("01-library-empty")

        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()
        attach("02-browse-sources")

        let localSource = app.descendants(matching: .any)["source.0"].firstMatch
        XCTAssertTrue(localSource.waitForExistence(timeout: 5))
        localSource.tap()
        attach("03-local-source")

        let sample = app.descendants(matching: .any)["browseManga.Sample Manga"].firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 5))
        sample.tap()

        let addToLibrary = app.buttons["Add to library"].firstMatch
        XCTAssertTrue(addToLibrary.waitForExistence(timeout: 10))
        attach("04-manga-detail")
        addToLibrary.tap()

        let startReading = app.buttons["Start reading"].firstMatch
        XCTAssertTrue(startReading.waitForExistence(timeout: 10))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: startReading)
        wait(for: [enabled], timeout: 10)
        startReading.tap()

        XCTAssertTrue(app.buttons["Close reader"].waitForExistence(timeout: 15))
        sleep(1)
        attach("05-reader-page-1")
        app.swipeLeft()
        sleep(1)
        attach("06-reader-page-2")
        app.buttons["Close reader"].tap()

        app.tabBars.buttons["Library"].tap()
        attach("07-library-populated")
        let libraryItem = app.descendants(matching: .any)["libraryManga.0:Sample Manga"].firstMatch
        XCTAssertTrue(libraryItem.waitForExistence(timeout: 5))
        libraryItem.tap()

        let continueButton = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Continue'")).firstMatch
        XCTAssertTrue(continueButton.waitForExistence(timeout: 5))
        attach("08-continue-reading")

        app.tabBars.buttons["History"].tap()
        attach("09-history")
        let historyEntry = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'history.'")).firstMatch
        XCTAssertTrue(historyEntry.waitForExistence(timeout: 5))
    }

    func testContinuousReaderStartsAtPageOne() {
        app.terminate()
        app.launchArguments = ["-uitest-reset", "-disabledSourceIds", "", "-readerMode", "vertical"]
        app.launch()

        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()

        let localSource = app.descendants(matching: .any)["source.0"].firstMatch
        XCTAssertTrue(localSource.waitForExistence(timeout: 5))
        localSource.tap()

        let sample = app.descendants(matching: .any)["browseManga.Sample Manga"].firstMatch
        XCTAssertTrue(sample.waitForExistence(timeout: 5))
        sample.tap()

        let addToLibrary = app.buttons["Add to library"].firstMatch
        XCTAssertTrue(addToLibrary.waitForExistence(timeout: 10))
        addToLibrary.tap()

        let startReading = app.buttons["Start reading"].firstMatch
        XCTAssertTrue(startReading.waitForExistence(timeout: 10))
        let enabled = expectation(for: NSPredicate(format: "isEnabled == true"), evaluatedWith: startReading)
        wait(for: [enabled], timeout: 10)
        startReading.tap()

        let indicator = app.staticTexts["readerPageIndicator"].firstMatch
        XCTAssertTrue(indicator.waitForExistence(timeout: 15))
        sleep(1)
        XCTAssertEqual(indicator.label, "1 / 6")

        let slider = app.sliders.firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 5))
        slider.adjust(toNormalizedSliderPosition: 0.2)
        sleep(1)
        XCTAssertEqual(indicator.label, "2 / 6")
        slider.adjust(toNormalizedSliderPosition: 0.0)
        sleep(1)
        XCTAssertEqual(indicator.label, "1 / 6")
    }

    func testMangaKOnlineSource() {
        exerciseOnlineSource(sourceId: "5020395055978987501", screenshotPrefix: "10-mangak")
    }

    func testKomikuOnlineSource() {
        exerciseOnlineSource(sourceId: "4838485846640015979", screenshotPrefix: "14-komiku")
    }

    func testSuwayomiServerSource() throws {
        try requireSuwayomiConfig()
        // Page images come from the live server, whose chapter content can be
        // unavailable (404) for chapters that were never fetched there. The
        // earlier warmed-chapter run verified real image rendering.
        exerciseOnlineSource(sourceId: "7300000000000000001", screenshotPrefix: "20-suwayomi", requiresImage: false)
    }

    func testWeebCentralOnlineSource() {
        exerciseOnlineSource(sourceId: "2131019126180322627", screenshotPrefix: "24-weebcentral", searchQuery: "One Piece")
    }

    func testGodaOnlineSource() {
        // The chapt.top image CDN is behind a Cloudflare challenge on this network,
        // so only browsing/detail/reader-open are verified here.
        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()
        let source = app.descendants(matching: .any)["source.4273874799952447458"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()
        let firstManga = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'browseManga.'"))
            .firstMatch
        XCTAssertTrue(firstManga.waitForExistence(timeout: 30))
        firstManga.tap()
        let firstChapter = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chapterRow.'"))
            .firstMatch
        XCTAssertTrue(firstChapter.waitForExistence(timeout: 30))
        attach("18-goda-detail")
        firstChapter.tap()
        XCTAssertTrue(app.buttons["Close reader"].waitForExistence(timeout: 30))
        attach("19-goda-reader")
        app.buttons["Close reader"].tap()
    }

    /// Browses an online source, opens the first manga and chapter, and verifies
    /// that a page image actually renders in the reader.
    private func exerciseOnlineSource(sourceId: String, screenshotPrefix: String, requiresImage: Bool = true, searchQuery: String? = nil) {
        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()

        let source = app.descendants(matching: .any)["source.\(sourceId)"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()

        if let searchQuery {
            app.swipeDown()
            let searchField = app.searchFields.firstMatch
            XCTAssertTrue(searchField.waitForExistence(timeout: 10))
            searchField.tap()
            searchField.typeText(searchQuery + "\n")
        }

        let firstManga = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'browseManga.'"))
            .firstMatch
        XCTAssertTrue(firstManga.waitForExistence(timeout: 30))
        attach("\(screenshotPrefix)-browse")
        firstManga.tap()

        let firstChapter = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chapterRow.'"))
            .firstMatch
        XCTAssertTrue(firstChapter.waitForExistence(timeout: 30))
        attach("\(screenshotPrefix)-detail")
        firstChapter.tap()

        XCTAssertTrue(app.buttons["Close reader"].waitForExistence(timeout: 30))
        if requiresImage {
            XCTAssertTrue(app.images["readerPageImage"].firstMatch.waitForExistence(timeout: 30), "First page image never rendered")
            attach("\(screenshotPrefix)-reader")
            app.swipeLeft()
            XCTAssertTrue(app.images["readerPageImage"].firstMatch.waitForExistence(timeout: 30), "Second page image never rendered")
            attach("\(screenshotPrefix)-reader-page2")
        } else {
            attach("\(screenshotPrefix)-reader")
            // Advance a couple of pages so progress is pushed back to the server.
            app.swipeLeft()
            app.swipeLeft()
        }
        app.buttons["Close reader"].tap()
    }

    func testSuwayomiScanlatorDisplayAndFilter() throws {
        try requireSuwayomiConfig()
        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()

        let source = app.descendants(matching: .any)["source.7300000000000000001"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()

        // The searchable bar is revealed by pulling the content down.
        app.swipeDown()
        let searchField = app.searchFields.firstMatch
        XCTAssertTrue(searchField.waitForExistence(timeout: 10))
        searchField.tap()
        searchField.typeText("Frozen Player\n")

        // Target a specific manga: the first alphabetical match may have no scanlators.
        let firstManga = app.descendants(matching: .any)["browseManga./manga/106"].firstMatch
        XCTAssertTrue(firstManga.waitForExistence(timeout: 30))
        firstManga.tap()

        let chapterRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chapterRow.'"))
            .firstMatch
        XCTAssertTrue(chapterRow.waitForExistence(timeout: 30))

        let scanlatorChip = app.staticTexts
            .matching(NSPredicate(format: "label == 'official' OR label == 'unofficial'"))
            .firstMatch
        XCTAssertTrue(scanlatorChip.waitForExistence(timeout: 30), "Scanlator not shown in chapter row")
        attach("21-scanlator-rows")

        app.buttons["Filter"].firstMatch.tap()
        let scanlatorMenu = app.buttons["All scanlators"].firstMatch
        XCTAssertTrue(scanlatorMenu.waitForExistence(timeout: 5), "Scanlator filter missing from menu")
        attach("22-scanlator-filter-menu")
    }

    func testSuwayomiLibrarySync() throws {
        try requireSuwayomiConfig()
        app.tabBars.buttons["More"].tap()
        app.staticTexts["Settings"].firstMatch.tap()

        let syncButton = app.buttons["Sync library now"].firstMatch
        var attempts = 0
        while !syncButton.exists && attempts < 6 {
            app.swipeUp()
            attempts += 1
        }
        XCTAssertTrue(syncButton.waitForExistence(timeout: 10))
        attach("25-settings-suwayomi")
        syncButton.tap()

        let summary = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Pulled'")).firstMatch
        XCTAssertTrue(summary.waitForExistence(timeout: 180), "Library sync did not finish")
        attach("26-library-synced")

        app.tabBars.buttons["Library"].tap()
        let libraryCell = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'libraryManga.'"))
            .firstMatch
        XCTAssertTrue(libraryCell.waitForExistence(timeout: 5), "Synced manga should appear in the library")
    }

    func testGlobalSearchAcrossSources() {
        app.tabBars.buttons["Browse"].tap()
        let searchButton = app.buttons["globalSearchButton"].firstMatch
        XCTAssertTrue(searchButton.waitForExistence(timeout: 5))
        searchButton.tap()

        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("Sample\n")

        // Local source answers quickly; the other sources keep loading in the
        // background without blocking the UI.
        XCTAssertTrue(app.staticTexts["Local source"].firstMatch.waitForExistence(timeout: 30))
        XCTAssertTrue(app.staticTexts["Sample Manga"].firstMatch.waitForExistence(timeout: 5))
        attach("27-global-search")
    }

    func testSuwayomiGlobalSearchOpensResult() throws {
        try requireSuwayomiConfig()
        app.tabBars.buttons["Browse"].tap()
        app.buttons["globalSearchButton"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        if !field.exists { app.swipeDown() }
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText("hero has returned\n")

        let result = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'globalResult.7300000000000000001'"))
            .firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 150))
        attach("28-global-search-suwayomi")
        result.tap()

        let chapterRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH 'chapterRow.'"))
            .firstMatch
        XCTAssertTrue(chapterRow.waitForExistence(timeout: 120), "Suwayomi global search result has no chapters")
        attach("29-global-search-suwayomi-detail")
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
