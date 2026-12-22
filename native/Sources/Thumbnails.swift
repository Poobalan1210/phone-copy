// Small previews for the grid. Camera photos carry a tiny preview in their first bytes,
// so most need only a sliver of the file.

import AppKit
import ImageIO
import UniformTypeIdentifiers

final class Thumbnails {
    static let shared = Thumbnails()

    private struct Request {
        let id: Int, key: NSString, serial: String, path: Bytes, size: UInt64, done: (NSImage) -> Void
    }

    private let cache = NSCache<NSString, NSImage>()
    private let condition = NSCondition()
    private var requests: [Request] = []  // newest last; the newest is on screen, so it goes first
    private var nextID = 0

    private init() {
        cache.countLimit = 1500
        for _ in 0..<3 {
            Thread.detachNewThread { while true { self.workOnce() } }
        }
    }

    static func canPreview(_ entry: Entry) -> Bool {
        entry.isFile && UTType(filenameExtension: (entry.name as NSString).pathExtension)?.conforms(to: .image) == true
    }

    /// Calls `done` on the main thread, immediately if the preview is already known.
    /// Returns an id for `cancel`.
    func load(_ serial: String, _ folder: Bytes, _ entry: Entry, done: @escaping (NSImage) -> Void) -> Int? {
        let path = folder.appending(entry.raw)
        let key = "\(serial)|\(path.text)|\(entry.size)|\(entry.mtime)" as NSString
        if let known = cache.object(forKey: key) {
            done(known)
            return nil
        }
        condition.lock()
        defer { condition.unlock() }
        nextID += 1
        requests.append(Request(id: nextID, key: key, serial: serial, path: path, size: entry.size, done: done))
        condition.signal()
        return nextID
    }

    func cancel(_ id: Int) {
        condition.lock()
        requests.removeAll { $0.id == id }
        condition.unlock()
    }

    private func workOnce() {
        condition.lock()
        while requests.isEmpty { condition.wait() }
        let r = requests.removeLast()
        condition.unlock()
        autoreleasepool {
            guard let image = Self.fetch(r) else { return }
            cache.setObject(image, forKey: r.key)
            DispatchQueue.main.async { r.done(image) }
        }
    }

    private static func fetch(_ r: Request) -> NSImage? {
        let head = Bytes("head -c 131072 ") + Adb.quote(r.path)
        if r.size > 131_072, let data = try? Adb.run(r.serial, head), let image = decode(data, embeddedOnly: true) {
            return image
        }
        guard r.size < 25_000_000 else { return nil }
        var data = Bytes()
        data.reserveCapacity(Int(r.size))
        guard let sync = try? Sync(r.serial),
              (try? sync.receive(r.path) { data.append(contentsOf: $0) }) != nil else { return nil }
        return decode(data, embeddedOnly: false)
    }

    private static func decode(_ data: Bytes, embeddedOnly: Bool) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(Data(data) as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: !embeddedOnly,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 320,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              image.width >= 80 else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

/// The Mac's own icon for a kind of file.
@MainActor enum Icons {
    private static var known: [String: NSImage] = [:]

    static func icon(for entry: Entry) -> NSImage {
        let key = entry.isFolder ? "/" : (entry.name as NSString).pathExtension.lowercased()
        if let icon = known[key] { return icon }
        let icon = NSWorkspace.shared.icon(for: type(of: entry))
        known[key] = icon
        return icon
    }

    static func type(of entry: Entry) -> UTType {
        entry.isFolder ? .folder : UTType(filenameExtension: (entry.name as NSString).pathExtension) ?? .data
    }
}
