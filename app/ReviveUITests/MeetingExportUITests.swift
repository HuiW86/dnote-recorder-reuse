import Network
import XCTest

final class MeetingExportUITests: XCTestCase {
    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testCurrentContentExports() {
        for (pane, labels) in [("mindMap", ["导出思维导图图片（PNG）"]),
                               ("summary", textFormats), ("transcript", textFormats)] {
            for label in labels {
                let app = launch(pane: pane)
                export(label, in: app)
            }
        }
    }

    @MainActor
    func testCurrentRewriteExports() throws {
        let server = try RewriteFixture()
        defer { server.stop() }
        let port = try XCTUnwrap(server.readyPort())
        for label in textFormats {
            let app = launch(pane: "rewrite", additional: [
                "-revive.assistant.baseURL", "http://127.0.0.1:\(port)/v1",
                "-revive.assistant.model", "rewrite-fixture"
            ])
            let styles = app.buttons["改写成…"]
            XCTAssertTrue(styles.waitForExistence(timeout: 5))
            styles.coordinate(withNormalizedOffset: CGVector(dx: 0.16, dy: 0.5)).tap()
            let email = app.descendants(matching: .any).matching(identifier: "会后邮件").firstMatch
            XCTAssertTrue(email.waitForExistence(timeout: 4), app.debugDescription)
            email.tap()
            XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "验收邮件正文")).firstMatch
                .waitForExistence(timeout: 8), app.debugDescription)
            export(label, in: app, shareButton: "assistantOutput.share")
        }
    }

    private let textFormats = ["PDF 文档", "Word 文档（DOCX）", "阅读图片（PNG）"]

    @MainActor
    private func launch(pane: String, additional: [String] = []) -> XCUIApplication {
        let app = XCUIApplication(bundleIdentifier: "com.huiw86.revive")
        app.launchArguments = ["-demoLibrary", "YES", "-startTab", "recordings", "-openRecording", "first",
                               "-startPane", pane] + additional
        app.launch()
        return app
    }

    @MainActor
    private func export(_ format: String, in app: XCUIApplication, shareButton: String = "分享") {
        let share = app.buttons[shareButton].firstMatch
        XCTAssertTrue(share.waitForExistence(timeout: 8))
        share.tap()
        let button = app.buttons[format].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 3), app.debugDescription)
        button.tap()
        XCTAssertTrue(app.otherElements["ActivityListView"].firstMatch.waitForExistence(timeout: 6), app.debugDescription)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = format
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// Loopback-only reply lets the test exercise a finished rewrite through the real client.
private final class RewriteFixture {
    private let listener: NWListener
    private let ready = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "rewrite-fixture")

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { [ready] state in
            if case .ready = state { ready.signal() }
        }
        listener.newConnectionHandler = { [queue] connection in
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                let body = Data(#"{"choices":[{"message":{"content":"验收邮件正文：请于周四查收。"}}]}"#.utf8)
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(header.utf8) + body,
                                completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: queue)
    }

    func readyPort() -> UInt16? {
        guard ready.wait(timeout: .now() + 5) == .success else { return nil }
        return listener.port?.rawValue
    }

    func stop() { listener.cancel() }
}
