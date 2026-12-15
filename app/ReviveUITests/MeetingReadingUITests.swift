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
        for name in ["详细", "商务速览", "技术速览"] {
            if name != "详细" {
                for _ in 0..<8 {
                    if mode.exists && mode.isHittable { break }
                    app.swipeDown(velocity: .slow)
                }
                XCTAssertTrue(mode.isHittable, app.debugDescription)
                mode.tap()
                let choice = app.buttons[name].firstMatch
                XCTAssertTrue(choice.waitForExistence(timeout: 8), app.debugDescription)
                choice.tap()
            }
            for _ in 0..<10 {
                if verify.exists && verify.isHittable { break }
                app.swipeUp(velocity: .slow)
            }
            XCTAssertTrue(verify.isHittable, app.debugDescription)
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
