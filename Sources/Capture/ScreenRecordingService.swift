import AppKit
import ApplicationServices
@preconcurrency import AVFoundation
import Carbon.HIToolbox
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
import QuartzCore
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

private struct ScreenDisplaySnapshot: Sendable {
    let displayID: CGDirectDisplayID
    let frame: CGRect
    let backingScaleFactor: CGFloat
}

/// Area capture reports Quartz global rectangles. Recording overlays and `NSScreen` matching use AppKit global rectangles.
internal enum RecordingRegionGeometry {
    static func appKitRecordingRegion(fromQuartzCaptureRect quartzRect: CGRect, primaryDisplayHeight: CGFloat) -> CGRect {
        CaptureCoordinateConverter.quartzToAppKit(rect: quartzRect, primaryDisplayHeight: primaryDisplayHeight)
    }

    /// Clips an AppKit global region to the display with the largest intersection area so the HUD
    /// border and `ScreenRecordingService`'s single-display `SCStream` capture the exact same rect.
    static func clippedAppKitRecordingRegion(
        appKitRegion: CGRect,
        displayFrames: [CGRect],
        minimumSide: CGFloat = 16
    ) -> CGRect? {
        let standardized = appKitRegion.standardized
        guard standardized.width >= minimumSide, standardized.height >= minimumSide else {
            return nil
        }
        guard !displayFrames.isEmpty else { return standardized }
        var bestIntersection: CGRect?
        var bestArea: CGFloat = 0
        for frame in displayFrames {
            let intersection = standardized.intersection(frame)
            if !intersection.isNull, intersection.width >= minimumSide, intersection.height >= minimumSide {
                let area = intersection.width * intersection.height
                if bestIntersection == nil || area > bestArea {
                    bestIntersection = intersection
                    bestArea = area
                }
            }
        }
        return bestIntersection ?? standardized
    }

    /// `appKitRegion` and `displayFrame` are both AppKit global (bottom-left origin).
    /// The returned rect is display-local, top-left origin, in points — the space `SCStreamConfiguration.sourceRect` expects.
    static func displayLocalSourceRect(appKitRegion: CGRect, displayFrame: CGRect, minimumSide: CGFloat = 16) -> CGRect? {
        let clipped = appKitRegion.standardized.intersection(displayFrame)
        guard !clipped.isNull, clipped.width >= minimumSide, clipped.height >= minimumSide else {
            return nil
        }
        return CGRect(
            x: clipped.minX - displayFrame.minX,
            y: displayFrame.maxY - clipped.maxY,
            width: clipped.width,
            height: clipped.height
        )
    }
}

/// Native `ScreenCaptureKit` + `AVAssetWriter` / `ImageIO` lightweight screen recorder (M4-8).
/// Supports multi-monitor matching, optional system audio, seamless pause/resume PTS offsetting,
/// and async backpressure-protected GIF encoding with 60s / 50MB guardrails.
public actor ScreenRecordingService {
    private var activeStream: SCStream?
    private var streamOutput: RecordingStreamOutput?
    private var inputOverlayController: RecordingInputOverlayController?
    private var activeOutputURL: URL?
    private var activeConfig: RecordingConfig?
    private var state: RecordingState = .idle
    private var isUsingHelperRecording: Bool = false
    private var helperPausedFlag: Bool = false
    private var helperStatusTask: Task<Void, Never>?

    public init() {}

    public func currentState() -> RecordingState {
        state
    }

    public func isPaused() -> Bool {
        if isUsingHelperRecording {
            return helperPausedFlag
        }
        return streamOutput?.isPaused ?? false
    }

    public func pauseRecording() async {
        if isUsingHelperRecording {
            helperPausedFlag = true
            _ = try? await HelperProcessSupervisor.shared.sendAsync(.recordingPause, timeoutSeconds: 3.0)
        } else {
            streamOutput?.pause()
        }
        if let overlay = inputOverlayController {
            await overlay.setPaused(true)
        }
    }

    public func resumeRecording() async {
        if isUsingHelperRecording {
            helperPausedFlag = false
            _ = try? await HelperProcessSupervisor.shared.sendAsync(.recordingResume, timeoutSeconds: 3.0)
        } else {
            streamOutput?.resume()
        }
        if let overlay = inputOverlayController {
            await overlay.setPaused(false)
        }
    }

    /// - Parameter region: AppKit global rectangle (origin at the bottom-left of the primary display).
    ///   Area-capture metadata is Quartz; convert it with `RecordingRegionGeometry.appKitRecordingRegion` before calling.
    public func startRecording(
        region: CGRect?,
        config: RecordingConfig,
        outputURL: URL,
        countdownSeconds: Int = 0,
        lockedWindowID: UInt32? = nil,
        onStateChange: (@Sendable (RecordingState) -> Void)? = nil
    ) async throws {
        guard !state.isRecording else {
            throw JiestError.recordingFailed("A screen recording is already in progress.")
        }

        if HelperProcessSupervisor.shared.isHelperAvailable {
            let targetScreenFrame = await MainActor.run { () -> CGRect? in
                if let region, region.width >= 16, region.height >= 16 {
                    return NSScreen.screens.max { lhs, rhs in
                        let a = lhs.frame.intersection(region)
                        let b = rhs.frame.intersection(region)
                        let areaA = a.isNull ? 0 : (a.width * a.height)
                        let areaB = b.isNull ? 0 : (b.width * b.height)
                        return areaA < areaB
                    }?.frame
                }
                let mouse = NSEvent.mouseLocation
                return (NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main)?.frame
            }

            if countdownSeconds > 0 {
                let shouldProceed = await RecordingPreCountdownOverlay.run(
                    seconds: countdownSeconds,
                    targetScreenFrame: targetScreenFrame
                )
                guard shouldProceed else {
                    throw JiestError.captureCancelled
                }
            }

            let req = HelperRecordingStartRequestDTO(
                regionAppKit: region.map(HelperRectDTO.init),
                outputPath: outputURL.path,
                format: config.format == .gif ? "gif" : "mp4",
                fps: config.fps,
                maxDimension: config.quality.maxDimension,
                showCursor: config.showCursor,
                captureSystemAudio: config.captureSystemAudio,
                maxDurationSeconds: config.maxDurationSeconds,
                lockedWindowID: lockedWindowID
            )
            let resp = try await HelperProcessSupervisor.shared.sendAsync(.recordingStart(req), timeoutSeconds: 10.0)
            guard resp.ok else {
                if resp.errorCode == "screen_recording_denied" {
                    throw JiestError.screenRecordingPermissionDenied
                }
                throw JiestError.recordingFailed(resp.errorMessage ?? "Failed to start recording in JiestHelper.")
            }

            let now = Date()
            self.isUsingHelperRecording = true
            self.helperPausedFlag = false
            self.activeOutputURL = outputURL
            self.activeConfig = config
            self.state = .recording(startedAt: now, frameCount: 0, elapsedSeconds: 0)

            if config.highlightClicks || config.showKeystrokes {
                let overlay = await MainActor.run { RecordingInputOverlayController() }
                await overlay.start(
                    highlightClicks: config.highlightClicks,
                    showKeystrokes: config.showKeystrokes,
                    region: region,
                    targetScreenFrame: targetScreenFrame
                )
                self.inputOverlayController = overlay
            }

            onStateChange?(self.state)
            self.helperStatusTask?.cancel()
            self.helperStatusTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    guard !Task.isCancelled, let self else { return }
                    let active = await self.isHelperRecordingActive()
                    guard active else { return }
                    if let statusResp = try? await HelperProcessSupervisor.shared.sendAsync(.recordingStatus, timeoutSeconds: 2.0),
                       statusResp.ok,
                       case .recordingStatus(let dto) = statusResp.payload,
                       dto.isRecording {
                        let nextState = RecordingState.recording(
                            startedAt: now,
                            frameCount: dto.frameCount,
                            elapsedSeconds: dto.elapsedSeconds
                        )
                        await self.updateHelperRecordingProgress(nextState, paused: dto.isPaused)
                        onStateChange?(nextState)
                    }
                }
            }
            return
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard !shareable.displays.isEmpty else {
            throw JiestError.noDisplayAvailable
        }

        let (snapshots, mouseLocation) = await MainActor.run { () -> ([ScreenDisplaySnapshot], CGPoint) in
            let list: [ScreenDisplaySnapshot] = NSScreen.screens.compactMap { screen in
                guard let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                    return nil
                }
                return ScreenDisplaySnapshot(
                    displayID: CGDirectDisplayID(num.uint32Value),
                    frame: screen.frame,
                    backingScaleFactor: max(1.0, screen.backingScaleFactor)
                )
            }
            return (list, NSEvent.mouseLocation)
        }

        // Resolve target display by maximum intersection with `region` (AppKit global coords) or active cursor screen.
        let selectedSnapshot: ScreenDisplaySnapshot?
        if let region, region.width >= 16, region.height >= 16 {
            selectedSnapshot = snapshots.max { lhs, rhs in
                let a = lhs.frame.intersection(region)
                let b = rhs.frame.intersection(region)
                let areaA = a.isNull ? 0 : (a.width * a.height)
                let areaB = b.isNull ? 0 : (b.width * b.height)
                return areaA < areaB
            }
        } else {
            selectedSnapshot = snapshots.first(where: { $0.frame.contains(mouseLocation) }) ?? snapshots.first
        }

        let display: SCDisplay
        if let targetID = selectedSnapshot?.displayID,
           let matched = shareable.displays.first(where: { $0.displayID == targetID }) {
            display = matched
        } else if let fallback = shareable.displays.first {
            display = fallback
        } else {
            throw JiestError.noDisplayAvailable
        }

        let lockedWindow = lockedWindowID.flatMap { id in
            shareable.windows.first { $0.windowID == id }
        }
        let filter: SCContentFilter
        if let lockedWindow {
            filter = SCContentFilter(desktopIndependentWindow: lockedWindow)
        } else {
            filter = SCContentFilter(display: display, excludingWindows: [])
        }
        let streamConfig = SCStreamConfiguration()
        streamConfig.showsCursor = config.showCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA
        streamConfig.colorSpaceName = CGColorSpace.sRGB
        streamConfig.preservesAspectRatio = false

        let effectiveFPS = config.format == .gif ? min(config.fps, 15) : config.fps
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, effectiveFPS)))

        let scaleFactor = selectedSnapshot?.backingScaleFactor ?? 2.0
        let targetPointSize: CGSize
        if let lockedWindow {
            targetPointSize = CGSize(width: lockedWindow.frame.width, height: lockedWindow.frame.height)
        } else if let region, region.width >= 16, region.height >= 16, let snap = selectedSnapshot,
           let sourceRect = RecordingRegionGeometry.displayLocalSourceRect(appKitRegion: region, displayFrame: snap.frame) {
            streamConfig.sourceRect = sourceRect
            targetPointSize = sourceRect.size
        } else {
            targetPointSize = CGSize(width: CGFloat(display.width), height: CGFloat(display.height))
        }

        var pixelWidth = max(16, Int((targetPointSize.width * scaleFactor).rounded()))
        var pixelHeight = max(16, Int((targetPointSize.height * scaleFactor).rounded()))
        if let maxDim = config.quality.maxDimension {
            let longest = max(pixelWidth, pixelHeight)
            if longest > maxDim {
                let ratio = Double(maxDim) / Double(longest)
                pixelWidth = max(16, Int((Double(pixelWidth) * ratio).rounded()))
                pixelHeight = max(16, Int((Double(pixelHeight) * ratio).rounded()))
            }
        }
        // H.264 encoder requires even dimensions.
        pixelWidth = max(16, (pixelWidth / 2) * 2)
        pixelHeight = max(16, (pixelHeight / 2) * 2)
        streamConfig.width = pixelWidth
        streamConfig.height = pixelHeight

        let captureAudio = (config.format == .mp4) && config.captureSystemAudio
        if captureAudio {
            streamConfig.capturesAudio = true
            streamConfig.sampleRate = 48_000
            streamConfig.channelCount = 2
        }

        let output = try RecordingStreamOutput(
            outputURL: outputURL,
            width: pixelWidth,
            height: pixelHeight,
            fps: effectiveFPS,
            format: config.format,
            captureSystemAudio: captureAudio,
            maxDurationSeconds: config.maxDurationSeconds,
            onFrameRecorded: { startedAt, count, elapsed in
                onStateChange?(.recording(
                    startedAt: startedAt,
                    frameCount: count,
                    elapsedSeconds: elapsed
                ))
            }
        )

        if countdownSeconds > 0 {
            let shouldProceed = await RecordingPreCountdownOverlay.run(
                seconds: countdownSeconds,
                targetScreenFrame: selectedSnapshot?.frame
            )
            guard shouldProceed else {
                throw JiestError.captureCancelled
            }
        }

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: nil)
        let videoQueue = DispatchQueue(label: "com.jiest.screen-recording.video", qos: .userInitiated)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: videoQueue)
        if captureAudio {
            let audioQueue = DispatchQueue(label: "com.jiest.screen-recording.audio", qos: .userInitiated)
            try? stream.addStreamOutput(output, type: .audio, sampleHandlerQueue: audioQueue)
        }
        try await stream.startCapture()

        let now = Date()
        self.activeStream = stream
        self.streamOutput = output
        self.activeOutputURL = outputURL
        self.activeConfig = config
        self.state = .recording(startedAt: now, frameCount: 0, elapsedSeconds: 0)

        if config.highlightClicks || config.showKeystrokes {
            let overlay = await MainActor.run { RecordingInputOverlayController() }
            await overlay.start(
                highlightClicks: config.highlightClicks,
                showKeystrokes: config.showKeystrokes,
                region: region,
                targetScreenFrame: selectedSnapshot?.frame
            )
            self.inputOverlayController = overlay
        }
        onStateChange?(self.state)
    }

    private func isHelperRecordingActive() -> Bool {
        isUsingHelperRecording && state.isRecording
    }

    private func updateHelperRecordingProgress(_ nextState: RecordingState, paused: Bool) {
        guard isUsingHelperRecording else { return }
        self.state = nextState
        self.helperPausedFlag = paused
    }

    public func stopRecording() async throws -> URL {
        if isUsingHelperRecording {
            guard let outputURL = activeOutputURL else {
                throw JiestError.recordingFailed("No active screen recording to stop.")
            }
            helperStatusTask?.cancel()
            helperStatusTask = nil
            state = .finalizing
            if let overlay = inputOverlayController {
                await overlay.stop()
                inputOverlayController = nil
            }
            let resp = try await HelperProcessSupervisor.shared.sendAsync(.recordingStop, timeoutSeconds: 30.0)
            isUsingHelperRecording = false
            helperPausedFlag = false
            activeOutputURL = nil
            activeConfig = nil
            guard resp.ok else {
                state = .idle
                throw JiestError.recordingFailed(resp.errorMessage ?? "Failed to finalize recording in JiestHelper.")
            }
            state = .completed(outputURL)
            return outputURL
        }

        guard let stream = activeStream, let output = streamOutput, let outputURL = activeOutputURL else {
            throw JiestError.recordingFailed("No active screen recording to stop.")
        }

        state = .finalizing
        if let overlay = inputOverlayController {
            await overlay.stop()
            inputOverlayController = nil
        }
        try? await stream.stopCapture()
        activeStream = nil
        streamOutput = nil
        activeOutputURL = nil
        activeConfig = nil

        try await output.finish()
        state = .completed(outputURL)
        return outputURL
    }

    public func cancelRecording() async {
        helperStatusTask?.cancel()
        helperStatusTask = nil
        if isUsingHelperRecording {
            isUsingHelperRecording = false
            helperPausedFlag = false
            if let overlay = inputOverlayController {
                await overlay.stop()
                inputOverlayController = nil
            }
            _ = try? await HelperProcessSupervisor.shared.sendAsync(.recordingCancel, timeoutSeconds: 5.0)
            activeOutputURL = nil
            activeConfig = nil
            state = .idle
            return
        }

        if let overlay = inputOverlayController {
            await overlay.stop()
            inputOverlayController = nil
        }
        if let stream = activeStream {
            try? await stream.stopCapture()
        }
        streamOutput?.cancel()
        if let url = activeOutputURL {
            try? FileManager.default.removeItem(at: url)
        }
        activeStream = nil
        streamOutput = nil
        activeOutputURL = nil
        activeConfig = nil
        state = .idle
    }
}

// MARK: - Recording Timeline & Monotonic PTS Tracker

/// Tracks pause/resume timestamp offsets and enforces strictly monotonic presentation timestamps
/// so `AVAssetWriter` never receives duplicate or regressed video/audio PTS values.
internal struct RecordingTimelineTracker: Sendable {
    let minimumFrameDuration: CMTime
    private(set) var isPaused = false
    private(set) var pauseStartedRawPTS: CMTime = .invalid
    private(set) var accumulatedPausedDuration: CMTime = .zero
    private(set) var needsPauseOffsetUpdate = false
    private(set) var lastRawVideoPTS: CMTime = .invalid
    private(set) var firstAdjustedPTS: CMTime = .invalid
    private(set) var lastAppendedVideoPTS: CMTime = .invalid
    private(set) var lastAppendedAudioPTS: CMTime = .invalid

    init(fps: Int) {
        self.minimumFrameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, fps)))
    }

    mutating func pause() {
        guard !isPaused else { return }
        isPaused = true
        pauseStartedRawPTS = lastRawVideoPTS.isValid ? lastRawVideoPTS : .invalid
    }

    mutating func resume() {
        guard isPaused else { return }
        isPaused = false
        needsPauseOffsetUpdate = true
    }

    mutating func nextVideoPTS(for rawPTS: CMTime) -> CMTime? {
        guard !isPaused, rawPTS.isValid else { return nil }
        lastRawVideoPTS = rawPTS

        if needsPauseOffsetUpdate {
            if pauseStartedRawPTS.isValid {
                let rawDelta = CMTimeSubtract(rawPTS, pauseStartedRawPTS)
                // Preserve at least one frame interval across pause/resume so adjustedPTS stays strictly monotonic.
                let effectiveDelta = CMTimeSubtract(rawDelta, minimumFrameDuration)
                if effectiveDelta.seconds > 0 {
                    accumulatedPausedDuration = CMTimeAdd(accumulatedPausedDuration, effectiveDelta)
                }
            }
            pauseStartedRawPTS = .invalid
            needsPauseOffsetUpdate = false
        }

        let adjustedPTS = CMTimeSubtract(rawPTS, accumulatedPausedDuration)
        if lastAppendedVideoPTS.isValid, CMTimeCompare(adjustedPTS, lastAppendedVideoPTS) <= 0 {
            return nil
        }
        if !firstAdjustedPTS.isValid {
            firstAdjustedPTS = adjustedPTS
        }
        return adjustedPTS
    }

    mutating func recordAppendedVideoPTS(_ adjustedPTS: CMTime) {
        lastAppendedVideoPTS = adjustedPTS
    }

    func nextAudioTiming(for rawAudioPTS: CMTime) -> (offset: CMTime, adjustedPTS: CMTime)? {
        guard !isPaused, !needsPauseOffsetUpdate, firstAdjustedPTS.isValid, rawAudioPTS.isValid else {
            return nil
        }
        let offset = accumulatedPausedDuration
        let adjustedPTS = offset == .zero ? rawAudioPTS : CMTimeSubtract(rawAudioPTS, offset)
        guard CMTimeCompare(adjustedPTS, firstAdjustedPTS) >= 0 else {
            return nil
        }
        if lastAppendedAudioPTS.isValid, CMTimeCompare(adjustedPTS, lastAppendedAudioPTS) <= 0 {
            return nil
        }
        return (offset, adjustedPTS)
    }

    mutating func recordAppendedAudioPTS(_ adjustedPTS: CMTime) {
        lastAppendedAudioPTS = adjustedPTS
    }
}

// MARK: - Internal Sample Buffer Writer (MP4 via AVAssetWriter / GIF via Async ImageIO)

private final class RecordingStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let outputURL: URL
    private let format: RecordingFormat
    private let fps: Int
    private let pixelWidth: Int
    private let pixelHeight: Int
    private let maxGIFDurationSeconds: TimeInterval
    private let gifFrameCapacity: Int
    private let maxGIFEstimatedBytes: Int = 50 * 1024 * 1024
    private let onFrameRecorded: @Sendable (Date, Int, TimeInterval) -> Void

    private let lock = NSLock()
    private var startedAt = Date()
    private var frameCount = 0
    private var isStopped = false

    // Pause / Resume PTS offset tracking
    private var timeline: RecordingTimelineTracker

    // MP4 writer state
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var audioInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var hasStartedSession = false
    private var lastWriteError: Error?

    // Async GIF writer state
    private var gifDestination: CGImageDestination?
    private let gifEncodeQueue = DispatchQueue(label: "com.jiest.screen-recording.gif.encode", qos: .utility)
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var isEncodingGIFFrame = false
    private var gifLimitReached = false
    private var gifEstimatedBytes = 0

    var isPaused: Bool {
        lock.withLock { timeline.isPaused }
    }

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        format: RecordingFormat,
        captureSystemAudio: Bool,
        maxDurationSeconds: Int,
        onFrameRecorded: @escaping @Sendable (Date, Int, TimeInterval) -> Void
    ) throws {
        self.outputURL = outputURL
        self.format = format
        let resolvedFPS = max(1, fps)
        let resolvedMaxGIF = TimeInterval(min(max(maxDurationSeconds, 5), 60))
        self.fps = resolvedFPS
        self.timeline = RecordingTimelineTracker(fps: resolvedFPS)
        self.pixelWidth = width
        self.pixelHeight = height
        self.maxGIFDurationSeconds = resolvedMaxGIF
        // ImageIO treats `count` as a hard capacity. 0 drops every frame and finalizes an unplayable GIF.
        self.gifFrameCapacity = max(1, resolvedFPS * Int(resolvedMaxGIF.rounded(.up)) + resolvedFPS)
        self.onFrameRecorded = onFrameRecorded
        super.init()

        try? FileManager.default.removeItem(at: outputURL)
        try FileManager.default.createDirectory(
            at: outputURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        switch format {
        case .mp4:
            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = true
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
                AVVideoColorPropertiesKey: [
                    AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
                    AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
                    AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2
                ],
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(2_000_000, width * height * 4),
                    AVVideoExpectedSourceFrameRateKey: self.fps
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                    kCVPixelBufferWidthKey as String: width,
                    kCVPixelBufferHeightKey as String: height,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
                    kCVPixelBufferCGImageCompatibilityKey as String: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
                ]
            )
            guard writer.canAdd(input) else {
                throw JiestError.recordingFailed("AVAssetWriter cannot accept video input.")
            }
            writer.add(input)

            if captureSystemAudio {
                let audioSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: 128_000
                ]
                let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
                aInput.expectsMediaDataInRealTime = true
                if writer.canAdd(aInput) {
                    writer.add(aInput)
                    self.audioInput = aInput
                }
            }

            self.assetWriter = writer
            self.videoInput = input
            self.pixelBufferAdaptor = adaptor

        case .gif:
            guard let dest = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                UTType.gif.identifier as CFString,
                gifFrameCapacity,
                nil
            ) else {
                throw JiestError.recordingFailed("Failed to initialize animated GIF destination.")
            }
            let fileProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]
            ]
            CGImageDestinationSetProperties(dest, fileProps as CFDictionary)
            self.gifDestination = dest
        }
    }

    func pause() {
        lock.withLock {
            guard !isStopped else { return }
            timeline.pause()
        }
    }

    func resume() {
        lock.withLock {
            guard !isStopped else { return }
            timeline.resume()
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }

        if type == .audio {
            handleAudioBuffer(sampleBuffer)
            return
        }
        guard type == .screen,
              Self.isCompleteScreenFrame(sampleBuffer),
              let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard rawPTS.isValid else { return }

        switch format {
        case .mp4:
            handleMP4VideoBuffer(imageBuffer, rawPTS: rawPTS)
        case .gif:
            handleGIFVideoBuffer(imageBuffer, rawPTS: rawPTS)
        }
    }

    private func handleMP4VideoBuffer(_ imageBuffer: CVPixelBuffer, rawPTS: CMTime) {
        let callbackData: (Date, Int, TimeInterval)? = lock.withLock {
            guard !isStopped else { return nil }
            guard let writer = assetWriter, let input = videoInput, let adaptor = pixelBufferAdaptor else {
                return nil
            }
            guard let adjustedPTS = timeline.nextVideoPTS(for: rawPTS) else {
                return nil
            }
            if !hasStartedSession {
                guard writer.startWriting() else {
                    lastWriteError = writer.error
                    return nil
                }
                writer.startSession(atSourceTime: adjustedPTS)
                hasStartedSession = true
                startedAt = Date()
            }
            guard writer.status == .writing else {
                if lastWriteError == nil { lastWriteError = writer.error }
                return nil
            }
            guard input.isReadyForMoreMediaData else { return nil }
            guard let copied = copyFrameForEncoding(imageBuffer) else { return nil }
            guard adaptor.append(copied, withPresentationTime: adjustedPTS) else {
                if lastWriteError == nil { lastWriteError = writer.error }
                return nil
            }
            timeline.recordAppendedVideoPTS(adjustedPTS)
            frameCount += 1
            let elapsed = max(0, CMTimeSubtract(adjustedPTS, timeline.firstAdjustedPTS).seconds)
            return (startedAt, frameCount, elapsed)
        }

        if let data = callbackData {
            onFrameRecorded(data.0, data.1, data.2)
        }
    }

    private func handleAudioBuffer(_ sampleBuffer: CMSampleBuffer) {
        lock.withLock {
            guard !isStopped, hasStartedSession,
                  let writer = assetWriter, writer.status == .writing,
                  let aInput = audioInput, aInput.isReadyForMoreMediaData else {
                return
            }
            let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard let timing = timeline.nextAudioTiming(for: rawPTS) else {
                return
            }
            let appended: Bool
            if timing.offset == .zero {
                appended = aInput.append(sampleBuffer)
            } else if let adjusted = Self.offsetAudioSampleBuffer(sampleBuffer, by: timing.offset) {
                appended = aInput.append(adjusted)
            } else {
                return
            }
            if appended {
                timeline.recordAppendedAudioPTS(timing.adjustedPTS)
            } else if lastWriteError == nil {
                lastWriteError = writer.error
            }
        }
    }

    private func handleGIFVideoBuffer(_ imageBuffer: CVPixelBuffer, rawPTS: CMTime) {
        let shouldEncode: (TimeInterval, Int)? = lock.withLock {
            guard !isStopped, !gifLimitReached, !isEncodingGIFFrame else {
                return nil
            }
            let hadFirstFrame = timeline.firstAdjustedPTS.isValid
            guard let adjustedPTS = timeline.nextVideoPTS(for: rawPTS) else {
                return nil
            }
            if !hadFirstFrame {
                startedAt = Date()
            }
            timeline.recordAppendedVideoPTS(adjustedPTS)
            let elapsed = max(0, CMTimeSubtract(adjustedPTS, timeline.firstAdjustedPTS).seconds)
            if elapsed >= maxGIFDurationSeconds || gifEstimatedBytes >= maxGIFEstimatedBytes || frameCount >= gifFrameCapacity {
                gifLimitReached = true
                return nil
            }
            isEncodingGIFFrame = true
            return (elapsed, fps)
        }

        guard let (elapsed, targetFPS) = shouldEncode else { return }
        // Copy pixels before returning. ScreenCaptureKit reclaims the IOSurface when this callback returns.
        guard let cgImage = cgImageForRecording(imageBuffer) else {
            lock.withLock { isEncodingGIFFrame = false }
            return
        }
        let delay = 1.0 / Double(targetFPS)

        gifEncodeQueue.async { [weak self] in
            guard let self else { return }
            let callbackData: (Date, Int, TimeInterval)? = self.lock.withLock {
                defer { self.isEncodingGIFFrame = false }
                guard !self.isStopped, let dest = self.gifDestination else { return nil }
                guard self.frameCount < self.gifFrameCapacity else {
                    self.gifLimitReached = true
                    return nil
                }
                let frameProps: [CFString: Any] = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFDelayTime: delay,
                        kCGImagePropertyGIFUnclampedDelayTime: delay
                    ]
                ]
                CGImageDestinationAddImage(dest, cgImage, frameProps as CFDictionary)
                self.frameCount += 1
                // Conservative estimate for LZW-compressed GIF frame size (~0.35 bytes/pixel).
                self.gifEstimatedBytes += max(4096, Int(Double(cgImage.width * cgImage.height) * 0.35))
                if self.gifEstimatedBytes >= self.maxGIFEstimatedBytes || self.frameCount >= self.gifFrameCapacity {
                    self.gifLimitReached = true
                }
                return (self.startedAt, self.frameCount, elapsed)
            }

            if let data = callbackData {
                self.onFrameRecorded(data.0, data.1, data.2)
            }
        }
    }

    private static func isCompleteScreenFrame(_ sampleBuffer: CMSampleBuffer) -> Bool {
        guard let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let attachments = attachmentsArray.first else {
            return false
        }
        let raw = attachments[.status]
        let code: Int
        if let number = raw as? NSNumber {
            code = number.intValue
        } else if let intValue = raw as? Int {
            code = intValue
        } else {
            return false
        }
        return SCFrameStatus(rawValue: code) == .complete
    }

    /// ScreenCaptureKit's IOSurface is only valid for the duration of the stream callback.
    /// The H.264 encoder reads the buffer asynchronously, so append a private copy.
    private func copyFrameForEncoding(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        guard let destination = makeEncodingPixelBuffer() else { return nil }
        if let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) {
            CVBufferSetAttachment(destination, kCVImageBufferCGColorSpaceKey, colorSpace, .shouldPropagate)
        }
        let srcW = CVPixelBufferGetWidth(source)
        let srcH = CVPixelBufferGetHeight(source)
        let dstW = CVPixelBufferGetWidth(destination)
        let dstH = CVPixelBufferGetHeight(destination)
        if srcW == dstW, srcH == dstH,
           CVPixelBufferGetPixelFormatType(source) == CVPixelBufferGetPixelFormatType(destination),
           CVPixelBufferGetPlaneCount(source) == 0,
           copyChunkyPixels(from: source, to: destination) {
            return destination
        }
        let image = CIImage(cvPixelBuffer: source)
        let extent = image.extent
        guard !extent.isInfinite, !extent.isNull, extent.width > 0, extent.height > 0 else { return nil }
        let scaled = image.transformed(by: CGAffineTransform(
            scaleX: CGFloat(dstW) / extent.width,
            y: CGFloat(dstH) / extent.height
        ))
        ciContext.render(
            scaled,
            to: destination,
            bounds: CGRect(x: 0, y: 0, width: CGFloat(dstW), height: CGFloat(dstH)),
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        return destination
    }

    private func makeEncodingPixelBuffer() -> CVPixelBuffer? {
        if let pool = pixelBufferAdaptor?.pixelBufferPool {
            var pooled: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled) == kCVReturnSuccess, let pooled {
                return pooled
            }
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: pixelWidth,
            kCVPixelBufferHeightKey as String: pixelHeight,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any],
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true
        ]
        var created: CVPixelBuffer?
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            pixelWidth,
            pixelHeight,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &created
        ) == kCVReturnSuccess else {
            return nil
        }
        return created
    }

    private func copyChunkyPixels(from source: CVPixelBuffer, to destination: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else { return false }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }
        guard CVPixelBufferLockBaseAddress(destination, []) == kCVReturnSuccess,
              let srcBase = CVPixelBufferGetBaseAddress(source),
              let dstBase = CVPixelBufferGetBaseAddress(destination) else {
            return false
        }
        defer { CVPixelBufferUnlockBaseAddress(destination, []) }
        let height = CVPixelBufferGetHeight(source)
        let srcRow = CVPixelBufferGetBytesPerRow(source)
        let dstRow = CVPixelBufferGetBytesPerRow(destination)
        let rowBytes = min(CVPixelBufferGetWidth(source) * 4, min(srcRow, dstRow))
        guard rowBytes > 0 else { return false }
        for row in 0..<height {
            memcpy(dstBase.advanced(by: row * dstRow), srcBase.advanced(by: row * srcRow), rowBytes)
        }
        return true
    }

    private func cgImageForRecording(_ imageBuffer: CVPixelBuffer) -> CGImage? {
        let ciImage = CIImage(cvPixelBuffer: imageBuffer)
        let extent = ciImage.extent
        guard !extent.isInfinite, !extent.isNull, extent.width > 1, extent.height > 1 else { return nil }
        return ciContext.createCGImage(ciImage, from: extent)
    }

    private static func offsetAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer, by offset: CMTime) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: 0, arrayToFill: nil, entriesNeededOut: &count) == noErr,
              count > 0 else {
            return nil
        }
        var timingInfos = Array(repeating: CMSampleTimingInfo(), count: count)
        guard CMSampleBufferGetSampleTimingInfoArray(sampleBuffer, entryCount: count, arrayToFill: &timingInfos, entriesNeededOut: &count) == noErr else {
            return nil
        }
        for i in 0..<timingInfos.count {
            timingInfos[i].presentationTimeStamp = CMTimeSubtract(timingInfos[i].presentationTimeStamp, offset)
            if timingInfos[i].decodeTimeStamp.isValid {
                timingInfos[i].decodeTimeStamp = CMTimeSubtract(timingInfos[i].decodeTimeStamp, offset)
            }
        }
        var outBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sampleBuffer,
            sampleTimingEntryCount: count,
            sampleTimingArray: &timingInfos,
            sampleBufferOut: &outBuffer
        ) == noErr else {
            return nil
        }
        return outBuffer
    }

    private func detachWritersForFinish() -> (AVAssetWriter?, AVAssetWriterInput?, AVAssetWriterInput?, CGImageDestination?, Bool, Int, Error?) {
        lock.withLock {
            isStopped = true
            return (assetWriter, videoInput, audioInput, gifDestination, hasStartedSession, frameCount, lastWriteError)
        }
    }

    func finish() async throws {
        // Wait for any in-flight async GIF frame to finish before finalizing destination.
        if format == .gif {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                gifEncodeQueue.async {
                    continuation.resume()
                }
            }
        }

        let (localWriter, localVideoInput, localAudioInput, localGif, started, recordedFrames, writeError) = detachWritersForFinish()

        switch format {
        case .mp4:
            guard let localWriter else { return }
            if started, recordedFrames > 0 {
                localVideoInput?.markAsFinished()
                localAudioInput?.markAsFinished()
                await localWriter.finishWriting()
                if localWriter.status != .completed {
                    let reason = localWriter.error?.localizedDescription
                        ?? writeError?.localizedDescription
                        ?? "MP4 finalization failed."
                    try? FileManager.default.removeItem(at: outputURL)
                    throw JiestError.recordingFailed(reason)
                }
            } else {
                localWriter.cancelWriting()
                try? FileManager.default.removeItem(at: outputURL)
                let reason = writeError?.localizedDescription ?? "No video frames were captured."
                throw JiestError.recordingFailed(reason)
            }

        case .gif:
            guard let localGif, recordedFrames > 0, CGImageDestinationFinalize(localGif) else {
                try? FileManager.default.removeItem(at: outputURL)
                throw JiestError.recordingFailed("Animated GIF finalization failed.")
            }
        }
    }

    func cancel() {
        lock.lock()
        isStopped = true
        assetWriter?.cancelWriting()
        assetWriter = nil
        videoInput = nil
        audioInput = nil
        pixelBufferAdaptor = nil
        gifDestination = nil
        lock.unlock()
    }
}


// MARK: - Recording Click Ripple & Keystroke OSD Overlays

/// Manages non-intercepting global/local click ripples (`highlightClicks`) and
/// password-safe keystroke OSD pills (`showKeystrokes`) during active screen recording.
@MainActor
internal final class RecordingInputOverlayController {
    private var highlightClicks: Bool = false
    private var showKeystrokes: Bool = false
    private var recordingRegion: CGRect?
    private var targetScreenFrame: CGRect?
    private var isPaused: Bool = false
    private var isActive: Bool = false

    private var globalClickMonitor: Any?
    private var localClickMonitor: Any?
    private var globalKeyMonitor: Any?
    private var localKeyMonitor: Any?

    private var activeRippleWindows: [NSWindow] = []
    private var keystrokePanel: NSPanel?
    private var keystrokeView: RecordingKeystrokeOSDView?
    private var keystrokeFadeTask: Task<Void, Never>?

    func start(
        highlightClicks: Bool,
        showKeystrokes: Bool,
        region: CGRect?,
        targetScreenFrame: CGRect?
    ) {
        stop()
        self.highlightClicks = highlightClicks
        self.showKeystrokes = showKeystrokes
        self.recordingRegion = region
        self.targetScreenFrame = targetScreenFrame
        self.isPaused = false
        self.isActive = true

        guard !CaptureRuntimeEnvironment.isUnitTestHost else { return }

        if highlightClicks {
            let clickMask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clickMask) { [weak self] event in
                let eventType = event.type
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleClick(type: eventType, at: NSEvent.mouseLocation)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleClick(type: eventType, at: NSEvent.mouseLocation)
                    }
                }
            }
            localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clickMask) { [weak self] event in
                let eventType = event.type
                let location = NSEvent.mouseLocation
                self?.handleClick(type: eventType, at: location)
                return event
            }
        }

        if showKeystrokes {
            globalKeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                let keyCode = event.keyCode
                let chars = event.charactersIgnoringModifiers
                let flags = event.modifierFlags
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.handleKeyDown(keyCode: keyCode, charactersIgnoringModifiers: chars, modifierFlags: flags)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.handleKeyDown(keyCode: keyCode, charactersIgnoringModifiers: chars, modifierFlags: flags)
                    }
                }
            }
            localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] event in
                self?.handleKeyDown(
                    keyCode: event.keyCode,
                    charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                    modifierFlags: event.modifierFlags
                )
                return event
            }
        }
    }

    func setPaused(_ paused: Bool) {
        isPaused = paused
        if paused {
            hideKeystrokeOSD()
        }
    }

    func stop() {
        isActive = false
        isPaused = false
        if let globalClickMonitor {
            NSEvent.removeMonitor(globalClickMonitor)
            self.globalClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
        if let globalKeyMonitor {
            NSEvent.removeMonitor(globalKeyMonitor)
            self.globalKeyMonitor = nil
        }
        if let localKeyMonitor {
            NSEvent.removeMonitor(localKeyMonitor)
            self.localKeyMonitor = nil
        }
        for window in activeRippleWindows {
            window.orderOut(nil)
            window.close()
        }
        activeRippleWindows.removeAll()
        keystrokeFadeTask?.cancel()
        keystrokeFadeTask = nil
        keystrokePanel?.orderOut(nil)
        keystrokePanel?.close()
        keystrokePanel = nil
        keystrokeView = nil
    }

    private func handleClick(type: NSEvent.EventType, at screenPoint: NSPoint) {
        guard isActive, !isPaused, highlightClicks else { return }
        if let region = recordingRegion, region.width >= 16, region.height >= 16 {
            guard region.insetBy(dx: -48, dy: -48).contains(screenPoint) else { return }
        } else if let screenFrame = targetScreenFrame {
            guard screenFrame.contains(screenPoint) else { return }
        }

        let isSecondary = (type == .rightMouseDown)
        showClickRipple(at: screenPoint, isSecondary: isSecondary)
    }

    private func showClickRipple(at point: NSPoint, isSecondary: Bool) {
        let diameter: CGFloat = 88
        let frame = NSRect(
            x: point.x - diameter / 2,
            y: point.y - diameter / 2,
            width: diameter,
            height: diameter
        )
        let window = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        window.level = .screenSaver
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.isReleasedWhenClosed = false
        window.sharingType = .readOnly

        let rippleView = RecordingClickRippleView(frame: NSRect(origin: .zero, size: frame.size))
        window.contentView = rippleView
        window.orderFrontRegardless()
        activeRippleWindows.append(window)
        rippleView.animateRipple(isSecondary: isSecondary)

        Task { @MainActor [weak self, weak window] in
            try? await Task.sleep(for: .milliseconds(420))
            guard let window else { return }
            window.orderOut(nil)
            window.close()
            self?.activeRippleWindows.removeAll { $0 === window }
        }
    }

    private func handleKeyDown(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) {
        guard isActive, !isPaused, showKeystrokes else { return }
        guard !Self.isPasswordInputFocused() else { return }
        guard let text = Self.formatKeystroke(
            keyCode: keyCode,
            charactersIgnoringModifiers: charactersIgnoringModifiers,
            modifierFlags: modifierFlags
        ) else {
            return
        }
        showKeystrokeText(text)
    }

    /// Returns `true` when Secure Event Input is active or the Accessibility focused element
    /// is a secure/password text field, ensuring passwords are never echoed on screen.
    internal static func isPasswordInputFocused() -> Bool {
        if IsSecureEventInputEnabled() {
            return true
        }
        if HelperProcessSupervisor.shared.isHelperAvailable {
            if let resp = HelperProcessSupervisor.shared.sendSync(.isPasswordInputFocused, timeoutSeconds: 0.4),
               resp.ok,
               case .bool(let focused) = resp.payload {
                return focused
            }
            return false
        }
        guard AXIsProcessTrusted() else { return false }
        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedObj) == .success,
              let focused = focusedObj,
              CFGetTypeID(focused) == AXUIElementGetTypeID() else {
            return false
        }
        let element = unsafeDowncast(focused, to: AXUIElement.self)
        var subroleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleObj) == .success,
           let subrole = subroleObj as? String,
           subrole == (kAXSecureTextFieldSubrole as String) {
            return true
        }
        var roleObj: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleObj) == .success,
           let role = roleObj as? String,
           role.localizedCaseInsensitiveContains("secure") {
            return true
        }
        return false
    }

    internal static func formatKeystroke(
        keyCode: UInt16,
        charactersIgnoringModifiers: String?,
        modifierFlags: NSEvent.ModifierFlags
    ) -> String? {
        let flags = modifierFlags.intersection(.deviceIndependentFlagsMask)
        var parts: [String] = []
        if flags.contains(.control) { parts.append("⌃") }
        if flags.contains(.option) { parts.append("⌥") }
        if flags.contains(.shift) { parts.append("⇧") }
        if flags.contains(.command) { parts.append("⌘") }

        let keyLabel: String?
        switch Int(keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter: keyLabel = "↩"
        case kVK_Tab: keyLabel = "⇥"
        case kVK_Space: keyLabel = "␣"
        case kVK_Delete: keyLabel = "⌫"
        case kVK_ForwardDelete: keyLabel = "⌦"
        case kVK_Escape: keyLabel = "⎋"
        case kVK_LeftArrow: keyLabel = "←"
        case kVK_RightArrow: keyLabel = "→"
        case kVK_UpArrow: keyLabel = "↑"
        case kVK_DownArrow: keyLabel = "↓"
        case kVK_Home: keyLabel = "↖"
        case kVK_End: keyLabel = "↘"
        case kVK_PageUp: keyLabel = "⇞"
        case kVK_PageDown: keyLabel = "⇟"
        case kVK_F1: keyLabel = "F1"
        case kVK_F2: keyLabel = "F2"
        case kVK_F3: keyLabel = "F3"
        case kVK_F4: keyLabel = "F4"
        case kVK_F5: keyLabel = "F5"
        case kVK_F6: keyLabel = "F6"
        case kVK_F7: keyLabel = "F7"
        case kVK_F8: keyLabel = "F8"
        case kVK_F9: keyLabel = "F9"
        case kVK_F10: keyLabel = "F10"
        case kVK_F11: keyLabel = "F11"
        case kVK_F12: keyLabel = "F12"
        default:
            if let raw = charactersIgnoringModifiers?.trimmingCharacters(in: .controlCharacters),
               !raw.isEmpty {
                keyLabel = raw.uppercased()
            } else {
                keyLabel = nil
            }
        }

        guard let keyLabel else { return nil }
        parts.append(keyLabel)
        return parts.joined(separator: " ")
    }

    private func showKeystrokeText(_ text: String) {
        let size = RecordingKeystrokeOSDView.measureSize(for: text)
        let anchorFrame = resolvedOSDAnchorFrame()
        let origin = NSPoint(
            x: max(anchorFrame.minX + 12, min(anchorFrame.midX - size.width / 2, anchorFrame.maxX - size.width - 12)),
            y: anchorFrame.minY + 36
        )
        let panelFrame = NSRect(origin: origin, size: size)

        if keystrokePanel == nil {
            let panel = NSPanel(
                contentRect: panelFrame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.level = .screenSaver
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.isReleasedWhenClosed = false
            panel.sharingType = .readOnly

            let view = RecordingKeystrokeOSDView(frame: NSRect(origin: .zero, size: size))
            panel.contentView = view
            self.keystrokePanel = panel
            self.keystrokeView = view
        }

        keystrokePanel?.setFrame(panelFrame, display: true)
        keystrokeView?.frame = NSRect(origin: .zero, size: size)
        keystrokeView?.text = text
        keystrokePanel?.alphaValue = 1.0
        keystrokePanel?.orderFrontRegardless()

        keystrokeFadeTask?.cancel()
        keystrokeFadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1400))
            guard let self, !Task.isCancelled else { return }
            self.hideKeystrokeOSD()
        }
    }

    private func hideKeystrokeOSD() {
        keystrokeFadeTask?.cancel()
        keystrokeFadeTask = nil
        keystrokePanel?.orderOut(nil)
    }

    private func resolvedOSDAnchorFrame() -> CGRect {
        if let region = recordingRegion, region.width >= 140, region.height >= 90 {
            return region
        }
        if let target = targetScreenFrame {
            if let matched = NSScreen.screens.first(where: { $0.frame == target }) {
                return matched.visibleFrame
            }
            return target
        }
        return NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
    }
}

@MainActor
private final class RecordingClickRippleView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.clear.cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func animateRipple(isSecondary: Bool) {
        guard let rootLayer = self.layer else { return }
        let ring = CAShapeLayer()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let maxRadius: CGFloat = min(bounds.width, bounds.height) * 0.42
        let path = CGPath(
            ellipseIn: CGRect(
                x: center.x - maxRadius,
                y: center.y - maxRadius,
                width: maxRadius * 2,
                height: maxRadius * 2
            ),
            transform: nil
        )
        ring.path = path
        ring.frame = bounds
        ring.fillColor = (isSecondary ? NSColor.systemOrange : NSColor.systemBlue).withAlphaComponent(0.18).cgColor
        ring.strokeColor = (isSecondary ? NSColor.systemOrange : NSColor.systemBlue).withAlphaComponent(0.92).cgColor
        ring.lineWidth = 3.0
        ring.opacity = 0
        rootLayer.addSublayer(ring)

        let scaleAnim = CABasicAnimation(keyPath: "transform.scale")
        scaleAnim.fromValue = 0.22
        scaleAnim.toValue = 1.0

        let opacityAnim = CABasicAnimation(keyPath: "opacity")
        opacityAnim.fromValue = 0.92
        opacityAnim.toValue = 0.0

        let group = CAAnimationGroup()
        group.animations = [scaleAnim, opacityAnim]
        group.duration = 0.38
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.isRemovedOnCompletion = false
        group.fillMode = .forwards
        ring.add(group, forKey: "clickRipple")
    }
}

@MainActor
private final class RecordingKeystrokeOSDView: NSView {
    var text: String = "" {
        didSet { needsDisplay = true }
    }

    static func measureSize(for text: String) -> NSSize {
        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .semibold)
        ]
        let measured = NSAttributedString(string: text, attributes: attrs).size()
        return NSSize(width: max(68, ceil(measured.width) + 32), height: max(42, ceil(measured.height) + 18))
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)
        let rect = bounds.insetBy(dx: 1.5, dy: 1.5)
        let path = CGPath(roundedRect: rect, cornerWidth: 12, cornerHeight: 12, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.86).cgColor)
        ctx.addPath(path)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.24).cgColor)
        ctx.setLineWidth(1.0)
        ctx.addPath(path)
        ctx.strokePath()
        ctx.restoreGState()

        let attrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: 18, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrStr.size()
        attrStr.draw(at: NSPoint(x: (bounds.width - textSize.width) / 2, y: (bounds.height - textSize.height) / 2))
    }
}

// MARK: - Pre-Recording 3-2-1 Countdown Overlay

/// Non-captured (`sharingType = .none`) centered countdown overlay shown before recording starts.
@MainActor
internal final class RecordingPreCountdownOverlay {
    private let panel: NSPanel
    private let view: RecordingPreCountdownView
    private let escapeMonitor = EscapeKeyMonitor()
    private var cancelled: Bool = false

    private init(totalSeconds: Int, targetScreenFrame: CGRect?) {
        let size = NSSize(width: 196, height: 196)
        let visible: CGRect
        if let targetScreenFrame,
           let matched = NSScreen.screens.first(where: { $0.frame == targetScreenFrame }) {
            visible = matched.visibleFrame
        } else {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
                ?? NSScreen.main
                ?? NSScreen.screens.first
            visible = screen?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        }

        let origin = NSPoint(
            x: visible.midX - size.width / 2,
            y: visible.midY - size.height / 2
        )
        let p = NSPanel(
            contentRect: NSRect(origin: origin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.level = .screenSaver
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.ignoresMouseEvents = true
        p.isReleasedWhenClosed = false
        p.sharingType = .none

        let countdownView = RecordingPreCountdownView(
            frame: NSRect(origin: .zero, size: size),
            totalSeconds: max(1, totalSeconds)
        )
        p.contentView = countdownView
        self.panel = p
        self.view = countdownView
    }

    /// Runs a 3-2-1 countdown on the target display. Returns `false` if cancelled via `Esc` or `Cmd+.`.
    static func run(seconds: Int = 3, targetScreenFrame: CGRect?) async -> Bool {
        let total = max(1, min(10, seconds))
        if CaptureRuntimeEnvironment.isUnitTestHost {
            return true
        }

        let overlay = RecordingPreCountdownOverlay(totalSeconds: total, targetScreenFrame: targetScreenFrame)
        overlay.escapeMonitor.start { [weak overlay] in
            overlay?.cancelled = true
        }
        overlay.panel.orderFrontRegardless()

        defer {
            overlay.escapeMonitor.stop()
            overlay.panel.orderOut(nil)
            overlay.panel.close()
        }

        for remaining in stride(from: total, through: 1, by: -1) {
            if overlay.cancelled || Task.isCancelled {
                return false
            }
            overlay.view.remainingSeconds = remaining
            overlay.view.needsDisplay = true

            var elapsedMs = 0
            while elapsedMs < 1000 {
                if overlay.cancelled || Task.isCancelled {
                    return false
                }
                try? await Task.sleep(for: .milliseconds(50))
                elapsedMs += 50
            }
        }

        if overlay.cancelled || Task.isCancelled {
            return false
        }
        overlay.panel.orderOut(nil)
        try? await Task.sleep(for: .milliseconds(40))
        return true
    }
}

@MainActor
private final class RecordingPreCountdownView: NSView {
    let totalSeconds: Int
    var remainingSeconds: Int

    init(frame: NSRect, totalSeconds: Int) {
        self.totalSeconds = max(1, totalSeconds)
        self.remainingSeconds = max(1, totalSeconds)
        super.init(frame: frame)
        self.wantsLayer = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.clear(bounds)

        let cardRect = bounds.insetBy(dx: 4, dy: 4)
        let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 28, cornerHeight: 28, transform: nil)

        ctx.saveGState()
        ctx.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 0.86).cgColor)
        ctx.addPath(cardPath)
        ctx.fillPath()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.2).cgColor)
        ctx.setLineWidth(1.2)
        ctx.addPath(cardPath)
        ctx.strokePath()
        ctx.restoreGState()

        // Progress ring
        let center = CGPoint(x: bounds.midX, y: bounds.midY + 14)
        let radius: CGFloat = 46
        ctx.saveGState()
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.16).cgColor)
        ctx.setLineWidth(5.0)
        ctx.addArc(center: center, radius: radius, startAngle: 0, endAngle: .pi * 2, clockwise: false)
        ctx.strokePath()

        let fraction = CGFloat(max(0, remainingSeconds)) / CGFloat(totalSeconds)
        let startAngle = CGFloat.pi / 2
        let endAngle = startAngle - fraction * CGFloat.pi * 2
        ctx.setStrokeColor(NSColor.systemRed.cgColor)
        ctx.setLineWidth(5.2)
        ctx.setLineCap(.round)
        ctx.addArc(center: center, radius: radius, startAngle: startAngle, endAngle: endAngle, clockwise: true)
        ctx.strokePath()
        ctx.restoreGState()

        // Digit
        let digitAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 48, weight: .bold),
            .foregroundColor: NSColor.white
        ]
        let digit = NSAttributedString(string: "\(max(0, remainingSeconds))", attributes: digitAttrs)
        let digitSize = digit.size()
        digit.draw(at: NSPoint(x: center.x - digitSize.width / 2, y: center.y - digitSize.height / 2))

        // Caption & Esc hint
        let captionAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .semibold),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92)
        ]
        let caption = NSAttributedString(string: L10n.tr("recording.countdown.starting"), attributes: captionAttrs)
        let captionSize = caption.size()
        caption.draw(at: NSPoint(x: (bounds.width - captionSize.width) / 2, y: 34))

        let hintAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 10.5, weight: .regular),
            .foregroundColor: NSColor.white.withAlphaComponent(0.65)
        ]
        let hint = NSAttributedString(string: L10n.tr("recording.countdown.esc_cancel"), attributes: hintAttrs)
        let hintSize = hint.size()
        hint.draw(at: NSPoint(x: (bounds.width - hintSize.width) / 2, y: 16))
    }
}
