// swift scripts/hanlp/startup.swift /Applications/Jiest.app [--quit-after]
import AppKit
import Darwin
import Foundation

func usage(_ pid: pid_t) throws -> [String: UInt64] {
    var info = rusage_info_v4()
    let result = withUnsafeMutablePointer(to: &info) { ptr in
        ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
            proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
        }
    }
    guard result == 0 else { throw CocoaError(.executableNotLoadable) }
    return ["physical_footprint": info.ri_phys_footprint, "rss": info.ri_resident_size,
            "peak_physical_footprint": info.ri_lifetime_max_phys_footprint]
}

let arguments = CommandLine.arguments
guard arguments.count >= 2,
      NSRunningApplication.runningApplications(withBundleIdentifier: "com.jiest.app").isEmpty else {
    FileHandle.standardError.write(Data("Quit Jiest before measuring a fresh launch.\n".utf8))
    exit(1)
}
let url = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
guard Bundle(url: url)?.bundleIdentifier == "com.jiest.app" else { exit(2) }
let config = NSWorkspace.OpenConfiguration()
config.activates = false
let app: NSRunningApplication = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
guard app.bundleURL?.standardizedFileURL == url else { exit(3) }
let pid = app.processIdentifier
let start = DispatchTime.now().uptimeNanoseconds
var samples = [String: [String: UInt64]]()
for second in [0, 2, 10] {
    if second > 0 {
        let target = start + UInt64(second) * 1_000_000_000
        let now = DispatchTime.now().uptimeNanoseconds
        if target > now { try await Task.sleep(nanoseconds: target - now) }
    }
    samples["t\(second)"] = try usage(pid)
    let probe = Process()
    probe.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
    probe.arguments = ["-P", String(pid), "-x", "jiest-ner"]
    probe.standardOutput = FileHandle.nullDevice
    try probe.run()
    probe.waitUntilExit()
    guard probe.terminationStatus == 1 else { exit(4) }
}
let output = try JSONEncoder().encode(samples)
print(String(decoding: output, as: UTF8.self))
if arguments.dropFirst(2).contains("--quit-after") {
    guard app.terminate() else { exit(5) }
    for _ in 0..<100 where !app.isTerminated { try await Task.sleep(nanoseconds: 100_000_000) }
    guard app.isTerminated else { exit(6) }
}
