import FrameTransport
import Testing

@testable import CameraKit

/// The format description and the noise-reduction strength, read from the real camera.
@Suite("CaptureFormatDeviceTests", .serialized, .progressLogged, .usesCamera)
struct CaptureFormatDeviceTests {

    @Test("an open camera reports its format, and its frames their noise reduction")
    func formatAndStrength() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let capabilities = try await engine.open()

        let format = try #require(await engine.currentCaptureFormatSnapshot())
        #expect(format.width == capabilities.activeCaptureResolution.width)
        #expect(format.height == capabilities.activeCaptureResolution.height)
        #expect(format.maxFrameRate.rounded() == Double(capabilities.activeFrameRate))
        #expect(!format.pixelFormat.isEmpty)
        #expect(!format.formatDescription.isEmpty)

        let frames = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        var processing: SystemProcessing?
        var seen = 0
        for try await frame in frames {
            processing = (frame.metadata as? CameraFrameMetadata)?.systemProcessing
            seen += 1
            if processing?.temporalNoiseReductionStrength != nil || seen == 60 { break }
        }
        #expect(processing?.temporalNoiseReductionStrength != nil)
        print("[CaptureFormatDeviceTests] \(format.logLine) processing=\(String(describing: processing))")

        await engine.close()
        #expect(await engine.currentCaptureFormatSnapshot() == nil)
    }
}
