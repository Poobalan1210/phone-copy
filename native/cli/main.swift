// Command-line front end for the copy engine, used by the tests.
//   phonecopy-cli pull <phone folder> <mac folder> [names...]
//   phonecopy-cli push <phone folder> <mac paths...>
// Environment: HIDDEN=1, CANCEL_AFTER=<seconds>, RESERVE=<bytes>

import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
let env = ProcessInfo.processInfo.environment
let args = CommandLine.arguments
if let r = env["RESERVE"].flatMap(UInt64.init) { CopyJob.spaceReserve = r }
let serial = try Adb.devices().first { $0.isReady }!.serial
let folder = Bytes(args[2])
let source: CopyJob.Source
if args[1] == "pull" {
    let names = args.dropFirst(4)
    let items = try Sync(serial).list(folder, v2: Adb.supportsV2(serial)).filter { names.isEmpty || names.contains($0.name) }
    source = .phone(folder: folder, items: items.map { ($0, $0.name) }, dest: args[3])
} else {
    source = .mac(paths: Array(args.dropFirst(3)), folder: folder)
}
let job = CopyJob(serial: serial, source: source, includeHidden: env["HIDDEN"] != nil)
let start = Date()
var cancelledAt: Date?
job.start()
while job.progress.isActive {
    if cancelledAt == nil, let s = env["CANCEL_AFTER"].flatMap(Double.init), Date().timeIntervalSince(start) > s {
        cancelledAt = Date()
        job.cancel()
    }
    usleep(5000)
}
let p = job.progress
let result: [String: Any] = [
    "phase": p.phase.rawValue, "message": p.message, "done": p.filesDone, "skipped": p.skipped,
    "bytes_done": p.bytesDone, "bytes_total": p.bytesTotal, "seconds": p.seconds,
    "failures": p.failures.map { [$0.name, $0.reason] },
    "cancel_seconds": cancelledAt.map { Date().timeIntervalSince($0) } ?? 0,
]
print(String(decoding: try JSONSerialization.data(withJSONObject: result, options: .sortedKeys), as: UTF8.self))
