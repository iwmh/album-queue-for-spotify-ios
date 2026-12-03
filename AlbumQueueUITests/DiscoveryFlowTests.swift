import XCTest

final class DiscoveryFlowTests: XCTestCase {
    @MainActor
    func testChooseDiscoverySourceAddAndAutomaticallyRemoveAlbumsThenChangeSources() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fixture", "-fixture-discovery-playlist", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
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

        let firstAlbum = app.buttons["discovery-album-saveda"]
        let secondAlbum = app.buttons["discovery-album-newb"]
        XCTAssertTrue(firstAlbum.waitForExistence(timeout: 8))
        XCTAssertTrue(secondAlbum.exists)
        XCTAssertEqual(app.buttons.matching(identifier: "discovery-album-saveda").count, 1)
        XCTAssertTrue(firstAlbum.label.contains("トラック 1、トラック 3"))
        XCTAssertTrue(secondAlbum.label.contains("トラック 2"))

        let add = app.buttons["discovery-add"]
        XCTAssertFalse(add.isEnabled)
        firstAlbum.tap()
        secondAlbum.tap()
        XCTAssertTrue(add.label.contains("2作品"))
        secondAlbum.tap()
        add.tap()
        let result = app.staticTexts["discovery-result"]
        XCTAssertTrue(result.waitForExistence(timeout: 8))
        XCTAssertTrue(result.label.contains("追加 1作品"))
        XCTAssertTrue(firstAlbum.waitForNonExistence(timeout: 8))
        XCTAssertTrue(secondAlbum.isEnabled)

        secondAlbum.tap()
        add.tap()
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
        XCTAssertTrue(firstAlbum.waitForExistence(timeout: 8))
        XCTAssertFalse(secondAlbum.exists)
    }
}
