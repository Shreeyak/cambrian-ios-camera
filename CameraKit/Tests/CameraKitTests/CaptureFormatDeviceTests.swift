import FrameTransport
import Testing

@testable import CameraKit

/// The format description and the noise-reduction strength, read from the real camera.
@Suite("CaptureFormatDeviceTests", .serialized, .progressLogged, .usesCamera)
struct CaptureFormatDeviceTests {

    @Test("the format is there when `.streaming` is first observed")
    func formatAtStreaming() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let states = await engine.stateStream()
        // Reads inside the observer: a read after `open` returns would be too late to show a gap.
        let observed = Task { () -> CaptureFormatInfo? in
            for await state in states where state == .streaming {
                return await engine.currentCaptureFormatSnapshot()
            }
            return nil
        }
        defer { observed.cancel() }
        _ = try await engine.open()

        #expect(await observed.value != nil)
        await engine.close()
    }

    @Test("a resolution change updates the format before the new size is reported")
    func formatFollowsResolution() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let configurations = await engine.streamConfigurationStream()
        let capabilities = try await engine.open()
        let size = try #require(
            capabilities.supportedSizes.first { $0 != capabilities.activeCaptureResolution })
        let observed = Task { () -> CaptureFormatInfo? in
            for await configuration in configurations where configuration.activeCaptureResolution == size {
                return await engine.currentCaptureFormatSnapshot()
            }
            return nil
        }
        defer { observed.cancel() }

        try await engine.setResolution(size: size)

        let format = try #require(await engine.currentCaptureFormatSnapshot())
        #expect(format.width == size.width)
        #expect(format.height == size.height)
        let atEvent = await observed.value
        #expect(atEvent?.width == size.width)
        #expect(atEvent?.height == size.height)
        await engine.close()
    }

    /// Known limitation: the noise-reduction strength is an undocumented key that some hardware
    /// or system versions may not write, so it is printed and not asserted.
    @Test("an open camera reports its format, and its frames can be read for noise reduction")
    func formatAndStrength() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let capabilities = try await engine.open()

        let format = try #require(await engine.currentCaptureFormatSnapshot())
        #expect(format.width == capabilities.activeCaptureResolution.width)
        #expect(format.height == capabilities.activeCaptureResolution.height)
        #expect(format.maxFrameRate.rounded() == Double(capabilities.activeFrameRate))
        #expect(!format.pixelFormat.isEmpty)
        #expect(!format.formatDescription.isEmpty)
        // The snapshot is read before the camera starts; the running camera must agree.
        let session = try #require(await engine.cameraSession)
        let running = try #require(session.sessionQueue.sync { session.readCaptureFormatInfo() })
        #expect(format.colorSpace == running.colorSpace)
        #expect(format.videoStabilizationMode == running.videoStabilizationMode)

        let frames = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        var processing: SystemProcessing?
        var seen = 0
        for try await frame in frames {
            processing = (frame.metadata as? CameraFrameMetadata)?.systemProcessing
            seen += 1
            if processing?.temporalNoiseReductionStrength != nil || seen == 60 { break }
        }
        print("[CaptureFormatDeviceTests] \(format.logLine) processing=\(String(describing: processing))")

        await engine.close()
        #expect(await engine.currentCaptureFormatSnapshot() == nil)
    }
}
