import XCTest

final class QueueFlowTests: XCTestCase {
    @MainActor
    func testAddPlayAndFinishFromTheQueue() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fixture", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        XCTAssertTrue(app.tabBars.buttons["新譜"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.tabBars.buttons["ライブラリ"].exists)
        add("saveda", in: app)
        app.navigationBars["アルバム"].buttons.firstMatch.tap()
        add("newb", in: app)

        app.tabBars.buttons["次に聴く"].tap()
        let a = app.buttons["album-actions-saveda"]
        let b = app.buttons["album-actions-newb"]
        XCTAssertTrue(a.waitForExistence(timeout: 8))
        XCTAssertTrue(b.exists)
        XCTAssertTrue(app.buttons["track-actions-0"].exists)
        let throughFirstTrack = app.buttons["track-actions-3"]
        XCTAssertTrue(throughFirstTrack.exists)
        XCTAssertFalse(app.buttons["tracks-saveda"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["Spotifyでプレイリストを開く"].firstMatch.exists)

        app.buttons["play-newb"].tap()
        XCTAssertTrue(app.staticTexts["トラック 1"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["トラック 2"].exists)
        let active = app.staticTexts["nowPlayingTrack"]
        XCTAssertTrue(active.waitForExistence(timeout: 8))
        XCTAssertEqual(active.label, "再生中")
        XCTAssertFalse(app.navigationBars["曲一覧"].exists)

        XCTAssertTrue(throughFirstTrack.waitForExistence(timeout: 8))
        throughFirstTrack.tap()
        let removeThroughTrack = app.buttons["この曲まで外す"]
        XCTAssertTrue(removeThroughTrack.waitForExistence(timeout: 5))
        removeThroughTrack.tap()
        let confirmFour = app.buttons["4曲を外す"]
        XCTAssertTrue(confirmFour.waitForExistence(timeout: 5))
        confirmFour.tap()
        XCTAssertTrue(a.waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["トラック 1"].waitForNonExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["トラック 2"].exists)

        app.buttons["play-newb"].tap()
        XCTAssertTrue(active.waitForExistence(timeout: 8))
        let playingRow = app.cells.containing(.staticText, identifier: "nowPlayingTrack").firstMatch
        XCTAssertTrue(playingRow.staticTexts["トラック 2"].exists)

        b.tap()
        let removeThroughAlbum = app.buttons["このアルバムまで外す"]
        XCTAssertTrue(removeThroughAlbum.waitForExistence(timeout: 5))
        removeThroughAlbum.tap()
        let confirmOne = app.buttons["1曲を外す"]
        XCTAssertTrue(confirmOne.waitForExistence(timeout: 5))
        confirmOne.tap()
        XCTAssertTrue(app.staticTexts["emptyQueue"].waitForExistence(timeout: 8))
    }

    @MainActor
    func testPublicPlaylistCanBeSelectedAndUsed() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fixture", "-fixture-public-playlist", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let queueTab = app.tabBars.buttons["次に聴く"]
        XCTAssertTrue(queueTab.waitForExistence(timeout: 10))
        queueTab.tap()
        let reconnect = app.buttons["既存のプレイリストに再接続"]
        XCTAssertTrue(reconnect.waitForExistence(timeout: 8))
        reconnect.tap()
        let playlist = app.buttons["公開プレイリスト"]
        XCTAssertTrue(playlist.waitForExistence(timeout: 8))
        XCTAssertFalse(app.descendants(matching: .any)["Spotifyで公開設定を確認"].firstMatch.exists)
        playlist.tap()
        let connect = app.buttons["接続"]
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        let menu = app.buttons["queueMenu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 8))
        XCTAssertFalse(app.buttons["接続先のプレイリストを変更"].exists)
        menu.tap()
        let change = app.buttons["接続先のプレイリストを変更"]
        XCTAssertTrue(change.waitForExistence(timeout: 5))
        change.tap()
        XCTAssertTrue(playlist.waitForExistence(timeout: 8))
        app.buttons["閉じる"].tap()

        let partialAlbum = app.buttons["play-newb"]
        XCTAssertTrue(partialAlbum.waitForExistence(timeout: 8))
        partialAlbum.tap()
        XCTAssertTrue(app.staticTexts["nowPlayingTrack"].waitForExistence(timeout: 8))
        let playingRow = app.cells.containing(.staticText, identifier: "nowPlayingTrack").firstMatch
        XCTAssertTrue(playingRow.staticTexts["トラック 2"].exists)
        XCTAssertFalse(app.staticTexts["トラック 1"].exists)

        app.tabBars.buttons["新譜"].tap()
        add("saveda", in: app)
        queueTab.tap()
        XCTAssertTrue(app.buttons["album-actions-saveda"].waitForExistence(timeout: 8))
    }

    @MainActor
    private func add(_ album: String, in app: XCUIApplication) {
        let row = app.descendants(matching: .any)["album-\(album)"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8))
        row.tap()
        let add = app.buttons["addAlbum"]
        XCTAssertTrue(add.waitForExistence(timeout: 8))
        add.tap()
        let alert = app.alerts["AlbumQueue"]
        XCTAssertTrue(alert.waitForExistence(timeout: 8))
        XCTAssertTrue(alert.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "を追加しました")).firstMatch.exists)
        alert.buttons["閉じる"].tap()
    }
}
