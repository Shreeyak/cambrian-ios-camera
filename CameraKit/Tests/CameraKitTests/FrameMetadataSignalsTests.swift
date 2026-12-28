// FrameMetadataSignalsTests — verification for the frame-metadata-signals change.
//
// Covers the pure mapping seams (no device required):
//   • DeviceStateSnapshot → CameraFrameMetadata convergence mapping (settled etc.)
//   • the typed/JSON split: grade params live in FrameDiagnostics JSON only, never
//     as typed CameraFrameMetadata fields.
//   • the camera's values: a frame's own exposure from its buffer, kept apart from
//     the device's report.
import CoreMedia
import Foundation
import ImageIO
import Testing

@testable import CameraKit

@Suite struct FrameMetadataSignalsTests {

    // Helper: a snapshot with all-converged defaults, overridable per axis.
    private func snapshot(
        adjustingFocus: Bool = false,
        adjustingWB: Bool = false,
        adjustingExposure: Bool = false
    ) -> DeviceStateSnapshot {
        DeviceStateSnapshot(
            iso: 100,
            exposureDurationNs: 16_000_000,
            lensPosition: 0.5,
            whiteBalanceGains: WhiteBalanceGains(red: 1.9, green: 1.0, blue: 1.6),
            isAdjustingExposure: adjustingExposure,
            isAdjustingFocus: adjustingFocus,
            isAdjustingWhiteBalance: adjustingWB,
            isExposureLocked: true,
            isWhiteBalanceLocked: true,
            systemPressureLevel: .nominal,
            readNs: 77)
    }

    private func metadata(_ snapshot: DeviceStateSnapshot) -> CameraFrameMetadata {
        CameraFrameMetadata(exposure: nil, report: DeviceReport(snapshot))
    }

    // 4.1 — a mid-autofocus frame is not settled and reports the adjusting axis.
    @Test func midAutofocusIsNotSettled() {
        let meta = metadata(snapshot(adjustingFocus: true))
        #expect(meta.focusState == .adjusting)
        #expect(meta.settled == false)
    }

    // 4.1 — all three axes converged → settled.
    @Test func allConvergedIsSettled() {
        let meta = metadata(snapshot())
        #expect(meta.focusState == .converged)
        #expect(meta.wbState == .settled)
        #expect(meta.exposureState == .converged)
        #expect(meta.settled == true)
    }

    // 4.1 — settled is the conjunction: any single unconverged axis → not settled.
    @Test func anyUnconvergedAxisBreaksSettled() {
        #expect(metadata(snapshot(adjustingWB: true)).settled == false)
        #expect(metadata(snapshot(adjustingExposure: true)).settled == false)
        #expect(metadata(snapshot(adjustingFocus: true)).settled == false)
    }

    // 4.1 — pre-snapshot default is fail-safe: unknown everywhere, not settled.
    @Test func defaultMetadataIsUnknownAndNotSettled() {
        let meta = CameraFrameMetadata()
        #expect(meta.focusState == .unknown)
        #expect(meta.wbState == .unknown)
        #expect(meta.exposureState == .unknown)
        #expect(meta.settled == false)
    }

    // 4.2 — grade params appear ONLY in the 3 Hz JSON diagnostics payload.
    @Test func gradeParamsAreInJSONOnly() throws {
        let processing = ProcessingParameters(
            brightness: 0.25, contrast: -0.5, saturation: 0.1, gamma: 1.2,
            blackPointR: 0.02, blackPointG: 0.03, blackPointB: 0.04,
            blackPointEnabled: true)
        let crop = Rect(x: 240, y: 0, width: 1440, height: 1440)
        let json = FrameDiagnostics.json(
            snapshot: snapshot(), processing: processing, crop: crop)

        // Grade params + crop + WB gains present in the JSON.
        for key in [
            "brightness", "contrast", "saturation", "gamma",
            "blackPointEnabled", "blackPointR", "blackPointG", "blackPointB",
            "cropX", "cropY", "cropW", "cropH",
            "wbGainR", "wbGainG", "wbGainB",
            "afAdjusting", "wbAdjusting", "aeAdjusting",
        ] {
            #expect(json.contains("\"\(key)\""), "diagnostics JSON missing key \(key)")
        }
        #expect(json.contains("0.25"))  // brightness value carried
        #expect(json.contains("1440"))  // crop dimension carried

        // The typed per-frame metadata carries NONE of the grade params.
        // (Compile-time: CameraFrameMetadata has no brightness/contrast/etc.
        // members. This assertion documents intent.)
        let meta = metadata(snapshot())
        let device = try #require(meta.device)
        let fieldNames = [Mirror(reflecting: meta), Mirror(reflecting: device)]
            .flatMap { $0.children.compactMap(\.label) }
        for forbidden in ["brightness", "contrast", "saturation", "gamma", "cropRegion"] {
            #expect(!fieldNames.contains(forbidden))
        }
    }

    // MARK: - The camera's values

    @Test func deviceReportReachesTheMetadata() throws {
        let device = try #require(metadata(snapshot()).device)
        #expect(device.reportedNs == 77)
        #expect(device.iso == 100)
        #expect(device.exposureDurationNs == 16_000_000)
        #expect(device.lensPosition == 0.5)
        #expect(device.whiteBalanceGains == WhiteBalanceGains(red: 1.9, green: 1.0, blue: 1.6))
        #expect(device.isExposureLocked)
        #expect(!device.isFocusLocked)
        #expect(device.isWhiteBalanceLocked)
    }

    // A polled value must never pass for a value of this very frame.
    @Test func deviceValuesDoNotStandInForAMissingFrameExposure() {
        let meta = metadata(snapshot())
        #expect(meta.exposure == nil)
        #expect(meta.device != nil)
    }

    @Test func theFramesOwnExposureIsKeptBesideTheDevices() {
        let exposure = FrameExposure(durationNs: 4_000_000, gain: 17.8, exifISO: 320)
        let meta = CameraFrameMetadata(exposure: exposure, report: DeviceReport(snapshot()))
        #expect(meta.exposure == exposure)
        #expect(meta.device?.iso == 100)
        #expect(meta == CameraFrameMetadata(exposure: exposure, report: DeviceReport(snapshot())))
        #expect(meta != metadata(snapshot()))
    }

    // Above 24 bytes, every frame's `any FrameMetadata` would need a heap allocation.
    @Test func metadataFitsInsideAFrame() {
        #expect(MemoryLayout<CameraFrameMetadata>.size <= 24)
    }

    private func buffer(exif: [CFString: Any]?, sensor: [String: Any]? = nil) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixels)
        let image = try #require(pixels)
        if let sensor {
            CVBufferSetAttachment(image, "MetadataDictionary" as CFString, sensor as CFDictionary, .shouldPropagate)
        }
        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo.invalid
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try #require(format), sampleTiming: &timing,
            sampleBufferOut: &buffer)
        let made = try #require(buffer)
        if let exif {
            CMSetAttachment(
                made, key: kCGImagePropertyExifDictionary, value: exif as CFDictionary,
                attachmentMode: kCMAttachmentMode_ShouldPropagate)
        }
        return made
    }

    /// What an iPad (A16) wrote on frames whose device ISO was 720.0, 399.88 and 18.35.
    @Test(arguments: [(2048, 1300, 0.004086, 720.0), (2048, 722, 0.000985, 399.88), (261, 260, 0.004096, 18.35)])
    func exposureIsReadFromTheBuffer(analog: Int, processor: Int, seconds: Double, deviceISO: Double) throws {
        let exif: [CFString: Any] = [
            // Rounded to a whole fraction of a second, as in the camera's own record.
            kCGImagePropertyExifExposureTime: 1 / (1 / seconds).rounded(), kCGImagePropertyExifISOSpeedRatings: [640],
        ]
        let sensor: [String: Any] = [
            "ExposureTime": seconds, "AGC": analog, "sensorDGain": 256, "ispDGain": processor,
            "ispDGainRangeExpansionFactor": 1.015625,
        ]
        let exposure = try #require(FrameExposure(sampleBuffer: try buffer(exif: exif, sensor: sensor)))
        #expect(exposure.durationNs == Int64((seconds * 1e9).rounded()))
        #expect(exposure.exifISO == 640)
        let gain = try #require(exposure.gain)
        // 18 is this camera's lowest ISO.
        #expect(abs(Double(gain) * 18 - deviceISO) < 0.01)
        #expect(CameraFrameMetadata(exposure: exposure, report: nil).exposure == exposure)
    }

    @Test func exposureFallsBackToTheExifRecord() throws {
        let exif: [CFString: Any] = [
            kCGImagePropertyExifExposureTime: 0.004, kCGImagePropertyExifISOSpeedRatings: [640],
        ]
        let expected = FrameExposure(durationNs: 4_000_000, gain: nil, exifISO: 640)
        #expect(FrameExposure(sampleBuffer: try buffer(exif: exif)) == expected)
        #expect(FrameExposure(sampleBuffer: try buffer(exif: exif, sensor: ["AGC": 2048])) == expected)
        #expect(CameraFrameMetadata(exposure: expected, report: nil).exposure == expected)
    }

    @Test func aBufferWithoutExposureGivesNone() throws {
        #expect(FrameExposure(sampleBuffer: try buffer(exif: nil)) == nil)
        #expect(FrameExposure(sampleBuffer: try buffer(exif: [:])) == nil)
        #expect(FrameExposure(sampleBuffer: try buffer(exif: [kCGImagePropertyExifExposureTime: 0.004])) == nil)
        let zero: [CFString: Any] = [
            kCGImagePropertyExifExposureTime: 0, kCGImagePropertyExifISOSpeedRatings: [720],
        ]
        #expect(FrameExposure(sampleBuffer: try buffer(exif: zero)) == nil)
    }

    // MARK: - Capture time

    @Test func captureTimesKeepEveryNanosecond() {
        // Through seconds in a Double, large times lose their last digits.
        let ns: Int64 = 8_640_000_123_456_789
        #expect(CMTime(value: ns, timescale: 1_000_000_000).timestampNanoseconds == ns)
        #expect(CMTime(value: 1, timescale: 3).timestampNanoseconds == 333_333_333)
        #expect(CMTime.invalid.timestampNanoseconds == 0)
        #expect(CMTime.positiveInfinity.timestampNanoseconds == 0)
    }

    // The diagnostics builder is deterministic given equal inputs (stable for
    // assertions / diffing).
    @Test func diagnosticsJSONIsDeterministic() {
        let a = FrameDiagnostics.json(
            snapshot: snapshot(), processing: ProcessingParameters(), crop: nil)
        let b = FrameDiagnostics.json(
            snapshot: snapshot(), processing: ProcessingParameters(), crop: nil)
        #expect(a == b)
    }
}
