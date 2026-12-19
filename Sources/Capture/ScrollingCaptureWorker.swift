import CoreGraphics
import Foundation

/// One serial executor per capture. Only complete snapshots cross back to the UI.
actor ScrollingCaptureWorker {
    #if DEBUG && !JIEST_OPTIMIZED_TESTS
    static let defaultFrameBudget: Duration = .seconds(5)
    #else
    static let defaultFrameBudget: Duration = .seconds(1)
    #endif

    struct Frame: Sendable {
        let stitcher: ScrollingImageStitcher
        let outcome: ScrollingStitchStepResult
        let elapsed: Duration
    }

    func append(
        _ image: CGImage,
        to previous: ScrollingImageStitcher,
        horizontal: Bool,
        deadline: ContinuousClock.Instant,
        onFrameProcessing: (@Sendable (Int) -> Void)?
    ) throws -> Frame {
        try Task.checkCancellation()
        let started = ContinuousClock.now
        onFrameProcessing?(previous.frameCount)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ScrollingStitchError.timedOut }
        var candidate = previous
        let input: CGImage
        if horizontal {
            guard let rotated = CaptureImageTransform.rotated90Clockwise(image) else {
                throw JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_stitch_failed"))
            }
            input = rotated
        } else {
            input = image
        }
        let outcome = try candidate.append(frame: input, deadline: deadline)
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw ScrollingStitchError.timedOut }
        return Frame(stitcher: candidate, outcome: outcome, elapsed: started.duration(to: .now))
    }

    func undo(_ previous: ScrollingImageStitcher) throws -> ScrollingImageStitcher {
        try Task.checkCancellation()
        var candidate = previous
        candidate.undoLastAcceptedFrame()
        try Task.checkCancellation()
        return candidate
    }

    func preview(_ snapshot: ScrollingImageStitcher) throws -> CGImage? {
        try Task.checkCancellation()
        return try snapshot.buildPreview(maxDimension: 260, deadline: .now.advanced(by: .milliseconds(100)))
    }

    func assemble(
        _ snapshot: ScrollingImageStitcher, horizontal: Bool, deadline: ContinuousClock.Instant
    ) throws -> CGImage {
        try Task.checkCancellation()
        guard let image = try snapshot.buildStitchedImage(deadline: deadline) else {
            throw JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_stitch_failed"))
        }
        try Task.checkCancellation()
        guard horizontal else { return image }
        guard let restored = CaptureImageTransform.rotated90CounterClockwise(image) else {
            throw JiestError.scrollingCaptureFailed(L10n.tr("error.scrolling_stitch_failed"))
        }
        try Task.checkCancellation()
        return restored
    }
}

/// Race one cancellable operation against controls and a deadline. A late backend reply cannot resume it twice.
@MainActor
final class ScrollingCaptureStep<Value: Sendable> {
    private var continuation: CheckedContinuation<Value, Error>?
    private var work: Task<Void, Never>?
    private var timer: Task<Void, Never>?

    func run(
        deadline: ContinuousClock.Instant?,
        operation: @escaping @MainActor () async throws -> Value
    ) async throws -> Value {
        try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            work = Task { [weak self] in
                do {
                    try Task.checkCancellation()
                    let output = try await operation()
                    self?.complete(.success(output))
                } catch {
                    self?.complete(.failure(error))
                }
            }
            if let deadline {
                timer = Task { [weak self] in
                    do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                    self?.complete(.failure(ScrollingStitchError.timedOut))
                }
            }
        }
    }

    func cancel() {
        complete(.failure(CancellationError()))
    }

    private func complete(_ result: Result<Value, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timer?.cancel()
        work?.cancel()
        continuation.resume(with: result)
    }
}
