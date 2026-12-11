import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class PixelEdgeDetectorAndUtilityTests: XCTestCase {
    func testEdgeDetectorMeasuresExactHorizontalAndVerticalCardDimensions() throws {
        // Dark canvas with a bright white 150x80 card at (100, 60)
        let img = CaptureTestFixtures.makeUIElementImage(
            width: 400,
            height: 240,
            background: BSColor(r8: 30, g8: 34, b8: 42),
            boxes: [
                (CGRect(x: 100, y: 60, width: 150, height: 80), .white)
            ]
        )

        let bounds = try XCTUnwrap(PixelEdgeDetector.detectBounds(in: img, at: CGPoint(x: 145, y: 95)))
        XCTAssertEqual(bounds.leftX, 100)
        XCTAssertEqual(bounds.rightX, 250)
        XCTAssertEqual(bounds.horizontalSpanPixels, 150)
        XCTAssertEqual(bounds.topY, 60)
        XCTAssertEqual(bounds.bottomY, 140)
        XCTAssertEqual(bounds.verticalSpanPixels, 80)
        XCTAssertEqual(bounds.boundingRect, CGRect(x: 100, y: 60, width: 150, height: 80))
    }

    func testEdgeDetectorMeasuresGapBetweenSiblingButtonsAndSubtleHairlineDivider() throws {
        // White background with two buttons separated by a 44px horizontal gap + subtle #D8D8D8 horizontal divider
        let img = CaptureTestFixtures.makeUIElementImage(
            width: 360,
            height: 200,
            background: .white,
            boxes: [
                (CGRect(x: 40, y: 50, width: 80, height: 40), .annotationBlue),   // ends at x = 120
                (CGRect(x: 164, y: 50, width: 80, height: 40), .annotationBlue),  // starts at x = 164 (gap = 44)
                (CGRect(x: 0, y: 130, width: 360, height: 1), BSColor(r8: 216, g8: 216, b8: 216)) // subtle 1px hairline at y = 130
            ]
        )

        // Cursor hovering in the white margin gap between the two buttons (x = 140, y = 70)
        let gapBounds = try XCTUnwrap(PixelEdgeDetector.detectBounds(in: img, at: CGPoint(x: 140, y: 70)))
        XCTAssertEqual(gapBounds.leftX, 120)
        XCTAssertEqual(gapBounds.rightX, 164)
        XCTAssertEqual(gapBounds.horizontalSpanPixels, 44)
        // Downward ray must stop cleanly at the subtle 1px divider y = 130
        XCTAssertEqual(gapBounds.topY, 0)
        XCTAssertEqual(gapBounds.bottomY, 130)
        XCTAssertEqual(gapBounds.verticalSpanPixels, 130)
    }

    func testDetectedBoundsToPixelMeasurementRespectsPXAndPTUnits() throws {
        let bounds = DetectedEdgeBounds(
            leftX: 100,
            rightX: 250,
            topY: 40,
            bottomY: 120,
            originX: 160,
            originY: 80
        )

        let pxBoth = bounds.toPixelMeasurement(axis: .both, unit: .pixels, scaleFactor: 2.0)
        XCTAssertEqual(pxBoth.deltaXPixels, 150)
        XCTAssertEqual(pxBoth.deltaYPixels, 80)
        XCTAssertEqual(pxBoth.formattedPrimarySpan, "150 × 80 px")

        let ptBoth = bounds.toPixelMeasurement(axis: .both, unit: .points, scaleFactor: 2.0)
        XCTAssertEqual(ptBoth.deltaXPoints, 75)
        XCTAssertEqual(ptBoth.deltaYPoints, 40)
        XCTAssertEqual(ptBoth.formattedPrimarySpan, "75 × 40 pt")

        let ptHoriz = bounds.toPixelMeasurement(axis: .horizontal, unit: .points, scaleFactor: 2.0)
        XCTAssertEqual(ptHoriz.formattedPrimarySpan, "75 pt")

        let pxVert = bounds.toPixelMeasurement(axis: .vertical, unit: .pixels, scaleFactor: 2.0)
        XCTAssertEqual(pxVert.formattedPrimarySpan, "80 px")
    }

    func testScreenUtilitySampleColorReadsExactSRGBPixelsAcrossDisplays() async throws {
        let backend = MockScreenCaptureBackend()
        let primary = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 100, height: 100), backingScaleFactor: 2.0, isMain: true)
        let secondary = DisplayInfo(displayID: 2, frame: CGRect(x: 100, y: 0, width: 100, height: 100), backingScaleFactor: 1.0, isMain: false)
        backend.displays = [primary, secondary]

        let targetColorA = BSColor(r8: 34, g8: 158, b8: 224)
        let targetColorB = BSColor(r8: 235, g8: 92, b8: 44)
        // Primary display (200x200 px) has a box at pixel [40..80, 60..100] -> Quartz points [20..40, 30..50]
        backend.displayImages[1] = CaptureTestFixtures.makeUIElementImage(
            width: 200,
            height: 200,
            background: .black,
            boxes: [(CGRect(x: 40, y: 60, width: 40, height: 40), targetColorA)]
        )
        backend.displayImages[2] = CaptureTestFixtures.makeSolidImage(width: 100, height: 100, color: targetColorB)

        let service = ScreenUtilityService(
            backend: backend,
            presentInteractiveUI: false,
            copyPickedColorToClipboard: false
        )

        let sampledA = try await service.sampleColor(at: CGPoint(x: 25, y: 35))
        XCTAssertEqual(sampledA.r8, targetColorA.r8)
        XCTAssertEqual(sampledA.g8, targetColorA.g8)
        XCTAssertEqual(sampledA.b8, targetColorA.b8)

        let sampledB = try await service.sampleColor(at: CGPoint(x: 150, y: 50))
        XCTAssertEqual(sampledB.r8, targetColorB.r8)
        XCTAssertEqual(sampledB.g8, targetColorB.g8)
        XCTAssertEqual(sampledB.b8, targetColorB.b8)

        // Missing Screen Recording permission throws .screenRecordingPermissionDenied cleanly
        backend.permissions.screenRecordingGranted = false
        do {
            _ = try await service.sampleColor(at: CGPoint(x: 10, y: 10))
            XCTFail("Expected screenRecordingPermissionDenied")
        } catch let error as JiestError {
            XCTAssertEqual(error, .screenRecordingPermissionDenied)
        }
    }
}
