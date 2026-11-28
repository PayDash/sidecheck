import XCTest
@testable import Sidecheck

/// ClipboardStore: multi-kind capture, bump-to-top dedupe, pause, capacity,
/// and the tolerant decode that migrates pre-v0.16 history.
@MainActor
final class ClipboardStoreTests: XCTestCase {
    private var storeDirectory: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        storeDirectory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("clip-tests-\(UUID().uuidString)", isDirectory: true)
        suiteName = "clip-tests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: storeDirectory)
        if let suiteName { defaults.removePersistentDomain(forName: suiteName) }
        super.tearDown()
    }

    private func makeStore() -> ClipboardStore {
        ClipboardStore(storeDirectory: storeDirectory, defaults: defaults)
    }

    private func makePNG(width: Int = 4, height: Int = 4) -> Data {
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        rep.setColor(NSColor.red, atX: 0, y: 0)
        return rep.representation(using: .png, properties: [:])!
    }

    func testTextCaptureAndDedupeBump() {
        let clipboard = makeStore()
        XCTAssertTrue(clipboard.capture(text: "alpha", imagePNGData: nil, filePaths: nil))
        XCTAssertTrue(clipboard.capture(text: "beta", imagePNGData: nil, filePaths: nil))
        XCTAssertEqual(clipboard.items.map(\.text), ["beta", "alpha"])

        // Re-copying the older item bumps it instead of duplicating it.
        XCTAssertTrue(clipboard.capture(text: "alpha", imagePNGData: nil, filePaths: nil))
        XCTAssertEqual(clipboard.items.map(\.text), ["alpha", "beta"])
        XCTAssertEqual(clipboard.items.count, 2)
    }

    func testCapturePriorityFilesOverImageOverText() {
        let clipboard = makeStore()
        // One pasteboard write can carry several representations — the
        // decision follows user intent: files > image > text.
        clipboard.capture(text: "label", imagePNGData: makePNG(), filePaths: ["/tmp/a.txt"])
        XCTAssertEqual(clipboard.items.count, 1)
        XCTAssertEqual(clipboard.items[0].kind, .files)

        clipboard.capture(text: "label", imagePNGData: makePNG(), filePaths: nil)
        XCTAssertEqual(clipboard.items.count, 2)
        XCTAssertEqual(clipboard.items[0].kind, .image)
    }

    func testImageCaptureWritesFilesAndDedupesByFingerprint() {
        let clipboard = makeStore()
        let png = makePNG()
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: png, filePaths: nil))
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: png, filePaths: nil))
        XCTAssertEqual(clipboard.items.count, 1)

        let item = clipboard.items[0]
        XCTAssertEqual(item.kind, .image)
        XCTAssertNotNil(item.fingerprint)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: storeDirectory.appendingPathComponent("images/\(item.imageDataFile ?? "?")").path))
        XCTAssertNotNil(item.thumbnailFile, "capture writes a <=256px thumbnail")
        XCTAssertEqual(item.displayTitle, "Image")
    }

    func testFilesCaptureAndDisplayTitle() {
        let clipboard = makeStore()
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: nil,
                                        filePaths: ["/tmp/Report.pdf", "/tmp/notes.md"]))
        XCTAssertEqual(clipboard.items[0].kind, .files)
        XCTAssertEqual(clipboard.items[0].displayTitle, "Report.pdf +1")

        // Same path set dedupes.
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: nil,
                                        filePaths: ["/tmp/Report.pdf", "/tmp/notes.md"]))
        XCTAssertEqual(clipboard.items.count, 1)

        // Different set is a new item.
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: nil, filePaths: ["/tmp/Report.pdf"]))
        XCTAssertEqual(clipboard.items.count, 2)
        XCTAssertEqual(clipboard.items[0].displayTitle, "Report.pdf")
    }

    func testClearEmptiesHistory() {
        let clipboard = makeStore()
        clipboard.capture(text: "one", imagePNGData: nil, filePaths: nil)
        clipboard.capture(text: "two", imagePNGData: nil, filePaths: nil)

        clipboard.clear()
        XCTAssertTrue(clipboard.items.isEmpty)
    }

    func testCapacityTrimsOldest() {
        let clipboard = makeStore()
        clipboard.historySize = 3
        for index in 0..<5 {
            clipboard.capture(text: "item\(index)", imagePNGData: nil, filePaths: nil)
        }
        XCTAssertEqual(clipboard.items.map(\.text), ["item4", "item3", "item2"])
    }

    func testHistorySizeChangeTrims() {
        let clipboard = makeStore()
        for index in 0..<6 {
            clipboard.capture(text: "item\(index)", imagePNGData: nil, filePaths: nil)
        }
        clipboard.historySize = 2
        XCTAssertEqual(clipboard.items.count, 2)
        XCTAssertEqual(clipboard.items.map(\.text), ["item5", "item4"])
    }

    func testPauseAbsorbsCaptures() {
        let clipboard = makeStore()
        clipboard.capture(text: "before", imagePNGData: nil, filePaths: nil)
        clipboard.isPaused = true
        XCTAssertFalse(clipboard.capture(text: "private", imagePNGData: nil, filePaths: nil))
        XCTAssertEqual(clipboard.items.map(\.text), ["before"])

        clipboard.isPaused = false
        XCTAssertTrue(clipboard.capture(text: "after", imagePNGData: nil, filePaths: nil))
        XCTAssertEqual(clipboard.items.map(\.text), ["after", "before"])
    }

    func testRecopyBumpsToTop() {
        let clipboard = makeStore()
        clipboard.capture(text: "first", imagePNGData: nil, filePaths: nil)
        clipboard.capture(text: "second", imagePNGData: nil, filePaths: nil)
        let older = clipboard.items.last!
        clipboard.recopy(older)
        XCTAssertEqual(clipboard.items.first?.text, "first")
        XCTAssertEqual(clipboard.flashID, older.id)
    }

    func testLegacyJSONDecodesAsTextItems() {
        // Pre-v0.16 history encoded text-only items without kind; a
        // mid-v0.16 build wrote a `pinned` key that later builds ignore.
        let legacy = """
        [{"id":1,"text":"hello","date":7.0,"pinned":true},{"id":2,"text":"https://example.com","date":8.0}]
        """
        let decoded = try! JSONDecoder().decode([ClipboardStore.Item].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertEqual(decoded[0].kind, .text)
        XCTAssertNil(decoded[0].imageDataFile)
        XCTAssertEqual(decoded[1].displayTitle, "https://example.com")
    }

    func testRoundTripEncodeDecodeAllKinds() {
        let clipboard = makeStore()
        clipboard.capture(text: "hello", imagePNGData: nil, filePaths: nil)
        clipboard.capture(text: nil, imagePNGData: makePNG(), filePaths: nil)
        clipboard.capture(text: nil, imagePNGData: nil, filePaths: ["/tmp/x.txt"])

        let data = try! JSONEncoder().encode(clipboard.items)
        let decoded = try! JSONDecoder().decode([ClipboardStore.Item].self, from: data)
        XCTAssertEqual(decoded, clipboard.items)
        XCTAssertEqual(decoded.map(\.kind), [.files, .image, .text])
    }

    func testPersistenceRoundTripsAcrossStoreInstances() {
        let first = makeStore()
        first.capture(text: "persisted", imagePNGData: nil, filePaths: nil)
        first.capture(text: nil, imagePNGData: makePNG(), filePaths: nil)

        let second = makeStore() // same directory + defaults: loads from file
        XCTAssertEqual(second.items.map(\.kind), first.items.map(\.kind))
        XCTAssertEqual(second.items.first?.kind, .image)
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.historyFileURL.path))
    }

    func testRemoveDeletesImageFiles() {
        let clipboard = makeStore()
        clipboard.capture(text: nil, imagePNGData: makePNG(), filePaths: nil)
        let item = clipboard.items[0]
        let imagePath = storeDirectory.appendingPathComponent("images/\(item.imageDataFile ?? "?")")
        XCTAssertTrue(FileManager.default.fileExists(atPath: imagePath.path))

        clipboard.remove(item)
        XCTAssertFalse(FileManager.default.fileExists(atPath: imagePath.path))
        XCTAssertTrue(clipboard.items.isEmpty)
    }

    func testCapacityTrimDeletesImageFiles() {
        let clipboard = makeStore()
        clipboard.historySize = 1
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: makePNG(width: 4, height: 4), filePaths: nil))
        let trimmed = clipboard.items[0]
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: makePNG(width: 5, height: 5), filePaths: nil))
        let kept = clipboard.items[0]
        XCTAssertNotEqual(trimmed.imageDataFile, kept.imageDataFile)

        // The trimmed image's files are gone from disk; the kept one remains.
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: storeDirectory.appendingPathComponent("images/\(trimmed.imageDataFile ?? "?")").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: storeDirectory.appendingPathComponent("images/\(kept.imageDataFile ?? "?")").path))
    }

    func testClearDeletesImageFiles() {
        let clipboard = makeStore()
        XCTAssertTrue(clipboard.capture(text: nil, imagePNGData: makePNG(), filePaths: nil))
        XCTAssertTrue(clipboard.capture(text: "note", imagePNGData: nil, filePaths: nil))
        let imagesDir = storeDirectory.appendingPathComponent("images")
        XCTAssertGreaterThan((try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path))?.count ?? 0, 0)

        clipboard.clear()
        XCTAssertTrue(clipboard.items.isEmpty)
        XCTAssertEqual((try? FileManager.default.contentsOfDirectory(atPath: imagesDir.path))?.count ?? -1, 0,
                       "clear deletes every image file, not just the history entries")
    }

    func testOversizedTextIsSkippedNotTruncated() {
        let clipboard = makeStore()
        let huge = String(repeating: "x", count: 100_001)
        XCTAssertFalse(clipboard.capture(text: huge, imagePNGData: nil, filePaths: nil))
        XCTAssertTrue(clipboard.items.isEmpty)
    }
}
