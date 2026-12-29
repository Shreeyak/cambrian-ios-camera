import AVFoundation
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

    // MARK: - The reopen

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
        // An older grade in the persisted store must not replace the one in force.
        try #require(await Self.within(seconds: 2) { SettingsPersistence.loadProcessing() == grade })
        SettingsPersistence.saveProcessing(ProcessingParameters(brightness: -0.2))
        let faultedSession = await engine.cameraSession
        let faultedPipeline = await engine.metalPipeline
        // Changes the camera behind the engine's back, so that the values read after the
        // reopen can only come from the reopen.
        let device = try #require(faultedSession?.device)
        try await faultedSession?.applySettings(CameraSettings(wbMode: .auto, zoomRatio: 1.0), on: device)
        let indexBefore = await frames.log.lastIndex

        await engine._postSessionEventForTest(.runtimeError("forced by test"))

        #expect(await Self.reopened(engine, replacing: faultedSession))
        #expect(await Self.resumes(frames.log))
        #expect(await frames.log.lastIndex > indexBefore)
        #expect(await frames.log.indexWentBack == false)
        #expect(await engine._captureWatchdogArmedTokenForTest != nil)
        let pipeline = try #require(await engine.metalPipeline)
        #expect(pipeline !== faultedPipeline)
        #expect(pipeline.uniforms.withLock { $0.color } == ColorUniform(grade))
        #expect(await engine.currentProcessingParametersSnapshot() == grade)
        #expect(Self.camera?.videoZoomFactor == 2.0)
        #expect(await Self.within(seconds: 5) { Self.cameraHasGains(red: 1.9, blue: 1.7) })
        // The second `.streaming` is `reconcile()`'s label, as after an interruption.
        #expect(await states.states == [.streaming, .recovering, .streaming, .streaming])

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

        Self.stopDelivery(of: stalledSession)

        #expect(await Self.reopened(engine, replacing: stalledSession))
        #expect(await Self.resumes(frames.log))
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
        #expect(await Self.resumes(frames.log))
        await engine.close()
    }

    @Test("when every reopen throws, the engine closes and can be opened again")
    func givingUpClosesTheEngine() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let errors = await Self.collectErrors(of: engine)
        defer { errors.task.cancel() }
        let lane = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        let laneEnd = Task { () -> CameraError? in
            do {
                for try await _ in lane {}
                return nil
            } catch { return error as? CameraError }
        }
        await engine._failRecoveryReopensForTest(5)
        // A late frame would reset the coordinator's own count, which gives up first here.
        Self.stopDelivery(of: try #require(await engine.cameraSession))
        try await Task.sleep(for: .milliseconds(200))

        await engine._postSessionEventForTest(.runtimeError("forced by test"))

        // The five delays and the two settle times take 17.5 s.
        try #require(await Self.within(seconds: 30) { await engine._currentStateForTest == .closed })
        #expect(await engine.recoveryReopenFailuresForTest == 0)
        #expect(await errors.log.errors.filter(\.isFatal).map(\.code) == [.maxRetriesExceeded])
        #expect(await laneEnd.value?.code == .maxRetriesExceeded)

        _ = try await engine.open()
        #expect(await engine._currentStateForTest == .streaming)
        await engine.close()
    }

    // MARK: - A close during recovery

    @Test("a close during the reopen leaves the engine closed")
    func closeDuringReopenStaysClosed() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let request = HeldRequest()
        let original = PhotosLibraryClient.authorizationProvider
        defer { PhotosLibraryClient.authorizationProvider = original }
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

    @Test("a reopen that goes on while a close is still under way stops")
    func reopenResumingDuringACloseStops() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let request = HeldRequest()
        let original = PhotosLibraryClient.authorizationProvider
        defer { PhotosLibraryClient.authorizationProvider = original }
        PhotosLibraryClient.authorizationProvider = {
            await request.hold()
            return await original()
        }
        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        try #require(await Self.within(seconds: 10) { await request.isHeld })
        let endedRecovery = await engine.recoveryID

        // The close releases the consumers, so it waits for them after it has begun.
        let hold = ActorHold()
        try await hold.begin(on: engine.consumers)
        let closing = Task { await engine.close() }
        try #require(await Self.within(seconds: 5) { await engine.recoveryID != endedRecovery })
        await request.release()
        // Enough for the reopen to configure a session, if it goes on.
        try await Task.sleep(for: .seconds(1))
        hold.end()
        await closing.value

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.cameraSession == nil)
        await engine.close()
    }

    @Test("a close during the retry delay leaves the engine closed")
    func closeDuringRetryDelayStaysClosed() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        await engine.close()
        try await Task.sleep(for: .seconds(1.5))

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.cameraSession == nil)
    }

    /// Entering recovery takes several steps, and a close can land between any two.
    @Test("a recovery that outlives a close does not reopen the camera")
    func recoveryOutlivingACloseDoesNothing() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let outlived = try #require(await engine.recovery)
        await engine.close()

        await outlived.enterRecovery(error: Self.fault)
        #expect(await engine._currentStateForTest == .closed)
        try await Task.sleep(for: .seconds(1.5))

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.cameraSession == nil)
        await engine.close()
    }

    @Test("a recovery that outlives a close leaves the next session alone")
    func recoveryOutlivingACloseSparesTheNextSession() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let outlived = try #require(await engine.recovery)
        await engine.close()
        _ = try await engine.open()
        let session = await engine.cameraSession
        let armedToken = await engine._captureWatchdogArmedTokenForTest

        await outlived.enterRecovery(error: Self.fault)
        #expect(await engine._currentStateForTest == .streaming)
        try await Task.sleep(for: .seconds(1.5))

        #expect(await engine.cameraSession === session)
        #expect(await engine._currentStateForTest == .streaming)
        #expect(armedToken != nil)
        #expect(await engine._captureWatchdogArmedTokenForTest == armedToken)
        await engine.close()
    }

    // MARK: - Backgrounding and interruptions during recovery

    @Test("backgrounding during the retry delay does not end the recovery")
    func backgroundDuringRetryDelay() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let states = StateLog()
        let stateStream = await engine.stateStream()
        let collecting = Task { await states.consume(stateStream) }
        defer { collecting.cancel() }
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        let faultedSession = await engine.cameraSession

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        await engine.setLifecyclePhase(.background)

        #expect(await Self.within(seconds: 5) { await engine._currentStateForTest == .paused })
        #expect(await engine.cameraSession !== faultedSession)
        #expect(await engine._isSessionRunningForTest == false, "no camera in the background")
        #expect(await states.states == [.streaming, .recovering, .streaming, .paused])

        await engine.setLifecyclePhase(.inactive)
        await engine.setLifecyclePhase(.active)
        #expect(await engine._currentStateForTest == .streaming)
        #expect(await Self.resumes(frames.log))
        await engine.close()
    }

    /// The interrupted session is dead, so frames prove that recovery started over.
    @Test("an interruption during the retry delay does not end the recovery")
    func interruptionDuringRetryDelay() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        let faultedSession = try #require(await engine.cameraSession)
        Self.stopDelivery(of: faultedSession)

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        await engine._postSessionEventForTest(.otherInterruption(reasonRawValue: 4))
        try await Task.sleep(for: .seconds(1))
        #expect(await engine._currentStateForTest == .interrupted)
        await engine._postSessionEventForTest(.otherInterruptionEnded)

        #expect(await Self.reopened(engine, replacing: faultedSession))
        #expect(await Self.resumes(frames.log))
        await engine.close()
    }

    /// The order of events of a real backgrounding, where iOS interrupts the session too.
    @Test("backgrounding with its interruption during the retry delay does not end the recovery")
    func backgroundAndInterruptionDuringRetryDelay() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        await engine.setLifecyclePhase(.inactive)
        await engine.setLifecyclePhase(.background)
        await engine._postSessionEventForTest(.otherInterruption(reasonRawValue: 1))
        try await Task.sleep(for: .seconds(1))
        await engine._postSessionEventForTest(.otherInterruptionEnded)
        #expect(await engine._currentStateForTest == .paused)
        await engine.setLifecyclePhase(.inactive)
        await engine.setLifecyclePhase(.active)

        #expect(await engine._currentStateForTest == .streaming)
        #expect(await Self.resumes(frames.log))
        await engine.close()
    }

    @Test("an interruption of the session that recovery removes does not stay in force")
    func interruptionDuringTeardown() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        let faultedSession = await engine.cameraSession
        let publish = try await Self.holdNextTeardown(of: engine)

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        try #require(await Self.within(seconds: 10) { await publish.isHeld })
        await engine._postSessionEventForTest(.otherInterruption(reasonRawValue: 4))
        await publish.release()

        // Its end is reported for the removed session, so nobody hears of it.
        #expect(await Self.reopened(engine, replacing: faultedSession))
        #expect(await Self.resumes(frames.log))
        await engine.close()
    }

    @Test("another app taking the camera while recovery removes the session closes the engine")
    func cameraInUseDuringTeardown() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let publish = try await Self.holdNextTeardown(of: engine)

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        try #require(await Self.within(seconds: 10) { await publish.isHeld })
        await engine._postSessionEventForTest(.cameraInUseBegan)
        await publish.release()

        #expect(await Self.within(seconds: 10) { await engine._currentStateForTest == .closed })
        #expect(await engine.cameraSession == nil)
        await engine.close()
    }

    /// Posts through the sessions' own callbacks, which `open()` installs.
    @Test("events of a session that recovery removed are ignored")
    func eventsOfARemovedSessionAreIgnored() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open()
        let removed = try #require(await engine.cameraSession)
        try await engine._triggerRecoveryReopenForTest()
        let current = try #require(await engine.cameraSession)
        try #require(current !== removed)

        removed.onSessionEvent?(.otherInterruption(reasonRawValue: 4))
        removed.onSessionEvent?(.cameraInUseBegan)
        try await Task.sleep(for: .milliseconds(500))
        #expect(await engine._currentStateForTest == .streaming)

        current.onSessionEvent?(.otherInterruption(reasonRawValue: 4))
        #expect(await Self.within(seconds: 2) { await engine._currentStateForTest == .interrupted })
        await engine.close()
    }

    // MARK: - What the reopen restores

    @Test("a resolution and a crop set while streaming survive recovery")
    func runtimeStreamConfigurationSurvives() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let opened = try await engine.open()
        let size = Size(width: 1920, height: 1080)
        try #require(opened.supportedSizes.contains(size) && opened.activeCaptureResolution != size)
        let crop = Rect(x: 200, y: 100, width: 640, height: 480)
        try await engine.setResolution(size: size)
        try await engine.setCropRegion(crop)
        let published = ConfigurationLog()
        let configurations = await engine.streamConfigurationStream()
        let collecting = Task { await published.consume(configurations) }
        defer { collecting.cancel() }
        try #require(await Self.within(seconds: 2) { await published.count == 2 })

        // The first reopen throws, so the configuration must outlast the pipeline.
        await engine._failRecoveryReopensForTest(1)
        var faultedSession = await engine.cameraSession
        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        #expect(await Self.reopened(engine, replacing: faultedSession))

        var pipeline = try #require(await engine.metalPipeline)
        #expect(pipeline.captureSize == size)
        #expect(try await engine._activeFormatSizeForTest() == size)
        #expect(try await engine._activeCropRegionForTest() == crop)
        #expect(await published.count == 2, "the host's configuration is still true")

        // A crop that is switched off stays off, and can be switched on again.
        try await engine.setCropEnabled(false)
        faultedSession = await engine.cameraSession
        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        #expect(await Self.reopened(engine, replacing: faultedSession))
        pipeline = try #require(await engine.metalPipeline)
        #expect(pipeline.captureSize == size)
        #expect(pipeline.outputSize == size)
        try await engine.setCropEnabled(true)
        #expect(try await engine._activeCropRegionForTest() == crop)
        await engine.close()
    }

    @Test("a locked white balance keeps its gains")
    func lockedWhiteBalanceSurvives() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open(configuration: OpenConfiguration(initialSettings: CameraSettings()))
        let frames = try await Self.subscribe(to: engine)
        defer { frames.task.cancel() }
        try await engine.updateSettings(
            CameraSettings(wbMode: .manual, wbGainR: 1.9, wbGainG: 1.0, wbGainB: 1.7))
        try #require(await Self.within(seconds: 5) { Self.cameraHasGains(red: 1.9, blue: 1.7) })
        try await engine.updateSettings(CameraSettings(wbMode: .locked))
        // Outlasts the camera reports that date from before the lock.
        try await Task.sleep(for: .seconds(1))
        try #require(Self.cameraHasGains(red: 1.9, blue: 1.7))
        let faultedSession = try #require(await engine.cameraSession)
        let device = try #require(faultedSession.device)
        let request = HeldRequest()
        let original = PhotosLibraryClient.authorizationProvider
        defer { PhotosLibraryClient.authorizationProvider = original }
        PhotosLibraryClient.authorizationProvider = {
            await request.hold()
            return await original()
        }

        await engine._postSessionEventForTest(.runtimeError("forced by test"))
        try #require(await Self.within(seconds: 10) { await request.isHeld })
        // What the camera holds when it is reopened is not what was locked.
        try await faultedSession.applySettings(
            CameraSettings(wbMode: .manual, wbGainR: 1.2, wbGainG: 1.0, wbGainB: 1.2), on: device)
        await request.release()

        #expect(await Self.reopened(engine, replacing: faultedSession))
        // The camera shows changed gains only once it has delivered frames with them.
        #expect(await Self.resumes(frames.log))
        let gains = try #require(Self.camera?.deviceWhiteBalanceGains)
        #expect(abs(gains.redGain - 1.9) < 0.02 && abs(gains.blueGain - 1.7) < 0.02, "\(gains)")
        #expect(Self.camera?.whiteBalanceMode == .locked)
        try await engine.updateSettings(CameraSettings(wbMode: .auto))
        await engine.close()
    }

    @Test("a sensitivity above the camera's range is lowered, and the other settings are restored")
    func outOfRangeISOIsClamped() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open(configuration: OpenConfiguration(initialSettings: CameraSettings(zoomRatio: 1)))
        await engine._setCurrentSettingsForTest(
            CameraSettings(
                isoMode: .manual, iso: 1_000_000, exposureMode: .manual, exposureTimeNs: 10_000_000, zoomRatio: 2))

        try await engine._triggerRecoveryReopenForTest()

        let camera = try #require(Self.camera)
        #expect(await engine.currentSettingsSnapshot()?.iso == Int(camera.activeFormat.maxISO))
        #expect(camera.videoZoomFactor == 2)
        #expect(await Self.within(seconds: 5) { camera.exposureMode == .custom })
        try await engine.updateSettings(CameraSettings(isoMode: .auto, exposureMode: .auto, zoomRatio: 1))
        await engine.close()
    }

    @Test("settings that cannot be restored are reported and no longer claimed")
    func unrestorableSettingsAreReported() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open(configuration: OpenConfiguration(initialSettings: CameraSettings(zoomRatio: 1)))
        let errors = await Self.collectErrors(of: engine)
        defer { errors.task.cancel() }
        await engine._setCurrentSettingsForTest(CameraSettings(focusMode: .manual, focusDistance: 2))

        try await engine._triggerRecoveryReopenForTest()

        #expect(await engine._currentStateForTest == .streaming)
        #expect(await engine.currentSettingsSnapshot() == nil)
        #expect(
            await Self.within(seconds: 2) {
                await errors.log.errors.contains { $0.code == .settingsConflict && !$0.isFatal }
            })

        // Nor does the next recovery bring back the settings that `open()` was given.
        try await engine._triggerRecoveryReopenForTest()
        #expect(await engine.currentSettingsSnapshot() == nil)
        await engine.close()
    }

    // MARK: - Helpers

    private static let fault = CameraError(code: .cameraAccessError, message: "forced by test", isFatal: false)

    /// The camera itself, to read what it does without going through the engine.
    private static var camera: AVCaptureDevice? {
        .default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    private static func cameraHasGains(red: Float, blue: Float) -> Bool {
        guard let gains = camera?.deviceWhiteBalanceGains else { return false }
        return abs(gains.redGain - red) < 0.02 && abs(gains.blueGain - blue) < 0.02
    }

    /// Stops the frames behind the engine's back.
    private static func stopDelivery(of session: CameraSession) {
        session.sessionQueue.sync { session.stopRunning() }
    }

    /// Records, so that the next teardown waits, session in place, for the file to be published.
    private static func holdNextTeardown(of engine: CameraEngine) async throws -> HeldRequest {
        let publish = HeldRequest()
        await engine._setRecordingPublisherForTest { url, _ in
            await publish.hold()
            try? FileManager.default.removeItem(at: url)
        }
        _ = try await engine.startRecording(options: RecordingOptions(photosDestination: .copy))
        try await Task.sleep(for: .seconds(1))
        return publish
    }

    /// Subscribes to the primary lane and returns once a frame has arrived.
    private static func subscribe(to engine: CameraEngine) async throws -> (log: FrameLog, task: Task<Void, Never>) {
        let stream = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        let log = FrameLog()
        let task = Task { await log.consume(stream) }
        try #require(await within(seconds: 5) { await log.count > 0 })
        return (log, task)
    }

    private static func collectErrors(of engine: CameraEngine) async -> (log: ErrorCollector, task: Task<Void, Never>) {
        let stream = await engine.errorStream()
        let log = ErrorCollector()
        return (log, Task { await log.consume(stream) })
    }

    /// Whether more than ten new frames arrive.
    private static func resumes(_ log: FrameLog) async -> Bool {
        let count = await log.count
        return await within(seconds: 5) { await log.count > count + 10 }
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

/// One step of the code under test, held open until the test releases it.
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

private actor ErrorCollector {
    private(set) var errors: [CameraError] = []

    func consume(_ stream: AsyncStream<CameraError>) async {
        for await error in stream { errors.append(error) }
    }
}

private actor ConfigurationLog {
    private(set) var count = 0

    func consume(_ stream: AsyncStream<StreamConfiguration>) async {
        for await _ in stream { count += 1 }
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
