import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class AnnotationAndCoordinatorTests: XCTestCase {
    private func makeTestImage(width: Int = 120, height: Int = 80) -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        ctx.setFillColor(BSColor.annotationBlue.cgColor)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return ctx.makeImage()!
    }

    func testAllElevenSingleKeyToolShortcuts() {
        let expected: [(Character, ToolType)] = [
            ("a", .arrow),
            ("l", .line),
            ("r", .rectangle),
            ("o", .oval),
            ("t", .text),
            ("d", .freehand),
            ("h", .highlighter),
            ("b", .conceal),
            ("s", .spotlight),
            ("c", .counter),
            ("m", .magnifier)
        ]
        for (key, tool) in expected {
            XCTAssertEqual(ToolType.fromShortcutKey(key), tool)
            XCTAssertEqual(tool.shortcutKey, key)
        }
    }

    func testAnnotationBoundingBoxesAndCodableRoundTrip() throws {
        let arrow = Annotation(
            kind: .arrow(
                start: CGPoint(x: 10, y: 20),
                end: CGPoint(x: 110, y: 120),
                controlPoint: CGPoint(x: 60, y: 10)
            ),
            style: AnnotationStyle(strokeColor: .annotationRed, sizeLevel: 3.0, arrowType: .double, isHandDrawn: true)
        )
        XCTAssertGreaterThan(arrow.boundingBox.width, 100)
        XCTAssertGreaterThan(arrow.boundingBox.height, 110)

        let encoded = try JSONEncoder().encode(arrow)
        let decoded = try JSONDecoder().decode(Annotation.self, from: encoded)
        XCTAssertEqual(decoded, arrow)
    }

    func testAnnotationStyleCustomPropertiesClampingAndBackwardCompatibleDecode() throws {
        // ConcealMode includes .mosaic alongside the 4 existing modes.
        XCTAssertEqual(ConcealMode.allCases.count, 5)
        XCTAssertTrue(ConcealMode.allCases.contains(.mosaic))
        let mosaicModeData = try JSONEncoder().encode(ConcealMode.mosaic)
        XCTAssertEqual(try JSONDecoder().decode(ConcealMode.self, from: mosaicModeData), .mosaic)

        // Default values and fallback resolution.
        var style = AnnotationStyle()
        XCTAssertNil(style.customBorderWidth)
        XCTAssertNil(style.customFontSize)
        XCTAssertEqual(style.mosaicGranularity, 14)
        XCTAssertEqual(style.opacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(style.resolvedStrokeWidth, 6.0, accuracy: 0.0001)
        XCTAssertEqual(style.resolvedFontSize, 22.0, accuracy: 0.0001)

        // Custom init clamping.
        let clampedLow = AnnotationStyle(
            opacity: -0.5,
            customBorderWidth: 0.2,
            customFontSize: 4.0,
            mosaicGranularity: 1
        )
        XCTAssertEqual(clampedLow.opacity, 0.0, accuracy: 0.0001)
        XCTAssertEqual(clampedLow.customBorderWidth, 1.0)
        XCTAssertEqual(clampedLow.resolvedStrokeWidth, 1.0, accuracy: 0.0001)
        XCTAssertEqual(clampedLow.customFontSize, 10.0)
        XCTAssertEqual(clampedLow.resolvedFontSize, 10.0, accuracy: 0.0001)
        XCTAssertEqual(clampedLow.mosaicGranularity, 4)

        let clampedHigh = AnnotationStyle(
            opacity: 1.7,
            customBorderWidth: 99.0,
            customFontSize: 200.0,
            mosaicGranularity: 120
        )
        XCTAssertEqual(clampedHigh.opacity, 1.0, accuracy: 0.0001)
        XCTAssertEqual(clampedHigh.customBorderWidth, 32.0)
        XCTAssertEqual(clampedHigh.resolvedStrokeWidth, 32.0, accuracy: 0.0001)
        XCTAssertEqual(clampedHigh.customFontSize, 96.0)
        XCTAssertEqual(clampedHigh.resolvedFontSize, 96.0, accuracy: 0.0001)
        XCTAssertEqual(clampedHigh.mosaicGranularity, 48)

        // Direct property mutation clamping and reset-to-nil fallback.
        style.customBorderWidth = 14.0
        XCTAssertEqual(style.resolvedStrokeWidth, 14.0, accuracy: 0.0001)
        style.customBorderWidth = 60.0
        XCTAssertEqual(style.customBorderWidth, 32.0)
        style.customBorderWidth = 0.0
        XCTAssertEqual(style.customBorderWidth, 1.0)
        style.customBorderWidth = nil
        XCTAssertEqual(style.resolvedStrokeWidth, 6.0, accuracy: 0.0001)

        style.customFontSize = 36.0
        XCTAssertEqual(style.resolvedFontSize, 36.0, accuracy: 0.0001)
        style.customFontSize = 150.0
        XCTAssertEqual(style.customFontSize, 96.0)
        style.customFontSize = 2.0
        XCTAssertEqual(style.customFontSize, 10.0)
        style.customFontSize = nil
        XCTAssertEqual(style.resolvedFontSize, 22.0, accuracy: 0.0001)

        style.mosaicGranularity = 28
        XCTAssertEqual(style.mosaicGranularity, 28)
        style.mosaicGranularity = 0
        XCTAssertEqual(style.mosaicGranularity, 4)
        style.mosaicGranularity = 80
        XCTAssertEqual(style.mosaicGranularity, 48)

        style.opacity = 0.45
        XCTAssertEqual(style.opacity, 0.45, accuracy: 0.0001)
        style.opacity = -0.2
        XCTAssertEqual(style.opacity, 0.0, accuracy: 0.0001)
        style.opacity = 2.0
        XCTAssertEqual(style.opacity, 1.0, accuracy: 0.0001)

        // Codable round-trip with all new fields populated.
        let custom = AnnotationStyle(
            strokeColor: .annotationBlue,
            sizeLevel: 3.0,
            opacity: 0.65,
            concealMode: .mosaic,
            customBorderWidth: 11.0,
            customFontSize: 42.0,
            mosaicGranularity: 24
        )
        let encodedCustom = try JSONEncoder().encode(custom)
        let decodedCustom = try JSONDecoder().decode(AnnotationStyle.self, from: encodedCustom)
        XCTAssertEqual(decodedCustom, custom)
        XCTAssertEqual(decodedCustom.resolvedStrokeWidth, 11.0, accuracy: 0.0001)
        XCTAssertEqual(decodedCustom.resolvedFontSize, 42.0, accuracy: 0.0001)

        // Backward-compatible Codable decode: JSON missing customBorderWidth, customFontSize, mosaicGranularity.
        let legacyJSON = """
        {
            "strokeColor": {"red": 0.0, "green": 0.5, "blue": 1.0, "alpha": 1.0},
            "sizeLevel": 3.0,
            "opacity": 0.75,
            "cornerRadius": 6.0,
            "hasShadow": false,
            "fillMode": "translucent",
            "lineStyle": "dashed",
            "arrowType": "line",
            "arrowAlternateStyle": true,
            "isHandDrawn": false,
            "handDrawnSeed": 9,
            "shapeCorrection": "none",
            "concealMode": "blur",
            "concealShape": "oval",
            "concealIntensity": 7,
            "spotlightShape": "rectangle",
            "spotlightDimness": 4,
            "fontName": "SF Pro Text",
            "textAlignment": "center",
            "rulerUnit": "pixels",
            "magnifierZoomFactor": 2.5
        }
        """
        let decodedLegacy = try JSONDecoder().decode(AnnotationStyle.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decodedLegacy.customBorderWidth)
        XCTAssertNil(decodedLegacy.customFontSize)
        XCTAssertEqual(decodedLegacy.mosaicGranularity, 14)
        XCTAssertEqual(decodedLegacy.sizeLevel, 3.0, accuracy: 0.0001)
        XCTAssertEqual(decodedLegacy.opacity, 0.75, accuracy: 0.0001)
        XCTAssertEqual(decodedLegacy.resolvedStrokeWidth, 8.0, accuracy: 0.0001)
        XCTAssertEqual(decodedLegacy.resolvedFontSize, 26.0, accuracy: 0.0001)
        XCTAssertEqual(decodedLegacy.concealMode, .blur)
        XCTAssertEqual(decodedLegacy.concealShape, .oval)
        XCTAssertEqual(decodedLegacy.textAlignment, .center)
    }

    func testCanvasSessionUndoRedoCropRotationAndRulerToDoubleArrow() {
        let suite = "com.jiest.tests.session.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let prefsStore = PreferencesStore(userDefaults: defaults)
        let tools = ToolsModule.makeServices(preferencesStore: prefsStore)
        let canvas = CanvasModule.makeServices(preferencesStore: prefsStore, tools: tools)

        let doc = ScreenshotDocument(baseImage: makeTestImage(width: 120, height: 80), scaleFactor: 2.0)
        let session = canvas.sessionProvider.makeSession(
            for: doc,
            defaultStyle: AnnotationStyle(),
            measurementUnit: .pixels,
            snapToObjects: true,
            tools: tools
        )

        // Counter auto-increment + Undo/Redo
        let counter = Annotation(kind: .counter(position: CGPoint(x: 30, y: 30), label: "1", pointerAngleRadians: 0, pointerVisible: true))
        session.addAnnotation(counter)
        XCTAssertEqual(session.document.nextCounterValue, 2)
        session.undo()
        XCTAssertEqual(session.document.annotations.count, 0)
        XCTAssertEqual(session.document.nextCounterValue, 1)
        session.redo()
        XCTAssertEqual(session.document.annotations.count, 1)

        // Non-destructive crop & Reset Crop
        session.applyCrop(CGRect(x: 10, y: 10, width: 50, height: 40))
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 50, height: 40))
        session.resetCrop()
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 120, height: 80))

        // Rotation CW swaps pixel dimensions
        session.rotateClockwise()
        XCTAssertEqual(session.document.rotation, .deg90)
        XCTAssertEqual(session.document.pixelSize, CGSize(width: 80, height: 120))
        session.rotateCounterclockwise()
        XCTAssertEqual(session.document.rotation, .deg0)

        // Ruler -> Double-sided arrow (Cmd+Enter)
        let ruler = Annotation(kind: .ruler(start: CGPoint(x: 5, y: 10), end: CGPoint(x: 55, y: 10), unit: .pixels))
        session.addAnnotation(ruler)
        session.selectedAnnotationID = ruler.id
        session.convertSelectedRulerToDoubleArrow()
        let converted = session.document.annotations.first { $0.id == ruler.id }
        if case .arrow(let s, let e, nil) = converted?.kind {
            XCTAssertEqual(s, CGPoint(x: 5, y: 10))
            XCTAssertEqual(e, CGPoint(x: 55, y: 10))
            XCTAssertEqual(converted?.style.arrowType, .double)
        } else {
            XCTFail("Expected ruler annotation to convert to double-sided arrow.")
        }
    }

    func testURLSchemeParsingDeeplinkSecurityGateAndSessionHistory() async throws {
        let suite = "com.jiest.tests.coord.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = PreferencesStore(userDefaults: defaults)
        let coordinator = AppBootstrap.makeCoordinator(preferencesStore: store)
        coordinator.start(isUnitTestHost: true)

        let router = coordinator.systemServices.urlRouter
        XCTAssertEqual(router.parse(url: try XCTUnwrap(URL(string: "jiest://show"))), .show)
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://grab/fullscreen?then=save,pin"))),
            .grabFullscreen(then: [.save, .pin])
        )
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://grab/scrolling/reverse"))),
            .grabScrollingUp(then: nil)
        )
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://grab/delayed=10?then=copy"))),
            .grabDelayed(seconds: 10, then: [.copy])
        )
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://grab/append"))),
            .grabAppend(then: nil)
        )
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/enable"))),
            .setManualScrolling(enabled: true)
        )
        XCTAssertEqual(
            router.parse(url: try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/disable"))),
            .setManualScrolling(enabled: false)
        )
        XCTAssertEqual(router.parse(url: try XCTUnwrap(URL(string: "jiest://ocr"))), .ocr)
        XCTAssertEqual(router.parse(url: try XCTUnwrap(URL(string: "jiest://load/clipboard"))), .loadClipboard)
        XCTAssertEqual(router.parse(url: try XCTUnwrap(URL(string: "jiest://uploads"))), .uploads)

        // Security gate: disabled by default
        let enableURL = try XCTUnwrap(URL(string: "jiest://settings/scrolling/manual/enable"))
        let blocked = await router.handle(url: enableURL, coordinator: coordinator)
        XCTAssertFalse(blocked)
        XCTAssertFalse(store.preferences.manualScrollingMode)

        // Enable deeplinks -> command executes
        store.update { $0.enableDeeplinks = true }
        let allowed = await router.handle(url: enableURL, coordinator: coordinator)
        XCTAssertTrue(allowed)
        XCTAssertTrue(store.preferences.manualScrollingMode)

        // Editable Session History (Restore Previous / Go to Next)
        let r1 = CaptureResult(image: makeTestImage(width: 40, height: 40), scaleFactor: 2.0)
        let r2 = CaptureResult(image: makeTestImage(width: 60, height: 60), scaleFactor: 2.0)
        coordinator.handleCaptureCompletion(r1)
        coordinator.handleCaptureCompletion(r2)
        XCTAssertEqual(coordinator.uiServices.editorWindows.activeSessionID, r2.id)

        coordinator.restorePreviousPic()
        XCTAssertEqual(coordinator.uiServices.editorWindows.activeSessionID, r1.id)

        coordinator.goToNextPic()
        XCTAssertEqual(coordinator.uiServices.editorWindows.activeSessionID, r2.id)
    }
}
