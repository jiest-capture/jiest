@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation
import ImageIO
@preconcurrency import ScreenCaptureKit
import UniformTypeIdentifiers

/// Native `ScreenCaptureKit` + `AVAssetWriter` / `ImageIO` lightweight screen recorder (M4-8).
/// Captures any screen region to H.264 MP4 or animated GIF with zero third-party dependencies.
public actor ScreenRecordingService {
    private var activeStream: SCStream?
    private var streamOutput: RecordingStreamOutput?
    private var activeOutputURL: URL?
    private var activeConfig: RecordingConfig?
    private var state: RecordingState = .idle

    public init() {}

    public func currentState() -> RecordingState {
        state
    }

    public func startRecording(
        region: CGRect?,
        config: RecordingConfig,
        outputURL: URL,
        onStateChange: (@Sendable (RecordingState) -> Void)? = nil
    ) async throws {
        guard !state.isRecording else {
            throw JiestError.recordingFailed("A screen recording is already in progress.")
        }

        let shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        guard let display = shareable.displays.first else {
            throw JiestError.noDisplayAvailable
        }

        let filter = SCContentFilter(display: display, excludingWindows: [])
        let streamConfig = SCStreamConfiguration()
        streamConfig.showsCursor = config.showCursor
        streamConfig.pixelFormat = kCVPixelFormatType_32BGRA

        let effectiveFPS = config.format == .gif ? min(config.fps, 15) : config.fps
        streamConfig.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(max(1, effectiveFPS)))

        let targetRect: CGRect
        if let region, region.width >= 16, region.height >= 16 {
            streamConfig.sourceRect = region
            targetRect = region
        } else {
            targetRect = CGRect(x: 0, y: 0, width: display.width, height: display.height)
        }

        var pixelWidth = max(16, Int(targetRect.width.rounded()))
        var pixelHeight = max(16, Int(targetRect.height.rounded()))
        if let maxDim = config.quality.maxDimension {
            let longest = max(pixelWidth, pixelHeight)
            if longest > maxDim {
                let ratio = Double(maxDim) / Double(longest)
                pixelWidth = max(16, Int((Double(pixelWidth) * ratio).rounded()))
                pixelHeight = max(16, Int((Double(pixelHeight) * ratio).rounded()))
            }
        }
        // H.264 encoder requires even dimensions.
        pixelWidth = (pixelWidth / 2) * 2
        pixelHeight = (pixelHeight / 2) * 2
        streamConfig.width = pixelWidth
        streamConfig.height = pixelHeight

        let output = try RecordingStreamOutput(
            outputURL: outputURL,
            width: pixelWidth,
            height: pixelHeight,
            fps: effectiveFPS,
            format: config.format,
            onFrameRecorded: { startedAt, count in
                onStateChange?(.recording(
                    startedAt: startedAt,
                    frameCount: count,
                    elapsedSeconds: Date().timeIntervalSince(startedAt)
                ))
            }
        )

        let stream = SCStream(filter: filter, configuration: streamConfig, delegate: nil)
        let queue = DispatchQueue(label: "com.jiest.screen-recording.sample", qos: .userInitiated)
        try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
        try await stream.startCapture()

        let now = Date()
        self.activeStream = stream
        self.streamOutput = output
        self.activeOutputURL = outputURL
        self.activeConfig = config
        self.state = .recording(startedAt: now, frameCount: 0, elapsedSeconds: 0)
        onStateChange?(self.state)
    }

    public func stopRecording() async throws -> URL {
        guard let stream = activeStream, let output = streamOutput, let outputURL = activeOutputURL else {
            throw JiestError.recordingFailed("No active screen recording to stop.")
        }

        state = .finalizing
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

// MARK: - Internal Sample Buffer Writer (MP4 via AVAssetWriter / GIF via ImageIO)

private final class RecordingStreamOutput: NSObject, SCStreamOutput, @unchecked Sendable {
    private let outputURL: URL
    private let format: RecordingFormat
    private let fps: Int
    private let onFrameRecorded: @Sendable (Date, Int) -> Void

    private let lock = NSLock()
    private var startedAt = Date()
    private var frameCount = 0
    private var isStopped = false

    // MP4 writer state
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private var hasStartedSession = false

    // GIF writer state
    private var gifDestination: CGImageDestination?
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    init(
        outputURL: URL,
        width: Int,
        height: Int,
        fps: Int,
        format: RecordingFormat,
        onFrameRecorded: @escaping @Sendable (Date, Int) -> Void
    ) throws {
        self.outputURL = outputURL
        self.format = format
        self.fps = max(1, fps)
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
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: width,
                AVVideoHeightKey: height,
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
                    kCVPixelBufferHeightKey as String: height
                ]
            )
            guard writer.canAdd(input) else {
                throw JiestError.recordingFailed("AVAssetWriter cannot accept video input.")
            }
            writer.add(input)
            self.assetWriter = writer
            self.videoInput = input
            self.pixelBufferAdaptor = adaptor

        case .gif:
            guard let dest = CGImageDestinationCreateWithURL(
                outputURL as CFURL,
                UTType.gif.identifier as CFString,
                0,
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

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer) else { return }
        guard let imageBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }

        lock.lock()
        defer { lock.unlock() }
        guard !isStopped else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        if frameCount == 0 {
            startedAt = Date()
        }

        switch format {
        case .mp4:
            guard let writer = assetWriter, let input = videoInput, let adaptor = pixelBufferAdaptor else { return }
            if !hasStartedSession {
                guard writer.startWriting() else { return }
                writer.startSession(atSourceTime: pts)
                hasStartedSession = true
            }
            if input.isReadyForMoreMediaData {
                if adaptor.append(imageBuffer, withPresentationTime: pts) {
                    frameCount += 1
                    onFrameRecorded(startedAt, frameCount)
                }
            }

        case .gif:
            guard let dest = gifDestination else { return }
            let ciImage = CIImage(cvPixelBuffer: imageBuffer)
            if let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) {
                let delay = 1.0 / Double(fps)
                let frameProps: [CFString: Any] = [
                    kCGImagePropertyGIFDictionary: [
                        kCGImagePropertyGIFDelayTime: delay,
                        kCGImagePropertyGIFUnclampedDelayTime: delay
                    ]
                ]
                CGImageDestinationAddImage(dest, cgImage, frameProps as CFDictionary)
                frameCount += 1
                onFrameRecorded(startedAt, frameCount)
            }
        }
    }

    private func detachWritersForFinish() -> (AVAssetWriter?, AVAssetWriterInput?, CGImageDestination?, Bool) {
        lock.withLock {
            isStopped = true
            return (assetWriter, videoInput, gifDestination, hasStartedSession)
        }
    }

    func finish() async throws {
        let (localWriter, localInput, localGif, started) = detachWritersForFinish()

        switch format {
        case .mp4:
            guard let localWriter else { return }
            if started {
                localInput?.markAsFinished()
                await localWriter.finishWriting()
                if localWriter.status == .failed {
                    throw JiestError.recordingFailed(localWriter.error?.localizedDescription ?? "MP4 finalization failed.")
                }
            } else {
                localWriter.cancelWriting()
                throw JiestError.recordingFailed("No video frames were captured.")
            }

        case .gif:
            guard let localGif else { return }
            guard CGImageDestinationFinalize(localGif) else {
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
        pixelBufferAdaptor = nil
        gifDestination = nil
        lock.unlock()
    }
}
