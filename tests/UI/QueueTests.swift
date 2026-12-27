import AppKit
import CryptoKit
import XCTest

@MainActor final class QueueTests: XCTestCase {
    func testReviewAndRowAction() async throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloads = root.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let payload = Data(repeating: 42, count: 16384)
        let name = "Shoal-fixture.iso"
        try payload.write(to: downloads.appendingPathComponent(name))
        let source = try torrent(name, data: payload, in: root)

        let app = XCUIApplication()
        app.launchEnvironment["SHOAL_TEST_ROOT"] = root.path
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-playbackPlayer", "shoal"]
        app.launch()
        defer { app.terminate(); try? FileManager.default.removeItem(at: root) }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 12))
        XCTAssertTrue(app.staticTexts["No transfers yet"].exists)
        XCTAssertFalse(app.staticTexts["Library"].exists)
        app.activate()
        let bundle = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Shoal.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        _ = try await NSWorkspace.shared.open([source], withApplicationAt: bundle, configuration: .init())
        let choice = app.checkBoxes.firstMatch
        XCTAssertTrue(choice.waitForExistence(timeout: 10))
        let download = app.buttons["Download"]
        choice.click()
        XCTAssertFalse(download.isEnabled)
        choice.click()
        XCTAssertTrue(download.isEnabled)
        download.click()
        let primary = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'primary-'")).firstMatch
        XCTAssertTrue(primary.waitForExistence(timeout: 15))
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS 'Show in Finder' OR title CONTAINS 'Show in Finder'"), object: primary)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 15), .completed)
        XCTAssertFalse(app.staticTexts["Contents checked"].exists)
        app.staticTexts[name].firstMatch.click()
        app.buttons["transfer-details"].click()
        XCTAssertTrue(app.staticTexts["Contents checked"].waitForExistence(timeout: 8))
        app.buttons["transfer-details"].click()
        let window = app.windows["main"]
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1))
            .withOffset(CGVector(dx: -2, dy: -2))
        let narrow = corner.withOffset(CGVector(dx: 830 - window.frame.width, dy: 0))
        corner.click(forDuration: 0.25, thenDragTo: narrow)
        XCTAssertLessThan(window.frame.width, 920)
        XCTAssertTrue(primary.isHittable)
        app.buttons["Add Torrent"].firstMatch.click()
        XCTAssertTrue(app.buttons["Choose .torrent File…"].waitForExistence(timeout: 5))
        app.buttons["Cancel"].click()
        XCTAssertTrue(primary.exists)
    }
    func testPlayablePrefixAndReviewActions() async throws {
        continueAfterFailure = false
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let downloads = root.appendingPathComponent("downloads")
        try FileManager.default.createDirectory(at: downloads, withIntermediateDirectories: true)
        let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "intro", withExtension: "mp4"))
        var movie = try Data(contentsOf: clip)
        // A valid MP4 free-space atom puts the last piece beyond the verified buffer.
        let padding = 9 * 1024 * 1024
        withUnsafeBytes(of: UInt32(padding + 8).bigEndian) { movie.append(contentsOf: $0) }
        movie.append(contentsOf: "free".utf8)
        movie.append(Data(repeating: 0, count: padding))
        let source = try torrent("sample.mp4", data: movie, in: root)
        movie[movie.count - 1] = 1
        try movie.write(to: downloads.appendingPathComponent("sample.mp4"))
        let app = XCUIApplication()
        app.launchEnvironment["SHOAL_TEST_ROOT"] = root.path
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-playbackPlayer", "shoal"]
        app.launch()
        defer { app.terminate(); try? FileManager.default.removeItem(at: root) }
        let bundle = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Shoal.app")
        XCTAssertTrue(FileManager.default.fileExists(atPath: bundle.path))
        func add(_ source: URL) async throws {
            _ = try await NSWorkspace.shared.open([source], withApplicationAt: bundle, configuration: .init())
            let button = app.buttons["Download"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true AND exists == true"), object: button)
            let result = await fulfillmentResult(ready)
            XCTAssertEqual(result, .completed)
            button.click()
        }

        try await add(source)
        let watch = app.buttons["Watch, sample.mp4"]
        XCTAssertTrue(watch.waitForExistence(timeout: 20))
        watch.click()
        let player = app.windows["sample.mp4"]
        XCTAssertTrue(player.waitForExistence(timeout: 8))
        player.buttons[XCUIIdentifierCloseWindow].click()
        let stalled = try torrent("episode-02.mp4", data: Data(repeating: 88, count: 16384), in: root)
        try await add(stalled)
        let refresh = app.buttons["Refresh Peers, episode-02.mp4"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 15))
        refresh.click()
        XCTAssertFalse(refresh.isEnabled)
        app.staticTexts["episode-02.mp4"].firstMatch.click()
        app.typeKey("i", modifierFlags: .command)
        let next = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Download Next'")).firstMatch
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        next.click()
        let cancel = app.buttons["Cancel priority"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        cancel.click()
        XCTAssertTrue(next.waitForExistence(timeout: 8))
        let blocked = try torrent("movie.mp4.exe", data: Data(repeating: 12, count: 16384), in: root)
        try await add(blocked)
        let review = app.buttons["Review, movie.mp4.exe"]
        XCTAssertTrue(review.waitForExistence(timeout: 12))
        review.click()
        XCTAssertTrue(app.buttons["Download Anyway…"].waitForExistence(timeout: 5))
        XCTAssertFalse(FileManager.default.fileExists(atPath: downloads.appendingPathComponent("movie.mp4.exe").path))
    }

    func testTransmissionImportAndPlaybackSelection() throws {
        continueAfterFailure = false
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let library = root.appendingPathComponent("Transmission")
        let source = library.appendingPathComponent("Torrents/Series.torrent")
        let media = root.appendingPathComponent("Original media")
        for folder in [source.deletingLastPathComponent(), library.appendingPathComponent("Resume"),
                       media.appendingPathComponent("Series")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let clip = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "intro", withExtension: "mp4"))
        let video = try Data(contentsOf: clip)
        let subtitles = Data("1\n00:00:00,000 --> 00:00:08,000\nShoal subtitle\n".utf8)
        let files = [("01.mp4", video), ("02.mp4", video), ("02.en.srt", subtitles)]
        var contents = Data(), manifest = ""
        for (name, data) in files {
            try data.write(to: media.appendingPathComponent("Series/" + name))
            contents.append(data)
            manifest += "d6:lengthi\(data.count)e4:pathl\(name.utf8.count):\(name)ee"
        }
        var pieces = Data()
        for offset in stride(from: 0, to: contents.count, by: 16384) {
            pieces.append(contentsOf: Insecure.SHA1.hash(data: contents[offset..<min(offset + 16384, contents.count)]))
        }
        var info = Data("d5:filesl\(manifest)e4:name6:Series12:piece lengthi16384e6:pieces\(pieces.count):".utf8)
        info.append(pieces)
        info.append(Data("e".utf8))
        try (Data("d4:info".utf8) + info + Data("e".utf8)).write(to: source)
        let hash = Insecure.SHA1.hash(data: info).map { String(format: "%02x", $0) }.joined()
        try Data("d11:destination\(media.path.utf8.count):\(media.path)e".utf8)
            .write(to: library.appendingPathComponent("Resume/" + hash + ".resume"))

        let app = XCUIApplication()
        app.launchEnvironment["SHOAL_TEST_ROOT"] = root.path
        app.launchArguments += ["-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-playbackPlayer", "shoal"]
        app.launch()
        defer { app.terminate(); try? fm.removeItem(at: root) }
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 12))
        app.activate()
        app.typeKey("i", modifierFlags: [.command, .shift])
        let start = app.buttons["Import Selected"]
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: start)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
        start.click()
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.click()
        let watch = app.buttons["Watch, Series"]
        XCTAssertTrue(watch.waitForExistence(timeout: 15))
        app.staticTexts["Series"].firstMatch.click()
        if !app.popUpButtons["Video"].exists { app.typeKey("i", modifierFlags: .command) }
        let picker = app.popUpButtons["Video"]
        XCTAssertTrue(picker.waitForExistence(timeout: 8))
        picker.click()
        app.menuItems["02.mp4"].click()
        watch.click()
        let episode = app.windows["02.mp4"]
        XCTAssertTrue(episode.waitForExistence(timeout: 8))
        XCTAssertTrue(episode.descendants(matching: .any)["Subtitles"].exists)
        XCTAssertEqual(try Data(contentsOf: media.appendingPathComponent("Series/02.en.srt")), subtitles)
    }

    private func fulfillmentResult(_ expectation: XCTestExpectation) async -> XCTWaiter.Result {
        await XCTWaiter.fulfillment(of: [expectation], timeout: 10)
    }

    private func torrent(_ name: String, data: Data, in root: URL) throws -> URL {
        let pieceLength = 16384
        var hashes = Data()
        for offset in stride(from: 0, to: data.count, by: pieceLength) {
            hashes.append(contentsOf: Insecure.SHA1.hash(data: data[offset ..< min(offset + pieceLength, data.count)]))
        }
        var encoded = Data("d4:infod6:lengthi\(data.count)e4:name\(name.utf8.count):\(name)12:piece lengthi\(pieceLength)e6:pieces\(hashes.count):".utf8)
        encoded.append(hashes)
        encoded.append(contentsOf: "ee".utf8)
        let url = root.appendingPathComponent(name + ".torrent")
        try encoded.write(to: url)
        return url
    }

}
