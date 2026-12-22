// Talks to an Android phone through the local adb server, using adb's own protocol.

import Foundation

typealias Bytes = [UInt8]  // phone paths stay as raw bytes, so any file name survives

extension Array where Element == UInt8 {
    init(_ text: String) { self = Array(text.utf8) }
    var text: String { String(decoding: self, as: UTF8.self) }
    func appending(_ name: Bytes) -> Bytes { self + [UInt8(ascii: "/")] + name }
    func le32(_ at: Int) -> UInt32 { (0..<4).reduce(0) { $0 | UInt32(self[at + $1]) << (8 * $1) } }
    func le64(_ at: Int) -> UInt64 { UInt64(le32(at)) | UInt64(le32(at + 4)) << 32 }
}

func le32(_ v: UInt32) -> Bytes { (0..<4).map { UInt8(truncatingIfNeeded: v >> (8 * $0)) } }

struct Entry: Hashable {
    let raw: Bytes
    let mode: UInt32
    let size: UInt64
    let mtime: Int64
    var name: String { raw.text }
    var isFolder: Bool { mode & 0o170000 == 0o040000 }
    var isFile: Bool { mode & 0o170000 == 0o100000 }
    var isHidden: Bool { raw.first == UInt8(ascii: ".") }
}

struct Device: Equatable {
    let serial, state, model: String
    var isReady: Bool { state == "device" }
}

enum PhoneError: LocalizedError {
    case unreachable(String)  // the phone or the adb server can't be reached
    case refused(String)      // one file or folder failed; others may still work
    case fatal(String)        // the whole copy has to stop
    case cancelled

    var errorDescription: String? {
        switch self {
        case .unreachable(let m), .refused(let m), .fatal(let m): return m
        case .cancelled: return "Cancelled"
        }
    }
}

/// One socket to the adb server. Only the thread that opened it reads or writes;
/// other threads may call `interrupt()`.
class Connection {
    private let fd: Int32
    private static let capacity = 1 << 20
    private let buffer = UnsafeMutableRawPointer.allocate(byteCount: capacity, alignment: 16)
    private var pos = 0, end = 0

    init() throws {
        signal(SIGPIPE, SIG_IGN)
        fd = socket(AF_INET, SOCK_STREAM, 0)
        var timeout = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        let port = ProcessInfo.processInfo.environment["ANDROID_ADB_SERVER_PORT"].flatMap(UInt16.init) ?? 5037
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if result != 0 { throw PhoneError.unreachable("Can't reach the adb server") }
    }

    deinit {
        close(fd)
        buffer.deallocate()
    }

    func interrupt() { shutdown(fd, SHUT_RDWR) }

    private func fill() throws -> Bool {
        pos = 0
        end = 0
        while true {
            let n = Darwin.read(fd, buffer, Self.capacity)
            if n < 0 && errno == EINTR { continue }
            if n < 0 { throw PhoneError.unreachable("Lost the connection to the phone") }
            end = n
            return n > 0
        }
    }

    /// Hands over exactly `count` incoming bytes, in pieces, without extra copying.
    func stream(_ count: Int, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        var left = count
        while left > 0 {
            if pos == end, try !fill() { throw PhoneError.unreachable("Lost the connection to the phone") }
            let n = min(left, end - pos)
            try body(UnsafeRawBufferPointer(start: buffer + pos, count: n))
            pos += n
            left -= n
        }
    }

    func read(_ count: Int) throws -> Bytes {
        var out = Bytes()
        out.reserveCapacity(count)
        try stream(count) { out.append(contentsOf: $0) }
        return out
    }

    func readToEnd() throws -> Bytes {
        var out = Bytes()
        while true {
            if pos == end, try !fill() { return out }
            out.append(contentsOf: UnsafeRawBufferPointer(start: buffer + pos, count: end - pos))
            pos = end
        }
    }

    func send(_ data: UnsafeRawBufferPointer) throws {
        var done = 0
        while done < data.count {
            let n = Darwin.write(fd, data.baseAddress! + done, data.count - done)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { throw PhoneError.unreachable("Lost the connection to the phone") }
            done += n
        }
    }

    func send(_ bytes: Bytes) throws { try bytes.withUnsafeBytes { try send($0) } }

    func request(_ service: Bytes) throws {
        try send(Bytes(String(format: "%04x", service.count)) + service)
        let status = try read(4).text
        if status == "FAIL" { throw PhoneError.unreachable(try readText()) }
        if status != "OKAY" { throw PhoneError.unreachable("Unexpected reply from adb") }
    }

    func readText() throws -> String {
        guard let n = Int(try read(4).text, radix: 16) else { throw PhoneError.unreachable("Unexpected reply from adb") }
        return try read(n).text
    }
}

enum Adb {
    static func query(_ service: String) throws -> String {
        let c = try Connection()
        try c.request(Bytes(service))
        return try c.readText()
    }

    static func devices() throws -> [Device] {
        try query("host:devices-l").split(separator: "\n").compactMap { line in
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count >= 2 else { return nil }
            let model = parts.first { $0.hasPrefix("model:") }?.dropFirst(6).replacingOccurrences(of: "_", with: " ")
            return Device(serial: parts[0], state: parts[1], model: model ?? "Android phone")
        }
    }

    static func startServer() throws {
        let places = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb",
                      NSHomeDirectory() + "/Library/Android/sdk/platform-tools/adb"]
        guard let adb = places.first(where: FileManager.default.isExecutableFile) else {
            throw PhoneError.unreachable("adb is not installed.\n\nIn Terminal, run:  brew install android-platform-tools")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = ["start-server"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
    }

    /// Phones from Android 11 on report file sizes above 4 GB correctly.
    static func supportsV2(_ serial: String) throws -> Bool {
        try query("host-serial:\(serial):features").split(whereSeparator: { ",\n".contains($0) }).contains("ls_v2")
    }

    /// Output of a command run on the phone.
    static func run(_ serial: String, _ command: Bytes) throws -> Bytes {
        let c = try Connection()
        try c.request(Bytes("host:transport:\(serial)"))
        try c.request(Bytes("exec:") + command)
        return try c.readToEnd()
    }

    static func quote(_ path: Bytes) -> Bytes {
        let q = UInt8(ascii: "'")
        return [q] + path.flatMap { $0 == q ? Bytes("'\\''") : [$0] } + [q]
    }

    static func freeSpace(_ serial: String, _ folder: Bytes) -> UInt64? {
        guard let out = try? run(serial, Bytes("df -k ") + quote(folder)).text,
              let line = out.split(separator: "\n").dropFirst().last else { return nil }
        let columns = line.split(whereSeparator: \.isWhitespace)
        return columns.count >= 4 ? UInt64(columns[3]).map { $0 * 1024 } : nil
    }
}

/// A file-transfer session with one phone.
final class Sync: Connection {
    init(_ serial: String) throws {
        try super.init()
        try request(Bytes("host:transport:\(serial)"))
        try request(Bytes("sync:"))
    }

    private func command(_ id: String, _ path: Bytes) throws {
        try send(Bytes(id) + le32(UInt32(path.count)) + path)
    }

    func exists(_ path: Bytes) throws -> Bool {
        try command("STAT", path)
        return try read(16).le32(4) != 0
    }

    func list(_ folder: Bytes, v2: Bool) throws -> [Entry] {
        try command(v2 ? "LIS2" : "LIST", folder + [UInt8(ascii: "/")])  // the slash follows links such as /sdcard
        var entries: [Entry] = []
        while true {
            let h = try read(v2 ? 76 : 20)
            let id = Bytes(h[0..<4]).text
            if id == "DONE" { return entries }
            guard id == (v2 ? "DNT2" : "DENT") else { throw PhoneError.unreachable("Unexpected reply while listing a folder") }
            let name = try read(Int(h.le32(v2 ? 72 : 16)))
            if name.isEmpty || name == Bytes(".") || name == Bytes("..") || name.contains(UInt8(ascii: "/")) { continue }
            if v2 {
                if h.le32(4) == 0 {
                    entries.append(Entry(raw: name, mode: h.le32(24), size: h.le64(40), mtime: Int64(bitPattern: h.le64(56))))
                }
            } else {
                entries.append(Entry(raw: name, mode: h.le32(4), size: UInt64(h.le32(8)), mtime: Int64(h.le32(12))))
            }
        }
    }

    func receive(_ path: Bytes, _ body: (UnsafeRawBufferPointer) throws -> Void) throws {
        try command("RECV", path)
        while true {
            let h = try read(8)
            let length = Int(h.le32(4))
            switch Bytes(h[0..<4]).text {
            case "DATA": try stream(length, body)
            case "DONE": return
            case "FAIL": throw PhoneError.refused(try read(length).text)
            default: throw PhoneError.unreachable("Unexpected reply while copying")
            }
        }
    }

    /// Sends one file. `next` fills the buffer and returns the byte count, 0 at the end. If it throws,
    /// drop this connection: the phone then deletes the unfinished file.
    func store(_ path: Bytes, mtime: Int64, next: (UnsafeMutableRawBufferPointer) throws -> Int) throws {
        try command("SEND", path + Bytes(",\(0o100644)"))
        let chunk = UnsafeMutableRawBufferPointer.allocate(byteCount: 8 + 65536, alignment: 16)
        defer { chunk.deallocate() }
        while true {
            let n = try next(UnsafeMutableRawBufferPointer(rebasing: chunk[8...]))
            if n == 0 { break }
            chunk.copyBytes(from: Bytes("DATA") + le32(UInt32(n)))
            try send(UnsafeRawBufferPointer(rebasing: chunk[..<(8 + n)]))
        }
        try send(Bytes("DONE") + le32(UInt32(clamping: mtime)))
        let h = try read(8)
        if Bytes(h[0..<4]).text == "FAIL" { throw PhoneError.refused(try read(Int(h.le32(4))).text) }
        if Bytes(h[0..<4]).text != "OKAY" { throw PhoneError.unreachable("Unexpected reply while copying") }
    }
}
