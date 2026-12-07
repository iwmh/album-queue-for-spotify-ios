import XCTest

final class CatalogRetentionTests: XCTestCase {
    @MainActor
    func testAlbumsOnlyContinuesPastConsecutivePagesOfSingles() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-catalog-album-gaps", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let albumsOnly = app.buttons["アルバムのみ"]
        XCTAssertTrue(albumsOnly.waitForExistence(timeout: 8))
        albumsOnly.tap()
        scrollDown(to: app.buttons["album-release12"], in: app)
        app.swipeUp()
        XCTAssertTrue(app.buttons["album-saveda"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["album-single60"].exists)
    }

    @MainActor
    func testShowsReleaseTypesFiltersBothSourcesAndAddsFromSpotifyList() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let album = app.buttons["album-saveda"]
        let single = app.buttons["album-newb"]
        XCTAssertTrue(single.waitForExistence(timeout: 8))
        XCTAssertTrue(single.label.contains("シングル・EP"))
        XCTAssertTrue(album.label.contains("アルバム"))

        let albumsOnly = app.buttons["アルバムのみ"]
        let all = app.buttons["シングル・EPを含む"]
        albumsOnly.tap()
        XCTAssertTrue(single.waitForNonExistence(timeout: 5))
        XCTAssertTrue(album.exists)
        all.tap()

        let add = app.buttons["add-album-newb"]
        XCTAssertTrue(add.waitForExistence(timeout: 5))
        add.tap()
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 8))
        XCTAssertTrue(confirmation.staticTexts["「窓辺の音楽」を追加しました。"].exists)
        confirmation.buttons["閉じる"].tap()
        XCTAssertTrue(app.navigationBars["新譜"].exists)
        app.tabBars.buttons["次に聴く"].tap()
        XCTAssertTrue(app.buttons["album-actions-newb"].waitForExistence(timeout: 8))
        app.tabBars.buttons["新譜"].tap()

        searchForJazz(in: app)
        XCTAssertTrue(album.waitForExistence(timeout: 8))
        XCTAssertTrue(single.waitForNonExistence(timeout: 5))

        app.buttons["MusicBrainz"].tap()
        let musicBrainzSingle = app.buttons["release-group-newb"]
        let musicBrainzAlbum = app.buttons["release-group-saveda"]
        XCTAssertTrue(musicBrainzSingle.waitForExistence(timeout: 8))
        XCTAssertTrue(musicBrainzSingle.label.contains("シングル"))
        albumsOnly.tap()
        XCTAssertTrue(musicBrainzAlbum.waitForExistence(timeout: 8))
        XCTAssertTrue(musicBrainzSingle.waitForNonExistence(timeout: 5))
        all.tap()
        XCTAssertTrue(musicBrainzSingle.waitForExistence(timeout: 8))
        searchForJazz(in: app)
        XCTAssertTrue(musicBrainzAlbum.waitForExistence(timeout: 8))
        XCTAssertTrue(musicBrainzSingle.waitForNonExistence(timeout: 5))
    }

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

    @MainActor
    private func searchForJazz(in app: XCUIApplication) {
        app.buttons["作品を検索"].tap()
        let genre = app.textFields["catalog-genre"]
        XCTAssertTrue(genre.waitForExistence(timeout: 5))
        genre.tap()
        genre.typeText("jazz")
        app.buttons["検索"].tap()
    }
}
