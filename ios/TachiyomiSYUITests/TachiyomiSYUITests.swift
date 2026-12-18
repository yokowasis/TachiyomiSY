import XCTest

final class TachiyomiSYUITests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments = ["-uitest-reset"]
        app.launch()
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

    func testMangaKOnlineSource() {
        exerciseOnlineSource(sourceId: "5020395055978987501", screenshotPrefix: "10-mangak")
    }

    func testKomikuOnlineSource() {
        exerciseOnlineSource(sourceId: "4838485846640015979", screenshotPrefix: "14-komiku")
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
    private func exerciseOnlineSource(sourceId: String, screenshotPrefix: String) {
        let browseSources = app.buttons["Browse sources"].firstMatch
        XCTAssertTrue(browseSources.waitForExistence(timeout: 10))
        browseSources.tap()

        let source = app.descendants(matching: .any)["source.\(sourceId)"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 5))
        source.tap()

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
        XCTAssertTrue(app.images["readerPageImage"].firstMatch.waitForExistence(timeout: 30), "First page image never rendered")
        attach("\(screenshotPrefix)-reader")
        app.swipeLeft()
        XCTAssertTrue(app.images["readerPageImage"].firstMatch.waitForExistence(timeout: 30), "Second page image never rendered")
        attach("\(screenshotPrefix)-reader-page2")
        app.buttons["Close reader"].tap()
    }

    private func attach(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
