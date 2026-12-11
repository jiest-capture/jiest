import AppKit
import Combine
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Zoom navigation directives dispatched from `CanvasSession` to the hosted `InteractiveCanvasView`.
enum CanvasZoomCommand: Sendable, Equatable {
    case zoomToFit
    case zoomToActualSize
    case zoomToRect(CGRect)
    case zoomToPoint(CGPoint, zoomLevel: CGFloat)
    case setZoom(CGFloat)
}

/// Stateful per-window editor canvas session controller implementing `CanvasSessionControlling` (SPEC §4, §5, §6).
@MainActor
final class CanvasSession: CanvasSessionControlling {
    let sessionID: UUID
    private(set) var document: ScreenshotDocument

    var activeTool: ToolType = .select {
        didSet {
            guard activeTool != oldValue else { return }
            if activeTool != .select && activeTool != .crop {
                activeSelectionRect = nil
            }
            if activeTool == .highlighter && currentStyle.strokeColor == .annotationRed {
                isSyncingStyleFromSelection = true
                currentStyle.strokeColor = .highlighterYellow
                isSyncingStyleFromSelection = false
            }
            subject.send()
        }
    }

    var currentStyle: AnnotationStyle {
        didSet {
            guard currentStyle != oldValue else { return }
            if !isSyncingStyleFromSelection {
                applyCurrentStyleToSelectedAnnotations(previousStyle: oldValue)
            }
            subject.send()
        }
    }

    var selectedAnnotationID: UUID? {
        didSet {
            guard selectedAnnotationID != oldValue else { return }
            if let id = selectedAnnotationID {
                if !selectedAnnotationIDs.contains(id) {
                    selectedAnnotationIDs = [id]
                }
                if let ann = document.annotations.first(where: { $0.id == id }) {
                    syncCurrentStyle(from: ann)
                }
            } else {
                selectedAnnotationIDs.removeAll()
            }
            subject.send()
        }
    }

    /// Supports multi-selection (`Cmd+A` selects all annotations) while keeping `selectedAnnotationID` synchronized.
    private(set) var selectedAnnotationIDs: Set<UUID> = []

    var activeSelectionRect: CGRect? {
        didSet {
            guard activeSelectionRect != oldValue else { return }
            subject.send()
        }
    }

    var zoomLevel: CGFloat = 1.0 {
        didSet {
            let clamped = min(max(zoomLevel, 0.1), 16.0)
            if zoomLevel != clamped {
                zoomLevel = clamped
                return
            }
            guard zoomLevel != oldValue else { return }
            zoomDidChangeSubject.send(zoomLevel)
        }
    }

    var measurementUnit: MeasurementUnit {
        didSet {
            guard measurementUnit != oldValue else { return }
            isSyncingStyleFromSelection = true
            currentStyle.rulerUnit = measurementUnit
            isSyncingStyleFromSelection = false
            // Update selected ruler annotation immediately if one is selected
            if let id = selectedAnnotationID,
               let idx = document.annotations.firstIndex(where: { $0.id == id }),
               case .ruler(let start, let end, _) = document.annotations[idx].kind {
                pushUndoSnapshot()
                document.annotations[idx].kind = .ruler(start: start, end: end, unit: measurementUnit)
                document.annotations[idx].style.rulerUnit = measurementUnit
                document.isDirty = true
            }
            subject.send()
        }
    }

    var snapToObjects: Bool {
        didSet {
            guard snapToObjects != oldValue else { return }
            subject.send()
        }
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }
    var stateDidChange: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    var zoomDidChange: AnyPublisher<CGFloat, Never> { zoomDidChangeSubject.eraseToAnyPublisher() }
    var zoomCommandPublisher: AnyPublisher<CanvasZoomCommand, Never> { zoomSubject.eraseToAnyPublisher() }
    var hoveredColorDidChange: AnyPublisher<BSColor?, Never> { hoveredColorSubject.eraseToAnyPublisher() }

    /// Latest color sampled under the cursor (read by canvas view / HUD).
    private(set) var hoveredPixelColor: BSColor?
    private(set) var hoveredDocumentPoint: CGPoint?

    let renderer: any CanvasRendering
    let tools: ToolsModuleServices
    let preferencesStore: PreferencesStore?

    private var undoStack: [DocumentSnapshot] = []
    private var redoStack: [DocumentSnapshot] = []
    private let maxUndoDepth = 100
    /// Memory budget for distinct `CGImage` buffers retained across undo snapshots (512 MB).
    private let maxUndoDistinctImageBytes = 512 * 1024 * 1024
    private var interactiveSnapshotPending: DocumentSnapshot?
    private var isSyncingStyleFromSelection = false
    private var copiedAnnotations: [Annotation] = []
    private let subject = PassthroughSubject<Void, Never>()
    private let zoomDidChangeSubject = PassthroughSubject<CGFloat, Never>()
    private let zoomSubject = PassthroughSubject<CanvasZoomCommand, Never>()
    private let hoveredColorSubject = PassthroughSubject<BSColor?, Never>()

    init(
        document: ScreenshotDocument,
        defaultStyle: AnnotationStyle,
        measurementUnit: MeasurementUnit,
        snapToObjects: Bool,
        renderer: any CanvasRendering,
        tools: ToolsModuleServices,
        preferencesStore: PreferencesStore? = nil
    ) {
        self.sessionID = document.id
        self.document = document
        var style = defaultStyle
        style.rulerUnit = measurementUnit
        self.currentStyle = style
        self.measurementUnit = measurementUnit
        self.snapToObjects = snapToObjects
        self.renderer = renderer
        self.tools = tools
        self.preferencesStore = preferencesStore
    }

    // MARK: - Undo / Redo

    private func pushUndoSnapshot(_ snapshot: DocumentSnapshot? = nil) {
        let snap = snapshot ?? DocumentSnapshot(from: document)
        undoStack.append(snap)
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        pruneUndoStackForMemoryBudget()
        redoStack.removeAll()
    }

    private func pruneUndoStackForMemoryBudget() {
        while undoStack.count > 1 {
            var seenImages: Set<ObjectIdentifier> = [ObjectIdentifier(document.baseImage)]
            var distinctBytes = 0
            for snap in undoStack {
                let id = ObjectIdentifier(snap.baseImage)
                if seenImages.insert(id).inserted {
                    distinctBytes += max(1, snap.baseImage.bytesPerRow * snap.baseImage.height)
                }
            }
            if distinctBytes <= maxUndoDistinctImageBytes {
                break
            }
            undoStack.removeFirst()
        }
    }

    private func applySnapshot(_ snapshot: DocumentSnapshot) {
        document.baseImage = snapshot.baseImage
        document.scaleFactor = snapshot.scaleFactor
        document.cropRect = snapshot.cropRect
        document.rotation = snapshot.rotation
        document.extendedCanvas = snapshot.extendedCanvas
        document.annotations = snapshot.annotations
        document.backdrop = snapshot.backdrop
        document.nextCounterValue = snapshot.nextCounterValue
        document.isDirty = true

        // Prune stale selections and re-sync currentStyle from the restored selected annotation
        let validIDs = Set(document.annotations.map(\.id))
        selectedAnnotationIDs = selectedAnnotationIDs.intersection(validIDs)
        if let sel = selectedAnnotationID, !validIDs.contains(sel) {
            selectedAnnotationID = selectedAnnotationIDs.first
        } else if let sel = selectedAnnotationID,
                  let restored = document.annotations.first(where: { $0.id == sel }) {
            syncCurrentStyle(from: restored)
        }
        subject.send()
    }

    private func syncCurrentStyle(from ann: Annotation) {
        isSyncingStyleFromSelection = true
        var synced = ann.style
        switch ann.kind {
        case .conceal(_, let mode, let shape, _):
            synced.concealMode = mode
            synced.concealShape = shape
        case .spotlight(_, let shape):
            synced.spotlightShape = shape
        case .ruler(_, _, let unit):
            synced.rulerUnit = unit
        default:
            break
        }
        currentStyle = synced
        isSyncingStyleFromSelection = false
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(DocumentSnapshot(from: document))
        applySnapshot(previous)
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(DocumentSnapshot(from: document))
        applySnapshot(next)
    }

    // MARK: - Coalesced Interactive Editing (60fps Drag / Handle Moves)

    func beginInteractiveMutation() {
        if interactiveSnapshotPending == nil {
            interactiveSnapshotPending = DocumentSnapshot(from: document)
        }
    }

    func updateAnnotationLive(_ annotation: Annotation) {
        guard let idx = document.annotations.firstIndex(where: { $0.id == annotation.id }) else { return }
        document.annotations[idx] = annotation
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func updateAnnotationsLive(_ updated: [Annotation]) {
        let map = Dictionary(uniqueKeysWithValues: updated.map { ($0.id, $0) })
        var changed = false
        for i in document.annotations.indices {
            if let replacement = map[document.annotations[i].id] {
                document.annotations[i] = replacement
                changed = true
            }
        }
        guard changed else { return }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func commitInteractiveMutation() {
        guard let pending = interactiveSnapshotPending else { return }
        interactiveSnapshotPending = nil
        pushUndoSnapshot(pending)
        reschedulePendingTextConcealOCR()
        subject.send()
    }

    func cancelInteractiveMutation() {
        guard let pending = interactiveSnapshotPending else { return }
        interactiveSnapshotPending = nil
        applySnapshot(pending)
    }

    // MARK: - Annotations CRUD

    func addAnnotation(_ annotation: Annotation) {
        pushUndoSnapshot()
        var item = annotation
        if item.zIndex == 0, let maxZ = document.annotations.map(\.zIndex).max() {
            item.zIndex = maxZ + 1
        }
        document.annotations.append(item)
        if case .counter = item.kind {
            document.nextCounterValue += 1
        }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()

        if case .conceal(_, let mode, _, let textBoxes) = item.kind,
           (mode == .blurText || mode == .eraseText),
           textBoxes == nil {
            scheduleTextConcealOCR(for: item.id)
        }
    }

    func updateAnnotation(_ annotation: Annotation) {
        guard let idx = document.annotations.firstIndex(where: { $0.id == annotation.id }) else { return }
        guard document.annotations[idx] != annotation else { return }
        pushUndoSnapshot()
        document.annotations[idx] = annotation
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()

        if case .conceal(_, let mode, _, let textBoxes) = annotation.kind,
           (mode == .blurText || mode == .eraseText),
           textBoxes == nil {
            scheduleTextConcealOCR(for: annotation.id)
        }
    }

    func deleteAnnotation(id: UUID) {
        guard document.annotations.contains(where: { $0.id == id }) else { return }
        pushUndoSnapshot()
        document.annotations.removeAll { $0.id == id }
        selectedAnnotationIDs.remove(id)
        if selectedAnnotationID == id {
            selectedAnnotationID = selectedAnnotationIDs.first
        }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func deleteSelectedAnnotation() {
        if !selectedAnnotationIDs.isEmpty {
            let targets = selectedAnnotationIDs
            pushUndoSnapshot()
            document.annotations.removeAll { targets.contains($0.id) }
            selectedAnnotationIDs.removeAll()
            selectedAnnotationID = nil
            recomputeExtendedCanvas()
            document.isDirty = true
            subject.send()
        } else if let id = selectedAnnotationID {
            deleteAnnotation(id: id)
        }
    }

    func clearAllAnnotations() {
        guard !document.annotations.isEmpty else { return }
        pushUndoSnapshot()
        document.annotations.removeAll()
        selectedAnnotationIDs.removeAll()
        selectedAnnotationID = nil
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func selectAllAnnotations() {
        if !document.annotations.isEmpty {
            selectedAnnotationIDs = Set(document.annotations.map(\.id))
            selectedAnnotationID = document.annotations.last?.id
            activeSelectionRect = nil
            subject.send()
        } else {
            activeSelectionRect = CGRect(origin: .zero, size: document.pixelSize)
        }
    }

    func randomizeHandDrawnSeed() {
        var newSeed = UInt64.random(in: 1...UInt64.max)
        if newSeed == currentStyle.handDrawnSeed {
            newSeed &+= 1
        }

        let targetIDs = activeSelectedIDs()
        if !targetIDs.isEmpty {
            pushUndoSnapshot()
            for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
                document.annotations[i].style.handDrawnSeed = newSeed
            }
            isSyncingStyleFromSelection = true
            currentStyle.handDrawnSeed = newSeed
            isSyncingStyleFromSelection = false
            document.isDirty = true
            subject.send()
        } else {
            currentStyle.handDrawnSeed = newSeed
        }
    }

    func setSelectedConcealIntensity(_ level: Int) {
        let clamped = min(max(level, 1), 9)
        let targetIDs = activeSelectedIDs()
        var mutated = false
        if !targetIDs.isEmpty {
            for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
                if case .conceal = document.annotations[i].kind {
                    if !mutated {
                        pushUndoSnapshot()
                        mutated = true
                    }
                    document.annotations[i].style.concealIntensity = clamped
                }
            }
        }
        isSyncingStyleFromSelection = true
        currentStyle.concealIntensity = clamped
        isSyncingStyleFromSelection = false
        if mutated {
            document.isDirty = true
        }
        subject.send()
    }

    func setSelectedSpotlightDimness(_ level: Int) {
        let clamped = min(max(level, 1), 9)
        let targetIDs = activeSelectedIDs()
        var mutated = false
        if !targetIDs.isEmpty {
            for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
                if case .spotlight = document.annotations[i].kind {
                    if !mutated {
                        pushUndoSnapshot()
                        mutated = true
                    }
                    document.annotations[i].style.spotlightDimness = clamped
                }
            }
        }
        isSyncingStyleFromSelection = true
        currentStyle.spotlightDimness = clamped
        isSyncingStyleFromSelection = false
        if mutated {
            document.isDirty = true
        }
        subject.send()
    }

    func overrideSelectedCounterLabel(_ label: String) {
        let trimmed = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2))
        guard !trimmed.isEmpty,
              let id = selectedAnnotationID,
              var selected = document.annotations.first(where: { $0.id == id }),
              case .counter(let pos, _, let angle, let visible) = selected.kind else {
            return
        }
        selected.kind = .counter(
            position: pos,
            label: trimmed,
            pointerAngleRadians: angle,
            pointerVisible: visible
        )
        updateAnnotation(selected)
    }

    func convertSelectedRulerToDoubleArrow() {
        guard let id = selectedAnnotationID,
              var selected = document.annotations.first(where: { $0.id == id }),
              case .ruler(let start, let end, _) = selected.kind else {
            return
        }
        selected.kind = .arrow(start: start, end: end, controlPoint: nil)
        selected.style.arrowType = .double
        updateAnnotation(selected)
    }

    @discardableResult
    func reverseSelectedArrowDirection() -> Bool {
        let targetIDs = activeSelectedIDs()
        guard !targetIDs.isEmpty else { return false }

        var mutated = false
        for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
            guard !document.annotations[i].isLocked else { continue }
            if case .arrow(let start, let end, let controlPoint) = document.annotations[i].kind {
                if !mutated {
                    pushUndoSnapshot()
                    mutated = true
                }
                document.annotations[i].kind = .arrow(
                    start: end,
                    end: start,
                    controlPoint: controlPoint
                )
            }
        }

        guard mutated else { return false }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
        return true
    }

    // MARK: - Copy / Paste / Cut Annotations & Clipboard Image Overlay

    @discardableResult
    func copySelectedAnnotations() -> Bool {
        let targetIDs = activeSelectedIDs()
        guard !targetIDs.isEmpty else { return false }
        copiedAnnotations = document.annotations.filter { targetIDs.contains($0.id) }
        return !copiedAnnotations.isEmpty
    }

    @discardableResult
    func pasteFromClipboardOrInternal() -> Bool {
        // First check if system clipboard has an image to insert as an Image Overlay (SPEC §5 #13)
        if let pastedImage = readPasteboardCGImage() {
            do {
                try insertImageOverlay(pastedImage, at: nil)
                return true
            } catch {
                BSLog.canvas.error("Failed to paste clipboard image overlay: \(error.localizedDescription, privacy: .public)")
            }
        }

        // Otherwise duplicate internally copied vector annotations shifted slightly
        guard !copiedAnnotations.isEmpty else { return false }
        let offset = 16.0 * max(1.0, document.scaleFactor)
        pushUndoSnapshot()
        var newSelection: Set<UUID> = []
        var lastID: UUID?
        var maxZ = document.annotations.map(\.zIndex).max() ?? 0
        for item in copiedAnnotations {
            maxZ += 1
            var shifted = CanvasGeometry.translateAnnotation(item, dx: offset, dy: offset)
            let clone = Annotation(
                id: UUID(),
                kind: shifted.kind,
                style: shifted.style,
                zIndex: maxZ,
                isLocked: false,
                createdAt: Date()
            )
            shifted = clone
            document.annotations.append(shifted)
            newSelection.insert(shifted.id)
            lastID = shifted.id
            if case .counter = shifted.kind {
                document.nextCounterValue += 1
            }
        }
        selectedAnnotationIDs = newSelection
        selectedAnnotationID = lastID
        recomputeExtendedCanvas()
        document.isDirty = true
        reschedulePendingTextConcealOCR()
        subject.send()
        return true
    }

    // MARK: - Selection & Precision Nudging (1px / 10px)

    func nudgeSelectionOrAnnotation(dx: CGFloat, dy: CGFloat) {
        guard dx != 0 || dy != 0 else { return }
        let targetIDs = activeSelectedIDs()
        if !targetIDs.isEmpty {
            pushUndoSnapshot()
            for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
                if !document.annotations[i].isLocked {
                    document.annotations[i] = CanvasGeometry.translateAnnotation(document.annotations[i], dx: dx, dy: dy)
                }
            }
            recomputeExtendedCanvas()
            document.isDirty = true
            reschedulePendingTextConcealOCR()
            subject.send()
            return
        }

        if let rect = activeSelectionRect {
            let maxW = document.pixelSize.width
            let maxH = document.pixelSize.height
            var moved = rect.offsetBy(dx: dx, dy: dy)
            // Keep nudged selection rect reasonably within image bounds
            moved.origin.x = min(max(0, moved.origin.x), max(0, maxW - moved.width))
            moved.origin.y = min(max(0, moved.origin.y), max(0, maxH - moved.height))
            activeSelectionRect = moved
        }
    }

    func resizeSelection(dw: CGFloat, dh: CGFloat) {
        guard dw != 0 || dh != 0 else { return }
        if let rect = activeSelectionRect {
            let maxW = max(1, document.pixelSize.width - rect.origin.x)
            let maxH = max(1, document.pixelSize.height - rect.origin.y)
            activeSelectionRect = CGRect(
                x: rect.origin.x,
                y: rect.origin.y,
                width: min(maxW, max(1, rect.width + dw)),
                height: min(maxH, max(1, rect.height + dh))
            )
            return
        }

        if let id = selectedAnnotationID,
           let selected = document.annotations.first(where: { $0.id == id }),
           !selected.isLocked {
            let currentRect = selected.boundingBox
            let resized = CGRect(
                x: currentRect.minX,
                y: currentRect.minY,
                width: max(4, currentRect.width + dw),
                height: max(4, currentRect.height + dh)
            )
            let updated = CanvasGeometry.resizeAnnotation(selected, to: resized)
            if updated != selected {
                updateAnnotation(updated)
            }
        }
    }

    func imprintSelectionSize() {
        guard let rect = activeSelectionRect else { return }
        let r = rect.standardized
        guard r.width >= 1 || r.height >= 1 else { return }

        pushUndoSnapshot()
        var nextZ = (document.annotations.map(\.zIndex).max() ?? 0) + 1
        var rulerStyle = currentStyle
        rulerStyle.rulerUnit = measurementUnit

        // Horizontal width measurement along top edge
        if r.width >= 1 {
            let wRuler = Annotation(
                kind: .ruler(
                    start: CGPoint(x: r.minX, y: r.minY),
                    end: CGPoint(x: r.maxX, y: r.minY),
                    unit: measurementUnit
                ),
                style: rulerStyle,
                zIndex: nextZ
            )
            document.annotations.append(wRuler)
            nextZ += 1
        }
        // Vertical height measurement along left edge when selection has non-trivial height
        if r.height >= 16 {
            let hRuler = Annotation(
                kind: .ruler(
                    start: CGPoint(x: r.minX, y: r.minY),
                    end: CGPoint(x: r.minX, y: r.maxY),
                    unit: measurementUnit
                ),
                style: rulerStyle,
                zIndex: nextZ
            )
            document.annotations.append(hRuler)
        }

        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    // MARK: - Non-Destructive Crop, Resize, Editable Rotation, Rasterize & Backdrop

    func applyCrop(_ rect: CGRect) {
        let visibleBounds = CGRect(origin: .zero, size: document.pixelSize)
        let clampedVisible = rect.standardized.intersection(visibleBounds)
        guard !clampedVisible.isEmpty && clampedVisible.width >= 1 && clampedVisible.height >= 1 else {
            return
        }

        let baseSize = CGSize(width: document.baseImage.width, height: document.baseImage.height)
        let oldRotatedCrop = CanvasGeometry.transformRect(
            document.effectivePixelRect,
            from: baseSize,
            by: document.rotation
        )
        let newRotatedCrop = clampedVisible.offsetBy(dx: oldRotatedCrop.minX, dy: oldRotatedCrop.minY)
        let fullRotatedSize = (document.rotation == .deg90 || document.rotation == .deg270)
            ? CGSize(width: baseSize.height, height: baseSize.width)
            : baseSize
        let newBaseCrop = CanvasGeometry.inverseTransformRect(
            newRotatedCrop,
            in: fullRotatedSize,
            from: document.rotation
        )

        pushUndoSnapshot()
        document.cropRect = newBaseCrop
        let shiftX = -clampedVisible.minX
        let shiftY = -clampedVisible.minY
        if shiftX != 0 || shiftY != 0 {
            document.annotations = document.annotations.map {
                CanvasGeometry.translateAnnotation($0, dx: shiftX, dy: shiftY, invalidateTextConceal: false)
            }
        }
        activeSelectionRect = nil
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func resetCrop() {
        guard document.cropRect != nil else { return }
        let baseSize = CGSize(width: document.baseImage.width, height: document.baseImage.height)
        let oldRotatedCrop = CanvasGeometry.transformRect(
            document.effectivePixelRect,
            from: baseSize,
            by: document.rotation
        )

        pushUndoSnapshot()
        document.cropRect = nil
        if oldRotatedCrop.minX != 0 || oldRotatedCrop.minY != 0 {
            document.annotations = document.annotations.map {
                CanvasGeometry.translateAnnotation($0, dx: oldRotatedCrop.minX, dy: oldRotatedCrop.minY, invalidateTextConceal: false)
            }
        }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func applyResize(_ spec: CanvasResizeSpec) throws {
        let oldSize = document.pixelSize
        let visibleBase = try makeOrientedBaseImage()

        let resized: CGImage
        do {
            resized = try tools.imageProcessing.resize(visibleBase, spec: spec)
        } catch JiestError.notImplemented {
            resized = try CanvasGeometry.resizeCGImage(
                visibleBase,
                width: spec.targetPixelWidth,
                height: spec.targetPixelHeight,
                interpolation: spec.interpolation
            )
        }

        let scaleX = CGFloat(resized.width) / max(1, oldSize.width)
        let scaleY = CGFloat(resized.height) / max(1, oldSize.height)

        pushUndoSnapshot()
        document.baseImage = resized
        document.cropRect = nil
        document.rotation = .deg0
        document.annotations = document.annotations.map {
            CanvasGeometry.scaleAnnotation($0, scaleX: scaleX, scaleY: scaleY)
        }
        if let sel = activeSelectionRect {
            activeSelectionRect = CGRect(
                x: sel.origin.x * scaleX,
                y: sel.origin.y * scaleY,
                width: sel.width * scaleX,
                height: sel.height * scaleY
            )
        }
        recomputeExtendedCanvas()
        document.isDirty = true
        subject.send()
    }

    func applyResizePreset(_ preset: ResizePreset) throws {
        let targetW = max(1, Int((document.pixelSize.width * preset.multiplier).rounded()))
        let targetH = max(1, Int((document.pixelSize.height * preset.multiplier).rounded()))
        try applyResize(CanvasResizeSpec(targetPixelWidth: targetW, targetPixelHeight: targetH))
    }

    func rotateClockwise() {
        rotateDocument(clockwise: true)
    }

    func rotateCounterclockwise() {
        rotateDocument(clockwise: false)
    }

    private func rotateDocument(clockwise: Bool) {
        let oldSize = document.pixelSize
        pushUndoSnapshot()
        document.rotation = clockwise
            ? document.rotation.rotatedClockwise()
            : document.rotation.rotatedCounterclockwise()
        document.annotations = document.annotations.map {
            CanvasGeometry.rotateAnnotation($0, in: oldSize, clockwise: clockwise)
        }
        document.extendedCanvas = CanvasGeometry.rotateInsets(document.extendedCanvas, clockwise: clockwise)
        if let sel = activeSelectionRect {
            activeSelectionRect = CanvasGeometry.rotateRect(sel, in: oldSize, clockwise: clockwise)
        }
        document.isDirty = true
        subject.send()
    }

    func rasterize() throws {
        let flattened = try renderer.renderDocument(
            document,
            includeBackdrop: document.backdrop.isEnabled,
            downscaleTo1x: false
        )
        pushUndoSnapshot()
        document.baseImage = flattened
        document.cropRect = nil
        document.rotation = .deg0
        document.extendedCanvas = .zero
        document.annotations.removeAll()
        document.backdrop.isEnabled = false
        selectedAnnotationIDs.removeAll()
        selectedAnnotationID = nil
        activeSelectionRect = nil
        document.isDirty = true
        subject.send()
    }

    func updateBackdrop(_ backdrop: BackdropConfig) {
        guard backdrop != document.backdrop else { return }
        pushUndoSnapshot()
        document.backdrop = backdrop
        document.isDirty = true
        subject.send()
    }

    func removeBackdrop() {
        guard document.backdrop.isEnabled else { return }
        pushUndoSnapshot()
        document.backdrop.isEnabled = false
        document.isDirty = true
        subject.send()
    }

    // MARK: - Image Overlays & Animated Compare GIF

    func insertImageOverlay(_ image: CGImage, at rect: CGRect?) throws {
        let targetRect: CGRect
        if let rect {
            targetRect = rect.standardized
        } else {
            let docSize = document.pixelSize
            let imgW = CGFloat(image.width)
            let imgH = CGFloat(image.height)
            // Center neatly over canvas (or place at slight offset for easy visual diff comparison)
            let x = max(0, ((docSize.width - imgW) * 0.5).rounded())
            let y = max(0, ((docSize.height - imgH) * 0.5).rounded())
            targetRect = CGRect(x: x, y: y, width: imgW, height: imgH)
        }

        let pngData: Data
        do {
            let encoded = try tools.imageEncoding.encode(
                image,
                format: .png,
                quality: 1.0,
                scaleFactor: 1.0,
                downscaleTo1x: false
            )
            pngData = encoded.data
        } catch JiestError.notImplemented {
            pngData = try encodePNGFallback(image)
        }

        let annotation = Annotation(
            kind: .imageOverlay(
                rect: targetRect,
                pngData: pngData,
                isSemiTransparent: false,
                cornerRadius: 0
            ),
            style: currentStyle
        )
        addAnnotation(annotation)
        selectedAnnotationID = annotation.id
    }

    func toggleOverlayTransparency(id: UUID) {
        guard var selected = document.annotations.first(where: { $0.id == id }),
              case .imageOverlay(let rect, let pngData, let isSemi, let radius) = selected.kind else {
            return
        }
        selected.kind = .imageOverlay(
            rect: rect,
            pngData: pngData,
            isSemiTransparent: !isSemi,
            cornerRadius: radius
        )
        updateAnnotation(selected)
    }

    func exportCompareGIF(overlayID: UUID) throws -> Data {
        guard let overlay = document.annotations.first(where: { $0.id == overlayID }),
              case .imageOverlay(let rect, let pngData, _, _) = overlay.kind else {
            throw JiestError.imageProcessingFailed("Selected annotation is not an image overlay.")
        }

        let overlayImg: CGImage
        do {
            overlayImg = try tools.imageEncoding.decodeImage(from: pngData)
        } catch {
            guard let src = CGImageSourceCreateWithData(pngData as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
                throw JiestError.imageDecodingFailed("Could not decode overlay PNG data.")
            }
            overlayImg = decoded
        }

        let orientedBase = try makeOrientedBaseImage()
        do {
            return try tools.imageProcessing.createCompareGIF(
                baseImage: orientedBase,
                overlayImage: overlayImg,
                overlayRect: rect,
                frameDelaySeconds: 0.75
            )
        } catch JiestError.notImplemented {
            return try createCompareGIFFallback(
                baseImage: orientedBase,
                overlayImage: overlayImg,
                overlayRect: rect,
                frameDelaySeconds: 0.75
            )
        }
    }

    // MARK: - Zoom & Corner Navigation (SPEC §4.2)

    func zoomIn() {
        let next = min(zoomLevel * 1.25, 16.0)
        zoomLevel = next
        zoomSubject.send(.setZoom(next))
    }

    func zoomOut() {
        let next = max(zoomLevel / 1.25, 0.1)
        zoomLevel = next
        zoomSubject.send(.setZoom(next))
    }

    func zoomToFit() {
        zoomSubject.send(.zoomToFit)
    }

    func zoomToActualSize() {
        zoomLevel = 1.0
        zoomSubject.send(.zoomToActualSize)
    }

    func zoomToSelection() {
        if let rect = activeSelectionRect {
            zoomSubject.send(.zoomToRect(rect))
        } else if let id = selectedAnnotationID,
                  let ann = document.annotations.first(where: { $0.id == id }) {
            zoomSubject.send(.zoomToRect(CanvasGeometry.visualBoundingBox(for: ann, scaleFactor: document.scaleFactor)))
        } else {
            zoomLevel = 2.0
            zoomSubject.send(.setZoom(2.0))
        }
    }

    func zoomToSelectionTopLeft() {
        let target: CGPoint
        if let rect = activeSelectionRect {
            target = CGPoint(x: rect.standardized.minX, y: rect.standardized.minY)
        } else if let id = selectedAnnotationID,
                  let ann = document.annotations.first(where: { $0.id == id }) {
            let box = ann.boundingBox
            target = CGPoint(x: box.minX, y: box.minY)
        } else {
            target = .zero
        }
        zoomLevel = 8.0
        zoomSubject.send(.zoomToPoint(target, zoomLevel: 8.0))
    }

    func zoomToSelectionBottomRight() {
        let target: CGPoint
        if let rect = activeSelectionRect {
            target = CGPoint(x: rect.standardized.maxX, y: rect.standardized.maxY)
        } else if let id = selectedAnnotationID,
                  let ann = document.annotations.first(where: { $0.id == id }) {
            let box = ann.boundingBox
            target = CGPoint(x: box.maxX, y: box.maxY)
        } else {
            target = CGPoint(x: document.pixelSize.width, y: document.pixelSize.height)
        }
        zoomLevel = 8.0
        zoomSubject.send(.zoomToPoint(target, zoomLevel: 8.0))
    }

    // MARK: - Color Sampling & Live Edge Detection Helpers (SPEC §3)

    func updateHoveredLocation(_ docPoint: CGPoint?, in renderedBase: CGImage?) {
        hoveredDocumentPoint = docPoint
        let newColor: BSColor?
        if let pt = docPoint, let img = renderedBase {
            newColor = samplePixelColor(at: pt, in: img)
        } else {
            newColor = nil
        }
        if newColor != hoveredPixelColor {
            hoveredPixelColor = newColor
            hoveredColorSubject.send(newColor)
        }
    }

    private func reschedulePendingTextConcealOCR() {
        for ann in document.annotations {
            if case .conceal(_, let mode, _, let textBoxes) = ann.kind,
               (mode == .blurText || mode == .eraseText),
               textBoxes == nil {
                scheduleTextConcealOCR(for: ann.id)
            }
        }
    }

    func samplePixelColor(at point: CGPoint, in image: CGImage) -> BSColor? {
        if let sampled = tools.imageProcessing.samplePixelColor(at: point, in: image) {
            return sampled
        }
        return fallbackSamplePixel(at: point, in: image)
    }

    func sampleDarkestTextColor(around point: CGPoint, in image: CGImage) -> BSColor? {
        if let sampled = tools.imageProcessing.sampleDarkestTextColor(around: point, radius: 10, in: image) {
            return sampled
        }
        return fallbackSampleDarkest(around: point, radius: 10, in: image)
    }

    func sampleAverageColor(in rect: CGRect, of image: CGImage) -> BSColor? {
        if let sampled = tools.imageProcessing.sampleAverageColor(in: rect, of: image) {
            return sampled
        }
        return fallbackSampleAverage(in: rect, of: image)
    }

    func detectRulerBounds(around point: CGPoint, in image: CGImage) -> CGRect? {
        if let detected = tools.imageProcessing.detectElementBounds(around: point, in: image) {
            return detected
        }
        return fallbackDetectElementBounds(around: point, in: image)
    }

    @discardableResult
    func copyColorToPasteboard(_ color: BSColor) -> String {
        let format = preferencesStore?.preferences.defaultColorFormat ?? .hex
        let formatted = format.format(color)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(formatted, forType: .string)
        return formatted
    }

    // MARK: - Rendering & Persistence

    func renderFinalImage(includeBackdrop: Bool, downscaleTo1x: Bool) throws -> CGImage {
        try renderer.renderDocument(document, includeBackdrop: includeBackdrop, downscaleTo1x: downscaleTo1x)
    }

    func markSaved(at url: URL) {
        document.lastSavedURL = url
        document.isDirty = false
        subject.send()
    }

    // MARK: - Internal Helpers

    func makeOrientedBaseImage() throws -> CGImage {
        let cropped: CGImage
        if document.cropRect != nil {
            let rect = document.effectivePixelRect
            do {
                cropped = try tools.imageProcessing.crop(document.baseImage, to: rect)
            } catch JiestError.notImplemented {
                cropped = try CanvasGeometry.cropCGImage(document.baseImage, to: rect)
            }
        } else {
            cropped = document.baseImage
        }
        return try CanvasGeometry.rotateCGImage(cropped, by: document.rotation)
    }

    private func activeSelectedIDs() -> Set<UUID> {
        if !selectedAnnotationIDs.isEmpty {
            return selectedAnnotationIDs
        }
        if let id = selectedAnnotationID {
            return [id]
        }
        return []
    }

    private func applyCurrentStyleToSelectedAnnotations(previousStyle: AnnotationStyle) {
        let targetIDs = activeSelectedIDs()
        guard !targetIDs.isEmpty else { return }

        var anyChanged = false
        for i in document.annotations.indices where targetIDs.contains(document.annotations[i].id) {
            var ann = document.annotations[i]
            let oldStyle = ann.style
            let oldKind = ann.kind
            ann.style = currentStyle

            switch ann.kind {
            case .conceal(let rect, let oldMode, let oldShape, let boxes):
                let newMode = (currentStyle.concealMode != previousStyle.concealMode)
                    ? currentStyle.concealMode
                    : oldMode
                let newShape = (currentStyle.concealShape != previousStyle.concealShape)
                    ? currentStyle.concealShape
                    : oldShape
                let newBoxes = (oldMode != newMode) ? nil : boxes
                ann.style.concealMode = newMode
                ann.style.concealShape = newShape
                ann.kind = .conceal(
                    rect: rect,
                    mode: newMode,
                    shape: newShape,
                    textBoxes: newBoxes
                )
            case .spotlight(let rect, let oldShape):
                let newShape = (currentStyle.spotlightShape != previousStyle.spotlightShape)
                    ? currentStyle.spotlightShape
                    : oldShape
                ann.style.spotlightShape = newShape
                ann.kind = .spotlight(rect: rect, shape: newShape)
            case .ruler(let start, let end, let oldUnit):
                let newUnit = (currentStyle.rulerUnit != previousStyle.rulerUnit)
                    ? currentStyle.rulerUnit
                    : oldUnit
                ann.style.rulerUnit = newUnit
                ann.kind = .ruler(start: start, end: end, unit: newUnit)
            default:
                break
            }

            if ann.style != oldStyle || ann.kind != oldKind {
                if !anyChanged {
                    pushUndoSnapshot()
                    anyChanged = true
                }
                document.annotations[i] = ann
                if case .conceal(_, let mode, _, let boxes) = ann.kind,
                   (mode == .blurText || mode == .eraseText),
                   boxes == nil {
                    scheduleTextConcealOCR(for: ann.id)
                }
            }
        }

        if anyChanged {
            recomputeExtendedCanvas()
            document.isDirty = true
        }
    }

    private func recomputeExtendedCanvas() {
        document.extendedCanvas = CanvasRenderer.computeAnnotationOnlyInsets(
            annotations: document.annotations,
            orientedPixelSize: document.pixelSize,
            scaleFactor: document.scaleFactor
        )
    }

    private func scheduleTextConcealOCR(for annotationID: UUID) {
        guard let ann = document.annotations.first(where: { $0.id == annotationID }),
              case .conceal(let rect, let mode, let shape, _) = ann.kind,
              (mode == .blurText || mode == .eraseText),
              let orientedBase = try? makeOrientedBaseImage() else {
            return
        }

        let ocrService = tools.ocr
        let language = preferencesStore?.preferences.primaryOCRLanguage ?? "en-US"
        Task { [weak self] in
            guard let result = try? await ocrService.recognizeText(
                in: orientedBase,
                regionOfInterest: rect,
                primaryLanguage: language,
                removeLineBreaks: false,
                detectQRCodes: false
            ) else {
                return
            }
            let boxes = result.blocks.map(\.imageBoundingBox)
            await MainActor.run { [weak self] in
                guard let self,
                      let idx = self.document.annotations.firstIndex(where: { $0.id == annotationID }),
                      case .conceal(let currentRect, let currentMode, _, _) = self.document.annotations[idx].kind,
                      currentMode == mode else {
                    return
                }
                self.document.annotations[idx].kind = .conceal(
                    rect: currentRect,
                    mode: currentMode,
                    shape: shape,
                    textBoxes: boxes
                )
                self.subject.send()
            }
        }
    }

    private func readPasteboardCGImage() -> CGImage? {
        let pb = NSPasteboard.general
        if let data = pb.data(forType: .png) ?? pb.data(forType: .tiff),
           let src = CGImageSourceCreateWithData(data as CFData, nil),
           let cgImage = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            return cgImage
        }
        if let nsImage = NSImage(pasteboard: pb) {
            var rect = CGRect(origin: .zero, size: nsImage.size)
            return nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }
        return nil
    }

    private func encodePNGFallback(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw JiestError.imageEncodingFailed("Failed to allocate PNG destination.")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw JiestError.imageEncodingFailed("Failed to finalize PNG data.")
        }
        return data as Data
    }

    private func createCompareGIFFallback(
        baseImage: CGImage,
        overlayImage: CGImage,
        overlayRect: CGRect,
        frameDelaySeconds: Double
    ) throws -> Data {
        guard let ctx = CanvasGeometry.makeRGBAContext(width: baseImage.width, height: baseImage.height) else {
            throw JiestError.imageProcessingFailed("Could not create Compare GIF frame context.")
        }
        ctx.draw(baseImage, in: CGRect(x: 0, y: 0, width: baseImage.width, height: baseImage.height))
        let cgOverlayRect = CGRect(
            x: overlayRect.minX,
            y: CGFloat(baseImage.height) - overlayRect.maxY,
            width: overlayRect.width,
            height: overlayRect.height
        )
        ctx.draw(overlayImage, in: cgOverlayRect)
        guard let frame2 = ctx.makeImage() else {
            throw JiestError.imageProcessingFailed("Could not compose Compare GIF frame 2.")
        }

        let output = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(output, UTType.gif.identifier as CFString, 2, nil) else {
            throw JiestError.imageEncodingFailed("Could not initialize GIF destination.")
        }
        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
        ]
        CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
        let frameProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: frameDelaySeconds]
        ]
        CGImageDestinationAddImage(dest, baseImage, frameProps as CFDictionary)
        CGImageDestinationAddImage(dest, frame2, frameProps as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw JiestError.imageEncodingFailed("Failed to finalize Compare GIF.")
        }
        return output as Data
    }

    // MARK: - Local Pixel Sampling & Edge Detection Fallbacks (Only If Tools Stub Returns nil)

    private func fallbackSamplePixel(at point: CGPoint, in image: CGImage) -> BSColor? {
        let x = Int(point.x.rounded(.down))
        let y = Int(point.y.rounded(.down))
        guard x >= 0, y >= 0, x < image.width, y < image.height else { return nil }
        guard let ctx = CanvasGeometry.makeRGBAContext(width: 1, height: 1),
              let data = ctx.data,
              let pixelImg = image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)) else {
            return nil
        }
        ctx.draw(pixelImg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = data.assumingMemoryBound(to: UInt8.self)
        let a = Double(p[3])
        if a <= 0 { return .clear }
        let unpremul = 255.0 / a
        return BSColor(
            red: min(1.0, (Double(p[0]) * unpremul) / 255.0),
            green: min(1.0, (Double(p[1]) * unpremul) / 255.0),
            blue: min(1.0, (Double(p[2]) * unpremul) / 255.0),
            alpha: a / 255.0
        )
    }

    private func fallbackSampleDarkest(around point: CGPoint, radius: Int, in image: CGImage) -> BSColor? {
        let cx = Int(point.x.rounded())
        let cy = Int(point.y.rounded())
        let minX = max(0, cx - radius)
        let minY = max(0, cy - radius)
        let maxX = min(image.width - 1, cx + radius)
        let maxY = min(image.height - 1, cy + radius)
        let w = maxX - minX + 1
        let h = maxY - minY + 1
        guard w > 0, h > 0,
              let cropped = image.cropping(to: CGRect(x: minX, y: minY, width: w, height: h)),
              let ctx = CanvasGeometry.makeRGBAContext(width: w, height: h),
              let data = ctx.data else {
            return nil
        }
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow

        var darkestColor: BSColor?
        var lowestLum = Double.greatestFiniteMagnitude
        for y in 0..<h {
            for x in 0..<w {
                let o = y * bpr + x * 4
                let a = Double(ptr[o + 3])
                guard a > 128 else { continue }
                let scale = 255.0 / a
                let color = BSColor(
                    red: min(1.0, Double(ptr[o]) * scale / 255.0),
                    green: min(1.0, Double(ptr[o + 1]) * scale / 255.0),
                    blue: min(1.0, Double(ptr[o + 2]) * scale / 255.0),
                    alpha: 1.0
                )
                let lum = color.relativeLuminance
                if lum < lowestLum {
                    lowestLum = lum
                    darkestColor = color
                }
            }
        }
        return darkestColor
    }

    private func fallbackSampleAverage(in rect: CGRect, of image: CGImage) -> BSColor? {
        let clamped = rect.standardized.integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard !clamped.isEmpty,
              let cropped = image.cropping(to: clamped),
              let ctx = CanvasGeometry.makeRGBAContext(width: 1, height: 1),
              let data = ctx.data else {
            return nil
        }
        ctx.interpolationQuality = .high
        ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let p = data.assumingMemoryBound(to: UInt8.self)
        let a = Double(p[3])
        if a <= 0 { return .clear }
        let unpremul = 255.0 / a
        return BSColor(
            red: min(1.0, (Double(p[0]) * unpremul) / 255.0),
            green: min(1.0, (Double(p[1]) * unpremul) / 255.0),
            blue: min(1.0, (Double(p[2]) * unpremul) / 255.0),
            alpha: a / 255.0
        )
    }

    private func fallbackDetectElementBounds(around point: CGPoint, in image: CGImage) -> CGRect? {
        let w = image.width
        let h = image.height
        let px = Int(point.x.rounded(.down))
        let py = Int(point.y.rounded(.down))
        guard px >= 0, py >= 0, px < w, py < h,
              let ctx = CanvasGeometry.makeRGBAContext(width: w, height: h),
              let data = ctx.data else {
            return nil
        }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        let ptr = data.assumingMemoryBound(to: UInt8.self)
        let bpr = ctx.bytesPerRow

        func rgbAt(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let o = y * bpr + x * 4
            return (Int(ptr[o]), Int(ptr[o + 1]), Int(ptr[o + 2]))
        }

        let originRGB = rgbAt(px, py)
        let threshold = 22

        func differs(_ x: Int, _ y: Int) -> Bool {
            let c = rgbAt(x, y)
            return abs(c.0 - originRGB.0) + abs(c.1 - originRGB.1) + abs(c.2 - originRGB.2) > threshold
        }

        var left = px
        while left > 0 && !differs(left - 1, py) { left -= 1 }
        var right = px
        while right < w - 1 && !differs(right + 1, py) { right += 1 }
        var top = py
        while top > 0 && !differs(px, top - 1) { top -= 1 }
        var bottom = py
        while bottom < h - 1 && !differs(px, bottom + 1) { bottom += 1 }

        return CGRect(x: left, y: top, width: right - left + 1, height: bottom - top + 1)
    }
}
