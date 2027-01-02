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

    @Test("calibrateWhitePatch throws .notOpen pre-open")
    func calibrateWBThrowsNotOpenBeforeOpen() async {
        let engine = CameraEngine(initialPhase: .active)
        await #expect(throws: EngineError.self) {
            _ = try await engine.calibrateWhitePatch(at: CGPoint(x: 0.5, y: 0.5))
        }
    }

    @Test("calibrateBlackPatch throws .notOpen pre-open")
    func calibrateBPThrowsNotOpenBeforeOpen() async {
        let engine = CameraEngine(initialPhase: .active)
        await #expect(throws: EngineError.self) {
            _ = try await engine.calibrateBlackPatch(at: CGPoint(x: 0.5, y: 0.5))
        }
    }
}

// MARK: - White calibration of a patch

@Suite("White calibration")
struct WhiteCalibrationTests {
    @Test("the GPU counts the patch of the delivered image, and leaves out full pixels")
    func countsThePatch() async throws {
        let device = try #require(MTLCreateSystemDefaultDevice())
        let size = Size(width: 640, height: 480)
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
            let counted = try await pipeline.patchStatistics(region, of: tap)
            #expect(counted.kept + counted.bright + counted.dark + counted.coloured == region.width * region.height)
            // Between the two colours the chroma of the camera's picture is interpolated.
            #expect(abs(counted.droppedShare - share) < 0.05, "x \(x): \(counted.droppedShare)")
            if share < 1 {
                let light = try #require(counted.meanLight)
                #expect(abs(CalibrationCompute.linearToSrgb(light.g) - 0.5) < 0.01, "x \(x): \(light)")
                let peak = try #require(LumaPeak(histogram: counted.luma))
                #expect(abs(peak.value - 128) <= 2, "x \(x): \(peak)")
            }
        }
    }

    @Test("without a new frame, calibration is refused instead of reading the frame it holds")
    func refusesAnOldFrame() async throws {
        let engine = CameraEngine(initialPhase: .active)
        try await engine._installPipelineForTest(captureSize: Size(width: 256, height: 256))
        let pipeline = try #require(await engine.metalPipeline)
        let (buffer, texture) = try pipeline.texturePoolForTest.dequeuePoolTexture(
            pool: pipeline.naturalPoolForTest, width: 256, height: 256)
        try fillBufferUniform(buffer, r: 0.8, g: 0.8, b: 0.8, a: 1)
        pipeline.setLatestNaturalForTest(texture: texture)
        #expect(await refusal(of: engine, at: CGPoint(x: 0.2, y: 0.2)) == .noNewPicture)
    }

    @Test("a point that is not a number is not accepted")
    func pointNotFinite() async {
        let engine = CameraEngine(initialPhase: .active)
        await #expect(throws: EngineError.self) {
            _ = try await engine.calibrateWhitePatch(at: CGPoint(x: CGFloat.nan, y: 0.5))
        }
    }

    @Test("the camera gets four frames to confirm new gains, and at least 400 ms")
    func applyDeadline() {
        for (fps, milliseconds) in [(60, 400), (30, 400), (10, 400), (5, 800), (1, 4000)] {
            let deadline = CameraWait.whiteBalance(frame: CameraWait.frame(fps: fps))
            #expect(abs(deadline / .milliseconds(1) - Double(milliseconds)) < 0.001, "\(fps) fps: \(deadline)")
        }
        #expect(CameraWait.whiteBalance(frame: .zero) == .milliseconds(400))
    }

    // MARK: With a simulated camera

    /// Light of the left and the right half of the simulated scene, before the gains.
    private static let left = (r: 0.30, g: 0.40, b: 0.20)
    private static let right = (r: 0.24, g: 0.40, b: 0.25)

    /// Each half needs other gains, so a sample of the wrong half, of an old frame or of the
    /// corrected picture gives other numbers than the ones worked out here from the light.
    @Test(
        "each half of the scene is measured where it was tapped and gets its own values",
        .timeLimit(.minutes(1)), arguments: [(0.2, 25, left), (0.8, 179, right)])
    func calibratesOnTheTappedHalf(x: Double, regionX: Int, light: (r: Double, g: Double, b: Double)) async throws {
        try await withSimulatedCamera { engine, camera in
            let result = try await calibrate(engine, at: CGPoint(x: x, y: 0.5))
            #expect(result.sample.region == Rect(x: regionX, y: 102, width: 51, height: 51))
            #expect(result.sample.imageSize == Size(width: 256, height: 256))
            #expect(result.sample.lastTimestampNs - result.sample.firstTimestampNs >= PatchSamples.windowNs)

            let gains = camera.currentDeviceWBGains
            #expect(result.gains == gains)
            #expect((1...2).contains(result.gainChanges))
            expectGrey(light, at: gains)

            // 8-bit brightness and chroma can move a channel by about two levels.
            let expected = Self.seen(light, gains, level: 1)
            #expect(abs(result.spot.r - expected.r) < 0.01, "\(result.spot), expected \(expected)")
            #expect(abs(result.spot.g - expected.g) < 0.01, "\(result.spot), expected \(expected)")
            #expect(abs(result.spot.b - expected.b) < 0.01, "\(result.spot), expected \(expected)")
            #expect(abs(result.peak - expected.g) < 0.02, "\(result.peak), expected \(expected.g)")
            #expect(abs(result.level - WhiteLevelSearch.level(lifting: result.peak)) < 1e-9)

            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.chroma == result.chroma && state.whitePointLevel == result.level)
            #expect(state.isCalibrated && state.isChromaEnabled && state.isWhitePointEnabled)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .manual)
        }
    }

    /// Grey needs light times gain to be equal; 4% of display brightness is 9% of light.
    private func expectGrey(_ light: (r: Double, g: Double, b: Double), at gains: WhiteBalanceGains) {
        #expect(abs(Double(gains.red / gains.green) / (light.g / light.r) - 1) < 0.09, "\(gains)")
        #expect(abs(Double(gains.blue / gains.green) / (light.g / light.b) - 1) < 0.09, "\(gains)")
    }

    @Test("a second calibration starts from the automatic gains of before the first", .timeLimit(.minutes(1)))
    func startsFromAutomaticGains() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            scene.withLock { $0.lockedGains = [] }
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
            #expect(scene.withLock { $0.lockedGains.first } == camera.grayWorld)
        }
    }

    /// At 30 fps a lamp on 50 Hz mains repeats its light every third frame, and can leave one or two of them dark.
    @Test(
        "a flickering lamp does not mislead the gains", .timeLimit(.minutes(1)),
        arguments: [[0.3, 0.9, 1], [0, 0.9, 1], [0, 0, 1]])
    func flickeringLamp(flicker: [Double]) async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        scene.withLock {
            $0.flicker = flicker
            // Slow enough for the engine to see every frame.
            $0.frameInterval = .milliseconds(20)
        }
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            expectGrey(Self.left, at: camera.currentDeviceWBGains)
        }
    }

    /// Refused patches: the light of the patch, and the brightness of the lamp.
    ///
    /// The last is dim but not too dark for the gains, so it is refused for its level after they have changed.
    private static let unsuitable:
        [(reason: WhiteCalibrationRefusal.Code, light: (r: Double, g: Double, b: Double), level: Double)] = [
            (.coloured, (r: 0.60, g: 0.03, b: 0.02), 1), (.tooDark, left, 0.01), (.tooBright, left, 1000),
            (.tooDark, left, 0.2),
        ]

    @Test(
        "a refused patch leaves the white balance and the level as they were", .timeLimit(.minutes(1)),
        arguments: unsuitable, [false, true])
    func refuses(
        patch: (reason: WhiteCalibrationRefusal.Code, light: (r: Double, g: Double, b: Double), level: Double),
        isLocked: Bool
    ) async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            if isLocked { _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5)) }
            let state = try await engine.whiteBalanceSnapshot()
            let processing = await engine.currentProcessingParametersSnapshot()
            let gains = camera.currentDeviceWBGains
            scene.withLock {
                $0.right = patch.light
                $0.light = patch.level
            }

            #expect(await refusal(of: engine, at: CGPoint(x: 0.8, y: 0.5)) == patch.reason)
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
            if isLocked { _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5)) }
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            let running = Task { try await engine.calibrateWhitePatch(at: CGPoint(x: 0.8, y: 0.5)) }
            while camera.currentDeviceWBGains == gains { try await Task.sleep(for: .milliseconds(1)) }
            running.cancel()
            await #expect(throws: CancellationError.self) { _ = try await running.value }

            // Automatic white balance has to start from the gains that it had reached.
            #expect(scene.withLock { $0.lockedGains.last } == gains)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == state)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == (isLocked ? .manual : .auto))
            // The engine takes the next call.
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
        }
    }

    @Test("a change of other settings during a calibration keeps the gains on trial", .timeLimit(.minutes(1)))
    func otherSettingsDuringACalibration() async throws {
        try await withSimulatedCamera { engine, camera in
            let running = Task { try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5)) }
            while camera.currentDeviceWBGains == camera.grayWorld { try await Task.sleep(for: .milliseconds(1)) }
            try await engine.updateSettings(CameraSettings(focusMode: .auto))
            #expect(camera.currentDeviceWBGains != camera.grayWorld)
            _ = try await running.value
            expectGrey(Self.left, at: camera.currentDeviceWBGains)
        }
    }

    /// The request is merged at the first gains and reaches the camera after the last ones.
    @Test("a slow change of other settings does not bring back gains from the trial", .timeLimit(.minutes(1)))
    func slowSettingsDuringACalibration() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            let hold = Hold()
            camera.willReportISORange = { await hold.passFirstCallWhenReleased() }
            let running = Task { try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5)) }
            while scene.withLock({ $0.lockedGains.isEmpty }) { try await Task.sleep(for: .milliseconds(1)) }
            let updating = Task { try await engine.updateSettings(CameraSettings(focusMode: .auto)) }
            await hold.reached()
            let result = try await running.value
            hold.release()
            try await updating.value

            #expect(result.gains != camera.grayWorld)
            #expect(camera.currentDeviceWBGains == result.gains)
            #expect(try await engine.whiteBalanceSnapshot().gains == result.gains)
            #expect(await engine.currentSettingsSnapshot()?.focusMode == .auto)
        }
    }

    // MARK: Closing

    @Test("a calibration and its automatic gains outlast a close", .timeLimit(.minutes(1)))
    func closeKeepsACalibration() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            await engine.close()
            try await reopen(engine, camera)
            #expect(state.automaticGains == camera.grayWorld)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("a close during a calibration returns with the previous white balance in place", .timeLimit(.minutes(1)))
    func closeDuringACalibration() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains
            let running = Task { try await engine.calibrateWhitePatch(at: CGPoint(x: 0.8, y: 0.5)) }
            while camera.currentDeviceWBGains == gains { try await Task.sleep(for: .milliseconds(1)) }
            await engine.close()
            try await reopen(engine, camera)
            #expect(try await engine.whiteBalanceSnapshot() == state)
            await #expect(throws: CancellationError.self) { _ = try await running.value }
        }
    }

    /// What `open()` does, without the real camera.
    private func reopen(_ engine: CameraEngine, _ camera: FakeCaptureDeviceProviding) async throws {
        try await engine._installPipelineForTest(captureSize: Size(width: 256, height: 256), camera: camera)
        await engine._markOpenForTest()
    }

    // MARK: Clearing

    @Test("while the camera is closed, clearing the balance also clears the remembered lock", .timeLimit(.minutes(1)))
    func clearingWhenClosed() async throws {
        try await withSimulatedCamera { engine, camera in
            let result = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            await engine.close()
            try await engine.clearWhiteBalance()
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .auto)
            try await reopen(engine, camera)
            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == nil && !state.isCalibrated && !state.isChromaEnabled)
            #expect(state.whitePointLevel == result.level && state.isWhitePointEnabled)
        }
    }

    @Test("during a clear, no calibration starts", .timeLimit(.minutes(1)))
    func nothingInterruptsAClear() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let hold = Hold()
            camera.willReportISORange = { await hold.passFirstCallWhenReleased() }
            let clearing = Task { try await engine.clearWhiteBalance() }
            await hold.reached()
            do {
                _ = try await engine.calibrateWhitePatch(at: CGPoint(x: 0.8, y: 0.5))
                Issue.record("accepted")
            } catch EngineError.calibrationInProgress {}
            hold.release()
            try await clearing.value
            #expect(try await engine.whiteBalanceSnapshot().gains == nil)
        }
    }

    @Test("the balance and the level clear separately", .timeLimit(.minutes(1)))
    func clearingSeparately() async throws {
        try await withSimulatedCamera { engine, camera in
            let first = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            try await engine.clearWhiteLevel()
            var state = try await engine.whiteBalanceSnapshot()
            #expect(state.whitePointLevel == 1 && !state.isWhitePointEnabled)
            #expect(state.chroma == first.chroma && state.isChromaEnabled && state.gains == first.gains)
            await #expect(throws: EngineError.self) { try await engine.enableWhitePoint() }

            let second = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            try await engine.clearWhiteBalance()
            state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == nil && !state.isChromaEnabled)
            #expect(state.chroma == RgbSample(r: 1, g: 1, b: 1))
            #expect(state.whitePointLevel == second.level && state.isWhitePointEnabled)
            #expect(camera.currentDeviceWBGains == camera.grayWorld)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .auto)
            await #expect(throws: EngineError.self) { try await engine.enableWhiteBalance() }
        }
    }

    @Test("black recomputes the white factors without a new tap", .timeLimit(.minutes(1)))
    func blackRecomputesWhite() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, _ in
            let white = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let before = try #require(await engine.currentProcessingParametersSnapshot())

            guard case .refused(let refusal) = try await engine.calibrateBlackPatch(at: CGPoint(x: 0.2, y: 0.5)) else {
                Issue.record("a lit patch was taken for black")
                return
            }
            #expect(refusal.code == .tooBright)
            #expect(await engine.currentProcessingParametersSnapshot() == before)

            scene.withLock { $0.light = 0.01 }
            try await Task.sleep(for: .milliseconds(100))
            let dark = try await engine.calibrateBlackPatch(at: CGPoint(x: 0.2, y: 0.5))
            guard case .calibrated(let black) = dark else {
                Issue.record("a dark patch was refused")
                return
            }
            let with = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(with.blackPointEnabled && with.blackLevel > 0)
            #expect(black.whiteLevel == with.whitePointLevel && black.whiteChroma.r == with.wbChromaR)
            #expect(with.whitePointLevel > white.level)

            await engine.clearBlackBalance()
            let level = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(level.blackLevel == with.blackLevel && level.blackBalance == RgbSample(r: 0, g: 0, b: 0))

            await engine.clearBlackPoint()
            let cleared = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(!cleared.blackPointEnabled)
            #expect(abs(cleared.wbChromaR - before.wbChromaR) < 1e-9)
            #expect(abs(cleared.whitePointLevel - before.whitePointLevel) < 1e-9)
        }
    }

    // MARK: Restoring

    @Test("during a restore, no other call reads or writes the white balance", .timeLimit(.minutes(1)))
    func nothingInterruptsARestore() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))

            scene.withLock { $0.holdsConfirmation = true }
            let restoring = Task { try await engine.restoreWhiteBalance(state) }
            while !scene.withLock({ $0.isConfirming }) { try await Task.sleep(for: .milliseconds(1)) }
            let calls: [(String, () async throws -> Void)] = [
                ("calibrateWhitePatch", { _ = try await engine.calibrateWhitePatch(at: CGPoint(x: 0.5, y: 0.5)) }),
                ("calibrateBlackPatch", { _ = try await engine.calibrateBlackPatch(at: CGPoint(x: 0.5, y: 0.5)) }),
                ("snapshot", { _ = try await engine.whiteBalanceSnapshot() }),
                ("restore", { try await engine.restoreWhiteBalance(state) }),
                ("updateSettings", { try await engine.updateSettings(CameraSettings(wbMode: .auto)) }),
                ("clearWhiteBalance", { try await engine.clearWhiteBalance() }),
                ("clearWhiteLevel", { try await engine.clearWhiteLevel() }),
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
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
        }
    }

    @Test("a calibration whose factors are all 1 can be switched off and on again", .timeLimit(.minutes(1)))
    func neutralCalibrationCountsAsCalibrated() async throws {
        try await withSimulatedCamera { engine, _ in
            var leveled = ProcessingParameters.identity
            leveled.whitePointLevel = 1.2
            func snapshot(isCalibrated: Bool) -> WhiteBalanceSnapshot {
                WhiteBalanceSnapshot(
                    gains: WhiteBalanceGains(red: 1.5, green: 1, blue: 2), processing: leveled,
                    isCalibrated: isCalibrated, automaticGains: nil)
            }
            try await engine.restoreWhiteBalance(snapshot(isCalibrated: true))
            // Another processing value must not take the calibration away.
            var other = try #require(await engine.currentProcessingParametersSnapshot())
            other.brightness = 0.1
            await engine.setProcessingParams(other)
            await engine.disableWhiteBalance()
            try await engine.enableWhiteBalance()
            try await engine.enableWhitePoint()
            #expect(try await engine.whiteBalanceSnapshot().isCalibrated)

            try await engine.restoreWhiteBalance(snapshot(isCalibrated: false))
            await #expect(throws: EngineError.self) { try await engine.enableWhiteBalance() }
        }
    }

    @Test("after automatic white balance, a calibration comes back by locking and enabling", .timeLimit(.minutes(1)))
    func relockingNeedsEnabling() async throws {
        try await withSimulatedCamera { engine, camera in
            let result = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))

            try await engine.updateSettings(CameraSettings(wbMode: .auto))
            #expect(camera.currentDeviceWBGains == camera.grayWorld)
            try await engine.updateSettings(CameraSettings(wbMode: .manual))
            #expect(camera.currentDeviceWBGains == result.gains)
            #expect(await engine.currentProcessingParametersSnapshot()?.wbChromaEnabled == false)
            // The level does not depend on the white balance.
            #expect(await engine.currentProcessingParametersSnapshot()?.whitePointEnabled == true)

            try await engine.enableWhiteBalance()
            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == result.gains && state.chroma == result.chroma)
            #expect(state.whitePointLevel == result.level && state.isChromaEnabled)
        }
    }

    @Test("cancelling brings back the calibration that was in force", .timeLimit(.minutes(1)))
    func restoresACalibration() async throws {
        try await withSimulatedCamera { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            // Processing that has nothing to do with white balance must survive the restore.
            var processing = try #require(await engine.currentProcessingParametersSnapshot())
            processing.brightness = 0.1
            await engine.setProcessingParams(processing)
            let state = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
            #expect(camera.currentDeviceWBGains != gains)
            #expect(try await engine.whiteBalanceSnapshot() != state)

            try await engine.restoreWhiteBalance(state)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(await engine.currentProcessingParametersSnapshot() == processing)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .manual)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("cancelling the first calibration returns to automatic white balance", .timeLimit(.minutes(1)))
    func restoresAutomaticWhiteBalance() async throws {
        try await withSimulatedCamera { engine, camera in
            let state = try await engine.whiteBalanceSnapshot()
            #expect(state.gains == nil)
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
            try await engine.restoreWhiteBalance(state)
            #expect(await engine.currentSettingsSnapshot()?.wbMode == .auto)
            #expect(await engine.currentProcessingParametersSnapshot()?.wbChromaEnabled == false)
            #expect(await engine.currentProcessingParametersSnapshot()?.whitePointEnabled == false)
            #expect(camera.currentDeviceWBGains == camera.grayWorld)
            #expect(try await engine.whiteBalanceSnapshot() == state)
        }
    }

    @Test("one snapshot undoes two calibrations, and one that was refused after another", .timeLimit(.minutes(1)))
    func restoresAcrossSeveralCalibrations() async throws {
        let scene = OSAllocatedUnfairLock(initialState: Scene())
        try await withSimulatedCamera(scene) { engine, camera in
            _ = try await calibrate(engine, at: CGPoint(x: 0.5, y: 0.5))
            let armed = try await engine.whiteBalanceSnapshot()
            let gains = camera.currentDeviceWBGains

            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            _ = try await calibrate(engine, at: CGPoint(x: 0.8, y: 0.5))
            try await engine.restoreWhiteBalance(armed)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == armed)

            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let unconfirmed = try await engine.whiteBalanceSnapshot()
            let unconfirmedGains = camera.currentDeviceWBGains
            // The calibration gets its first frame, sets other gains, and then waits in vain.
            scene.withLock { $0.onlyWithGains = unconfirmedGains }
            #expect(await refusal(of: engine, at: CGPoint(x: 0.8, y: 0.5)) == .noNewPicture)
            // The refused call goes back one step only; the kept snapshot goes back to the start.
            #expect(camera.currentDeviceWBGains == unconfirmedGains)
            #expect(try await engine.whiteBalanceSnapshot() == unconfirmed)
            try await engine.restoreWhiteBalance(armed)
            #expect(camera.currentDeviceWBGains == gains)
            #expect(try await engine.whiteBalanceSnapshot() == armed)
        }
    }

    @Test("during a calibration, reading and restoring the white balance are refused", .timeLimit(.minutes(1)))
    func noRestoreDuringACalibration() async throws {
        try await withSimulatedCamera { engine, _ in
            let state = try await engine.whiteBalanceSnapshot()
            let running = Task { try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5)) }
            // The calibration needs many frames, 5 ms apart.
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
            _ = try await calibrate(engine, at: CGPoint(x: 0.2, y: 0.5))
            let settings = await engine.currentSettingsSnapshot()
            let processing = await engine.currentProcessingParametersSnapshot()

            // The second calibration tries other gains and then waits for a frame in vain.
            let gains = camera.currentDeviceWBGains
            let running = Task { try await engine.calibrateWhitePatch(at: CGPoint(x: 0.8, y: 0.5)) }
            while camera.currentDeviceWBGains == gains { try await Task.sleep(for: .milliseconds(1)) }
            scene.withLock { $0.onlyWithGains = WhiteBalanceGains(red: 0, green: 0, blue: 0) }
            #expect(await engine.currentSettingsSnapshot() != settings)
            await engine._teardownForRecoveryForTest()
            if case .calibrated = try? await running.value { Issue.record("calibrated without a camera") }

            #expect(await engine.currentSettingsSnapshot() == settings)
            #expect(await engine.currentProcessingParametersSnapshot() == processing)
        }
    }

    /// The values of a calibration that is expected to succeed.
    private func calibrate(_ engine: CameraEngine, at point: CGPoint) async throws -> WhiteCalibration {
        switch try await engine.calibrateWhitePatch(at: point) {
        case .calibrated(let calibration): return calibration
        case .refused(let refusal): throw refusal
        }
    }

    /// The reason of a calibration that is expected to be refused.
    private func refusal(of engine: CameraEngine, at point: CGPoint) async -> WhiteCalibrationRefusal.Code? {
        do {
            if case .refused(let refusal) = try await engine.calibrateWhitePatch(at: point) { return refusal.code }
        } catch {
            Issue.record("threw \(error)")
        }
        return nil
    }

    /// Holds the first call that reaches it until the test releases it.
    private final class Hold: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (calls: 0, isReleased: false))

        func passFirstCallWhenReleased() async {
            let call = state.withLock {
                $0.calls += 1
                return $0.calls
            }
            guard call == 1 else { return }
            while !state.withLock({ $0.isReleased }) { try? await Task.sleep(for: .milliseconds(1)) }
        }

        func reached() async {
            while state.withLock({ $0.calls == 0 }) { try? await Task.sleep(for: .milliseconds(1)) }
        }

        func release() { state.withLock { $0.isReleased = true } }
    }

    /// What a test can change while the simulated camera runs.
    private struct Scene {
        /// Brightness of the lamp.
        var light = 1.0
        /// Light of the right half, before the gains.
        var right = WhiteCalibrationTests.right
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
