import AppKit
import XCTest
@testable import Jiest

private actor RecordingHelperDouble: RecordingTransport {
    enum Scenario {
        case normal, missingBeforeStart, lostDuringRecording, disconnected, wrongSession, writeFailure
        case beginTimeout, wrongBeginSession, confirmTimeout, gifLimit
    }

    let scenario: Scenario
    var session: UUID?
    var url: URL?
    var paused = false
    var stops = 0
    var discards = 0
    var confirmations = 0

    init(_ scenario: Scenario) { self.scenario = scenario }

    func sendRecordingCommand(_ command: HelperIPCCommand, timeoutSeconds: TimeInterval) async throws -> HelperIPCResponse {
        func reply(_ payload: HelperIPCPayload) -> HelperIPCResponse {
            HelperIPCResponse(id: "test", ok: true, payload: payload)
        }
        func status(_ id: UUID, interruption: RecordingInterruption? = nil) -> HelperIPCResponse {
            reply(.recordingStatus(HelperRecordingStatusDTO(
                sessionID: id, interruption: interruption,
                isRecording: interruption == nil, isPaused: paused, frameCount: 10, elapsedSeconds: 2
            )))
        }
        switch command {
        case .recordingBegin(let request):
            if scenario == .missingBeforeStart {
                return HelperIPCResponse(id: "test", ok: false, errorCode: "recording_target_lost")
            }
            session = request.sessionID
            url = URL(fileURLWithPath: request.outputPath)
            if scenario == .beginTimeout { throw URLError(.timedOut) }
            return status(scenario == .wrongBeginSession ? UUID() : request.sessionID)
        case .recordingConfirm(let id) where id == session:
            confirmations += 1
            if let url { try Data("frames".utf8).write(to: url) }
            if scenario == .confirmTimeout { throw URLError(.timedOut) }
            return status(id)
        case .recordingStatus(let id):
            if scenario == .disconnected { throw CocoaError(.fileReadUnknown) }
            if scenario == .gifLimit { return status(id, interruption: .gifLimit) }
            return status(id, interruption: scenario == .lostDuringRecording ? .targetLost : nil)
        case .recordingPause(let id):
            paused = true
            return status(id)
        case .recordingResume(let id):
            paused = false
            return status(id)
        case .recordingCancel(let id) where id == session:
            discards += 1
            if let url, FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            session = nil
            return reply(.empty)
        case .recordingStop(let id) where id == session:
            stops += 1
            try await Task.sleep(for: .milliseconds(15))
            if scenario == .disconnected || scenario == .writeFailure { throw CocoaError(.fileWriteUnknown) }
            return reply(.recordingSaved(sessionID: scenario == .wrongSession ? UUID() : id, path: url?.path ?? "",
                                         interruption: scenario == .lostDuringRecording ? .targetLost : nil))
        default:
            throw CocoaError(.featureUnsupported)
        }
    }
}

@MainActor
final class RecordingSafetyTests: XCTestCase {
    private let bounds = CGRect(x: -1600, y: 0, width: 1600, height: 900)
    private var directory: URL!
    private var files: RecordingDestination!
    private var coordinator: AppCoordinator!
    private let suite = "Jiest.Tests.Recording.\(UUID().uuidString)"

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = RecordingDestination(
            working: directory.appendingPathComponent("partial.mp4"),
            destination: directory.appendingPathComponent("saved.mp4")
        )
        let store = PreferencesStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))
        coordinator = AppBootstrap.makeCoordinator(preferencesStore: store)
        coordinator.start(isUnitTestHost: true)
    }

    override func tearDown() async throws {
        coordinator = nil
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        if let directory { try? FileManager.default.removeItem(at: directory) }
        try await super.tearDown()
    }

    private func target(_ selection: RecordingTarget.Selection) -> RecordingTarget {
        RecordingTarget(displayID: 42, displayBounds: bounds, selection: selection)
    }

    private func begin(_ scenario: RecordingHelperDouble.Scenario) async throws -> RecordingHelperDouble {
        let fake = RecordingHelperDouble(scenario)
        coordinator.screenRecorder = ScreenRecordingService(helper: fake)
        try await coordinator.beginRecording(
            id: UUID(), target: target(.window(id: 7, ownerPID: 9)), region: bounds, files: files,
            config: RecordingConfig(highlightClicks: false)
        )
        return fake
    }

    func testRejectSmallAreaLostOrReplacedWindowAndDetachedDisplay() {
        for rect in [CGRect(x: -900, y: 20, width: 10, height: 100), CGRect(x: -12, y: 0, width: 100, height: 100)] {
            XCTAssertThrowsError(try target(.area(rect)).validate(display: bounds) { _ in nil })
        }
        let window = target(.window(id: 7, ownerPID: 9))
        XCTAssertThrowsError(try window.validate(display: bounds) { _ in nil })
        XCTAssertThrowsError(try window.validate(display: bounds) { _ in 10 })
        XCTAssertNoThrow(try window.validate(display: bounds) { id in id == 7 ? 9 : nil })
        XCTAssertThrowsError(try target(.display).validate(display: nil) { _ in nil })
        XCTAssertThrowsError(try target(.display).validate(display: bounds.offsetBy(dx: 100, dy: 0)) { _ in nil })
        XCTAssertNil(RecordingRegionGeometry.clippedAppKitRecordingRegion(appKitRegion: bounds, displayFrames: []))
        XCTAssertNil(RecordingRegionGeometry.clippedAppKitRecordingRegion(appKitRegion: bounds, displayFrames: [bounds.offsetBy(dx: 2000, dy: 0)]))
    }

    func testHelperRecordingContractPreservesSessionAndTarget() throws {
        let request = HelperRecordingStartRequestDTO(
            sessionID: UUID(), target: target(.area(CGRect(x: -500, y: 70, width: 200, height: 120))),
            outputPath: files.working.path, format: "mp4", fps: 30, maxDimension: nil,
            showCursor: true, captureSystemAudio: false, maxDurationSeconds: 60
        )
        let data = try JSONEncoder().encode(HelperIPCCommand.recordingBegin(request))
        guard case .recordingBegin(let decoded) = try JSONDecoder().decode(HelperIPCCommand.self, from: data) else {
            return XCTFail("Recording target lost during IPC round trip")
        }
        XCTAssertEqual(decoded, request)
    }

    func testMissingBeforeStartDoesNotRecordOrPublish() async throws {
        do {
            _ = try await begin(.missingBeforeStart)
            XCTFail("Missing target should require reselection")
        } catch is RecordingTarget.Missing {}
        XCTAssertFalse(coordinator.isScreenRecording)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.working.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
    }

    func testAmbiguousStartupCancelsOriginalSessionAndCannotPublish() async throws {
        for scenario in [RecordingHelperDouble.Scenario.beginTimeout, .wrongBeginSession, .confirmTimeout] {
            let fake = RecordingHelperDouble(scenario)
            coordinator.screenRecorder = ScreenRecordingService(helper: fake)
            do {
                try await coordinator.beginRecording(
                    id: UUID(), target: target(.display), region: nil, files: files,
                    config: RecordingConfig(highlightClicks: false)
                )
                XCTFail("An unacknowledged recording cannot start")
            } catch {}
            let (confirmed, discarded, stopped) = await (fake.confirmations, fake.discards, fake.stops)
            XCTAssertEqual(confirmed, scenario == .confirmTimeout ? 1 : 0)
            XCTAssertEqual(discarded, 1)
            XCTAssertEqual(stopped, 0)
            XCTAssertFalse(coordinator.isScreenRecording)
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.working.path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
        }
    }

    func testCancelledExpiredOrReplacedStartsNeverOpenWriter() throws {
        var startup = RecordingStartup()
        let first = UUID()
        let second = UUID()
        var writes = 0
        startup.begin(first)
        startup.cancel(first)
        XCTAssertThrowsError(try startup.checkPending(first))
        XCTAssertThrowsError(try startup.confirm(first) { writes += 1 })
        startup.begin(first, now: .now.advanced(by: .seconds(-11)))
        XCTAssertThrowsError(try startup.confirm(first) { writes += 1 })
        startup.begin(second)
        startup.cancel(first)
        XCTAssertThrowsError(try startup.confirm(first) { writes += 1 })
        XCTAssertFalse(startup.confirmed)
        XCTAssertEqual(writes, 0)
        XCTAssertThrowsError(try startup.confirm(second) { throw CocoaError(.fileWriteUnknown) })
        XCTAssertFalse(startup.confirmed)
        try startup.confirm(second) { writes += 1 }
        XCTAssertTrue(startup.confirmed)
        XCTAssertThrowsError(try startup.confirm(second) { writes += 1 })
        XCTAssertEqual(writes, 1)
    }

    func testGIFLimitStopsAndSavesOnce() async throws {
        let fake = try await begin(.gifLimit)
        try await waitForStop()
        let count = await fake.stops
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try Data(contentsOf: files.destination), Data("frames".utf8))
    }

    func testParentLossWaitsForShutdownBeforeTermination() async throws {
        let working = try XCTUnwrap(files?.working)
        var terminated = false
        await HelperParentWatchdog.run(
            interval: .milliseconds(1), parentIsGone: { true },
            shutdown: {
                try? await Task.sleep(for: .milliseconds(20))
                try? Data("finalized".utf8).write(to: working)
            },
            terminate: {
                XCTAssertEqual(try? Data(contentsOf: working), Data("finalized".utf8))
                terminated = true
            }
        )
        XCTAssertTrue(terminated)
    }

    func testWindowLostDuringRecordingStopsAndRetainsFrames() async throws {
        let fake = try await begin(.lostDuringRecording)
        try await waitForStop()
        let count = await fake.stops
        XCTAssertEqual(count, 1)
        XCTAssertEqual(try Data(contentsOf: files.destination), Data("frames".utf8))
    }

    func testDisconnectDoesNotPublishUnverifiedFile() async throws {
        _ = try await begin(.disconnected)
        try await waitForStop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.working.path))
    }

    private func waitForStop() async throws {
        for _ in 0..<100 where coordinator.isScreenRecording {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertFalse(coordinator.isScreenRecording)
    }

    func testQuitWhilePausedAndRepeatedStopWaitForOneSuccessfulWrite() async throws {
        let fake = try await begin(.normal)
        try await coordinator.screenRecorder.setPaused(true)
        let paused = await fake.paused
        XCTAssertTrue(paused)
        coordinator.recordingPrompt = { .save }
        var reply: Bool?
        let disposition = coordinator.recordingTerminationReply { reply = $0 }
        XCTAssertEqual(disposition, .terminateLater)
        XCTAssertNil(reply)
        coordinator.stopScreenRecording()
        coordinator.stopScreenRecording()
        let task = try XCTUnwrap(coordinator.requestRecordingExit())
        let allowed = await task.value
        XCTAssertTrue(allowed)
        for _ in 0..<20 where reply == nil { await Task.yield() }
        XCTAssertEqual(reply, true)
        let count = await fake.stops
        XCTAssertEqual(count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.destination.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.working.path))
    }

    func testKeepCancelsQuitAndOnlyDiscardRemovesWorkingFile() async throws {
        let fake = try await begin(.normal)
        coordinator.recordingPrompt = { .keep }
        XCTAssertEqual(coordinator.recordingTerminationReply { _ in XCTFail() }, .terminateCancel)
        XCTAssertTrue(coordinator.isScreenRecording)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files.working.path))
        coordinator.recordingPrompt = { .discard }
        let task = try XCTUnwrap(coordinator.requestRecordingExit())
        let allowed = await task.value
        XCTAssertTrue(allowed)
        let count = await fake.discards
        XCTAssertEqual(count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.working.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
    }

    func testFailedWriteOrWrongSessionVetoesQuitAndLeavesRecoveryFile() async throws {
        for scenario in [RecordingHelperDouble.Scenario.writeFailure, .wrongSession] {
            _ = try await begin(scenario)
            coordinator.recordingPrompt = { .save }
            var reply: Bool?
            XCTAssertEqual(coordinator.recordingTerminationReply { reply = $0 }, .terminateLater)
            let task = try XCTUnwrap(coordinator.requestRecordingExit())
            let allowed = await task.value
            XCTAssertFalse(allowed)
            for _ in 0..<20 where reply == nil { await Task.yield() }
            XCTAssertEqual(reply, false)
            XCTAssertEqual(try Data(contentsOf: files.working), Data("frames".utf8))
            XCTAssertFalse(FileManager.default.fileExists(atPath: files.destination.path))
        }
    }

    func testPublishingPreservesExistingDestinationAndRetainsSourceOnMoveError() throws {
        try Data("old".utf8).write(to: files.destination)
        try Data("new".utf8).write(to: files.working)
        let blocked = RecordingDestination(working: files.working, destination: files.destination.appendingPathComponent("blocked.mp4"))
        XCTAssertThrowsError(try blocked.publish())
        XCTAssertEqual(try Data(contentsOf: files.working), Data("new".utf8))
        let published = try files.publish()
        XCTAssertNotEqual(published, files.destination)
        XCTAssertEqual(try Data(contentsOf: files.destination), Data("old".utf8))
        XCTAssertEqual(try Data(contentsOf: published), Data("new".utf8))
    }
}
