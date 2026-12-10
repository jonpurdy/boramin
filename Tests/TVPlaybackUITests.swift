import XCTest

final class TVNavigationUITests: XCTestCase {
    @MainActor
    func testRetiredTabBarOpensSidebarHome() {
        let app = XCUIApplication()
        app.launchArguments = ["-tvNavigationStyle", "Tab Bar", "-tvHomeScreenStyle", "New", "-syncViaICloud", "NO", "-oledMode", "NO"]
        app.launch()
        defer { app.terminate() }

        XCTAssertTrue(app.staticTexts["Currently Watching"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["home.watching"].exists)
    }

    @MainActor
    func testNoBarReturnsFocusToOriginatingHomeTile() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-tvNavigationStyle", "No Bar", "-tvHomeScreenStyle", "New", "-syncViaICloud", "NO", "-oledMode", "NO"]
        app.launch()
        defer { app.terminate() }

        let remote = XCUIRemote.shared
        let favorites = app.buttons["home.favorites"]
        let watching = app.buttons["home.watching"]
        waitForFocus(favorites)
        remote.press(.right)
        waitForFocus(watching)
        remote.press(.select)
        XCTAssertTrue(app.buttons["Recently Viewed"].waitForExistence(timeout: 5))
        XCTAssertFalse(watching.exists)
        remote.press(.menu)
        waitForFocus(watching)
    }

    @MainActor
    private func waitForFocus(_ tile: XCUIElement) {
        XCTAssertTrue(tile.waitForExistence(timeout: 5))
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"), object: tile)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed)
    }
}

final class TVPlaybackUITests: XCTestCase {
    @MainActor
    func testDirectionalTapAndHold() throws {
        continueAfterFailure = false
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RemoteScan", withExtension: "avi"))
        let app = XCUIApplication()
        app.launchArguments = ["--tv-ui-test-playback", "-syncViaICloud", "NO", "-oledMode", "NO", "-showDebugInfo", "YES"]
        app.launchEnvironment["BORAMIN_TV_UI_FIXTURE"] = try Data(contentsOf: fixture).base64EncodedString()
        app.launch()
        defer { app.terminate() }

        let remote = XCUIRemote.shared
        let timeline = app.descendants(matching: .any)["playback.timeline"]
        let scanRate = app.descendants(matching: .any)["playback.scanRate"]
        let thumbnail = app.descendants(matching: .any)["playback.thumbnail"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 30))
        waitForTime(timeline, atLeast: 1)

        let beforeSkip = try XCTUnwrap(seconds(timeline))
        remote.press(.right)
        waitForTime(timeline, atLeast: beforeSkip + 9)
        XCTAssertFalse(scanRate.exists)
        XCTAssertFalse(thumbnail.exists)

        remote.press(.right, forDuration: 1)
        waitForRate("2×", in: scanRate)
        XCTAssertTrue(thumbnail.waitForExistence(timeout: 5))
        waitForRate("2×", in: scanRate)

        for speed in [4, 8, 16, 32, 64, 2] {
            remote.press(.right)
            waitForRate("\(speed)×", in: scanRate)
        }
        for speed in [2, 4, 8, 16, 32, 64] {
            remote.press(.left)
            waitForRate("\(speed)×", in: scanRate)
        }
        XCTAssertEqual(scanRate.label, "Rewind speed")
        remote.press(.playPause)
        XCTAssertTrue(scanRate.waitForNonExistence(timeout: 5))
        XCTAssertFalse(thumbnail.exists)
    }

    @MainActor
    func testSubtitleMenuSuspendsTransportAutoHide() throws {
        continueAfterFailure = false
        let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "RemoteScan", withExtension: "avi"))
        let app = XCUIApplication()
        app.launchArguments = ["--tv-ui-test-playback", "-syncViaICloud", "NO", "-oledMode", "NO"]
        app.launchEnvironment["BORAMIN_TV_UI_FIXTURE"] = try Data(contentsOf: fixture).base64EncodedString()
        app.launch()
        defer { app.terminate() }

        let timeline = app.descendants(matching: .any)["playback.timeline"]
        XCTAssertTrue(timeline.waitForExistence(timeout: 30))
        waitForTime(timeline, atLeast: 1)
        let remote = XCUIRemote.shared
        remote.press(.up)
        let subtitles = app.buttons["Subtitles"]
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate(format: "hasFocus == true"), object: subtitles)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 3), .completed, app.debugDescription)
        remote.press(.select)

        let off = app.descendants(matching: .any)["Off"].firstMatch
        XCTAssertTrue(off.waitForExistence(timeout: 3), app.debugDescription)
        XCTAssertFalse(off.waitForNonExistence(timeout: 6))
        remote.press(.menu)
        XCTAssertTrue(off.waitForNonExistence(timeout: 3))
        XCTAssertTrue(timeline.exists)
        XCTAssertTrue(timeline.waitForNonExistence(timeout: 8))
    }

    @MainActor
    private func seconds(_ timeline: XCUIElement) -> Int? {
        guard let time = timeline.value as? String else { return nil }
        let fields = time.split(separator: ":").compactMap { Int($0) }
        guard fields.count == 3 else { return nil }
        return fields[0] * 3600 + fields[1] * 60 + fields[2]
    }

    @MainActor
    private func waitForTime(_ timeline: XCUIElement, atLeast target: Int) {
        let predicate = NSPredicate { _, _ in (self.seconds(timeline) ?? -1) >= target }
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, "Expected playhead at or after \(target)s")
    }

    @MainActor
    private func waitForRate(_ rate: String, in element: XCUIElement) {
        let predicate = NSPredicate(format: "exists == true AND value == %@", rate)
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: 5), .completed, "Expected scan rate \(rate), found \(element.exists ? element.debugDescription : "no rate indicator")")
    }
}
