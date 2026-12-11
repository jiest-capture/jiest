import Foundation

/// Canonical error type shared across Jiest modules.
public enum JiestError: Error, LocalizedError, Sendable, Equatable {
    case screenRecordingPermissionDenied
    case accessibilityPermissionDenied
    case captureCancelled
    case captureFailed(String)
    case noDisplayAvailable
    case noWindowAvailable
    case noLastCaptureArea
    case invalidCaptureRect
    case scrollingCaptureFailed(String)
    case imageProcessingFailed(String)
    case imageEncodingFailed(String)
    case imageDecodingFailed(String)
    case ocrFailed(String)
    case clipboardEmpty
    case fileWriteFailed(String)
    case cloudUploadFailed(String)
    case recordingFailed(String)
    case invalidURLCommand(String)
    case notImplemented(String)

    public var errorDescription: String? {
        switch self {
        case .screenRecordingPermissionDenied:
            return L10n.tr("error.screen_recording_permission")
        case .accessibilityPermissionDenied:
            return L10n.tr("error.accessibility_permission")
        case .captureCancelled:
            return L10n.tr("error.capture_cancelled")
        case .captureFailed(let reason):
            return L10n.tr("error.capture_failed", reason)
        case .noDisplayAvailable:
            return L10n.tr("error.no_display_available")
        case .noWindowAvailable:
            return L10n.tr("error.no_window_available")
        case .noLastCaptureArea:
            return L10n.tr("error.no_last_capture_area")
        case .invalidCaptureRect:
            return L10n.tr("error.invalid_capture_rect")
        case .scrollingCaptureFailed(let reason):
            return L10n.tr("error.scrolling_capture_failed", reason)
        case .imageProcessingFailed(let reason):
            return L10n.tr("error.image_processing_failed", reason)
        case .imageEncodingFailed(let reason):
            return L10n.tr("error.image_encoding_failed", reason)
        case .imageDecodingFailed(let reason):
            return L10n.tr("error.image_decoding_failed", reason)
        case .ocrFailed(let reason):
            return L10n.tr("error.ocr_failed", reason)
        case .clipboardEmpty:
            return L10n.tr("error.clipboard_empty")
        case .fileWriteFailed(let reason):
            return L10n.tr("error.file_write_failed", reason)
        case .cloudUploadFailed(let reason):
            return reason
        case .recordingFailed(let reason):
            return reason
        case .invalidURLCommand(let detail):
            return L10n.tr("error.invalid_url_command", detail)
        case .notImplemented(let feature):
            return L10n.tr("error.not_implemented", feature)
        }
    }
}
