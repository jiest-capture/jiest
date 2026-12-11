import CoreGraphics
import Foundation

/// Lifecycle state of the transactional Capture Stack Staging Mode (`堆栈暂存模式`).
public enum CaptureStackTransactionState: String, Sendable, Codable, Equatable {
    /// No active transaction and no staged screenshots held in memory.
    case idle
    /// Transaction is open: all captured screenshots (Area, Fullscreen, Window, Scrolling, Delayed, Repeat)
    /// are automatically pushed onto the stack without interrupting ongoing multi-shot capture.
    case recording
    /// Transaction is committed: top-left floating window can be dragged as a whole into web upload boxes
    /// or native IM / team apps (WeChat, Feishu, DingTalk, Slack, Finder, etc.), batch-saved, or edited.
    /// Screenshot data remains alive until the user manually closes the floating window.
    case committed

    public var isRecording: Bool {
        self == .recording
    }

    public var isCommitted: Bool {
        self == .committed
    }
}

/// A single editable screenshot stored inside the Capture Stack.
public struct CaptureStackItem: Sendable, Identifiable {
    public let id: UUID
    public var document: ScreenshotDocument
    public let capturedAt: Date
    public let sequenceNumber: Int
    /// Monotonically increasing revision counter incremented whenever annotations, crop, or backdrop change.
    public var revision: Int

    public init(
        id: UUID? = nil,
        document: ScreenshotDocument,
        capturedAt: Date? = nil,
        sequenceNumber: Int,
        revision: Int = 1
    ) {
        self.id = id ?? document.id
        self.document = document
        self.capturedAt = capturedAt ?? document.metadata.capturedAt
        self.sequenceNumber = max(1, sequenceNumber)
        self.revision = max(1, revision)
    }

    public var pixelSize: CGSize {
        document.pixelSize
    }

    public var annotationCount: Int {
        document.annotations.count
    }
}

/// Materialized screenshot file ready for native `NSDraggingSession` (`NSURL` / `NSFilenamesPboardType`)
/// and Web Browser `<input type="file">` / `<div ondrop>` injection.
public struct MaterializedStackFile: Sendable, Equatable {
    public let itemID: UUID
    public let revision: Int
    public let filename: String
    public let mimeType: String
    public let fileURL: URL
    public let byteCount: Int

    public init(
        itemID: UUID,
        revision: Int,
        filename: String,
        mimeType: String,
        fileURL: URL,
        byteCount: Int
    ) {
        self.itemID = itemID
        self.revision = revision
        self.filename = filename
        self.mimeType = mimeType
        self.fileURL = fileURL
        self.byteCount = byteCount
    }
}

/// Outcome reported by `BrowserStackUploadBridge` after a whole-window stack drag ends over a target window.
public enum BrowserStackDropOutcome: Sendable, Equatable {
    /// Target window is a native / desktop app (e.g. WeChat, Slack, Feishu, DingTalk, Finder, Notes);
    /// native macOS `NSDraggingSession` multi-file `NSURL` delivery handles it directly.
    case nativeAppPassThrough(bundleIdentifier: String?)
    /// Target webpage upload control supports multiple files; all files were delivered in one batch.
    case webBatchMultiFile(count: Int)
    /// Target webpage upload control only accepts one file at a time; files were uploaded sequentially,
    /// waiting for each previous upload to finish before injecting the next file.
    case webSequentialSingleFile(count: Int)
    /// Target was a browser window where AppleEvents JavaScript is disabled or unavailable;
    /// native OS file drop was used directly.
    case webNativeFallback(appleEventsDisabled: Bool)
}
