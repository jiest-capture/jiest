import CoreGraphics
import Foundation

/// High-level capture modes supported by Jiest (SPEC §2).
public enum CaptureMode: Sendable, Codable, Hashable {
    case fullscreen
    case area
    case repeatArea
    case activeWindow
    case anyWindow
    case scrollingDown
    case scrollingUp
    case scrollingRight
    case delayed(seconds: Int, target: DelayedCaptureTarget)
    case appendCapture
    case ocrArea
    case colorPicker
    case pixelRuler
    case clipboard
    case file(URL)

    public var displayName: String {
        switch self {
        case .fullscreen: return L10n.tr("capture_mode.fullscreen")
        case .area: return L10n.tr("capture_mode.area")
        case .repeatArea: return L10n.tr("capture_mode.repeat_area")
        case .activeWindow: return L10n.tr("capture_mode.active_window")
        case .anyWindow: return L10n.tr("capture_mode.any_window")
        case .scrollingDown: return L10n.tr("capture_mode.scrolling_down")
        case .scrollingUp: return L10n.tr("capture_mode.scrolling_up")
        case .scrollingRight: return L10n.tr("capture_mode.scrolling_right")
        case .delayed(let seconds, _): return L10n.tr("capture_mode.delayed", seconds)
        case .appendCapture: return L10n.tr("capture_mode.append")
        case .ocrArea: return L10n.tr("capture_mode.ocr_area")
        case .colorPicker: return L10n.tr("capture_mode.color_picker")
        case .pixelRuler: return L10n.tr("capture_mode.pixel_ruler")
        case .clipboard: return L10n.tr("capture_mode.clipboard")
        case .file: return L10n.tr("capture_mode.file")
        }
    }

    public var templateTokenValue: String {
        switch self {
        case .fullscreen: return "fullscreen"
        case .area: return "area"
        case .repeatArea: return "repeat"
        case .activeWindow, .anyWindow: return "window"
        case .scrollingDown, .scrollingUp: return "scrolling"
        case .scrollingRight: return "scrolling-horizontal"
        case .delayed: return "delayed"
        case .appendCapture: return "append"
        case .ocrArea: return "ocr"
        case .colorPicker: return "color"
        case .pixelRuler: return "ruler"
        case .clipboard: return "clipboard"
        case .file: return "file"
        }
    }
}

public enum DelayedCaptureTarget: String, Sendable, Codable, CaseIterable, Hashable {
    case area
    case fullscreen
    case activeWindow
    case anyWindow
}

public enum ScrollDirection: String, Sendable, Codable, CaseIterable, Hashable {
    case down
    case up
    case right
}

/// Selection geometry modes available during interactive area capture.
public enum AreaSelectionShape: String, Sendable, Codable, CaseIterable, Hashable {
    case rectangle
    case roundedRectangle
    case freehandLasso
}

/// Lightweight quick-annotation tools available directly inside the area capture overlay.
public enum AreaQuickAnnotationTool: String, Sendable, Codable, CaseIterable, Hashable {
    case rectangle
    case arrow
    case mosaic
    case text
}

/// Single quick-annotation stroke drawn over an active area selection before committing capture.
public struct AreaOverlayAnnotationStroke: Sendable, Codable, Equatable {
    public var tool: AreaQuickAnnotationTool
    public var start: CGPoint
    public var end: CGPoint
    public var colorHex: String
    public var text: String?

    public init(
        tool: AreaQuickAnnotationTool,
        start: CGPoint,
        end: CGPoint,
        colorHex: String = "#FF3B30",
        text: String? = nil
    ) {
        self.tool = tool
        self.start = start
        self.end = end
        self.colorHex = colorHex
        self.text = text
    }
}

/// Area capture mode (SPEC §2.2 & §13 Tab 1).
public enum AreaCaptureMode: String, Sendable, Codable, CaseIterable, Hashable {
    /// Freezes all active displays immediately (supports L lens, Z 10x zoom, Cmd slow cursor, WASD/Arrows).
    case advanced
    /// Live unfrozen crosshair overlay.
    case legacy

    public var displayName: String {
        switch self {
        case .advanced: return L10n.tr("area_capture_mode.advanced")
        case .legacy: return L10n.tr("area_capture_mode.legacy")
        }
    }
}

/// Window screenshot background modes (SPEC §2.4 & §13 Tab 1).
public enum WindowBackgroundStyle: Sendable, Codable, Hashable {
    case wallpaper
    case transparent
    case solidColor(hex: String)
    case trimShadow

    public static let defaultSolidHex = "#C4C6C8"

    public var displayName: String {
        switch self {
        case .wallpaper: return L10n.tr("window_bg.wallpaper")
        case .transparent: return L10n.tr("window_bg.transparent")
        case .solidColor: return L10n.tr("window_bg.solid_color")
        case .trimShadow: return L10n.tr("window_bg.trim_shadow")
        }
    }
}

/// Post-capture actions OptionSet matching `After screenshot` checkboxes and URL `?then=` chaining (SPEC §12.2 & §13 Tab 1).
public struct PostCaptureActions: OptionSet, Sendable, Codable, Hashable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    public static let show = PostCaptureActions(rawValue: 1 << 0)
    public static let copy = PostCaptureActions(rawValue: 1 << 1)
    public static let save = PostCaptureActions(rawValue: 1 << 2)
    public static let edit = PostCaptureActions(rawValue: 1 << 3)
    public static let pin = PostCaptureActions(rawValue: 1 << 4)
    public static let thumbnail = PostCaptureActions(rawValue: 1 << 5)
    public static let upload = PostCaptureActions(rawValue: 1 << 6)

    /// Parses comma-separated URL `?then=` tokens (`copy,save,edit,pin,thumbnail,upload`).
    public static func parse(queryValue: String) -> PostCaptureActions {
        var result: PostCaptureActions = []
        let tokens = queryValue
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        for token in tokens {
            switch token {
            case "show": result.insert(.show)
            case "copy": result.insert(.copy)
            case "save": result.insert(.save)
            case "edit": result.insert(.edit)
            case "pin": result.insert(.pin)
            case "thumbnail", "preview": result.insert(.thumbnail)
            case "upload": result.insert(.upload)
            default: break
            }
        }
        return result
    }
}

/// Where an Area Capture routes when `show` is enabled (SPEC §13 Tab 1).
public enum AreaPostAction: String, Sendable, Codable, CaseIterable, Hashable {
    case editor
    case thumbnail
    case none

    public var displayName: String {
        switch self {
        case .editor: return L10n.tr("area_post_action.editor")
        case .thumbnail: return L10n.tr("area_post_action.thumbnail")
        case .none: return L10n.tr("area_post_action.none")
        }
    }
}

/// Dismissal policy for Quick Preview Thumbnail (SPEC §9 & §13 Tab 1).
public enum ThumbnailClosingMode: String, Sendable, Codable, CaseIterable, Hashable {
    case automatically
    case manually

    public var displayName: String {
        switch self {
        case .automatically: return L10n.tr("thumbnail_closing.automatically")
        case .manually: return L10n.tr("thumbnail_closing.manually")
        }
    }
}

/// Display units for dimensions & Screen Pixel Ruler (`P` toggle, SPEC §3.1).
public enum MeasurementUnit: String, Sendable, Codable, CaseIterable, Hashable {
    case pixels
    case points

    public var shortLabel: String {
        switch self {
        case .pixels: return "PX"
        case .points: return "PT"
        }
    }

    public var fullDisplayName: String {
        switch self {
        case .pixels: return L10n.tr("unit.pixels_full")
        case .points: return L10n.tr("unit.points_full")
        }
    }

    public mutating func toggle() {
        self = (self == .pixels) ? .points : .pixels
    }
}

public enum RulerAxis: String, Sendable, Codable, CaseIterable, Hashable {
    case horizontal
    case vertical
    case both
}

/// Controls whether clicking without dragging inside Area Capture can capture the hovered window.
public enum InlineWindowCapturePolicy: String, Sendable, Codable, Equatable {
    /// Disables window hover highlight and click-to-window capture (e.g. screen recording region selection).
    case disabled
    /// Full unified mode: drag selects area, click captures hovered window using user window background style.
    case standard
    /// Unified mode for content-focused flows (e.g. Quick OCR): click captures hovered window without wallpaper/padding.
    case contentOnly
}

/// Options passed into a capture operation.
public struct CaptureOptions: Sendable, Codable, Equatable {
    public var areaCaptureMode: AreaCaptureMode
    public var windowBackgroundStyle: WindowBackgroundStyle
    public var includeCursor: Bool
    public var delaySeconds: Int
    public var postCaptureActions: PostCaptureActions
    public var areaPostAction: AreaPostAction
    public var excludeSelfWindows: Bool
    public var scrollDirection: ScrollDirection
    /// Speed slider 0 (slowest) ... 3 (fast), default 2 (normal).
    public var scrollingSpeedLevel: Int
    /// Maximum stitched scrolling height in physical pixels (default 20,000 px).
    public var scrollingMaxHeight: Int
    public var scrollingReverseDirection: Bool
    public var manualScrollingMode: Bool
    public var inlineWindowCapturePolicy: InlineWindowCapturePolicy

    public init(
        areaCaptureMode: AreaCaptureMode = .advanced,
        windowBackgroundStyle: WindowBackgroundStyle = .transparent,
        includeCursor: Bool = false,
        delaySeconds: Int = 3,
        postCaptureActions: PostCaptureActions = [.show, .copy],
        areaPostAction: AreaPostAction = .editor,
        excludeSelfWindows: Bool = true,
        scrollDirection: ScrollDirection = .down,
        scrollingSpeedLevel: Int = 2,
        scrollingMaxHeight: Int = 20_000,
        scrollingReverseDirection: Bool = false,
        manualScrollingMode: Bool = false,
        inlineWindowCapturePolicy: InlineWindowCapturePolicy = .standard
    ) {
        self.areaCaptureMode = areaCaptureMode
        self.windowBackgroundStyle = windowBackgroundStyle
        self.includeCursor = includeCursor
        self.delaySeconds = max(1, min(60, delaySeconds))
        self.postCaptureActions = postCaptureActions
        self.areaPostAction = areaPostAction
        self.excludeSelfWindows = excludeSelfWindows
        self.scrollDirection = scrollDirection
        self.scrollingSpeedLevel = max(0, min(3, scrollingSpeedLevel))
        self.scrollingMaxHeight = max(500, scrollingMaxHeight)
        self.scrollingReverseDirection = scrollingReverseDirection
        self.manualScrollingMode = manualScrollingMode
        self.inlineWindowCapturePolicy = inlineWindowCapturePolicy
    }

    /// Delay between synthetic scroll wheel events derived from `scrollingSpeedLevel` (0...3).
    public var scrollingStepIntervalSeconds: TimeInterval {
        switch scrollingSpeedLevel {
        case 0: return 0.55
        case 1: return 0.35
        case 2: return 0.22
        default: return 0.12
        }
    }

    public static func from(
        preferences: AppPreferences,
        overridePostActions: PostCaptureActions? = nil
    ) -> CaptureOptions {
        CaptureOptions(
            areaCaptureMode: preferences.areaCaptureMode,
            windowBackgroundStyle: preferences.effectiveWindowBackgroundStyle,
            includeCursor: preferences.includeCursor,
            delaySeconds: preferences.defaultDelaySeconds,
            postCaptureActions: overridePostActions ?? preferences.afterCaptureActions,
            areaPostAction: preferences.areaPostAction,
            excludeSelfWindows: true,
            scrollDirection: .down,
            scrollingSpeedLevel: preferences.scrollingSpeedLevel,
            scrollingMaxHeight: preferences.scrollingMaxHeight,
            scrollingReverseDirection: preferences.reverseScrollingCaptureDirection,
            manualScrollingMode: preferences.manualScrollingMode
        )
    }
}

/// Permission state for macOS TCC permissions needed by Jiest.
public struct PermissionStatus: Sendable, Equatable {
    public var screenRecordingGranted: Bool
    public var accessibilityGranted: Bool

    public init(screenRecordingGranted: Bool, accessibilityGranted: Bool) {
        self.screenRecordingGranted = screenRecordingGranted
        self.accessibilityGranted = accessibilityGranted
    }
}

/// Metadata describing an on-screen display.
public struct DisplayInfo: Sendable, Identifiable, Hashable {
    public var id: CGDirectDisplayID { displayID }
    public let displayID: CGDirectDisplayID
    public let frame: CGRect
    public let backingScaleFactor: CGFloat
    public let isMain: Bool

    public init(displayID: CGDirectDisplayID, frame: CGRect, backingScaleFactor: CGFloat, isMain: Bool) {
        self.displayID = displayID
        self.frame = frame
        self.backingScaleFactor = backingScaleFactor
        self.isMain = isMain
    }
}

/// Metadata describing an on-screen window candidate for Window Capture.
public struct WindowInfo: Sendable, Identifiable, Hashable {
    public var id: CGWindowID { windowID }
    public let windowID: CGWindowID
    public let title: String
    public let ownerName: String
    public let ownerPID: pid_t
    public let bundleIdentifier: String?
    public let frame: CGRect
    public let layer: Int
    public let isOnScreen: Bool

    public init(
        windowID: CGWindowID,
        title: String,
        ownerName: String,
        ownerPID: pid_t,
        bundleIdentifier: String? = nil,
        frame: CGRect,
        layer: Int = 0,
        isOnScreen: Bool = true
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

/// Provenance metadata captured alongside an image.
public struct CaptureMetadata: Sendable, Codable, Equatable {
    public var capturedAt: Date
    public var mode: CaptureMode
    public var sourceAppName: String?
    public var sourceBundleID: String?
    public var sourceWindowTitle: String?
    public var displayID: UInt32?
    public var captureRect: CGRect?
    public var backingScaleFactor: CGFloat
    public var isScrollingCapture: Bool
    public var fileURL: URL?

    public init(
        capturedAt: Date = Date(),
        mode: CaptureMode = .area,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        sourceWindowTitle: String? = nil,
        displayID: UInt32? = nil,
        captureRect: CGRect? = nil,
        backingScaleFactor: CGFloat = 2.0,
        isScrollingCapture: Bool = false,
        fileURL: URL? = nil
    ) {
        self.capturedAt = capturedAt
        self.mode = mode
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.sourceWindowTitle = sourceWindowTitle
        self.displayID = displayID
        self.captureRect = captureRect
        self.backingScaleFactor = backingScaleFactor
        self.isScrollingCapture = isScrollingCapture
        self.fileURL = fileURL
    }
}

/// Output of any capture operation.
public struct CaptureResult: Sendable, Identifiable {
    public let id: UUID
    public let image: CGImage
    public let scaleFactor: CGFloat
    public let metadata: CaptureMetadata
    /// Editable annotations layered on top of `image` (e.g. area quick-markup or auto-redaction regions).
    public let initialAnnotations: [Annotation]
    public let quickAction: AreaQuickAction?
    /// Only complete frames were retained. Require the user to review the partial capture.
    public var scrollingTimedOut = false

    public init(
        id: UUID = UUID(),
        image: CGImage,
        scaleFactor: CGFloat = 2.0,
        metadata: CaptureMetadata = CaptureMetadata(),
        initialAnnotations: [Annotation] = [],
        quickAction: AreaQuickAction? = nil
    ) {
        self.id = id
        self.image = image
        self.scaleFactor = max(scaleFactor, 1.0)
        self.metadata = metadata
        self.initialAnnotations = initialAnnotations
        self.quickAction = quickAction
    }

    public var pixelSize: CGSize {
        CGSize(width: image.width, height: image.height)
    }

    public var pointSize: CGSize {
        CGSize(
            width: CGFloat(image.width) / scaleFactor,
            height: CGFloat(image.height) / scaleFactor
        )
    }
}

/// Live progress states emitted during a scrolling capture.
public enum ScrollingCaptureState: Sendable, Equatable {
    case idle
    case selectingArea
    case capturing(frameCount: Int, stitchedPixelHeight: Int, maxHeight: Int, isManual: Bool)
    case stitching
    case completed
    case cancelled
    case failed(String)
}

/// Sample produced by the on-screen or in-editor Color Picker utility.
public struct ColorSample: Sendable, Codable, Equatable {
    public let color: BSColor
    public let location: CGPoint
    public let format: ColorCopyFormat

    public init(color: BSColor, location: CGPoint, format: ColorCopyFormat = .hex) {
        self.color = color
        self.location = location
        self.format = format
    }

    public var formattedValue: String {
        format.format(color)
    }
}

/// Output produced by the edge-detecting Pixel Ruler utility (SPEC §3.1).
public struct PixelMeasurement: Sendable, Codable, Equatable {
    public let startPoint: CGPoint
    public let endPoint: CGPoint
    public let scaleFactor: CGFloat
    public let unit: MeasurementUnit
    public let axis: RulerAxis
    public let detectedBounds: CGRect?

    public init(
        startPoint: CGPoint,
        endPoint: CGPoint,
        scaleFactor: CGFloat = 2.0,
        unit: MeasurementUnit = .pixels,
        axis: RulerAxis = .both,
        detectedBounds: CGRect? = nil
    ) {
        self.startPoint = startPoint
        self.endPoint = endPoint
        self.scaleFactor = max(scaleFactor, 1.0)
        self.unit = unit
        self.axis = axis
        self.detectedBounds = detectedBounds
    }

    public var deltaXPixels: Int { Int(abs(endPoint.x - startPoint.x).rounded()) }
    public var deltaYPixels: Int { Int(abs(endPoint.y - startPoint.y).rounded()) }
    public var deltaXPoints: Int { Int((abs(endPoint.x - startPoint.x) / scaleFactor).rounded()) }
    public var deltaYPoints: Int { Int((abs(endPoint.y - startPoint.y) / scaleFactor).rounded()) }

    public var formattedPrimarySpan: String {
        switch axis {
        case .horizontal:
            let val = (unit == .pixels) ? deltaXPixels : deltaXPoints
            return "\(val) \(unit.shortLabel.lowercased())"
        case .vertical:
            let val = (unit == .pixels) ? deltaYPixels : deltaYPoints
            return "\(val) \(unit.shortLabel.lowercased())"
        case .both:
            let xVal = (unit == .pixels) ? deltaXPixels : deltaXPoints
            let yVal = (unit == .pixels) ? deltaYPixels : deltaYPoints
            return "\(xVal) × \(yVal) \(unit.shortLabel.lowercased())"
        }
    }
}
