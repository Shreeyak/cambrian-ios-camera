import AVFoundation
import CoreVideo
import Foundation
import Testing

@testable import CameraKit

/// An engine change that replaces or removes the pipeline a recording feeds from.
enum PipelineChange: CaseIterable, Sendable {
    case cropRegion, cropEnabled, resolution, recovery, close

    /// Applies the change to a camera-less engine.
    ///
    /// `resolution` and `recovery` go on to touch the capture device, which these
    /// tests do not have, so they throw after the step under test.
    func apply(to engine: CameraEngine) async throws {
        switch self {
        case .cropRegion:
            try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
        case .cropEnabled:
            try await engine.setCropEnabled(true)
        case .resolution:
            try? await engine.setResolution(size: Size(width: 128, height: 96))
        case .recovery:
            try? await engine._triggerRecoveryReopenForTest()
        case .close:
            await engine.close()
        }
    }
}

/// Holds a fake writer factory open so a test can act while `startRecording` is
/// still starting its writer.
private actor WriterStartGate {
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

/// A crop, resolution, recovery or close that lands during a recording ends the
/// recording cleanly: the MP4 is finalized before the pipeline is replaced, and the
/// app sees `.finalizing` then `.idle(lastUri:)` on `recordingStateStream()`.
///
/// Uses the real engine paths with a fake asset writer and no capture device.
@Suite("RecordingReconfigureStopTests", .serialized, .progressLogged)
struct RecordingReconfigureStopTests {

    private static let captureSize = Size(width: 256, height: 192)

    private func makeEngine(
        writer: FakeAssetWriter, adaptor: FakeAdaptor = FakeAdaptor()
    ) async throws -> CameraEngine {
        let engine = CameraEngine(initialPhase: .active)
        await engine._markOpenForTest()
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
        await #expect(throws: EngineError.self) { try await engine.stopRecording() }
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

        try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))

        #expect(await writer.cancelled)
        #expect(await writer.markedFinished == false)
        let expected: [RecordingState] = [.recording, .finalizing, .idle(lastUri: nil)]
        _ = await eventually { await collector.states.count >= expected.count }
        #expect(await collector.states == expected)
        await engine.close()
    }

    @Test("a recording started while the previous file closes is kept")
    func startDuringDrainWaits() async throws {
        let first = FakeAssetWriter()
        await first.setFinishHang(until: .now.advanced(by: .milliseconds(300)))
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: first, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)
        let stopping = Task { try await engine.stopRecording() }
        #expect(await eventually { await first.markedFinished })

        let second = FakeAssetWriter()
        await engine._setAssetWriterFactoryForTest(
            makeFakeFactory(writer: second, adaptor: adaptor))
        _ = try await engine.startRecording(options: RecordingOptions())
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
        await writer.setFinishHang(until: .now.advanced(by: .milliseconds(300)))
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
            for try await statusAfterChange in group {
                #expect(statusAfterChange == .completed)
            }
        }
        await engine.close()
    }

    @Test("a change during writer start cancels the start instead of orphaning it")
    func changeDuringStartCancelsStart() async throws {
        let writer = FakeAssetWriter()
        let gate = WriterStartGate()
        let engine = try await makeEngine(writer: writer)
        await engine._setAssetWriterFactoryForTest { _, _, _, _ in
            await gate.pass()
            return (writer, FakeAdaptor())
        }
        let starting = Task { try await engine.startRecording(options: RecordingOptions()) }
        #expect(await eventually { await gate.entered })

        try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
        await gate.release()

        do {
            _ = try await starting.value
            Issue.record("startRecording returned success for a recording with no feed")
        } catch EngineError.recording(.cancelledByReconfiguration) {
            // expected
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
        await writer.setFinishHang(until: .now.advanced(by: .milliseconds(500)))
        let adaptor = FakeAdaptor()
        let engine = try await makeEngine(writer: writer, adaptor: adaptor)
        _ = try await engine.startRecording(options: RecordingOptions())
        try await recordOneFrame(engine, adaptor)

        let changing = Task {
            try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
        }
        #expect(await eventually { await writer.markedFinished })
        await engine.setLifecyclePhase(.background)
        try await changing.value

        #expect(await engine.isGateOpen == false)
        await engine.close()
    }
}

/// Only a real writer fed by the real camera proves the closed file is a valid MP4.
@Suite("RecordingReconfigureStopDeviceTests", .serialized, .progressLogged)
struct RecordingReconfigureStopDeviceTests {

    @Test(
        "the MP4 cut short by a change is playable",
        arguments: [PipelineChange.cropEnabled, .resolution])
    func interruptedRecordingIsPlayable(_ change: PipelineChange) async throws {
        let engine = CameraEngine(initialPhase: .active)
        let caps = try await openLiveCameraForTest(engine)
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
        // Count frames, not time: another suite can hold the camera for a while.
        let pipeline = try #require(await engine.metalPipeline)
        let target = pipeline.frameNumber + 20
        for _ in 0..<200 where pipeline.frameNumber < target {
            try await Task.sleep(for: .milliseconds(100))
        }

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
}
