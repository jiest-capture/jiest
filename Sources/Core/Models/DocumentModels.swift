import CoreGraphics
import Foundation

/// Backdrop background modes (`tabMode`, SPEC §6.3).
public enum BackdropMode: String, Sendable, Codable, CaseIterable, Hashable {
    case solid
    case colormix
    case image

    public var displayName: String {
        switch self {
        case .solid: return L10n.tr("backdrop.mode.solid")
        case .colormix: return L10n.tr("backdrop.mode.colormix")
        case .image: return L10n.tr("backdrop.mode.image")
        }
    }
}

/// Gradient styles for Colormix mode (`ddlGradientType`, SPEC §6.3).
public enum BackdropGradientType: String, Sendable, Codable, CaseIterable, Hashable {
    case mesh
    case vertical
    case diagonal
    case radial

    public var displayName: String {
        switch self {
        case .mesh: return L10n.tr("backdrop.gradient.mesh")
        case .vertical: return L10n.tr("backdrop.gradient.vertical")
        case .diagonal: return L10n.tr("backdrop.gradient.diagonal")
        case .radial: return L10n.tr("backdrop.gradient.radial")
        }
    }
}

/// Aspect ratio presets for Backdrop framing (`ddlAspect`, SPEC §6.1).
public enum BackdropAspectRatio: String, Sendable, Codable, CaseIterable, Hashable {
    case reset
    case ratio1x1
    case ratio4x3
    case ratio3x2
    case ratio16x9
    case twitter
    case facebook
    case youtube
    case linkedin
    case pinterest

    public var displayName: String {
        switch self {
        case .reset: return L10n.tr("backdrop.aspect.reset")
        case .ratio1x1: return L10n.tr("backdrop.aspect.1x1")
        case .ratio4x3: return L10n.tr("backdrop.aspect.4x3")
        case .ratio3x2: return L10n.tr("backdrop.aspect.3x2")
        case .ratio16x9: return L10n.tr("backdrop.aspect.16x9")
        case .twitter: return L10n.tr("backdrop.aspect.twitter")
        case .facebook: return L10n.tr("backdrop.aspect.facebook")
        case .youtube: return L10n.tr("backdrop.aspect.youtube")
        case .linkedin: return L10n.tr("backdrop.aspect.linkedin")
        case .pinterest: return L10n.tr("backdrop.aspect.pinterest")
        }
    }

    public var numericRatio: CGFloat? {
        switch self {
        case .reset: return nil
        case .ratio1x1: return 1.0
        case .ratio4x3: return 4.0 / 3.0
        case .ratio3x2: return 3.0 / 2.0
        case .ratio16x9: return 16.0 / 9.0
        case .twitter: return 1200.0 / 675.0
        case .facebook: return 1200.0 / 630.0
        case .youtube: return 1280.0 / 720.0
        case .linkedin: return 1200.0 / 627.0
        case .pinterest: return 1000.0 / 1500.0
        }
    }
}

/// Non-destructive Backdrop / Beautifier configuration with slider ranges & defaults (SPEC §6).
public struct BackdropConfig: Sendable, Codable, Hashable {
    public var isEnabled: Bool
    public var mode: BackdropMode
    public var solidColor: BSColor
    public var gradientType: BackdropGradientType
    public var gradientFrom: BSColor
    public var gradientTo: BSColor
    public var gradientSeed: UInt64
    public var wallpaperPresetID: String?
    public var customImageURL: URL?
    /// Image blur slider (`0.0...7.0`, default `0.0`).
    public var imageBlur: Double
    /// Outer backdrop padding (`0.0...20.0`, default `12.0`).
    public var padding: Double
    /// Drop shadow strength (`0.0...20.0`, default `20.0`).
    public var shadow: Double
    /// Inner edge-matched bezel padding (`0.0...20.0`, default `12.0`).
    public var inset: Double
    /// Outer backdrop corner radius (`0.0...20.0`, default `12.0`).
    public var outerRadius: Double
    /// Inner screenshot card corner radius (`0.0...20.0`, default `20.0`).
    public var innerRadius: Double
    public var aspectRatio: BackdropAspectRatio
    public var autoCrop: Bool
    public var frameStyle: BackdropFrameStyle

    private enum CodingKeys: String, CodingKey {
        case isEnabled
        case mode
        case solidColor
        case gradientType
        case gradientFrom
        case gradientTo
        case gradientSeed
        case wallpaperPresetID
        case customImageURL
        case imageBlur
        case padding
        case shadow
        case inset
        case outerRadius
        case innerRadius
        case aspectRatio
        case autoCrop
        case frameStyle
    }

    public init(
        isEnabled: Bool = false,
        mode: BackdropMode = .colormix,
        solidColor: BSColor = BSColor(r8: 235, g8: 238, b8: 245),
        gradientType: BackdropGradientType = .mesh,
        gradientFrom: BSColor = BSColor(r8: 99, g8: 102, b8: 241),
        gradientTo: BSColor = BSColor(r8: 236, g8: 72, b8: 153),
        gradientSeed: UInt64 = 42,
        wallpaperPresetID: String? = nil,
        customImageURL: URL? = nil,
        imageBlur: Double = 0.0,
        padding: Double = 12.0,
        shadow: Double = 20.0,
        inset: Double = 12.0,
        outerRadius: Double = 12.0,
        innerRadius: Double = 20.0,
        aspectRatio: BackdropAspectRatio = .reset,
        autoCrop: Bool = false,
        frameStyle: BackdropFrameStyle = .none
    ) {
        self.isEnabled = isEnabled
        self.mode = mode
        self.solidColor = solidColor
        self.gradientType = gradientType
        self.gradientFrom = gradientFrom
        self.gradientTo = gradientTo
        self.gradientSeed = gradientSeed
        self.wallpaperPresetID = wallpaperPresetID
        self.customImageURL = customImageURL
        self.imageBlur = min(max(imageBlur, 0.0), 7.0)
        self.padding = min(max(padding, 0.0), 20.0)
        self.shadow = min(max(shadow, 0.0), 20.0)
        self.inset = min(max(inset, 0.0), 20.0)
        self.outerRadius = min(max(outerRadius, 0.0), 20.0)
        self.innerRadius = min(max(innerRadius, 0.0), 20.0)
        self.aspectRatio = aspectRatio
        self.autoCrop = autoCrop
        self.frameStyle = frameStyle
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = BackdropConfig()
        self.init(
            isEnabled: try c.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? d.isEnabled,
            mode: try c.decodeIfPresent(BackdropMode.self, forKey: .mode) ?? d.mode,
            solidColor: try c.decodeIfPresent(BSColor.self, forKey: .solidColor) ?? d.solidColor,
            gradientType: try c.decodeIfPresent(BackdropGradientType.self, forKey: .gradientType) ?? d.gradientType,
            gradientFrom: try c.decodeIfPresent(BSColor.self, forKey: .gradientFrom) ?? d.gradientFrom,
            gradientTo: try c.decodeIfPresent(BSColor.self, forKey: .gradientTo) ?? d.gradientTo,
            gradientSeed: try c.decodeIfPresent(UInt64.self, forKey: .gradientSeed) ?? d.gradientSeed,
            wallpaperPresetID: try c.decodeIfPresent(String.self, forKey: .wallpaperPresetID),
            customImageURL: try c.decodeIfPresent(URL.self, forKey: .customImageURL),
            imageBlur: try c.decodeIfPresent(Double.self, forKey: .imageBlur) ?? d.imageBlur,
            padding: try c.decodeIfPresent(Double.self, forKey: .padding) ?? d.padding,
            shadow: try c.decodeIfPresent(Double.self, forKey: .shadow) ?? d.shadow,
            inset: try c.decodeIfPresent(Double.self, forKey: .inset) ?? d.inset,
            outerRadius: try c.decodeIfPresent(Double.self, forKey: .outerRadius) ?? d.outerRadius,
            innerRadius: try c.decodeIfPresent(Double.self, forKey: .innerRadius) ?? d.innerRadius,
            aspectRatio: try c.decodeIfPresent(BackdropAspectRatio.self, forKey: .aspectRatio) ?? d.aspectRatio,
            autoCrop: try c.decodeIfPresent(Bool.self, forKey: .autoCrop) ?? d.autoCrop,
            frameStyle: try c.decodeIfPresent(BackdropFrameStyle.self, forKey: .frameStyle) ?? .none
        )
    }
}

/// 90-degree document rotation keeping annotations vector-editable (SPEC §4.3).
public enum DocumentRotation: Int, Sendable, Codable, CaseIterable, Hashable {
    case deg0 = 0
    case deg90 = 90
    case deg180 = 180
    case deg270 = 270

    public func rotatedClockwise() -> DocumentRotation {
        DocumentRotation(rawValue: (rawValue + 90) % 360) ?? .deg0
    }

    public func rotatedCounterclockwise() -> DocumentRotation {
        DocumentRotation(rawValue: (rawValue + 270) % 360) ?? .deg0
    }
}

/// Extended canvas expansion in points beyond the base screenshot (up to 6,000 pt per direction, SPEC §4.3).
public struct ExtendedCanvasInsets: Sendable, Codable, Hashable {
    public static let maxExpansionPoints: CGFloat = 6_000

    public var top: CGFloat
    public var left: CGFloat
    public var bottom: CGFloat
    public var right: CGFloat

    public init(top: CGFloat = 0, left: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0) {
        self.top = min(max(top, 0), Self.maxExpansionPoints)
        self.left = min(max(left, 0), Self.maxExpansionPoints)
        self.bottom = min(max(bottom, 0), Self.maxExpansionPoints)
        self.right = min(max(right, 0), Self.maxExpansionPoints)
    }

    public static let zero = ExtendedCanvasInsets()
}

/// Quick scale presets in Resize popover (`scSizes`, SPEC §4.3).
public enum ResizePreset: String, Sendable, Codable, CaseIterable, Hashable {
    case percent25
    case percent33
    case percent50
    case scale1x
    case scale2x
    case scale4x

    public var displayName: String {
        switch self {
        case .percent25: return "25%"
        case .percent33: return "33%"
        case .percent50: return "50%"
        case .scale1x: return "1×"
        case .scale2x: return "2×"
        case .scale4x: return "4×"
        }
    }

    public var multiplier: CGFloat {
        switch self {
        case .percent25: return 0.25
        case .percent33: return 1.0 / 3.0
        case .percent50: return 0.5
        case .scale1x: return 1.0
        case .scale2x: return 2.0
        case .scale4x: return 4.0
        }
    }
}

public enum ResizeInterpolation: String, Sendable, Codable, CaseIterable, Hashable {
    case highQuality
    case nearestNeighbor
}

public struct CanvasResizeSpec: Sendable, Codable, Equatable {
    public var targetPixelWidth: Int
    public var targetPixelHeight: Int
    public var maintainAspectRatio: Bool
    public var interpolation: ResizeInterpolation

    public init(
        targetPixelWidth: Int,
        targetPixelHeight: Int,
        maintainAspectRatio: Bool = true,
        interpolation: ResizeInterpolation = .highQuality
    ) {
        self.targetPixelWidth = max(1, targetPixelWidth)
        self.targetPixelHeight = max(1, targetPixelHeight)
        self.maintainAspectRatio = maintainAspectRatio
        self.interpolation = interpolation
    }
}

/// Canonical editable screenshot document model (SPEC §4 & §10.3).
public struct ScreenshotDocument: Sendable, Identifiable {
    public let id: UUID
    public var baseImage: CGImage
    public var scaleFactor: CGFloat
    /// Non-destructive crop rectangle in pixel coordinates of `baseImage`. `nil` means full uncropped image.
    public var cropRect: CGRect?
    public var rotation: DocumentRotation
    public var extendedCanvas: ExtendedCanvasInsets
    public var annotations: [Annotation]
    public var backdrop: BackdropConfig
    public var metadata: CaptureMetadata
    public var isDirty: Bool
    private var reviewPending = false
    var reviewedMasks: ReviewedMasks?

    public internal(set) var outputBlocked: Bool {
        get {
            if reviewPending { return true }
            guard let reviewedMasks else { return false }
            guard let expected = reviewedMasks.expected else { return true }
            return !expected.isSubset(of: annotations)
        }
        set {
            reviewPending = newValue
            if !newValue {
                reviewedMasks = ReviewedMasks(annotations: annotations)
            }
        }
    }

    struct ReviewedMasks: Sendable {
        let revision = UUID()
        var expected: Set<Annotation>?
        var automaticIDs: Set<UUID> = []

        init?(annotations: [Annotation]) {
            let masks = annotations.filter {
                if case .conceal = $0.kind { return !$0.isHidden }
                return false
            }
            guard !masks.isEmpty else { return nil }
            expected = Set(masks)
        }
    }

    mutating func finishAutomaticRedaction(from firstMaskIndex: Int) {
        outputBlocked = false
        reviewedMasks?.automaticIDs = Set(annotations.dropFirst(firstMaskIndex).map(\.id))
    }

    mutating func transformLayers(_ transform: (Annotation) -> Annotation) {
        annotations = annotations.map(transform)
        if let masks = reviewedMasks?.expected {
            reviewedMasks?.expected = Set(masks.map(transform))
        }
    }
    public var lastSavedURL: URL?
    public var nextCounterValue: Int

    public init(
        id: UUID = UUID(),
        baseImage: CGImage,
        scaleFactor: CGFloat = 2.0,
        cropRect: CGRect? = nil,
        rotation: DocumentRotation = .deg0,
        extendedCanvas: ExtendedCanvasInsets = .zero,
        annotations: [Annotation] = [],
        backdrop: BackdropConfig = BackdropConfig(),
        metadata: CaptureMetadata = CaptureMetadata(),
        isDirty: Bool = false,
        lastSavedURL: URL? = nil,
        nextCounterValue: Int = 1
    ) {
        self.id = id
        self.baseImage = baseImage
        self.scaleFactor = max(scaleFactor, 1.0)
        self.cropRect = cropRect
        self.rotation = rotation
        self.extendedCanvas = extendedCanvas
        self.annotations = annotations
        self.backdrop = backdrop
        self.metadata = metadata
        self.isDirty = isDirty
        self.lastSavedURL = lastSavedURL
        self.nextCounterValue = max(1, nextCounterValue)
    }

    public init(captureResult: CaptureResult, defaultBackdrop: BackdropConfig = BackdropConfig()) {
        self.init(
            id: captureResult.id,
            baseImage: captureResult.image,
            scaleFactor: captureResult.scaleFactor,
            cropRect: nil,
            rotation: .deg0,
            extendedCanvas: .zero,
            annotations: captureResult.initialAnnotations,
            backdrop: defaultBackdrop,
            metadata: captureResult.metadata,
            isDirty: false,
            lastSavedURL: captureResult.metadata.fileURL,
            nextCounterValue: 1
        )
    }

    func requireOutputReady() throws {
        if outputBlocked {
            throw JiestError.imageProcessingFailed(L10n.tr("redact.output_blocked"))
        }
    }

    func hasSameContent(as other: ScreenshotDocument) -> Bool {
        id == other.id && baseImage === other.baseImage && scaleFactor == other.scaleFactor &&
        cropRect == other.cropRect && rotation == other.rotation && extendedCanvas == other.extendedCanvas &&
        annotations == other.annotations && backdrop == other.backdrop
    }

    /// Active visible image rect before backdrop (respecting non-destructive `cropRect`).
    public var effectivePixelRect: CGRect {
        let full = CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height)
        guard let cropRect else { return full }
        let clamped = cropRect.standardized.intersection(full)
        return clamped.isEmpty ? full : clamped
    }

    public var pixelSize: CGSize {
        let size = effectivePixelRect.size
        switch rotation {
        case .deg0, .deg180: return size
        case .deg90, .deg270: return CGSize(width: size.height, height: size.width)
        }
    }

    public var pointSize: CGSize {
        CGSize(width: pixelSize.width / scaleFactor, height: pixelSize.height / scaleFactor)
    }
}

/// Immutable undo/redo snapshot for `ScreenshotDocument`.
public struct DocumentSnapshot: Sendable {
    public let baseImage: CGImage
    public let scaleFactor: CGFloat
    public let cropRect: CGRect?
    public let rotation: DocumentRotation
    public let extendedCanvas: ExtendedCanvasInsets
    public let annotations: [Annotation]
    public let backdrop: BackdropConfig
    public let nextCounterValue: Int
    let reviewedMasks: ScreenshotDocument.ReviewedMasks?

    public init(from document: ScreenshotDocument) {
        self.reviewedMasks = document.reviewedMasks
        self.baseImage = document.baseImage
        self.scaleFactor = document.scaleFactor
        self.cropRect = document.cropRect
        self.rotation = document.rotation
        self.extendedCanvas = document.extendedCanvas
        self.annotations = document.annotations
        self.backdrop = document.backdrop
        self.nextCounterValue = document.nextCounterValue
    }
}

/// Recognized text block returned by Vision OCR (SPEC §7).
public struct OCRTextBlock: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public let text: String
    /// Normalized Vision bounding box (0...1, bottom-left origin)
    public let normalizedBoundingBox: CGRect
    /// Bounding box in image pixel coordinates (top-left origin)
    public let imageBoundingBox: CGRect
    public let confidence: Float

    public init(
        id: UUID = UUID(),
        text: String,
        normalizedBoundingBox: CGRect,
        imageBoundingBox: CGRect,
        confidence: Float
    ) {
        self.id = id
        self.text = text
        self.normalizedBoundingBox = normalizedBoundingBox
        self.imageBoundingBox = imageBoundingBox
        self.confidence = confidence
    }
}

/// Decoded QR / barcode payload returned by Vision barcode detection (SPEC §7).
public struct QRCodePayload: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public let payload: String
    public let symbology: String
    public let imageBoundingBox: CGRect

    public init(
        id: UUID = UUID(),
        payload: String,
        symbology: String,
        imageBoundingBox: CGRect
    ) {
        self.id = id
        self.payload = payload
        self.symbology = symbology
        self.imageBoundingBox = imageBoundingBox
    }

    public var url: URL? {
        guard let parsed = URL(string: payload), let scheme = parsed.scheme?.lowercased(),
              ["http", "https", "mailto", "tel", "jiest"].contains(scheme) else {
            return nil
        }
        return parsed
    }
}

/// Aggregate OCR + QR recognition result.
public struct OCRResult: Sendable, Codable, Equatable {
    public let fullText: String
    public let blocks: [OCRTextBlock]
    public let qrCodes: [QRCodePayload]
    public let languages: [String]

    public init(
        fullText: String,
        blocks: [OCRTextBlock] = [],
        qrCodes: [QRCodePayload] = [],
        languages: [String] = []
    ) {
        self.fullText = fullText
        self.blocks = blocks
        self.qrCodes = qrCodes
        self.languages = languages
    }

    public var isEmpty: Bool {
        fullText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && qrCodes.isEmpty
    }
}

/// Entry displayed in the Menu Bar Library popover (SPEC §10.2).
public struct CaptureHistoryEntry: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public let fileURL: URL
    public let thumbnailURL: URL?
    public let capturedAt: Date
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let scaleFactor: CGFloat
    public let mode: CaptureMode
    public let sourceAppName: String?
    public let sourceBundleID: String?
    public var isPinned: Bool
    public var isFavorite: Bool
    public var tags: [String]
    public var autoTags: [String]
    public var hasEditableSidecar: Bool
    public var ocrPreviewText: String?
    public var highlightedSnippet: String?
    // Transient identity of the file the user actually saw. Never trust a decoded history item.
    var libraryFile: LibraryFileState?
    var canMoveToTrash: Bool { libraryFile?.managed == true && libraryFile?.hidden == false }

    private enum CodingKeys: String, CodingKey {
        case id, fileURL, thumbnailURL, capturedAt, pixelWidth, pixelHeight, scaleFactor, mode
        case sourceAppName, sourceBundleID, isPinned, isFavorite, tags, autoTags, hasEditableSidecar, ocrPreviewText, highlightedSnippet
    }

    public init(
        id: UUID = UUID(),
        fileURL: URL,
        thumbnailURL: URL? = nil,
        capturedAt: Date = Date(),
        pixelWidth: Int,
        pixelHeight: Int,
        scaleFactor: CGFloat = 2.0,
        mode: CaptureMode = .area,
        sourceAppName: String? = nil,
        sourceBundleID: String? = nil,
        isPinned: Bool = false,
        isFavorite: Bool = false,
        tags: [String] = [],
        autoTags: [String] = [],
        hasEditableSidecar: Bool = false,
        ocrPreviewText: String? = nil,
        highlightedSnippet: String? = nil
    ) {
        self.id = id
        self.fileURL = fileURL
        self.thumbnailURL = thumbnailURL
        self.capturedAt = capturedAt
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.scaleFactor = scaleFactor
        self.mode = mode
        self.sourceAppName = sourceAppName
        self.sourceBundleID = sourceBundleID
        self.isPinned = isPinned
        self.isFavorite = isFavorite
        self.tags = tags
        self.autoTags = autoTags
        self.hasEditableSidecar = hasEditableSidecar
        self.ocrPreviewText = ocrPreviewText
        self.highlightedSnippet = highlightedSnippet
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.fileURL = try c.decode(URL.self, forKey: .fileURL)
        self.thumbnailURL = try c.decodeIfPresent(URL.self, forKey: .thumbnailURL)
        self.capturedAt = try c.decode(Date.self, forKey: .capturedAt)
        self.pixelWidth = try c.decode(Int.self, forKey: .pixelWidth)
        self.pixelHeight = try c.decode(Int.self, forKey: .pixelHeight)
        self.scaleFactor = try c.decodeIfPresent(CGFloat.self, forKey: .scaleFactor) ?? 2.0
        self.mode = try c.decodeIfPresent(CaptureMode.self, forKey: .mode) ?? .area
        self.sourceAppName = try c.decodeIfPresent(String.self, forKey: .sourceAppName)
        self.sourceBundleID = try c.decodeIfPresent(String.self, forKey: .sourceBundleID)
        self.isPinned = try c.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
        self.isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
        self.tags = try c.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.autoTags = try c.decodeIfPresent([String].self, forKey: .autoTags) ?? []
        self.hasEditableSidecar = try c.decodeIfPresent(Bool.self, forKey: .hasEditableSidecar) ?? false
        self.ocrPreviewText = try c.decodeIfPresent(String.self, forKey: .ocrPreviewText)
        self.highlightedSnippet = try c.decodeIfPresent(String.self, forKey: .highlightedSnippet)
    }
}

/// Record persisted for S3/cloud uploads (`jiest://uploads`, SPEC §11.5).
public struct UploadRecord: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public let filename: String
    public let publicURL: URL
    public let uploadedAt: Date
    public let byteCount: Int
    public let bucket: String
    public let objectKey: String

    public init(
        id: UUID = UUID(),
        filename: String,
        publicURL: URL,
        uploadedAt: Date = Date(),
        byteCount: Int,
        bucket: String,
        objectKey: String
    ) {
        self.id = id
        self.filename = filename
        self.publicURL = publicURL
        self.uploadedAt = uploadedAt
        self.byteCount = byteCount
        self.bucket = bucket
        self.objectKey = objectKey
    }
}

// MARK: - M1-1: Auto-Redaction Sensitive Entity Detection

/// Logical UI groupings for Auto-Redaction entity categories in Preferences → Privacy.
public enum SensitiveEntityGroup: String, Sendable, Codable, CaseIterable, Hashable {
    case core = "core"
    case devAndWeb = "dev_and_web"
    case financeAndCrypto = "finance_and_crypto"
    case globalAndLife = "global_and_life"
    case visualAndLayout = "visual_and_layout"
    case chineseAI = "chinese_ai"

    public var displayName: String {
        L10n.tr("redact.group.\(rawValue)")
    }

    public var kinds: [SensitiveEntityKind] {
        SensitiveEntityKind.allCases.filter { $0.group == self }
    }
}

/// Categories of sensitive data automatically detected for one-click redaction.
public enum SensitiveEntityKind: String, Sendable, Codable, CaseIterable, Hashable {
    // Core (default ON)
    case email
    case phone
    case ipv4
    case ipv6
    case apiKey
    case jwt
    case creditCard
    case cardSecurityCode
    case idCard
    case address
    case privateKey
    case birthday
    case face

    // Extended Opt-In: Dev & Web (default OFF)
    case qrAndBarcode
    case authCodesAndLicenses
    case signedAndShareLinks
    case httpSessionHeaders
    case cloudAndDevSecrets
    case localPathsAndIntranet

    // Extended Opt-In: Finance & Crypto (default OFF)
    case cryptoSecretsAndWallets
    case bankAndCardDetails
    case moneyFigures

    // Extended Opt-In: Global & Life (default OFF)
    case globalPhoneAndAddress
    case passportAndGlobalIDs
    case travelAndOrders
    case locationAndVehicles
    case socialAndAccountIDs
    case medicalAndHRRecords

    // Visual & Layout
    case officialSeals
    case chatNicknames
    case chatAvatars
    case chatMentions

    // Controlled independently of the rule category selection.
    case chinesePerson
    case chineseOrganization
    case chineseAddress

    public static let ruleKinds = allCases.filter { $0.group != .chineseAI }

    static let chatKinds: Set<Self> = [.chatNicknames, .chatAvatars, .chatMentions]

    public var isEnabledByDefault: Bool {
        group == .core || Self.chatKinds.contains(self)
    }

    public var group: SensitiveEntityGroup {
        switch self {
        case .email, .phone, .ipv4, .ipv6, .apiKey, .jwt, .creditCard, .cardSecurityCode, .idCard, .address, .privateKey, .birthday, .face:
            return .core
        case .qrAndBarcode, .authCodesAndLicenses, .signedAndShareLinks, .httpSessionHeaders,
             .cloudAndDevSecrets, .localPathsAndIntranet:
            return .devAndWeb
        case .cryptoSecretsAndWallets, .bankAndCardDetails, .moneyFigures:
            return .financeAndCrypto
        case .globalPhoneAndAddress, .passportAndGlobalIDs, .travelAndOrders,
             .locationAndVehicles, .socialAndAccountIDs, .medicalAndHRRecords:
            return .globalAndLife
        case .officialSeals, .chatNicknames, .chatAvatars, .chatMentions:
            return .visualAndLayout
        case .chinesePerson, .chineseOrganization, .chineseAddress:
            return .chineseAI
        }
    }

    public var displayName: String {
        switch self {
        case .email: return L10n.tr("redact.kind.email")
        case .phone: return L10n.tr("redact.kind.phone")
        case .ipv4: return L10n.tr("redact.kind.ipv4")
        case .ipv6: return L10n.tr("redact.kind.ipv6")
        case .apiKey: return L10n.tr("redact.kind.api_key")
        case .jwt: return L10n.tr("redact.kind.jwt")
        case .creditCard: return L10n.tr("redact.kind.credit_card")
        case .cardSecurityCode: return L10n.tr("redact.kind.card_security_code")
        case .idCard: return L10n.tr("redact.kind.id_card")
        case .address, .chineseAddress: return L10n.tr("redact.kind.address")
        case .chinesePerson: return L10n.tr("redact.kind.chinese_person")
        case .chineseOrganization: return L10n.tr("redact.kind.chinese_organization")
        case .privateKey: return L10n.tr("redact.kind.private_key")
        case .birthday: return L10n.tr("redact.kind.birthday")
        case .face: return L10n.tr("redact.kind.face")
        case .qrAndBarcode: return L10n.tr("redact.kind.qr_and_barcode")
        case .authCodesAndLicenses: return L10n.tr("redact.kind.auth_codes_and_licenses")
        case .signedAndShareLinks: return L10n.tr("redact.kind.signed_and_share_links")
        case .httpSessionHeaders: return L10n.tr("redact.kind.http_session_headers")
        case .cloudAndDevSecrets: return L10n.tr("redact.kind.cloud_and_dev_secrets")
        case .localPathsAndIntranet: return L10n.tr("redact.kind.local_paths_and_intranet")
        case .cryptoSecretsAndWallets: return L10n.tr("redact.kind.crypto_secrets_and_wallets")
        case .bankAndCardDetails: return L10n.tr("redact.kind.bank_and_card_details")
        case .moneyFigures: return L10n.tr("redact.kind.money_figures")
        case .globalPhoneAndAddress: return L10n.tr("redact.kind.global_phone_and_address")
        case .passportAndGlobalIDs: return L10n.tr("redact.kind.passport_and_global_ids")
        case .travelAndOrders: return L10n.tr("redact.kind.travel_and_orders")
        case .locationAndVehicles: return L10n.tr("redact.kind.location_and_vehicles")
        case .socialAndAccountIDs: return L10n.tr("redact.kind.social_and_account_ids")
        case .medicalAndHRRecords: return L10n.tr("redact.kind.medical_and_hr_records")
        case .officialSeals: return L10n.tr("redact.kind.official_seals")
        case .chatNicknames: return L10n.tr("redact.kind.chat_nicknames")
        case .chatAvatars: return L10n.tr("redact.kind.chat_avatars")
        case .chatMentions: return L10n.tr("redact.kind.chat_mentions")
        }
    }
}

/// Detected sensitive region in canonical top-left image pixel coordinates.
public struct SensitiveRegion: Sendable, Codable, Identifiable, Hashable {
    public let id: UUID
    public let kind: SensitiveEntityKind
    public let imageBoundingBox: CGRect
    public let matchedPreview: String?
    public let confidence: Float

    public init(
        id: UUID = UUID(),
        kind: SensitiveEntityKind,
        imageBoundingBox: CGRect,
        matchedPreview: String? = nil,
        confidence: Float = 1.0
    ) {
        self.id = id
        self.kind = kind
        self.imageBoundingBox = imageBoundingBox
        self.matchedPreview = matchedPreview
        self.confidence = confidence
    }
}

/// User configuration for one-click Auto-Redaction.
public struct AutoRedactionConfig: Sendable, Codable, Equatable {
    public var autoRedactOnCapture: Bool
    /// Supplement Vision OCR with local Presidio recognition for the selected categories.
    public var useRustPresidioKernel: Bool
    public var useChineseAI: Bool
    public var chineseAIPerson: Bool
    public var chineseAIOrganization: Bool
    public var chineseAIAddress: Bool

    public var chineseAIMask: UInt8 {
        guard useChineseAI else { return 0 }
        return (chineseAIPerson ? 1 : 0) | (chineseAIOrganization ? 2 : 0) | (chineseAIAddress ? 4 : 0)
    }

    public var enabledKinds: Set<SensitiveEntityKind>
    public var concealMode: ConcealMode
    public var concealIntensity: Int
    /// Bumped when new entity kinds are introduced so a one-time migration can enable them
    /// without turning a kind back on after the user disables it.
    private var kindSchema: Int

    private static let currentKindSchema = 4
    public static let defaultEnabledKinds: Set<SensitiveEntityKind> = Set(
        SensitiveEntityKind.allCases.filter(\.isEnabledByDefault)
    )
    /// Kinds that existed before address / private-key were split out into their own toggles.
    private static let legacyDefaultKinds: Set<SensitiveEntityKind> = [
        .email, .phone, .ipv4, .ipv6, .apiKey, .jwt, .creditCard, .idCard, .face
    ]

    private enum CodingKeys: String, CodingKey {
        case autoRedactOnCapture
        case useRustPresidioKernel
        case useChineseAI
        case chineseAIPerson
        case chineseAIOrganization
        case chineseAIAddress
        case enabledKinds
        case concealMode
        case concealIntensity
        case kindSchema
    }

    public init(
        autoRedactOnCapture: Bool = false,
        useRustPresidioKernel: Bool = false,
        useChineseAI: Bool = false,
        chineseAIPerson: Bool = true,
        chineseAIOrganization: Bool = true,
        chineseAIAddress: Bool = true,
        enabledKinds: Set<SensitiveEntityKind> = AutoRedactionConfig.defaultEnabledKinds,
        concealMode: ConcealMode = .mosaic,
        concealIntensity: Int = 6
    ) {
        self.autoRedactOnCapture = autoRedactOnCapture
        self.useRustPresidioKernel = useRustPresidioKernel
        self.useChineseAI = useChineseAI
        self.chineseAIPerson = chineseAIPerson
        self.chineseAIOrganization = chineseAIOrganization
        self.chineseAIAddress = chineseAIAddress
        self.enabledKinds = enabledKinds
        self.concealMode = concealMode
        self.concealIntensity = min(max(concealIntensity, 1), 9)
        self.kindSchema = Self.currentKindSchema
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.autoRedactOnCapture = try container.decodeIfPresent(Bool.self, forKey: .autoRedactOnCapture) ?? false
        self.useRustPresidioKernel = try container.decodeIfPresent(Bool.self, forKey: .useRustPresidioKernel) ?? false
        self.useChineseAI = try container.decodeIfPresent(Bool.self, forKey: .useChineseAI) ?? false
        self.chineseAIPerson = try container.decodeIfPresent(Bool.self, forKey: .chineseAIPerson) ?? true
        self.chineseAIOrganization = try container.decodeIfPresent(Bool.self, forKey: .chineseAIOrganization) ?? true
        self.chineseAIAddress = try container.decodeIfPresent(Bool.self, forKey: .chineseAIAddress) ?? true
        let decodedKinds = try container.decodeIfPresent(Set<SensitiveEntityKind>.self, forKey: .enabledKinds)
            ?? Self.defaultEnabledKinds
        self.concealMode = try container.decodeIfPresent(ConcealMode.self, forKey: .concealMode) ?? .mosaic
        let intensity = try container.decodeIfPresent(Int.self, forKey: .concealIntensity) ?? 6
        self.concealIntensity = min(max(intensity, 1), 9)
        let schema = try container.decodeIfPresent(Int.self, forKey: .kindSchema) ?? 0
        if schema < Self.currentKindSchema {
            var kinds = decodedKinds
            if schema < 1 {
                if kinds == Self.legacyDefaultKinds || kinds.contains(.apiKey) {
                    kinds.insert(.privateKey)
                }
                if kinds == Self.legacyDefaultKinds || kinds.contains(.phone) || kinds.contains(.idCard) {
                    kinds.insert(.address)
                }
            }
            if schema < 2 {
                if kinds == Self.legacyDefaultKinds || kinds.contains(.idCard) || kinds.contains(.address) {
                    kinds.insert(.birthday)
                }
            }
            if schema < 3 {
                if kinds == Self.legacyDefaultKinds || kinds.contains(.creditCard) || kinds.contains(.bankAndCardDetails) {
                    kinds.insert(.cardSecurityCode)
                }
            }
            // Upgrade the old defaults plus optional extras. Preserve partial selections.
            if schema < 4, kinds.isSuperset(of: SensitiveEntityGroup.core.kinds),
               kinds.isDisjoint(with: SensitiveEntityKind.chatKinds) {
                kinds.formUnion(SensitiveEntityKind.chatKinds)
            }
            self.enabledKinds = kinds
            self.kindSchema = Self.currentKindSchema
        } else {
            self.enabledKinds = decodedKinds
            self.kindSchema = schema
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(autoRedactOnCapture, forKey: .autoRedactOnCapture)
        try container.encode(useRustPresidioKernel, forKey: .useRustPresidioKernel)
        try container.encode(useChineseAI, forKey: .useChineseAI)
        try container.encode(chineseAIPerson, forKey: .chineseAIPerson)
        try container.encode(chineseAIOrganization, forKey: .chineseAIOrganization)
        try container.encode(chineseAIAddress, forKey: .chineseAIAddress)
        try container.encode(enabledKinds, forKey: .enabledKinds)
        try container.encode(concealMode, forKey: .concealMode)
        try container.encode(concealIntensity, forKey: .concealIntensity)
        try container.encode(kindSchema, forKey: .kindSchema)
    }
}

// MARK: - M1-3: Pinned Window Persistence Snapshot

/// Serializable snapshot of a floating pinned window for restoration across app restarts.
public struct PinnedWindowSnapshot: Sendable, Codable, Identifiable, Equatable {
    public let id: UUID
    public let imageFileName: String
    public let frame: CGRect
    public let scaleFactor: CGFloat
    public let zoomScale: CGFloat
    public let opacity: CGFloat
    public let isClickThrough: Bool
    public let title: String?

    public init(
        id: UUID,
        imageFileName: String,
        frame: CGRect,
        scaleFactor: CGFloat,
        zoomScale: CGFloat = 1.0,
        opacity: CGFloat = 1.0,
        isClickThrough: Bool = false,
        title: String? = nil
    ) {
        self.id = id
        self.imageFileName = imageFileName
        self.frame = frame
        self.scaleFactor = max(scaleFactor, 1.0)
        self.zoomScale = zoomScale
        self.opacity = min(max(opacity, 0.15), 1.0)
        self.isClickThrough = isClickThrough
        self.title = title
    }
}

// MARK: - M1-4: Editable Vector Sidecar Document

/// Non-destructive vector annotation & backdrop sidecar persisted alongside saved screenshots.
public struct EditableDocumentSidecar: Sendable, Codable, Equatable {
    public static let currentSchemaVersion = 2

    public let schemaVersion: Int
    public let documentID: UUID
    public let baseImageFileName: String
    public let scaleFactor: CGFloat
    public let cropRect: CGRect?
    public let rotation: DocumentRotation
    public let extendedCanvas: ExtendedCanvasInsets
    public let annotations: [Annotation]
    public let backdrop: BackdropConfig
    public let metadata: CaptureMetadata
    public let nextCounterValue: Int
    public let savedAt: Date
    var savedFileIdentity: String?

    public init(
        schemaVersion: Int = Self.currentSchemaVersion,
        documentID: UUID,
        baseImageFileName: String,
        scaleFactor: CGFloat,
        cropRect: CGRect?,
        rotation: DocumentRotation,
        extendedCanvas: ExtendedCanvasInsets,
        annotations: [Annotation],
        backdrop: BackdropConfig,
        metadata: CaptureMetadata,
        nextCounterValue: Int,
        savedAt: Date = Date()
    ) {
        self.schemaVersion = schemaVersion
        self.documentID = documentID
        self.baseImageFileName = baseImageFileName
        self.scaleFactor = max(scaleFactor, 1.0)
        self.cropRect = cropRect
        self.rotation = rotation
        self.extendedCanvas = extendedCanvas
        self.annotations = annotations
        self.backdrop = backdrop
        self.metadata = metadata
        self.nextCounterValue = max(1, nextCounterValue)
        self.savedAt = savedAt
    }
}

// MARK: - M2-5: AXUIElement Smart UI Element Detection

/// Represents an accessibility UI element detected under the cursor during interactive capture.
public struct DetectedUIElement: Sendable, Identifiable, Equatable {
    public let id: UUID
    public let role: String
    public let subrole: String?
    public let title: String?
    /// Screen frame in AppKit global coordinates (bottom-left origin).
    public let screenFrame: CGRect
    public let ownerPID: pid_t
    public let depthFromLeaf: Int

    public init(
        id: UUID = UUID(),
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        screenFrame: CGRect,
        ownerPID: pid_t,
        depthFromLeaf: Int = 0
    ) {
        self.id = id
        self.role = role
        self.subrole = subrole
        self.title = title
        self.screenFrame = screenFrame
        self.ownerPID = ownerPID
        self.depthFromLeaf = depthFromLeaf
    }

    public var displayBadge: String {
        let shortRole = role.replacingOccurrences(of: "AX", with: "")
        if let title, !title.isEmpty {
            return "\(shortRole): \(title.prefix(24))"
        }
        return shortRole
    }
}

// MARK: - M2-6: Structured OCR Modes & Result

/// Output formatting modes for Vision OCR (M2-6).
public enum StructuredOCRMode: String, Sendable, Codable, CaseIterable, Hashable {
    case plainText
    case markdownTable
    case codeBlock

    public var displayName: String {
        switch self {
        case .plainText: return L10n.tr("ocr.mode.plain_text")
        case .markdownTable: return L10n.tr("ocr.mode.markdown_table")
        case .codeBlock: return L10n.tr("ocr.mode.code_block")
        }
    }
}

/// Structured OCR result with Markdown table / indented code formatting.
public struct StructuredOCRResult: Sendable, Codable, Equatable {
    public let mode: StructuredOCRMode
    public let formattedText: String
    public let rawResult: OCRResult
    public let detectedColumns: Int
    public let detectedRows: Int

    public init(
        mode: StructuredOCRMode,
        formattedText: String,
        rawResult: OCRResult,
        detectedColumns: Int = 0,
        detectedRows: Int = 0
    ) {
        self.mode = mode
        self.formattedText = formattedText
        self.rawResult = rawResult
        self.detectedColumns = detectedColumns
        self.detectedRows = detectedRows
    }
}
