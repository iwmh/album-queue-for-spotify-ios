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
    }

    @MainActor
    private func launchSignedOut() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-signed-out", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()
        return app
    }
}
