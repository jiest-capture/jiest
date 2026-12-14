import CoreGraphics
import Foundation

// MARK: - M4-8: Lightweight Screen Recording (GIF / MP4) Models

public enum RecordingFormat: String, Sendable, Codable, CaseIterable, Hashable {
    case mp4
    case gif

    public var fileExtension: String { rawValue }

    public var displayName: String {
        switch self {
        case .mp4: return "MP4 (H.264)"
        case .gif: return "GIF"
        }
    }
}

public enum RecordingQualityPreset: String, Sendable, Codable, CaseIterable, Hashable {
    case compact720p
    case balanced1080p
    case crispNative

    public var maxDimension: Int? {
        switch self {
        case .compact720p: return 1280
        case .balanced1080p: return 1920
        case .crispNative: return nil
        }
    }
}

public enum RecordingTargetKind: Sendable, Codable, Equatable, Hashable {
    case area
    case fullscreen
    case window(windowID: UInt32)
}

public struct RecordingPostEditSpec: Sendable, Codable, Equatable {
    public var trimStartFraction: Double
    public var trimEndFraction: Double
    public var cutStartFraction: Double?
    public var cutEndFraction: Double?
    public var speedMultiplier: Double
    public var cropNormalizedRect: CGRect?

    public init(
        trimStartFraction: Double = 0.0,
        trimEndFraction: Double = 1.0,
        cutStartFraction: Double? = nil,
        cutEndFraction: Double? = nil,
        speedMultiplier: Double = 1.0,
        cropNormalizedRect: CGRect? = nil
    ) {
        self.trimStartFraction = min(max(trimStartFraction, 0.0), 1.0)
        self.trimEndFraction = min(max(trimEndFraction, 0.0), 1.0)
        self.cutStartFraction = cutStartFraction
        self.cutEndFraction = cutEndFraction
        self.speedMultiplier = max(0.25, speedMultiplier)
        self.cropNormalizedRect = cropNormalizedRect
    }
}

public struct RecordingConfig: Sendable, Codable, Equatable {
    public var format: RecordingFormat
    public var fps: Int
    public var captureSystemAudio: Bool
    public var captureMicrophone: Bool
    public var microphoneDeviceID: String?
    public var showCursor: Bool
    public var highlightClicks: Bool
    public var showKeystrokes: Bool
    public var quality: RecordingQualityPreset
    public var maxDurationSeconds: Int
    public var enableWebcamPiP: Bool
    public var enableLiveAnnotation: Bool

    private enum CodingKeys: String, CodingKey {
        case format
        case fps
        case captureSystemAudio
        case captureMicrophone
        case microphoneDeviceID
        case showCursor
        case highlightClicks
        case showKeystrokes
        case quality
        case maxDurationSeconds
        case enableWebcamPiP
        case enableLiveAnnotation
    }

    public init(
        format: RecordingFormat = .mp4,
        fps: Int = 30,
        captureSystemAudio: Bool = false,
        captureMicrophone: Bool = false,
        microphoneDeviceID: String? = nil,
        showCursor: Bool = true,
        highlightClicks: Bool = true,
        showKeystrokes: Bool = false,
        quality: RecordingQualityPreset = .balanced1080p,
        maxDurationSeconds: Int = 180,
        enableWebcamPiP: Bool = false,
        enableLiveAnnotation: Bool = false
    ) {
        self.format = format
        self.fps = min(max(fps, 5), 60)
        self.captureSystemAudio = captureSystemAudio
        self.captureMicrophone = captureMicrophone
        self.microphoneDeviceID = microphoneDeviceID
        self.showCursor = showCursor
        self.highlightClicks = highlightClicks
        self.showKeystrokes = showKeystrokes
        self.quality = quality
        self.maxDurationSeconds = max(5, maxDurationSeconds)
        self.enableWebcamPiP = enableWebcamPiP
        self.enableLiveAnnotation = enableLiveAnnotation
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = RecordingConfig()
        self.init(
            format: try container.decodeIfPresent(RecordingFormat.self, forKey: .format) ?? defaults.format,
            fps: try container.decodeIfPresent(Int.self, forKey: .fps) ?? defaults.fps,
            captureSystemAudio: try container.decodeIfPresent(Bool.self, forKey: .captureSystemAudio) ?? defaults.captureSystemAudio,
            captureMicrophone: try container.decodeIfPresent(Bool.self, forKey: .captureMicrophone) ?? defaults.captureMicrophone,
            microphoneDeviceID: try container.decodeIfPresent(String.self, forKey: .microphoneDeviceID) ?? defaults.microphoneDeviceID,
            showCursor: try container.decodeIfPresent(Bool.self, forKey: .showCursor) ?? defaults.showCursor,
            highlightClicks: try container.decodeIfPresent(Bool.self, forKey: .highlightClicks) ?? defaults.highlightClicks,
            showKeystrokes: try container.decodeIfPresent(Bool.self, forKey: .showKeystrokes) ?? defaults.showKeystrokes,
            quality: try container.decodeIfPresent(RecordingQualityPreset.self, forKey: .quality) ?? defaults.quality,
            maxDurationSeconds: try container.decodeIfPresent(Int.self, forKey: .maxDurationSeconds) ?? defaults.maxDurationSeconds,
            enableWebcamPiP: try container.decodeIfPresent(Bool.self, forKey: .enableWebcamPiP) ?? defaults.enableWebcamPiP,
            enableLiveAnnotation: try container.decodeIfPresent(Bool.self, forKey: .enableLiveAnnotation) ?? defaults.enableLiveAnnotation
        )
    }
}

public enum RecordingState: Sendable, Equatable {
    case idle
    case recording(startedAt: Date, frameCount: Int, elapsedSeconds: TimeInterval)
    case finalizing
    case completed(URL)
    case failed(String)

    public var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

// MARK: - M4-9: Collage, Before/After Diff & Mockup Frame Models

public enum CollageLayout: String, Sendable, Codable, CaseIterable, Hashable {
    case horizontal
    case vertical
    case grid2x2
    case beforeAfterSplit

    public var displayName: String {
        switch self {
        case .horizontal: return L10n.tr("collage.layout.horizontal")
        case .vertical: return L10n.tr("collage.layout.vertical")
        case .grid2x2: return L10n.tr("collage.layout.grid2x2")
        case .beforeAfterSplit: return L10n.tr("collage.layout.before_after")
        }
    }
}

public struct CollageConfig: Sendable, Codable, Equatable {
    public var layout: CollageLayout
    public var spacing: CGFloat
    public var padding: CGFloat
    public var cornerRadius: CGFloat
    public var backgroundColor: BSColor
    public var showIndexBadges: Bool
    public var showDividerLine: Bool

    public init(
        layout: CollageLayout = .horizontal,
        spacing: CGFloat = 20,
        padding: CGFloat = 28,
        cornerRadius: CGFloat = 12,
        backgroundColor: BSColor = BSColor(r8: 242, g8: 244, b8: 248),
        showIndexBadges: Bool = false,
        showDividerLine: Bool = true
    ) {
        self.layout = layout
        self.spacing = max(0, spacing)
        self.padding = max(0, padding)
        self.cornerRadius = max(0, cornerRadius)
        self.backgroundColor = backgroundColor
        self.showIndexBadges = showIndexBadges
        self.showDividerLine = showDividerLine
    }
}

public enum BackdropFrameStyle: Sendable, Codable, Equatable, Hashable {
    case none
    case macOSWindow(title: String, isDark: Bool)
    case browserWindow(urlText: String, isDark: Bool)
}
