import AppKit
import Darwin
import XCTest
import os
@testable import Jiest

private struct ScrollPage {
    let frames: [CGImage]
    let viewport: CGRect
    let expected: CGImage

    init(large: Bool = false, offsets supplied: [Int]? = nil) throws {
        let width = large ? 1920 : 320
        let height = large ? 1080 : 240
        let sidebar = large ? 480 : 96
        let header = large ? 100 : 92
        let footer = large ? 80 : 58
        let offsets = supplied ?? (large ? [0, 347, 711, 1049] : [0, 36, 72, 108, 144, 180, 216, 240])
        let totalHeight = height + offsets.last!
        let bodyHeight = totalHeight - header - footer
        let main = CaptureTestFixtures.makeRichScrollingDocument(width: width - sidebar, totalHeight: bodyHeight)
        let source = try XCTUnwrap(CapturePixelBuffer(cgImage: main))
        // The fixed sidebar is row-invariant, so even its pixels have an unambiguous reference.
        var column = [UInt8](repeating: 255, count: sidebar * 4)
        for x in 0..<sidebar {
            column[4 * x] = x == sidebar - 1 ? 192 : 234
            column[4 * x + 1] = 238
            column[4 * x + 2] = 246
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(width * bodyHeight * 4)
        for y in 0..<bodyHeight {
            bytes.append(contentsOf: column)
            bytes.append(contentsOf: source.bytes[(y * source.bytesPerRow)..<((y + 1) * source.bytesPerRow)])
        }
        let body = try XCTUnwrap(CapturePixelBuffer(
            width: width, height: bodyHeight, bytesPerRow: width * 4, bytes: bytes
        ).makeCGImage())
        func slice(_ offset: Int, _ rows: Int) -> CGImage {
            CaptureTestFixtures.sliceScrollingViewport(
                from: body, scrollOffsetY: offset, viewportHeight: rows,
                stickyHeaderHeight: header, stickyFooterHeight: footer
            )
        }
        viewport = CGRect(x: 0, y: 0, width: width, height: height)
        frames = offsets.map { slice($0, height) }
        expected = slice(0, totalHeight)
    }

    func errors(in image: CGImage) throws -> (pixels: Int, channel: Int) {
        let actual = try XCTUnwrap(CapturePixelBuffer(cgImage: image))
        let reference = try XCTUnwrap(CapturePixelBuffer(cgImage: expected))
        let w = min(actual.width, reference.width), h = min(actual.height, reference.height)
        var pixels = actual.width * actual.height + reference.width * reference.height - 2 * w * h
        var channel = pixels == 0 ? 0 : 255
        if pixels == 0, actual.bytes == reference.bytes { return (0, 0) }
        for y in 0..<h {
            for x in 0..<w {
                var difference = 0
                for c in 0..<4 {
                    let a = actual.bytes[y * actual.bytesPerRow + x * 4 + c]
                    let b = reference.bytes[y * reference.bytesPerRow + x * 4 + c]
                    difference = max(difference, abs(Int(a) - Int(b)))
                }
                if difference != 0 { pixels += 1 }
                channel = max(channel, difference)
            }
        }
        return (pixels, channel)
    }
}

@MainActor
final class ScrollingCaptureResponsivenessTests: XCTestCase {
    private let suite = "com.jiest.tests.scroll.worker.\(UUID().uuidString)"
    private var store: PreferencesStore!
    private var backend: MockScreenCaptureBackend!

    override func setUp() async throws {
        store = PreferencesStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        backend = MockScreenCaptureBackend()
    }

    override func tearDown() async throws {
        store.backingUserDefaults.removePersistentDomain(forName: suite)
        store = nil
        backend = nil
    }

    private func run(
        _ service: ScrollingCaptureService, page: ScrollPage,
        onState: @escaping @Sendable (ScrollingCaptureState) -> Void = { _ in }
    ) async throws -> CaptureResult {
        backend.scriptedRectCaptures = page.frames.map { ($0, 1, 1) }
        return try await service.startScrollingCapture(
            direction: .down, in: page.viewport,
            options: CaptureOptions(scrollingMaxHeight: page.expected.height),
            onStateChange: onState
        )
    }
}

private struct ScrollSample {
    let start = DispatchTime.now()
    let cpu = ScrollSample.processSeconds()

    private static func processSeconds() -> Double {
        var usage = rusage()
        let status = getrusage(RUSAGE_SELF, &usage)
        precondition(status == 0)
        return Double(usage.ru_utime.tv_sec + usage.ru_stime.tv_sec)
            + Double(usage.ru_utime.tv_usec + usage.ru_stime.tv_usec) / 1_000_000
    }

    func metrics(until end: DispatchTime) -> [String: Any] {
        let wall = seconds(start, end)
        let used = Self.processSeconds() - cpu
        return ["wallSeconds": wall, "cpuSeconds": used, "singleCoreCPUPercent": 100 * used / wall]
    }
}

private func seconds(_ from: DispatchTime, _ to: DispatchTime) -> Double {
    (Double(to.uptimeNanoseconds) - Double(from.uptimeNanoseconds)) / 1_000_000_000
}

@MainActor
private final class ScrollControl: NSObject {
    private let button = NSButton()
    private var sent = DispatchTime.now()
    private var last = DispatchTime.now()
    private var timer: DispatchSourceTimer?
    private(set) var count = 0
    private(set) var maxGap = 0.0
    private(set) var maxLatency = 0.0
    var onPress: (() -> Void)?

    func send(at time: DispatchTime) {
        sent = time
        _ = button.sendAction(#selector(pressed(_:)), to: self)
    }

    @objc private func pressed(_ sender: NSButton) {
        let now = DispatchTime.now()
        maxGap = max(maxGap, seconds(last, now))
        maxLatency = max(maxLatency, seconds(sent, now))
        last = now
        count += 1
        onPress?()
    }

    func start(at time: DispatchTime) {
        last = time
        let source = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        source.schedule(deadline: time + .milliseconds(8), repeating: .milliseconds(8), leeway: .milliseconds(1))
        installHandler(on: source)
        timer = source
        source.resume()
    }

    // DispatchSource's legacy closure otherwise inherits MainActor even on a global queue.
    private nonisolated func installHandler(on source: DispatchSourceTimer) {
        source.setEventHandler { @Sendable [weak self] in
            let posted = DispatchTime.now()
            DispatchQueue.main.async { @MainActor [weak self] in
                guard let self, self.timer != nil else { return }
                self.send(at: posted)
            }
        }
    }

    func stop(at time: DispatchTime) {
        timer?.cancel()
        timer = nil
        // Include the final blocked interval, even when no heartbeat could run.
        maxGap = max(maxGap, seconds(last, time))
    }
}

// MARK: - Reproducible baseline using only the original service interface

extension ScrollingCaptureResponsivenessTests {
    private var isMeasuring: Bool {
        let env = ProcessInfo.processInfo.environment
        return env["JIEST_SCROLL_PERF"] == "1" || env["TEST_RUNNER_JIEST_SCROLL_PERF"] == "1"
    }

    private func report(_ phase: String, _ values: [String: Any]) throws {
        var payload = values
        payload["phase"] = phase
        let data = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
        print("JIEST_SCROLL_METRICS " + String(decoding: data, as: UTF8.self))
    }

    private func measure(
        _ phase: String, service: ScrollingCaptureService, page: ScrollPage, repeatCount: Int? = nil
    ) async throws {
        guard isMeasuring else {
            let result = try await run(service, page: page)
            XCTAssertEqual(try page.errors(in: result.image).pixels, 0)
            return
        }
        let heartbeat = ScrollControl()
        let accepted = OSAllocatedUnfairLock(initialState: 0)
        var passes = 0
        var last: CGImage?
        let busy = ScrollSample()
        heartbeat.start(at: busy.start)
        repeat {
            let capture = try await run(service, page: page) { state in
                if case .capturing = state { accepted.withLock { $0 += 1 } }
            }
            last = capture.image
            passes += 1
        } while repeatCount.map({ passes < $0 }) ?? (seconds(busy.start, .now()) < 2.5)
        let end = DispatchTime.now()
        heartbeat.stop(at: end)
        var metrics = busy.metrics(until: end)
        let image = try XCTUnwrap(last)
        let errors = try page.errors(in: image)
        metrics["maxHeartbeatGapMs"] = heartbeat.maxGap * 1000
        metrics["maxActionLatencyMs"] = heartbeat.maxLatency * 1000
        metrics["actionCount"] = heartbeat.count
        metrics["passes"] = passes
        metrics["frameCount"] = accepted.withLock { $0 }
        metrics["width"] = image.width
        metrics["height"] = image.height
        metrics["pixelErrors"] = errors.pixels
        metrics["maxChannelError"] = errors.channel
        try report(phase, metrics)
        XCTAssertGreaterThan(heartbeat.count, 0)
        XCTAssertEqual(accepted.withLock { $0 }, passes * page.frames.count)
        XCTAssertEqual(errors.pixels, 0)
    }

    func testDefaultCadenceWorkload() async throws {
        let service = ScrollingCaptureService(preferencesStore: store, backend: backend, presentInteractiveUI: false)
        let page = try ScrollPage(large: isMeasuring, offsets: isMeasuring ? nil : [0, 36])
        try await measure("defaultCadence", service: service, page: page, repeatCount: 3)
    }

    func testMeasuredWorkload() async throws {
        if isMeasuring {
            try await Task.sleep(for: .milliseconds(500))
            let idle = ScrollSample()
            try await Task.sleep(for: .seconds(4))
            try report("idle", idle.metrics(until: .now()))
        }

        let page = try ScrollPage(large: isMeasuring)
        let service = ScrollingCaptureService(
            preferencesStore: store, backend: backend, presentInteractiveUI: false, autoStepIntervalOverride: 0
        )
        try await measure("busy", service: service, page: page)
        guard isMeasuring else { return }

        let cancel = ScrollControl()
        var dispatchTime: DispatchTime?
        cancel.onPress = {
            dispatchTime = .now()
            service.cancelScrollingCapture()
        }
        do {
            _ = try await run(service, page: page) { state in
                if case .capturing(1, _, _, _) = state {
                    let due = DispatchTime.now() + .milliseconds(5)
                    DispatchQueue.main.asyncAfter(deadline: due) { cancel.send(at: due) }
                }
            }
            XCTFail("Expected in-flight cancellation")
        } catch JiestError.captureCancelled {
            let returned = DispatchTime.now()
            let dispatched = try XCTUnwrap(dispatchTime)
            let afterDispatch = seconds(dispatched, returned)
            try report("cancel", [
                "cancelDispatchMs": cancel.maxLatency * 1000,
                "cancelReturnMs": afterDispatch * 1000,
                "cancelMs": (cancel.maxLatency + afterDispatch) * 1000
            ])
        }
    }
}

// MARK: - Worker contract

extension ScrollingCaptureResponsivenessTests {
    func testUpAndRightCaptureMatchTheUncroppedDocument() async throws {
        let source = CaptureTestFixtures.makeRichScrollingDocument(width: 320, totalHeight: 600)
        let service = ScrollingCaptureService(
            preferencesStore: store, backend: backend, presentInteractiveUI: false, autoStepIntervalOverride: 0
        )
        for direction in [ScrollDirection.up, .right] {
            let right = direction == .right
            backend.recordedScrollEvents.removeAll()
            let document = try right ? XCTUnwrap(CaptureImageTransform.rotated90Clockwise(source)) : source
            let view = CGRect(x: 0, y: 0, width: right ? 300 : 320, height: right ? 320 : 300)
            backend.scriptedRectCaptures = try [0, 86, 179, 246, 300].map { offset in
                let rect = view.offsetBy(dx: right ? CGFloat(offset) : 0, dy: right ? 0 : CGFloat(300 - offset))
                return (try XCTUnwrap(document.cropping(to: rect)), 1, 1)
            }
            let result = try await service.startScrollingCapture(
                direction: direction, in: view, options: CaptureOptions(scrollingMaxHeight: 600)
            ) { _ in }
            XCTAssertFalse(backend.recordedScrollEvents.isEmpty)
            XCTAssertTrue(backend.recordedScrollEvents.allSatisfy { right ? $0.1 < 0 : $0.1 > 0 })
            XCTAssertEqual(result.image.width, document.width, "\(direction)")
            XCTAssertEqual(result.image.height, document.height, "\(direction)")
            let actual = try XCTUnwrap(CapturePixelBuffer(cgImage: result.image))
            let expected = try XCTUnwrap(CapturePixelBuffer(cgImage: document))
            XCTAssertTrue(actual.bytes == expected.bytes, "\(direction)")
        }
    }

    func testCancelButtonRespondsWhileWorkerIsBusyAndNextCaptureIsIndependent() async throws {
        let measuring = isMeasuring
        let page = try ScrollPage(large: measuring)
        let button = ScrollControl()
        let states = OSAllocatedUnfairLock(initialState: [ScrollingCaptureState]())
        let requested = OSAllocatedUnfairLock(initialState: Optional<DispatchTime>.none)
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }

        let service = ScrollingCaptureService(
            preferencesStore: store, backend: backend, presentInteractiveUI: false, autoStepIntervalOverride: 0,
            onFrameProcessing: { @Sendable accepted in
                XCTAssertFalse(Thread.isMainThread)
                guard accepted == 1 else { return }
                let due = DispatchTime.now() + .milliseconds(measuring ? 1 : 0)
                let firstRun = requested.withLock { time in
                    if time != nil { return false }
                    time = due
                    return true
                }
                guard firstRun else { return }
                DispatchQueue.main.asyncAfter(deadline: due) { button.send(at: due) }
                // In regression mode hold the old operation through restart. In measurement mode let it compute.
                if !measuring { _ = release.wait(timeout: .now() + .seconds(2)) }
            }
        )
        button.onPress = { [weak service] in service?.cancelScrollingCapture() }
        do {
            _ = try await run(service, page: page) { state in states.withLock { $0.append(state) } }
            XCTFail("A cancelled capture must not publish a result.")
        } catch JiestError.captureCancelled {
            let returned = DispatchTime.now()
            let posted = try XCTUnwrap(requested.withLock { $0 })
            let latency = seconds(posted, returned)
            if measuring {
                try report("cancelInFrame", [
                    "cancelDispatchMs": button.maxLatency * 1000,
                    "cancelReturnMs": (latency - button.maxLatency) * 1000,
                    "cancelMs": latency * 1000
                ])
            }
            XCTAssertLessThan(latency, 0.35)
        }
        XCTAssertEqual(button.count, 1)
        XCTAssertFalse(service.isCapturing)
        let restarted = try await run(service, page: page)
        XCTAssertFalse(restarted.scrollingTimedOut)
        XCTAssertEqual(try page.errors(in: restarted.image).pixels, 0)
        XCTAssertFalse(service.isCapturing)
        XCTAssertEqual(states.withLock { $0 }, [
            .capturing(frameCount: 1, stitchedPixelHeight: page.frames[0].height,
                       maxHeight: max(500, page.expected.height), isManual: false),
            .cancelled
        ])
    }

    func testTimedOutThirdFrameKeepsExactlyTheFirstTwoFrames() async throws {
        let page = try ScrollPage()
        let expected = try ScrollPage(offsets: [0, 36])
        let states = OSAllocatedUnfairLock(initialState: [ScrollingCaptureState]())
        let service = ScrollingCaptureService(
            preferencesStore: store, backend: backend, presentInteractiveUI: false, autoStepIntervalOverride: 0,
            frameBudget: .milliseconds(500), onFrameProcessing: { @Sendable accepted in
                if accepted == 2 { Thread.sleep(forTimeInterval: 0.55) }
            }
        )
        let partial = try await run(service, page: page) { state in states.withLock { $0.append(state) } }
        XCTAssertTrue(partial.scrollingTimedOut)
        XCTAssertFalse(service.isCapturing)
        XCTAssertEqual(try expected.errors(in: partial.image).pixels, 0)
        XCTAssertEqual(states.withLock { $0 }, [
            .capturing(frameCount: 1, stitchedPixelHeight: 240, maxHeight: 500, isManual: false),
            .capturing(frameCount: 2, stitchedPixelHeight: 276, maxHeight: 500, isManual: false),
            .stitching, .completed
        ])
    }

    func testTimedOutFirstFrameDoesNotPublishAnEmptyImage() async throws {
        let page = try ScrollPage()
        let states = OSAllocatedUnfairLock(initialState: [ScrollingCaptureState]())
        let service = ScrollingCaptureService(
            preferencesStore: store, backend: backend, presentInteractiveUI: false,
            frameBudget: .milliseconds(20), onFrameProcessing: { @Sendable _ in Thread.sleep(forTimeInterval: 0.05) }
        )
        do {
            _ = try await run(service, page: page) { state in states.withLock { $0.append(state) } }
            XCTFail("Expected first-frame timeout")
        } catch JiestError.scrollingCaptureFailed {
            XCTAssertFalse(service.isCapturing)
            let events = states.withLock { $0 }
            XCTAssertFalse(events.contains(.completed))
            guard case .failed = events.last else { return XCTFail("Missing terminal failure") }
        }
    }
}
