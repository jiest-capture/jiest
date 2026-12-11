import CoreGraphics
import Foundation

/// All interactive tools available inside the Jiest editor with single-key shortcuts (SPEC §5).
public enum ToolType: String, Sendable, Codable, CaseIterable, Hashable {
    case select
    case arrow          // a
    case line           // l
    case rectangle      // r
    case oval           // o
    case text           // t
    case freehand       // d
    case highlighter    // h
    case conceal        // b (Blur / Blur Text / Erase / Erase Text)
    case spotlight      // s
    case counter        // c
    case magnifier      // m
    case ruler          // hold 1/2 or arrows
    case imageOverlay
    case crop
    case ocr
    case colorSample

    public var displayName: String {
        switch self {
        case .select: return L10n.tr("tool.select")
        case .arrow: return L10n.tr("tool.arrow")
        case .line: return L10n.tr("tool.line")
        case .rectangle: return L10n.tr("tool.rectangle")
        case .oval: return L10n.tr("tool.oval")
        case .text: return L10n.tr("tool.text")
        case .freehand: return L10n.tr("tool.freehand")
        case .highlighter: return L10n.tr("tool.highlighter")
        case .conceal: return L10n.tr("tool.conceal")
        case .spotlight: return L10n.tr("tool.spotlight")
        case .counter: return L10n.tr("tool.counter")
        case .magnifier: return L10n.tr("tool.magnifier")
        case .ruler: return L10n.tr("tool.ruler")
        case .imageOverlay: return L10n.tr("tool.image_overlay")
        case .crop: return L10n.tr("tool.crop")
        case .ocr: return L10n.tr("tool.ocr")
        case .colorSample: return L10n.tr("tool.color_sample")
        }
    }

    /// Single-key instrument shortcuts (SPEC §5 & §14.1).
    public var shortcutKey: Character? {
        switch self {
        case .arrow: return "a"
        case .line: return "l"
        case .rectangle: return "r"
        case .oval: return "o"
        case .text: return "t"
        case .freehand: return "d"
        case .highlighter: return "h"
        case .conceal: return "b"
        case .spotlight: return "s"
        case .counter: return "c"
        case .magnifier: return "m"
        case .select, .ruler, .imageOverlay, .crop, .ocr, .colorSample:
            return nil
        }
    }

    public static func fromShortcutKey(_ key: Character) -> ToolType? {
        let lower = Character(String(key).lowercased())
        return allCases.first { $0.shortcutKey == lower }
    }

    public var systemImageName: String {
        switch self {
        case .select: return "cursorarrow"
        case .arrow: return "arrow.up.right"
        case .line: return "line.diagonal"
        case .rectangle: return "rectangle"
        case .oval: return "oval"
        case .text: return "t.square"
        case .freehand: return "scribble.variable"
        case .highlighter: return "highlighter"
        case .conceal: return "drop.halffull"
        case .spotlight: return "lightbulb.max"
        case .counter: return "1.circle.fill"
        case .magnifier: return "magnifyingglass.circle"
        case .ruler: return "ruler"
        case .imageOverlay: return "photo.badge.plus"
        case .crop: return "crop"
        case .ocr: return "text.viewfinder"
        case .colorSample: return "eyedropper"
        }
    }
}

/// Arrow head / shaft geometry (`scArrowType`, SPEC §5).
public enum ArrowType: String, Sendable, Codable, CaseIterable, Hashable {
    case shape      // Tapered filled arrow shape
    case line       // Stroked line arrow
    case double     // Double-headed arrow
}

/// Line stroke dash style (`scLineType`, SPEC §5).
public enum LineStyle: String, Sendable, Codable, CaseIterable, Hashable {
    case solid
    case dashed
}

/// Fill style shared by Rectangle, Oval, and Text (`scFill`, SPEC §5).
public enum AnnotationFillMode: String, Sendable, Codable, CaseIterable, Hashable {
    case transparent
    case translucent
    case opaque
}

/// Shape auto-correction mode for Freehand Drawing (`scShapeCorrection`, SPEC §5).
public enum FreehandShapeCorrection: String, Sendable, Codable, CaseIterable, Hashable {
    case none       // Raw smooth freehand blob
    case rectangle  // Auto-snap drawn stroke to rectangle
    case oval       // Auto-snap drawn stroke to oval
}

/// 5 Conceal / Redaction modes (`scConcealType`, SPEC §5).
public enum ConcealMode: String, Sendable, Codable, CaseIterable, Hashable {
    case blur       // Pixelate / Gaussian blur entire region
    case mosaic     // Crisp square-tile pixel mosaic
    case blurText   // OCR-targeted blur of detected text boxes only
    case erase      // Content-aware smart inpaint erase
    case eraseText  // OCR-targeted smart inpaint of detected text boxes only
}

/// Shape selector shared by Conceal and Spotlight (`scShape`, SPEC §5).
public enum AnnotationShape: String, Sendable, Codable, CaseIterable, Hashable {
    case rectangle
    case oval
}

public enum TextAlignmentMode: String, Sendable, Codable, CaseIterable, Hashable {
    case left
    case center
    case right
}

/// Visual styling properties applied to an annotation (mapped directly to the contextual sub-toolbar `svToolbar`).
public struct AnnotationStyle: Sendable, Codable, Hashable {
    public var strokeColor: BSColor
    /// Discrete size / stroke / intensity slider level `0.0...7.0` (8 ticks, default `2.0`).
    public var sizeLevel: Double
    public var opacity: CGFloat {
        didSet {
            let clamped = min(max(opacity, 0.0), 1.0)
            if clamped != opacity { opacity = clamped }
        }
    }
    public var cornerRadius: CGFloat
    public var hasShadow: Bool
    public var fillMode: AnnotationFillMode
    public var lineStyle: LineStyle
    public var arrowType: ArrowType
    public var arrowAlternateStyle: Bool
    public var isHandDrawn: Bool
    public var handDrawnSeed: UInt64
    public var shapeCorrection: FreehandShapeCorrection
    public var concealMode: ConcealMode
    public var concealShape: AnnotationShape
    /// Conceal intensity level `1...9` (keys `1`–`9` when selected).
    public var concealIntensity: Int
    public var spotlightShape: AnnotationShape
    /// Spotlight dimness `1...9` (10%..90%, keys `1`–`9` when selected).
    public var spotlightDimness: Int
    public var fontName: String
    public var textAlignment: TextAlignmentMode
    public var rulerUnit: MeasurementUnit
    public var magnifierZoomFactor: CGFloat
    /// Explicit border / stroke width in points (`1.0...32.0`); falls back to `sizeLevel` when `nil`.
    public var customBorderWidth: CGFloat? {
        didSet {
            if let value = customBorderWidth {
                let clamped = min(max(value, 1.0), 32.0)
                if clamped != value { customBorderWidth = clamped }
            }
        }
    }
    /// Explicit font size in points (`10.0...96.0`); falls back to `sizeLevel` when `nil`.
    public var customFontSize: CGFloat? {
        didSet {
            if let value = customFontSize {
                let clamped = min(max(value, 10.0), 96.0)
                if clamped != value { customFontSize = clamped }
            }
        }
    }
    /// Crisp square-tile mosaic block size in pixels (`4...48`, default `14`).
    public var mosaicGranularity: Int {
        didSet {
            let clamped = min(max(mosaicGranularity, 4), 48)
            if clamped != mosaicGranularity { mosaicGranularity = clamped }
        }
    }

    private enum CodingKeys: String, CodingKey {
        case strokeColor
        case sizeLevel
        case opacity
        case cornerRadius
        case hasShadow
        case fillMode
        case lineStyle
        case arrowType
        case arrowAlternateStyle
        case isHandDrawn
        case handDrawnSeed
        case shapeCorrection
        case concealMode
        case concealShape
        case concealIntensity
        case spotlightShape
        case spotlightDimness
        case fontName
        case textAlignment
        case rulerUnit
        case magnifierZoomFactor
        case customBorderWidth
        case customFontSize
        case mosaicGranularity
    }

    public init(
        strokeColor: BSColor = .annotationRed,
        sizeLevel: Double = 2.0,
        opacity: CGFloat = 1.0,
        cornerRadius: CGFloat = 4.0,
        hasShadow: Bool = true,
        fillMode: AnnotationFillMode = .transparent,
        lineStyle: LineStyle = .solid,
        arrowType: ArrowType = .shape,
        arrowAlternateStyle: Bool = false,
        isHandDrawn: Bool = false,
        handDrawnSeed: UInt64 = 1,
        shapeCorrection: FreehandShapeCorrection = .none,
        concealMode: ConcealMode = .blur,
        concealShape: AnnotationShape = .rectangle,
        concealIntensity: Int = 5,
        spotlightShape: AnnotationShape = .rectangle,
        spotlightDimness: Int = 5,
        fontName: String = "SF Pro Text",
        textAlignment: TextAlignmentMode = .left,
        rulerUnit: MeasurementUnit = .pixels,
        magnifierZoomFactor: CGFloat = 2.0,
        customBorderWidth: CGFloat? = nil,
        customFontSize: CGFloat? = nil,
        mosaicGranularity: Int = 14
    ) {
        self.strokeColor = strokeColor
        self.sizeLevel = min(max(sizeLevel, 0.0), 7.0)
        self.opacity = min(max(opacity, 0.0), 1.0)
        self.cornerRadius = max(0, cornerRadius)
        self.hasShadow = hasShadow
        self.fillMode = fillMode
        self.lineStyle = lineStyle
        self.arrowType = arrowType
        self.arrowAlternateStyle = arrowAlternateStyle
        self.isHandDrawn = isHandDrawn
        self.handDrawnSeed = handDrawnSeed
        self.shapeCorrection = shapeCorrection
        self.concealMode = concealMode
        self.concealShape = concealShape
        self.concealIntensity = min(max(concealIntensity, 1), 9)
        self.spotlightShape = spotlightShape
        self.spotlightDimness = min(max(spotlightDimness, 1), 9)
        self.fontName = fontName
        self.textAlignment = textAlignment
        self.rulerUnit = rulerUnit
        self.magnifierZoomFactor = min(max(magnifierZoomFactor, 1.5), 4.0)
        self.customBorderWidth = customBorderWidth.map { min(max($0, 1.0), 32.0) }
        self.customFontSize = customFontSize.map { min(max($0, 10.0), 96.0) }
        self.mosaicGranularity = min(max(mosaicGranularity, 4), 48)
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = AnnotationStyle()
        let strokeColor = try container.decodeIfPresent(BSColor.self, forKey: .strokeColor) ?? defaults.strokeColor
        let sizeLevel = try container.decodeIfPresent(Double.self, forKey: .sizeLevel) ?? defaults.sizeLevel
        let opacity = try container.decodeIfPresent(CGFloat.self, forKey: .opacity) ?? defaults.opacity
        let cornerRadius = try container.decodeIfPresent(CGFloat.self, forKey: .cornerRadius) ?? defaults.cornerRadius
        let hasShadow = try container.decodeIfPresent(Bool.self, forKey: .hasShadow) ?? defaults.hasShadow
        let fillMode = try container.decodeIfPresent(AnnotationFillMode.self, forKey: .fillMode) ?? defaults.fillMode
        let lineStyle = try container.decodeIfPresent(LineStyle.self, forKey: .lineStyle) ?? defaults.lineStyle
        let arrowType = try container.decodeIfPresent(ArrowType.self, forKey: .arrowType) ?? defaults.arrowType
        let arrowAlternateStyle = try container.decodeIfPresent(Bool.self, forKey: .arrowAlternateStyle) ?? defaults.arrowAlternateStyle
        let isHandDrawn = try container.decodeIfPresent(Bool.self, forKey: .isHandDrawn) ?? defaults.isHandDrawn
        let handDrawnSeed = try container.decodeIfPresent(UInt64.self, forKey: .handDrawnSeed) ?? defaults.handDrawnSeed
        let shapeCorrection = try container.decodeIfPresent(FreehandShapeCorrection.self, forKey: .shapeCorrection) ?? defaults.shapeCorrection
        let concealMode = try container.decodeIfPresent(ConcealMode.self, forKey: .concealMode) ?? defaults.concealMode
        let concealShape = try container.decodeIfPresent(AnnotationShape.self, forKey: .concealShape) ?? defaults.concealShape
        let concealIntensity = try container.decodeIfPresent(Int.self, forKey: .concealIntensity) ?? defaults.concealIntensity
        let spotlightShape = try container.decodeIfPresent(AnnotationShape.self, forKey: .spotlightShape) ?? defaults.spotlightShape
        let spotlightDimness = try container.decodeIfPresent(Int.self, forKey: .spotlightDimness) ?? defaults.spotlightDimness
        let fontName = try container.decodeIfPresent(String.self, forKey: .fontName) ?? defaults.fontName
        let textAlignment = try container.decodeIfPresent(TextAlignmentMode.self, forKey: .textAlignment) ?? defaults.textAlignment
        let rulerUnit = try container.decodeIfPresent(MeasurementUnit.self, forKey: .rulerUnit) ?? defaults.rulerUnit
        let magnifierZoomFactor = try container.decodeIfPresent(CGFloat.self, forKey: .magnifierZoomFactor) ?? defaults.magnifierZoomFactor
        let customBorderWidth = try container.decodeIfPresent(CGFloat.self, forKey: .customBorderWidth)
        let customFontSize = try container.decodeIfPresent(CGFloat.self, forKey: .customFontSize)
        let mosaicGranularity = try container.decodeIfPresent(Int.self, forKey: .mosaicGranularity) ?? defaults.mosaicGranularity

        self.init(
            strokeColor: strokeColor,
            sizeLevel: sizeLevel,
            opacity: opacity,
            cornerRadius: cornerRadius,
            hasShadow: hasShadow,
            fillMode: fillMode,
            lineStyle: lineStyle,
            arrowType: arrowType,
            arrowAlternateStyle: arrowAlternateStyle,
            isHandDrawn: isHandDrawn,
            handDrawnSeed: handDrawnSeed,
            shapeCorrection: shapeCorrection,
            concealMode: concealMode,
            concealShape: concealShape,
            concealIntensity: concealIntensity,
            spotlightShape: spotlightShape,
            spotlightDimness: spotlightDimness,
            fontName: fontName,
            textAlignment: textAlignment,
            rulerUnit: rulerUnit,
            magnifierZoomFactor: magnifierZoomFactor,
            customBorderWidth: customBorderWidth,
            customFontSize: customFontSize,
            mosaicGranularity: mosaicGranularity
        )
    }

    /// Maps `customBorderWidth` (`1...32`) if set, otherwise maps `sizeLevel` (`0...7`) to logical stroke thickness.
    public var resolvedStrokeWidth: CGFloat {
        if let customBorderWidth {
            return min(max(customBorderWidth, 1.0), 32.0)
        }
        return CGFloat(2.0 + sizeLevel * 2.0)
    }

    /// Maps `customFontSize` (`10...96`) if set, otherwise maps `sizeLevel` (`0...7`) to font point size.
    public var resolvedFontSize: CGFloat {
        if let customFontSize {
            return min(max(customFontSize, 10.0), 96.0)
        }
        return CGFloat(14.0 + sizeLevel * 4.0)
    }

    /// Maps `spotlightDimness` (`1...9`) to opacity `0.1...0.9`.
    public var resolvedSpotlightDimOpacity: CGFloat {
        CGFloat(spotlightDimness) * 0.1
    }
}

/// Geometry and semantic payload of an annotation in canonical document pixel coordinates (top-left origin).
public enum AnnotationKind: Sendable, Codable, Hashable {
    case line(start: CGPoint, end: CGPoint)
    case arrow(start: CGPoint, end: CGPoint, controlPoint: CGPoint?)
    case rectangle(rect: CGRect)
    case oval(rect: CGRect)
    case text(origin: CGPoint, boxSize: CGSize?, content: String)
    case freehand(points: [CGPoint])
    case highlighter(points: [CGPoint])
    case conceal(rect: CGRect, mode: ConcealMode, shape: AnnotationShape, textBoxes: [CGRect]?)
    case spotlight(rect: CGRect, shape: AnnotationShape)
    case counter(position: CGPoint, label: String, pointerAngleRadians: CGFloat?, pointerVisible: Bool)
    case magnifier(sourceCenter: CGPoint, sourceRadius: CGFloat, calloutCenter: CGPoint, calloutRadius: CGFloat)
    case ruler(start: CGPoint, end: CGPoint, unit: MeasurementUnit)
    case imageOverlay(rect: CGRect, pngData: Data, isSemiTransparent: Bool, cornerRadius: CGFloat)
}

/// Single vector-editable annotation layer on the canvas.
public struct Annotation: Sendable, Codable, Identifiable, Hashable {
    public let id: UUID
    public var kind: AnnotationKind
    public var style: AnnotationStyle
    public var zIndex: Int
    public var isLocked: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        kind: AnnotationKind,
        style: AnnotationStyle = AnnotationStyle(),
        zIndex: Int = 0,
        isLocked: Bool = false,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.kind = kind
        self.style = style
        self.zIndex = zIndex
        self.isLocked = isLocked
        self.createdAt = createdAt
    }

    /// Axis-aligned bounding box in canonical document coordinates for hit-testing, snapping, and extended canvas sizing.
    public var boundingBox: CGRect {
        let pad = style.resolvedStrokeWidth
        switch kind {
        case .line(let start, let end):
            return Self.rectFromPoints([start, end]).insetBy(dx: -pad, dy: -pad)
        case .arrow(let start, let end, let control):
            var pts = [start, end]
            if let control { pts.append(control) }
            return Self.rectFromPoints(pts).insetBy(dx: -max(pad * 2, 12), dy: -max(pad * 2, 12))
        case .rectangle(let rect), .oval(let rect):
            return rect.standardized.insetBy(dx: -pad * 0.5, dy: -pad * 0.5)
        case .freehand(let points), .highlighter(let points):
            return Self.rectFromPoints(points).insetBy(dx: -pad, dy: -pad)
        case .text(let origin, let boxSize, let content):
            if let boxSize {
                return CGRect(origin: origin, size: boxSize)
            }
            let fontSize = style.resolvedFontSize
            let estWidth = max(44, CGFloat(max(content.count, 1)) * fontSize * 0.62)
            let estHeight = fontSize * 1.45
            return CGRect(x: origin.x, y: origin.y, width: estWidth, height: estHeight)
        case .conceal(let rect, _, _, _), .spotlight(let rect, _), .imageOverlay(let rect, _, _, _):
            return rect.standardized
        case .counter(let position, _, _, let pointerVisible):
            let radius = max(style.resolvedFontSize * 0.85, 16) + (pointerVisible ? 8 : 0)
            return CGRect(x: position.x - radius, y: position.y - radius, width: radius * 2, height: radius * 2)
        case .magnifier(let srcCenter, let srcRadius, let calloutCenter, let calloutRadius):
            let srcRect = CGRect(x: srcCenter.x - srcRadius, y: srcCenter.y - srcRadius, width: srcRadius * 2, height: srcRadius * 2)
            let outRect = CGRect(x: calloutCenter.x - calloutRadius, y: calloutCenter.y - calloutRadius, width: calloutRadius * 2, height: calloutRadius * 2)
            return srcRect.union(outRect)
        case .ruler(let start, let end, _):
            return Self.rectFromPoints([start, end]).insetBy(dx: -16, dy: -16)
        }
    }

    private static func rectFromPoints(_ points: [CGPoint]) -> CGRect {
        guard let first = points.first else { return .zero }
        var minX = first.x
        var maxX = first.x
        var minY = first.y
        var maxY = first.y
        for pt in points.dropFirst() {
            minX = min(minX, pt.x)
            maxX = max(maxX, pt.x)
            minY = min(minY, pt.y)
            maxY = max(maxY, pt.y)
        }
        return CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
    }
}
