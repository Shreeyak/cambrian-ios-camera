import CoreVideo
import Foundation
import Metal
import Synchronization
import Testing

@testable import CameraKit

/// What the recorder is told to write and what the tracker image looks like at its border.
///
/// No test here opens the camera.
@Suite("RecordingSizeAndTrackerEdgeTests", .serialized, .progressLogged)
struct RecordingSizeAndTrackerEdgeTests {

    /// Holds the size the engine asked the asset writer for.
    private final class SizeBox: Sendable {
        let size = Mutex<Size?>(nil)
    }

    @Test("a recording under a crop is written at the crop size")
    func croppedRecordingUsesCropSize() async throws {
        let crop = Rect(x: 32, y: 16, width: 128, height: 96)
        let engine = CameraEngine(initialPhase: .active)
        await engine._markOpenForTest()
        await engine._installLifecycleTestHookForTest()
        try await engine._installPipelineForTest(captureSize: Size(width: 256, height: 192))
        try await engine.setCropRegion(crop)

        let asked = SizeBox()
        let writer = FakeAssetWriter()
        let adaptor = FakeAdaptor()
        await engine._setAssetWriterFactoryForTest { _, size, _, _ in
            asked.size.withLock { $0 = size }
            return (writer, adaptor)
        }

        _ = try await engine.startRecording(options: RecordingOptions())

        #expect(asked.size.withLock { $0 } == Size(width: crop.width, height: crop.height))
        await engine.close()
    }

    @Test("the tracker image of a white frame is white up to its border")
    func trackerBorderStaysWhite() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let capture = Size(width: 1920, height: 1440)
        let consumers = ConsumerRegistry()
        let pipeline = try MetalPipeline(
            device: device, captureSize: capture, gateOpen: true, consumers: consumers)
        let frames = await consumers.subscribe(stream: .tracker, buffering: .latestWins)

        try pipeline.renderFrame(
            sampleBuffer: try makeSolidYUVSampleBufferForRgba8Tests(
                width: capture.width, height: capture.height, y: 255, cb: 128, cr: 128))
        for _ in 0..<200 where pipeline.latestTrackerBufferForTest == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        let tracker = try #require(pipeline.latestTrackerBufferForTest)

        CVPixelBufferLockBaseAddress(tracker, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(tracker, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(tracker))
            .assumingMemoryBound(to: UInt8.self)
        let rowBytes = CVPixelBufferGetBytesPerRow(tracker)
        let width = CVPixelBufferGetWidth(tracker)
        let height = CVPixelBufferGetHeight(tracker)
        // Green channel of BGRA.
        func green(_ x: Int, _ y: Int) -> Int { Int(base[y * rowBytes + x * 4 + 1]) }

        let centre = green(width / 2, height / 2)
        #expect(centre >= 253, "centre \(centre)")
        let border = [
            green(0, 0), green(width - 1, 0), green(0, height - 1), green(width - 1, height - 1),
            green(width / 2, 0), green(width / 2, height - 1),
            green(0, height / 2), green(width - 1, height / 2),
        ]
        #expect(border.allSatisfy { $0 >= 253 }, "border \(border)")
        withExtendedLifetime(frames) {}
    }
}
