import XCTest

final class SpotifyWelcomeTests: XCTestCase {
    @MainActor
    func testFirstLaunchStartsWithSpotifySignIn() {
        continueAfterFailure = false
        let app = launchSignedOut()
        let welcome = app.staticTexts["spotifyWelcome"]
        let signIn = app.buttons["spotifySignIn"]

        XCTAssertTrue(welcome.waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.firstMatch.exists)
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        signIn.tap()

        let album = app.descendants(matching: .any)["album-newb"].firstMatch
        XCTAssertTrue(album.waitForExistence(timeout: 8))
        XCTAssertFalse(welcome.exists)
    }

    @MainActor
    func testMusicBrainzWorksWithoutSignInAndRemainsSelectedOnRelaunch() {
        continueAfterFailure = false
        let app = launchSignedOut()
        let browse = app.buttons["browseWithoutSpotify"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        browse.tap()

        let release = app.descendants(matching: .any)["release-group-newb"].firstMatch
        XCTAssertTrue(release.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["spotifyWelcome"].exists)

        app.terminate()
        app.launch()
        XCTAssertTrue(release.waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["spotifyWelcome"].exists)
        XCTAssertTrue(release.label.contains("2026-11-28"))
        XCTAssertTrue(release.label.contains("2曲"))
        XCTAssertFalse(release.label.contains("初出"))
        XCTAssertFalse(release.label.contains("MusicBrainz"))

        let add = app.buttons["add-release-newb"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.tap()
        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        XCTAssertTrue(confirmation.staticTexts["「窓辺の音楽」を追加しました。"].exists)
        confirmation.buttons["閉じる"].tap()
        XCTAssertTrue(release.exists)

        app.tabBars.buttons["次に聴く"].tap()
        XCTAssertTrue(app.buttons["album-actions-newb"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testChooseSpotifyEditionFromMusicBrainzList() {
        continueAfterFailure = false
        let app = launchSignedOut(["-fixture-spotify-editions"])
        let browse = app.buttons["browseWithoutSpotify"]
        XCTAssertTrue(browse.waitForExistence(timeout: 10))
        browse.tap()
        let add = app.buttons["add-release-newb"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.tap()

        let edition = app.buttons["add-edition-newb"]
        XCTAssertTrue(edition.waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["add-edition-saveda"].exists)
        edition.tap()

        let confirmation = app.alerts.firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        XCTAssertTrue(confirmation.staticTexts["「窓辺の音楽」を追加しました。"].exists)
        confirmation.buttons["閉じる"].tap()
        XCTAssertTrue(add.exists)
    }

    @MainActor
    private func launchSignedOut(_ additionalArguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-signed-out", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"] + additionalArguments
        app.launch()
        return app
    }
}
