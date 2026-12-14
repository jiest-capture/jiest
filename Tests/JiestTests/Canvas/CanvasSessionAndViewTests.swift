import AppKit
import Carbon.HIToolbox
import Combine
import CoreGraphics
import Foundation
import os
import XCTest
@testable import Jiest

@MainActor
final class CanvasSessionAndViewTests: XCTestCase {
    private var suiteName: String!
    private var userDefaults: UserDefaults!
    private var prefsStore: PreferencesStore!
    private var mockProcessing: CanvasMockImageProcessing!
    private var tools: ToolsModuleServices!
    private var canvasServices: CanvasModuleServices!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.canvas.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
        prefsStore = PreferencesStore(userDefaults: userDefaults)
        mockProcessing = CanvasMockImageProcessing()
        tools = ToolsModuleServices(
            ocr: StubOCRServiceForCanvasTests(),
            imageProcessing: mockProcessing,
            imageEncoding: CanvasTestImageEncoding()
        )
        canvasServices = CanvasModule.makeServices(preferencesStore: prefsStore, tools: tools)
    }

    override func tearDown() async throws {
        userDefaults.removePersistentDomain(forName: suiteName)
        userDefaults = nil
        prefsStore = nil
        mockProcessing = nil
        tools = nil
        canvasServices = nil
    }

    private func makeTestImage(width: Int = 200, height: Int = 120, color: BSColor = .white) -> CGImage {
        let ctx = CanvasGeometry.makeRGBAContext(width: width, height: height)!
        ctx.setFillColor(color.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    private func makeSession(width: Int = 200, height: Int = 120, scale: CGFloat = 2.0) -> CanvasSession {
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: width, height: height), scaleFactor: scale)
        return canvasServices.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: tools
        ) as! CanvasSession
    }

    // MARK: - 1. Editable 90° CW & CCW Rotation Round-Trips Across ALL 13 Annotation Types

    func testEditableRotation4x90EqualsIdentityForAll13AnnotationTypes() throws {
        let session = makeSession(width: 200, height: 120, scale: 2.0)
        let overlayPNG = try CanvasTestImageEncoding().encode(
            makeTestImage(width: 30, height: 20, color: .annotationGreen),
            format: .png,
            quality: 1,
            scaleFactor: 1,
            downscaleTo1x: false
        ).data

        let allAnnotations: [Annotation] = [
            Annotation(kind: .line(start: CGPoint(x: 10, y: 20), end: CGPoint(x: 150, y: 90))),
            Annotation(kind: .arrow(start: CGPoint(x: 15, y: 25), end: CGPoint(x: 160, y: 80), controlPoint: CGPoint(x: 90, y: 10))),
            Annotation(kind: .rectangle(rect: CGRect(x: 20, y: 30, width: 60, height: 40))),
            Annotation(kind: .oval(rect: CGRect(x: 40, y: 20, width: 50, height: 30))),
            Annotation(kind: .text(origin: CGPoint(x: 25, y: 35), boxSize: CGSize(width: 80, height: 30), content: "Label")),
            Annotation(kind: .text(origin: CGPoint(x: 100, y: 50), boxSize: nil, content: "Auto")),
            Annotation(kind: .freehand(points: [CGPoint(x: 5, y: 5), CGPoint(x: 20, y: 30), CGPoint(x: 45, y: 25)])),
            Annotation(kind: .highlighter(points: [CGPoint(x: 12, y: 60), CGPoint(x: 112, y: 60)])),
            Annotation(kind: .conceal(rect: CGRect(x: 60, y: 40, width: 50, height: 20), mode: .blurText, shape: .rectangle, textBoxes: [CGRect(x: 65, y: 42, width: 20, height: 10)])),
            Annotation(kind: .spotlight(rect: CGRect(x: 10, y: 10, width: 40, height: 30), shape: .oval)),
            Annotation(kind: .counter(position: CGPoint(x: 80, y: 60), label: "1", pointerAngleRadians: 0.4, pointerVisible: true)),
            Annotation(kind: .magnifier(sourceCenter: CGPoint(x: 30, y: 30), sourceRadius: 15, calloutCenter: CGPoint(x: 140, y: 70), calloutRadius: 30)),
            Annotation(kind: .ruler(start: CGPoint(x: 10, y: 100), end: CGPoint(x: 110, y: 100), unit: .pixels)),
            Annotation(kind: .imageOverlay(rect: CGRect(x: 50, y: 15, width: 30, height: 20), pngData: overlayPNG, isSemiTransparent: false, cornerRadius: 4))
        ]

        for ann in allAnnotations {
            session.addAnnotation(ann)
        }
        let originals = session.document.annotations

        // 1x CW swaps dimensions & transforms coordinates
        session.rotateClockwise()
        XCTAssertEqual(session.document.rotation, .deg90)
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 120, height: 200))
        if case .line(let s, _) = session.document.annotations[0].kind {
            // (10, 20) in (200, 120) rotated 90° CW -> (120 - 20, 10) = (100, 10)
            XCTAssertEqual(s.x, 100, accuracy: 1e-4)
            XCTAssertEqual(s.y, 10, accuracy: 1e-4)
        } else {
            XCTFail("Expected line at index 0")
        }

        // Complete 4× 90° CW -> exact identity!
        session.rotateClockwise()
        session.rotateClockwise()
        session.rotateClockwise()
        XCTAssertEqual(session.document.rotation, .deg0)
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 200, height: 120))
        assertAnnotationsApproximatelyEqual(session.document.annotations, originals)

        // 4× 90° CCW -> exact identity!
        for _ in 0..<4 {
            session.rotateCounterclockwise()
        }
        XCTAssertEqual(session.document.rotation, .deg0)
        assertAnnotationsApproximatelyEqual(session.document.annotations, originals)

        // CW then CCW -> exact identity!
        session.rotateClockwise()
        session.rotateCounterclockwise()
        assertAnnotationsApproximatelyEqual(session.document.annotations, originals)
    }

    // MARK: - 2. Non-Destructive Crop, Crop + Rotate + Reset Crop

    func testNonDestructiveCropRotateAndResetPreservesAnnotationPixels() {
        let session = makeSession(width: 120, height: 80, scale: 2.0)
        let pin = Annotation(kind: .counter(position: CGPoint(x: 30, y: 30), label: "1", pointerAngleRadians: 0, pointerVisible: true))
        session.addAnnotation(pin)

        // Crop to (10, 10, 50, 40) -> pin moves to (20, 20) in cropped visible coordinates
        session.applyCrop(CGRect(x: 10, y: 10, width: 50, height: 40))
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 50, height: 40))
        if case .counter(let p, _, _, _) = session.document.annotations[0].kind {
            XCTAssertEqual(p.x, 20, accuracy: 1e-4)
            XCTAssertEqual(p.y, 20, accuracy: 1e-4)
        } else {
            XCTFail("Expected counter")
        }

        // Rotate 90° CW while cropped -> (40, 50), then Reset Crop -> full rotated (80, 120), pin lands on exact rotated original pixel (50, 30)!
        session.rotateClockwise()
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 40, height: 50))
        session.resetCrop()
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 80, height: 120))
        if case .counter(let p, _, _, _) = session.document.annotations[0].kind {
            // Original (30, 30) in (120, 80) rotated 90° CW = (80 - 30, 30) = (50, 30)
            XCTAssertEqual(p.x, 50, accuracy: 1e-4)
            XCTAssertEqual(p.y, 30, accuracy: 1e-4)
        } else {
            XCTFail("Expected counter")
        }
    }

    // MARK: - 3. Multi-Step Undo/Redo & Coalesced Interactive Drag

    func testMultiStepUndoRedoAndCoalescedInteractiveDrag() throws {
        let session = makeSession(width: 200, height: 120, scale: 2.0)
        XCTAssertFalse(session.canUndo)
        XCTAssertFalse(session.canRedo)

        let rect = Annotation(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 30)))
        session.addAnnotation(rect) // Step 1
        session.selectedAnnotationID = rect.id
        session.nudgeSelectionOrAnnotation(dx: 10, dy: 5) // Step 2
        session.applyCrop(CGRect(x: 5, y: 5, width: 100, height: 80)) // Step 3
        session.rotateClockwise() // Step 4
        session.updateBackdrop(BackdropConfig(isEnabled: true, mode: .solid)) // Step 5

        // Coalesced 5-frame drag counts as ONE undo step (Step 6)
        session.beginInteractiveMutation()
        for step in 1...5 {
            var moved = session.document.annotations[0]
            moved = CanvasGeometry.translateAnnotation(moved, dx: CGFloat(step), dy: 0)
            session.updateAnnotationLive(moved)
        }
        session.commitInteractiveMutation()

        XCTAssertTrue(session.canUndo)
        // Undo 6 steps back to empty clean state
        for _ in 0..<6 {
            session.undo()
        }
        XCTAssertEqual(session.document.annotations.count, 0)
        XCTAssertNil(session.document.cropRect)
        XCTAssertEqual(session.document.rotation, .deg0)
        XCTAssertFalse(session.document.backdrop.isEnabled)
        XCTAssertFalse(session.canUndo)
        XCTAssertTrue(session.canRedo)

        // Redo all 6 steps
        for _ in 0..<6 {
            session.redo()
        }
        XCTAssertEqual(session.document.annotations.count, 1)
        XCTAssertNotNil(session.document.cropRect)
        XCTAssertEqual(session.document.rotation, .deg90)
        XCTAssertTrue(session.document.backdrop.isEnabled)
        XCTAssertFalse(session.canRedo)
    }

    // MARK: - 4. Counter Auto-Increment, Seed Randomize, Conceal/Spotlight 1-9, Resize Presets, Compare GIF & Rasterize

    func testToolsCounterResizeCompareGIFAndRasterizeUndo() throws {
        let session = makeSession(width: 200, height: 100, scale: 2.0)

        // Counter auto-increment + custom label override
        let c1 = Annotation(kind: .counter(position: CGPoint(x: 20, y: 20), label: "1", pointerAngleRadians: 0, pointerVisible: true))
        let c2 = Annotation(kind: .counter(position: CGPoint(x: 60, y: 20), label: "2", pointerAngleRadians: 0, pointerVisible: true))
        session.addAnnotation(c1)
        session.addAnnotation(c2)
        XCTAssertEqual(session.document.nextCounterValue, 3)

        session.selectedAnnotationID = c2.id
        session.overrideSelectedCounterLabel("9A")
        if case .counter(_, let label, _, _) = session.document.annotations[1].kind {
            XCTAssertEqual(label, "9A")
        } else {
            XCTFail("Expected counter")
        }

        // Spotlight dimness 1-9 & Conceal intensity 1-9 & Hand-drawn seed randomize
        let spot = Annotation(kind: .spotlight(rect: CGRect(x: 10, y: 10, width: 40, height: 40), shape: .rectangle))
        session.addAnnotation(spot)
        session.selectedAnnotationID = spot.id
        session.setSelectedSpotlightDimness(9)
        XCTAssertEqual(session.document.annotations.last?.style.spotlightDimness, 9)

        let conceal = Annotation(kind: .conceal(rect: CGRect(x: 50, y: 10, width: 40, height: 40), mode: .blur, shape: .oval, textBoxes: nil))
        session.addAnnotation(conceal)
        session.selectedAnnotationID = conceal.id
        session.setSelectedConcealIntensity(8)
        XCTAssertEqual(session.document.annotations.last?.style.concealIntensity, 8)

        let oldSeed = session.document.annotations.last?.style.handDrawnSeed
        session.randomizeHandDrawnSeed()
        XCTAssertNotEqual(session.document.annotations.last?.style.handDrawnSeed, oldSeed)

        // Image overlay + transparency toggle + Compare GIF export
        try session.insertImageOverlay(makeTestImage(width: 40, height: 30, color: .annotationOrange), at: CGRect(x: 10, y: 10, width: 40, height: 30))
        let overlayID = try XCTUnwrap(session.selectedAnnotationID)
        session.toggleOverlayTransparency(id: overlayID)
        if case .imageOverlay(_, _, let isSemi, _) = session.document.annotations.first(where: { $0.id == overlayID })?.kind {
            XCTAssertTrue(isSemi)
        } else {
            XCTFail("Expected imageOverlay")
        }
        let gifData = try session.exportCompareGIF(overlayID: overlayID)
        XCTAssertEqual(mockProcessing.calls.compareGIFCount, 1)
        XCTAssertGreaterThan(gifData.count, 10)
        XCTAssertEqual(String(data: gifData.prefix(3), encoding: .ascii), "GIF")

        // Resize preset 50%
        try session.applyResizePreset(.percent50)
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 100, height: 50))
        XCTAssertEqual(mockProcessing.calls.resizeCount, 1)

        // Rasterize merges everything and is undoable!
        session.updateBackdrop(BackdropConfig(isEnabled: true, mode: .solid))
        try session.rasterize()
        XCTAssertTrue(session.document.annotations.isEmpty)
        XCTAssertFalse(session.document.backdrop.isEnabled)
        XCTAssertEqual(session.document.rotation, .deg0)
        XCTAssertNil(session.document.cropRect)

        session.undo()
        XCTAssertFalse(session.document.annotations.isEmpty)
        XCTAssertTrue(session.document.backdrop.isEnabled)
    }

    // MARK: - 5. Freehand Shape Correction & Snapping Engine

    func testFreehandShapeCorrectionAndSmartSnapping() {
        // Single-click dot stays dot even when shapeCorrection == .rectangle
        let singleDot = FreehandShapeDetector.processStroke(points: [CGPoint(x: 50, y: 50)], mode: .rectangle)
        XCTAssertEqual(singleDot, .freehand([CGPoint(x: 50, y: 50)]))

        // Rectangular stroke snaps to rectangle
        let boxStroke = [
            CGPoint(x: 10, y: 10), CGPoint(x: 110, y: 12),
            CGPoint(x: 108, y: 70), CGPoint(x: 11, y: 69),
            CGPoint(x: 10, y: 10)
        ]
        if case .rectangle(let rect) = FreehandShapeDetector.processStroke(points: boxStroke, mode: .rectangle) {
            XCTAssertEqual(rect.width, 100, accuracy: 2)
            XCTAssertEqual(rect.height, 60, accuracy: 2)
        } else {
            XCTFail("Expected fitted rectangle")
        }

        // Circular stroke auto-classifies as oval
        var circlePoints: [CGPoint] = []
        for i in 0...32 {
            let a = (CGFloat(i) / 32.0) * 2.0 * .pi
            circlePoints.append(CGPoint(x: 100 + cos(a) * 40, y: 100 + sin(a) * 40))
        }
        if case .oval(let ovalRect) = FreehandShapeDetector.autoClassify(points: circlePoints) {
            XCTAssertEqual(ovalRect.width, 80, accuracy: 2)
            XCTAssertEqual(ovalRect.height, 80, accuracy: 2)
        } else {
            XCTFail("Expected circle stroke to auto-classify as oval")
        }

        // Smart object snapping aligns moving rect to canvas center & sibling edges
        let snap = CanvasSnapEngine.computeSnap(
            movingRect: CGRect(x: 82, y: 47, width: 40, height: 30), // midX=102 (2px from 100), midY=62 (2px from 60)
            canvasSize: CGSize(width: 200, height: 120),
            otherRects: [],
            threshold: 6.0
        )
        XCTAssertEqual(snap.delta.width, -2, accuracy: 1e-4)
        XCTAssertEqual(snap.delta.height, -2, accuracy: 1e-4)
        XCTAssertEqual(snap.guides.count, 2)
    }

    // MARK: - 6. Interactive AppKit Canvas View Integration & Coordinate Mapping

    func testInteractiveCanvasViewCreationZoomAndCoordinateRoundTrip() {
        let session = makeSession(width: 240, height: 160, scale: 2.0)
        let view = canvasServices.sessionProvider.makeCanvasView(for: session)
        let scrollView = view as? CanvasContainerScrollView
        XCTAssertNotNil(scrollView)
        guard let canvasView = scrollView?.canvasView else { return }

        // Test coordinate conversion round-trip across zoom levels and with Backdrop enabled
        let testPt = CGPoint(x: 123.5, y: 78.25)
        for zoom in [0.5, 1.0, 4.0, 8.0] as [CGFloat] {
            session.zoomLevel = zoom
            canvasView.refreshFromSession(invalidateRenderCache: false)
            let vp = canvasView.viewPoint(fromDocumentPoint: testPt)
            let back = canvasView.documentPoint(fromViewPoint: vp)
            XCTAssertEqual(back.x, testPt.x, accuracy: 1e-3)
            XCTAssertEqual(back.y, testPt.y, accuracy: 1e-3)
        }

        // Enable Backdrop and ensure coordinate round-trip still holds
        session.updateBackdrop(BackdropConfig(isEnabled: true, mode: .colormix, padding: 12))
        let vpWithBackdrop = canvasView.viewPoint(fromDocumentPoint: testPt)
        let backWithBackdrop = canvasView.documentPoint(fromViewPoint: vpWithBackdrop)
        XCTAssertEqual(backWithBackdrop.x, testPt.x, accuracy: 1e-3)
        XCTAssertEqual(backWithBackdrop.y, testPt.y, accuracy: 1e-3)

        // Selection zoom shortcuts Q/W/Selection/100%
        session.activeSelectionRect = CGRect(x: 20, y: 30, width: 80, height: 60)
        session.zoomToSelectionTopLeft()
        XCTAssertEqual(session.zoomLevel, 8.0)
        session.zoomToSelectionBottomRight()
        XCTAssertEqual(session.zoomLevel, 8.0)
        session.zoomToActualSize()
        XCTAssertEqual(session.zoomLevel, 1.0)

        // Imprint selection size stamps width + height rulers
        session.imprintSelectionSize()
        XCTAssertEqual(session.document.annotations.count, 2)

        // Render canvas view into an offscreen bitmap context at 400% zoom (exercises pixel grid + chrome drawing)
        session.zoomLevel = 4.0
        canvasView.refreshFromSession(invalidateRenderCache: true)
        let rep = canvasView.bitmapImageRepForCachingDisplay(in: CGRect(x: 0, y: 0, width: 200, height: 200))
        XCTAssertNotNil(rep)
        if let rep {
            canvasView.cacheDisplay(in: CGRect(x: 0, y: 0, width: 200, height: 200), to: rep)
        }
    }

    // MARK: - 7. Selection Nudging, Resizing & Sub-Toolbar Style Synchronization

    func testSelectionNudgingResizingAndStyleSyncOnSelection() {
        let session = makeSession(width: 200, height: 120, scale: 2.0)

        // Selection rect 1px & 10px nudge + Cmd+Arrow resize
        session.activeSelectionRect = CGRect(x: 20, y: 20, width: 60, height: 40)
        session.nudgeSelectionOrAnnotation(dx: 1, dy: 0)
        XCTAssertEqual(session.activeSelectionRect, CGRect(x: 21, y: 20, width: 60, height: 40))
        session.nudgeSelectionOrAnnotation(dx: 10, dy: 10)
        XCTAssertEqual(session.activeSelectionRect, CGRect(x: 31, y: 30, width: 60, height: 40))
        session.resizeSelection(dw: 10, dh: -5)
        XCTAssertEqual(session.activeSelectionRect, CGRect(x: 31, y: 30, width: 70, height: 35))

        // Style synchronization: editing currentStyle updates selected annotation and ruler unit toggle updates selected ruler
        let ruler = Annotation(kind: .ruler(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 90, y: 10), unit: .pixels))
        session.addAnnotation(ruler)
        session.selectedAnnotationID = ruler.id
        session.currentStyle.strokeColor = .annotationGreen
        XCTAssertEqual(session.document.annotations.first?.style.strokeColor, .annotationGreen)

        session.measurementUnit = .points
        if case .ruler(_, _, let unit) = session.document.annotations.first?.kind {
            XCTAssertEqual(unit, .points)
        } else {
            XCTFail("Expected ruler unit to switch to points")
        }

        // Nudging selected annotation moves it by exact delta
        session.nudgeSelectionOrAnnotation(dx: 5, dy: 15)
        if case .ruler(let s, let e, _) = session.document.annotations.first?.kind {
            XCTAssertEqual(s, CGPoint(x: 15, y: 25))
            XCTAssertEqual(e, CGPoint(x: 95, y: 25))
        } else {
            XCTFail("Expected nudged ruler")
        }
    }

    // MARK: - 8. Accurate Hit-Testing Across All 13 Annotation Types

    func testHitTestingAllThirteenAnnotationTypes() throws {
        let png = try CanvasTestImageEncoding().encode(makeTestImage(width: 20, height: 20), format: .png, quality: 1, scaleFactor: 1, downscaleTo1x: false).data

        let cases: [(name: String, ann: Annotation, hitPoint: CGPoint, missPoint: CGPoint)] = [
            ("line", Annotation(kind: .line(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 110, y: 10))), CGPoint(x: 60, y: 12), CGPoint(x: 60, y: 80)),
            ("curvedArrow", Annotation(kind: .arrow(start: CGPoint(x: 10, y: 100), end: CGPoint(x: 110, y: 100), controlPoint: CGPoint(x: 60, y: 20))), CGPoint(x: 60, y: 60), CGPoint(x: 60, y: 100)),
            ("rectStroke", Annotation(kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 100, height: 80)), style: AnnotationStyle(fillMode: .transparent)), CGPoint(x: 20, y: 50), CGPoint(x: 70, y: 60)),
            ("rectOpaque", Annotation(kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 100, height: 80)), style: AnnotationStyle(fillMode: .opaque)), CGPoint(x: 70, y: 60), CGPoint(x: 180, y: 180)),
            ("ovalOpaque", Annotation(kind: .oval(rect: CGRect(x: 20, y: 20, width: 100, height: 80)), style: AnnotationStyle(fillMode: .opaque)), CGPoint(x: 70, y: 60), CGPoint(x: 200, y: 200)),
            ("text", Annotation(kind: .text(origin: CGPoint(x: 30, y: 30), boxSize: CGSize(width: 80, height: 30), content: "Hi")), CGPoint(x: 50, y: 45), CGPoint(x: 200, y: 200)),
            ("freehand", Annotation(kind: .freehand(points: [CGPoint(x: 10, y: 10), CGPoint(x: 50, y: 50)])), CGPoint(x: 30, y: 30), CGPoint(x: 180, y: 10)),
            ("highlighter", Annotation(kind: .highlighter(points: [CGPoint(x: 10, y: 40), CGPoint(x: 90, y: 40)])), CGPoint(x: 50, y: 40), CGPoint(x: 50, y: 120)),
            ("conceal", Annotation(kind: .conceal(rect: CGRect(x: 40, y: 40, width: 60, height: 40), mode: .blur, shape: .rectangle, textBoxes: nil)), CGPoint(x: 70, y: 60), CGPoint(x: 5, y: 5)),
            ("spotlight", Annotation(kind: .spotlight(rect: CGRect(x: 40, y: 40, width: 60, height: 40), shape: .oval)), CGPoint(x: 70, y: 60), CGPoint(x: 5, y: 5)),
            ("counter", Annotation(kind: .counter(position: CGPoint(x: 80, y: 80), label: "1", pointerAngleRadians: 0, pointerVisible: true)), CGPoint(x: 82, y: 82), CGPoint(x: 10, y: 10)),
            ("magnifier", Annotation(kind: .magnifier(sourceCenter: CGPoint(x: 30, y: 30), sourceRadius: 15, calloutCenter: CGPoint(x: 140, y: 100), calloutRadius: 25)), CGPoint(x: 140, y: 100), CGPoint(x: 10, y: 180)),
            ("ruler", Annotation(kind: .ruler(start: CGPoint(x: 20, y: 50), end: CGPoint(x: 120, y: 50), unit: .pixels)), CGPoint(x: 70, y: 50), CGPoint(x: 70, y: 150)),
            ("imageOverlay", Annotation(kind: .imageOverlay(rect: CGRect(x: 30, y: 30, width: 40, height: 40), pngData: png, isSemiTransparent: false, cornerRadius: 0)), CGPoint(x: 50, y: 50), CGPoint(x: 180, y: 180))
        ]

        for testCase in cases {
            XCTAssertTrue(
                CanvasGeometry.hitTestAnnotation(testCase.ann, at: testCase.hitPoint, scaleFactor: 1.0),
                "Expected hit for \(testCase.name)"
            )
            XCTAssertFalse(
                CanvasGeometry.hitTestAnnotation(testCase.ann, at: testCase.missPoint, scaleFactor: 1.0),
                "Expected miss for \(testCase.name)"
            )
        }
    }

    // MARK: - 9. Real ToolsModule + CanvasModule End-to-End Pipeline

    func testRealToolsModuleIntegrationEndToEndRenderAndCompareGIF() throws {
        let realTools = ToolsModule.makeServices(preferencesStore: prefsStore)
        let realCanvas = CanvasModule.makeServices(preferencesStore: prefsStore, tools: realTools)

        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 240, height: 160, color: .white), scaleFactor: 2.0)
        let session = realCanvas.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: realTools
        )

        session.addAnnotation(Annotation(kind: .conceal(rect: CGRect(x: 20, y: 20, width: 60, height: 40), mode: .blur, shape: .rectangle, textBoxes: nil)))
        session.addAnnotation(Annotation(kind: .conceal(rect: CGRect(x: 100, y: 20, width: 60, height: 40), mode: .erase, shape: .oval, textBoxes: nil)))
        session.addAnnotation(Annotation(kind: .arrow(start: CGPoint(x: 20, y: 120), end: CGPoint(x: 200, y: 120), controlPoint: CGPoint(x: 110, y: 70)), style: AnnotationStyle(isHandDrawn: true)))
        session.addAnnotation(Annotation(kind: .spotlight(rect: CGRect(x: 15, y: 15, width: 150, height: 90), shape: .rectangle)))
        session.updateBackdrop(BackdropConfig(isEnabled: true, mode: .colormix, gradientType: .mesh, aspectRatio: .ratio16x9))

        try session.insertImageOverlay(makeTestImage(width: 40, height: 40, color: .annotationRed), at: CGRect(x: 30, y: 30, width: 40, height: 40))
        let overlayID = try XCTUnwrap(session.selectedAnnotationID)

        let renderedFull = try session.renderFinalImage(includeBackdrop: true, downscaleTo1x: false)
        XCTAssertGreaterThan(renderedFull.width, 240)
        let rendered1x = try session.renderFinalImage(includeBackdrop: true, downscaleTo1x: true)
        XCTAssertEqual(rendered1x.width, Int((CGFloat(renderedFull.width) / 2.0).rounded()), accuracy: 1)

        let gif = try session.exportCompareGIF(overlayID: overlayID)
        XCTAssertEqual(String(data: gif.prefix(3), encoding: .ascii), "GIF")
    }

    // MARK: - 10. Verifier Fixes: First Responder, Edit Actions, Hover Color Publisher, Highlighter Yellow, Text-Conceal Re-OCR & Dark Checkerboard

    func testScrollViewForwardsFirstResponderAndEditResponderActions() {
        let session = makeSession(width: 200, height: 120, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        // Verify CanvasContainerScrollView forwards first responder to InteractiveCanvasView
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        XCTAssertTrue(scrollView.acceptsFirstResponder)
        XCTAssertTrue(window.makeFirstResponder(scrollView))
        XCTAssertTrue(window.firstResponder === canvasView)

        // AppKit standard Edit actions: selectAll, copy, paste, cut, deleteBackward
        let rectAnn = Annotation(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 30)))
        session.addAnnotation(rectAnn)
        canvasView.selectAll(nil)
        XCTAssertEqual(session.selectedAnnotationID, rectAnn.id)

        // Ensure NSPasteboard doesn't accidentally hold an image so paste duplicates annotation
        NSPasteboard.general.clearContents()
        canvasView.copy(nil)
        canvasView.paste(nil)
        XCTAssertEqual(session.document.annotations.count, 2)

        canvasView.cut(nil)
        XCTAssertEqual(session.document.annotations.count, 1)

        canvasView.selectAll(nil)
        canvasView.deleteBackward(nil)
        XCTAssertTrue(session.document.annotations.isEmpty)
    }

    func testHoveredColorPublisherEmitsWithoutTriggeringStateDidChange() {
        let session = makeSession(width: 100, height: 100, scale: 1.0)
        let twoToneCtx = CanvasGeometry.makeRGBAContext(width: 100, height: 100)!
        twoToneCtx.setFillColor(BSColor.annotationRed.cgColor)
        twoToneCtx.fill(CGRect(x: 0, y: 0, width: 50, height: 100))
        twoToneCtx.setFillColor(BSColor.annotationBlue.cgColor)
        twoToneCtx.fill(CGRect(x: 50, y: 0, width: 50, height: 100))
        let img = twoToneCtx.makeImage()!

        var receivedColors: [BSColor?] = []
        var stateChanges = 0
        var cancellables: Set<AnyCancellable> = []

        session.hoveredColorDidChange
            .sink { receivedColors.append($0) }
            .store(in: &cancellables)
        session.stateDidChange
            .sink { stateChanges += 1 }
            .store(in: &cancellables)

        // Hover over red pixel twice -> emits once
        session.updateHoveredLocation(CGPoint(x: 10, y: 10), in: img)
        session.updateHoveredLocation(CGPoint(x: 15, y: 10), in: img)
        // Move to blue pixel -> emits second color
        session.updateHoveredLocation(CGPoint(x: 75, y: 10), in: img)
        // Exit canvas -> emits nil
        session.updateHoveredLocation(nil, in: nil)

        XCTAssertEqual(stateChanges, 0, "Hovering must not fire stateDidChange")
        XCTAssertEqual(receivedColors.count, 3)
        XCTAssertEqual(receivedColors[0]?.r8, BSColor.annotationRed.r8)
        XCTAssertEqual(receivedColors[1]?.b8, BSColor.annotationBlue.b8)
        XCTAssertNil(receivedColors[2])
        XCTAssertNil(session.hoveredPixelColor)
    }

    func testHighlighterDefaultYellowAndMovedTextConcealReOCR() async throws {
        let countingOCR = CountingOCRServiceForCanvasTests()
        let customTools = ToolsModuleServices(
            ocr: countingOCR,
            imageProcessing: mockProcessing,
            imageEncoding: CanvasTestImageEncoding()
        )
        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 200, height: 120), scaleFactor: 2.0)
        let session = canvasServices.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(strokeColor: .annotationRed),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: customTools
        ) as! CanvasSession

        // Switching to highlighter from default red picks highlighterYellow
        session.activeTool = .highlighter
        XCTAssertEqual(session.currentStyle.strokeColor, .highlighterYellow)

        // Switching to highlighter from custom green preserves custom green
        session.activeTool = .select
        session.currentStyle.strokeColor = .annotationGreen
        session.activeTool = .highlighter
        XCTAssertEqual(session.currentStyle.strokeColor, .annotationGreen)

        // Moving a .blurText conceal clears stale textBoxes and re-runs OCR on commitInteractiveMutation()
        let initialBox = CGRect(x: 25, y: 25, width: 30, height: 10)
        let conceal = Annotation(
            kind: .conceal(rect: CGRect(x: 20, y: 20, width: 60, height: 30), mode: .blurText, shape: .rectangle, textBoxes: [initialBox]),
            style: AnnotationStyle(concealMode: .blurText)
        )
        session.addAnnotation(conceal)
        XCTAssertEqual(countingOCR.callCount, 0, "Pre-populated textBoxes should not immediately re-OCR")

        session.beginInteractiveMutation()
        let moved = CanvasGeometry.translateAnnotation(session.document.annotations[0], dx: 40, dy: 20)
        if case .conceal(_, _, _, let boxesAfterMove) = moved.kind {
            XCTAssertNil(boxesAfterMove, "Translating blurText conceal must clear stale textBoxes")
        } else {
            XCTFail("Expected conceal")
        }
        session.updateAnnotationLive(moved)
        session.commitInteractiveMutation()

        // Allow async OCR task to run and populate updated boxes
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(countingOCR.callCount, 1, "commitInteractiveMutation must reschedule OCR for blurText with nil textBoxes")
        if case .conceal(_, _, _, let refreshedBoxes) = session.document.annotations.first?.kind {
            XCTAssertEqual(refreshedBoxes?.count, 1)
        } else {
            XCTFail("Expected refreshed blurText boxes")
        }

        // Crop preserves textBoxes translated relative to the same pixels (does NOT wipe them)
        session.applyCrop(CGRect(x: 10, y: 10, width: 150, height: 100))
        if case .conceal(_, _, _, let cropBoxes) = session.document.annotations.first?.kind {
            XCTAssertEqual(cropBoxes?.count, 1)
        } else {
            XCTFail("Expected crop to preserve textBoxes")
        }
    }

    func testDarkModeAdaptiveCheckerboardRendersDarkTiles() throws {
        // Transparent base image so checkerboard shows through
        let transparentCtx = CanvasGeometry.makeRGBAContext(width: 80, height: 80)!
        let transparentImage = transparentCtx.makeImage()!
        let doc = ScreenshotDocument(baseImage: transparentImage, scaleFactor: 1.0)
        let session = canvasServices.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: tools
        ) as! CanvasSession

        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView
        canvasView.appearance = NSAppearance(named: .darkAqua)
        canvasView.refreshFromSession(invalidateRenderCache: true)

        let drawRect = CGRect(x: 28, y: 28, width: 40, height: 40)
        let rep = try XCTUnwrap(canvasView.bitmapImageRepForCachingDisplay(in: drawRect))
        canvasView.cacheDisplay(in: drawRect, to: rep)

        // Sample pixel inside checkerboard: dark mode tile brightness should be dark (< 0.35)
        let color = try XCTUnwrap(rep.colorAt(x: 5, y: 5)?.usingColorSpace(.sRGB))
        XCTAssertLessThan(color.redComponent, 0.35, "Dark mode checkerboard should render dark tiles")
        XCTAssertLessThan(color.greenComponent, 0.35)
        XCTAssertLessThan(color.blueComponent, 0.35)
    }

    // MARK: - 11. Arrow Direction Swap + 15° Snap, Rect/Oval Shift Lock, Live Mosaic Sync & Inline Text Sync

    func testReverseSelectedArrowDirectionAndUndoRedo() {
        let session = makeSession(width: 240, height: 160, scale: 2.0)

        // Nothing selected -> returns false
        XCTAssertFalse(session.reverseSelectedArrowDirection())

        // Non-arrow selected -> returns false
        let rectAnn = Annotation(kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 30)))
        session.addAnnotation(rectAnn)
        session.selectedAnnotationID = rectAnn.id
        XCTAssertFalse(session.reverseSelectedArrowDirection())

        // Curved arrow selected -> swaps start & end while preserving control point, pushes undo, fires stateDidChange
        let origStart = CGPoint(x: 20, y: 30)
        let origEnd = CGPoint(x: 190, y: 110)
        let origCtrl = CGPoint(x: 105, y: 15)
        let arrow = Annotation(kind: .arrow(start: origStart, end: origEnd, controlPoint: origCtrl))
        session.addAnnotation(arrow)
        session.selectedAnnotationID = arrow.id

        var changeCount = 0
        var cancellables: Set<AnyCancellable> = []
        session.stateDidChange
            .sink { changeCount += 1 }
            .store(in: &cancellables)

        XCTAssertTrue(session.reverseSelectedArrowDirection())
        XCTAssertGreaterThanOrEqual(changeCount, 1)

        if case .arrow(let s, let e, let c) = session.document.annotations.last?.kind {
            assertPointEqual(s, origEnd, accuracy: 1e-4)
            assertPointEqual(e, origStart, accuracy: 1e-4)
            XCTAssertEqual(c, origCtrl)
        } else {
            XCTFail("Expected reversed arrow")
        }

        // Undo restores original tail -> tip direction
        session.undo()
        if case .arrow(let s, let e, let c) = session.document.annotations.last?.kind {
            assertPointEqual(s, origStart, accuracy: 1e-4)
            assertPointEqual(e, origEnd, accuracy: 1e-4)
            XCTAssertEqual(c, origCtrl)
        } else {
            XCTFail("Expected restored arrow after undo")
        }

        // Redo reverses again
        session.redo()
        if case .arrow(let s, let e, _) = session.document.annotations.last?.kind {
            assertPointEqual(s, origEnd, accuracy: 1e-4)
            assertPointEqual(e, origStart, accuracy: 1e-4)
        } else {
            XCTFail("Expected reversed arrow after redo")
        }

        // Locked arrow must not reverse
        let lockedArrow = Annotation(
            kind: .arrow(start: CGPoint(x: 10, y: 10), end: CGPoint(x: 90, y: 10), controlPoint: nil),
            isLocked: true
        )
        session.addAnnotation(lockedArrow)
        session.selectedAnnotationID = lockedArrow.id
        XCTAssertFalse(session.reverseSelectedArrowDirection())
    }

    func testArrowShift15DegreeSnapAndRectOvalShiftSquareLock() throws {
        let session = makeSession(width: 300, height: 200, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        session.currentStyle = AnnotationStyle(
            strokeColor: .annotationPurple,
            opacity: 0.45,
            customBorderWidth: 11.0
        )

        // Arrow dragged at ~18° with Shift held snaps to exact 15° (π/12) with tail at start & tip at snapped end
        let start = CGPoint(x: 100, y: 100)
        let rawAngle = 18.0 * .pi / 180.0
        let rawEnd = CGPoint(x: start.x + cos(rawAngle) * 100, y: start.y + sin(rawAngle) * 100)
        let draftArrow = try XCTUnwrap(
            canvasView.makeDraftAnnotation(tool: .arrow, start: start, current: rawEnd, points: [start, rawEnd], shiftHeld: true)
        )
        if case .arrow(let s, let e, _) = draftArrow.kind {
            assertPointEqual(s, start, accuracy: 1e-4)
            let snappedAngle = atan2(e.y - s.y, e.x - s.x)
            XCTAssertEqual(snappedAngle, .pi / 12.0, accuracy: 1e-4, "Shift-dragging arrow must snap to 15° increments")
            XCTAssertEqual(draftArrow.style.opacity, 0.45, accuracy: 1e-4)
            XCTAssertEqual(draftArrow.style.resolvedStrokeWidth, 11.0, accuracy: 1e-4)
        } else {
            XCTFail("Expected arrow draft")
        }

        // Rectangle & Oval with Shift held lock 1:1 perfect square / circle preserving customBorderWidth & opacity
        let dragCorner = CGPoint(x: 210, y: 160)
        let draftRect = try XCTUnwrap(
            canvasView.makeDraftAnnotation(tool: .rectangle, start: start, current: dragCorner, points: [start, dragCorner], shiftHeld: true)
        )
        if case .rectangle(let r) = draftRect.kind {
            XCTAssertEqual(r.width, r.height, accuracy: 1e-4)
            XCTAssertEqual(r.width, 110, accuracy: 1e-4)
            XCTAssertEqual(draftRect.style.resolvedStrokeWidth, 11.0, accuracy: 1e-4)
            XCTAssertEqual(draftRect.style.opacity, 0.45, accuracy: 1e-4)
        } else {
            XCTFail("Expected rectangle draft")
        }

        let draftOval = try XCTUnwrap(
            canvasView.makeDraftAnnotation(tool: .oval, start: start, current: dragCorner, points: [start, dragCorner], shiftHeld: true)
        )
        if case .oval(let r) = draftOval.kind {
            XCTAssertEqual(r.width, r.height, accuracy: 1e-4)
            XCTAssertEqual(draftOval.style.strokeColor, .annotationPurple)
        } else {
            XCTFail("Expected oval draft")
        }
    }

    func testMosaicGranularityLiveUpdatePreservesModeAndRefreshesCanvas() {
        let session = makeSession(width: 200, height: 140, scale: 1.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        // Even if created with default AnnotationStyle (whose concealMode defaults to .blur), selecting syncs .mosaic + .oval
        let mosaic = Annotation(
            kind: .conceal(rect: CGRect(x: 20, y: 20, width: 96, height: 64), mode: .mosaic, shape: .oval, textBoxes: nil),
            style: AnnotationStyle(mosaicGranularity: 8)
        )
        session.addAnnotation(mosaic)
        session.selectedAnnotationID = mosaic.id

        XCTAssertEqual(session.currentStyle.concealMode, .mosaic)
        XCTAssertEqual(session.currentStyle.concealShape, .oval)

        let callsBefore = mockProcessing.calls.mosaicCount
        session.currentStyle.mosaicGranularity = 30

        XCTAssertEqual(session.document.annotations.first?.style.mosaicGranularity, 30)
        if case .conceal(_, let mode, let shape, _) = session.document.annotations.first?.kind {
            XCTAssertEqual(mode, .mosaic)
            XCTAssertEqual(shape, .oval)
        } else {
            XCTFail("Expected mosaic conceal annotation")
        }
        // InteractiveCanvasView subscribed to stateDidChange must have immediately rebuilt render cache with new granularity
        XCTAssertGreaterThan(mockProcessing.calls.mosaicCount, callsBefore)
        XCTAssertEqual(mockProcessing.calls.lastMosaicGranularity, 30)
        _ = canvasView
    }

    func testLiveInlineTextEditorSyncsStyleAndOpacityOnStateDidChange() throws {
        let session = makeSession(width: 300, height: 180, scale: 1.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView
        session.zoomLevel = 1.0

        session.currentStyle = AnnotationStyle(
            strokeColor: .annotationBlue,
            opacity: 0.7,
            fillMode: .transparent,
            textAlignment: .left,
            customFontSize: 18.0
        )

        canvasView.beginInlineTextEditing(
            annotationID: nil,
            docOrigin: CGPoint(x: 24, y: 24),
            boxSize: nil,
            initialText: "Live Note"
        )

        let textView = try XCTUnwrap(canvasView.activeInlineTextView)
        XCTAssertEqual(textView.font?.pointSize ?? 0, 18.0, accuracy: 0.1)
        XCTAssertEqual(textView.alphaValue, 0.7, accuracy: 1e-3)
        XCTAssertEqual(textView.alignment, .left)

        // Mutate session.currentStyle while inline editor is open -> stateDidChange must sync immediately!
        session.currentStyle.customFontSize = 42.0
        session.currentStyle.strokeColor = .annotationRed
        session.currentStyle.opacity = 0.35
        session.currentStyle.textAlignment = .center
        session.currentStyle.fillMode = .opaque

        XCTAssertEqual(textView.font?.pointSize ?? 0, 42.0, accuracy: 0.1)
        XCTAssertEqual(textView.alphaValue, 0.35, accuracy: 1e-3)
        XCTAssertEqual(textView.alignment, .center)
        let bgSRGB = try XCTUnwrap(textView.backgroundColor.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(bgSRGB.redComponent, 0.85, "Opaque fill mode should tint inline NSTextView background with strokeColor")

        // Commit inline text -> persists new Text annotation with all updated style values
        canvasView.commitInlineTextEditing()
        XCTAssertNil(canvasView.activeInlineTextView)
        XCTAssertEqual(session.document.annotations.count, 1)

        let committed = try XCTUnwrap(session.document.annotations.first)
        if case .text(_, _, let content) = committed.kind {
            XCTAssertEqual(content, "Live Note")
        } else {
            XCTFail("Expected committed text annotation")
        }
        XCTAssertEqual(committed.style.resolvedFontSize, 42.0, accuracy: 0.1)
        XCTAssertEqual(committed.style.opacity, 0.35, accuracy: 1e-3)
        XCTAssertEqual(committed.style.strokeColor, .annotationRed)
        XCTAssertEqual(committed.style.textAlignment, .center)
        XCTAssertEqual(committed.style.fillMode, .opaque)

        // Re-opening existing text annotation syncs its style and commits live edits cleanly
        session.selectedAnnotationID = committed.id
        canvasView.beginInlineTextEditing(
            annotationID: committed.id,
            docOrigin: CGPoint(x: 24, y: 24),
            boxSize: CGSize(width: 160, height: 60),
            initialText: "Live Note"
        )
        let reopened = try XCTUnwrap(canvasView.activeInlineTextView)
        XCTAssertEqual(reopened.alphaValue, 0.35, accuracy: 1e-3)
        XCTAssertEqual(reopened.font?.pointSize ?? 0, 42.0, accuracy: 0.1)
        reopened.string = "Updated Note"
        session.currentStyle.customFontSize = 28.0
        session.currentStyle.opacity = 0.85
        XCTAssertEqual(reopened.font?.pointSize ?? 0, 28.0, accuracy: 0.1)
        XCTAssertEqual(reopened.alphaValue, 0.85, accuracy: 1e-3)

        canvasView.commitInlineTextEditing()
        if case .text(_, _, let updatedContent) = session.document.annotations.first?.kind {
            XCTAssertEqual(updatedContent, "Updated Note")
        } else {
            XCTFail("Expected updated text annotation")
        }
        XCTAssertEqual(session.document.annotations.first?.style.resolvedFontSize ?? 0, 28.0, accuracy: 0.1)
        XCTAssertEqual(session.document.annotations.first?.style.opacity ?? 0, 0.85, accuracy: 1e-3)
    }

    func testWrappedLargeFontTextVisualBoundingBoxMatchesRenderedBoundsAndHitTesting() throws {
        // Exact verifier scenario: 36pt wrapped text inside 410×110 box at 2x Retina wraps to 3 lines (~250+ px tall)
        let origin = CGPoint(x: 40, y: 40)
        let wrappedText = Annotation(
            kind: .text(origin: origin, boxSize: CGSize(width: 410, height: 110), content: "Q4 Revenue +42%"),
            style: AnnotationStyle(
                strokeColor: .annotationBlue,
                opacity: 1.0,
                hasShadow: false,
                fillMode: .opaque,
                customFontSize: 36.0
            )
        )

        let box = CanvasGeometry.visualBoundingBox(for: wrappedText, scaleFactor: 2.0)
        XCTAssertEqual(box.origin.x, origin.x, accuracy: 0.5)
        XCTAssertEqual(box.origin.y, origin.y, accuracy: 0.5)
        XCTAssertGreaterThan(box.height, 200.0, "Wrapped 36pt @2x text box must expand vertically to enclose all wrapped lines")

        // Bottom wrapped line must hit-test inside the annotation
        let bottomLinePt = CGPoint(x: box.midX, y: box.maxY - 16)
        XCTAssertTrue(CanvasGeometry.hitTestAnnotation(wrappedText, at: bottomLinePt, scaleFactor: 2.0))

        // Render and verify EVERY rendered non-white pixel lies strictly inside visualBoundingBox (zero slicing!)
        let renderer = CanvasRenderer(imageProcessing: mockProcessing, imageEncoding: CanvasTestImageEncoding())
        let base = makeTestImage(width: 540, height: 420, color: .white)
        let rendered = try renderer.renderAnnotations(on: base, annotations: [wrappedText], scaleFactor: 2.0)

        let ctx = CanvasGeometry.makeRGBAContext(width: rendered.width, height: rendered.height)!
        ctx.draw(rendered, in: CGRect(x: 0, y: 0, width: rendered.width, height: rendered.height))
        let ptr = ctx.data!.assumingMemoryBound(to: UInt8.self)
        var maxRenderedY = 0
        var maxRenderedX = 0
        for y in 0..<rendered.height {
            for x in 0..<rendered.width {
                let o = y * ctx.bytesPerRow + x * 4
                if ptr[o] < 250 || ptr[o + 1] < 250 || ptr[o + 2] < 250 {
                    maxRenderedX = max(maxRenderedX, x)
                    maxRenderedY = max(maxRenderedY, y)
                }
            }
        }
        XCTAssertGreaterThan(maxRenderedY, 220, "Wrapped text pill should render past y=220")
        XCTAssertLessThanOrEqual(CGFloat(maxRenderedX), box.maxX + 1.0, "Selection box width must enclose full rendered pill")
        XCTAssertLessThanOrEqual(CGFloat(maxRenderedY), box.maxY + 1.0, "Selection box height must enclose full rendered pill")
    }

    func testInlineTextReEditingHidesSelectionChromeAndRestoresOnCommit() throws {
        let session = makeSession(width: 240, height: 140, scale: 1.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView
        session.zoomLevel = 1.0

        let textAnn = Annotation(
            kind: .text(origin: CGPoint(x: 30, y: 30), boxSize: CGSize(width: 120, height: 44), content: "Hello"),
            style: AnnotationStyle(strokeColor: .annotationRed, opacity: 1.0, hasShadow: false, fillMode: .opaque, customFontSize: 20.0)
        )
        session.addAnnotation(textAnn)
        session.selectedAnnotationID = textAnn.id
        canvasView.refreshFromSession(invalidateRenderCache: true)

        // Start inline re-editing of the selected text annotation
        canvasView.beginInlineTextEditing(
            annotationID: textAnn.id,
            docOrigin: CGPoint(x: 30, y: 30),
            boxSize: CGSize(width: 120, height: 44),
            initialText: "Hello"
        )
        let textView = try XCTUnwrap(canvasView.activeInlineTextView)

        // Hide the NSTextView subview momentarily so cacheDisplay inspects ONLY what InteractiveCanvasView draws underneath:
        // neither the committed text NOR the blue selection box/handles should be painted for editingTextAnnotationID!
        textView.isHidden = true
        let docRect = CGRect(x: 20, y: 20, width: 150, height: 70)
        let viewRegion = canvasView.viewRect(fromDocumentRect: docRect).integral
        let rep = try XCTUnwrap(canvasView.bitmapImageRepForCachingDisplay(in: viewRegion))
        canvasView.cacheDisplay(in: viewRegion, to: rep)
        textView.isHidden = false

        // Corner handle point at doc (30, 30) and interior at doc (90, 50) must remain pure white base canvas
        let tlView = canvasView.viewPoint(fromDocumentPoint: CGPoint(x: 30, y: 30))
        let midView = canvasView.viewPoint(fromDocumentPoint: CGPoint(x: 90, y: 50))
        let tlColor = try XCTUnwrap(rep.colorAt(x: Int(tlView.x - viewRegion.minX), y: Int(tlView.y - viewRegion.minY))?.usingColorSpace(.sRGB))
        let midColor = try XCTUnwrap(rep.colorAt(x: Int(midView.x - viewRegion.minX), y: Int(midView.y - viewRegion.minY))?.usingColorSpace(.sRGB))
        XCTAssertGreaterThan(tlColor.redComponent, 0.96, "Selection handle must not draw over active inline text editor")
        XCTAssertGreaterThan(tlColor.greenComponent, 0.96)
        XCTAssertGreaterThan(tlColor.blueComponent, 0.96)
        XCTAssertGreaterThan(midColor.redComponent, 0.96, "Committed text must stay hidden while inline editor is open")
        XCTAssertGreaterThan(midColor.greenComponent, 0.96)

        // Committing unchanged text does not push a no-op undo snapshot AND restores rendered annotation cleanly
        canvasView.commitInlineTextEditing()
        XCTAssertNil(canvasView.activeInlineTextView)
        let repAfter = try XCTUnwrap(canvasView.bitmapImageRepForCachingDisplay(in: viewRegion))
        canvasView.cacheDisplay(in: viewRegion, to: repAfter)
        let midAfter = try XCTUnwrap(repAfter.colorAt(x: Int(midView.x - viewRegion.minX), y: Int(midView.y - viewRegion.minY))?.usingColorSpace(.sRGB))
        XCTAssertLessThan(midAfter.greenComponent, 0.6, "Committed red opaque text must reappear on canvas after closing inline editor")
    }

    func testSingleUndoRevertsStyleMutationSyncsCurrentStyleAndIgnoresNoOpUpdate() throws {
        let session = makeSession(width: 200, height: 140, scale: 1.0)
        let rectAnn = Annotation(
            kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 100, height: 60)),
            style: AnnotationStyle(strokeColor: .annotationRed, opacity: 1.0, customBorderWidth: 4.0)
        )
        session.addAnnotation(rectAnn)
        session.selectedAnnotationID = rectAnn.id

        // Single style mutation
        session.currentStyle.customBorderWidth = 14.0
        session.currentStyle.opacity = 0.45
        XCTAssertEqual(session.document.annotations.first?.style.customBorderWidth, 14.0)
        XCTAssertEqual(session.document.annotations.first?.style.opacity ?? 0, 0.45, accuracy: 1e-4)

        // Redundant identical updateAnnotation must NOT push a duplicate no-op undo snapshot
        let unchanged = try XCTUnwrap(session.document.annotations.first)
        session.updateAnnotation(unchanged)

        // Single undo reverts opacity from 0.45 -> 1.0 AND re-syncs session.currentStyle immediately!
        session.undo()
        XCTAssertEqual(session.document.annotations.first?.style.opacity ?? 0, 1.0, accuracy: 1e-4)
        XCTAssertEqual(session.currentStyle.opacity, 1.0, accuracy: 1e-4)
        XCTAssertEqual(session.document.annotations.first?.style.customBorderWidth, 14.0)

        // Second undo reverts customBorderWidth from 14.0 -> 4.0 AND re-syncs session.currentStyle!
        session.undo()
        XCTAssertEqual(session.document.annotations.first?.style.customBorderWidth, 4.0)
        XCTAssertEqual(session.currentStyle.customBorderWidth, 4.0)

        // Redo re-applies customBorderWidth = 14.0 AND re-syncs session.currentStyle!
        session.redo()
        XCTAssertEqual(session.document.annotations.first?.style.customBorderWidth, 14.0)
        XCTAssertEqual(session.currentStyle.customBorderWidth, 14.0)
    }

    func testInteractiveCanvasViewLocalizedToastsAcrossLanguages() throws {
        let previousLanguage = LocalizationManager.shared.preferredLanguage
        defer {
            LocalizationManager.shared.apply(language: previousLanguage)
        }

        let session = makeSession(width: 240, height: 160, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        let expectations: [(
            lang: AppLanguage,
            copiedAnn: String,
            cutAnn: String,
            mosaicBadge: String,
            unitsPT: String
        )] = [
            (.english, "Copied Annotation", "Cut Annotation", "Mosaic 16 px", "Units: PT"),
            (.simplifiedChinese, "已复制标注", "已剪切标注", "马赛克 16 px", "单位：PT"),
            (.traditionalChinese, "已複製標註", "已剪下標註", "馬賽克 16 px", "單位：PT")
        ]

        for exp in expectations {
            LocalizationManager.shared.apply(language: exp.lang)

            let rectAnn = Annotation(kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 80, height: 50)))
            session.addAnnotation(rectAnn)
            session.selectedAnnotationID = rectAnn.id

            canvasView.copy(nil)
            XCTAssertEqual(canvasView.transientToastText, exp.copiedAnn, "Copy toast mismatch for \(exp.lang)")

            canvasView.cut(nil)
            XCTAssertEqual(canvasView.transientToastText, exp.cutAnn, "Cut toast mismatch for \(exp.lang)")

            // Pressing '4' on a selected mosaic annotation updates granularity to 16 px & shows localized badge/toast
            let mosaicAnn = Annotation(
                kind: .conceal(rect: CGRect(x: 10, y: 10, width: 60, height: 40), mode: .mosaic, shape: .rectangle, textBoxes: nil),
                style: AnnotationStyle(concealMode: .mosaic, mosaicGranularity: 8)
            )
            session.addAnnotation(mosaicAnn)
            session.selectedAnnotationID = mosaicAnn.id

            let key4 = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "4",
                charactersIgnoringModifiers: "4",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_4)
            ))
            canvasView.keyDown(with: key4)
            XCTAssertEqual(canvasView.transientToastText, exp.mosaicBadge, "Mosaic toast mismatch for \(exp.lang)")

            // Pressing 'p' toggles PX -> PT and shows localized unit toast
            session.measurementUnit = .pixels
            let keyP = try XCTUnwrap(NSEvent.keyEvent(
                with: .keyDown,
                location: .zero,
                modifierFlags: [],
                timestamp: 0,
                windowNumber: 0,
                context: nil,
                characters: "p",
                charactersIgnoringModifiers: "p",
                isARepeat: false,
                keyCode: UInt16(kVK_ANSI_P)
            ))
            canvasView.keyDown(with: keyP)
            XCTAssertEqual(canvasView.transientToastText, exp.unitsPT, "Units toast mismatch for \(exp.lang)")
        }
    }

    // MARK: - 12. Zero-Rebuild Pinch Zoom Engine, Magnetic Detents, Smart Magnify & Zoom HUD

    func testZoomDidChangeDecoupledFromStateDidChangeAndSkipsRenderCacheRebuild() {
        let session = makeSession(width: 240, height: 160, scale: 1.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        // Add a mosaic annotation so any unexpected render cache rebuild bumps mockProcessing.calls.mosaicCount
        let mosaic = Annotation(
            kind: .conceal(rect: CGRect(x: 20, y: 20, width: 80, height: 60), mode: .mosaic, shape: .rectangle, textBoxes: nil),
            style: AnnotationStyle(mosaicGranularity: 12)
        )
        session.addAnnotation(mosaic)
        let mosaicCountBeforeZoom = mockProcessing.calls.mosaicCount

        var stateChanges = 0
        var receivedZooms: [CGFloat] = []
        var cancellables: Set<AnyCancellable> = []
        session.stateDidChange
            .sink { stateChanges += 1 }
            .store(in: &cancellables)
        session.zoomDidChange
            .sink { receivedZooms.append($0) }
            .store(in: &cancellables)

        canvasView.applyPinchMagnification(0.25, phase: .began, windowLocation: CGPoint(x: 120, y: 120))
        canvasView.applyPinchMagnification(0.20, phase: .changed, windowLocation: CGPoint(x: 120, y: 120))
        canvasView.applyPinchMagnification(-0.10, phase: .ended, windowLocation: CGPoint(x: 120, y: 120))

        XCTAssertEqual(stateChanges, 0, "Pinch zooming must not emit stateDidChange")
        XCTAssertEqual(receivedZooms.count, 3)
        XCTAssertEqual(
            mockProcessing.calls.mosaicCount,
            mosaicCountBeforeZoom,
            "Pinch zooming must reuse cached composite image without rebuilding render cache"
        )
        XCTAssertNotNil(canvasView.transientZoomBadgeText)
    }

    func testPinchZoomDetentsClampingCursorAnchorAndSmartMagnify() {
        let session = makeSession(width: 400, height: 300, scale: 1.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView
        scrollView.frame = NSRect(x: 0, y: 0, width: 600, height: 420)
        scrollView.layoutSubtreeIfNeeded()

        // 1. Magnetic detent around 100%: start at 0.85, pinch +16% -> raw 0.986 (within 3.5% of 1.0) snaps to 1.0
        session.zoomLevel = 0.85
        let anchorWindowPt = CGPoint(x: 300, y: 210)
        canvasView.applyPinchMagnification(0.16, phase: .began, windowLocation: anchorWindowPt)
        XCTAssertEqual(session.zoomLevel, 1.0, accuracy: 1e-4, "Pinch entering ±3.5% band around 100% must snap to 1.0")
        XCTAssertEqual(canvasView.transientZoomBadgeText, "100%")

        // Continuing past the detent band breaks free smoothly
        canvasView.applyPinchMagnification(0.25, phase: .changed, windowLocation: anchorWindowPt)
        XCTAssertGreaterThan(session.zoomLevel, 1.15)
        canvasView.applyPinchMagnification(0.0, phase: .ended, windowLocation: anchorWindowPt)

        // 2. Clamping at [0.1, 16.0]
        session.zoomLevel = 15.0
        canvasView.applyPinchMagnification(0.5, phase: .began, windowLocation: anchorWindowPt)
        XCTAssertEqual(session.zoomLevel, 16.0, accuracy: 1e-4)
        canvasView.applyPinchMagnification(0.0, phase: .ended, windowLocation: anchorWindowPt)

        session.zoomLevel = 0.12
        canvasView.applyPinchMagnification(-0.5, phase: .began, windowLocation: anchorWindowPt)
        XCTAssertEqual(session.zoomLevel, 0.1, accuracy: 1e-4)
        canvasView.applyPinchMagnification(0.0, phase: .ended, windowLocation: anchorWindowPt)

        // 3. Cursor-anchored zoom keeps document point under cursor at same viewport position
        session.zoomLevel = 2.0
        canvasView.updateDocumentFrameIfNeeded()
        scrollView.layoutSubtreeIfNeeded()
        let clipView = scrollView.contentView
        let viewPtBefore = canvasView.convert(anchorWindowPt, from: nil)
        let anchorDocBefore = canvasView.documentPoint(fromViewPoint: viewPtBefore)
        let viewportOffsetBefore = CGPoint(
            x: viewPtBefore.x - clipView.bounds.origin.x,
            y: viewPtBefore.y - clipView.bounds.origin.y
        )

        canvasView.zoomCentered(around: viewPtBefore, newZoom: 4.0, showZoomBadge: true)
        let viewPtAfter = canvasView.viewPoint(fromDocumentPoint: anchorDocBefore)
        let viewportOffsetAfter = CGPoint(
            x: viewPtAfter.x - clipView.bounds.origin.x,
            y: viewPtAfter.y - clipView.bounds.origin.y
        )
        XCTAssertEqual(viewportOffsetAfter.x, viewportOffsetBefore.x, accuracy: 1.5)
        XCTAssertEqual(viewportOffsetAfter.y, viewportOffsetBefore.y, accuracy: 1.5)
        XCTAssertEqual(canvasView.transientZoomBadgeText, "400%")

        // 4. Smart magnify (two-finger double-tap) toggles Fit <-> 100%/200%
        let fitZoom = canvasView.computeFitZoomLevel()
        session.zoomLevel = fitZoom
        canvasView.performSmartMagnify(atWindowLocation: anchorWindowPt)
        let expectedExpanded: CGFloat = (fitZoom < 0.95) ? 1.0 : 2.0
        XCTAssertEqual(session.zoomLevel, expectedExpanded, accuracy: 1e-3)

        canvasView.performSmartMagnify(atWindowLocation: anchorWindowPt)
        XCTAssertEqual(session.zoomLevel, fitZoom, accuracy: 1e-3)
        XCTAssertTrue(canvasView.transientZoomBadgeText?.contains("%") == true)
    }

    func testInitialFitShrinksOversizedWindowCaptureWithoutOverflow() {
        let session = makeSession(width: 3000, height: 2000, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        let viewportRect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: viewportRect,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        scrollView.frame = viewportRect
        window.contentView = scrollView

        XCTAssertEqual(session.zoomLevel, 1.0, accuracy: 1e-4)

        scrollView.scheduleInitialFitIfOversized()
        scrollView.layoutSubtreeIfNeeded()

        let expectedFitZoom = canvasView.computeFitZoomLevel(allowUpscaling: false)
        XCTAssertLessThan(session.zoomLevel, 1.0)
        XCTAssertEqual(session.zoomLevel, expectedFitZoom, accuracy: 1e-3)
        XCTAssertLessThanOrEqual(canvasView.frame.width, scrollView.contentView.bounds.width + 0.01)
        XCTAssertLessThanOrEqual(canvasView.frame.height, scrollView.contentView.bounds.height + 0.01)
        XCTAssertNil(canvasView.transientZoomBadgeText)
    }

    func testInitialFitKeepsSmallCaptureAtActualSize() {
        let session = makeSession(width: 400, height: 300, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView

        let viewportRect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: viewportRect,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        scrollView.frame = viewportRect
        window.contentView = scrollView

        scrollView.scheduleInitialFitIfOversized()
        scrollView.layoutSubtreeIfNeeded()

        XCTAssertEqual(session.zoomLevel, 1.0, accuracy: 1e-4)
    }

    func testManualZoomCancelsPendingInitialFit() {
        let session = makeSession(width: 3000, height: 2000, scale: 2.0)
        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView

        session.zoomLevel = 1.5

        scrollView.scheduleInitialFitIfOversized()
        let viewportRect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: viewportRect,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        scrollView.frame = viewportRect
        window.contentView = scrollView
        scrollView.layoutSubtreeIfNeeded()

        XCTAssertEqual(session.zoomLevel, 1.5, accuracy: 1e-4)
    }

    func testInitialFitHandlesDefaultBackdropOverflow() {
        let session = makeSession(width: 1440, height: 1040, scale: 2.0)
        session.updateBackdrop(BackdropConfig(isEnabled: true, padding: 20, shadow: 20, inset: 20))

        let scrollView = canvasServices.sessionProvider.makeCanvasView(for: session) as! CanvasContainerScrollView
        let canvasView = scrollView.canvasView

        let viewportRect = NSRect(x: 0, y: 0, width: 800, height: 600)
        let window = NSWindow(
            contentRect: viewportRect,
            styleMask: [.titled, .resizable],
            backing: .buffered,
            defer: false
        )
        scrollView.frame = viewportRect
        window.contentView = scrollView

        scrollView.scheduleInitialFitIfOversized()
        scrollView.layoutSubtreeIfNeeded()

        XCTAssertLessThan(session.zoomLevel, 1.0)
        XCTAssertLessThanOrEqual(canvasView.frame.width, scrollView.contentView.bounds.width + 0.01)
        XCTAssertLessThanOrEqual(canvasView.frame.height, scrollView.contentView.bounds.height + 0.01)
    }

    // MARK: - Helpers

    private func assertAnnotationsApproximatelyEqual(_ lhs: [Annotation], _ rhs: [Annotation], accuracy: CGFloat = 1e-3) {
        XCTAssertEqual(lhs.count, rhs.count)
        for (a, b) in zip(lhs, rhs) {
            XCTAssertEqual(a.id, b.id)
            switch (a.kind, b.kind) {
            case (.line(let s1, let e1), .line(let s2, let e2)):
                assertPointEqual(s1, s2, accuracy: accuracy)
                assertPointEqual(e1, e2, accuracy: accuracy)
            case (.arrow(let s1, let e1, let c1), .arrow(let s2, let e2, let c2)):
                assertPointEqual(s1, s2, accuracy: accuracy)
                assertPointEqual(e1, e2, accuracy: accuracy)
                if let c1, let c2 { assertPointEqual(c1, c2, accuracy: accuracy) } else { XCTAssertEqual(c1 == nil, c2 == nil) }
            case (.rectangle(let r1), .rectangle(let r2)),
                 (.oval(let r1), .oval(let r2)),
                 (.spotlight(let r1, _), .spotlight(let r2, _)),
                 (.imageOverlay(let r1, _, _, _), .imageOverlay(let r2, _, _, _)):
                assertRectEqual(r1, r2, accuracy: accuracy)
            case (.text(let o1, let sz1, let t1), .text(let o2, let sz2, let t2)):
                assertPointEqual(o1, o2, accuracy: accuracy)
                XCTAssertEqual(sz1, sz2)
                XCTAssertEqual(t1, t2)
            case (.freehand(let p1), .freehand(let p2)),
                 (.highlighter(let p1), .highlighter(let p2)):
                XCTAssertEqual(p1.count, p2.count)
                for (pt1, pt2) in zip(p1, p2) { assertPointEqual(pt1, pt2, accuracy: accuracy) }
            case (.conceal(let r1, let m1, let sh1, let b1), .conceal(let r2, let m2, let sh2, let b2)):
                assertRectEqual(r1, r2, accuracy: accuracy)
                XCTAssertEqual(m1, m2)
                XCTAssertEqual(sh1, sh2)
                XCTAssertEqual(b1?.count, b2?.count)
                if let b1, let b2 {
                    for (x1, x2) in zip(b1, b2) { assertRectEqual(x1, x2, accuracy: accuracy) }
                }
            case (.counter(let p1, let l1, let a1, let v1), .counter(let p2, let l2, let a2, let v2)):
                assertPointEqual(p1, p2, accuracy: accuracy)
                XCTAssertEqual(l1, l2)
                XCTAssertEqual(v1, v2)
                if let a1, let a2 { XCTAssertEqual(a1, a2, accuracy: accuracy) }
            case (.magnifier(let sc1, let sr1, let cc1, let cr1), .magnifier(let sc2, let sr2, let cc2, let cr2)):
                assertPointEqual(sc1, sc2, accuracy: accuracy)
                assertPointEqual(cc1, cc2, accuracy: accuracy)
                XCTAssertEqual(sr1, sr2, accuracy: accuracy)
                XCTAssertEqual(cr1, cr2, accuracy: accuracy)
            case (.ruler(let s1, let e1, let u1), .ruler(let s2, let e2, let u2)):
                assertPointEqual(s1, s2, accuracy: accuracy)
                assertPointEqual(e1, e2, accuracy: accuracy)
                XCTAssertEqual(u1, u2)
            default:
                XCTFail("Mismatched annotation kinds after 4x rotation: \(a.kind) vs \(b.kind)")
            }
        }
    }

    private func assertPointEqual(_ a: CGPoint, _ b: CGPoint, accuracy: CGFloat) {
        XCTAssertEqual(a.x, b.x, accuracy: accuracy)
        XCTAssertEqual(a.y, b.y, accuracy: accuracy)
    }

    private func assertRectEqual(_ a: CGRect, _ b: CGRect, accuracy: CGFloat) {
        XCTAssertEqual(a.origin.x, b.origin.x, accuracy: accuracy)
        XCTAssertEqual(a.origin.y, b.origin.y, accuracy: accuracy)
        XCTAssertEqual(a.width, b.width, accuracy: accuracy)
        XCTAssertEqual(a.height, b.height, accuracy: accuracy)
    }

    func testExpandCanvasAndUndoPreservesManualInsets() {
        let session = makeSession(width: 200, height: 120, scale: 2.0)
        XCTAssertEqual(session.document.extendedCanvas, .zero)
        session.expandCanvas(top: 20, left: 30, bottom: 40, right: 50)
        XCTAssertEqual(session.document.extendedCanvas.top, 20, accuracy: 0.5)
        XCTAssertEqual(session.document.extendedCanvas.left, 30, accuracy: 0.5)
        XCTAssertEqual(session.document.extendedCanvas.bottom, 40, accuracy: 0.5)
        XCTAssertEqual(session.document.extendedCanvas.right, 50, accuracy: 0.5)
        XCTAssertTrue(session.canUndo)
        session.undo()
        XCTAssertEqual(session.document.extendedCanvas, .zero)
    }

    func testCounterAlphabeticSequenceAndStartValue() {
        let session = makeSession()
        XCTAssertEqual(session.nextCounterLabel, "1")
        session.setNextCounterValue(5)
        XCTAssertEqual(session.nextCounterLabel, "5")
        session.counterUseAlphabeticSequence = true
        XCTAssertEqual(session.nextCounterLabel, "E")
        session.setNextCounterValue(27)
        XCTAssertEqual(session.nextCounterLabel, "AA")
    }

    func testTrimUniformBordersAppliesNonDestructiveCrop() {
        let ctx = CanvasGeometry.makeRGBAContext(width: 200, height: 120)!
        ctx.setFillColor(BSColor.white.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: 200, height: 120))
        ctx.setFillColor(BSColor.black.cgColor)
        ctx.fill(CGRect(x: 40, y: 30, width: 100, height: 60))
        let borderedImage = ctx.makeImage()!
        let doc = ScreenshotDocument(baseImage: borderedImage, scaleFactor: 1.0)
        let session = canvasServices.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: tools
        ) as! CanvasSession
        let trimmed = session.trimUniformBorders()
        XCTAssertTrue(trimmed)
        XCTAssertNotNil(session.document.cropRect)
        XCTAssertLessThan(session.document.cropRect?.width ?? 200, 180)
        session.undo()
        XCTAssertNil(session.document.cropRect)
    }

    func testCommitInteractiveMutationSkipsNoOpSnapshot() {
        let session = makeSession()
        let rect = Annotation(
            kind: .rectangle(rect: CGRect(x: 10, y: 10, width: 40, height: 30)),
            style: AnnotationStyle()
        )
        session.addAnnotation(rect)
        session.beginInteractiveMutation()
        session.commitInteractiveMutation()
        session.undo()
        XCTAssertTrue(session.document.annotations.isEmpty)
    }

    func testNudgeCoalescesRapidUndoSteps() {
        let session = makeSession()
        let rect = Annotation(
            kind: .rectangle(rect: CGRect(x: 20, y: 20, width: 40, height: 30)),
            style: AnnotationStyle()
        )
        session.addAnnotation(rect)
        session.selectedAnnotationID = rect.id
        session.nudgeSelectionOrAnnotation(dx: 2, dy: 0)
        session.nudgeSelectionOrAnnotation(dx: 2, dy: 0)
        session.nudgeSelectionOrAnnotation(dx: 2, dy: 0)
        session.undo()
        if case .rectangle(let r) = session.document.annotations.first?.kind {
            XCTAssertEqual(r.origin.x, 20, accuracy: 0.5)
        } else {
            XCTFail("Expected rectangle annotation")
        }
    }

    func testMinimapPreservesAspectRatioAndStaysPinnedToTopRightOfViewport() throws {
        let tallLayout = CanvasMinimapOverlayView.computeLayout(imagePixelSize: CGSize(width: 600, height: 2400))
        XCTAssertEqual(tallLayout.imageRect.width / tallLayout.imageRect.height, 600.0 / 2400.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(tallLayout.cardSize.width, BSTheme.minimapMaxWidth)
        XCTAssertLessThanOrEqual(tallLayout.cardSize.height, BSTheme.minimapMaxHeight)

        let wideLayout = CanvasMinimapOverlayView.computeLayout(imagePixelSize: CGSize(width: 3200, height: 2000))
        XCTAssertEqual(wideLayout.imageRect.width / wideLayout.imageRect.height, 3200.0 / 2000.0, accuracy: 0.001)
        XCTAssertLessThanOrEqual(wideLayout.cardSize.width, BSTheme.minimapMaxWidth)
        XCTAssertLessThanOrEqual(wideLayout.cardSize.height, BSTheme.minimapMaxHeight)

        let session = makeSession(width: 600, height: 2400, scale: 2.0)
        let scrollView = try XCTUnwrap(canvasServices.sessionProvider.makeCanvasView(for: session) as? CanvasContainerScrollView)
        scrollView.frame = CGRect(x: 0, y: 0, width: 1000, height: 600)
        scrollView.layoutSubtreeIfNeeded()

        let minimap = scrollView.minimapOverlayView
        XCTAssertTrue(minimap.superview === scrollView, "Minimap must be pinned directly inside the scroll viewport, not the document canvas")
        XCTAssertFalse(minimap.isHidden)

        let inset = CanvasMinimapOverlayView.viewportInset
        XCTAssertEqual(minimap.frame.maxX, scrollView.bounds.width - inset, accuracy: 1.0)
        XCTAssertEqual(minimap.frame.minY, inset, accuracy: 1.0)
        XCTAssertEqual(minimap.renderedImageRect.width / minimap.renderedImageRect.height, 600.0 / 2400.0, accuracy: 0.001)

        let frameBeforeScroll = minimap.frame
        scrollView.contentView.setBoundsOrigin(CGPoint(x: 0, y: 400))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.layoutSubtreeIfNeeded()
        XCTAssertEqual(minimap.frame, frameBeforeScroll, "Minimap must stay fixed at top-right of viewport after scrolling")
    }
}

private struct StubOCRServiceForCanvasTests: OCRServicing {
    func recognizeText(in image: CGImage, regionOfInterest: CGRect?, primaryLanguage: String, removeLineBreaks: Bool, detectQRCodes: Bool) async throws -> OCRResult {
        OCRResult(fullText: "", blocks: [], qrCodes: [], languages: [primaryLanguage])
    }
    func detectQRCodes(in image: CGImage, regionOfInterest: CGRect?) async throws -> [QRCodePayload] { [] }
    func supportedLanguages() -> [String] { ["en-US"] }
}

private final class CountingOCRServiceForCanvasTests: OCRServicing, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: 0)
    var callCount: Int { lock.withLock { $0 } }

    func recognizeText(in image: CGImage, regionOfInterest: CGRect?, primaryLanguage: String, removeLineBreaks: Bool, detectQRCodes: Bool) async throws -> OCRResult {
        lock.withLock { $0 += 1 }
        let roi = regionOfInterest ?? CGRect(x: 0, y: 0, width: 20, height: 10)
        let block = OCRTextBlock(
            text: "Detected",
            normalizedBoundingBox: CGRect(x: 0.1, y: 0.1, width: 0.2, height: 0.1),
            imageBoundingBox: CGRect(x: roi.minX + 2, y: roi.minY + 2, width: 16, height: 8),
            confidence: 0.98
        )
        return OCRResult(fullText: "Detected", blocks: [block], qrCodes: [], languages: [primaryLanguage])
    }
    func detectQRCodes(in image: CGImage, regionOfInterest: CGRect?) async throws -> [QRCodePayload] { [] }
    func supportedLanguages() -> [String] { ["en-US"] }
}
