import AppKit
import Darwin
import Foundation

@MainActor
final class HelperAppDelegate: NSObject, NSApplicationDelegate {
    private let socketPath: String
    private let parentPID: pid_t?
    private let server: HelperIPCServer
    private var parentWatchdogTask: Task<Void, Never>?

    init(socketPath: String, parentPID: pid_t?) {
        self.socketPath = socketPath
        self.parentPID = parentPID
        self.server = HelperIPCServer(socketPath: socketPath)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        HelperFrameStore.cleanupStaleFrames()
        server.start()
        startParentWatchdogIfNeeded()
    }

    func applicationWillTerminate(_ notification: Notification) {
        parentWatchdogTask?.cancel()
        parentWatchdogTask = nil
        server.stop()
    }

    private func startParentWatchdogIfNeeded() {
        guard let parentPID, parentPID > 1 else { return }
        parentWatchdogTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                if Darwin.kill(parentPID, 0) != 0 && errno == ESRCH {
                    await MainActor.run {
                        NSApp.terminate(nil)
                    }
                    return
                }
            }
        }
    }
}

private func parseLaunchArguments() -> (socketPath: String, parentPID: pid_t?) {
    let args = CommandLine.arguments
    var socketPath = HelperIPCConstants.defaultSocketPath
    var parentPID: pid_t?

    var index = 1
    while index < args.count {
        let arg = args[index]
        if arg == "--socket", index + 1 < args.count {
            socketPath = args[index + 1]
            index += 2
        } else if arg == "--parent-pid", index + 1 < args.count {
            if let parsed = Int32(args[index + 1]), parsed > 1 {
                parentPID = parsed
            }
            index += 2
        } else {
            index += 1
        }
    }
    return (socketPath, parentPID)
}

signal(SIGPIPE, SIG_IGN)
let launchOptions = parseLaunchArguments()
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = HelperAppDelegate(
    socketPath: launchOptions.socketPath,
    parentPID: launchOptions.parentPID
)
app.delegate = delegate
app.run()
