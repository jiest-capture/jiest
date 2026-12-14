import CoreGraphics
import XCTest
@testable import Jiest

@MainActor
final class ScrollingImageStitcherTests: XCTestCase {
    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() async throws {
        suiteName = "com.jiest.tests.scrolling.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() async throws {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
    }

    func testDownwardExactOverlapAlignmentMatchesGroundTruthPixelForPixel() {
        let groundTruth = CaptureTestFixtures.makeRichScrollingDocument(width: 220, totalHeight: 480)
        let viewportH = 180
        let offsets = [0, 52, 118, 179, 241, 300]

        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)

        for (i, offset) in offsets.enumerated() {
            let frame = CaptureTestFixtures.sliceScrollingViewport(
                from: groundTruth,
                scrollOffsetY: offset,
                viewportHeight: viewportH,
                drawMovingScrollbar: true
            )
            let result = stitcher.append(frame: frame)
            if i == 0 {
                XCTAssertEqual(result, .initialized(height: viewportH))
            } else {
                let expectedShift = offset - offsets[i - 1]
                XCTAssertEqual(
                    result,
                    .stitched(shiftPixels: expectedShift, totalHeight: viewportH + offset),
                    "Frame \(i) shift mismatch"
                )
            }
        }

        XCTAssertEqual(stitcher.frameCount, offsets.count)
        XCTAssertEqual(stitcher.currentHeight, 480)

        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched),
              let truthBuf = CapturePixelBuffer(cgImage: groundTruth) else {
            XCTFail("Failed to build stitched image")
            return
        }

        XCTAssertEqual(stitched.width, 220)
        XCTAssertEqual(stitched.height, 480)

        // Compare interior pixels (excluding right 12px where simulated scrollbar was drawn)
        var maxDiff = 0
        for y in 0..<480 {
            for x in 0..<204 {
                let s = stitchedBuf.rawRGBA(atX: x, y: y)
                let t = truthBuf.rawRGBA(atX: x, y: y)
                let diff = abs(Int(s.r) - Int(t.r)) + abs(Int(s.g) - Int(t.g)) + abs(Int(s.b) - Int(t.b))
                maxDiff = max(maxDiff, diff)
            }
        }
        XCTAssertEqual(maxDiff, 0, "Stitched pixels should match ground truth exactly")
    }

    func testUpwardReverseScrollingPrependsFramesAccurately() {
        let groundTruth = CaptureTestFixtures.makeRichScrollingDocument(width: 200, totalHeight: 420)
        let viewportH = 160
        // Scroll upward from bottom (offset 260 -> 205 -> 132 -> 64 -> 0)
        let offsets = [260, 205, 132, 64, 0]

        var stitcher = ScrollingImageStitcher(direction: .up, maxHeight: 20_000)

        for (i, offset) in offsets.enumerated() {
            let frame = CaptureTestFixtures.sliceScrollingViewport(
                from: groundTruth,
                scrollOffsetY: offset,
                viewportHeight: viewportH
            )
            let result = stitcher.append(frame: frame)
            if i == 0 {
                XCTAssertEqual(result, .initialized(height: viewportH))
            } else {
                let expectedShift = offsets[i - 1] - offset
                let expectedTotal = viewportH + (260 - offset)
                XCTAssertEqual(result, .stitched(shiftPixels: expectedShift, totalHeight: expectedTotal))
            }
        }

        XCTAssertEqual(stitcher.currentHeight, 420)
        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched),
              let truthBuf = CapturePixelBuffer(cgImage: groundTruth) else {
            XCTFail("Failed to build reverse-stitched image")
            return
        }

        XCTAssertEqual(stitched.height, 420)
        for y in stride(from: 0, to: 420, by: 3) {
            for x in stride(from: 0, to: 185, by: 4) {
                let s = stitchedBuf.rawRGBA(atX: x, y: y)
                let t = truthBuf.rawRGBA(atX: x, y: y)
                XCTAssertEqual(s.r, t.r, "Mismatch at (\(x), \(y))")
                XCTAssertEqual(s.g, t.g, "Mismatch at (\(x), \(y))")
                XCTAssertEqual(s.b, t.b, "Mismatch at (\(x), \(y))")
            }
        }
    }

    func testStickyHeaderAndStickyFooterAreIsolatedWithoutDuplicationDownward() {
        let bodyDoc = CaptureTestFixtures.makeRichScrollingDocument(width: 240, totalHeight: 400)
        let stickyHeaderH = 36
        let stickyFooterH = 28
        let viewportH = 200
        let bodyViewportH = viewportH - stickyHeaderH - stickyFooterH // 136 px
        let offsets = [0, 48, 102, 160, 214, 264]
        XCTAssertEqual(offsets.last! + bodyViewportH, 400)

        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)

        for (i, offset) in offsets.enumerated() {
            let frame = CaptureTestFixtures.sliceScrollingViewport(
                from: bodyDoc,
                scrollOffsetY: offset,
                viewportHeight: viewportH,
                stickyHeaderHeight: stickyHeaderH,
                stickyFooterHeight: stickyFooterH
            )
            let result = stitcher.append(frame: frame)
            if i == 0 {
                XCTAssertEqual(result, .initialized(height: viewportH))
            } else {
                let expectedShift = offset - offsets[i - 1]
                XCTAssertEqual(
                    result,
                    .stitched(shiftPixels: expectedShift, totalHeight: viewportH + offset),
                    "Sticky header/footer shift mismatch at frame \(i)"
                )
            }
        }

        // Expected total height = 36 (one header) + 400 (full scrollable body) + 28 (one footer) = 464
        let expectedTotal = stickyHeaderH + 400 + stickyFooterH
        XCTAssertEqual(stitcher.currentHeight, expectedTotal)

        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched),
              let bodyBuf = CapturePixelBuffer(cgImage: bodyDoc) else {
            XCTFail("Failed to assemble stitched image with sticky bars")
            return
        }

        XCTAssertEqual(stitched.height, expectedTotal)

        // Verify sticky header sits at the very top (dark slate RGB 30,36,48)
        let headerPx = stitchedBuf.rawRGBA(atX: 100, y: 12)
        XCTAssertEqual(headerPx.r, 30)
        XCTAssertEqual(headerPx.g, 36)
        XCTAssertEqual(headerPx.b, 48)

        // Verify sticky footer sits at the very bottom (light gray RGB 232,234,238)
        let footerPx = stitchedBuf.rawRGBA(atX: 80, y: expectedTotal - 10)
        XCTAssertEqual(footerPx.r, 232)
        XCTAssertEqual(footerPx.g, 234)
        XCTAssertEqual(footerPx.b, 238)

        // Verify body rows [36 ..< 436] match bodyDoc [0 ..< 400] with zero duplicated headers/footers!
        for bodyY in stride(from: 0, to: 400, by: 5) {
            let s = stitchedBuf.rawRGBA(atX: 90, y: stickyHeaderH + bodyY)
            let t = bodyBuf.rawRGBA(atX: 90, y: bodyY)
            XCTAssertEqual(s.r, t.r, "Body row \(bodyY) mismatch (sticky bar leaked into body)")
            XCTAssertEqual(s.g, t.g, "Body row \(bodyY) mismatch")
            XCTAssertEqual(s.b, t.b, "Body row \(bodyY) mismatch")
        }
    }

    func testStickyHeaderAndFooterHandledCleanlyInReverseUpwardMode() {
        let bodyDoc = CaptureTestFixtures.makeRichScrollingDocument(width: 240, totalHeight: 360)
        let headerH = 32
        let footerH = 24
        let viewportH = 180
        let bodyViewportH = viewportH - headerH - footerH // 124
        // Scroll upward from bottom: offset 236 -> 170 -> 108 -> 46 -> 0
        let offsets = [236, 170, 108, 46, 0]
        XCTAssertEqual(offsets[0] + bodyViewportH, 360)

        var stitcher = ScrollingImageStitcher(direction: .up, maxHeight: 20_000)
        for (i, offset) in offsets.enumerated() {
            let frame = CaptureTestFixtures.sliceScrollingViewport(
                from: bodyDoc,
                scrollOffsetY: offset,
                viewportHeight: viewportH,
                stickyHeaderHeight: headerH,
                stickyFooterHeight: footerH
            )
            let res = stitcher.append(frame: frame)
            if i == 0 {
                XCTAssertEqual(res, .initialized(height: viewportH))
            } else {
                let expectedShift = offsets[i - 1] - offset
                XCTAssertEqual(res, .stitched(shiftPixels: expectedShift, totalHeight: viewportH + (236 - offset)))
            }
        }

        let expectedTotal = headerH + 360 + footerH
        XCTAssertEqual(stitcher.currentHeight, expectedTotal)
        XCTAssertEqual(stitcher.buildStitchedImage()?.height, expectedTotal)
    }

    func testIdenticalFramesReturnUnchangedWithoutGrowingHeight() {
        let doc = CaptureTestFixtures.makeRichScrollingDocument(width: 200, totalHeight: 320)
        let frame0 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 0, viewportHeight: 160)
        let frame1 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 50, viewportHeight: 160)

        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)
        XCTAssertEqual(stitcher.append(frame: frame0), .initialized(height: 160))
        XCTAssertEqual(stitcher.append(frame: frame1), .stitched(shiftPixels: 50, totalHeight: 210))
        XCTAssertEqual(stitcher.append(frame: frame1), .unchanged)
        XCTAssertEqual(stitcher.append(frame: frame1), .unchanged)
        XCTAssertEqual(stitcher.frameCount, 2)
        XCTAssertEqual(stitcher.currentHeight, 210)
    }

    func testMaxHeightClampingDownwardAndUpward() {
        let doc = CaptureTestFixtures.makeRichScrollingDocument(width: 200, totalHeight: 500)
        let viewportH = 160

        // Downward maxHeight = 250
        var downStitcher = ScrollingImageStitcher(direction: .down, maxHeight: 250)
        XCTAssertEqual(
            downStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 0, viewportHeight: viewportH)),
            .initialized(height: 160)
        )
        XCTAssertEqual(
            downStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 60, viewportHeight: viewportH)),
            .stitched(shiftPixels: 60, totalHeight: 220)
        )
        // Next frame scrolls by 60 (would be 280), must clamp cleanly to exact 250!
        XCTAssertEqual(
            downStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 120, viewportHeight: viewportH)),
            .reachedMaxHeight(totalHeight: 250)
        )
        XCTAssertEqual(downStitcher.buildStitchedImage()?.height, 250)

        // Upward maxHeight = 240
        var upStitcher = ScrollingImageStitcher(direction: .up, maxHeight: 240)
        XCTAssertEqual(
            upStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 300, viewportHeight: viewportH)),
            .initialized(height: 160)
        )
        XCTAssertEqual(
            upStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 245, viewportHeight: viewportH)),
            .stitched(shiftPixels: 55, totalHeight: 215)
        )
        XCTAssertEqual(
            upStitcher.append(frame: CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 185, viewportHeight: viewportH)),
            .reachedMaxHeight(totalHeight: 240)
        )
        XCTAssertEqual(upStitcher.buildStitchedImage()?.height, 240)
    }

    func testScrollingCaptureServiceAutoModeStopsOnTwoUnchangedFramesAndRespectsReverseScrollFlag() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        let display = DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScaleFactor: 2.0, isMain: true)
        backend.displays = [display]

        let doc = CaptureTestFixtures.makeRichScrollingDocument(width: 240, totalHeight: 340)
        let f0 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 0, viewportHeight: 160)
        let f1 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 60, viewportHeight: 160)
        let f2 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 120, viewportHeight: 160)
        let f3 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 180, viewportHeight: 160)
        // Two identical frames at bottom trigger automatic stop
        backend.scriptedRectCaptures = [
            (f0, 2.0, 1),
            (f1, 2.0, 1),
            (f2, 2.0, 1),
            (f3, 2.0, 1),
            (f3, 2.0, 1),
            (f3, 2.0, 1)
        ]

        let service = ScrollingCaptureService(
            preferencesStore: store,
            backend: backend,
            presentInteractiveUI: false,
            autoStepIntervalOverride: 0.005
        )

        let stateBox = LockedStateRecorder()
        let options = CaptureOptions(
            scrollingSpeedLevel: 3,
            scrollingMaxHeight: 20_000,
            scrollingReverseDirection: false,
            manualScrollingMode: false
        )

        let result = try await service.startScrollingCapture(
            direction: .down,
            in: CGRect(x: 100, y: 100, width: 120, height: 80),
            options: options
        ) { state in
            stateBox.append(state)
        }

        XCTAssertFalse(service.isCapturing)
        XCTAssertEqual(result.image.height, 340)
        XCTAssertTrue(result.metadata.isScrollingCapture)
        XCTAssertEqual(result.metadata.mode, .scrollingDown)
        XCTAssertFalse(backend.recordedScrollEvents.isEmpty)
        // Normal downward scroll sends negative Y pixel deltas
        XCTAssertTrue(backend.recordedScrollEvents.allSatisfy { $0.deltaPixelsY < 0 })

        let states = stateBox.snapshot()
        XCTAssertTrue(states.contains(.stitching))
        XCTAssertEqual(states.last, .completed)

        // Verify reverse scroll preference flips sign cleanly
        let normalDelta = service.computeScrollWheelDeltaPixels(viewportHeightPoints: 400, direction: .down, reverseScrollDirection: false)
        let reversedDelta = service.computeScrollWheelDeltaPixels(viewportHeightPoints: 400, direction: .down, reverseScrollDirection: true)
        XCTAssertLessThan(normalDelta, 0)
        XCTAssertEqual(reversedDelta, -normalDelta)
    }

    func testScrollingCaptureServiceRequiresAccessibilityForAutoButAllowsManualMode() async throws {
        let store = PreferencesStore(userDefaults: defaults)
        let backend = MockScreenCaptureBackend()
        backend.permissions = PermissionStatus(screenRecordingGranted: true, accessibilityGranted: false)
        backend.displays = [DisplayInfo(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1440, height: 900), backingScaleFactor: 2.0, isMain: true)]

        let doc = CaptureTestFixtures.makeRichScrollingDocument(width: 200, totalHeight: 300)
        let f0 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 0, viewportHeight: 160)
        let f1 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 50, viewportHeight: 160)
        let f2 = CaptureTestFixtures.sliceScrollingViewport(from: doc, scrollOffsetY: 100, viewportHeight: 160)
        backend.scriptedRectCaptures = [(f0, 2.0, 1), (f1, 2.0, 1), (f2, 2.0, 1)]

        let service = ScrollingCaptureService(
            preferencesStore: store,
            backend: backend,
            presentInteractiveUI: false,
            autoStepIntervalOverride: 0.005,
            manualPollIntervalSeconds: 0.01
        )

        // Auto mode without Accessibility gracefully falls back to manual mode (0 synthetic scroll events).
        let fallbackResult = try await service.startScrollingCapture(
            direction: .down,
            in: CGRect(x: 10, y: 10, width: 100, height: 80),
            options: CaptureOptions(scrollingMaxHeight: 500, manualScrollingMode: false)
        ) { state in
            if case .capturing(_, let height, _, let isManual) = state, isManual, height >= 260 {
                Task { @MainActor in
                    service.finishScrollingCapture()
                }
            }
        }
        XCTAssertTrue(backend.recordedScrollEvents.isEmpty, "Auto fallback to manual must not synthesize CGEvent scrolls")
        XCTAssertEqual(fallbackResult.image.height, 260)
        backend.scriptedRectCaptures = [(f0, 2.0, 1), (f1, 2.0, 1), (f2, 2.0, 1)]

        // Manual mode works without Accessibility, sends zero synthetic scroll events,
        // and completes cleanly when `finishScrollingCapture()` is triggered.
        let manualOptions = CaptureOptions(scrollingMaxHeight: 500, manualScrollingMode: true)
        let result = try await service.startScrollingCapture(
            direction: .down,
            in: CGRect(x: 10, y: 10, width: 100, height: 80),
            options: manualOptions
        ) { state in
            if case .capturing(_, let height, _, let isManual) = state, isManual, height >= 260 {
                Task { @MainActor in
                    service.finishScrollingCapture()
                }
            }
        }

        XCTAssertTrue(backend.recordedScrollEvents.isEmpty, "Manual mode must not synthesize CGEvent scrolls")
        XCTAssertEqual(result.image.height, 260)
        XCTAssertTrue(result.metadata.isScrollingCapture)
    }

    func testSameThemeWhitePageWithMinimalistStickyHeaderAndFooterStripsIntermediateDuplicates() {
        // Reproduces real-world white web pages / chat apps where sticky header, sticky footer,
        // and scrollable document body all share a pure white (#FFFFFF) background with sparse text
        // and 1px subtle dividers — previously causing either false edge-margin shifts or (0, 0) early-accept.
        let width = 360
        let bodyHeight = 620
        let headerH = 56
        let footerH = 64
        let viewportH = 280
        let innerBodyH = viewportH - headerH - footerH // 160

        let bodyDoc = Self.makeSparseWhiteArticleDocument(width: width, totalHeight: bodyHeight)
        let offsets = [0, 68, 140, 212, 286, 360, 460]
        XCTAssertEqual(offsets.last! + innerBodyH, bodyHeight)

        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)
        for (i, offset) in offsets.enumerated() {
            let frame = Self.makeWhiteThemeViewportFrame(
                from: bodyDoc,
                scrollOffsetY: offset,
                viewportHeight: viewportH,
                headerHeight: headerH,
                footerHeight: footerH,
                cursorVisibleInFooter: (i % 2 == 0),
                scrolledHeaderStyle: (i > 0)
            )
            let res = stitcher.append(frame: frame)
            if i == 0 {
                XCTAssertEqual(res, .initialized(height: viewportH))
            } else {
                let expectedShift = offset - offsets[i - 1]
                XCTAssertEqual(
                    res,
                    .stitched(shiftPixels: expectedShift, totalHeight: viewportH + offset),
                    "White-theme frame \(i) shift mismatch"
                )
            }
        }

        let expectedTotal = headerH + bodyHeight + footerH
        XCTAssertEqual(stitcher.currentHeight, expectedTotal)

        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched),
              let bodyBuf = CapturePixelBuffer(cgImage: bodyDoc) else {
            XCTFail("Failed to build stitched white-theme image")
            return
        }

        XCTAssertEqual(stitched.height, expectedTotal)
        guard stitched.height == expectedTotal else { return }

        // Verify zero duplicated header borders or footer borders anywhere inside the stitched body!
        for bodyY in 0..<bodyHeight {
            for x in stride(from: 20, to: width - 20, by: 11) {
                let s = stitchedBuf.rawRGBA(atX: x, y: headerH + bodyY)
                let t = bodyBuf.rawRGBA(atX: x, y: bodyY)
                XCTAssertEqual(s.r, t.r, "White-theme body mismatch at (\(x), \(bodyY))")
                XCTAssertEqual(s.g, t.g, "White-theme body mismatch at (\(x), \(bodyY))")
                XCTAssertEqual(s.b, t.b, "White-theme body mismatch at (\(x), \(bodyY))")
            }
        }
    }

    func testDelayedCSSPositionStickyHeaderAndDynamicStickyFooterAreStrippedFromIntermediateFrames() {
        // Simulates a page starting with an 80px hero banner + 40px section nav bar + scrollable content.
        // Once scrolled >= 80px, the 40px nav bar sticks at y = 0, and a 36px floating CTA footer appears at the bottom.
        let width = 300
        let docTotalH = 640
        let heroH = 80
        let stickyNavH = 40
        let floatingFooterH = 36
        let viewportH = 240

        let fullDoc = CaptureTestFixtures.makeRichScrollingDocument(width: width, totalHeight: docTotalH)
        let docBuf = CapturePixelBuffer(cgImage: fullDoc)!
        let bpr = width * 4

        func makeFrame(scrollY: Int) -> CGImage {
            var out = [UInt8](repeating: 255, count: bpr * viewportH)
            for y in 0..<viewportH {
                let srcY = min(docTotalH - 1, scrollY + y)
                let srcStart = srcY * docBuf.bytesPerRow
                let dstStart = y * bpr
                out.replaceSubrange(dstStart..<(dstStart + bpr), with: docBuf.bytes[srcStart..<(srcStart + bpr)])
            }

            // Once scrollY >= heroH, rows [heroH ..< heroH + stickyNavH] of fullDoc stick at [0 ..< stickyNavH]
            if scrollY >= heroH {
                for y in 0..<stickyNavH {
                    let srcStart = (heroH + y) * docBuf.bytesPerRow
                    let dstStart = y * bpr
                    out.replaceSubrange(dstStart..<(dstStart + bpr), with: docBuf.bytes[srcStart..<(srcStart + bpr)])
                }
                // Floating bottom CTA bar appears once scrolling begins
                for y in (viewportH - floatingFooterH)..<viewportH {
                    for x in 0..<width {
                        let idx = y * bpr + x * 4
                        let isTopLine = (y == viewportH - floatingFooterH)
                        out[idx] = isTopLine ? 30 : 24
                        out[idx + 1] = isTopLine ? 120 : 42
                        out[idx + 2] = isTopLine ? 230 : 68
                        out[idx + 3] = 255
                    }
                }
            }
            return CapturePixelBuffer(width: width, height: viewportH, bytesPerRow: bpr, bytes: out).makeCGImage()!
        }

        let offsets = [0, 80, 150, 220, 290, 360, 400]
        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)
        for (i, off) in offsets.enumerated() {
            let res = stitcher.append(frame: makeFrame(scrollY: off))
            if i == 0 {
                XCTAssertEqual(res, .initialized(height: viewportH))
            } else {
                XCTAssertEqual(res, .stitched(shiftPixels: off - offsets[i - 1], totalHeight: viewportH + off))
            }
        }

        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched) else {
            XCTFail("Failed to build CSS sticky stitched image")
            return
        }

        XCTAssertEqual(stitched.height, docTotalH)

        // All rows above the final floating footer [0 ..< docTotalH - floatingFooterH] must match fullDoc
        // with zero repeated nav bars or intermediate floating footers!
        for y in stride(from: 0, to: docTotalH - floatingFooterH, by: 3) {
            let s = stitchedBuf.rawRGBA(atX: 120, y: y)
            let t = docBuf.rawRGBA(atX: 120, y: y)
            XCTAssertEqual(s.r, t.r, "CSS sticky mismatch at row \(y)")
            XCTAssertEqual(s.g, t.g, "CSS sticky mismatch at row \(y)")
            XCTAssertEqual(s.b, t.b, "CSS sticky mismatch at row \(y)")
        }
    }

    func testFixedLeftSidebarAndThickStickyBarsAreIsolatedCleanly() {
        // Simulates capturing an app window with a 96px fixed left sidebar AND thick sticky header/footer
        // (> 38% header + 24% footer = 62% of viewport height occupied by non-scrolling chrome).
        let totalW = 320
        let sidebarW = 96
        let mainW = totalW - sidebarW
        let headerH = 92
        let footerH = 58
        let viewportH = 240
        let innerBodyH = viewportH - headerH - footerH // 90
        let bodyTotalH = 330

        let mainDoc = CaptureTestFixtures.makeRichScrollingDocument(width: mainW, totalHeight: bodyTotalH)
        let mainBuf = CapturePixelBuffer(cgImage: mainDoc)!
        let bpr = totalW * 4

        func makeWindowFrame(scrollY: Int) -> CGImage {
            var out = [UInt8](repeating: 255, count: bpr * viewportH)
            for y in 0..<viewportH {
                // Static left sidebar with distinct non-scrolling nav items
                for x in 0..<sidebarW {
                    let idx = y * bpr + x * 4
                    let isNavRow = (y % 28 >= 8 && y % 28 <= 18) && (x >= 14 && x <= sidebarW - 16)
                    let isDivider = (x == sidebarW - 1)
                    if isDivider {
                        out[idx] = 200; out[idx + 1] = 204; out[idx + 2] = 212; out[idx + 3] = 255
                    } else if isNavRow {
                        out[idx] = UInt8(60 + (y / 28) * 23 % 120)
                        out[idx + 1] = 88
                        out[idx + 2] = 132
                        out[idx + 3] = 255
                    } else {
                        out[idx] = 240; out[idx + 1] = 242; out[idx + 2] = 246; out[idx + 3] = 255
                    }
                }

                // Right pane: thick sticky header, scrollable main pane, thick sticky footer
                for mx in 0..<mainW {
                    let dstIdx = y * bpr + (sidebarW + mx) * 4
                    if y < headerH {
                        let isBorder = (y == headerH - 1)
                        let isTitle = (y >= 28 && y <= 54 && mx >= 24 && mx <= 150)
                        out[dstIdx] = isBorder ? 190 : (isTitle ? 35 : 250)
                        out[dstIdx + 1] = isBorder ? 194 : (isTitle ? 42 : 250)
                        out[dstIdx + 2] = isBorder ? 202 : (isTitle ? 58 : 252)
                        out[dstIdx + 3] = 255
                    } else if y >= viewportH - footerH {
                        let isBorder = (y == viewportH - footerH)
                        let isComposer = (y >= viewportH - footerH + 14 && y <= viewportH - 14 && mx >= 18 && mx <= mainW - 18)
                        out[dstIdx] = isBorder ? 195 : (isComposer ? 236 : 249)
                        out[dstIdx + 1] = isBorder ? 198 : (isComposer ? 239 : 250)
                        out[dstIdx + 2] = isBorder ? 205 : (isComposer ? 244 : 252)
                        out[dstIdx + 3] = 255
                    } else {
                        let srcY = scrollY + (y - headerH)
                        let srcIdx = srcY * mainBuf.bytesPerRow + mx * 4
                        out[dstIdx] = mainBuf.bytes[srcIdx]
                        out[dstIdx + 1] = mainBuf.bytes[srcIdx + 1]
                        out[dstIdx + 2] = mainBuf.bytes[srcIdx + 2]
                        out[dstIdx + 3] = 255
                    }
                }
            }
            return CapturePixelBuffer(width: totalW, height: viewportH, bytesPerRow: bpr, bytes: out).makeCGImage()!
        }

        let offsets = [0, 36, 72, 108, 144, 180, 216, 240]
        XCTAssertEqual(offsets.last! + innerBodyH, bodyTotalH)

        var stitcher = ScrollingImageStitcher(direction: .down, maxHeight: 20_000)
        for (i, off) in offsets.enumerated() {
            let res = stitcher.append(frame: makeWindowFrame(scrollY: off))
            if i == 0 {
                XCTAssertEqual(res, .initialized(height: viewportH))
            } else {
                XCTAssertEqual(
                    res,
                    .stitched(shiftPixels: off - offsets[i - 1], totalHeight: viewportH + off),
                    "Sidebar window frame \(i) mismatch"
                )
            }
        }

        let expectedHeight = headerH + bodyTotalH + footerH
        guard let stitched = stitcher.buildStitchedImage(),
              let stitchedBuf = CapturePixelBuffer(cgImage: stitched) else {
            XCTFail("Failed to stitch sidebar window frames")
            return
        }

        XCTAssertEqual(stitched.height, expectedHeight)
        for bodyY in stride(from: 0, to: bodyTotalH, by: 4) {
            let s = stitchedBuf.rawRGBA(atX: sidebarW + 80, y: headerH + bodyY)
            let t = mainBuf.rawRGBA(atX: 80, y: bodyY)
            XCTAssertEqual(s.r, t.r, "Main pane body mismatch at row \(bodyY)")
            XCTAssertEqual(s.g, t.g, "Main pane body mismatch at row \(bodyY)")
            XCTAssertEqual(s.b, t.b, "Main pane body mismatch at row \(bodyY)")
        }
    }

    // MARK: - White-Theme Realistic Webpage Fixtures

    private static func makeSparseWhiteArticleDocument(width: Int, totalHeight: Int) -> CGImage {
        let bpr = width * 4
        var bytes = [UInt8](repeating: 255, count: bpr * totalHeight)

        for y in 0..<totalHeight {
            let lineSlot = y / 26
            let inLine = y % 26
            // Paragraph breaks every 5 lines leave pure #FFFFFF gaps 30+ px tall
            let isParagraphGap = (lineSlot % 5 == 4)
            let isTextRow = !isParagraphGap && (inLine >= 8 && inLine <= 16)

            if isTextRow {
                let lineLen = 90 + ((lineSlot * 53 + 29) % max(40, width - 150))
                let indent = (lineSlot % 5 == 0) ? 44 : 28
                for x in indent..<min(width - 24, indent + lineLen) {
                    // Simulate word gaps & varied glyph ink density so each text line is distinct
                    let wordHash = (x * 7 + lineSlot * 31 + inLine * 13) % 19
                    if wordHash != 0 && wordHash != 1 {
                        let idx = y * bpr + x * 4
                        let shade = UInt8(28 + ((lineSlot * 17 + x * 3 + inLine * 11) % 70))
                        bytes[idx] = shade
                        bytes[idx + 1] = shade
                        bytes[idx + 2] = min(255, shade + 10)
                    }
                }
            }
        }
        return CapturePixelBuffer(width: width, height: totalHeight, bytesPerRow: bpr, bytes: bytes).makeCGImage()!
    }

    private static func makeWhiteThemeViewportFrame(
        from document: CGImage,
        scrollOffsetY: Int,
        viewportHeight: Int,
        headerHeight: Int,
        footerHeight: Int,
        cursorVisibleInFooter: Bool,
        scrolledHeaderStyle: Bool
    ) -> CGImage {
        let width = document.width
        let bodyH = viewportHeight - headerHeight - footerHeight
        let docBuf = CapturePixelBuffer(cgImage: document)!
        let bpr = width * 4
        var out = [UInt8](repeating: 255, count: bpr * viewportHeight)

        // 1. Copy white-background scrollable article body
        for r in 0..<bodyH {
            let srcStart = (scrollOffsetY + r) * docBuf.bytesPerRow
            let dstStart = (headerHeight + r) * bpr
            out.replaceSubrange(dstStart..<(dstStart + bpr), with: docBuf.bytes[srcStart..<(srcStart + bpr)])
        }

        // 2. White sticky header with lots of white padding, compact nav title, and 1px subtle border
        let headerBg: UInt8 = scrolledHeaderStyle ? 250 : 255
        for y in 0..<headerHeight {
            for x in 0..<width {
                let idx = y * bpr + x * 4
                if y == headerHeight - 1 {
                    out[idx] = 226; out[idx + 1] = 228; out[idx + 2] = 233; out[idx + 3] = 255
                } else if y >= 18 && y <= 34 && ((x >= 24 && x <= 96) || (x >= width - 110 && x <= width - 32 && x % 9 < 6)) {
                    out[idx] = 36; out[idx + 1] = 42; out[idx + 2] = 54; out[idx + 3] = 255
                } else {
                    out[idx] = headerBg
                    out[idx + 1] = headerBg
                    out[idx + 2] = UInt8(min(255, Int(headerBg) + 2))
                    out[idx + 3] = 255
                }
            }
        }

        // 3. White sticky footer with 1px subtle top border, chat input pill, and blinking cursor
        let footerTop = viewportHeight - footerHeight
        for y in footerTop..<viewportHeight {
            for x in 0..<width {
                let idx = y * bpr + x * 4
                let inBox = (y >= footerTop + 14 && y <= viewportHeight - 14 && x >= 24 && x <= width - 24)
                let isBoxBorder = inBox && (y == footerTop + 14 || y == viewportHeight - 14 || x == 24 || x == width - 24)
                let isCursor = cursorVisibleInFooter && (x >= 40 && x <= 41 && y >= footerTop + 20 && y <= viewportHeight - 20)
                let isSendBtn = (y >= footerTop + 18 && y <= viewportHeight - 18 && x >= width - 58 && x <= width - 30)
                if y == footerTop {
                    out[idx] = 228; out[idx + 1] = 230; out[idx + 2] = 235; out[idx + 3] = 255
                } else if isCursor {
                    out[idx] = 20; out[idx + 1] = 110; out[idx + 2] = 240; out[idx + 3] = 255
                } else if isSendBtn {
                    out[idx] = 40; out[idx + 1] = 122; out[idx + 2] = 245; out[idx + 3] = 255
                } else if isBoxBorder {
                    out[idx] = 212; out[idx + 1] = 215; out[idx + 2] = 222; out[idx + 3] = 255
                } else if inBox {
                    out[idx] = 247; out[idx + 1] = 248; out[idx + 2] = 250; out[idx + 3] = 255
                } else {
                    out[idx] = 255; out[idx + 1] = 255; out[idx + 2] = 255; out[idx + 3] = 255
                }
            }
        }

        return CapturePixelBuffer(width: width, height: viewportHeight, bytesPerRow: bpr, bytes: out).makeCGImage()!
    }
}

private final class LockedStateRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [ScrollingCaptureState] = []

    func append(_ state: ScrollingCaptureState) {
        lock.lock()
        states.append(state)
        lock.unlock()
    }

    func snapshot() -> [ScrollingCaptureState] {
        lock.lock()
        defer { lock.unlock() }
        return states
    }
}
