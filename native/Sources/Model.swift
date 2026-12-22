// Everything the window shows, and what its buttons do. Used on the main thread only.

import AppKit
import SwiftUI

struct Place: Identifiable, Hashable {
    let title, icon: String
    let path: Bytes
    var id: Bytes { path }
}

enum SortKey: String { case name, size, modified }

func plural(_ n: Int, _ word: String) -> String { "\(n.formatted()) \(word)\(n == 1 ? "" : "s")" }

func duration(_ seconds: Double) -> String {
    let s = Int(min(max(seconds, 0), 1e7))
    if s < 60 { return "\(s) s" }
    if s < 3600 { return "\(s / 60) min \(s % 60) s" }
    return "\(s / 3600) h \(s % 3600 / 60) min"
}

@MainActor
final class Model: ObservableObject {
    @Published var devices: [Device] = []
    @Published var serial: String?
    @Published var help: String? = "Looking for your phone…"
    @Published var places: [Place] = []
    @Published var path: Bytes?
    @Published var rows: [Entry] = []
    @Published var selection: Set<Entry> = []
    @Published var showHidden = false { didSet { refreshRows() } }
    @Published var sortKey = SortKey.modified
    @Published var ascending = false
    @Published var grid = UserDefaults.standard.bool(forKey: "grid") {
        didSet { UserDefaults.standard.set(grid, forKey: "grid") }
    }
    @Published var dest = Model.savedDest()
    @Published var freeSpace = ""
    @Published var status = ""
    @Published var fraction = 0.0
    @Published var job: CopyJob?
    @Published var alert: String?

    private var entries: [Entry] = []
    private var v2 = true
    private var loadID = 0
    private var waiting: [(job: CopyJob, done: (CopyJob.Progress) -> Void)] = []
    private var jobDone: (CopyJob.Progress) -> Void = { _ in }
    private var samples: [(time: Date, bytes: UInt64)] = []
    private var promises: [(folder: Bytes, entry: Entry, url: URL, done: (Error?) -> Void)] = []

    init() {
        updateFreeSpace()
        watchDevices()
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private func background<T>(_ work: @escaping () throws -> T, _ done: @escaping @MainActor (Result<T, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result(catching: work)
            DispatchQueue.main.async { done(result) }
        }
    }

    // MARK: - Phone

    private func watchDevices() {
        Thread.detachNewThread { [weak self] in
            var last: ([Device], String?)?
            while true {
                var now: ([Device], String?)
                do {
                    if let found = try? Adb.devices() {
                        now = (found, nil)
                    } else {
                        try Adb.startServer()
                        now = (try Adb.devices(), nil)
                    }
                } catch { now = ([], error.localizedDescription) }
                if last == nil || last! != now {
                    last = now
                    let (devices, problem) = now
                    DispatchQueue.main.async { self?.devicesChanged(devices, problem) }
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
    }

    private func devicesChanged(_ found: [Device], _ problem: String?) {
        devices = found
        if found.contains(where: { $0.serial == serial && $0.isReady }) { return }
        use(found.first(where: \.isReady) ?? found.first, problem)
    }

    func choose(_ serial: String) { use(devices.first { $0.serial == serial }, nil) }

    private func use(_ device: Device?, _ problem: String?) {
        serial = nil
        path = nil
        places = []
        entries = []
        loadID += 1
        refreshRows()
        guard let device else {
            help = problem ?? """
                Connect your phone

                1.  Plug the phone into this Mac with a USB cable that carries data.
                2.  On the phone, open Settings → About phone and tap “Build number” 7 times.
                3.  Open Settings → System → Developer options and turn on “USB debugging”.
                4.  Unlock the phone and tap Allow when it asks about this computer.

                The phone appears here by itself. Steps 2 and 3 are only needed once.
                """
            return
        }
        guard device.isReady else {
            help = device.state.hasPrefix("unauth") || device.state == "authorizing"
                ? "Allow this Mac on your phone\n\nUnlock the phone and tap Allow on the “Allow USB debugging?” message.\n\nNo message? Unplug the cable and plug it in again."
                : "The phone is not responding\n\nUnlock it, then unplug the cable and plug it in again."
            return
        }
        let id = device.serial
        serial = id
        help = "Opening your phone…"
        background({ try Model.findPlaces(id) }) { result in
            guard self.serial == id else { return }
            switch result {
            case .success(let (v2, places)):
                self.v2 = v2
                self.places = places
                self.help = nil
                self.load((places.first { $0.title == "Camera" } ?? places.first)?.path ?? Bytes("/sdcard"))
            case .failure(let error):
                self.serial = nil
                self.help = "Couldn’t open the phone\n\n\(error.localizedDescription)\n\nUnplug it and plug it in again."
            }
        }
    }

    private nonisolated static func findPlaces(_ serial: String) throws -> (Bool, [Place]) {
        let known = [
            ("Internal storage", "internaldrive", "/sdcard"),
            ("Camera", "camera", "/sdcard/DCIM/Camera"),
            ("Screenshots", "camera.viewfinder", "/sdcard/Pictures/Screenshots"),
            ("Screenshots", "camera.viewfinder", "/sdcard/DCIM/Screenshots"),
            ("Pictures", "photo", "/sdcard/Pictures"),
            ("Movies", "film", "/sdcard/Movies"),
            ("Downloads", "arrow.down.circle", "/sdcard/Download"),
            ("Documents", "doc", "/sdcard/Documents"),
            ("Music", "music.note", "/sdcard/Music"),
            ("Recordings", "waveform", "/sdcard/Recordings"),
            ("WhatsApp", "message", "/sdcard/Android/media/com.whatsapp/WhatsApp/Media"),
            ("WhatsApp", "message", "/sdcard/WhatsApp/Media"),
        ]
        let v2 = try Adb.supportsV2(serial)
        let sync = try Sync(serial)
        var places = try known.filter { try sync.exists(Bytes($0.2)) }
            .map { Place(title: $0.0, icon: $0.1, path: Bytes($0.2)) }
        // "sdcard0" and the like are old names for internal storage.
        let cards = try sync.list(Bytes("/storage"), v2: v2)
            .filter { !["emulated", "self"].contains($0.name) && !$0.name.hasPrefix("sdcard") }
            .map { Place(title: "SD card \($0.name)", icon: "sdcard", path: Bytes("/storage").appending($0.raw)) }
        places.insert(contentsOf: cards, at: min(1, places.count))
        return (v2, places)
    }

    // MARK: - Browsing

    func load(_ folder: Bytes) {
        guard let serial else { return }
        if folder != path {
            entries = []
            path = folder
            refreshRows()
        }
        loadID += 1
        let id = loadID, v2 = v2
        background({ try Sync(serial).list(folder, v2: v2) }) { result in
            guard id == self.loadID else { return }
            switch result {
            case .success(let found):
                self.entries = found.filter { $0.isFolder || $0.isFile }
                self.refreshRows()
            case .failure(let error):
                self.alert = "Couldn’t open this folder: \(error.localizedDescription)"
            }
        }
    }

    func reload() { if let path { load(path) } }

    func open(_ entry: Entry) {
        if entry.isFolder, let path { load(path.appending(entry.raw)) }
    }

    var parent: Bytes? {
        guard let path, !places.contains(where: { $0.path == path && ($0.icon == "internaldrive" || $0.icon == "sdcard") }),
              let slash = path.lastIndex(of: UInt8(ascii: "/")), slash > 0 else { return nil }
        return Bytes(path[..<slash])
    }

    func goUp() { if let parent { load(parent) } }

    var title: String {
        guard let path else { return "Phone Copy" }
        return places.first { $0.path == path }?.title ?? path.text.components(separatedBy: "/").last ?? ""
    }

    var trail: String {
        guard let path = path?.text else { return "" }
        let shown = path.hasPrefix("/sdcard") ? "Internal storage" + path.dropFirst(7) : "SD card" + path.dropFirst(8)
        return shown.replacingOccurrences(of: "/", with: " › ")
    }

    func sort(by key: SortKey, ascending: Bool) {
        sortKey = key
        self.ascending = ascending
        refreshRows()
    }

    private func refreshRows() {
        let shown = entries.filter { showHidden || !$0.isHidden }
        func byName(_ a: Entry, _ b: Entry) -> Bool { a.name.localizedStandardCompare(b.name) == .orderedAscending }
        var folders = shown.filter(\.isFolder).sorted(by: byName)
        var files = shown.filter(\.isFile)
        switch sortKey {
        case .name: files.sort(by: byName)
        case .size: files.sort { $0.size < $1.size }
        case .modified: files.sort { $0.mtime < $1.mtime }
        }
        if !ascending {
            files.reverse()
            if sortKey == .name { folders.reverse() }
        }
        let new = folders + files
        if new != rows { rows = new }
        let kept = selection.intersection(new)
        if kept != selection { selection = kept }
    }

    // MARK: - Save folder

    private static func savedDest() -> String {
        if let saved = UserDefaults.standard.string(forKey: "dest"), FileManager.default.fileExists(atPath: saved) {
            return saved
        }
        return NSHomeDirectory() + "/Downloads/Phone"
    }

    func chooseDest() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        dest = url.path
        UserDefaults.standard.set(dest, forKey: "dest")
        updateFreeSpace()
    }

    func showDest() {
        try? FileManager.default.createDirectory(atPath: dest, withIntermediateDirectories: true)
        NSWorkspace.shared.open(URL(fileURLWithPath: dest))
    }

    private func updateFreeSpace() {
        var folder = dest
        while !FileManager.default.fileExists(atPath: folder) { folder = (folder as NSString).deletingLastPathComponent }
        let free = try? FileManager.default.attributesOfFileSystem(forPath: folder)[.systemFreeSize] as? NSNumber
        freeSpace = free.map { "\(human($0.uint64Value)) free" } ?? ""
    }

    // MARK: - Copying

    func copySelection() {
        guard let path, !selection.isEmpty else { return }
        copy(rows.filter(selection.contains).map { ($0, $0.name) }, from: path, to: dest)
    }

    private func copy(_ items: [(entry: Entry, localName: String)], from folder: Bytes, to dest: String,
                      done: @escaping (CopyJob.Progress) -> Void = { _ in }) {
        guard let serial else { return done(CopyJob.Progress(phase: .failed, message: "No phone connected")) }
        enqueue(CopyJob(serial: serial, source: .phone(folder: folder, items: items, dest: dest), includeHidden: showHidden), done)
    }

    func chooseFilesToSend() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Copy to Phone"
        panel.message = "Copies into “\(title)” on the phone"
        if panel.runModal() == .OK { send(panel.urls) }
    }

    func send(_ urls: [URL]) {
        guard let serial, let path, !urls.isEmpty else { return }
        enqueue(CopyJob(serial: serial, source: .mac(paths: urls.map(\.path), folder: path), includeHidden: showHidden)) { _ in
            self.reload()
        }
    }

    /// Files dragged out to Finder arrive one by one; copy those that belong together as one job.
    func promise(_ entry: Entry, in folder: Bytes, to url: URL, done: @escaping (Error?) -> Void) {
        promises.append((folder, entry, url, done))
        if promises.count > 1 { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            let all = self.promises
            self.promises = []
            let groups = Dictionary(grouping: all) { $0.folder + [0] + Bytes($0.url.deletingLastPathComponent().path) }
            for group in groups.values {
                self.copy(group.map { ($0.entry, $0.url.lastPathComponent) }, from: group[0].folder,
                          to: group[0].url.deletingLastPathComponent().path) { p in
                    let error = p.phase == .done ? nil : CocoaError(.userCancelled)
                    group.forEach { $0.done(error) }
                }
            }
        }
    }

    private func enqueue(_ new: CopyJob, _ done: @escaping (CopyJob.Progress) -> Void) {
        waiting.append((new, done))
        startNext()
    }

    private func startNext() {
        guard job == nil, !waiting.isEmpty else { return }
        let next = waiting.removeFirst()
        jobDone = next.done
        samples = []
        fraction = 0
        status = "Looking through folders…"
        job = next.job
        next.job.start()
    }

    func cancel() {
        let dropped = waiting
        waiting = []
        dropped.forEach { $0.done(CopyJob.Progress(phase: .cancelled)) }
        job?.cancel()
    }

    private func tick() {
        guard let job else { return }
        let p = job.progress
        if !p.isActive { return finish(job, p) }
        var text: String
        if p.phase == .scanning {
            text = "Looking through folders… \(plural(p.found, "file")) found"
        } else {
            let now = Date()
            samples.append((now, p.bytesDone))
            while samples.count > 2 && now.timeIntervalSince(samples[0].time) > 4 { samples.removeFirst() }
            let span = now.timeIntervalSince(samples[0].time)
            let speed = span > 0.5 && p.bytesDone > samples[0].bytes ? Double(p.bytesDone - samples[0].bytes) / span : 0
            fraction = p.bytesTotal > 0 ? min(1, Double(p.bytesDone) / Double(p.bytesTotal)) : 0
            text = "\(job.isToPhone ? "To phone" : "To Mac"):  \(p.filesDone.formatted()) of \(plural(p.filesTotal, "file"))  ·  "
                + "\(human(p.bytesDone)) of \(human(p.bytesTotal))"
            if speed > 0 {
                let left = Double(p.bytesTotal - min(p.bytesDone, p.bytesTotal)) / speed
                text += "  ·  \(human(UInt64(speed)))/s  ·  \(duration(left)) left"
            }
        }
        if !waiting.isEmpty { text += "  ·  \(waiting.count) more waiting" }
        status = text
    }

    private func finish(_ finished: CopyJob, _ p: CopyJob.Progress) {
        job = nil
        updateFreeSpace()
        let place = finished.isToPhone ? "the phone" : "the Mac"
        var text = "\(plural(p.filesDone, "file")) copied to \(place)"
        switch p.phase {
        case .done:
            fraction = 1
            if p.filesDone > 0 {
                text += ": \(human(p.bytesDone)) in \(duration(p.seconds))"
                if p.seconds >= 1 { text += " (\(human(UInt64(Double(p.bytesDone) / p.seconds)))/s)" }
            }
            if p.skipped > 0 { text += ". \(p.skipped.formatted()) already there" }
            if !p.failures.isEmpty { text += ". \(p.failures.count.formatted()) failed" }
        case .cancelled: text = "Cancelled. \(text). Copy again to continue."
        default: text = "Stopped. \(text)."
        }
        status = text
        if p.phase == .failed {
            alert = p.message
        } else if p.phase == .done && !p.failures.isEmpty {
            var lines = p.failures.prefix(10).map { "\($0.name): \($0.reason)" }
            if p.failures.count > 10 { lines.append("…and \((p.failures.count - 10).formatted()) more") }
            alert = "\(plural(p.failures.count, "file")) couldn’t be copied\n\n" + lines.joined(separator: "\n")
        }
        jobDone(p)
        startNext()
    }

    var summary: String {
        if selection.isEmpty { return plural(rows.count, "item") }
        let files = selection.filter(\.isFile)
        var parts: [String] = []
        if selection.count > files.count { parts.append(plural(selection.count - files.count, "folder")) }
        if !files.isEmpty { parts.append("\(plural(files.count, "file")) (\(human(files.reduce(0) { $0 + $1.size })))") }
        return parts.joined(separator: " and ") + " selected"
    }
}
