import CoreGraphics
import Foundation
@preconcurrency import ScreenCaptureKit

/// Display and selection bounds use Quartz points. Only an explicit display target can record a whole screen.
public struct RecordingTarget: Codable, Equatable, Sendable {
    public enum Selection: Codable, Equatable, Sendable {
        case display
        case area(CGRect)
        case window(id: UInt32, ownerPID: Int32)
    }

    public let displayID: UInt32
    public let displayBounds: CGRect
    public let selection: Selection

    public init(displayID: UInt32, displayBounds: CGRect, selection: Selection) {
        self.displayID = displayID
        self.displayBounds = displayBounds
        self.selection = selection
    }

    struct Missing: Error {}

    func validate(display: CGRect?, windowOwner: (UInt32) -> Int32?) throws {
        guard displayID != 0, display == displayBounds, !displayBounds.isEmpty, !displayBounds.isInfinite else {
            throw Missing()
        }
        switch selection {
        case .area(let rect):
            guard rect.width >= 16, rect.height >= 16, displayBounds.contains(rect) else { throw Missing() }
        case .window(let id, let pid):
            guard id != 0, pid > 0, windowOwner(id) == pid else { throw Missing() }
        case .display:
            break
        }
    }

    func isAvailable() -> Bool {
        do {
            try validate(display: CGDisplayIsOnline(displayID) != 0 ? CGDisplayBounds(displayID) : nil) { id in
                guard let windows = CGWindowListCopyWindowInfo(.optionIncludingWindow, id) as? [[String: Any]],
                      let window = windows.first,
                      window[kCGWindowNumber as String] as? UInt32 == id else { return nil }
                return window[kCGWindowOwnerPID as String] as? Int32
            }
            return true
        } catch {
            return false
        }
    }

    func resolve(in content: SCShareableContent, config: SCStreamConfiguration) throws -> (SCContentFilter, CGSize) {
        guard let display = content.displays.first(where: { $0.displayID == displayID }) else { throw Missing() }
        try validate(display: CGDisplayBounds(displayID)) { id in
            content.windows.first { $0.windowID == id }?.owningApplication?.processID
        }
        switch selection {
        case .window(let id, _):
            guard let window = content.windows.first(where: { $0.windowID == id }), !window.frame.isEmpty else {
                throw Missing()
            }
            return (SCContentFilter(desktopIndependentWindow: window), window.frame.size)
        case .area(let rect):
            config.sourceRect = rect.offsetBy(dx: -displayBounds.minX, dy: -displayBounds.minY)
            return (SCContentFilter(display: display, excludingWindows: []), rect.size)
        case .display:
            return (SCContentFilter(display: display, excludingWindows: []), displayBounds.size)
        }
    }
}

public enum RecordingInterruption: String, Codable, Sendable {
    case targetLost
    case streamFailed
    case disconnected
    case gifLimit
}

/// Open the writer only after the client acknowledges the prepared stream.
struct RecordingStartup {
    private(set) var sessionID: UUID?
    private(set) var confirmed = false
    private var deadline = ContinuousClock.now

    mutating func begin(_ id: UUID, now: ContinuousClock.Instant = .now) {
        sessionID = id
        confirmed = false
        deadline = now.advanced(by: .seconds(10))
    }

    func checkPending(_ id: UUID, now: ContinuousClock.Instant = .now) throws {
        guard id == sessionID, !confirmed, now < deadline else { throw CancellationError() }
    }

    mutating func confirm(_ id: UUID, openWriter: () throws -> Void) throws {
        try checkPending(id)
        try openWriter()
        confirmed = true
    }

    mutating func cancel(_ id: UUID) {
        guard sessionID == id else { return }
        sessionID = nil
        confirmed = false
    }
}

/// The OS may stop the stream before the next target check.
final class RecordingStreamDelegate: NSObject, SCStreamDelegate, Sendable {
    let onStop: @Sendable () -> Void

    init(onStop: @escaping @Sendable () -> Void) {
        self.onStop = onStop
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStop()
    }
}
