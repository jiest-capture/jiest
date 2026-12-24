import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Mutually exclusive editor popover / inspector surfaces.
enum EditorPopoverKind: Equatable, Sendable {
    case backdrop
    case resize
    case export
    case structuredOCR
    case autoRedact
    case color
    case zoom
    case unredactedCopyConfirm
}

/// Main state & command coordinator for a single Jiest Editor Window (`SPEC §4, §5, §6`).
@MainActor
final class EditorViewModel: ObservableObject {
    static let maxRecentColorsCount: Int = 6
    static let minZoomLevel: CGFloat = 0.1
    static let maxZoomLevel: CGFloat = 16.0
    static let zoomLogMin: Double = log2(Double(minZoomLevel))
    static let zoomLogMax: Double = log2(Double(maxZoomLevel))
    static let zoomPresetLevels: [CGFloat] = [0.25, 0.5, 1.0, 2.0, 4.0, 8.0]
    private static let recentColorsDefaultsKey = "jiest.editor.recentColorsHex"

    let session: any CanvasSessionControlling
    let preferencesStore: PreferencesStore
    let canvas: CanvasModuleServices
    let tools: ToolsModuleServices
    let system: SystemModuleServices
    weak var coordinator: (any AppCoordinating)?

    // MARK: - Synced Canvas State

    @Published var activeTool: ToolType
    @Published var style: AnnotationStyle
    @Published var selectedAnnotation: Annotation?
    @Published var selectedAnnotationCount: Int = 0
    @Published var activeSelectionRect: CGRect?
    @Published var zoomLevel: CGFloat
    @Published var measurementUnit: MeasurementUnit
    @Published var snapToObjects: Bool
    @Published var canUndo: Bool
    @Published var canRedo: Bool
    @Published var canRestorePrevious: Bool
    @Published var canGoToNext: Bool
    @Published var hasCrop: Bool
    @Published var documentPixelSize: CGSize
    @Published var documentPointSize: CGSize
    @Published var backdrop: BackdropConfig

    // MARK: - Inspector & Popover Presentation

    @Published var isBackdropInspectorVisible: Bool = false
    @Published var isCommandPalettePresented: Bool = false
    @Published var isShortcutSheetPresented: Bool = false
    @Published var isLayerPanelVisible: Bool = false
    @Published var layerRevision: Int = 0
    @Published var isColorPopoverPresented: Bool = false
    @Published var isZoomPopoverPresented: Bool = false
    @Published var isResizePopoverPresented: Bool = false
    @Published var isExportPopoverPresented: Bool = false
    @Published var isAutoRedactPopoverPresented: Bool = false
    @Published var isStructuredOCRPopoverPresented: Bool = false
    @Published var isUnredactedCopyPopoverPresented: Bool = false
    @Published var hasAcknowledgedUnredactedRisk: Bool = false
    @Published var recentColors: [BSColor] = []

    // MARK: - Smart Redaction, Structured OCR & Subject Lift State

    @Published var lastDetectedSensitiveRegions: [SensitiveRegion] = []
    @Published var selectedRedactionRegionIDs: Set<UUID> = []
    @Published var isScanningRedaction: Bool = false
    @Published var structuredOCRMode: StructuredOCRMode = .markdownTable
    @Published var lastStructuredOCRResult: StructuredOCRResult?
    @Published var isRunningStructuredOCR: Bool = false
    @Published var liftedSubjectImage: CGImage?
    @Published var isLiftingSubject: Bool = false

    var isScanningSensitiveRegions: Bool {
        get { isScanningRedaction }
        set { isScanningRedaction = newValue }
    }

    // MARK: - Window Preferences

    @Published var alwaysOnTop: Bool
    @Published var largerWindow: Bool

    // MARK: - Color Helper & Contrast Checker

    @Published var hoveredColor: BSColor = .white
    @Published var colorFormat: ColorCopyFormat
    @Published var contrastStandard: ContrastStandard
    @Published var contrastForeground: BSColor = .black
    @Published var contrastBackground: BSColor = .white

    // MARK: - Resize Popover Form State

    @Published var resizeWidthText: String = ""
    @Published var resizeHeightText: String = ""
    @Published var lockAspectRatio: Bool = true

    // MARK: - Counter Label Editing

    @Published var counterLabelInput: String = "1"
    @Published var counterUseAlphabeticSequence: Bool = false

    // MARK: - Callbacks to Window Controller

    var onAlwaysOnTopChanged: (@MainActor (Bool) -> Void)?
    var onLargerWindowChanged: (@MainActor (Bool) -> Void)?
    var onBackdropInspectorVisibilityChanged: (@MainActor (Bool) -> Void)?
    var onCommitPendingInlineEdits: (@MainActor () -> Void)?
    var onRequestCloseWindow: (@MainActor () -> Bool)?
    var onRequestOpenInNewWindow: (@MainActor () -> Void)?

    private struct RedactionUndoTransaction {
        let preBatchIDs: [UUID]
        let postBatchIDs: [UUID]
        let stepCount: Int
    }

    private var cancellables: Set<AnyCancellable> = []
    private var isSyncingFromSession = false
    private var lastNonMosaicConcealMode: ConcealMode
    private var structuredOCRTask: Task<Void, Never>?
    private var activeStructuredOCRToken: UUID?
    private var redactionScanTask: Task<Void, Never>?
    private var scanSource: ScreenshotDocument?
    private var ocrSource: ScreenshotDocument?
    private var liftSource: ScreenshotDocument?
    private var quickOCRTask: Task<Void, Never>?
    @Published private(set) var scanFailed = false
    private var subjectLiftTask: Task<Void, Never>?
    private var undoBatchTransactions: [RedactionUndoTransaction] = []
    private var redoBatchTransactions: [RedactionUndoTransaction] = []

    init(
        session: any CanvasSessionControlling,
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.session = session
        session.returnToSelectAfterDrawing = preferencesStore.preferences.returnToSelectAfterDrawing
        self.preferencesStore = preferencesStore
        self.canvas = canvas
        self.tools = tools
        self.system = system
        self.coordinator = coordinator

        let prefs = preferencesStore.preferences
        let doc = session.document

        let initialStyle = session.currentStyle
        self.activeTool = session.activeTool
        self.style = initialStyle
        self.lastNonMosaicConcealMode = (initialStyle.concealMode != .mosaic) ? initialStyle.concealMode : .blur
        self.selectedAnnotation = doc.annotations.first { $0.id == session.selectedAnnotationID }
        self.selectedAnnotationCount = session.selectedAnnotationIDSet.count
        self.activeSelectionRect = session.activeSelectionRect
        self.zoomLevel = session.zoomLevel
        self.measurementUnit = session.measurementUnit
        self.snapToObjects = session.snapToObjects
        self.canUndo = session.canUndo
        self.canRedo = session.canRedo
        self.canRestorePrevious = system.sessionHistory.canRestorePrevious
        self.canGoToNext = system.sessionHistory.canGoToNext
        self.hasCrop = doc.cropRect != nil
        self.documentPixelSize = doc.pixelSize
        self.documentPointSize = doc.pointSize
        self.backdrop = doc.backdrop
        self.alwaysOnTop = prefs.mainWindowAlwaysOnTop
        self.largerWindow = prefs.largerDefaultWindow
        self.colorFormat = prefs.defaultColorFormat
        self.contrastStandard = prefs.defaultContrastStandard
        self.counterUseAlphabeticSequence = session.counterUseAlphabeticSequence
        self.counterLabelInput = session.nextCounterLabel

        if let initialHovered = session.hoveredPixelColor {
            self.hoveredColor = initialHovered
            self.contrastBackground = initialHovered
            self.contrastForeground = initialHovered.relativeLuminance > 0.45 ? .black : .white
        } else {
            let centerPt = CGPoint(x: doc.baseImage.width / 2, y: doc.baseImage.height / 2)
            if let sampled = tools.imageProcessing.samplePixelColor(at: centerPt, in: doc.baseImage) {
                self.hoveredColor = sampled
                self.contrastBackground = sampled
                self.contrastForeground = sampled.relativeLuminance > 0.45 ? .black : .white
            }
        }

        self.recentColors = Self.loadRecentColors()
        syncResizeFieldsFromDocument()
        bindStreams()
    }

    private func bindStreams() {
        session.stateDidChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.syncFromSession()
            }
            .store(in: &cancellables)

        session.zoomDidChange
            .receive(on: RunLoop.main)
            .sink { [weak self] zoom in
                guard let self else { return }
                if abs(self.zoomLevel - zoom) > 0.0001 {
                    self.zoomLevel = zoom
                }
            }
            .store(in: &cancellables)

        session.hoveredColorDidChange
            .receive(on: RunLoop.main)
            .sink { [weak self] color in
                guard let self, let color else { return }
                self.hoveredColor = color
            }
            .store(in: &cancellables)

        preferencesStore.$preferences
            .receive(on: RunLoop.main)
            .sink { [weak self] prefs in
                guard let self else { return }
                if self.alwaysOnTop != prefs.mainWindowAlwaysOnTop {
                    self.alwaysOnTop = prefs.mainWindowAlwaysOnTop
                    self.onAlwaysOnTopChanged?(prefs.mainWindowAlwaysOnTop)
                }
                if self.largerWindow != prefs.largerDefaultWindow {
                    self.largerWindow = prefs.largerDefaultWindow
                    self.onLargerWindowChanged?(prefs.largerDefaultWindow)
                }
                if self.colorFormat != prefs.defaultColorFormat {
                    self.colorFormat = prefs.defaultColorFormat
                }
                if self.contrastStandard != prefs.defaultContrastStandard {
                    self.contrastStandard = prefs.defaultContrastStandard
                }
                if self.session.measurementUnit != prefs.measurementUnit {
                    self.session.measurementUnit = prefs.measurementUnit
                    self.measurementUnit = prefs.measurementUnit
                    self.syncResizeFieldsFromDocument()
                }
                if self.session.snapToObjects != prefs.snapToObjects {
                    self.session.snapToObjects = prefs.snapToObjects
                    self.snapToObjects = prefs.snapToObjects
                }
            }
            .store(in: &cancellables)

        let redactionConfigPublisher: AnyPublisher<(AutoRedactionConfig, RedactionRulesPayload), Never> = Publishers.CombineLatest(
            preferencesStore.$preferences.map(\.autoRedactionConfig).removeDuplicates(),
            system.redactionRulesVault.$runtimePayload.removeDuplicates()
        )
        .dropFirst()
        .receive(on: RunLoop.main)
        .eraseToAnyPublisher()
        redactionConfigPublisher
            .sink { [weak self] _ in
                guard let self else { return }
                self.redactionScanTask?.cancel()
                self.isScanningRedaction = false
                self.lastDetectedSensitiveRegions = []
                self.selectedRedactionRegionIDs = []
                if self.isAutoRedactPopoverPresented {
                    self.scanSensitiveRegions()
                }
            }
            .store(in: &cancellables)
    }

    func syncFromSession() {
        isSyncingFromSession = true
        defer { isSyncingFromSession = false }

        let doc = session.document
        if let ocrSource, !canPublish(ocrSource) {
            self.ocrSource = nil
            lastStructuredOCRResult = nil
        }
        if let liftSource, !canPublish(liftSource) {
            self.liftSource = nil
            liftedSubjectImage = nil
        }
        if let scanSource, !doc.hasSameContent(as: scanSource) {
            invalidateScan()
        }
        if !doc.outputBlocked && isUnredactedCopyPopoverPresented {
            isUnredactedCopyPopoverPresented = false
            hasAcknowledgedUnredactedRisk = false
        }
        activeTool = session.activeTool
        activeSelectionRect = session.activeSelectionRect
        zoomLevel = session.zoomLevel
        measurementUnit = session.measurementUnit
        snapToObjects = session.snapToObjects
        canUndo = session.canUndo
        canRedo = session.canRedo
        if !session.canUndo && !undoBatchTransactions.isEmpty {
            undoBatchTransactions.removeAll()
        }
        if !session.canRedo && !redoBatchTransactions.isEmpty {
            redoBatchTransactions.removeAll()
        }
        canRestorePrevious = system.sessionHistory.canRestorePrevious
        canGoToNext = system.sessionHistory.canGoToNext
        hasCrop = doc.cropRect != nil
        documentPixelSize = doc.pixelSize
        documentPointSize = doc.pointSize
        backdrop = doc.backdrop

        let selected = doc.annotations.first { $0.id == session.selectedAnnotationID }
        selectedAnnotation = selected
        selectedAnnotationCount = session.selectedAnnotationIDSet.count
        var syncedStyle = selected?.style ?? session.currentStyle
        if let selected {
            switch selected.kind {
            case .conceal(_, let mode, let shape, _):
                syncedStyle.concealMode = mode
                syncedStyle.concealShape = shape
            case .spotlight(_, let shape):
                syncedStyle.spotlightShape = shape
            case .ruler(_, _, let unit):
                syncedStyle.rulerUnit = unit
            default:
                break
            }
        }
        style = syncedStyle
        layerRevision &+= 1
        if syncedStyle.concealMode != .mosaic {
            lastNonMosaicConcealMode = syncedStyle.concealMode
        }

        counterUseAlphabeticSequence = session.counterUseAlphabeticSequence
        if case .counter(_, let label, _, _) = selected?.kind {
            counterLabelInput = label
        } else {
            counterLabelInput = session.nextCounterLabel
        }

        syncResizeFieldsFromDocument()
    }

    // MARK: - Computed Display Helpers

    var shouldShowSubToolbar: Bool {
        if selectedAnnotation != nil { return true }
        switch activeTool {
        case .select, .crop, .ocr, .colorSample:
            return false
        default:
            return true
        }
    }

    /// Semantic tool whose contextual options should populate `svToolbar`.
    var subToolbarContextTool: ToolType {
        if let selected = selectedAnnotation {
            switch selected.kind {
            case .arrow: return .arrow
            case .line: return .line
            case .rectangle: return .rectangle
            case .oval: return .oval
            case .text: return .text
            case .freehand: return .freehand
            case .highlighter: return .highlighter
            case .conceal: return .conceal
            case .spotlight: return .spotlight
            case .counter: return .counter
            case .magnifier: return .magnifier
            case .ruler: return .ruler
            case .imageOverlay: return .imageOverlay
            case .callout: return .callout
            case .keycap: return .keycap
            case .watermark: return .watermark
            case .polyline: return .polyline
            }
        }
        return activeTool
    }

    var formattedHoveredColor: String {
        colorFormat.format(hoveredColor)
    }

    var formattedZoomPercentage: String {
        "\(Int((zoomLevel * 100.0).rounded()))%"
    }

    var sizeDescription: String {
        activeSelectionRect != nil
            ? L10n.tr("editor.size_description.selection")
            : L10n.tr("editor.size_description.image")
    }

    var formattedSizeString: String {
        let scale = max(session.document.scaleFactor, 1.0)
        let rawSize = activeSelectionRect?.standardized.size ?? documentPixelSize
        let width: Int
        let height: Int
        if measurementUnit == .points {
            width = Int((rawSize.width / scale).rounded())
            height = Int((rawSize.height / scale).rounded())
        } else {
            width = Int(rawSize.width.rounded())
            height = Int(rawSize.height.rounded())
        }
        return "\(width)×\(height) \(measurementUnit.shortLabel.lowercased())"
    }

    var contrastResult: ColorContrastResult {
        ColorContrastCalculator.evaluate(foreground: contrastForeground, background: contrastBackground)
    }

    var apcaReadabilityLabel: String {
        let absLc = abs(contrastResult.apcaLc)
        if absLc >= 90 { return L10n.tr("contrast.apca.preferred_body") }
        if absLc >= 75 { return L10n.tr("contrast.apca.body_14pt") }
        if absLc >= 60 { return L10n.tr("contrast.apca.readable") }
        if absLc >= 45 { return L10n.tr("contrast.apca.large_headlines") }
        if absLc >= 30 { return L10n.tr("contrast.apca.spot_placeholder") }
        return L10n.tr("contrast.apca.low")
    }

    var selectedOverlayInfo: (id: UUID, isSemiTransparent: Bool)? {
        guard let selected = selectedAnnotation,
              case .imageOverlay(_, _, let semi, _) = selected.kind else {
            return nil
        }
        return (selected.id, semi)
    }

    var hasSelectedRuler: Bool {
        if case .ruler = selectedAnnotation?.kind { return true }
        return false
    }

    var hasSelectedArrow: Bool {
        if case .arrow = selectedAnnotation?.kind { return true }
        return false
    }

    var isMosaicToolSelected: Bool {
        activeTool == .conceal && style.concealMode == .mosaic
    }

    var isBlurEraseToolSelected: Bool {
        activeTool == .conceal && style.concealMode != .mosaic
    }

    var subToolbarTitle: String {
        if subToolbarContextTool == .conceal && style.concealMode == .mosaic {
            return L10n.tr("tool.mosaic")
        }
        return subToolbarContextTool.displayName
    }

    // MARK: - Tool & Style Mutations

    func selectTool(_ tool: ToolType) {
        if tool == .ocr {
            runOCR()
            return
        }
        if tool == .colorSample {
            isColorPopoverPresented.toggle()
            return
        }
        session.isToolLocked = false
        session.activeTool = tool
        if tool != .select {
            session.selectedAnnotationID = nil
        }
        syncFromSession()
    }

    func lockTool(_ tool: ToolType) {
        session.isToolLocked = true
        session.activeTool = tool
        syncFromSession()
    }

    func applyBackdropPreset(_ preset: BackdropPreset) {
        var next = preset.backdrop
        next.isEnabled = true
        updateBackdrop { current in
            current = next
        }
    }

    func saveCurrentBackdropPreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = BackdropPreset(name: trimmed, backdrop: backdrop, isBuiltIn: false)
        preferencesStore.update { prefs in
            prefs.backdropPresets.removeAll { $0.name == trimmed && !$0.isBuiltIn }
            prefs.backdropPresets.append(preset)
        }
    }

    func applyAnnotationStylePreset(_ preset: AnnotationStylePreset) {
        selectTool(preset.toolType)
        style = preset.style
        session.currentStyle = preset.style
        syncFromSession()
    }

    func saveCurrentAnnotationStylePreset(named name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let preset = AnnotationStylePreset(name: trimmed, toolType: activeTool, style: style)
        preferencesStore.update { prefs in
            prefs.annotationStylePresets.removeAll { $0.name == trimmed && $0.toolType == self.activeTool }
            prefs.annotationStylePresets.append(preset)
        }
    }

    /// Selects the dedicated Mosaic tool (`.conceal` with `concealMode = .mosaic`).
    func selectMosaicTool() {
        session.activeTool = .conceal
        session.selectedAnnotationID = nil
        selectedAnnotation = nil
        var next = session.currentStyle
        next.concealMode = .mosaic
        session.currentStyle = next
        preferencesStore.update { $0.defaultAnnotationStyle = next }
        syncFromSession()
    }

    /// Selects the Blur / Erase conceal tool, restoring the last non-mosaic conceal mode (default `.blur`).
    func selectBlurEraseTool() {
        let targetMode = (lastNonMosaicConcealMode != .mosaic) ? lastNonMosaicConcealMode : .blur
        session.activeTool = .conceal
        session.selectedAnnotationID = nil
        selectedAnnotation = nil
        var next = session.currentStyle
        next.concealMode = targetMode
        session.currentStyle = next
        preferencesStore.update { $0.defaultAnnotationStyle = next }
        syncFromSession()
    }

    func exitSubToolbar() {
        session.selectedAnnotationID = nil
        session.activeTool = .select
        syncFromSession()
    }

    func updateStyle(_ mutate: (inout AnnotationStyle) -> Void) {
        var next = style
        mutate(&next)
        guard next != style else { return }

        style = next
        if next.concealMode != .mosaic {
            lastNonMosaicConcealMode = next.concealMode
        }
        preferencesStore.update { $0.defaultAnnotationStyle = next }

        session.currentStyle = next

        // Sync selected annotation from session: `CanvasSession.currentStyle.didSet` already applies
        // style & kind updates (including clearing stale conceal `textBoxes`) under a single undo snapshot.
        // Only fall back to `session.updateAnnotation` for stub sessions whose setter doesn't auto-apply.
        if let selectedID = session.selectedAnnotationID,
           let liveSelected = session.document.annotations.first(where: { $0.id == selectedID }) {
            let needsKindSync: Bool
            switch liveSelected.kind {
            case .conceal(_, let mode, let shape, _):
                needsKindSync = (mode != next.concealMode || shape != next.concealShape)
            case .spotlight(_, let shape):
                needsKindSync = (shape != next.spotlightShape)
            case .ruler(_, _, let unit):
                needsKindSync = (unit != next.rulerUnit)
            default:
                needsKindSync = false
            }

            if liveSelected.style != next || needsKindSync {
                var updated = liveSelected
                updated.style = next
                switch updated.kind {
                case .conceal(let rect, let oldMode, _, let textBoxes):
                    let newBoxes = (oldMode != next.concealMode) ? nil : textBoxes
                    updated.kind = .conceal(
                        rect: rect,
                        mode: next.concealMode,
                        shape: next.concealShape,
                        textBoxes: newBoxes
                    )
                case .spotlight(let rect, _):
                    updated.kind = .spotlight(rect: rect, shape: next.spotlightShape)
                case .ruler(let start, let end, _):
                    updated.kind = .ruler(start: start, end: end, unit: next.rulerUnit)
                default:
                    break
                }
                selectedAnnotation = updated
                session.updateAnnotation(updated)
            } else {
                selectedAnnotation = liveSelected
            }
        }
    }

    /// Updates `strokeColor` RGB while preserving the user's chosen `style.opacity`.
    func setStrokeColor(_ color: BSColor) {
        let normalized = color.withAlpha(1.0)
        updateStyle { $0.strokeColor = normalized }
        recordRecentColor(normalized)
    }

    func recordRecentColor(_ color: BSColor) {
        let normalized = color.withAlpha(1.0)
        let hex = normalized.hexString.uppercased()
        var updated = recentColors.filter { $0.hexString.uppercased() != hex }
        updated.insert(normalized, at: 0)
        if updated.count > Self.maxRecentColorsCount {
            updated = Array(updated.prefix(Self.maxRecentColorsCount))
        }
        recentColors = updated
        if !UIRuntimeEnvironment.isUnitTestHost {
            UserDefaults.standard.set(updated.map(\.hexString), forKey: Self.recentColorsDefaultsKey)
        }
    }

    private static func loadRecentColors() -> [BSColor] {
        guard !UIRuntimeEnvironment.isUnitTestHost,
              let hexes = UserDefaults.standard.stringArray(forKey: recentColorsDefaultsKey) else {
            return []
        }
        var seen: Set<String> = []
        var loaded: [BSColor] = []
        for hex in hexes {
            let key = hex.uppercased()
            guard !seen.contains(key), let parsed = BSColor(hex: hex) else { continue }
            seen.insert(key)
            loaded.append(parsed.withAlpha(1.0))
            if loaded.count >= maxRecentColorsCount { break }
        }
        return loaded
    }

    /// Toggles high-contrast outer outline for transparent text annotations.
    func setTextOutline(_ enabled: Bool) {
        updateStyle { $0.hasTextOutline = enabled }
    }

    func bringSelectedToFront() {
        session.bringSelectedToFront()
        syncFromSession()
    }

    func bringSelectedForward() {
        session.bringSelectedForward()
        syncFromSession()
    }

    func sendSelectedBackward() {
        session.sendSelectedBackward()
        syncFromSession()
    }

    func sendSelectedToBack() {
        session.sendSelectedToBack()
        syncFromSession()
    }

    func alignSelectedAnnotations(_ alignment: AnnotationAlignment) {
        session.alignSelectedAnnotations(alignment)
        syncFromSession()
    }

    func distributeSelectedAnnotations(_ axis: AnnotationDistributionAxis) {
        session.distributeSelectedAnnotations(axis)
        syncFromSession()
    }

    /// Updates annotation opacity (`0.1...1.0`) for active style and any selected annotation.
    func setOpacity(_ value: CGFloat) {
        let clamped = min(max(value, 0.1), 1.0)
        updateStyle { $0.opacity = clamped }
    }

    /// Updates explicit border/stroke width in points (`1...32`) for active style and any selected annotation.
    func setBorderWidth(_ width: CGFloat) {
        let clamped = min(max(width, 1.0), 32.0)
        updateStyle { $0.customBorderWidth = clamped }
    }

    /// Updates explicit text font size in points (`10...96`) for active style and any selected annotation.
    func setFontSize(_ size: CGFloat) {
        let clamped = min(max(size, 10.0), 96.0)
        updateStyle { $0.customFontSize = clamped }
    }

    /// Updates square-tile mosaic granularity in pixels (`4...48`) for active style and any selected mosaic annotation.
    func setMosaicGranularity(_ granularity: Int) {
        let clamped = min(max(granularity, 4), 48)
        updateStyle { $0.mosaicGranularity = clamped }
    }

    /// Swaps start (tail) and end (arrowhead tip) on the currently selected arrow annotation.
    @discardableResult
    func reverseSelectedArrowDirection() -> Bool {
        let reversed = session.reverseSelectedArrowDirection()
        if reversed {
            syncFromSession()
        }
        return reversed
    }

    func setConcealIntensity(_ level: Int) {
        let clamped = min(max(level, 1), 9)
        guard style.concealIntensity != clamped else { return }
        session.setSelectedConcealIntensity(clamped)
        style.concealIntensity = clamped
        preferencesStore.update { $0.defaultAnnotationStyle.concealIntensity = clamped }
        if let selectedID = session.selectedAnnotationID {
            selectedAnnotation = session.document.annotations.first { $0.id == selectedID }
        }
    }

    func setSpotlightDimness(_ level: Int) {
        let clamped = min(max(level, 1), 9)
        guard style.spotlightDimness != clamped else { return }
        session.setSelectedSpotlightDimness(clamped)
        style.spotlightDimness = clamped
        preferencesStore.update { $0.defaultAnnotationStyle.spotlightDimness = clamped }
        if let selectedID = session.selectedAnnotationID {
            selectedAnnotation = session.document.annotations.first { $0.id == selectedID }
        }
    }

    func randomizeHandDrawn() {
        session.randomizeHandDrawnSeed()
        syncFromSession()
    }

    func overrideCounterLabel(_ label: String) {
        let trimmed = String(label.prefix(3))
        counterLabelInput = trimmed
        guard !trimmed.isEmpty else { return }
        if case .counter = selectedAnnotation?.kind {
            session.overrideSelectedCounterLabel(trimmed)
        } else if let numeric = Int(trimmed), numeric >= 1 {
            session.setNextCounterValue(numeric)
            syncFromSession()
        } else if counterUseAlphabeticSequence, let first = trimmed.uppercased().unicodeScalars.first,
                  first.value >= 65 && first.value <= 90 {
            session.setNextCounterValue(Int(first.value - 64))
            syncFromSession()
        }
    }

    func setCounterUseAlphabeticSequence(_ enabled: Bool) {
        session.counterUseAlphabeticSequence = enabled
        syncFromSession()
    }

    func trimUniformBorders() {
        let trimmed = session.trimUniformBorders()
        syncFromSession()
        if !trimmed {
            showHUD(title: L10n.tr("hud.trim_uniform_borders_none"), subtitle: nil, symbol: "crop")
        }
    }

    func expandCanvas(padding: CGFloat = 40) {
        session.expandCanvas(top: padding, left: padding, bottom: padding, right: padding)
        syncFromSession()
    }

    func convertSelectedRulerToDoubleArrow() {
        session.convertSelectedRulerToDoubleArrow()
        syncFromSession()
    }

    func toggleSelectedOverlayTransparency() {
        guard let info = selectedOverlayInfo else { return }
        session.toggleOverlayTransparency(id: info.id)
        syncFromSession()
    }

    func exportSelectedOverlayCompareGIF() {
        guard let info = selectedOverlayInfo else { return }
        do {
            let gifData = try session.exportCompareGIF(overlayID: info.id)
            let folderURL = URL(
                fileURLWithPath: (preferencesStore.preferences.saveFolderPath as NSString).expandingTildeInPath,
                isDirectory: true
            )
            let engine = FilenameTemplateEngine()
            let ctx = FilenameTemplateEngine.Context(
                date: Date(),
                metadata: session.document.metadata,
                pixelSize: session.document.pixelSize
            )
            let targetURL = engine.makeUniqueFileURL(
                in: folderURL,
                template: "\(preferencesStore.preferences.filenameTemplate)-compare",
                fileExtension: "gif",
                context: ctx
            )
            try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
            try gifData.write(to: targetURL, options: .atomic)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            showHUD(title: L10n.tr("hud.saved_compare_gif"), subtitle: targetURL.lastPathComponent, symbol: "film")
        } catch {
            showHUD(title: L10n.tr("hud.compare_gif_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    // MARK: - Selection, Crop, Transform & Navigation

    func cropToSelection() {
        guard let rect = session.activeSelectionRect, rect.width >= 1, rect.height >= 1 else { return }
        session.applyCrop(rect)
        syncFromSession()
    }

    func resetCrop() {
        session.resetCrop()
        syncFromSession()
    }

    func imprintSelectionSize() {
        session.imprintSelectionSize()
        syncFromSession()
    }

    func quickConcealSelection() {
        guard let rect = session.activeSelectionRect, rect.width >= 1, rect.height >= 1 else { return }
        let annotation = Annotation(
            kind: .conceal(
                rect: rect.standardized,
                mode: style.concealMode,
                shape: style.concealShape,
                textBoxes: nil
            ),
            style: style
        )
        session.addAnnotation(annotation)
        session.activeSelectionRect = nil
        syncFromSession()
    }

    func resetSelection() {
        session.activeSelectionRect = nil
        session.selectedAnnotationID = nil
        syncFromSession()
    }

    func rotateClockwise() {
        session.rotateClockwise()
        syncFromSession()
    }

    func rotateCounterclockwise() {
        session.rotateCounterclockwise()
        syncFromSession()
    }

    func rasterize() {
        do {
            try session.rasterize()
            syncFromSession()
            showHUD(title: L10n.tr("hud.merged_annotations"), subtitle: L10n.tr("hud.rasterized_subtitle"), symbol: "square.stack.3d.down.right")
        } catch {
            showHUD(title: L10n.tr("hud.rasterize_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func toggleMeasurementUnit() {
        var unit = session.measurementUnit
        unit.toggle()
        session.measurementUnit = unit
        measurementUnit = unit
        preferencesStore.update { $0.measurementUnit = unit }
        syncResizeFieldsFromDocument()
    }

    func setMeasurementUnit(_ unit: MeasurementUnit) {
        session.measurementUnit = unit
        measurementUnit = unit
        preferencesStore.update { $0.measurementUnit = unit }
        syncResizeFieldsFromDocument()
    }

    func toggleSnapToObjects() {
        let next = !session.snapToObjects
        session.snapToObjects = next
        snapToObjects = next
        preferencesStore.update { $0.snapToObjects = next }
    }

    func toggleAlwaysOnTop() {
        let next = !alwaysOnTop
        alwaysOnTop = next
        preferencesStore.update { $0.mainWindowAlwaysOnTop = next }
        onAlwaysOnTopChanged?(next)
    }

    func toggleLargerWindow() {
        let next = !largerWindow
        largerWindow = next
        preferencesStore.update { $0.largerDefaultWindow = next }
        onLargerWindowChanged?(next)
    }

    // MARK: - Zoom

    static func zoomLevelToLogSlider(_ zoom: CGFloat) -> Double {
        let clamped = min(max(Double(zoom), Double(minZoomLevel)), Double(maxZoomLevel))
        return log2(clamped)
    }

    static func logSliderToZoomLevel(_ sliderValue: Double) -> CGFloat {
        let clamped = min(max(sliderValue, zoomLogMin), zoomLogMax)
        return min(max(CGFloat(pow(2.0, clamped)), minZoomLevel), maxZoomLevel)
    }

    func setZoomLevel(_ value: CGFloat) {
        let clamped = min(max(value, Self.minZoomLevel), Self.maxZoomLevel)
        session.zoomLevel = clamped
        zoomLevel = clamped
    }

    func zoomIn() { session.zoomIn(); syncFromSession() }
    func zoomOut() { session.zoomOut(); syncFromSession() }
    func zoomToFit() { session.zoomToFit(); syncFromSession() }
    func zoomToActualSize() { session.zoomToActualSize(); syncFromSession() }
    func zoomToSelection() { session.zoomToSelection(); syncFromSession() }

    // MARK: - Resize

    func syncResizeFieldsFromDocument() {
        let size = session.document.pixelSize
        resizeWidthText = "\(Int(size.width.rounded()))"
        resizeHeightText = "\(Int(size.height.rounded()))"
    }

    func updateResizeWidth(_ text: String) {
        resizeWidthText = text
        guard lockAspectRatio, let newW = Double(text), newW > 0 else { return }
        let current = session.document.pixelSize
        guard current.width > 0 else { return }
        let ratio = Double(current.height / current.width)
        resizeHeightText = "\(max(1, Int((newW * ratio).rounded())))"
    }

    func updateResizeHeight(_ text: String) {
        resizeHeightText = text
        guard lockAspectRatio, let newH = Double(text), newH > 0 else { return }
        let current = session.document.pixelSize
        guard current.height > 0 else { return }
        let ratio = Double(current.width / current.height)
        resizeWidthText = "\(max(1, Int((newH * ratio).rounded())))"
    }

    func applyResizePreset(_ preset: ResizePreset) {
        do {
            try session.applyResizePreset(preset)
            syncFromSession()
            isResizePopoverPresented = false
            showHUD(title: L10n.tr("hud.resized_preset", preset.displayName), subtitle: formattedSizeString, symbol: "arrow.up.left.and.arrow.down.right")
        } catch {
            showHUD(title: L10n.tr("hud.resize_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func applyCustomResize() {
        guard let w = Int(resizeWidthText), let h = Int(resizeHeightText), w > 0, h > 0 else { return }
        let spec = CanvasResizeSpec(
            targetPixelWidth: w,
            targetPixelHeight: h,
            maintainAspectRatio: lockAspectRatio,
            interpolation: .highQuality
        )
        do {
            try session.applyResize(spec)
            syncFromSession()
            isResizePopoverPresented = false
            showHUD(title: L10n.tr("hud.resized_image"), subtitle: "\(w)×\(h) px", symbol: "arrow.up.left.and.arrow.down.right")
        } catch {
            showHUD(title: L10n.tr("hud.resize_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    // MARK: - Color Helper & Contrast Checker

    func setColorFormat(_ format: ColorCopyFormat) {
        colorFormat = format
        preferencesStore.update { $0.defaultColorFormat = format }
    }

    func setContrastStandard(_ standard: ContrastStandard) {
        contrastStandard = standard
        preferencesStore.update { $0.defaultContrastStandard = standard }
    }

    func toggleContrastStandard() {
        let next: ContrastStandard = (contrastStandard == .wcag21) ? .apca : .wcag21
        setContrastStandard(next)
    }

    func swapContrastColors() {
        let tmp = contrastForeground
        contrastForeground = contrastBackground
        contrastBackground = tmp
    }

    func copyColor(_ color: BSColor, hudTitleKey: String = "hud.copied_color_value") {
        let formatted = colorFormat.format(color)
        system.exportClipboard.copyTextToClipboard(formatted)
        showHUD(title: L10n.tr(hudTitleKey, formatted), subtitle: colorFormat.displayName, symbol: "eyedropper")
    }

    func sampleHoveredPixel(at imagePoint: CGPoint) {
        if let color = tools.imageProcessing.samplePixelColor(at: imagePoint, in: session.document.baseImage) {
            hoveredColor = color
        }
    }

    func copyHoveredPixelColor() {
        copyColor(hoveredColor, hudTitleKey: "hud.copied_color_value")
    }

    func copyDarkestTextColor(around point: CGPoint) {
        if let sampled = tools.imageProcessing.sampleDarkestTextColor(
            around: point,
            radius: 10,
            in: session.document.baseImage
        ) {
            hoveredColor = sampled
            contrastForeground = sampled
            copyColor(sampled, hudTitleKey: "hud.copied_text_color_value")
        }
    }

    func copyAverageSelectionColor() {
        let rect = session.activeSelectionRect ?? session.document.effectivePixelRect
        if let sampled = tools.imageProcessing.sampleAverageColor(in: rect, of: session.document.baseImage) {
            hoveredColor = sampled
            copyColor(sampled, hudTitleKey: "hud.copied_avg_color_value")
        }
    }

    // MARK: - Unified Popover & Inspector Mutual Exclusion

    var hasAnyOpenPopover: Bool {
        isColorPopoverPresented
            || isZoomPopoverPresented
            || isResizePopoverPresented
            || isExportPopoverPresented
            || isAutoRedactPopoverPresented
            || isStructuredOCRPopoverPresented
            || isUnredactedCopyPopoverPresented
    }

    func dismissAllPopovers(except keeping: EditorPopoverKind? = nil) {
        if keeping != .color && isColorPopoverPresented {
            isColorPopoverPresented = false
        }
        if keeping != .zoom && isZoomPopoverPresented {
            isZoomPopoverPresented = false
        }
        if keeping != .resize && isResizePopoverPresented {
            isResizePopoverPresented = false
        }
        if keeping != .export && isExportPopoverPresented {
            isExportPopoverPresented = false
        }
        if keeping != .autoRedact && isAutoRedactPopoverPresented {
            isAutoRedactPopoverPresented = false
        }
        if keeping != .structuredOCR && isStructuredOCRPopoverPresented {
            isStructuredOCRPopoverPresented = false
        }
        if keeping != .unredactedCopyConfirm && isUnredactedCopyPopoverPresented {
            isUnredactedCopyPopoverPresented = false
            hasAcknowledgedUnredactedRisk = false
        }
        if keeping != .backdrop && isBackdropInspectorVisible {
            isBackdropInspectorVisible = false
            onBackdropInspectorVisibilityChanged?(false)
        }
    }

    func setBackdropInspectorVisible(_ visible: Bool) {
        if visible {
            dismissAllPopovers(except: .backdrop)
        }
        guard isBackdropInspectorVisible != visible else { return }
        isBackdropInspectorVisible = visible
        if visible && !backdrop.isEnabled {
            updateBackdrop { $0.isEnabled = true }
        }
        onBackdropInspectorVisibilityChanged?(visible)
    }

    func toggleBackdropInspector() {
        setBackdropInspectorVisible(!isBackdropInspectorVisible)
    }

    func toggleColorPopover() {
        let next = !isColorPopoverPresented
        if next {
            dismissAllPopovers(except: .color)
        }
        isColorPopoverPresented = next
    }

    func toggleZoomPopover() {
        let next = !isZoomPopoverPresented
        if next {
            dismissAllPopovers(except: .zoom)
        }
        isZoomPopoverPresented = next
    }

    func toggleResizePopover() {
        let next = !isResizePopoverPresented
        if next {
            syncResizeFieldsFromDocument()
            dismissAllPopovers(except: .resize)
        }
        isResizePopoverPresented = next
    }

    func toggleExportPopover() {
        let next = !isExportPopoverPresented
        if next {
            dismissAllPopovers(except: .export)
        }
        isExportPopoverPresented = next
    }

    func updateBackdrop(_ mutate: (inout BackdropConfig) -> Void) {
        var next = backdrop
        mutate(&next)
        backdrop = next
        session.updateBackdrop(next)
        // Persist style/slider preferences without forcing backdrop enabled on future fresh captures
        var persistedDefaults = next
        persistedDefaults.isEnabled = false
        preferencesStore.update { $0.defaultBackdrop = persistedDefaults }
    }

    func removeBackdrop() {
        session.removeBackdrop()
        preferencesStore.update { $0.defaultBackdrop.isEnabled = false }
        syncFromSession()
        setBackdropInspectorVisible(false)
    }

    func randomizeBackdropGradient() {
        let palette = BSTheme.backdropGradientPresets
        let randomSeed = UInt64.random(in: 1...UInt64.max)
        let pick = palette.randomElement()
        updateBackdrop { cfg in
            cfg.isEnabled = true
            cfg.mode = .colormix
            cfg.gradientSeed = randomSeed
            if let pick {
                cfg.gradientFrom = pick.from
                cfg.gradientTo = pick.to
            }
        }
    }

    func reverseBackdropGradient() {
        updateBackdrop { cfg in
            let from = cfg.gradientFrom
            cfg.gradientFrom = cfg.gradientTo
            cfg.gradientTo = from
        }
    }

    func applyAutoCropForBackdrop() {
        let nextAutoCrop = !backdrop.autoCrop
        updateBackdrop { cfg in
            cfg.isEnabled = true
            cfg.autoCrop = nextAutoCrop
        }
        showHUD(
            title: L10n.tr(nextAutoCrop ? "hud.backdrop_auto_crop_enabled" : "hud.backdrop_auto_crop_disabled"),
            subtitle: L10n.tr("hud.backdrop_auto_crop_subtitle"),
            symbol: "crop"
        )
    }

    func chooseCustomBackdropImage() {
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .heic, .webP, .tiff, .image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url {
            updateBackdrop { cfg in
                cfg.isEnabled = true
                cfg.mode = .image
                cfg.customImageURL = url
                cfg.wallpaperPresetID = nil
            }
        }
    }

    // MARK: - Export, OCR, Pin, History & Esc Behavior

    /// Renders full-resolution document (`downscaleTo1x: false`) so downstream export services
    /// (`ExportAndClipboardService` / `AppCoordinator`) apply the single canonical 1× downscale + 72 DPI metadata.
    func renderCurrentImage(includeBackdrop: Bool? = nil, downscaleOverride: Bool = false) throws -> CGImage {
        onCommitPendingInlineEdits?()
        try session.document.requireOutputReady()
        let useBackdrop = includeBackdrop ?? session.document.backdrop.isEnabled
        return try session.renderFinalImage(
            includeBackdrop: useBackdrop,
            downscaleTo1x: downscaleOverride
        )
    }

    @discardableResult
    func copyImage() -> Bool {
        do {
            let rendered = try renderCurrentImage()
            if let coordinator {
                try coordinator.copyRenderedImage(rendered, scaleFactor: session.document.scaleFactor)
            } else {
                try system.exportClipboard.copyImageToClipboard(
                    rendered,
                    scaleFactor: session.document.scaleFactor,
                    preferences: preferencesStore.preferences
                )
            }
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            showHUD(title: L10n.tr("hud.copied_to_clipboard"), subtitle: nil, symbol: "doc.on.clipboard")
            return true
        } catch {
            showHUD(title: L10n.tr("hud.copy_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            return false
        }
    }

    @discardableResult
    func finishAndCopyToClipboard() -> Bool {
        if session.document.outputBlocked {
            dismissAllPopovers(except: .unredactedCopyConfirm)
            hasAcknowledgedUnredactedRisk = false
            isUnredactedCopyPopoverPresented = true
            return false
        }
        return onRequestCloseWindow?() ?? copyImage()
    }

    func cancelUnredactedCopyPopover() {
        isUnredactedCopyPopoverPresented = false
        hasAcknowledgedUnredactedRisk = false
    }

    @discardableResult
    func confirmUnredactedFinishAndCopy() -> Bool {
        guard hasAcknowledgedUnredactedRisk else {
            return false
        }
        isUnredactedCopyPopoverPresented = false
        hasAcknowledgedUnredactedRisk = false
        redactionScanTask?.cancel()
        redactionScanTask = nil
        isScanningRedaction = false
        scanSource = nil
        scanFailed = false
        lastDetectedSensitiveRegions = []
        selectedRedactionRegionIDs = []
        session.setOutputBlocked(false)
        return onRequestCloseWindow?() ?? copyImage()
    }

    func copyBase64() {
        do {
            let rendered = try renderCurrentImage()
            try coordinator?.copyRenderedImageAsBase64(rendered, scaleFactor: session.document.scaleFactor)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            showHUD(title: L10n.tr("hud.copied_base64"), subtitle: nil, symbol: "chevron.left.forwardslash.chevron.right")
        } catch {
            showHUD(title: L10n.tr("hud.copy_base64_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func saveImage(
        formatOverride: ImageExportFormat? = nil, chooseDestination: Bool = false,
        completion: (@MainActor (Result<URL, Error>) -> Void)? = nil
    ) {
        let rendered: CGImage
        do {
            rendered = try renderCurrentImage()
        } catch {
            showHUD(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            completion?(.failure(error))
            return
        }

        let snapshot = session.document
        let finish: @MainActor (Result<URL, Error>) -> Void = { [weak self, session] result in
            switch result {
            case .success(let url):
                self?.onCommitPendingInlineEdits?()
                if session.document.hasSameContent(as: snapshot), !session.document.outputBlocked {
                    session.markSaved(at: url)
                }
                self?.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                self?.showHUD(title: L10n.tr("hud.saved"), subtitle: url.lastPathComponent, symbol: "checkmark.circle")
            case .failure(JiestError.captureCancelled):
                break
            case .failure(let error):
                self?.showHUD(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            }
            completion?(result)
        }

        var preferences = preferencesStore.preferences
        if let formatOverride { preferences.saveFormat = formatOverride }
        if !chooseDestination {
            do {
                let url: URL
                if let coordinator {
                    url = try coordinator.saveDocument(
                        snapshot, renderedImage: rendered, customURL: nil, formatOverride: formatOverride
                    )
                } else {
                    url = try system.exportClipboard.saveImage(
                        rendered, metadata: snapshot.metadata, preferences: preferences, customURL: nil
                    )
                }
                finish(.success(url))
                return
            } catch JiestError.fileWriteFailed(let reason) {
                showHUD(title: L10n.tr("hud.save_folder_unavailable"), subtitle: reason, symbol: "exclamationmark.triangle")
            } catch {
                finish(.failure(error))
                return
            }
        }

        if let coordinator {
            coordinator.saveRenderedImageAs(
                rendered, document: snapshot, formatOverride: formatOverride, completion: finish
            )
        } else {
            system.exportClipboard.presentSaveAsPanel(
                for: rendered, metadata: snapshot.metadata, preferences: preferences, completion: finish
            )
        }
    }

    func exportVectorPDF() {
        saveImage(formatOverride: .pdf)
    }

    private var lastChosenSaveFolderURL: URL?

    @discardableResult
    func saveImage(to directoryURL: URL, formatOverride: ImageExportFormat? = nil) -> URL? {
        onCommitPendingInlineEdits?()
        do {
            let rendered = try renderCurrentImage()
            let savedURL: URL
            if let coordinator {
                savedURL = try coordinator.saveDocument(
                    session.document,
                    renderedImage: rendered,
                    customURL: nil,
                    formatOverride: formatOverride,
                    destinationFolderURL: directoryURL
                )
            } else {
                var folderPrefs = preferencesStore.preferences
                folderPrefs.saveFolderPath = directoryURL.path
                if let formatOverride {
                    folderPrefs.saveFormat = formatOverride
                }
                savedURL = try system.exportClipboard.saveImage(
                    rendered,
                    metadata: session.document.metadata,
                    preferences: folderPrefs,
                    customURL: nil
                )
            }
            lastChosenSaveFolderURL = directoryURL
            session.markSaved(at: savedURL)
            let latestDoc = session.document
            system.sessionHistory.updateCurrent(latestDoc)
            coordinator?.uiServices.captureStack.updateDocument(latestDoc)
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            showHUD(
                title: L10n.tr("hud.saved"),
                subtitle: "\(directoryURL.lastPathComponent)/\(savedURL.lastPathComponent)",
                symbol: "checkmark.circle"
            )
            return savedURL
        } catch {
            showHUD(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            return nil
        }
    }

    func promptAndSaveToFolder() {
        onCommitPendingInlineEdits?()
        guard !UIRuntimeEnvironment.isUnitTestHost else { return }

        let openPanel = NSOpenPanel()
        openPanel.title = L10n.tr("editor.save_folder_panel.title")
        openPanel.prompt = L10n.tr("common.save")
        openPanel.canChooseDirectories = true
        openPanel.canChooseFiles = false
        openPanel.canCreateDirectories = true
        openPanel.allowsMultipleSelection = false

        let fileManager = FileManager.default
        if let lastFolder = lastChosenSaveFolderURL, fileManager.fileExists(atPath: lastFolder.path) {
            openPanel.directoryURL = lastFolder
        } else {
            let defaultFolder = (preferencesStore.preferences.saveFolderPath as NSString).expandingTildeInPath
            let defaultURL = URL(fileURLWithPath: defaultFolder, isDirectory: true)
            if fileManager.fileExists(atPath: defaultURL.path) {
                openPanel.directoryURL = defaultURL
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        openPanel.begin { [weak self] response in
            Task { @MainActor [weak self] in
                guard let self, response == .OK, let folderURL = openPanel.url else { return }
                _ = self.saveImage(to: folderURL)
            }
        }
    }

    func saveImageAs() {
        saveImage(chooseDestination: true)
    }

    func uploadImage() {
        do {
            let rendered = try renderCurrentImage()
            coordinator?.uploadRenderedImage(rendered, metadata: session.document.metadata)
        } catch {
            showHUD(title: L10n.tr("hud.upload_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func pinCurrentImage() {
        do {
            let rendered = try renderCurrentImage()
            coordinator?.pinImage(
                rendered,
                scaleFactor: session.document.scaleFactor,
                title: session.document.metadata.sourceWindowTitle
            )
        } catch {
            showHUD(title: L10n.tr("hud.pin_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func printCurrentImage() {
        do {
            let rendered = try renderCurrentImage()
            system.exportClipboard.printImage(rendered, scaleFactor: session.document.scaleFactor)
        } catch {
            showHUD(title: L10n.tr("hud.print_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func shareCurrentImage(relativeTo view: NSView?) {
        do {
            let rendered = try renderCurrentImage()
            let cleanSavedURL = session.document.isDirty ? nil : session.document.lastSavedURL
            system.exportClipboard.presentShareSheet(
                for: rendered,
                fileURL: cleanSavedURL,
                relativeTo: view
            )
        } catch {
            showHUD(title: L10n.tr("hud.share_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func runOCR() {
        do {
            let selection = session.activeSelectionRect
            // When OCRing an active selection, render without backdrop so selection rect coordinates match exactly.
            let includeBackdrop = (selection == nil) && session.document.backdrop.isEnabled
            let rendered = try renderCurrentImage(includeBackdrop: includeBackdrop)
            if let app = coordinator as? AppCoordinator {
                let source = session.document
                quickOCRTask?.cancel()
                quickOCRTask = app.recognizeForClipboard(on: rendered, region: selection) { [weak self] in
                    self?.canPublish(source) == true
                }
            } else {
                coordinator?.performOCR(on: rendered, region: selection)
            }
        } catch {
            showHUD(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func performAutoRedaction() {
        presentAutoRedactPopover()
    }

    private func canPublish(_ source: ScreenshotDocument) -> Bool {
        !session.document.outputBlocked && session.document.hasSameContent(as: source)
    }

    /// Runs structured OCR (Markdown Table or Indented Code Block) and copies the formatted result to clipboard (M2-6).
    func runStructuredOCR(mode: StructuredOCRMode) {
        guard !isRunningStructuredOCR else { return }
        let selection = session.activeSelectionRect
        let includeBackdrop = (selection == nil) && session.document.backdrop.isEnabled
        guard let rendered = try? renderCurrentImage(includeBackdrop: includeBackdrop) else { return }
        let primaryLang = preferencesStore.preferences.primaryOCRLanguage
        let ocr = tools.ocr
        let source = session.document
        let token = UUID()
        activeStructuredOCRToken = token
        structuredOCRMode = mode
        isRunningStructuredOCR = true

        structuredOCRTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeStructuredOCRToken == token {
                    self.isRunningStructuredOCR = false
                    self.structuredOCRTask = nil
                }
            }
            do {
                let result = try await ocr.recognizeStructuredText(
                    in: rendered,
                    regionOfInterest: selection,
                    mode: mode,
                    primaryLanguage: primaryLang
                )
                guard !Task.isCancelled else { return }
                guard !result.formattedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.showHUD(title: L10n.tr("hud.no_text_or_qr"), subtitle: nil, symbol: "text.viewfinder")
                    return
                }
                guard self.canPublish(source) else { return }
                self.system.exportClipboard.copyTextToClipboard(result.formattedText)
                self.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                let titleKey: String
                switch mode {
                case .markdownTable: titleKey = "hud.structured_ocr.table_copied"
                case .codeBlock: titleKey = "hud.structured_ocr.code_copied"
                case .plainText: titleKey = "hud.text_copied"
                }
                self.showHUD(title: L10n.tr(titleKey), subtitle: nil, symbol: "doc.on.clipboard")
            } catch {
                guard !Task.isCancelled else { return }
                self.showHUD(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        }
    }

    /// Extracts the foreground subject onto a transparent canvas, copies it, and pins it to screen (M2-6).
    func performSubjectLift() {
        guard !isLiftingSubject else { return }
        guard let sourceImage = makeSubjectLiftSourceImage() else { return }
        let source = session.document
        let scale = session.document.scaleFactor
        let imageProcessing = tools.imageProcessing
        isLiftingSubject = true

        subjectLiftTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isLiftingSubject = false
                self.subjectLiftTask = nil
            }
            do {
                let lifted = try await imageProcessing.extractForegroundSubject(from: sourceImage)
                guard !Task.isCancelled, self.canPublish(source) else { return }
                try self.system.exportClipboard.copyImageToClipboard(
                    lifted,
                    scaleFactor: scale,
                    preferences: self.preferencesStore.preferences
                )
                self.coordinator?.pinImage(
                    lifted,
                    scaleFactor: scale,
                    title: self.session.document.metadata.sourceWindowTitle
                )
                self.coordinator?.uiServices.menuBar.flashConfirmationIcon()
                self.showHUD(
                    title: L10n.tr("hud.subject_lift.copied"),
                    subtitle: L10n.tr("hud.subject_lift.subtitle"),
                    symbol: "scissors"
                )
            } catch {
                guard !Task.isCancelled else { return }
                self.showHUD(
                    title: L10n.tr("hud.subject_lift.failed"),
                    subtitle: self.subjectLiftErrorSubtitle(for: error),
                    symbol: "exclamationmark.triangle"
                )
            }
        }
    }

    func addCapture() {
        coordinator?.appendCaptureToActiveEditor()
    }

    func restorePreviousPic() {
        coordinator?.restorePreviousPic()
    }

    func goToNextPic() {
        coordinator?.goToNextPic()
    }

    func makeDragOutPayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?)? {
        guard let rendered = try? renderCurrentImage() else {
            showHUD(title: L10n.tr("redact.output_failed"), subtitle: nil, symbol: "exclamationmark.triangle")
            return nil
        }
        let provider = system.exportClipboard.makeFilePromiseProvider(
            for: rendered,
            metadata: session.document.metadata,
            preferences: preferencesStore.preferences
        )
        let preview = NSImage(cgImage: rendered, size: NSSize(width: rendered.width, height: rendered.height))
        return (provider, preview)
    }

    /// Handles `Esc` key according to Jiest UX & Preferences (SPEC §4.1).
    /// Returns `true` when the editor window should hide/close.
    @discardableResult
    func handleEscapeKey() -> Bool {
        if hasAnyOpenPopover {
            dismissAllPopovers(except: .backdrop)
            return false
        }
        if liftedSubjectImage != nil {
            dismissLiftedSubject()
            return false
        }
        if isBackdropInspectorVisible {
            setBackdropInspectorVisible(false)
            return false
        }
        if session.selectedAnnotationID != nil || !session.selectedAnnotationIDSet.isEmpty {
            session.selectedAnnotationID = nil
            session.setSelectedAnnotationIDs([])
            syncFromSession()
            return false
        }
        if session.activeSelectionRect != nil {
            session.activeSelectionRect = nil
            syncFromSession()
            return false
        }
        if session.activeTool != .select {
            session.activeTool = .select
            syncFromSession()
            return false
        }

        return true
    }

    func copyContrastRatio() {
        let text: String
        if contrastStandard == .wcag21 {
            text = String(format: "%.2f:1", contrastResult.wcagRatio)
        } else {
            text = contrastResult.apcaSummary
        }
        system.exportClipboard.copyTextToClipboard(text)
        showHUD(title: L10n.tr("hud.copied_contrast_ratio"), subtitle: text, symbol: "doc.on.clipboard")
    }

    func setBackdropFrameStyle(_ frameStyle: BackdropFrameStyle) {
        updateBackdrop { cfg in
            cfg.isEnabled = true
            cfg.frameStyle = frameStyle
        }
    }

    func resetBackdropToDefaults() {
        var defaults = BackdropConfig()
        defaults.isEnabled = true
        backdrop = defaults
        session.updateBackdrop(defaults)
        var persisted = defaults
        persisted.isEnabled = false
        preferencesStore.update { $0.defaultBackdrop = persisted }
    }

    // MARK: - Multi-Window & Coalesced Undo/Redo

    func openCurrentDocumentInNewWindow() {
        onCommitPendingInlineEdits?()
        if let onRequestOpenInNewWindow {
            onRequestOpenInNewWindow()
            return
        }
        if let editorManager = coordinator?.uiServices.editorWindows as? EditorWindowManager {
            editorManager.openEditorInNewWindow(for: session.document)
        }
    }

    func undo() {
        let currentIDs = session.document.annotations.map(\.id)
        if let tx = undoBatchTransactions.last, currentIDs == tx.postBatchIDs {
            undoBatchTransactions.removeLast()
            redoBatchTransactions.append(tx)
            for _ in 0..<tx.stepCount {
                guard session.canUndo else { break }
                session.undo()
                if session.document.annotations.map(\.id) == tx.preBatchIDs {
                    break
                }
            }
        } else {
            session.undo()
        }
        syncFromSession()
    }

    func redo() {
        let currentIDs = session.document.annotations.map(\.id)
        if let tx = redoBatchTransactions.last, currentIDs == tx.preBatchIDs {
            redoBatchTransactions.removeLast()
            undoBatchTransactions.append(tx)
            for _ in 0..<tx.stepCount {
                guard session.canRedo else { break }
                session.redo()
                if session.document.annotations.map(\.id) == tx.postBatchIDs {
                    break
                }
            }
        } else {
            session.redo()
        }
        syncFromSession()
    }

    func cancelSmartToolTasks() {
        quickOCRTask?.cancel()
        quickOCRTask = nil
        structuredOCRTask?.cancel()
        structuredOCRTask = nil
        activeStructuredOCRToken = nil
        isRunningStructuredOCR = false

        redactionScanTask?.cancel()
        redactionScanTask = nil
        isScanningRedaction = false

        subjectLiftTask?.cancel()
        subjectLiftTask = nil
        isLiftingSubject = false
    }

    // MARK: - Smart Popovers, Redaction Selection & Subject Lift

    func presentStructuredOCRPopover() {
        dismissAllPopovers(except: .structuredOCR)
        isStructuredOCRPopoverPresented = true
        if !isRunningStructuredOCR {
            runStructuredOCRPreview(mode: structuredOCRMode)
        }
    }

    func toggleStructuredOCRPopover() {
        if isStructuredOCRPopoverPresented {
            isStructuredOCRPopoverPresented = false
        } else {
            presentStructuredOCRPopover()
        }
    }

    func presentAutoRedactPopover() {
        dismissAllPopovers(except: .autoRedact)
        isAutoRedactPopoverPresented = true
        if !isScanningRedaction {
            scanSensitiveRegions()
        }
    }

    func toggleAutoRedactPopover() {
        if isAutoRedactPopoverPresented {
            isAutoRedactPopoverPresented = false
        } else {
            presentAutoRedactPopover()
        }
    }

    var selectedRedactionRegions: [SensitiveRegion] {
        lastDetectedSensitiveRegions.filter { selectedRedactionRegionIDs.contains($0.id) }
    }

    var allRedactionRegionsSelected: Bool {
        !lastDetectedSensitiveRegions.isEmpty &&
            lastDetectedSensitiveRegions.allSatisfy { selectedRedactionRegionIDs.contains($0.id) }
    }

    func toggleRedactionRegionSelection(_ id: UUID) {
        if selectedRedactionRegionIDs.contains(id) {
            selectedRedactionRegionIDs.remove(id)
        } else {
            selectedRedactionRegionIDs.insert(id)
        }
    }

    func setAllRedactionRegionsSelected(_ selected: Bool) {
        if selected {
            selectedRedactionRegionIDs = Set(lastDetectedSensitiveRegions.map(\.id))
        } else {
            selectedRedactionRegionIDs.removeAll()
        }
    }

    func applySelectedRedactions() {
        applyRedaction(for: selectedRedactionRegions)
    }

    func dismissRemainingMatches() {
        guard !lastDetectedSensitiveRegions.isEmpty, let source = scanSource,
              session.document.hasSameContent(as: source) else { return }
        scanSource = nil
        lastDetectedSensitiveRegions = []
        selectedRedactionRegionIDs = []
        session.setOutputBlocked(false)
    }

    private func invalidateScan() {
        scanSource = nil
        lastDetectedSensitiveRegions = []
        selectedRedactionRegionIDs = []
        scanFailed = true
    }

    func scanSensitiveRegions() {
        guard !isScanningRedaction else { return }
        onCommitPendingInlineEdits?()
        quickOCRTask?.cancel()
        session.setOutputBlocked(true)
        let source = session.document
        scanSource = source
        scanFailed = false
        lastDetectedSensitiveRegions = []
        selectedRedactionRegionIDs = []
        let prefs = preferencesStore.preferences
        isScanningRedaction = true
        redactionScanTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if !Task.isCancelled {
                    self.isScanningRedaction = false
                    self.redactionScanTask = nil
                }
            }
            do {
                let customPayload = try self.system.redactionRulesVault.requireRuntimePayload()
                let snapshot = try RedactionSnapshot(document: source, renderer: self.canvas.renderer)
                let regions = try await snapshot.detect(
                    using: self.tools.ocr,
                    preferences: prefs,
                    customPayload: customPayload
                )
                guard !Task.isCancelled else { return }
                guard self.scanSource != nil, self.session.document.hasSameContent(as: source) else {
                    self.invalidateScan()
                    return
                }
                self.lastDetectedSensitiveRegions = regions
                self.selectedRedactionRegionIDs = Set(regions.map(\.id))
                if regions.isEmpty {
                    self.scanSource = nil
                    self.session.setOutputBlocked(false)
                    self.showHUD(title: L10n.tr("redact.hud.none_found"), subtitle: nil, symbol: "checkmark.shield")
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.invalidateScan()
                if let vaultError = error as? RedactionVaultError,
                   vaultError == .vaultLocked || vaultError == .authenticationCancelled {
                    self.showHUD(
                        title: L10n.tr("redact.vault_locked_blocked"),
                        subtitle: vaultError.localizedDescription,
                        symbol: "lock.fill",
                        actionTitle: L10n.tr("hud.redaction_vault.unlock_and_retry")
                    ) { [weak self] in
                        Task { @MainActor [weak self] in
                            guard let self else { return }
                            let unlocked = await self.coordinator?.unlockRedactionRulesVault() ?? false
                            if unlocked {
                                self.scanSensitiveRegions()
                            }
                        }
                    }
                } else {
                    self.showHUD(title: L10n.tr("redact.hud.failed"), subtitle: error.localizedDescription,
                                 symbol: "exclamationmark.triangle")
                }
            }
        }
    }

    func applyRedaction(for regions: [SensitiveRegion]) {
        guard !regions.isEmpty else { return }
        guard let scanSource, session.document.hasSameContent(as: scanSource) else {
            invalidateScan()
            return
        }
        let config = preferencesStore.preferences.autoRedactionConfig
        let preBatchIDs = session.document.annotations.map(\.id)
        let firstZ = (session.document.annotations.map(\.zIndex).max() ?? -1) + 1
        for (index, region) in regions.enumerated() {
            session.addAnnotation(region.concealAnnotation(config: config, style: session.currentStyle,
                                                           zIndex: firstZ + index))
        }
        let postBatchIDs = session.document.annotations.map(\.id)
        if regions.count > 1 && postBatchIDs.count > preBatchIDs.count {
            undoBatchTransactions.append(
                RedactionUndoTransaction(
                    preBatchIDs: preBatchIDs,
                    postBatchIDs: postBatchIDs,
                    stepCount: regions.count
                )
            )
            redoBatchTransactions.removeAll()
        }
        let redactedIDs = Set(regions.map(\.id))
        lastDetectedSensitiveRegions.removeAll { redactedIDs.contains($0.id) }
        selectedRedactionRegionIDs.subtract(redactedIDs)
        self.scanSource = lastDetectedSensitiveRegions.isEmpty ? nil : session.document
        session.setOutputBlocked(!lastDetectedSensitiveRegions.isEmpty)
        syncFromSession()
    }

    func runStructuredOCRPreview(mode: StructuredOCRMode) {
        if isRunningStructuredOCR {
            guard structuredOCRMode != mode else { return }
            structuredOCRTask?.cancel()
        }
        let selection = session.activeSelectionRect
        let includeBackdrop = (selection == nil) && session.document.backdrop.isEnabled
        guard let rendered = try? renderCurrentImage(includeBackdrop: includeBackdrop) else { return }
        let primaryLang = preferencesStore.preferences.primaryOCRLanguage
        let ocr = tools.ocr
        let source = session.document
        let token = UUID()
        activeStructuredOCRToken = token
        structuredOCRMode = mode
        isRunningStructuredOCR = true
        structuredOCRTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                if self.activeStructuredOCRToken == token {
                    self.isRunningStructuredOCR = false
                    self.structuredOCRTask = nil
                }
            }
            do {
                let result = try await ocr.recognizeStructuredText(
                    in: rendered,
                    regionOfInterest: selection,
                    mode: mode,
                    primaryLanguage: primaryLang
                )
                guard !Task.isCancelled, self.activeStructuredOCRToken == token else { return }
                guard self.canPublish(source) else { return }
                self.ocrSource = source
                self.lastStructuredOCRResult = result
            } catch {
                guard !Task.isCancelled, self.activeStructuredOCRToken == token else { return }
                self.showHUD(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        }
    }

    func copyLastStructuredOCR() {
        guard let ocrSource, canPublish(ocrSource), let text = lastStructuredOCRResult?.formattedText,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return
        }
        system.exportClipboard.copyTextToClipboard(text)
        coordinator?.uiServices.menuBar.flashConfirmationIcon()
        showHUD(title: L10n.tr("hud.text_copied"), subtitle: nil, symbol: "doc.on.clipboard")
    }

    func liftSubjectForPreview() {
        guard !isLiftingSubject else { return }
        guard let sourceImage = makeSubjectLiftSourceImage() else { return }
        let source = session.document
        let imageProcessing = tools.imageProcessing
        isLiftingSubject = true
        subjectLiftTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isLiftingSubject = false
                self.subjectLiftTask = nil
            }
            do {
                let lifted = try await imageProcessing.extractForegroundSubject(from: sourceImage)
                guard !Task.isCancelled, self.canPublish(source) else { return }
                self.liftSource = source
                self.liftedSubjectImage = lifted
            } catch {
                guard !Task.isCancelled else { return }
                self.showHUD(
                    title: L10n.tr("hud.subject_lift.failed"),
                    subtitle: self.subjectLiftErrorSubtitle(for: error),
                    symbol: "exclamationmark.triangle"
                )
            }
        }
    }

    private func makeSubjectLiftSourceImage() -> CGImage? {
        guard let rendered = try? renderCurrentImage(includeBackdrop: false) else { return nil }
        if let selection = session.activeSelectionRect {
            let bounds = CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height)
            let clipped = selection.standardized.integral.intersection(bounds)
            if !clipped.isEmpty, clipped.width >= 2, clipped.height >= 2,
               let cropped = rendered.cropping(to: clipped) {
                return cropped
            }
        }
        return rendered
    }

    private func subjectLiftErrorSubtitle(for error: Error) -> String {
        if error.localizedDescription.localizedCaseInsensitiveContains("No foreground subject") {
            return L10n.tr("hud.subject_lift.no_subject_hint")
        }
        return L10n.tr("hud.subject_lift.retry_hint")
    }

    func copyLiftedSubject() {
        guard let liftSource, canPublish(liftSource), let lifted = liftedSubjectImage else { return }
        do {
            try system.exportClipboard.copyImageToClipboard(
                lifted,
                scaleFactor: session.document.scaleFactor,
                preferences: preferencesStore.preferences
            )
            coordinator?.uiServices.menuBar.flashConfirmationIcon()
            showHUD(title: L10n.tr("hud.subject_lift.copied"), subtitle: nil, symbol: "doc.on.clipboard")
        } catch {
            showHUD(title: L10n.tr("hud.copy_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func pinLiftedSubject() {
        guard let liftSource, canPublish(liftSource), let lifted = liftedSubjectImage else { return }
        coordinator?.pinImage(
            lifted,
            scaleFactor: session.document.scaleFactor,
            title: session.document.metadata.sourceWindowTitle
        )
        liftedSubjectImage = nil
    }

    func applyLiftedSubjectToCanvas() {
        guard let liftSource, canPublish(liftSource), let lifted = liftedSubjectImage else { return }
        guard let encoded = try? tools.imageEncoding.encode(
            lifted,
            format: .png,
            quality: 1.0,
            scaleFactor: max(session.document.scaleFactor, 1.0),
            downscaleTo1x: false
        ) else { return }
        let rect = CGRect(x: 0, y: 0, width: lifted.width, height: lifted.height)
        let annotation = Annotation(
            kind: .imageOverlay(rect: rect, pngData: encoded.data, isSemiTransparent: false, cornerRadius: 0),
            style: style
        )
        session.addAnnotation(annotation)
        liftedSubjectImage = nil
        syncFromSession()
    }

    func dismissLiftedSubject() {
        liftedSubjectImage = nil
    }

    private func showHUD(
        title: String,
        subtitle: String?,
        symbol: String,
        actionTitle: String? = nil,
        onAction: (@MainActor () -> Void)? = nil
    ) {
        guard preferencesStore.preferences.confirmationStyle != .none || actionTitle != nil else { return }
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: title,
            subtitle: subtitle,
            systemImage: symbol,
            actionTitle: actionTitle,
            onAction: onAction
        )
    }
}
