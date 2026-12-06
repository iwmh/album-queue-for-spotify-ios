import XCTest

final class CatalogRetentionTests: XCTestCase {
    @MainActor
    func testKeepsSourceSwitcherVisibleAndRetainsLoadedPages() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-paginated-catalog", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let searchField = app.textFields["作品名・アーティスト名"]
        let spotify = app.buttons["Spotify"]
        let musicBrainz = app.buttons["MusicBrainz"]
        XCTAssertTrue(app.buttons["album-newb"].waitForExistence(timeout: 8))
        XCTAssertFalse(searchField.exists)
        let spotifySecondPage = app.buttons["album-saveda"]
        scrollDown(to: spotifySecondPage, in: app)

        spotifySecondPage.tap()
        let detail = app.navigationBars["アルバム"]
        XCTAssertTrue(detail.waitForExistence(timeout: 8))
        detail.buttons.firstMatch.tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))

        app.tabBars.buttons["次に聴く"].tap()
        app.tabBars.buttons["新譜"].tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))

        XCTAssertTrue(spotify.isSelected)
        XCTAssertTrue(musicBrainz.isHittable)
        musicBrainz.tap()
        XCTAssertTrue(musicBrainz.isSelected)
        XCTAssertTrue(app.buttons["release-group-newb"].waitForExistence(timeout: 8))
        let musicBrainzSecondPage = app.buttons["release-group-saveda"]
        scrollDown(to: musicBrainzSecondPage, in: app)

        app.tabBars.buttons["発掘"].tap()
        app.tabBars.buttons["新譜"].tap()
        XCTAssertTrue(musicBrainzSecondPage.waitForExistence(timeout: 8))

        XCTAssertTrue(musicBrainz.isSelected)
        XCTAssertTrue(spotify.isHittable)
        spotify.tap()
        scrollDown(to: spotifySecondPage, in: app)

        musicBrainz.tap()
        scrollDown(to: musicBrainzSecondPage, in: app)
        spotify.tap()

        app.buttons["作品を検索"].tap()
        scrollUp(to: searchField, in: app)
        searchField.tap()
        searchField.typeText("窓")
        app.buttons["検索"].tap()
        XCTAssertTrue(app.buttons["album-newb"].waitForExistence(timeout: 8))
        XCTAssertTrue(spotifySecondPage.waitForNonExistence(timeout: 5))
        app.buttons["新譜に戻る"].tap()
        scrollDown(to: spotifySecondPage, in: app)
        XCTAssertFalse(searchField.exists)
    }

    @MainActor
    private func scrollDown(to element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !element.isHittable { app.swipeUp() }
        XCTAssertTrue(element.isHittable)
    }

    @MainActor
    private func scrollUp(to element: XCUIElement, in app: XCUIApplication) {
        for _ in 0..<6 where !element.isHittable { app.swipeDown() }
        XCTAssertTrue(element.isHittable)
    }
}
