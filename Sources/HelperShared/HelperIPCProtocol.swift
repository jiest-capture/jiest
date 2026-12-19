import CoreGraphics
import Darwin
import Foundation

// MARK: - Shared Helper IPC Constants & Paths

public enum HelperIPCConstants {
    public static let helperBundleIdentifier = "com.jiest.helper"
    public static let helperAppName = "JiestHelper.app"
    public static let helperExecutableName = "JiestHelper"

    public static var cacheRootDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return caches.appendingPathComponent("com.jiest.app", isDirectory: true)
    }

    public static var defaultSocketPath: String {
        cacheRootDirectory.appendingPathComponent("helper.sock").path
    }

    public static var framesDirectory: URL {
        cacheRootDirectory.appendingPathComponent("helper-frames", isDirectory: true)
    }
}

// MARK: - Geometry & Data Transfer Objects

public struct HelperPointDTO: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ point: CGPoint) {
        self.x = Double(point.x)
        self.y = Double(point.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct HelperRectDTO: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }
}

public struct HelperDisplayDTO: Codable, Sendable, Equatable {
    public let displayID: UInt32
    public let frame: HelperRectDTO
    public let backingScaleFactor: Double
    public let isMain: Bool

    public init(displayID: UInt32, frame: HelperRectDTO, backingScaleFactor: Double, isMain: Bool) {
        self.displayID = displayID
        self.frame = frame
        self.backingScaleFactor = backingScaleFactor
        self.isMain = isMain
    }
}

public struct HelperWindowDTO: Codable, Sendable, Equatable {
    public let windowID: UInt32
    public let title: String
    public let ownerName: String
    public let ownerPID: Int32
    public let bundleIdentifier: String?
    public let frame: HelperRectDTO
    public let layer: Int
    public let isOnScreen: Bool

    public init(
        windowID: UInt32,
        title: String,
        ownerName: String,
        ownerPID: Int32,
        bundleIdentifier: String?,
        frame: HelperRectDTO,
        layer: Int,
        isOnScreen: Bool
    ) {
        self.windowID = windowID
        self.title = title
        self.ownerName = ownerName
        self.ownerPID = ownerPID
        self.bundleIdentifier = bundleIdentifier
        self.frame = frame
        self.layer = layer
        self.isOnScreen = isOnScreen
    }
}

public struct HelperDetectedElementDTO: Codable, Sendable, Equatable {
    public let role: String
    public let subrole: String?
    public let title: String?
    public let screenFrame: HelperRectDTO
    public let ownerPID: Int32
    public let depthFromLeaf: Int

    public init(
        role: String,
        subrole: String?,
        title: String?,
        screenFrame: HelperRectDTO,
        ownerPID: Int32,
        depthFromLeaf: Int
    ) {
        self.role = role
        self.subrole = subrole
        self.title = title
        self.screenFrame = screenFrame
        self.ownerPID = ownerPID
        self.depthFromLeaf = depthFromLeaf
    }
}

public struct HelperFrameFileDTO: Codable, Sendable, Equatable {
    public let path: String
    public let width: Int
    public let height: Int
    public let bytesPerRow: Int

    public init(path: String, width: Int, height: Int, bytesPerRow: Int) {
        self.path = path
        self.width = width
        self.height = height
        self.bytesPerRow = bytesPerRow
    }
}

public struct HelperCapturedDisplayDTO: Codable, Sendable, Equatable {
    public let display: HelperDisplayDTO
    public let frameFile: HelperFrameFileDTO

    public init(display: HelperDisplayDTO, frameFile: HelperFrameFileDTO) {
        self.display = display
        self.frameFile = frameFile
    }
}

public struct HelperCapturedRectDTO: Codable, Sendable, Equatable {
    public let frameFile: HelperFrameFileDTO
    public let scaleFactor: Double
    public let displayID: UInt32?

    public init(frameFile: HelperFrameFileDTO, scaleFactor: Double, displayID: UInt32?) {
        self.frameFile = frameFile
        self.scaleFactor = scaleFactor
        self.displayID = displayID
    }
}

public struct HelperCapturedWindowDTO: Codable, Sendable, Equatable {
    public let frameFile: HelperFrameFileDTO
    public let wallpaperFile: HelperFrameFileDTO?
    public let windowInfo: HelperWindowDTO
    public let scaleFactor: Double
    public let displayID: UInt32?
    public let owningDisplayPixelWidth: Double?
    public let owningDisplayPixelHeight: Double?
    public let isFullscreen: Bool

    public init(
        frameFile: HelperFrameFileDTO,
        wallpaperFile: HelperFrameFileDTO?,
        windowInfo: HelperWindowDTO,
        scaleFactor: Double,
        displayID: UInt32?,
        owningDisplayPixelWidth: Double?,
        owningDisplayPixelHeight: Double?,
        isFullscreen: Bool
    ) {
        self.frameFile = frameFile
        self.wallpaperFile = wallpaperFile
        self.windowInfo = windowInfo
        self.scaleFactor = scaleFactor
        self.displayID = displayID
        self.owningDisplayPixelWidth = owningDisplayPixelWidth
        self.owningDisplayPixelHeight = owningDisplayPixelHeight
        self.isFullscreen = isFullscreen
    }
}

public struct HelperPermissionStatusDTO: Codable, Sendable, Equatable {
    public let pid: Int32
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool

    public init(pid: Int32, screenRecordingGranted: Bool, accessibilityGranted: Bool) {
        self.pid = pid
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
    }
}

public struct HelperRecordingStartRequestDTO: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let target: RecordingTarget
    public let outputPath: String
    public let format: String // "mp4" | "gif"
    public let fps: Int
    public let maxDimension: Int?
    public let showCursor: Bool
    public let captureSystemAudio: Bool
    public let maxDurationSeconds: Int

    public init(
        sessionID: UUID,
        target: RecordingTarget,
        outputPath: String,
        format: String,
        fps: Int,
        maxDimension: Int?,
        showCursor: Bool,
        captureSystemAudio: Bool,
        maxDurationSeconds: Int
    ) {
        self.sessionID = sessionID
        self.target = target
        self.outputPath = outputPath
        self.format = format
        self.fps = fps
        self.maxDimension = maxDimension
        self.showCursor = showCursor
        self.captureSystemAudio = captureSystemAudio
        self.maxDurationSeconds = maxDurationSeconds
    }
}

public struct HelperRecordingStatusDTO: Codable, Sendable, Equatable {
    public let sessionID: UUID
    public let interruption: RecordingInterruption?
    public let isRecording: Bool
    public let isPaused: Bool
    public let frameCount: Int
    public let elapsedSeconds: Double

    public init(sessionID: UUID, interruption: RecordingInterruption?, isRecording: Bool, isPaused: Bool, frameCount: Int, elapsedSeconds: Double) {
        self.sessionID = sessionID
        self.interruption = interruption
        self.isRecording = isRecording
        self.isPaused = isPaused
        self.frameCount = frameCount
        self.elapsedSeconds = elapsedSeconds
    }
}

// MARK: - IPC Request / Response Envelopes

public struct HelperIPCRequest: Codable, Sendable {
    public let id: String
    public let command: HelperIPCCommand

    public init(id: String = UUID().uuidString, command: HelperIPCCommand) {
        self.id = id
        self.command = command
    }
}

public enum HelperIPCCommand: Codable, Sendable {
    case ping
    case checkPermissions
    case requestScreenRecording
    case requestAccessibility(prompt: Bool)
    case availableDisplays
    case availableWindows(excludingSelf: Bool, callerPID: Int32)
    case captureDisplay(
        displayID: UInt32,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcludedWindowIDs: [UInt32]
    )
    case captureAllDisplays(
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcludedWindowIDs: [UInt32]
    )
    case captureScreenRect(
        quartzRect: HelperRectDTO,
        includeCursor: Bool,
        excludeSelfWindows: Bool,
        callerPID: Int32,
        additionalExcludedWindowIDs: [UInt32]
    )
    case captureWindow(
        windowID: UInt32,
        trimShadow: Bool,
        includeWallpaper: Bool,
        wallpaperPaddingPoints: Double,
        includeCursor: Bool
    )
    case captureWallpaperRegion(
        quartzRect: HelperRectDTO,
        scaleFactor: Double
    )
    case postScrollWheel(
        quartzPoint: HelperPointDTO,
        deltaPixelsX: Int32,
        deltaPixelsY: Int32,
        moveCursorFirst: Bool
    )
    case detectAXElementChain(
        appKitPoint: HelperPointDTO,
        primaryDisplayHeight: Double,
        minElementDimension: Double,
        maxChainDepth: Int,
        callerPID: Int32
    )
    case resolveBrowserWebAreaOrigin(ownerPID: Int32)
    case isExternalTextInputFocused
    case isPasswordInputFocused
    case recordingBegin(HelperRecordingStartRequestDTO)
    case recordingConfirm(UUID)
    case recordingStatus(UUID)
    case recordingPause(UUID)
    case recordingResume(UUID)
    case recordingStop(UUID)
    case recordingCancel(UUID)
    case shutdown
}

public struct HelperIPCResponse: Codable, Sendable {
    public let id: String
    public let ok: Bool
    public let errorCode: String?
    public let errorMessage: String?
    public let payload: HelperIPCPayload?

    public init(
        id: String,
        ok: Bool,
        errorCode: String? = nil,
        errorMessage: String? = nil,
        payload: HelperIPCPayload? = nil
    ) {
        self.id = id
        self.ok = ok
        self.errorCode = errorCode
        self.errorMessage = errorMessage
        self.payload = payload
    }
}

public enum HelperIPCPayload: Codable, Sendable {
    case empty
    case bool(Bool)
    case permissions(HelperPermissionStatusDTO)
    case displays([HelperDisplayDTO])
    case windows([HelperWindowDTO])
    case capturedDisplay(HelperCapturedDisplayDTO)
    case capturedDisplays([HelperCapturedDisplayDTO])
    case capturedRect(HelperCapturedRectDTO)
    case capturedWindow(HelperCapturedWindowDTO)
    case optionalFrame(HelperFrameFileDTO?)
    case axElements([HelperDetectedElementDTO])
    case optionalPoint(HelperPointDTO?)
    case recordingStatus(HelperRecordingStatusDTO)
    case recordingSaved(sessionID: UUID, path: String, interruption: RecordingInterruption?)
    case string(String)
}

// MARK: - Shared Raw BGRA Frame File Store (Zero PNG Encode/Decode Overhead)

public enum HelperFrameStore {
    /// Writes a `CGImage` as tightly-packed 32-bit BGRA (`premultipliedFirst + byteOrder32Little`)
    /// into a temporary file under `HelperIPCConstants.framesDirectory`.
    public static func writeFrame(_ image: CGImage) throws -> HelperFrameFileDTO {
        let dir = HelperIPCConstants.framesDirectory
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else {
            throw NSError(domain: "com.jiest.helper.frame", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid image dimensions"])
        }

        let bytesPerRow = width * 4
        let byteCount = bytesPerRow * height
        var data = Data(count: byteCount)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let rendered: Bool = data.withUnsafeMutableBytes { rawBuf in
            guard let baseAddress = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }

        guard rendered else {
            throw NSError(domain: "com.jiest.helper.frame", code: 2, userInfo: [NSLocalizedDescriptionKey: "Failed to rasterize CGImage to BGRA"])
        }

        let fileURL = dir.appendingPathComponent("\(UUID().uuidString).bgra")
        try data.write(to: fileURL, options: .atomic)
        return HelperFrameFileDTO(
            path: fileURL.path,
            width: width,
            height: height,
            bytesPerRow: bytesPerRow
        )
    }

    /// Reads a raw BGRA frame file into a `CGImage` and immediately removes the temporary file.
    public static func consumeFrame(_ dto: HelperFrameFileDTO) -> CGImage? {
        let url = URL(fileURLWithPath: dto.path)
        defer {
            try? FileManager.default.removeItem(at: url)
        }
        guard dto.width > 0, dto.height > 0, dto.bytesPerRow >= dto.width * 4,
              let data = try? Data(contentsOf: url),
              data.count >= dto.bytesPerRow * dto.height else {
            return nil
        }

        guard let provider = CGDataProvider(data: data as CFData) else {
            return nil
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
        return CGImage(
            width: dto.width,
            height: dto.height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: dto.bytesPerRow,
            space: colorSpace,
            bitmapInfo: bitmapInfo,
            provider: provider,
            decode: nil,
            shouldInterpolate: true,
            intent: .defaultIntent
        )
    }

    public static func cleanupStaleFrames(olderThanSeconds: TimeInterval = 300) {
        let dir = HelperIPCConstants.framesDirectory
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }
        let cutoff = Date().addingTimeInterval(-olderThanSeconds)
        for url in urls {
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mod < cutoff {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }
}

// MARK: - Length-Prefixed Unix Domain Socket Framing

public enum HelperSocketFraming {
    public static let maxMessageBytes = 16 * 1024 * 1024

    public static func writePacket(_ data: Data, to fd: Int32) -> Bool {
        var length = UInt32(data.count).bigEndian
        let headerSent = withUnsafeBytes(of: &length) { ptr -> Bool in
            writeAll(ptr.baseAddress!, count: 4, to: fd)
        }
        guard headerSent else { return false }
        return data.withUnsafeBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return true }
            return writeAll(base, count: data.count, to: fd)
        }
    }

    public static func readPacket(from fd: Int32) -> Data? {
        var lengthBE: UInt32 = 0
        let gotHeader = withUnsafeMutableBytes(of: &lengthBE) { ptr -> Bool in
            readExact(into: ptr.baseAddress!, count: 4, from: fd)
        }
        guard gotHeader else { return nil }
        let length = Int(UInt32(bigEndian: lengthBE))
        guard length > 0, length <= maxMessageBytes else { return nil }

        var payload = Data(count: length)
        let gotBody = payload.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress else { return false }
            return readExact(into: base, count: length, from: fd)
        }
        return gotBody ? payload : nil
    }

    private static func writeAll(_ buffer: UnsafeRawPointer, count: Int, to fd: Int32) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.write(fd, buffer.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }

    private static func readExact(into buffer: UnsafeMutableRawPointer, count: Int, from fd: Int32) -> Bool {
        var offset = 0
        while offset < count {
            let n = Darwin.read(fd, buffer.advanced(by: offset), count - offset)
            if n > 0 {
                offset += n
            } else if n == -1 && errno == EINTR {
                continue
            } else {
                return false
            }
        }
        return true
    }
}
