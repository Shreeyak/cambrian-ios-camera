import CoreMedia
import Foundation
import Testing

@testable import CameraKit

/// What the system does to the frames: the format description and the per-frame entries.
@Suite("SystemProcessingTests")
struct SystemProcessingTests {

    @Test("keeps the entries about processing, numbers and strings, and nothing else")
    func parsesEntries() {
        let metadata: [String: Any] = [
            "TemporalNoiseReductionBand0Strength": 255, "SpatialNoiseLevel": 1.5, "HDRMode": "off",
            "BinningFactor": 2, "SharpeningStrength": 3, "ToneCurve": "linear", "ispDGain": 256,
            "ExposureTime": 0.01, "NoiseTable": [1, 2], "ToneMap": ["a": 1], "HDRData": Data([1]),
            "NoiseRatio": Double.nan, "ToneGain": 2,
        ]

        #expect(
            SystemProcessing.entries(in: metadata) == [
                "SpatialNoiseLevel": .number(1.5), "HDRMode": .string("off"), "BinningFactor": .number(2),
                "SharpeningStrength": .number(3), "ToneCurve": .string("linear"),
            ])
    }

    @Test("a dictionary without such keys has no entries")
    func noEntries() {
        #expect(SystemProcessing.entries(in: [:]).isEmpty)
        #expect(SystemProcessing.entries(in: ["ExposureTime": 0.01]).isEmpty)
    }

    @Test("reads the strength and the entries from a frame's pixel buffer")
    func readsFrame() throws {
        var cache = FrameValuesCache()
        let buffer = try sampleBuffer(["TemporalNoiseReductionBand0Strength": 255, "BinningFactor": 2])

        let processing = cache.values(report: nil, attachment: SensorAttachment(sampleBuffer: buffer))?
            .systemProcessing

        #expect(processing?.temporalNoiseReductionStrength == 255)
        #expect(processing?.firstFrameEntries == ["BinningFactor": .number(2)])
    }

    @Test("the strength follows each frame and the entries stay those of the first")
    func followsStrength() throws {
        var cache = FrameValuesCache()
        func values(_ metadata: [String: Any]?) throws -> FrameValues? {
            cache.values(report: nil, attachment: SensorAttachment(sampleBuffer: try sampleBuffer(metadata)))
        }

        // A frame without the dictionary does not settle the entries.
        #expect(try values(nil) == nil)
        let first = try values(["TemporalNoiseReductionBand0Strength": 255, "NoiseLevel": 300])
        let same = try values(["TemporalNoiseReductionBand0Strength": 255, "NoiseLevel": 400])
        let changed = try values(["TemporalNoiseReductionBand0Strength": 100, "NoiseLevel": 500])
        let absent = try values(["NoiseLevel": 500])
        let bare = try values(nil)

        #expect(first === same)
        #expect(changed?.systemProcessing?.temporalNoiseReductionStrength == 100)
        #expect(changed?.systemProcessing?.firstFrameEntries == ["NoiseLevel": .number(300)])
        #expect(absent?.systemProcessing?.temporalNoiseReductionStrength == nil)
        #expect(absent?.systemProcessing?.firstFrameEntries == ["NoiseLevel": .number(300)])
        #expect(bare?.systemProcessing?.firstFrameEntries == ["NoiseLevel": .number(300)])
    }

    @Test("the frame's metadata carries the values, and stays within 24 bytes")
    func onFrameMetadata() {
        let processing = SystemProcessing(temporalNoiseReductionStrength: 255, firstFrameEntries: [:])

        #expect(CameraFrameMetadata(systemProcessing: processing).systemProcessing == processing)
        #expect(CameraFrameMetadata().systemProcessing == nil)
        #expect(MemoryLayout<CameraFrameMetadata>.size <= 24)
    }

    @Test("system processing survives encoding, with values as plain numbers and strings")
    func processingCodable() throws {
        let processing = SystemProcessing(
            temporalNoiseReductionStrength: 255, firstFrameEntries: ["a": .number(2), "b": .string("x")])
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys

        let data = try encoder.encode(processing)

        #expect(
            String(decoding: data, as: UTF8.self)
                == #"{"firstFrameEntries":{"a":2,"b":"x"},"temporalNoiseReductionStrength":255}"#)
        #expect(try JSONDecoder().decode(SystemProcessing.self, from: data) == processing)
        let bare = SystemProcessing(temporalNoiseReductionStrength: nil, firstFrameEntries: [:])
        #expect(try JSONDecoder().decode(SystemProcessing.self, from: encoder.encode(bare)) == bare)
    }

    @Test("the format description survives encoding")
    func formatCodable() throws {
        let info = CaptureFormatInfo(
            width: 4032, height: 3024, minFrameRate: 30, maxFrameRate: 30, formatMaxFrameRate: 60,
            pixelFormat: "420f", isVideoBinned: false, isVideoHDRSupported: true, isVideoHDREnabled: false,
            automaticallyAdjustsVideoHDREnabled: false, isLowLightBoostEnabled: false, colorSpace: "sRGB",
            videoStabilizationMode: nil, isGlobalToneMappingEnabled: false, minExposureDurationNs: 14_000,
            maxExposureDurationNs: 1_000_000_000, minISO: 40, maxISO: 3200,
            sessionPreset: "AVCaptureSessionPresetInputPriority", formatDescription: "<format>")

        let data = try JSONEncoder().encode(info)

        #expect(try JSONDecoder().decode(CaptureFormatInfo.self, from: data) == info)
    }

    private func sampleBuffer(_ metadata: [String: Any]?) throws -> CMSampleBuffer {
        var pixels: CVPixelBuffer?
        CVPixelBufferCreate(nil, 16, 16, kCVPixelFormatType_32BGRA, nil, &pixels)
        let image = try #require(pixels)
        if let metadata {
            CVBufferSetAttachment(image, "MetadataDictionary" as CFString, metadata as CFDictionary, .shouldPropagate)
        }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: nil, imageBuffer: image, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var buffer: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: nil, imageBuffer: image, formatDescription: try #require(format), sampleTiming: &timing,
            sampleBufferOut: &buffer)
        return try #require(buffer)
    }
}
