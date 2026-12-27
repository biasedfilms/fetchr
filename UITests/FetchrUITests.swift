import XCTest

@MainActor
final class FetchrUITests: XCTestCase {
    private var root: URL!
    private let fm = FileManager.default

    private func prepareRoot() throws {
        continueAfterFailure = false
        root = URL.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("fetchr-ui-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func testKeyboardAndInvalidInput() throws {
        try prepareRoot()
        defer { try? fm.removeItem(at: root) }
        let app = launch()
        defer { app.terminate() }
        let field = app.textFields["media-link"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["No downloads yet"].exists)
        app.typeKey("l", modifierFlags: .command)
        app.typeText("file:///tmp/nope")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Enter a complete HTTP or HTTPS link."].waitForExistence(timeout: 4))
        XCTAssertEqual(field.value as? String, "file:///tmp/nope")
        app.buttons["history-tab"].click()
        XCTAssertTrue(app.staticTexts["No download history"].exists)
        attach(app.windows.firstMatch, "Empty History")
    }

    func testLoopbackDownloadPersistsAcrossLaunch() throws {
        try prepareRoot()
        defer { try? fm.removeItem(at: root) }
        let fixture = try makeFixture()
        defer {
            if fixture.server.isRunning {
                fixture.server.terminate()
                fixture.server.waitUntilExit()
            }
        }
        let app = launch()
        defer { app.terminate() }
        let field = app.textFields["media-link"]
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        app.typeKey(",", modifierFlags: .command)
        let toolsTab = app.toolbars.buttons["Tools"].firstMatch
        XCTAssertTrue(toolsTab.waitForExistence(timeout: 8))
        toolsTab.click()
        let recheck = app.buttons["recheck-tools"]
        XCTAssertTrue(recheck.waitForExistence(timeout: 5))
        let ready = NSPredicate(format: "enabled == true")
        let verified = XCTNSPredicateExpectation(predicate: ready, object: recheck)
        XCTAssertEqual(XCTWaiter.wait(for: [verified], timeout: 20), .completed)
        attach(app.windows.firstMatch, "Runtime versions")
        app.typeKey("w", modifierFlags: .command)
        field.click()
        app.typeText("http://127.0.0.1:\(fixture.port)/original.mp4")
        app.typeKey(.return, modifierFlags: [])
        let confirm = app.buttons["confirm-download"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 25))
        XCTAssertTrue(app.descendants(matching: .any)["inspected-title"].firstMatch.exists)
        attach(app.windows.firstMatch, "Inspected synthetic MP4")
        confirm.click()
        app.buttons["history-tab"].click()
        let record = app.descendants(matching: .any)["history-record"].firstMatch
        XCTAssertTrue(record.waitForExistence(timeout: 20))
        attach(app.windows.firstMatch, "Saved history")
        let playlist = try fm.contentsOfDirectory(at: root.appendingPathComponent("Downloads"), includingPropertiesForKeys: nil)
        let file = try XCTUnwrap(playlist.first { $0.pathExtension == "mp4" })
        XCTAssertEqual(try Data(contentsOf: file), try Data(contentsOf: fixture.media))

        app.terminate()
        let reopened = launch()
        defer { reopened.terminate() }
        let tab = reopened.buttons["history-tab"]
        XCTAssertTrue(tab.waitForExistence(timeout: 8))
        tab.click()
        XCTAssertTrue(reopened.descendants(matching: .any)["history-record"].firstMatch.waitForExistence(timeout: 8))
        reopened.textFields["history-search"].click()
        reopened.typeText("does not exist")
        XCTAssertTrue(reopened.staticTexts["No matching downloads"].exists)
        reopened.buttons["Clear search"].click()
        reopened.buttons["Clear History"].click()
        let clearButton = reopened.sheets.buttons["Clear History"].firstMatch
        XCTAssertTrue(clearButton.waitForExistence(timeout: 5))
        clearButton.click()
        XCTAssertTrue(reopened.staticTexts["No download history"].waitForExistence(timeout: 5))
        XCTAssertTrue(fm.fileExists(atPath: file.path))
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["FETCHR_TEST_ROOT"] = root.path
        app.launchEnvironment["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        app.launch()
        return app
    }

    private func attach(_ element: XCUIElement, _ name: String) {
        let attachment = XCTAttachment(screenshot: element.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func makeFixture() throws -> (server: Process, port: Int, media: URL) {
        let working = root.appendingPathComponent("Fixture")
        try fm.createDirectory(at: working, withIntermediateDirectories: false)
        let media = working.appendingPathComponent("original.mp4")
        let paths = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"]
        let ffmpeg = try XCTUnwrap(paths.first(where: fm.isExecutableFile(atPath:)))
        let converter = Process()
        converter.executableURL = URL(fileURLWithPath: ffmpeg)
        converter.arguments = [
            "-v", "error", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=24",
            "-f", "lavfi", "-i", "sine=frequency=520", "-t", "6",
            "-c:v", "libx264", "-c:a", "aac", "-movflags", "+faststart", media.path
        ]
        try converter.run()
        converter.waitUntilExit()
        XCTAssertEqual(converter.terminationStatus, 0)

        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let script = project.appendingPathComponent("Tests/FetchrCoreTests/Fixtures/loopback.py")
        let portFile = working.appendingPathComponent("port")
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = [script.path, working.path, portFile.path]
        try server.run()
        for _ in 0..<100 {
            if let value = try? String(contentsOf: portFile, encoding: .utf8), let port = Int(value) {
                return (server, port, media)
            }
            Thread.sleep(forTimeInterval: 0.025)
        }
        if server.isRunning { server.terminate(); server.waitUntilExit() }
        throw CocoaError(.fileReadUnknown)
    }
}
