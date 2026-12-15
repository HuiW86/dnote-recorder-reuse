import XCTest

final class MeetingReadingUITests: XCTestCase {
    @MainActor
    func testReading() { checkReading(large: false) }

    @MainActor
    func testLargeReading() { checkReading(large: true) }

    @MainActor
    private func checkReading(large: Bool) {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "com.huiw86.revive")
        app.launchArguments = ["-demoLibrary", "YES", "-startTab", "recordings", "-openRecording", "first",
                               "-startPane", "summary"]
        if large {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"]
        }
        app.launch()
        XCTAssertTrue(app.buttons["分享"].firstMatch.waitForExistence(timeout: 25))
        let mode = app.buttons["summary.mode"].firstMatch
        let verify = app.buttons["summary.verify"].firstMatch
        // The floating player can cover a button that XCTest still calls hittable.
        // Use short drags inside the list, away from the player and the navigation bar.
        func reveal(_ button: XCUIElement, below: Bool) {
            let height = app.frame.height
            for _ in 0..<15 {
                var upward = below
                if button.exists {
                    let y = button.frame.midY / height
                    if (0.18...0.60).contains(y), button.isHittable { return }
                    upward = y > 0.39
                }
                let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: upward ? 0.58 : 0.27))
                let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: upward ? 0.27 : 0.58))
                start.press(forDuration: 0.08, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
            }
            XCTFail(app.debugDescription)
        }
        for name in ["详细", "商务速览", "技术速览"] {
            if name != "详细" {
                reveal(mode, below: false)
                mode.tap()
                let choice = app.buttons[name].firstMatch
                XCTAssertTrue(choice.waitForExistence(timeout: 8), app.debugDescription)
                choice.tap()
            }
            reveal(verify, below: true)
            let offset = verify.frame.midY
            verify.tap()
            let back = app.buttons["返回纪要"].firstMatch
            XCTAssertTrue(back.waitForExistence(timeout: 12), app.debugDescription)
            XCTAssertTrue(app.staticTexts["匹配原句"].firstMatch.exists, app.debugDescription)
            XCTAssertTrue(app.staticTexts["那周四发外部测试。"].firstMatch.exists)
            let attachment = XCTAttachment(screenshot: app.screenshot())
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
            back.tap()
            XCTAssertTrue(verify.waitForExistence(timeout: 8))
            XCTAssertEqual(verify.frame.midY, offset, accuracy: 3)
        }
    }
}
