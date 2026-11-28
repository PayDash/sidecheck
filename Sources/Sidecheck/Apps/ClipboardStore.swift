import AppKit
import Carbon.HIToolbox
import CryptoKit
import SwiftUI

/// The output of the image-encode step: the normalized PNG (its bytes are
/// what the fingerprint hashes), pixel dimensions, and the row thumbnail.
/// Built off the main thread by `encodeImage` — a plain value of Sendables.
private struct EncodedImage {
    let png: Data
    let fingerprint: String
    let width: Int
    let height: Int
    let thumbnailData: Data?
}

/// Captures what the user copies anywhere on the system by watching the
/// general pasteboard's change count: plain text, images, and file URLs.
/// Polls for the app's lifetime (the check is one integer comparison per
/// tick) so copies made while the panel is closed are still captured.
///
/// History persists to `history.json` in Application Support; image
/// payloads live as PNG files next to it (full + 256px thumbnail). Capture
/// can be paused, and the history size is user-configurable.
@MainActor
final class ClipboardStore: ObservableObject {
    enum Kind: String, Codable {
        case text, image, files
    }

    struct Item: Codable, Identifiable, Equatable {
        var id: Int
        var date: Date
        var kind: Kind
        /// Text payload; for files, the file names (searchable).
        var text: String
        /// Image item: filename of the full PNG in the images directory.
        var imageDataFile: String?
        /// Image item: filename of the <=256px thumbnail PNG.
        var thumbnailFile: String?
        /// Image item: pixel dimensions, for the row caption.
        var pixelWidth: Int?
        var pixelHeight: Int?
        /// Files item: absolute paths.
        var filePaths: [String]?
        /// Image item: hash of the encoded PNG, for dedupe.
        var fingerprint: String?

        init(id: Int, date: Date, kind: Kind, text: String,
             imageDataFile: String? = nil, thumbnailFile: String? = nil,
             pixelWidth: Int? = nil, pixelHeight: Int? = nil,
             filePaths: [String]? = nil, fingerprint: String? = nil) {
            self.id = id
            self.date = date
            self.kind = kind
            self.text = text
            self.imageDataFile = imageDataFile
            self.thumbnailFile = thumbnailFile
            self.pixelWidth = pixelWidth
            self.pixelHeight = pixelHeight
            self.filePaths = filePaths
            self.fingerprint = fingerprint
        }

        /// Tolerant decode: pre-v0.16 history stored text-only items
        /// (`id`/`text`/`date`) — kind defaults to text, newer fields
        /// default so old history migrates instead of failing.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try c.decode(Int.self, forKey: .id)
            date = try c.decode(Date.self, forKey: .date)
            kind = try c.decodeIfPresent(Kind.self, forKey: .kind) ?? .text
            text = try c.decode(String.self, forKey: .text)
            imageDataFile = try c.decodeIfPresent(String.self, forKey: .imageDataFile)
            thumbnailFile = try c.decodeIfPresent(String.self, forKey: .thumbnailFile)
            pixelWidth = try c.decodeIfPresent(Int.self, forKey: .pixelWidth)
            pixelHeight = try c.decodeIfPresent(Int.self, forKey: .pixelHeight)
            filePaths = try c.decodeIfPresent([String].self, forKey: .filePaths)
            fingerprint = try c.decodeIfPresent(String.self, forKey: .fingerprint)
        }

        /// Whether the two items hold the same content (for dedupe).
        func hasSameContent(as other: Item) -> Bool {
            switch (kind, other.kind) {
            case (.text, .text): text == other.text
            case (.image, .image): fingerprint != nil && fingerprint == other.fingerprint
            case (.files, .files): filePaths == other.filePaths
            default: false
            }
        }

        /// Short display title for rows and widgets.
        var displayTitle: String {
            switch kind {
            case .text: return text
            case .image: return "Image"
            case .files:
                guard let paths = filePaths, let first = paths.first else { return "Files" }
                return paths.count > 1
                    ? "\(URL(fileURLWithPath: first).lastPathComponent) +\(paths.count - 1)"
                    : URL(fileURLWithPath: first).lastPathComponent
            }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, date, kind, text, imageDataFile, thumbnailFile
        case pixelWidth, pixelHeight, filePaths, fingerprint
    }

    static let itemsKey = "clipboardItems" // legacy UserDefaults store (migrated away)
    static let sizeKey = "clipboardHistorySize"
    static let pausedKey = "clipboardPaused"
    static let sizeOptions = [50, 100, 250]
    static let defaultSize = 50
    /// Skip pathological pasteboard payloads (huge file dumps) entirely —
    /// truncating would make re-copies paste wrong content.
    private static let maxCapturedLength = 100_000
    private static let maxImageBytes = 50_000_000
    private static let pollInterval: TimeInterval = 0.4

    @Published private(set) var items: [Item] = []
    /// Briefly the id of a just re-copied item, for UI feedback.
    @Published var flashID: Int?
    /// Capture is paused via Settings; changes are absorbed, not captured.
    @Published var isPaused: Bool = false {
        didSet { persistSettings() }
    }
    /// Maximum number of items kept in history.
    @Published var historySize: Int = defaultSize {
        didSet { applyCapacity(); persistSettings() }
    }

    private var lastChangeCount = 0
    private var nextID = 1
    private var timer: Timer?
    private var flashTask: DispatchWorkItem?
    private let storeDirectory: URL
    private let defaults: UserDefaults
    private let thumbnailCache = NSCache<NSNumber, NSImage>()
    private let fileIconCache = NSCache<NSString, NSImage>()

    /// Diagnostics: the pasteboard poller runs for the app's lifetime.
    var isPolling: Bool { timer != nil }

    /// `storeDirectory`/`defaults` are injectable for tests; production uses
    /// Application Support + standard defaults.
    init(storeDirectory: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.storeDirectory = storeDirectory ?? Self.defaultStoreDirectory()
        try? FileManager.default.createDirectory(
            at: self.storeDirectory.appendingPathComponent("images", isDirectory: true),
            withIntermediateDirectories: true)

        let storedSize = defaults.integer(forKey: Self.sizeKey)
        if Self.sizeOptions.contains(storedSize) { historySize = storedSize }
        isPaused = defaults.bool(forKey: Self.pausedKey)

        lastChangeCount = NSPasteboard.general.changeCount

        let historyURL = self.storeDirectory.appendingPathComponent("history.json")
        if let data = try? Data(contentsOf: historyURL),
           let saved = try? JSONDecoder().decode([Item].self, from: data) {
            items = saved
        } else if let data = defaults.data(forKey: Self.itemsKey),
                  let saved = try? JSONDecoder().decode([Item].self, from: data),
                  !saved.isEmpty {
            // One-time migration from the pre-v0.16 UserDefaults store.
            items = saved
            persist()
            defaults.removeObject(forKey: Self.itemsKey)
        }
        // didSet doesn't fire in init — trim explicitly.
        applyCapacity()
        nextID = (items.map(\.id).max() ?? 0) + 1
    }

    static func defaultStoreDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Sidecheck/Clipboard", isDirectory: true)
    }

    var historyFileURL: URL {
        storeDirectory.appendingPathComponent("history.json")
    }

    private func imagesDirectoryURL() -> URL {
        storeDirectory.appendingPathComponent("images", isDirectory: true)
    }

    // MARK: polling

    func startPolling() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: Self.pollInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
    }

    private func poll() {
        let profile = ProcessInfo.processInfo.environment["SIDECHECK_SAMPLETIME"] == "1"
        let t0 = profile ? Date() : nil
        defer {
            if let t0 {
                let ms = Date().timeIntervalSince(t0) * 1000
                if ms > 25 { fputs("[Sidecheck] clip.poll: \(Int(ms)) ms\n", stderr) }
            }
        }
        let pasteboard = NSPasteboard.general
        guard pasteboard.changeCount != lastChangeCount else { return }
        lastChangeCount = pasteboard.changeCount

        // A password field holds secure input system-wide — absorb the change
        // but never capture it (password managers put secrets on the
        // pasteboard). Must come after the changeCount update, or the same
        // change re-parses next tick and captures the secret anyway.
        guard !IsSecureEventInputEnabled() else { return }

        // Paused: absorb every change so resuming never replays copies made
        // while paused (that's the point of pausing).
        guard !isPaused else { return }

        let filePaths = (pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]) as? [URL])?.map { $0.path }
        let text = pasteboard.string(forType: .string)
        let imageData = pasteboardImageData(pasteboard)
        // Image encode+thumbnail off-main (captureImageDeferred) — a large
        // screenshot must not hitch the UI thread on every copy.
        capture(text: text, imagePNGData: imageData, filePaths: filePaths,
                deferImageEncode: true)
    }

    /// Pasteboard image payload as raw image data (PNG preferred, TIFF when
    /// that's all an app provides). `encodeImage` normalizes either to PNG,
    /// off-main.
    private func pasteboardImageData(_ pasteboard: NSPasteboard) -> Data? {
        if let png = pasteboard.data(forType: .png) { return png }
        return pasteboard.data(forType: .tiff)
    }

    /// The capture decision, separated from pasteboard reading for tests.
    /// Priority matches user intent when apps put several representations on
    /// the pasteboard: files > image > text. While paused, everything is
    /// absorbed (poll also skips early — this guard is the authoritative one).
    /// The poll passes `deferImageEncode: true` so the image encode runs off
    /// the main thread; tests omit it and get the synchronous path.
    @discardableResult
    func capture(text: String?, imagePNGData: Data?, filePaths: [String]?,
                 deferImageEncode: Bool = false) -> Bool {
        guard !isPaused else { return false }
        if let paths = filePaths, !paths.isEmpty { return captureFiles(paths) }
        if let data = imagePNGData {
            if deferImageEncode {
                captureImageDeferred(data)
                return true
            }
            return captureImage(data)
        }
        if let text { return captureText(text) }
        return false
    }

    private func captureText(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard text.count <= Self.maxCapturedLength else {
            fputs("[Sidecheck] clip: skipped \(text.count)-char payload\n", stderr)
            return false
        }
        if let index = items.firstIndex(where: { $0.kind == .text && $0.text == text }) {
            bump(index)
            persist()
            return true
        }
        insert(Item(id: nextID, date: Date(), kind: .text, text: text))
        return true
    }

    /// Synchronous image capture (tests use this via `capture`): encode on
    /// the calling thread, then the shared insert.
    @discardableResult
    private func captureImage(_ data: Data) -> Bool {
        guard data.count <= Self.maxImageBytes else {
            fputs("[Sidecheck] clip: skipped \(data.count)-byte image\n", stderr)
            return false
        }
        guard let encoded = Self.encodeImage(data) else { return false }
        return insertImage(encoded)
    }

    /// The poll's image entry: the encode+thumbnail (hundreds of ms for a
    /// large screenshot) run off the main thread and `insertImage` lands on
    /// it, so dedupe and item order stay main-actor-consistent. At most one
    /// encode is in flight per pasteboard change.
    private func captureImageDeferred(_ data: Data) {
        guard data.count <= Self.maxImageBytes else {
            fputs("[Sidecheck] clip: skipped \(data.count)-byte image\n", stderr)
            return
        }
        Task.detached(priority: .userInitiated) {
            let encoded = Self.encodeImage(data)
            await MainActor.run { _ = self.insertImage(encoded) }
        }
    }

    /// Fingerprint dedupe (a re-copy bumps instead of duplicating), or write
    /// the full PNG + thumbnail and insert. Main actor.
    @discardableResult
    private func insertImage(_ encoded: EncodedImage?) -> Bool {
        guard let encoded else { return false }
        if let index = items.firstIndex(where: { $0.kind == .image && $0.fingerprint == encoded.fingerprint }) {
            bump(index)
            persist()
            return true
        }

        let fileID = UUID().uuidString
        let imagesDir = imagesDirectoryURL()
        guard (try? encoded.png.write(to: imagesDir.appendingPathComponent("\(fileID).png"), options: .atomic)) != nil else {
            return false
        }
        var thumbnailFile: String?
        if let thumb = encoded.thumbnailData {
            let name = "\(fileID).thumb.png"
            if (try? thumb.write(to: imagesDir.appendingPathComponent(name), options: .atomic)) != nil {
                thumbnailFile = name
            }
        }
        insert(Item(id: nextID, date: Date(), kind: .image, text: "",
                    imageDataFile: "\(fileID).png", thumbnailFile: thumbnailFile,
                    pixelWidth: encoded.width, pixelHeight: encoded.height,
                    fingerprint: encoded.fingerprint))
        return true
    }

    private func captureFiles(_ paths: [String]) -> Bool {
        let cleaned = paths.filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return false }
        if let index = items.firstIndex(where: { $0.kind == .files && $0.filePaths == cleaned }) {
            bump(index)
            persist()
            return true
        }
        let names = cleaned.map { URL(fileURLWithPath: $0).lastPathComponent }
        insert(Item(id: nextID, date: Date(), kind: .files,
                    text: names.joined(separator: "\n"), filePaths: cleaned))
        return true
    }

    private func insert(_ item: Item) {
        items.insert(item, at: 0)
        nextID += 1
        warmMediaCache(for: item)
        applyCapacity()
        persist()
    }

    /// Warm the NSCache at capture time so view bodies only read cache
    /// (ScreenTimeStore's cachedIcon discipline).
    private func warmMediaCache(for item: Item) {
        switch item.kind {
        case .image:
            if let name = item.thumbnailFile,
               let image = NSImage(contentsOf: imagesDirectoryURL().appendingPathComponent(name)) {
                thumbnailCache.setObject(image, forKey: NSNumber(value: item.id))
            }
        case .files:
            if let path = item.filePaths?.first {
                fileIconCache.setObject(NSWorkspace.shared.icon(forFile: path), forKey: path as NSString)
            }
        case .text:
            break
        }
    }

    /// Re-copying existing content refreshes its date and moves it to the top.
    private func bump(_ index: Int) {
        items[index].date = Date()
        let item = items.remove(at: index)
        items.insert(item, at: 0)
    }

    private func applyCapacity() {
        while items.count > historySize {
            let dropped = items.removeLast()
            deleteImageFiles(for: dropped)
        }
    }

    // MARK: actions

    /// Re-copies an item and bumps it to the top. Our own pasteboard write
    /// increments changeCount — absorb it so we don't re-capture the copy.
    func recopy(_ item: Item) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        switch item.kind {
        case .text:
            pasteboard.setString(item.text, forType: .string)
        case .image:
            if let name = item.imageDataFile,
               let data = try? Data(contentsOf: imagesDirectoryURL().appendingPathComponent(name)) {
                pasteboard.setData(data, forType: .png)
                if let rep = NSBitmapImageRep(data: data), let tiff = rep.tiffRepresentation {
                    pasteboard.setData(tiff, forType: .tiff)
                }
            }
        case .files:
            if let paths = item.filePaths {
                pasteboard.writeObjects(paths.map { NSURL(fileURLWithPath: $0) })
            }
        }
        lastChangeCount = pasteboard.changeCount

        if let index = items.firstIndex(where: { $0.id == item.id }) {
            bump(index)
            persist()
        }

        flashID = item.id
        flashTask?.cancel()
        let task = DispatchWorkItem { [weak self] in
            if self?.flashID == item.id { self?.flashID = nil }
        }
        flashTask = task
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: task)
    }

    func remove(_ item: Item) {
        items.removeAll { $0.id == item.id }
        deleteImageFiles(for: item)
        persist()
    }

    func clear() {
        for item in items { deleteImageFiles(for: item) }
        items.removeAll()
        persist()
    }

    /// Deletes an image item's full PNG + thumbnail. Every path that drops
    /// items goes through this (remove, capacity trims, clear) — otherwise
    /// trimmed images orphan multi-megabyte PNGs in the images directory
    /// forever.
    private func deleteImageFiles(for item: Item) {
        guard item.kind == .image, let name = item.imageDataFile else { return }
        let imagesDir = imagesDirectoryURL()
        try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(name))
        if let thumb = item.thumbnailFile {
            try? FileManager.default.removeItem(at: imagesDir.appendingPathComponent(thumb))
        }
    }

    // MARK: media lookup (cached — view bodies never touch disk)

    func thumbnail(for item: Item) -> NSImage? {
        guard item.kind == .image, let name = item.thumbnailFile else { return nil }
        let key = NSNumber(value: item.id)
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        let image = NSImage(contentsOf: imagesDirectoryURL().appendingPathComponent(name))
        if let image { thumbnailCache.setObject(image, forKey: key) }
        return image
    }

    func fullImage(for item: Item) -> NSImage? {
        guard item.kind == .image, let name = item.imageDataFile else { return nil }
        let key = NSNumber(value: -item.id) // negative: full-size cache slot
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        let image = NSImage(contentsOf: imagesDirectoryURL().appendingPathComponent(name))
        if let image { thumbnailCache.setObject(image, forKey: key) }
        return image
    }

    /// Full-size image loaded off the main thread (hover previews must not
    /// hitch the UI on first read); cached like `fullImage(for:)`.
    func fullImageAsync(for item: Item) async -> NSImage? {
        let key = NSNumber(value: -item.id)
        if let cached = thumbnailCache.object(forKey: key) { return cached }
        guard item.kind == .image, let name = item.imageDataFile else { return nil }
        let url = imagesDirectoryURL().appendingPathComponent(name)
        let image = await Task.detached(priority: .userInitiated) {
            NSImage(contentsOf: url)
        }.value
        if let image { thumbnailCache.setObject(image, forKey: key) }
        return image
    }

    func fileIcon(for item: Item) -> NSImage? {
        guard item.kind == .files, let path = item.filePaths?.first else { return nil }
        let key = path as NSString
        if let cached = fileIconCache.object(forKey: key) { return cached }
        let icon = NSWorkspace.shared.icon(forFile: path)
        fileIconCache.setObject(icon, forKey: key)
        return icon
    }

    // MARK: persistence

    private func persist() {
        do {
            let data = try JSONEncoder().encode(items)
            try data.write(to: historyFileURL, options: .atomic)
        } catch {
            fputs("[Sidecheck] clip.persist: \(error)\n", stderr)
        }
    }

    private func persistSettings() {
        defaults.set(historySize, forKey: Self.sizeKey)
        defaults.set(isPaused, forKey: Self.pausedKey)
    }

    /// PNG re-encode (normalizes the fingerprint across apps) + thumbnail —
    /// the expensive half of image capture. Pure CPU on the payload bytes
    /// with no store state, so the poll path runs it detached; NSImage/NSBitmap
    /// decode+draw are thread-safe (fullImageAsync precedent). Accepts PNG or
    /// TIFF payload bytes.
    private nonisolated static func encodeImage(_ data: Data) -> EncodedImage? {
        guard let rep = NSBitmapImageRep(data: data),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        let fingerprint = "sha256-" + SHA256.hash(data: png)
            .map { String(format: "%02x", $0) }.joined()
        var width = rep.pixelsWide
        var height = rep.pixelsHigh
        var thumbnailData: Data?
        if let thumb = makeThumbnailPNG(from: png) {
            thumbnailData = thumb.data
            if width == 0 { width = thumb.width }
            if height == 0 { height = thumb.height }
        }
        return EncodedImage(png: png, fingerprint: fingerprint,
                            width: width, height: height, thumbnailData: thumbnailData)
    }

    /// Downscale to a <=256px PNG for list rows; returns the PNG data plus
    /// pixel dimensions of the thumbnail.
    private nonisolated static func makeThumbnailPNG(from pngData: Data) -> (data: Data, width: Int, height: Int)? {
        guard let image = NSImage(data: pngData) else { return nil }
        let size = image.size
        guard size.width > 0, size.height > 0 else { return nil }
        let maxDimension: CGFloat = 256
        let scale = min(1, maxDimension / max(size.width, size.height))
        let thumbSize = NSSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        let thumb = NSImage(size: thumbSize)
        thumb.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: thumbSize),
                   from: NSRect(origin: .zero, size: size),
                   operation: .copy, fraction: 1)
        thumb.unlockFocus()
        guard let tiff = thumb.tiffRepresentation,
              let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return (png, rep.pixelsWide, rep.pixelsHigh)
    }
}
