import CoreGraphics
import CoreMedia
import CoreVideo
import Foundation
import Metal
import Testing
import os

@testable import CameraKit

// MARK: - Phase 2 §2b — Engine-side calibration

@Suite("Stage 13 Calibration")
struct Stage13CalibrationTests {

    @Test("calibrateWhite throws .notOpen pre-open")
    func calibrateWBThrowsNotOpenBeforeOpen() async {
        let engine = CameraEngine(initialPhase: .active)
        await #expect(throws: EngineError.self) {
            _ = try await engine.calibrateWhite(whitePoint: true)
        }
    }

    @Test("calibrateBlack throws .notOpen pre-open")
    func calibrateBPThrowsNotOpenBeforeOpen() async {
        let engine = CameraEngine(initialPhase: .active)
        await #expect(throws: EngineError.self) {
            _ = try await engine.calibrateBlack()
        }
    }
}

// MARK: - White calibration at a sample point

@Suite("Calibration sample point")
struct CalibrationSamplePointTests {
    /// The crops the recorder uses, and one image that is not square.
    static let sizes = [
        Size(width: 1440, height: 1440), Size(width: 1080, height: 1080), Size(width: 540, height: 540),
        Size(width: 512, height: 512), Size(width: 640, height: 480),
    ]

    @Test("patch sides of the recorder's crops", arguments: zip(sizes, [44, 33, 17, 16, 16]))
    func side(size: Size, side: Int) {
        let region = CalibrationSample.region(around: nil, in: size)
        #expect(region.width == side)
        #expect(region.height == side)
    }

    @Test("no point, and the middle point, read the patch that was read before points existed", arguments: sizes)
    func centre(size: Size) {
        let region = CalibrationSample.region(around: nil, in: size)
        #expect(region.x == (size.width - region.width) / 2)
        #expect(region.y == (size.height - region.height) / 2)
        #expect(CalibrationSample.region(around: CGPoint(x: 0.5, y: 0.5), in: size) == region)
    }

    @Test("corners and points outside the image give the patch in that corner", arguments: sizes)
    func corners(size: Size) {
        let side = CalibrationSample.region(around: nil, in: size).width
        let right = size.width - side
        let bottom = size.height - side
        for (x, y, left, top) in [
            (0.0, 0.0, 0, 0), (1, 0, right, 0), (0, 1, 0, bottom), (1, 1, right, bottom),
            (-3, 0.0, 0, 0), (7, 7, right, bottom),
        ] {
            let region = CalibrationSample.region(around: CGPoint(x: x, y: y), in: size)
            #expect(region == Rect(x: left, y: top, width: side, height: side), "point \(x), \(y)")
        }
    }

    @Test("away from the edges the patch is centred on the point", arguments: sizes)
    func interior(size: Size) {
        let region = CalibrationSample.region(around: CGPoint(x: 0.25, y: 0.75), in: size)
        #expect(abs(Double(region.x) + Double(region.width) / 2 - 0.25 * Double(size.width)) <= 1)
        #expect(abs(Double(region.y) + Double(region.height) / 2 - 0.75 * Double(size.height)) <= 1)
    }

    @Test("the reported fractions are those of the pixels")
    func fractions() {
        let sample = CalibrationSample(
            region: Rect(x: 128, y: 384, width: 16, height: 16), imageSize: Size(width: 512, height: 512),
            beforeTimestampNs: 1, afterTimestampNs: 2)
        #expect(sample.normalizedRegion == CGRect(x: 0.25, y: 0.75, width: 0.03125, height: 0.03125))
    }

    @Test("a point that is not a number is refused")
    func notANumber() async {
        let engine = CameraEngine(initialPhase: .active)
        #expect(await failure(of: engine, at: CGPoint(x: CGFloat.nan, y: 0.5)) == .invalidPoint)
    }

    /// Every sampled point of a cropped, mirrored frame, against the same square of the delivered image.
    ///
    /// The picture is a ramp along one axis, so a wrong place, a missing mirror and swapped
    /// axes each change the value. The expected value is worked out from the source picture,
    /// and the delivered BGRA image is averaged on the CPU as a second reference.
    @Test("the sampler reads the square of the delivered image", arguments: [true, false])
    func samplerReadsTheDeliveredSquare(rampsAlongX: Bool) async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let capture = Size(width: 640, height: 480)
        let crop = Rect(x: 100, y: 40, width: 400, height: 240)
        let pipeline = try MetalPipeline(
            device: device, captureSize: capture, outputSize: Size(width: crop.width, height: crop.height),
            cropOrigin: (crop.x, crop.y), gateOpen: true, consumers: ConsumerRegistry())
        pipeline.setNaturalTapArmedForTest(true)
        func luma(_ x: Int, _ y: Int) -> UInt8 {
            UInt8(rampsAlongX ? x * 255 / (capture.width - 1) : y * 255 / (capture.height - 1))
        }
        try pipeline.renderFrame(sampleBuffer: frame(size: capture, timestampNs: 1000, luma: luma))
        await finished(pipeline)

        let tap = try #require(pipeline.latestNaturalTap)
        #expect(tap.timestampNs == 1000)
        let delivered = try #require(pipeline.latestProcessedBufferForTest)
        for x in [0, 0.2, 0.5, 0.8, 1] {
            for y in [0, 0.3, 0.5, 0.7, 1] {
                let region = CalibrationSample.region(
                    around: CGPoint(x: x, y: y), in: Size(width: crop.width, height: crop.height))
                let sampled = try await pipeline.samplePatch(region, of: tap)

                var source = 0.0
                for row in region.y..<(region.y + region.height) {
                    for column in region.x..<(region.x + region.width) {
                        // The delivered image is the crop, mirrored left to right.
                        source += Double(luma(crop.x + crop.width - 1 - column, crop.y + row))
                    }
                }
                source /= Double(region.width * region.height) * 255
                let shown = try deliveredGreen(delivered, in: region)
                // The ramp is symmetric within the square, so trimming its ends keeps the mean.
                #expect(abs(sampled.g - source) < 0.004, "point \(x), \(y): \(sampled.g), source \(source)")
                #expect(abs(sampled.g - shown) < 0.004, "point \(x), \(y): \(sampled.g), delivered \(shown)")
            }
        }
    }

    /// A held tap keeps its pixels while later frames are rendered.
    @Test("a tap that is held is not overwritten by later frames")
    func heldTapKeepsItsPixels() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = Size(width: 256, height: 256)
        let pipeline = try MetalPipeline(
            device: device, captureSize: size, gateOpen: true, consumers: ConsumerRegistry())
        pipeline.setNaturalTapArmedForTest(true)
        try pipeline.renderFrame(sampleBuffer: frame(size: size, timestampNs: 1) { _, _ in 200 })
        await finished(pipeline)
        let held = try #require(pipeline.latestNaturalTap)
        for index in 2..<20 {
            try pipeline.renderFrame(sampleBuffer: frame(size: size, timestampNs: Int64(index)) { _, _ in 20 })
            await finished(pipeline)
        }
        let region = CalibrationSample.region(around: nil, in: size)
        let old = try await pipeline.samplePatch(region, of: held)
        let new = try await pipeline.samplePatch(region, of: try #require(pipeline.latestNaturalTap))
        #expect(abs(old.g - 200.0 / 255) < 0.003)
        #expect(abs(new.g - 20.0 / 255) < 0.003)
    }

    @Test("without a new frame, calibration fails instead of reading the frame it holds")
    func refusesAnOldFrame() async throws {
        let engine = CameraEngine(initialPhase: .active)
        try await engine._installPipelineForTest(captureSize: Size(width: 256, height: 256))
        let pipeline = try #require(await engine.metalPipeline)
        let (buffer, texture) = try pipeline.texturePoolForTest.dequeuePoolTexture(
            pool: pipeline.naturalPoolForTest, width: 256, height: 256)
        try fillBufferUniform(buffer, r: 0.8, g: 0.8, b: 0.8, a: 1)
        pipeline.setLatestNaturalForTest(texture: texture)
        #expect(await failure(of: engine, at: CGPoint(x: 0.2, y: 0.2)) == .noFreshFrame)
    }

    @Test("the share of full pixels counts a pixel with one full channel")
    func fullShare() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = Size(width: 256, height: 256)
        let pipeline = try MetalPipeline(
            device: device, captureSize: size, gateOpen: true, consumers: ConsumerRegistry())
        pipeline.setNaturalTapArmedForTest(true)
        let grey = RgbSample(r: 0.5, g: 0.5, b: 0.5)
        try pipeline.renderFrame(
            sampleBuffer: frame(size: size, timestampNs: 1, left: grey, right: RgbSample(r: 1, g: 0.8, b: 0.8)))
        await finished(pipeline)
        let tap = try #require(pipeline.latestNaturalTap)
        // The pipeline mirrors the picture, and the middle of the image straddles both colours.
        for (x, share) in [(0.2, 1.0), (0.5, 0.5), (0.8, 0)] {
            let region = CalibrationSample.region(around: CGPoint(x: x, y: 0.5), in: size)
            let measured = try await pipeline.measurePatch(region, of: tap).fullShare
            // Between the two colours the chroma of the camera's picture is interpolated.
            #expect(abs(measured - share) < 0.1, "x \(x): \(measured)")
        }
    }

    @Test("the camera gets four frames to confirm new gains, and at least 400 ms")
    func applyDeadline() {
        for (fps, milliseconds) in [(60, 400), (30, 400), (10, 400), (5, 800), (1, 4000)] {
            let deadline = whiteBalanceApplyDeadline(frameDuration: CMTime(value: 1, timescale: Int32(fps)))
            #expect(abs(deadline / .milliseconds(1) - Double(milliseconds)) < 0.001, "\(fps) fps: \(deadline)")
        }
        #expect(whiteBalanceApplyDeadline(frameDuration: .invalid) == .milliseconds(400))
    }

    // MARK: With a simulated camera

    /// Light of the left and the right half of the simulated scene, before the gains.
    private static let left = (r: 0.30, g: 0.40, b: 0.20)
    private static let right = (r: 0.24, g: 0.40, b: 0.25)

    /// Each half needs other gains, so a sample of the wrong half, of an old frame or of the
    /// corrected picture gives other numbers than the ones worked out here from the light.
    @Test(
        "each half of the scene is sampled where it was tapped and gets its own gains",
        arguments: [(0.2, 43, left), (0.8, 196, right)])
    func calibratesOnTheTappedHalf(x: Double, regionX: Int, light: (r: Double, g: Double, b: Double)) async throws {
        try await withSimulatedCamera { engine, camera in
            let result = try await engine.calibrateWhite(at: CGPoint(x: x, y: 0.5))
            let sample = try #require(result.sample)
            #expect(sample.region == Rect(x: regionX, y: 120, width: 16, height: 16))
            #expect(sample.imageSize == Size(width: 256, height: 256))
            #expect(sample.beforeTimestampNs < sample.afterTimestampNs)

            func expectClose(_ sampled: RgbSample, _ gains: WhiteBalanceGains, _ what: String) {
                let expected = Self.seen(light, gains, level: 1)
                // 8-bit brightness and chroma can move a channel by about two levels.
                let isClose =
                    abs(sampled.r - expected.r) < 0.01 && abs(sampled.g - expected.g) < 0.01
                    && abs(sampled.b - expected.b) < 0.01
                #expect(isClose, "\(what): \(sampled), expected \(expected)")
            }
            let gains = camera.currentDeviceWBGains
            expectClose(result.before, camera.grayWorld, "before")
            expectClose(result.after, gains, "after")
            #expect(result.beforeGains == camera.grayWorld)
            #expect(result.afterGains == gains)
            #expect(result.refusal == nil)

            #expect(result.converged)
            #expect((1...2).contains(result.iterations))
            expectGrey(light, at: gains)
        }
    }

    /// Grey needs light times gain to be equal; 4% of display brightness is 9% of light.
    private func expectGrey(_ light: (r: Double, g: Double, b: Double), at gains: WhiteBalanceGains) {
        #expect(abs(Double(gains.red / gains.green) / (light.g / light.r) - 1) < 0.09, "\(gains)")
        #expect(abs(Double(gains.blue / gains.green) / (light.g / light.b) - 1) < 0.09, "\(gains)")
    }

    // MARK: balanceWhite

    /// Every third frame is nearly dark, as with a short exposure under a lamp on 50 Hz mains.
    @Test("a flickering lamp does not mislead the gains", .timeLimit(.minutes(1)))
    func flickeringLamp() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        scene.withLock {
            $0.flicker = [0.05, 0.9, 1]
            // Slow enough for the engine to see every frame.
            $0.frameInterval = .milliseconds(20)
        }
        try await withSimulatedCamera(scene) { engine, camera in
            let result = try await engine.balanceWhite(at: CGPoint(x: 0.2, y: 0.5))
            #expect(result.refusal == nil && result.converged)
            expectGrey(Self.left, at: camera.currentDeviceWBGains)
        }
    }

    @Test("a balance goes as far as it is asked to", arguments: WhiteBalanceStep.allCases)
    func lastStep(_ step: WhiteBalanceStep) async throws {
        try await withSimulatedCamera { engine, camera in
            // An earlier correction, which only the last two steps may replace.
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))
            var processing = try #require(await engine.currentProcessingParametersSnapshot())
            processing.brightness = 0.1
            await engine.setProcessingParams(processing)

            let result = try await engine.balanceWhite(at: CGPoint(x: 0.2, y: 0.5), upTo: step)
            #expect(result.refusal == nil)
            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == result.afterGains)
            #expect(state.gains == camera.currentDeviceWBGains)
            let new = try #require(await engine.currentProcessingParametersSnapshot())
            if step == .hardwareGains {
                #expect(new == processing)
            } else {
                let residual = CalibrationCompute.whiteBalanceResidual(whiteSample: result.after)
                #expect(state.chroma == residual.chroma && state.whitePointLevel == residual.level)
                #expect(state.isChromaEnabled)
                #expect(state.isWhitePointEnabled == (step == .whitePoint))
                #expect(new.brightness == processing.brightness)
            }
        }
    }

    /// Patches that `balanceWhite` refuses: the light of the patch, and the brightness of the lamp.
    private static let unsuitable:
        [(reason: WhiteBalanceRefusal, light: (r: Double, g: Double, b: Double), level: Double)] = [
            (.coloured, (r: 0.60, g: 0.03, b: 0.02), 1), (.tooDark, left, 0.01), (.tooBright, left, 1000),
        ]

    @Test(
        "a refused patch leaves the white balance as it was, and no other gains are tried",
        arguments: unsuitable, [false, true])
    func refuses(
        patch: (reason: WhiteBalanceRefusal, light: (r: Double, g: Double, b: Double), level: Double), isLocked: Bool
    ) async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            if isLocked { _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5)) }
            let state = try await engine.whiteBalanceSnapshot()
            let processing = await engine.currentProcessingParametersSnapshot()
            let gains = camera.currentDeviceWBGains
            scene.withLock {
                $0.right = patch.light
                $0.light = patch.level
                $0.lockedGains = []
            }

            let result = try await engine.balanceWhite(at: CGPoint(x: 0.8, y: 0.5))
            #expect(result.refusal == patch.reason)
            #expect(!result.converged && result.iterations == 0)
            #expect(result.after == result.before)
            #expect(result.beforeGains == gains && result.afterGains == gains)
            #expect(scene.withLock { $0.lockedGains.allSatisfy { $0 == gains } })
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == state)
            #expect(await engine.currentProcessingParametersSnapshot() == processing)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == (isLocked ? .manual : .auto))
        }
    }

    @Test(
        "cancelling the task brings back the gains, the mode and the correction", .timeLimit(.minutes(1)),
        arguments: [false, true])
    func cancelledByItsTask(isLocked: Bool) async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            if isLocked { _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5)) }
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            let balancing = Task { try await engine.balanceWhite(at: CGPoint(x: 0.8, y: 0.5)) }
            while camera.currentDeviceWBGains == gains { try await Task.sleep(for: .milliseconds(1)) }
            balancing.cancel()
            await #expect(throws: CancellationError.self) { _ = try await balancing.value }

            // Automatic white balance has to start from the gains that it had reached.
            #expect(scene.withLock { $0.lockedGains.last } == gains)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == state)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == (isLocked ? .manual : .auto))
            // The engine takes the next call.
            #expect(try await engine.balanceWhite(at: CGPoint(x: 0.8, y: 0.5)).refusal == nil)
        }
    }

    @Test("a change of other settings during a balance keeps the gains on trial", .timeLimit(.minutes(1)))
    func otherSettingsDuringABalance() async throws {
        try await withSimulatedCamera { engine, camera in
            let balancing = Task { try await engine.balanceWhite(at: CGPoint(x: 0.2, y: 0.5)) }
            while camera.currentDeviceWBGains == camera.grayWorld { try await Task.sleep(for: .milliseconds(1)) }
            try await engine.updateSettings(CameraSettings(focusMode: .auto))
            #expect(camera.currentDeviceWBGains != camera.grayWorld)
            #expect(try await balancing.value.converged)
            expectGrey(Self.left, at: camera.currentDeviceWBGains)
        }
    }

    // MARK: Restoring

    @Test("during a restore, no other call reads or writes the white balance", .timeLimit(.minutes(1)))
    func nothingInterruptsARestore() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))

            scene.withLock { $0.holdsConfirmation = true }
            let restoring = Task { try await engine.restoreWhiteBalance(state) }
            while !scene.withLock({ $0.isConfirming }) { try await Task.sleep(for: .milliseconds(1)) }
            let calls: [(String, () async throws -> Void)] = [
                ("calibrateWhite", { _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5)) }),
                ("calibrateBlack", { _ = try await engine.calibrateBlack() }),
                ("snapshot", { _ = try await engine.whiteBalanceSnapshot() }),
                ("restore", { try await engine.restoreWhiteBalance(state) }),
                ("updateSettings", { try await engine.updateSettings(CameraSettings(wbMode: .auto)) }),
            ]
            for (name, call) in calls {
                do {
                    try await call()
                    Issue.record("\(name) was accepted")
                } catch EngineError.calibrationInProgress {}
            }
            // Settings that do not touch white balance are none of its business.
            try await engine.updateSettings(CameraSettings(focusMode: .auto))
            #expect(scene.withLock { $0.isConfirming })

            scene.withLock { $0.holdsConfirmation = false }
            try await restoring.value
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == state)
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))
        }
    }

    @Test("a calibration whose factors are all 1 can be switched off and on again")
    func neutralCalibrationCountsAsCalibrated() async throws {
        try await withSimulatedCamera { engine, _ in
            func snapshot(isCalibrated: Bool) -> WhiteBalanceSnapshot {
                WhiteBalanceSnapshot(
                    gains: WhiteBalanceGains(red: 1.5, green: 1, blue: 2), processing: .identity,
                    isCalibrated: isCalibrated)
            }
            try await engine.restoreWhiteBalance(snapshot(isCalibrated: true))
            // Another processing value must not take the calibration away.
            await engine.setProcessingParams(ProcessingParameters(brightness: 0.1))
            await engine.disableWhiteBalance()
            try await engine.enableWhiteBalance()
            try await engine.enableWhitePoint()
            #expect(try await engine.whiteBalanceSnapshot().isCalibrated)

            try await engine.restoreWhiteBalance(snapshot(isCalibrated: false))
            await #expect(throws: EngineError.self) { try await engine.enableWhiteBalance() }

            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            await engine.disableWhiteBalance()
            try await engine.enableWhiteBalance()
            await engine.clearWhiteBalance()
            await #expect(throws: EngineError.self) { try await engine.enableWhiteBalance() }
        }
    }

    @Test("after automatic white balance, a calibration comes back by locking and enabling both parts")
    func relockingNeedsEnabling() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            try await engine.updateSettings(CameraSettings(wbMode: .auto))
            #expect(camera.currentDeviceWBGains == camera.grayWorld)
            try await engine.updateSettings(CameraSettings(wbMode: .manual))
            #expect(camera.currentDeviceWBGains == gains)
            #expect(await engine.currentProcessingParametersSnapshot()?.wbChromaEnabled == false)
            #expect(await engine.currentProcessingParametersSnapshot()?.whitePointEnabled == false)

            try await engine.enableWhiteBalance()
            try await engine.enableWhitePoint()
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("cancelling brings back the calibration that was in force")
    func restoresACalibration() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            // Processing that has nothing to do with white balance must survive the restore.
            var processing = try #require(await engine.currentProcessingParametersSnapshot())
            processing.brightness = 0.1
            await engine.setProcessingParams(processing)
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))
            #expect(camera.currentDeviceWBGains != gains)
            #expect(try await engine.whiteBalanceSnapshot() != state)

            try await engine.restoreWhiteBalance(state)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(await engine.currentProcessingParametersSnapshot() == processing)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .manual)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("cancelling the first calibration returns to automatic white balance without a correction")
    func restoresAutomaticWhiteBalance() async throws {
        try await withSimulatedCamera { engine, camera in
            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == nil)
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))
            try await engine.restoreWhiteBalance(state)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .auto)
            #expect(await engine.currentProcessingParametersSnapshot()?.wbChromaEnabled == false)
            #expect(await engine.currentProcessingParametersSnapshot()?.whitePointEnabled == false)
            #expect(camera.currentDeviceWBGains == camera.grayWorld)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test(
        "a black or clipped patch is calibrated with legal gains and a finite correction, and can be undone",
        arguments: [0, 0.0001, 0.01, 3, 1000])
    func acceptsAnyBrightness(light: Double) async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains
            scene.withLock { $0.light = light }

            for point in [CGPoint(x: 0.8, y: 0.5), nil] {
                _ = try await engine.calibrateWhite(at: point)
                let set = camera.currentDeviceWBGains
                let maxGain = camera.maxWhiteBalanceGain
                #expect([set.red, set.green, set.blue].allSatisfy { (1...maxGain).contains($0) }, "\(set)")
                let correction = try await engine.whiteBalanceSnapshot()
                let factors = [
                    correction.chroma.r, correction.chroma.g, correction.chroma.b, correction.whitePointLevel,
                ]
                #expect(factors.allSatisfy { $0.isFinite && $0 > 0 }, "\(factors)")
            }

            try await engine.restoreWhiteBalance(state)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("the correction of any sample is legal, also with channels at 0 or 1")
    func extremeSamples() {
        let values = [0, 1e-6, 0.02, 0.5, 1]
        for red in values {
            for green in values {
                for blue in values {
                    let sample = RgbSample(r: red, g: green, b: blue)
                    let residual = CalibrationCompute.whiteBalanceResidual(whiteSample: sample)
                    let factors = [residual.chroma.r, residual.chroma.g, residual.chroma.b].map { $0 * residual.level }
                    // The largest is the white target divided by the floor of 0.0001.
                    #expect(factors.allSatisfy { $0 > 0 && $0 < 10_000 }, "\(sample): \(factors)")
                }
            }
        }
    }

    @Test("one snapshot undoes two calibrations, and one that failed after another")
    func restoresAcrossSeveralCalibrations() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.5, y: 0.5))
            let armed = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5))
            try await engine.restoreWhiteBalance(armed)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == armed)

            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            let unconfirmed = try await engine.whiteBalanceSnapshot()
            let unconfirmedGains = camera.currentDeviceWBGains
            // The calibration gets its first frame, sets new gains, and then waits in vain.
            scene.withLock { $0.onlyWithGains = unconfirmedGains }
            #expect(await failure(of: engine, at: CGPoint(x: 0.8, y: 0.5)) == .noFreshFrame)
            // The failed call goes back one step only; the kept snapshot goes back to the start.
            #expect(camera.currentDeviceWBGains == unconfirmedGains)
            #expect(try await engine.whiteBalanceSnapshot() == unconfirmed)
            try await engine.restoreWhiteBalance(armed)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == armed)
        }
    }

    @Test("during a calibration, reading and restoring the white balance are refused")
    func noRestoreDuringACalibration() async throws {
        try await withSimulatedCamera { engine, _ in
            let state = try await engine.whiteBalanceSnapshot()
            let running = Task { try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5)) }
            // The calibration needs several frames, 5 ms apart.
            try await Task.sleep(for: .milliseconds(10))
            for call in [
                { _ = try await engine.whiteBalanceSnapshot() }, { try await engine.restoreWhiteBalance(state) },
            ] as [() async throws -> Void] {
                do {
                    try await call()
                    Issue.record("accepted")
                } catch EngineError.calibrationInProgress {}
            }
            _ = try await running.value
            try await engine.restoreWhiteBalance(state)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    /// The reopen restores the remembered settings, so they must not be the calibration's.
    @Test("a recovery during a calibration leaves the previous white balance to restore", .timeLimit(.minutes(1)))
    func recoveryDuringACalibration() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await engine.calibrateWhite(at: CGPoint(x: 0.2, y: 0.5))
            let settings = await engine.currentSettingsSnapshot()
            let processing = await engine.currentProcessingParametersSnapshot()

            // The second calibration tries other gains and then waits for a frame in vain.
            let gains = camera.currentDeviceWBGains
            let calibrating = Task { try await engine.calibrateWhite(at: CGPoint(x: 0.8, y: 0.5)) }
            while camera.currentDeviceWBGains == gains { try await Task.sleep(for: .milliseconds(1)) }
            scene.withLock { $0.onlyWithGains = WhiteBalanceGains(red: 0, green: 0, blue: 0) }
            #expect(await engine.currentSettingsSnapshot() != settings)
            await engine._teardownForRecoveryForTest()
            await #expect(throws: (any Error).self) { _ = try await calibrating.value }

            #expect(await engine.currentSettingsSnapshot() == settings)
            #expect(await engine.currentProcessingParametersSnapshot() == processing)
        }
    }

    /// The cause of a calibration that is expected to fail.
    private func failure(of engine: CameraEngine, at point: CGPoint) async -> WhiteBalanceCalibrationFailure? {
        do {
            _ = try await engine.calibrateWhite(at: point)
        } catch EngineError.whiteBalanceCalibrationFailed(let cause, _) {
            return cause
        } catch {
            Issue.record("threw \(error)")
        }
        return nil
    }

    /// What a test can change while the simulated camera runs.
    private struct Scene {
        /// Brightness of the lamp.
        var light = 1.0
        /// Light of the right half, before the gains.
        var right = CalibrationSamplePointTests.right
        /// Brightness of the lamp in each frame, over and over.
        var flicker = [1.0]
        /// How long the test waits between two frames, which say that they are 1/30 s apart.
        var frameInterval = Duration.milliseconds(5)
        /// When set, the camera delivers frames only while it has these gains.
        var onlyWithGains: WhiteBalanceGains?
        /// All gains that the engine asked the camera to confirm.
        var lockedGains: [WhiteBalanceGains] = []
        /// Time of the next frame, in nanoseconds.
        var nextNs = Self.frameNs
        static let frameNs: Int64 = 33_333_333
        /// Frames before `newGainsFromNs` still show the gains that were replaced last, as with the real camera.
        var replacedGains = WhiteBalanceGains(red: 1, green: 1, blue: 1)
        var newGainsFromNs: Int64 = 0
        /// While true, the camera does not confirm new gains.
        var holdsConfirmation = false
        var isConfirming = false
    }

    /// The colour the camera shows for a light, 0 to 1.
    private static func seen(
        _ light: (r: Double, g: Double, b: Double), _ gains: WhiteBalanceGains, level: Double
    ) -> RgbSample {
        func display(_ light: Double, _ gain: Float) -> Double { pow(min(1, light * Double(gain) * level), 1 / 2.2) }
        return RgbSample(
            r: display(light.r, gains.red), g: display(light.g, gains.green), b: display(light.b, gains.blue))
    }

    /// Runs `body` with an engine whose camera renders the two-coloured scene with the gains in force.
    ///
    /// New gains show from the third frame after they are set, and the camera names that frame.
    private func withSimulatedCamera(
        _ scene: OSAllocatedUnfairLock<Scene> = OSAllocatedUnfairLock(initialState: Scene()),
        _ body: (CameraEngine, FakeCaptureDeviceProviding) async throws -> Void
    ) async throws {
        let size = Size(width: 256, height: 256)
        let camera = FakeCaptureDeviceProviding(grayWorld: WhiteBalanceGains(red: 1.5, green: 1, blue: 1.8))
        camera.confirmGains = { [unowned camera] replaced in
            let fromNs = scene.withLock { scene in
                scene.replacedGains = replaced
                scene.lockedGains.append(camera.currentDeviceWBGains)
                scene.newGainsFromNs = scene.nextNs + 2 * Scene.frameNs
                scene.isConfirming = true
                return scene.newGainsFromNs
            }
            while scene.withLock({ $0.holdsConfirmation || $0.nextNs <= fromNs }) {
                try? await Task.sleep(for: .milliseconds(1))
            }
            scene.withLock { $0.isConfirming = false }
            return CMTime(value: fromNs, timescale: 1_000_000_000)
        }
        let engine = CameraEngine(initialPhase: .active)
        try await engine._installPipelineForTest(captureSize: size, camera: camera)
        await engine._markOpenForTest()
        await engine.setProcessingParams(.identity)
        let pipeline = try #require(await engine.metalPipeline)
        let rendering = Task {
            while !Task.isCancelled {
                let now = scene.withLock { scene in
                    defer { scene.nextNs += Scene.frameNs }
                    return scene
                }
                let level = now.light * now.flicker[Int(now.nextNs / Scene.frameNs) % now.flicker.count]
                let gains = now.nextNs < now.newGainsFromNs ? now.replacedGains : camera.currentDeviceWBGains
                if now.onlyWithGains == nil || now.onlyWithGains == gains {
                    // The pipeline mirrors the picture left to right, so the scene is built mirrored.
                    let sample = try frame(
                        size: size, timestampNs: now.nextNs, left: Self.seen(now.right, gains, level: level),
                        right: Self.seen(Self.left, gains, level: level))
                    try pipeline.renderFrame(sampleBuffer: sample)
                }
                try await Task.sleep(for: now.frameInterval)
            }
        }
        let outcome: Result<Void, any Error>
        do {
            outcome = .success(try await body(engine, camera))
        } catch {
            outcome = .failure(error)
        }
        rendering.cancel()
        _ = await rendering.result
        try outcome.get()
    }

    /// A camera frame with one colour in each half.
    private func frame(size: Size, timestampNs: Int64, left: RgbSample, right: RgbSample) throws -> CMSampleBuffer {
        func ycbcr(_ c: RgbSample) -> (y: UInt8, cb: UInt8, cr: UInt8) {
            // BT.601, full range, the inverse of the pipeline's decoding.
            let y = 0.299 * c.r + 0.587 * c.g + 0.114 * c.b
            func byte(_ value: Double) -> UInt8 { UInt8(min(max((value * 255).rounded(), 0), 255)) }
            return (byte(y), byte((c.b - y) / 1.772 + 0.5), byte((c.r - y) / 1.402 + 0.5))
        }
        let colours = (ycbcr(left), ycbcr(right))
        let sample = try frame(size: size, timestampNs: timestampNs) { column, _ in
            column < size.width / 2 ? colours.0.y : colours.1.y
        }
        let buffer = try #require(CMSampleBufferGetImageBuffer(sample))
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let chroma = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        for row in 0..<size.height / 2 {
            for column in 0..<size.width / 2 {
                let colour = column < size.width / 4 ? colours.0 : colours.1
                chroma[row * stride + column * 2] = colour.cb
                chroma[row * stride + column * 2 + 1] = colour.cr
            }
        }
        return sample
    }

    // MARK: Helpers

    private func finished(_ pipeline: MetalPipeline) async {
        // `waitUntilCompleted` returns before the completion handlers have to run.
        let buffer = pipeline.lastCommandBuffer
        await buffer?.completed()
        try? await Task.sleep(for: .milliseconds(20))
    }

    /// Mean green of a square of a BGRA image, 0 to 1.
    private func deliveredGreen(_ buffer: CVPixelBuffer, in region: Rect) throws -> Double {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let base = try #require(CVPixelBufferGetBaseAddress(buffer)).assumingMemoryBound(to: UInt8.self)
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var sum = 0
        for row in region.y..<(region.y + region.height) {
            for column in region.x..<(region.x + region.width) { sum += Int(base[row * stride + column * 4 + 1]) }
        }
        return Double(sum) / Double(region.width * region.height) / 255
    }

    /// A grey camera frame whose brightness at each pixel is `luma`.
    private func frame(size: Size, timestampNs: Int64, luma: (Int, Int) -> UInt8) throws -> CMSampleBuffer {
        var created: CVPixelBuffer?
        CVPixelBufferCreate(
            kCFAllocatorDefault, size.width, size.height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &created)
        let buffer = try #require(created)
        CVPixelBufferLockBaseAddress(buffer, [])
        let y = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 0)).assumingMemoryBound(to: UInt8.self)
        let yStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        for row in 0..<size.height {
            for column in 0..<size.width { y[row * yStride + column] = luma(column, row) }
        }
        let chroma: UnsafeMutableRawPointer = try #require(CVPixelBufferGetBaseAddressOfPlane(buffer, 1))
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * size.height / 2)
        CVPixelBufferUnlockBaseAddress(buffer, [])

        var format: CMFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format)
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMTime(value: timestampNs, timescale: 1_000_000_000), decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: try #require(format),
            sampleTiming: &timing, sampleBufferOut: &sample)
        return try #require(sample)
    }
}
