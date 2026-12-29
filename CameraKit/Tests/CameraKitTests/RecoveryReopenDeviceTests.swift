import Foundation
import FrameTransport
import Testing

@testable import CameraKit

/// Fault recovery against the real camera, from the fault to frames arriving again.
///
/// Each test starts the fault the way production does (a session runtime error, or a
/// session that stops delivering), so the recovery coordinator, its backoff and the
/// reopen all run.
@Suite("RecoveryReopenDeviceTests", .serialized, .progressLogged, .usesCamera)
struct RecoveryReopenDeviceTests {

    @Test("a runtime fault reopens the camera for the same subscriber")
    func runtimeFaultReopens() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let states = StateLog()
        let stateStream = await engine.stateStream()
        let collecting = Task { await states.consume(stateStream) }
        defer { collecting.cancel() }
        _ = try await engine.open(
            configuration: OpenConfiguration(initialSettings: CameraSettings(zoomRatio: 1.0)))
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        try await engine.updateSettings(
            CameraSettings(wbMode: .manual, wbGainR: 1.9, wbGainG: 1.0, wbGainB: 1.7, zoomRatio: 2.0))
        var grade = ProcessingParameters(brightness: 0.1)
        grade.wbChromaR = 1.1
        grade.wbChromaEnabled = true
        await engine.setProcessingParams(grade)
        let faultedSession = await engine.cameraSession
        // Unlocks the camera behind the engine's back, so that the lock read after the
        // reopen can only come from the reopen.
        let device = try #require(faultedSession?.device)
        try await faultedSession?.applySettings(CameraSettings(wbMode: .auto), on: device)
        let indexBefore = await frames.log.lastIndex

        await engine._postSessionEventForTest(.runtimeError("forced by test"))

        #expect(await Self.reopened(engine, replacing: faultedSession))
        let countAfterReopen = await frames.log.count
        #expect(await Self.within(seconds: 5) { await frames.log.count > countAfterReopen + 10 })
        #expect(await frames.log.lastIndex > indexBefore)
        #expect(await frames.log.indexWentBack == false)
        #expect(await engine._captureWatchdogArmedTokenForTest != nil)
        #expect(await engine.currentSettingsSnapshot()?.zoomRatio == 2.0)
        #expect(await engine.currentProcessingParametersSnapshot() == grade)
        let reopenedDevice = try #require(await engine.cameraSession?.device)
        #expect(
            await Self.within(seconds: 5) {
                guard let gains = await reopenedDevice.readSnapshot()?.whiteBalanceGains else {
                    return false
                }
                return abs(gains.red - 1.9) < 0.02 && abs(gains.blue - 1.7) < 0.02
            })
        let seen = await states.states
        // The second `.streaming` is `reconcile()`'s label, as after an interruption.
        #expect(seen == [.streaming, .recovering, .streaming, .streaming])

        await engine.setProcessingParams(.identity)
        try await engine.updateSettings(CameraSettings(wbMode: .auto, zoomRatio: 1.0))
        await engine.close()
    }

    @Test("a stalled camera is reopened by the watchdog")
    func stallReopens() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        let stalledSession = try #require(await engine.cameraSession)

        // Stops delivery behind the engine's back.
        stalledSession.sessionQueue.sync { stalledSession.stopRunning() }

        #expect(await Self.reopened(engine, replacing: stalledSession))
        let countAfterReopen = await frames.log.count
        #expect(await Self.within(seconds: 5) { await frames.log.count > countAfterReopen + 10 })
        await engine.close()
    }

    @Test("a recording cut off by recovery reports cancelledByReconfiguration")
    func recordingEndsOnRecovery() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let start = try await engine.startRecording(options: RecordingOptions())
        defer { try? FileManager.default.removeItem(atPath: start.uri) }
        try await Task.sleep(for: .seconds(1))
        let faultedSession = await engine.cameraSession

        await engine._postSessionEventForTest(.runtimeError("forced by test"))

        #expect(await Self.reopened(engine, replacing: faultedSession))
        do {
            _ = try await engine.stopRecording()
            Issue.record("expected cancelledByReconfiguration")
        } catch EngineError.recording(.cancelledByReconfiguration) {
            // expected
        } catch {
            Issue.record("unexpected error: \(error)")
        }
        await engine.close()
    }

    @Test("a reopen that throws is retried")
    func failedReopenIsRetried() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        let faultedSession = await engine.cameraSession
        await engine._failRecoveryReopensForTest(1)

        await engine._postSessionEventForTest(.runtimeError("forced by test"))

        #expect(await Self.reopened(engine, replacing: faultedSession))
        #expect(await engine.recoveryReopenFailuresForTest == 0)
        let countAfterReopen = await frames.log.count
        #expect(await Self.within(seconds: 5) { await frames.log.count > countAfterReopen + 10 })
        await engine.close()
    }

    @Test("a close during the reopen leaves the engine closed")
    func closeDuringReopenStaysClosed() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let original = PhotosLibraryClient.authorizationProvider
        defer { PhotosLibraryClient.authorizationProvider = original }
        // Holds the reopen at the Photos request, its last suspension before the session.
        let request = HeldRequest()
        PhotosLibraryClient.authorizationProvider = {
            await request.hold()
            return await original()
        }

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        try #require(await Self.within(seconds: 10) { await request.isHeld })
        await engine.close()
        await request.release()
        // Longer than the first two retry delays.
        try await Task.sleep(for: .seconds(3))

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.cameraSession == nil)
    }

    // MARK: - Helpers

    /// Subscribes to the primary lane and returns once a frame has arrived.
    private static func subscribe(to engine: CameraEngine) async throws -> (log: FrameLog, task: Task<Void, Never>) {
        let stream = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        let log = FrameLog()
        let task = Task { await log.consume(stream) }
        try #require(await within(seconds: 5) { await log.count > 0 })
        return (log, task)
    }

    /// Whether a new session takes over from `old` and the engine reports `.streaming`.
    private static func reopened(_ engine: CameraEngine, replacing old: CameraSession?) async -> Bool {
        await within(seconds: 20) {
            let session = await engine.cameraSession
            let state = await engine._currentStateForTest
            return session != nil && session !== old && state == .streaming
        }
    }

    private static func within(seconds: Int, _ condition: () async -> Bool) async -> Bool {
        for _ in 0..<(seconds * 20) {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private actor HeldRequest {
    private(set) var isHeld = false
    private var released = false

    func hold() async {
        isHeld = true
        while !released { try? await Task.sleep(for: .milliseconds(5)) }
    }

    func release() { released = true }
}

private actor StateLog {
    private(set) var states: [SessionState] = []

    func consume(_ stream: AsyncStream<SessionState>) async {
        for await state in stream { states.append(state) }
    }
}

private actor FrameLog {
    private(set) var count = 0
    private(set) var lastIndex: UInt64 = 0
    private(set) var indexWentBack = false

    func consume(_ stream: AsyncThrowingStream<Frame, Error>) async {
        do {
            for try await frame in stream {
                if count > 0, frame.index <= lastIndex { indexWentBack = true }
                lastIndex = frame.index
                count += 1
            }
        } catch {
            Issue.record("frame lane failed: \(error)")
        }
    }
}
