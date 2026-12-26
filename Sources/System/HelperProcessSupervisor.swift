import AppKit
import Darwin
import Foundation

/// Supervises the `JiestHelper.app` companion process that owns macOS TCC permissions
/// (Screen Recording & Accessibility), allowing permission changes to take effect by
/// restarting only `JiestHelper.app` while `Jiest.app` and its permission UI stay open.
public final class HelperProcessSupervisor: @unchecked Sendable {
    public static let shared = HelperProcessSupervisor()

    private let lifecycleLock = NSLock()
    private let socketPath: String
    private var isShuttingDown = false
    private var launchedHelperPID: pid_t?
    private var cachedStatus = PermissionStatus(screenRecordingGranted: false, accessibilityGranted: false)

    public init(socketPath: String = HelperIPCConstants.defaultSocketPath) {
        self.socketPath = socketPath
    }

    /// Resolves the embedded `JiestHelper.app` bundle URL inside `Jiest.app/Contents/Helpers/`,
    /// falling back to a sibling build product during Xcode Debug runs.
    public var embeddedHelperAppBundleURL: URL? {
        let embedded = Bundle.main.bundleURL
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("Helpers", isDirectory: true)
            .appendingPathComponent(HelperIPCConstants.helperAppName, isDirectory: true)
        if FileManager.default.fileExists(atPath: embedded.path) {
            return embedded
        }

        let sibling = Bundle.main.bundleURL
            .deletingLastPathComponent()
            .appendingPathComponent(HelperIPCConstants.helperAppName, isDirectory: true)
        if FileManager.default.fileExists(atPath: sibling.path) {
            return sibling
        }
        return nil
    }

    /// Standalone install location outside `Jiest.app` (mirroring Codex's standalone
    /// `~/.codex/computer-use/Codex Computer Use.app` layout) so macOS TCC never walks up
    /// an enclosing `.app` bundle path and attributes permissions to `Jiest.app`.
    public static var standaloneHelperAppBundleURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
        return appSupport
            .appendingPathComponent("Jiest", isDirectory: true)
            .appendingPathComponent("Helper", isDirectory: true)
            .appendingPathComponent(HelperIPCConstants.helperAppName, isDirectory: true)
    }

    /// Resolves the active `JiestHelper.app` bundle URL, syncing the embedded bundle to the
    /// standalone user directory when available.
    public var helperAppBundleURL: URL? {
        guard let embedded = embeddedHelperAppBundleURL else { return nil }
        guard !Self.isUnitTestHost else { return embedded }
        return Self.syncStandaloneHelperBundleIfNeeded(from: embedded) ?? embedded
    }

    public var isHelperAvailable: Bool {
        guard !Self.isUnitTestHost else { return false }
        return embeddedHelperAppBundleURL != nil
    }

    /// Returns the URL users should drag into macOS System Settings (the standalone
    /// `JiestHelper.app` bundle when available, otherwise `Bundle.main.bundleURL`).
    public var dragTargetAppURL: URL {
        helperAppBundleURL ?? Bundle.main.bundleURL
    }

    public var lastKnownPermissionStatus: PermissionStatus {
        lifecycleLock.withLock { cachedStatus }
    }

    private static let isUnitTestHost = UIRuntimeEnvironment.isUnitTestHost

    /// Copies the embedded `JiestHelper.app` into `~/Library/Application Support/Jiest/Helper/JiestHelper.app`
    /// only when missing or when its executable, Info.plist, icon assets, or code signature resources
    /// changed, preserving code signatures via `ditto` and keeping TCC grants stable across unchanged builds.
    private static func syncStandaloneHelperBundleIfNeeded(from embeddedURL: URL) -> URL? {
        let destinationURL = standaloneHelperAppBundleURL
        let fm = FileManager.default

        func fileMatches(_ relativeComponents: [String], required: Bool = false) -> Bool {
            let src = relativeComponents.reduce(embeddedURL) { $0.appendingPathComponent($1) }
            let dst = relativeComponents.reduce(destinationURL) { $0.appendingPathComponent($1) }
            let srcExists = fm.fileExists(atPath: src.path)
            let dstExists = fm.fileExists(atPath: dst.path)
            if required && (!srcExists || !dstExists) {
                return false
            }
            if srcExists != dstExists {
                return false
            }
            if !srcExists {
                return true
            }
            guard let srcData = try? Data(contentsOf: src),
                  let dstData = try? Data(contentsOf: dst) else {
                return false
            }
            return srcData == dstData
        }

        if fileMatches(["Contents", "MacOS", HelperIPCConstants.helperExecutableName], required: true),
           fileMatches(["Contents", "Info.plist"], required: true),
           fileMatches(["Contents", "_CodeSignature", "CodeResources"]),
           fileMatches(["Contents", "Resources", "AppIcon.icns"]),
           fileMatches(["Contents", "Resources", "Assets.car"]) {
            return destinationURL
        }

        do {
            try fm.createDirectory(
                at: destinationURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let stagingURL = destinationURL
                .deletingLastPathComponent()
                .appendingPathComponent(".\(HelperIPCConstants.helperAppName).staging-\(UUID().uuidString)", isDirectory: true)
            defer {
                try? fm.removeItem(at: stagingURL)
            }

            let ditto = Process()
            ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
            ditto.arguments = [embeddedURL.path, stagingURL.path]
            ditto.standardOutput = FileHandle.nullDevice
            ditto.standardError = FileHandle.nullDevice
            try ditto.run()
            ditto.waitUntilExit()
            guard ditto.terminationStatus == 0 else {
                return nil
            }

            if fm.fileExists(atPath: destinationURL.path) {
                try fm.removeItem(at: destinationURL)
            }
            try fm.moveItem(at: stagingURL, to: destinationURL)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: destinationURL.path)
            refreshLaunchServicesRegistration(for: destinationURL)
            return destinationURL
        } catch {
            BSLog.system.error("Failed to sync standalone JiestHelper.app: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    private static func refreshLaunchServicesRegistration(for bundleURL: URL) {
        let lsregisterPath = "/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister"
        guard FileManager.default.isExecutableFile(atPath: lsregisterPath) else { return }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: lsregisterPath)
        process.arguments = ["-f", bundleURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try? process.run()
        process.waitUntilExit()
    }

    // MARK: - Lifecycle Management

    @discardableResult
    public func ensureRunning() -> Bool {
        guard isHelperAvailable else { return false }
        if pingRaw(timeoutSeconds: 0.4) != nil {
            return true
        }
        return launchHelperIfNeeded()
    }

    /// Cleanly terminates `JiestHelper.app` and launches a fresh instance so newly toggled
    /// macOS Screen Recording permissions take effect immediately without restarting `Jiest.app`.
    public func restartHelper() -> Bool {
        guard isHelperAvailable else { return false }
        terminateHelper()
        return launchHelperIfNeeded()
    }

    public func restartHelperAndCheckPermissions() async -> PermissionStatus {
        guard isHelperAvailable else {
            return PermissionStatus(screenRecordingGranted: false, accessibilityGranted: false)
        }
        return await Task.detached(priority: .userInitiated) { [self] in
            _ = self.restartHelper()
            return self.checkPermissionsSync()
        }.value
    }

    func shutdown() {
        // A queued warmup or IPC retry must not relaunch the helper during app exit.
        lifecycleLock.withLock { isShuttingDown = true }
        terminateHelper()
    }

    public func terminateHelper() {
        guard !Self.isUnitTestHost else { return }
        lifecycleLock.lock()
        let trackedPID = launchedHelperPID
        launchedHelperPID = nil
        lifecycleLock.unlock()

        // Try graceful shutdown first
        _ = sendRaw(.shutdown, timeoutSeconds: 0.4)

        // Unload LaunchAgent if managed by launchd so no stale job remains.
        Self.bootoutLaunchAgent(removePlist: true)

        var targetPIDs = Set<pid_t>()
        if let trackedPID, trackedPID > 1 {
            targetPIDs.insert(trackedPID)
        }
        let runningHelpers = NSRunningApplication.runningApplications(
            withBundleIdentifier: HelperIPCConstants.helperBundleIdentifier
        )
        for app in runningHelpers {
            if app.processIdentifier > 1 {
                targetPIDs.insert(app.processIdentifier)
            }
            app.terminate()
        }

        // Wait up to 800ms for clean exit, then force terminate if needed.
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            let alive = targetPIDs.contains { Darwin.kill($0, 0) == 0 }
            if !alive { break }
            Thread.sleep(forTimeInterval: 0.04)
        }
        for pid in targetPIDs where Darwin.kill(pid, 0) == 0 {
            Darwin.kill(pid, SIGKILL)
        }
        unlink(socketPath)
    }

    private func launchHelperIfNeeded() -> Bool {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        guard !isShuttingDown else { return false }

        if let status = pingRaw(timeoutSeconds: 0.35) {
            cachedStatus = PermissionStatus(
                screenRecordingGranted: status.screenRecordingGranted,
                accessibilityGranted: status.accessibilityGranted
            )
            launchedHelperPID = status.pid
            return true
        }

        guard let helperBundle = helperAppBundleURL else {
            return false
        }

        // Clean any stale helper instance bound to the same socket before launchd starts a fresh one.
        let runningHelpers = NSRunningApplication.runningApplications(
            withBundleIdentifier: HelperIPCConstants.helperBundleIdentifier
        )
        for app in runningHelpers {
            app.forceTerminate()
        }
        unlink(socketPath)

        let executableURL = helperBundle
            .appendingPathComponent("Contents", isDirectory: true)
            .appendingPathComponent("MacOS", isDirectory: true)
            .appendingPathComponent(HelperIPCConstants.helperExecutableName)

        guard FileManager.default.isExecutableFile(atPath: executableURL.path) else {
            return false
        }

        let parentPID = ProcessInfo.processInfo.processIdentifier
        let args = ["--socket", socketPath, "--parent-pid", String(parentPID)]

        // Primary launch path: launch standalone `JiestHelper.app` via per-user `launchd`
        // LaunchAgent (`launchctl bootstrap` + `launchctl kickstart -k`).
        // Because `launchd` (PID 1) spawns the standalone `JiestHelper.app` directly in the user's
        // Aqua session, `Jiest.app` is completely absent from both the bundle hierarchy and the
        // process / TCC responsibility chain, so macOS `tccd` attributes Screen Recording and
        // Accessibility strictly to `com.jiest.helper`.
        let launchedViaLaunchd = Self.launchViaLaunchAgent(
            executablePath: executableURL.path,
            arguments: args
        )

        if !launchedViaLaunchd {
            BSLog.system.warning("LaunchAgent launch failed for JiestHelper; falling back to NSWorkspace.")
            let config = NSWorkspace.OpenConfiguration()
            config.activates = false
            config.hides = true
            config.createsNewApplicationInstance = true
            config.arguments = args

            let launchSemaphore = DispatchSemaphore(value: 0)
            let launchPIDBox = LockedValue<pid_t?>(nil)

            NSWorkspace.shared.openApplication(at: helperBundle, configuration: config) { runningApp, _ in
                launchPIDBox.set(runningApp?.processIdentifier)
                launchSemaphore.signal()
            }
            _ = launchSemaphore.wait(timeout: .now() + 2.5)
            if let pid = launchPIDBox.get() {
                launchedHelperPID = pid
            }
        }

        // Wait up to 2.5s for the helper's Unix Domain Socket to begin accepting connections.
        let deadline = Date().addingTimeInterval(2.5)
        while Date() < deadline {
            if let status = pingRaw(timeoutSeconds: 0.3) {
                launchedHelperPID = status.pid
                cachedStatus = PermissionStatus(
                    screenRecordingGranted: status.screenRecordingGranted,
                    accessibilityGranted: status.accessibilityGranted
                )
                return true
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    // MARK: - LaunchAgent (`launchd`) Process Isolation for Independent TCC Attribution

    private static var launchAgentLabel: String {
        HelperIPCConstants.helperBundleIdentifier
    }

    private static var launchAgentDomain: String {
        "gui/\(getuid())"
    }

    private static var launchAgentServiceTarget: String {
        "\(launchAgentDomain)/\(launchAgentLabel)"
    }

    private static var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist", isDirectory: false)
    }

    private static func launchViaLaunchAgent(executablePath: String, arguments: [String]) -> Bool {
        let plistURL = launchAgentPlistURL
        do {
            try FileManager.default.createDirectory(
                at: plistURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": [executablePath] + arguments,
                "AssociatedBundleIdentifiers": [launchAgentLabel],
                "ProcessType": "Interactive",
                "LimitLoadToSessionType": "Aqua",
                "RunAtLoad": false,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(
                fromPropertyList: plist,
                format: .xml,
                options: 0
            )
            try data.write(to: plistURL, options: .atomic)
        } catch {
            BSLog.system.error("Failed to write JiestHelper LaunchAgent plist: \(error.localizedDescription, privacy: .public)")
            return false
        }

        // Unload any prior definition and wait briefly for launchd's async teardown to finish;
        // calling `bootstrap` immediately after `bootout` can otherwise fail with EIO (5) or EINPROGRESS (36).
        _ = runLaunchctl(["bootout", launchAgentServiceTarget])
        let unloadDeadline = Date().addingTimeInterval(0.6)
        while Date() < unloadDeadline {
            if runLaunchctl(["print", launchAgentServiceTarget]) != 0 {
                break
            }
            Thread.sleep(forTimeInterval: 0.05)
        }

        var bootstrapExit: Int32 = -1
        for attempt in 0..<6 {
            bootstrapExit = runLaunchctl(["bootstrap", launchAgentDomain, plistURL.path])
            if bootstrapExit == 0 || bootstrapExit == 37 {
                break
            }
            // Retry transient EIO (5) / EINPROGRESS (36) while launchd finishes prior bootout.
            if bootstrapExit == 5 || bootstrapExit == 36, attempt < 5 {
                Thread.sleep(forTimeInterval: 0.1)
                continue
            }
            break
        }
        guard bootstrapExit == 0 || bootstrapExit == 37 else {
            BSLog.system.error("launchctl bootstrap failed for \(launchAgentServiceTarget, privacy: .public) with exit code \(bootstrapExit)")
            return false
        }

        var kickstartExit = runLaunchctl(["kickstart", "-k", launchAgentServiceTarget])
        if kickstartExit != 0 {
            Thread.sleep(forTimeInterval: 0.1)
            kickstartExit = runLaunchctl(["kickstart", "-k", launchAgentServiceTarget])
        }
        if kickstartExit != 0 {
            BSLog.system.error("launchctl kickstart failed for \(launchAgentServiceTarget, privacy: .public) with exit code \(kickstartExit)")
            return false
        }
        return true
    }

    private static func bootoutLaunchAgent(removePlist: Bool) {
        _ = runLaunchctl(["bootout", launchAgentServiceTarget])
        if removePlist {
            try? FileManager.default.removeItem(at: launchAgentPlistURL)
        }
    }

    @discardableResult
    private static func runLaunchctl(_ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus
        } catch {
            return -1
        }
    }

    // MARK: - High-Level Typed IPC APIs

    public func checkPermissionsSync() -> PermissionStatus {
        // sendSync already launches on a missing connection. A separate ping repeats both checks.
        guard isHelperAvailable,
              let resp = sendSync(.checkPermissions, timeoutSeconds: 1.5),
              resp.ok,
              case .permissions(let dto) = resp.payload else {
            return lifecycleLock.withLock { cachedStatus }
        }
        let status = PermissionStatus(
            screenRecordingGranted: dto.screenRecordingGranted,
            accessibilityGranted: dto.accessibilityGranted
        )
        lifecycleLock.withLock {
            cachedStatus = status
            launchedHelperPID = dto.pid
        }
        return status
    }

    public func checkPermissions() async -> PermissionStatus {
        await Task.detached(priority: .userInitiated) { [self] in
            self.checkPermissionsSync()
        }.value
    }

    public func requestScreenRecordingSync() -> Bool {
        guard ensureRunning(),
              let resp = sendSync(.requestScreenRecording, timeoutSeconds: 5.0),
              resp.ok,
              case .bool(let granted) = resp.payload else {
            return false
        }
        lifecycleLock.withLock {
            cachedStatus = PermissionStatus(
                screenRecordingGranted: granted,
                accessibilityGranted: cachedStatus.accessibilityGranted
            )
        }
        return granted
    }

    public func requestAccessibilitySync(prompt: Bool) -> Bool {
        guard ensureRunning(),
              let resp = sendSync(.requestAccessibility(prompt: prompt), timeoutSeconds: 5.0),
              resp.ok,
              case .bool(let granted) = resp.payload else {
            return false
        }
        lifecycleLock.withLock {
            cachedStatus = PermissionStatus(
                screenRecordingGranted: cachedStatus.screenRecordingGranted,
                accessibilityGranted: granted
            )
        }
        return granted
    }

    /// A missing reply does not mean a wheel event was not delivered. Never replay it.
    func sendScrollEvent(at point: CGPoint, deltaPixelsX: Int32, deltaPixelsY: Int32) async -> Bool {
        guard !Task.isCancelled else { return false }
        let command = HelperIPCCommand.postScrollWheel(
            quartzPoint: HelperPointDTO(point), deltaPixelsX: deltaPixelsX, deltaPixelsY: deltaPixelsY,
            moveCursorFirst: deltaPixelsX == 0
        )
        let request = Task.detached(priority: .userInitiated) { [self] in
            guard !Task.isCancelled, let response = sendRaw(command, timeoutSeconds: 2),
                  response.ok, case .bool(let delivered) = response.payload else { return false }
            return delivered
        }
        return await withTaskCancellationHandler {
            await request.value
        } onCancel: {
            request.cancel()
        }
    }

    /// A transport retry must not restart the process that owns a pending recording.
    func sendRecordingCommand(_ command: HelperIPCCommand, timeoutSeconds: TimeInterval) async throws -> HelperIPCResponse {
        try await Task.detached(priority: .userInitiated) { [self] in
            if case .recordingBegin = command, !ensureRunning() {
                throw JiestError.recordingFailed(L10n.tr("recording.error.disconnected"))
            }
            guard let response = sendRaw(command, timeoutSeconds: timeoutSeconds) else {
                throw JiestError.recordingFailed(L10n.tr("recording.error.disconnected"))
            }
            return response
        }.value
    }

    public func sendAsync(_ command: HelperIPCCommand, timeoutSeconds: TimeInterval = 15.0) async throws -> HelperIPCResponse {
        try await Task.detached(priority: .userInitiated) { [self] in
            guard self.ensureRunning() else {
                throw JiestError.captureFailed("JiestHelper is unavailable.")
            }
            if let resp = self.sendSync(command, timeoutSeconds: timeoutSeconds) {
                return resp
            }
            // Retry once after restarting helper in case it was killed by macOS during TCC change.
            guard self.restartHelper(),
                  let retryResp = self.sendSync(command, timeoutSeconds: timeoutSeconds) else {
                throw JiestError.captureFailed("Failed to communicate with JiestHelper.")
            }
            return retryResp
        }.value
    }

    public func sendSync(_ command: HelperIPCCommand, timeoutSeconds: TimeInterval = 5.0) -> HelperIPCResponse? {
        if let resp = sendRaw(command, timeoutSeconds: timeoutSeconds) {
            return resp
        }
        guard launchHelperIfNeeded() else { return nil }
        return sendRaw(command, timeoutSeconds: timeoutSeconds)
    }

    // MARK: - Low-Level Unix Domain Socket Client

    private func pingRaw(timeoutSeconds: TimeInterval) -> HelperPermissionStatusDTO? {
        guard let resp = sendRaw(.ping, timeoutSeconds: timeoutSeconds),
              resp.ok,
              case .permissions(let dto) = resp.payload else {
            return nil
        }
        return dto
    }

    private func sendRaw(_ command: HelperIPCCommand, timeoutSeconds: TimeInterval) -> HelperIPCResponse? {
        guard !Self.isUnitTestHost else { return nil }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }

        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval()
        let wholeSec = Int(timeoutSeconds)
        let microSec = Int32((timeoutSeconds - Double(wholeSec)) * 1_000_000)
        tv.tv_sec = wholeSec
        tv.tv_usec = microSec
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8CString)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count <= maxLen else { return nil }
        withUnsafeMutablePointer(to: &addr.sun_path) { sunPathPtr in
            sunPathPtr.withMemoryRebound(to: CChar.self, capacity: maxLen) { dst in
                for i in 0..<pathBytes.count {
                    dst[i] = pathBytes[i]
                }
            }
        }

        let connectResult = withUnsafePointer(to: &addr) { ptr -> Int32 in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard connectResult == 0 else { return nil }

        let request = HelperIPCRequest(command: command)
        if case .postScrollWheel = command, Task.isCancelled { return nil }
        guard let reqData = try? JSONEncoder().encode(request),
              HelperSocketFraming.writePacket(reqData, to: fd),
              let respData = HelperSocketFraming.readPacket(from: fd),
              let response = try? JSONDecoder().decode(HelperIPCResponse.self, from: respData) else {
            return nil
        }
        return response
    }
}

private final class LockedValue<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) {
        self.value = value
    }

    func set(_ newValue: T) {
        lock.lock()
        value = newValue
        lock.unlock()
    }

    func get() -> T {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
