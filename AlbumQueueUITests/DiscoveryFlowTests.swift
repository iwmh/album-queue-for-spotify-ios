import XCTest

final class DiscoveryFlowTests: XCTestCase {
    @MainActor
    func testChooseDiscoverySourceAddAndAutomaticallyRemoveAlbumsThenChangeSources() {
        continueAfterFailure = false
        let app = launchDiscovery()
        let discovery = app.tabBars.buttons["発掘"]
        let choose = app.buttons["発掘用プレイリストを選ぶ"]

        let firstAlbum = app.buttons["discovery-add-saveda"]
        let secondAlbum = app.buttons["discovery-add-newb"]
        XCTAssertTrue(firstAlbum.waitForExistence(timeout: 8))
        XCTAssertTrue(secondAlbum.exists)
        app.buttons["アルバムのみ"].tap()
        XCTAssertTrue(secondAlbum.waitForNonExistence(timeout: 5))
        XCTAssertTrue(firstAlbum.exists)
        app.buttons["シングル・EPを含む"].tap()
        XCTAssertTrue(secondAlbum.waitForExistence(timeout: 5))
        XCTAssertEqual(app.buttons.matching(identifier: "discovery-add-saveda").count, 1)
        XCTAssertFalse(app.buttons["discovery-add"].exists)
        let metadata = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "きっかけの曲"))
        XCTAssertEqual(metadata.count, 0)
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                          "discovery-metadata-saveda", "3曲 · 11:00"))
            .firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                          "discovery-metadata-newb", "2曲 · 7:10"))
            .firstMatch.waitForExistence(timeout: 8))

        firstAlbum.tap()
        let result = app.staticTexts["discovery-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.label.contains("「夜明けのレコード」を追加しました。"))
        XCTAssertTrue(firstAlbum.waitForNonExistence(timeout: 8))
        XCTAssertTrue(secondAlbum.isEnabled)

        secondAlbum.tap()
        XCTAssertTrue(secondAlbum.waitForNonExistence(timeout: 8))
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["収録アルバムを取得できる曲がありません。"].exists)

        app.tabBars.buttons["次に聴く"].tap()
        XCTAssertTrue(app.buttons["album-actions-saveda"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["album-actions-newb"].exists)
        let lastTrack = app.buttons["track-actions-4"]
        XCTAssertTrue(lastTrack.exists)

        discovery.tap()
        XCTAssertTrue(app.buttons["discovery-menu"].waitForExistence(timeout: 8))
        XCTAssertFalse(secondAlbum.exists)
        XCTAssertFalse(choose.exists)
        app.buttons["discovery-menu"].tap()
        let change = app.buttons["発掘用プレイリストを変更"]
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        change.tap()
        let alternate = app.buttons["discovery-source-fixtureOtherDiscovery"]
        XCTAssertTrue(alternate.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["discovery-source-fixturePlaylist"].exists)
        alternate.tap()
        XCTAssertTrue(app.staticTexts["夜明けのレコード"].waitForExistence(timeout: 8))
        XCTAssertFalse(secondAlbum.exists)
    }

    @MainActor
    func testShowsUpdatedDiscoveryAndQueueWhileSpotifyMetadataLags() {
        continueAfterFailure = false
        let app = launchDiscovery(["-fixture-delayed-append-confirmation"])
        let firstAlbum = app.buttons["discovery-add-saveda"]
        let secondAlbum = app.buttons["discovery-add-newb"]
        XCTAssertTrue(firstAlbum.waitForExistence(timeout: 8))
        firstAlbum.tap()

        let progress = app.descendants(matching: .any)["discovery-progress"].firstMatch
        XCTAssertTrue(progress.waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["夜明けのレコード"].waitForNonExistence(timeout: 10))
        XCTAssertFalse(firstAlbum.exists)
        XCTAssertTrue(secondAlbum.exists)
        XCTAssertFalse(app.buttons["discovery-confirm"].exists)
        let result = app.staticTexts["discovery-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.label.contains("追加しました"))
        XCTAssertTrue(app.navigationBars["発掘"].exists)

        app.tabBars.buttons["次に聴く"].tap()
        XCTAssertTrue(app.buttons["album-actions-saveda"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["album-actions-newb"].exists)
        XCTAssertTrue(app.buttons["track-actions-2"].exists)
        XCTAssertFalse(app.buttons["track-actions-3"].exists)
    }

    @MainActor
    private func launchDiscovery(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["ALBUMQUEUE_FIXTURE_SESSION"] = UUID().uuidString
        app.launchArguments = ["-fixture", "-fixture-discovery-playlist", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"] + arguments
        app.launch()

        let discovery = app.tabBars.buttons["発掘"]
        XCTAssertTrue(discovery.waitForExistence(timeout: 10))
        discovery.tap()
        let choose = app.buttons["発掘用プレイリストを選ぶ"]
        XCTAssertTrue(choose.waitForExistence(timeout: 8))
        choose.tap()
        let source = app.descendants(matching: .any)["discovery-source-fixtureDiscovery"].firstMatch
        XCTAssertTrue(source.waitForExistence(timeout: 8))
        source.tap()
        return app
    }
}
