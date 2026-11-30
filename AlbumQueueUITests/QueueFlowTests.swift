import XCTest

final class QueueFlowTests: XCTestCase {
    @MainActor
    func testAddFromLibraryAndNewReleasesThenFinish() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-fixture", "-AppleLanguages", "(ja)", "-AppleLocale", "ja_JP"]
        app.launch()

        let library = app.tabBars.buttons["ライブラリ"]
        XCTAssertTrue(library.waitForExistence(timeout: 10))
        library.tap()
        add("saveda", in: app)

        app.tabBars.buttons["新譜"].tap()
        add("newb", in: app)

        app.tabBars.buttons["次に聴く"].tap()
        let a = app.buttons["finish-saveda"]
        let b = app.buttons["finish-newb"]
        XCTAssertTrue(a.waitForExistence(timeout: 8))
        XCTAssertTrue(b.exists)
        a.tap()
        let confirm = app.buttons["次に聴くから外す"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.tap()
        XCTAssertTrue(a.waitForNonExistence(timeout: 8))
        XCTAssertTrue(b.exists)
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
