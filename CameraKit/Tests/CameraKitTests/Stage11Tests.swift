import CoreVideo
import Foundation
import Metal
import Testing

@testable import CameraKit

// MARK: - Stage 11 — Calibration compute (pure helpers)

@Suite("Stage 11 — calibration compute", .progressLogged)
struct Stage11CalibrationComputeTests {

    // Identity gains — useful for tests that want the reciprocal-only behavior
    // without the stacking multiplier.
    private let unityGains = WhiteBalanceGains(red: 1.0, green: 1.0, blue: 1.0)
    private let typicalMax: Float = 4.0

    @Test("neutral linear sample with unity current gains returns unity (no-op)")
    func grayWorldNeutralLinearSampleIsNoOp() {
        // For r==g==b the mean ratio is exactly 1, so newGain == current
        // regardless of any input scaling.
        let sample = RgbSample(r: 0.5, g: 0.5, b: 0.5)
        let gains = CalibrationCompute.grayWorldGains(
            sample: sample, current: unityGains, maxGain: typicalMax)
        #expect(abs(gains.red   - 1.0) < 1e-5)
        #expect(abs(gains.green - 1.0) < 1e-5)
        #expect(abs(gains.blue  - 1.0) < 1e-5)
    }

    @Test("bluish sample produces gains all ≥ 1.0 with B anchored (no pink-tint regression)")
    func grayWorldBluishSampleAnchorsBlue() {
        // B is the brightest channel — its corrected gain ends up at min after
        // normalization → exactly 1.0. R/G are scaled up correspondingly.
        let sample = RgbSample(r: 0.4, g: 0.5, b: 0.8)
        let gains = CalibrationCompute.grayWorldGains(
            sample: sample, current: unityGains, maxGain: typicalMax)
        #expect(gains.red   >= 1.0)
        #expect(gains.green >= 1.0)
        #expect(abs(gains.blue - 1.0) < 1e-5)
        #expect(gains.red > gains.green)
        #expect(gains.green > gains.blue)
    }

    @Test("stacks reciprocal onto non-unity current gains (delta correction semantics)")
    func grayWorldStacksOntoCurrentGains() {
        // Same sample, two different current gains — the *ratio* between channels
        // in the result must reflect the multiplied product (current × reciprocal).
        let sample = RgbSample(r: 0.4, g: 0.5, b: 0.6)
        let unityResult = CalibrationCompute.grayWorldGains(
            sample: sample, current: unityGains, maxGain: typicalMax)
        let scaledCurrent = WhiteBalanceGains(red: 2.0, green: 1.0, blue: 1.5)
        let scaledResult = CalibrationCompute.grayWorldGains(
            sample: sample, current: scaledCurrent, maxGain: typicalMax)

        // The unity result has ratios r:g:b == reciprocal ratios.
        // The scaled result has ratios r:g:b == (current × reciprocal) ratios.
        // After min-normalization both are normalized — but their channel ratios
        // diverge because the inputs do.
        let unityRG = unityResult.red / unityResult.green
        let scaledRG = scaledResult.red / scaledResult.green
        #expect(unityRG != scaledRG, "stacking must change the per-channel ratio")
    }

    @Test("clamps each channel to [1.0, maxGain]")
    func grayWorldClampsToMaxGain() {
        // Severe correction case: very dim red channel + already-high red current
        // gain → product blows past maxGain.
        let sample = RgbSample(r: 0.05, g: 0.5, b: 0.5)
        let aggressiveCurrent = WhiteBalanceGains(red: 3.5, green: 1.0, blue: 1.0)
        let gains = CalibrationCompute.grayWorldGains(
            sample: sample, current: aggressiveCurrent, maxGain: typicalMax)
        #expect(gains.red   <= typicalMax)
        #expect(gains.green >= 1.0)
        #expect(gains.blue  >= 1.0)
    }

    @Test("near-zero channels are clamped to epsilon (no division by zero)")
    func grayWorldClampsZeroChannel() {
        let sample = RgbSample(r: 0.0, g: 0.5, b: 0.5)
        let gains = CalibrationCompute.grayWorldGains(
            sample: sample, current: unityGains, maxGain: typicalMax)
        #expect(gains.red.isFinite)
        #expect(gains.red >= 1.0)
    }
}

// MARK: - Stage 11 — Family B follow-ups (calibration "no frame yet" semantics)
//

@Suite("Stage 11 — Family B follow-ups: calibration no-frame semantics", .progressLogged)
struct Stage11FamilyBFollowupCalibrationTests {

    /// `MetalError.textureAllocationFailed` and `.noFrameAvailable` are distinct
    /// cases that can each be caught by name. Guards against accidental
    /// rename/merge in a future cleanup pass.
    @Test("new MetalError cases are distinguishable")
    func newMetalErrorCasesDistinguishable() {
        let alloc: MetalError = .textureAllocationFailed
        let noFrame: MetalError = .noFrameAvailable

        switch alloc {
        case .textureAllocationFailed: break
        default: Issue.record("textureAllocationFailed did not match its own case")
        }
        switch noFrame {
        case .noFrameAvailable: break
        default: Issue.record("noFrameAvailable did not match its own case")
        }
    }
}

// MARK: - Stage 11 — Settings persistence WB policy

@Suite("Stage 11 — settings persistence WB policy", .progressLogged)
struct Stage11SettingsPersistenceWBTests {

    private func makeIsolatedDefaults() -> UserDefaults {
        let suiteName = "CameraKitTests.SettingsPersistence.\(UUID().uuidString)"
        return UserDefaults(suiteName: suiteName)!
    }

    @Test("manual WB + gains are stripped on load (per-session policy)")
    func manualWBStrippedOnLoad() {
        let defaults = makeIsolatedDefaults()
        var s = CameraSettings()
        s.iso = 800
        s.wbMode = .manual
        s.wbGainR = 1.5
        s.wbGainG = 1.2
        s.wbGainB = 1.0
        SettingsPersistence.save(s, defaults: defaults)

        let loaded = SettingsPersistence.load(defaults: defaults)
        #expect(loaded != nil)
        #expect(loaded?.iso == 800)
        #expect(loaded?.wbMode == nil)
        #expect(loaded?.wbGainR == nil)
        #expect(loaded?.wbGainG == nil)
        #expect(loaded?.wbGainB == nil)
    }

    @Test("auto WB round-trips (only .manual is stripped)")
    func autoWBRoundTrips() {
        let defaults = makeIsolatedDefaults()
        var s = CameraSettings()
        s.wbMode = .auto
        SettingsPersistence.save(s, defaults: defaults)

        let loaded = SettingsPersistence.load(defaults: defaults)
        #expect(loaded?.wbMode == .auto)
    }

    @Test("locked WB round-trips (only .manual is stripped)")
    func lockedWBRoundTrips() {
        let defaults = makeIsolatedDefaults()
        var s = CameraSettings()
        s.wbMode = .locked
        SettingsPersistence.save(s, defaults: defaults)

        let loaded = SettingsPersistence.load(defaults: defaults)
        #expect(loaded?.wbMode == .locked)
    }
}
