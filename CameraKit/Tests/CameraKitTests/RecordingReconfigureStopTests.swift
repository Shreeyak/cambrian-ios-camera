import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import CameraKit

/// An engine change that replaces or removes the pipeline a recording feeds from.
enum PipelineChange: CaseIterable, Sendable {
    case cropRegion, cropEnabled, resolution, recoveryTeardown, close

    /// Applies the change to a camera-less engine.
    ///
    /// `resolution` throws at the device reconfigure, after the step under test,
    /// because there is no capture device. `recoveryTeardown` is the teardown half of
    /// a recovery reopen; the reopen half needs the camera.
    func apply(to engine: CameraEngine) async throws {
        switch self {
        case .cropRegion:
            try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
        case .cropEnabled:
            try await engine.setCropEnabled(true)
        case .resolution:
            try? await engine.setResolution(size: Size(width: 128, height: 96))
        case .recoveryTeardown:
            await engine._teardownForRecoveryForTest()
        case .close:
            await engine.close()
        }
    }
}

/// Holds one async step of the code under test open until the test releases it.
private actor HoldGate {
    private(set) var entered = false
    private var released = false

    func pass() async {
        entered = true
        while !released { try? await Task.sleep(for: .milliseconds(5)) }
    }
    func release() { released = true }
}

/// Collects `recordingStateStream()` values.
private actor RecordingStateCollector {
    private(set) var states: [RecordingState] = []

    func consume(_ stream: AsyncStream<RecordingState>) async {
        for await state in stream { states.append(state) }
    }
}

/// Polls `condition` for up to two seconds.
private func eventually(_ condition: () async -> Bool) async -> Bool {
    for _ in 0..<200 {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return false
}

/// Fails the test unless `operation` throws an `EngineError.recording` that `matches`.
private func expectRecordingError(
    _ matches: (RecordingError) -> Bool, sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: () async throws -> Void
) async {
    do {
        try await operation()
        Issue.record("expected a recording error, got none", sourceLocation: sourceLocation)
    } catch EngineError.recording(let error) where matches(error) {
        // expected
    } catch {
        Issue.record("unexpected error: \(error)", sourceLocation: sourceLocation)
    }
}

private func isCancelledByReconfiguration(_ error: RecordingError) -> Bool {
    if case .cancelledByReconfiguration = error { return true }
    return false
}

private func isCancelledByPause(_ error: RecordingError) -> Bool {
    if case .cancelledByPause = error { return true }
    return false
}

/// A crop change, resolution change, recovery teardown or close that lands during a
/// recording ends the recording cleanly: the MP4 is finalized before the pipeline is
/// replaced, and the app sees `.finalizing` then `.idle(lastUri:)` on
/// `recordingStateStream()`.
///
/// Uses the real engine paths with a fake asset writer. No test here opens the camera.
@Suite("RecordingReconfigureStopTests", .serialized, .progressLogged)
struct RecordingReconfigureStopTests {

    private static let captureSize = Size(width: 256, height: 192)
    private static let crop = Rect(x: 32, y: 16, width: 128, height: 96)

    private func makeEngine(
        writer: FakeAssetWriter, adaptor: FakeAdaptor = FakeAdaptor()
    ) async throws -> CameraEngine {
        let engine = CameraEngine(initialPhase: .active)
        await engine._markOpenForTest()
        await engine._installLifecycleTestHookForTest()
        try await engine._installPipelineForTest(captureSize: Self.captureSize)
        await engine._setAssetWriterFactoryForTest(
            makeFakeFactory(writer: writer, adaptor: adaptor))
        return engine
    }

    /// Renders one frame and waits until the writer has it.
    private func recordOneFrame(_ engine: CameraEngine, _ adaptor: FakeAdaptor) async throws {
        let pipeline = try #require(await engine.metalPipeline)
        let before = await adaptor.appended.count
        try pipeline.renderFrame(
            sampleBuffer: try makeSolidYUVSampleBufferForRgba8Tests(
                width: Self.captureSize.width, height: Self.captureSize.height,
                y: 150, cb: 100, cr: 170))
        #expect(await eventually { await adaptor.appended.count == before + 1 })
    }

    @Test(
        "the active recording is finalized and reported before the change",
        arguments: PipelineChange.allCases)
    func changeFinalizesActiveRecording(_ change: PipelineChange) async throws {
        let writer = FakeAssetWriter()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: writer, adaptor: adaptor)
        let collector = RecordingStateCollector()
        let stream = await engine.recordingStateStream()
        let collecting = Task { await collector.consume(stream) }
        defer { collecting.cancel() }

        let start = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)

        try await change.apply(to: engine)

        #expect(await writer.status == .completed)
        #expect(await engine.recording == nil)
        let expected: [RecordingState] = [.recording, .finalizing, .idle(lastUri: start.uri)]
        _ = await eventually { await collector.states.count >= expected.count }
        #expect(await collector.states == expected)
        await engine.close()
    }

    /// `.notOpen` would read as "the engine is closed".
    @Test("stopRecording names the change that already ended the recording")
    func stopAfterChangeNamesTheCause() async throws {
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: FakeAssetWriter(), adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)
        try await engine.setCropRegion(Self.crop)

        await expectRecordingError(isCancelledByReconfiguration) {
            _ = try await engine.stopRecording()
        }

        // The cause belongs to that recording only.
        await engine._setAssetWriterFactoryForTest(
            makeFakeFactory(writer: FakeAssetWriter(), adaptor: adaptor))
        _ = try await engine.startRecording(options: RecordingOptions())
        _ = try await engine.stopRecording()
        do {
            _ = try await engine.stopRecording()
            Issue.record("expected .notOpen")
        } catch EngineError.notOpen {
            // expected
        }
        await engine.close()
    }

    /// Finishing a real `AVAssetWriter` that got no frame fails, and `stop()` reports
    /// that as a fatal error.
    @Test("a recording with no frames is discarded without an error")
    func emptyRecordingIsDiscarded() async throws {
        let writer = FakeAssetWriter()
        let engine = try await makeEngine(writer: writer)
        let collector = RecordingStateCollector()
        let stream = await engine.recordingStateStream()
        let collecting = Task { await collector.consume(stream) }
        defer { collecting.cancel() }
        _ = try await engine.startRecording(options: RecordingOptions())

        try await engine.setCropRegion(Self.crop)

        #expect(await writer.cancelled)
        #expect(await writer.markedFinished == false)
        let expected: [RecordingState] = [.recording, .finalizing, .idle(lastUri: nil)]
        _ = await eventually { await collector.states.count >= expected.count }
        #expect(await collector.states == expected)
        await engine.close()
    }

    /// An app that saw `.idle` before `.finalizing` would show "finalizing" for good.
    /// Repeated because a wrong order is a race, not a certainty.
    @Test("recording states always arrive in order")
    func recordingStatesArriveInOrder() async throws {
        let engine = try await makeEngine(writer: FakeAssetWriter())
        let collector = RecordingStateCollector()
        let stream = await engine.recordingStateStream()
        let collecting = Task { await collector.consume(stream) }
        defer { collecting.cancel() }
        var expected: [RecordingState] = []
        for _ in 0..<200 {
            _ = try await engine.startRecording(options: RecordingOptions())
            try await engine.setCropRegion(Self.crop)
            expected += [.recording, .finalizing, .idle(lastUri: nil)]
            let count = expected.count
            _ = await eventually { await collector.states.count >= count }
        }
        #expect(await collector.states == expected)
        await engine.close()
    }

    @Test("a recording started while the previous file closes is kept")
    func startDuringDrainWaits() async throws {
        let first = FakeAssetWriter()
        await first.holdFinish()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: first, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)
        let stopping = Task { try await engine.stopRecording() }
        #expect(await eventually { await first.markedFinished })

        let second = FakeAssetWriter()
        await engine._setAssetWriterFactoryForTest(
            makeFakeFactory(writer: second, adaptor: adaptor))
        let starting = Task { try await engine.startRecording(options: RecordingOptions()) }
        #expect(await eventually { await engine._recordingStopWaitersForTest == 1 })
        #expect(await second.status == .unknown, "the second writer must not start yet")
        await first.releaseFinish()
        _ = try await starting.value
        _ = try await stopping.value

        #expect(await first.status == .completed)
        #expect(await engine.recording != nil)
        try await recordOneFrame(engine, adaptor)
        await engine.close()
        #expect(await second.status == .completed)
    }

    @Test("a rejected change leaves the recording running")
    func rejectedChangeKeepsRecording() async throws {
        let writer = FakeAssetWriter()
        let engine = try await makeEngine(writer: writer)
        let start = try await engine.startRecording(options: RecordingOptions())

        await #expect(throws: EngineError.self) {
            try await engine.setCropRegion(Rect(x: 1, y: 0, width: 128, height: 96))
        }

        #expect(await writer.status == .writing)
        #expect(try await engine.stopRecording() == start.uri)
        await engine.close()
    }

    @Test("concurrent changes all wait for the one finalize")
    func concurrentChangesWaitForFinalize() async throws {
        let writer = FakeAssetWriter()
        await writer.holdFinish()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: writer, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)

        try await withThrowingTaskGroup(of: AVAssetWriter.Status.self) { group in
            for x in [0, 32, 64] {
                group.addTask {
                    try await engine.setCropRegion(Rect(x: x, y: 0, width: 128, height: 96))
                    return await writer.status
                }
            }
            // One change runs the drain; the other two must be waiting on it.
            #expect(await eventually { await engine._recordingStopWaitersForTest == 2 })
            await writer.releaseFinish()
            for try await statusAfterChange in group {
                #expect(statusAfterChange == .completed)
            }
        }
        await engine.close()
    }

    @Test("a change during writer start cancels the start instead of orphaning it")
    func changeDuringStartCancelsStart() async throws {
        let writer = FakeAssetWriter()
        let gate = HoldGate()
        let engine = try await makeEngine(writer: writer)
        await engine._setAssetWriterFactoryForTest { _, _, _, _ in
            await gate.pass()
            return (writer, FakeAdaptor())
        }
        let starting = Task { try await engine.startRecording(options: RecordingOptions()) }
        #expect(await eventually { await gate.entered })

        try await engine.setCropRegion(Self.crop)
        await gate.release()

        await expectRecordingError(isCancelledByReconfiguration) { _ = try await starting.value }
        #expect(await writer.status == .cancelled)
        #expect(await engine.recording == nil)
        await engine.close()
    }

    /// A backgrounding that lands before `recording` is set finds nothing to finalize,
    /// so `startRecording` itself has to notice it.
    @Test("a start in the background is cancelled as a pause")
    func startInBackgroundIsCancelledByPause() async throws {
        let writer = FakeAssetWriter()
        let engine = try await makeEngine(writer: writer)
        await engine.setLifecyclePhase(.background)

        await expectRecordingError(isCancelledByPause) {
            _ = try await engine.startRecording(options: RecordingOptions())
        }
        #expect(await writer.status == .cancelled)
        #expect(await engine.recording == nil)
        await engine.close()
    }

    @Test("a failed start is not treated as an active recording")
    func failedStartClearsRecording() async throws {
        let engine = try await makeEngine(writer: FakeAssetWriter())
        await #expect(throws: RecordingError.self) {
            _ = try await engine.startRecording(
                options: RecordingOptions(outputURL: URL(string: "clip")))
        }
        #expect(await engine.recording == nil)
        await engine.close()
    }

    /// The finalize can take seconds; the host may leave the foreground meanwhile.
    @Test("a change that finishes in the background leaves the GPU gate closed")
    func gateStaysClosedWhenBackgroundedDuringFinalize() async throws {
        let writer = FakeAssetWriter()
        await writer.holdFinish()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: writer, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)

        let changing = Task { try await engine.setCropRegion(Self.crop) }
        #expect(await eventually { await writer.markedFinished })
        let backgrounding = Task { await engine.setLifecyclePhase(.background) }
        #expect(await eventually { await engine._recordingStopWaitersForTest == 1 })
        await writer.releaseFinish()
        await backgrounding.value
        try await changing.value

        #expect(await engine.isGateOpen == false)
        await engine.close()
    }

    // MARK: - An engine closed while a change waits for Photos

    /// Runs `change` until it is held in the Photos publish that follows the drain,
    /// then closes the engine and, with `reopen`, stands up a new session.
    private func holdInPhotosPublish(
        reopen: Bool, _ change: @escaping @Sendable (CameraEngine) async throws -> Void
    ) async throws -> (CameraEngine, HoldGate, Task<Void, any Error>) {
        let gate = HoldGate()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: FakeAssetWriter(), adaptor: adaptor)
        await engine._setRecordingPublisherForTest { _, _ in await gate.pass() }
        _ = try await engine.startRecording(options: RecordingOptions(photosDestination: .copy))
        try await recordOneFrame(engine, adaptor)

        let changing = Task { try await change(engine) }
        #expect(await eventually { await gate.entered })
        await engine.close()
        #expect(await engine._currentStateForTest == .closed)
        if reopen {
            await engine._markOpenForTest()
            try await engine._installPipelineForTest(captureSize: Self.captureSize)
        }
        return (engine, gate, changing)
    }

    @Test("a close held in the Photos publish leaves a newer session alone")
    func staleCloseLeavesNewSession() async throws {
        let (engine, gate, closing) = try await holdInPhotosPublish(reopen: true) {
            await $0.close()
        }
        let newPipeline = await engine.metalPipeline

        await gate.release()
        try await closing.value

        #expect(await engine._currentStateForTest == .streaming)
        #expect(await engine.metalPipeline === newPipeline)
        #expect(await engine.cameraSession != nil)
        await engine.close()
    }

    @Test("a crop change held in the Photos publish does not reach a newer session")
    func staleCropLeavesNewSession() async throws {
        let (engine, gate, changing) = try await holdInPhotosPublish(reopen: true) {
            try await $0.setCropRegion(Self.crop)
        }
        let newPipeline = await engine.metalPipeline

        await gate.release()
        await #expect(throws: EngineError.self) { try await changing.value }

        #expect(await engine.metalPipeline === newPipeline)
        await engine.close()
    }

    @Test("recovery does not reopen an engine the user closed meanwhile")
    func recoveryDoesNotReopenAfterClose() async throws {
        let (engine, gate, recovering) = try await holdInPhotosPublish(reopen: false) {
            try await $0._triggerRecoveryReopenForTest()
        }

        await gate.release()
        try await recovering.value

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.lastOpenConfiguration == nil, "open() must not have been called")
        await engine.close()
    }

    /// Either call can resume first when the drain ends; the close must win both ways.
    @Test("a close that overlaps a recovery teardown still closes the engine")
    func closeOverlappingRecoveryTeardownCloses() async throws {
        let writer = FakeAssetWriter()
        await writer.holdFinish()
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: writer, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)

        let recovering = Task { await engine._teardownForRecoveryForTest() }
        #expect(await eventually { await writer.markedFinished })
        let closing = Task { await engine.close() }
        #expect(await eventually { await engine._recordingStopWaitersForTest == 1 })
        await writer.releaseFinish()
        await closing.value
        await recovering.value

        #expect(await engine._currentStateForTest == .closed)
        #expect(await engine.cameraSession == nil)
    }
}

/// Only a real writer fed by the real camera proves the closed file is a valid MP4.
@Suite("RecordingReconfigureStopDeviceTests", .serialized, .progressLogged, .usesCamera)
struct RecordingReconfigureStopDeviceTests {

    @Test(
        "the MP4 cut short by a change is playable",
        arguments: [PipelineChange.cropEnabled, .resolution])
    func interruptedRecordingIsPlayable(_ change: PipelineChange) async throws {
        let engine = CameraEngine(initialPhase: .active)
        let caps = try await engine.open()
        // A failed writer reports its cause only here.
        let errors = await engine.errorStream()
        let reporting = Task {
            for await error in errors where error.code == .recordingFailed {
                Issue.record("writer error: \(error.message)")
            }
        }
        defer { reporting.cancel() }
        let start = try await engine.startRecording(options: RecordingOptions())
        let url = URL(fileURLWithPath: start.uri)
        defer { try? FileManager.default.removeItem(at: url) }
        try await Task.sleep(for: .seconds(1))

        if change == .resolution {
            let target = try #require(
                caps.supportedSizes.last { $0 != caps.activeCaptureResolution })
            try await engine.setResolution(size: target)
        } else {
            try await change.apply(to: engine)
        }

        #expect(await engine.recording == nil)
        let asset = AVURLAsset(url: url)
        let (isPlayable, duration) = try await asset.load(.isPlayable, .duration)
        #expect(isPlayable)
        #expect(duration.seconds > 0.3)
        await engine.close()
    }

    /// 60 fps rules out the sizes whose formats stop at 30.
    @Test("a size that cannot run at the locked frame rate changes nothing")
    func frameRateRejectionKeepsRecording() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let probe = try await engine.open()
        await engine.close()
        let sixty = try #require(probe.supportedFrameRates.first { $0.maxFps >= 60 })
        let tooSlow = try #require(
            probe.supportedSizes.first { size in
                !probe.supportedFrameRates.contains { $0.size == size && $0.maxFps >= 60 }
            })
        _ = try await engine.open(
            configuration: OpenConfiguration(captureResolution: sixty.size, targetFps: 60))
        let start = try await engine.startRecording(options: RecordingOptions())
        defer { try? FileManager.default.removeItem(atPath: start.uri) }
        let pipeline = await engine.metalPipeline

        await #expect(throws: EngineError.self) { try await engine.setResolution(size: tooSlow) }

        #expect(await engine.metalPipeline === pipeline)
        #expect(await engine.recording != nil)
        try await Task.sleep(for: .milliseconds(500))
        #expect(try await engine.stopRecording() == start.uri)
        await engine.close()
    }
}
