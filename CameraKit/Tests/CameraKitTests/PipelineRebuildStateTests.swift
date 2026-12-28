import CoreVideo
import Foundation
import FrameTransport
import Metal
import Testing

@testable import CameraKit

/// Every field differs from `.identity`, so a rebuild that drops any part of the
/// grade or the linear-light normalization changes the uniform.
private let nonIdentityGrade = ProcessingParameters(
    brightness: 0.1, contrast: 0.3, saturation: -0.4, gamma: 1.3,
    blackPointR: 0.02, blackPointG: 0.03, blackPointB: 0.04, blackPointEnabled: true,
    wbChromaR: 1.2, wbChromaG: 1.0, wbChromaB: 0.85, wbChromaEnabled: true,
    whitePointLevel: 1.1, whitePointEnabled: true)

/// Runs `body`, then restores the app's persisted processing parameters.
///
/// `setProcessingParams` persists from a detached task, so this waits for that
/// write to land before restoring over it.
private func preservingPersistedProcessing(
    writes params: ProcessingParameters, _ body: () async throws -> Void
) async throws {
    let saved = SettingsPersistence.loadProcessing()
    let result: Result<Void, any Error>
    do {
        try await body()
        result = .success(())
    } catch {
        result = .failure(error)
    }
    for _ in 0..<50 where SettingsPersistence.loadProcessing() != params {
        try? await Task.sleep(for: .milliseconds(10))
    }
    SettingsPersistence.saveProcessing(saved ?? .identity)
    try result.get()
}

/// Opens the live camera, retrying when another suite holds it.
///
/// Swift Testing runs suites in parallel and only one capture session can own the
/// camera, so a first-frame timeout here means contention, not a defect. An
/// interruption event from the timed-out session can arrive after `open` closed the
/// engine and mark it open again, so the retry closes it first.
func openLiveCameraForTest(
    _ engine: CameraEngine, configuration: OpenConfiguration = OpenConfiguration()
) async throws -> SessionCapabilities {
    for _ in 0..<15 {
        do {
            return try await engine.open(configuration: configuration)
        } catch EngineError.sessionLifecycleTimeout {
            try await Task.sleep(for: .seconds(1))
            await engine.close()
        } catch EngineError.alreadyOpen {
            await engine.close()
        }
    }
    return try await engine.open(configuration: configuration)
}

/// A crop change builds a new `MetalPipeline`; the engine's grade and frame
/// numbering must survive it.
///
/// Runs the real `setCropRegion` / `setCropEnabled` against a camera-less engine
/// and checks rendered pixels, not the engine's own mirror of the parameters.
@Suite("PipelineRebuildStateTests", .serialized, .progressLogged)
struct PipelineRebuildStateTests {

    private static let captureSize = Size(width: 256, height: 192)

    private func makeEngine() async throws -> CameraEngine {
        let engine = CameraEngine(initialPhase: .active)
        await engine._markOpenForTest()
        try await engine._installPipelineForTest(captureSize: Self.captureSize)
        return engine
    }

    /// Renders one uniform-color frame and returns the delivered BGRA bytes.
    private func renderSolidPixel(_ pipeline: MetalPipeline) throws -> [UInt8] {
        let sample = try makeSolidYUVSampleBufferForRgba8Tests(
            width: Self.captureSize.width, height: Self.captureSize.height,
            y: 150, cb: 100, cr: 170)
        try pipeline.renderFrame(sampleBuffer: sample)
        pipeline.lastCommandBuffer?.waitUntilCompleted()
        let buffer = try #require(pipeline.latestProcessedBufferForTest)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer))
        let bytes = base.assumingMemoryBound(to: UInt8.self)
        return (0..<4).map { bytes[$0] }
    }

    @Test("a crop change keeps the grade in the rendered pixels")
    func cropRebuildKeepsGrade() async throws {
        try await preservingPersistedProcessing(writes: nonIdentityGrade) {
            let engine = try await makeEngine()
            let original = try #require(await engine.metalPipeline)
            let ungraded = try renderSolidPixel(original)

            await engine.setProcessingParams(nonIdentityGrade)
            let graded = try renderSolidPixel(original)
            #expect(graded != ungraded, "the grade must be visible for this test to mean anything")

            try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
            let cropped = try #require(await engine.metalPipeline)
            #expect(cropped !== original)
            #expect(try renderSolidPixel(cropped) == graded)

            try await engine.setCropEnabled(false)
            let fullFrame = try #require(await engine.metalPipeline)
            #expect(fullFrame !== cropped)
            #expect(try renderSolidPixel(fullFrame) == graded)
        }
    }

    /// `Frame.index` is documented as monotonic within a session, and a crop change
    /// does not end the session.
    @Test("a crop change does not restart Frame.index")
    func cropRebuildKeepsFrameIndexMonotonic() async throws {
        let engine = try await makeEngine()
        let stream = await engine.consumers.subscribe(
            stream: .primary, buffering: .keepBuffered(depth: 8))

        let original = try #require(await engine.metalPipeline)
        for _ in 0..<3 { _ = try renderSolidPixel(original) }
        try await engine.setCropRegion(Rect(x: 32, y: 16, width: 128, height: 96))
        let cropped = try #require(await engine.metalPipeline)
        for _ in 0..<2 { _ = try renderSolidPixel(cropped) }

        var indices: [UInt64] = []
        for try await frame in stream {
            indices.append(frame.index)
            if indices.count == 5 { break }
        }
        #expect(indices == [0, 1, 2, 3, 4])
    }
}

/// `setResolution` reconfigures the capture device, so its rebuild needs the live
/// camera.
@Suite("PipelineRebuildStateDeviceTests", .serialized, .progressLogged)
struct PipelineRebuildStateDeviceTests {

    @Test("resolution and crop changes keep the grade on the live pipeline")
    func liveRebuildsKeepGrade() async throws {
        try await preservingPersistedProcessing(writes: nonIdentityGrade) {
            let engine = CameraEngine(initialPhase: .active)
            let caps = try await openLiveCameraForTest(engine)
            await engine.setProcessingParams(nonIdentityGrade)
            let opened = try #require(await engine.metalPipeline)

            let target = try #require(
                caps.supportedSizes.last { $0 != caps.activeCaptureResolution })
            try await engine.setResolution(size: target)
            let resized = try #require(await engine.metalPipeline)
            #expect(resized !== opened)
            #expect(resized.captureSize == target)
            #expect(resized.uniforms.withLock { $0.color } == ColorUniform(nonIdentityGrade))

            try await engine.setCropEnabled(true)
            let cropped = try #require(await engine.metalPipeline)
            #expect(cropped !== resized)
            #expect(cropped.uniforms.withLock { $0.color } == ColorUniform(nonIdentityGrade))

            await engine.close()
        }
    }
}
