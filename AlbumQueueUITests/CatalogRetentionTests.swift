import XCTest

final class CatalogRetentionTests: XCTestCase {
    @MainActor
    func testKeepsLoadedPagesAfterReturningFromDetailAndOtherTabs() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-paginated-catalog", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let more = app.buttons["次の結果を読み込む"]
        let searchField = app.textFields["作品名・アーティスト名"]
        XCTAssertTrue(app.buttons["album-newb"].waitForExistence(timeout: 8))
        XCTAssertFalse(searchField.exists)
        let spotifySecondPage = app.buttons["album-saveda"]
        XCTAssertTrue(more.waitForExistence(timeout: 8))
        more.tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))

        spotifySecondPage.tap()
        let detail = app.navigationBars["アルバム"]
        XCTAssertTrue(detail.waitForExistence(timeout: 8))
        detail.buttons.firstMatch.tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))
        XCTAssertFalse(more.exists)

        app.tabBars.buttons["次に聴く"].tap()
        app.tabBars.buttons["新譜"].tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))
        XCTAssertFalse(more.exists)

        app.buttons["MusicBrainz"].tap()
        XCTAssertTrue(more.waitForExistence(timeout: 8))
        more.tap()
        let musicBrainzSecondPage = app.buttons["release-group-saveda"]
        XCTAssertTrue(musicBrainzSecondPage.waitForExistence(timeout: 8))

        app.tabBars.buttons["発掘"].tap()
        app.tabBars.buttons["新譜"].tap()
        XCTAssertTrue(musicBrainzSecondPage.waitForExistence(timeout: 8))
        XCTAssertFalse(more.exists)

        app.buttons["Spotify"].tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))
        XCTAssertFalse(more.exists)

        app.buttons["作品を検索"].tap()
        XCTAssertTrue(searchField.waitForExistence(timeout: 5))
        searchField.tap()
        searchField.typeText("窓")
        app.buttons["検索"].tap()
        XCTAssertTrue(app.buttons["album-newb"].waitForExistence(timeout: 8))
        XCTAssertTrue(spotifySecondPage.waitForNonExistence(timeout: 5))
        app.buttons["新譜に戻る"].tap()
        XCTAssertTrue(spotifySecondPage.waitForExistence(timeout: 8))
        XCTAssertFalse(searchField.exists)
    }
}
