// Copies files and folders in either direction, over several connections at once.

import Foundation

func human(_ n: UInt64) -> String {
    if n < 1000 { return "\(n) B" }
    var v = Double(n)
    for unit in ["KB", "MB", "GB", "TB"] {
        v /= 1000
        if v < 999.5 || unit == "TB" { return String(format: v >= 100 ? "%.0f %@" : "%.1f %@", v, unit) }
    }
    return ""
}

final class CopyJob {
    enum Source {
        case phone(folder: Bytes, items: [(entry: Entry, localName: String)], dest: String)
        case mac(paths: [String], folder: Bytes)
    }
    enum Phase: String { case scanning, copying, done, cancelled, failed }

    struct Progress {
        var phase = Phase.scanning
        var message = ""
        var found = 0, filesTotal = 0, filesDone = 0, skipped = 0
        var bytesTotal: UInt64 = 0, bytesDone: UInt64 = 0
        var failures: [(name: String, reason: String)] = []
        var seconds = 0.0
        var isActive: Bool { phase == .scanning || phase == .copying }
    }

    private struct Task {
        let remote: Bytes, local: String, size: UInt64, mtime: Int64
    }

    static var spaceReserve: UInt64 = 200_000_000  // never fill a disk completely
    private static let workers = 4

    let source: Source
    private let serial: String
    private let includeHidden: Bool
    private let lock = NSLock()
    private var state = Progress()
    private var isCancelled = false
    private var fatal: Error?
    private var connections: [ObjectIdentifier: Sync] = [:]
    private var todo: [Task] = []
    private var reserved = Set<String>()

    init(serial: String, source: Source, includeHidden: Bool) {
        self.serial = serial
        self.source = source
        self.includeHidden = includeHidden
    }

    var isToPhone: Bool { if case .mac = source { return true } else { return false } }
    var progress: Progress { locked { state } }

    func start() { Thread.detachNewThread { self.run() } }

    func cancel() {
        let open = locked { () -> [Sync] in
            isCancelled = true
            return Array(connections.values)
        }
        open.forEach { $0.interrupt() }
    }

    // MARK: - Running

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    private func checkCancelled() throws {
        if locked({ isCancelled }) { throw PhoneError.cancelled }
    }

    private func open() throws -> Sync {
        let c = try Sync(serial)
        try locked { () -> Result<Void, Error> in
            if isCancelled { return .failure(PhoneError.cancelled) }
            connections[ObjectIdentifier(c)] = c
            return .success(())
        }.get()
        return c
    }

    private func drop(_ c: Sync?) {
        guard let c else { return }
        locked { connections[ObjectIdentifier(c)] = nil }
        c.interrupt()
    }

    private func run() {
        let awake = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                          reason: "Copying files")
        defer { ProcessInfo.processInfo.endActivity(awake) }
        do {
            try copyAll()
            locked { state.phase = .done }
        } catch {
            locked {
                state.phase = isCancelled ? .cancelled : .failed
                state.message = error.localizedDescription
            }
        }
    }

    private func copyAll() throws {
        let tasks = try plan()
        let total = tasks.reduce(0) { $0 + $1.size }
        locked {
            state.filesTotal = tasks.count
            state.bytesTotal = total
        }
        try checkSpace(total)
        let started = Date()
        locked {
            todo = tasks.reversed()
            state.phase = .copying
        }
        let group = DispatchGroup()
        for _ in 0..<min(Self.workers, tasks.count) {
            group.enter()
            Thread.detachNewThread {
                self.work()
                group.leave()
            }
        }
        group.wait()
        locked { state.seconds = Date().timeIntervalSince(started) }
        if let fatal = locked({ fatal }) { throw fatal }
        try checkCancelled()
    }

    private func checkSpace(_ needed: UInt64) throws {
        let free: UInt64?, place: String
        switch source {
        case .phone(_, _, let dest):
            do { try FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true) }
            catch { throw PhoneError.fatal("Can't save to \(dest): \(error.localizedDescription)") }
            free = (try? FileManager.default.attributesOfFileSystem(forPath: dest)[.systemFreeSize] as? NSNumber)?.uint64Value
            place = "this Mac"
        case .mac(_, let folder):
            free = Adb.freeSpace(serial, folder)
            place = "the phone"
        }
        if let free, needed > 0, needed + Self.spaceReserve > free {
            throw PhoneError.fatal("Not enough space on \(place): \(human(needed)) to copy, \(human(free)) free.")
        }
    }

    // MARK: - Planning: decide where every file goes

    private static func key(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping.lowercased()  // "A.jpg" and "a.jpg" are usually the same file
    }

    /// The first free name for a file, or nil if an identical copy is already there.
    private func freeName(_ name: String, in folder: String, size: UInt64, mtime: Int64,
                          existing: (String) -> (isFile: Bool, size: UInt64, mtime: Int64)?) -> String? {
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var n = 0
        while true {
            let candidate = n == 0 ? name : "\(base) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            n += 1
            let key = Self.key(folder + "/" + candidate)
            if reserved.contains(key) { continue }
            guard let old = existing(candidate) else {
                reserved.insert(key)
                return candidate
            }
            if old.isFile && old.size == size && abs(old.mtime - mtime) <= 2 {
                reserved.insert(key)
                return nil
            }
        }
    }

    private func plan() throws -> [Task] {
        let v2 = try Adb.supportsV2(serial)
        let c = try open()
        defer { drop(c) }
        var tasks: [Task] = []

        func add(_ task: Task?) throws {
            try checkCancelled()
            locked {
                state.found += 1
                if task == nil { state.skipped += 1 }
            }
            if let task { tasks.append(task) }
        }

        switch source {
        case .phone(let folder, let items, let dest):
            var stack: [(Bytes, String, [(entry: Entry, localName: String)]?)] = [(folder, dest, items)]
            while let (remote, local, known) = stack.popLast() {
                let items = try known ?? c.list(remote, v2: v2)
                    .filter { includeHidden || !$0.isHidden }.map { ($0, $0.name) }
                for (entry, localName) in items.sorted(by: { $0.localName < $1.localName }) {
                    let path = remote.appending(entry.raw)
                    if entry.isFolder {
                        stack.append((path, local + "/" + localName, nil))
                    } else if entry.isFile {
                        let name = freeName(localName, in: local, size: entry.size, mtime: entry.mtime) {
                            Self.status(local + "/" + $0)
                        }
                        try add(name.map { Task(remote: path, local: local + "/" + $0, size: entry.size, mtime: entry.mtime) })
                    }
                }
            }

        case .mac(let paths, let folder):
            var listings: [Bytes: [String: Entry]] = [:]
            var stack = paths.map { ($0, folder) }
            while let (local, remote) = stack.popLast() {
                try checkCancelled()
                let original = (local as NSString).lastPathComponent
                if original == ".DS_Store" { continue }
                // Android's shared storage rejects these characters.
                let name = String(original.map { "\"*:<>?|\\".contains($0) ? "_" : $0 })
                var info = stat()
                let isTop = paths.contains(local)
                guard (isTop ? stat(local, &info) : lstat(local, &info)) == 0 else {
                    locked { state.failures.append((original, String(cString: strerror(errno)))) }
                    continue
                }
                switch info.st_mode & S_IFMT {
                case S_IFDIR:
                    do {
                        for child in try FileManager.default.contentsOfDirectory(atPath: local)
                        where includeHidden || !child.hasPrefix(".") {
                            stack.append((local + "/" + child, remote.appending(Bytes(name))))
                        }
                    } catch { locked { state.failures.append((original, error.localizedDescription)) } }
                case S_IFREG:
                    if listings[remote] == nil {
                        let entries = try c.list(remote, v2: v2).map { (Self.key($0.name), $0) }
                        listings[remote] = Dictionary(entries, uniquingKeysWith: { a, _ in a })
                    }
                    let size = UInt64(info.st_size), mtime = Int64(info.st_mtimespec.tv_sec)
                    let free = freeName(name, in: remote.text, size: size, mtime: mtime) {
                        listings[remote]?[Self.key($0)].map { ($0.isFile, $0.size, $0.mtime) }
                    }
                    try add(free.map { Task(remote: remote.appending(Bytes($0)), local: local, size: size, mtime: mtime) })
                default:
                    locked { state.failures.append((original, "Links and special files aren't copied")) }
                }
            }
        }
        return tasks
    }

    private static func status(_ path: String) -> (isFile: Bool, size: UInt64, mtime: Int64)? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return (info.st_mode & S_IFMT == S_IFREG, UInt64(info.st_size), Int64(info.st_mtimespec.tv_sec))
    }

    // MARK: - Copying

    private func work() {
        var c: Sync?
        defer { drop(c) }
        while let task = locked({ isCancelled || fatal != nil ? nil : todo.popLast() }) {
            var attempt = 1
            while true {
                var moved: UInt64 = 0
                do {
                    let conn = try c ?? open()
                    c = conn
                    try isToPhone ? push(conn, task, &moved) : pull(conn, task, &moved)
                    locked { state.filesDone += 1 }
                    break
                } catch {
                    drop(c)
                    c = nil
                    locked { state.bytesDone -= moved }
                    if locked({ isCancelled }) { return }
                    switch error {
                    case PhoneError.refused(let reason):
                        fail(task, reason)
                    case PhoneError.unreachable(let reason):
                        if attempt == 1 {
                            attempt = 2
                            Thread.sleep(forTimeInterval: 1)
                            continue
                        }
                        if (try? Adb.devices().contains { $0.serial == serial && $0.isReady }) == true {
                            fail(task, reason)
                        } else {
                            stop(PhoneError.fatal("The phone was disconnected. Plug it back in and copy again: finished files are skipped."))
                            return
                        }
                    default:
                        stop(error)
                        return
                    }
                    break
                }
            }
        }
    }

    private func stop(_ error: Error) { locked { fatal = fatal ?? error } }

    private func fail(_ task: Task, _ reason: String) {
        locked {
            state.failures.append(((task.local as NSString).lastPathComponent, reason))
            state.bytesTotal -= task.size
        }
    }

    private func moved(_ n: Int, _ count: inout UInt64) throws {
        count += UInt64(n)
        let stop = locked { () -> Bool in
            state.bytesDone += UInt64(n)
            return isCancelled
        }
        if stop { throw PhoneError.cancelled }
    }

    private static func fileError() -> PhoneError {
        errno == ENOSPC || errno == EDQUOT ? .fatal("This Mac ran out of disk space.")
                                           : .refused(String(cString: strerror(errno)))
    }

    private func pull(_ c: Sync, _ task: Task, _ count: inout UInt64) throws {
        let folder = (task.local as NSString).deletingLastPathComponent
        do { try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true) }
        catch { throw PhoneError.refused(error.localizedDescription) }
        // Copy under a temporary name, so a half-copied file never looks complete.
        let part = folder + "/.phonecopy-\(UUID().uuidString.prefix(12)).part"
        let fd = Darwin.open(part, O_WRONLY | O_CREAT | O_EXCL, 0o644)
        if fd < 0 { throw Self.fileError() }
        var finished = false
        defer {
            close(fd)
            if !finished { unlink(part) }
        }
        try c.receive(task.remote) { data in
            var done = 0
            while done < data.count {
                let n = write(fd, data.baseAddress! + done, data.count - done)
                if n < 0 { throw Self.fileError() }
                done += n
            }
            try moved(data.count, &count)
        }
        // Older phones report only the low 32 bits of the size.
        if count != task.size && count & 0xFFFF_FFFF != task.size {
            throw PhoneError.refused("The file changed while it was being copied")
        }
        let time = timeval(tv_sec: Int(task.mtime), tv_usec: 0)
        _ = futimes(fd, [time, time])
        // RENAME_EXCL: never replace a file that appeared in the meantime.
        if renamex_np(part, task.local, UInt32(RENAME_EXCL)) != 0 {
            if errno != ENOTSUP || access(task.local, F_OK) == 0 || rename(part, task.local) != 0 { throw Self.fileError() }
        }
        finished = true
    }

    private func push(_ c: Sync, _ task: Task, _ count: inout UInt64) throws {
        let fd = Darwin.open(task.local, O_RDONLY)
        if fd < 0 { throw Self.fileError() }
        defer { close(fd) }
        try c.store(task.remote, mtime: task.mtime) { space in
            let n = read(fd, space.baseAddress, space.count)
            if n < 0 { throw Self.fileError() }
            if n == 0 && count != task.size { throw PhoneError.refused("The file changed while it was being copied") }
            try moved(n, &count)
            return n
        }
    }
}
