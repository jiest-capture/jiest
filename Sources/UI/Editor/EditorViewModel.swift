import AppKit
import Combine
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// Main state & command coordinator for a single Jiest Editor Window (`SPEC §4, §5, §6`).
@MainActor
final class EditorViewModel: ObservableObject {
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
    @Published var isColorPopoverPresented: Bool = false
    @Published var isZoomPopoverPresented: Bool = false
    @Published var isResizePopoverPresented: Bool = false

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

    // MARK: - Callbacks to Window Controller

    var onAlwaysOnTopChanged: (@MainActor (Bool) -> Void)?
    var onLargerWindowChanged: (@MainActor (Bool) -> Void)?
    var onCommitPendingInlineEdits: (@MainActor () -> Void)?
    var onRequestCloseWindow: (@MainActor () -> Void)?

    private var cancellables: Set<AnyCancellable> = []
    private var isSyncingFromSession = false
    private var lastNonMosaicConcealMode: ConcealMode

    init(
        session: any CanvasSessionControlling,
        preferencesStore: PreferencesStore,
        canvas: CanvasModuleServices,
        tools: ToolsModuleServices,
        system: SystemModuleServices,
        coordinator: (any AppCoordinating)?
    ) {
        self.session = session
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
        self.counterLabelInput = "\(doc.nextCounterValue)"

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
    }

    func syncFromSession() {
        isSyncingFromSession = true
        defer { isSyncingFromSession = false }

        let doc = session.document
        activeTool = session.activeTool
        activeSelectionRect = session.activeSelectionRect
        zoomLevel = session.zoomLevel
        measurementUnit = session.measurementUnit
        snapToObjects = session.snapToObjects
        canUndo = session.canUndo
        canRedo = session.canRedo
        canRestorePrevious = system.sessionHistory.canRestorePrevious
        canGoToNext = system.sessionHistory.canGoToNext
        hasCrop = doc.cropRect != nil
        documentPixelSize = doc.pixelSize
        documentPointSize = doc.pointSize
        backdrop = doc.backdrop

        let selected = doc.annotations.first { $0.id == session.selectedAnnotationID }
        selectedAnnotation = selected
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
        if syncedStyle.concealMode != .mosaic {
            lastNonMosaicConcealMode = syncedStyle.concealMode
        }

        if case .counter(_, let label, _, _) = selected?.kind {
            counterLabelInput = label
        } else {
            counterLabelInput = "\(doc.nextCounterValue)"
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
        session.activeTool = tool
        if tool != .select {
            session.selectedAnnotationID = nil
        }
        syncFromSession()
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
        updateStyle { $0.strokeColor = color.withAlpha(1.0) }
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
        let trimmed = String(label.prefix(2))
        counterLabelInput = trimmed
        guard !trimmed.isEmpty else { return }
        session.overrideSelectedCounterLabel(trimmed)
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

    func setZoomLevel(_ value: CGFloat) {
        let clamped = min(max(value, 0.1), 16.0)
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

    // MARK: - Backdrop Inspector

    func toggleBackdropInspector() {
        isBackdropInspectorVisible.toggle()
        if isBackdropInspectorVisible && !backdrop.isEnabled {
            updateBackdrop { $0.isEnabled = true }
        }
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
        isBackdropInspectorVisible = false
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

    /// Commits any in-progress inline edits, copies the rendered screenshot to the system clipboard,
    /// syncs the edited document to history/capture stack, and closes the editor window.
    @discardableResult
    func finishAndCopyToClipboard() -> Bool {
        onCommitPendingInlineEdits?()
        guard copyImage() else { return false }
        session.selectedAnnotationID = nil
        session.activeSelectionRect = nil
        let latestDoc = session.document
        system.sessionHistory.updateCurrent(latestDoc)
        coordinator?.uiServices.captureStack.updateDocument(latestDoc)
        onRequestCloseWindow?()
        return true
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

    func saveImage() {
        do {
            let rendered = try renderCurrentImage()
            let savedURL = try coordinator?.saveRenderedImage(
                rendered,
                metadata: session.document.metadata,
                customURL: nil
            )
            if let savedURL {
                session.markSaved(at: savedURL)
                coordinator?.uiServices.menuBar.flashConfirmationIcon()
                showHUD(title: L10n.tr("hud.saved"), subtitle: savedURL.lastPathComponent, symbol: "checkmark.circle")
            }
        } catch JiestError.fileWriteFailed(let reason) {
            showHUD(title: L10n.tr("hud.save_folder_unavailable"), subtitle: reason, symbol: "exclamationmark.triangle")
            if !UIRuntimeEnvironment.isUnitTestHost {
                saveImageAs()
            }
        } catch {
            showHUD(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    func saveImageAs() {
        do {
            let rendered = try renderCurrentImage()
            coordinator?.saveRenderedImageAs(rendered, metadata: session.document.metadata)
        } catch {
            showHUD(title: L10n.tr("hud.save_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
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
            coordinator?.performOCR(on: rendered, region: selection)
        } catch {
            showHUD(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
        }
    }

    /// One-click Auto-Redaction (M1-1): scans the base image for PII/secrets/faces and adds editable conceal layers.
    func performAutoRedaction() {
        let baseImage = session.document.baseImage
        let config = preferencesStore.preferences.autoRedactionConfig
        let primaryLang = preferencesStore.preferences.primaryOCRLanguage
        let ocr = tools.ocr
        var concealStyle = session.currentStyle
        concealStyle.concealMode = config.concealMode
        concealStyle.concealIntensity = config.concealIntensity

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let regions = try await ocr.detectSensitiveRegions(
                    in: baseImage,
                    config: config,
                    primaryLanguage: primaryLang
                )
                guard !regions.isEmpty else {
                    self.showHUD(
                        title: L10n.tr("redact.hud.none_found"),
                        subtitle: nil,
                        symbol: "checkmark.shield"
                    )
                    return
                }
                for region in regions {
                    let annotation = Annotation(
                        kind: .conceal(
                            rect: region.imageBoundingBox,
                            mode: config.concealMode,
                            shape: .rectangle,
                            textBoxes: nil
                        ),
                        style: concealStyle
                    )
                    self.session.addAnnotation(annotation)
                }
                self.syncFromSession()
                self.showHUD(
                    title: L10n.tr("redact.hud.applied_count", regions.count),
                    subtitle: nil,
                    symbol: "eye.slash.fill"
                )
            } catch {
                self.showHUD(
                    title: L10n.tr("redact.hud.failed"),
                    subtitle: error.localizedDescription,
                    symbol: "exclamationmark.triangle"
                )
            }
        }
    }

    /// Runs structured OCR (Markdown Table or Indented Code Block) and copies the formatted result to clipboard (M2-6).
    func runStructuredOCR(mode: StructuredOCRMode) {
        let selection = session.activeSelectionRect
        let includeBackdrop = (selection == nil) && session.document.backdrop.isEnabled
        guard let rendered = try? renderCurrentImage(includeBackdrop: includeBackdrop) else { return }
        let primaryLang = preferencesStore.preferences.primaryOCRLanguage
        let ocr = tools.ocr

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let result = try await ocr.recognizeStructuredText(
                    in: rendered,
                    regionOfInterest: selection,
                    mode: mode,
                    primaryLanguage: primaryLang
                )
                guard !result.formattedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                    self.showHUD(title: L10n.tr("hud.no_text_or_qr"), subtitle: nil, symbol: "text.viewfinder")
                    return
                }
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
                self.showHUD(title: L10n.tr("hud.ocr_failed"), subtitle: error.localizedDescription, symbol: "exclamationmark.triangle")
            }
        }
    }

    /// Extracts the foreground subject onto a transparent canvas, copies it, and pins it to screen (M2-6).
    func performSubjectLift() {
        let baseImage = session.document.baseImage
        let scale = session.document.scaleFactor
        let imageProcessing = tools.imageProcessing

        Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let lifted = try await imageProcessing.extractForegroundSubject(from: baseImage)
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
                self.showHUD(
                    title: L10n.tr("hud.subject_lift.failed"),
                    subtitle: error.localizedDescription,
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

    func makeDragOutPayload() -> (provider: NSFilePromiseProvider, previewImage: NSImage?) {
        let rendered = (try? renderCurrentImage()) ?? session.document.baseImage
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
        if isBackdropInspectorVisible {
            isBackdropInspectorVisible = false
            return false
        }
        if session.selectedAnnotationID != nil {
            session.selectedAnnotationID = nil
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

        let prefs = preferencesStore.preferences
        if prefs.escHideCopyImage {
            copyImage()
        }
        if prefs.escHideSaveImage {
            saveImage()
        }
        return true
    }

    private func showHUD(title: String, subtitle: String?, symbol: String) {
        guard preferencesStore.preferences.confirmationStyle != .none else { return }
        coordinator?.uiServices.editorWindows.showHUDNotification(
            title: title,
            subtitle: subtitle,
            systemImage: symbol,
            actionTitle: nil,
            onAction: nil
        )
    }
}
