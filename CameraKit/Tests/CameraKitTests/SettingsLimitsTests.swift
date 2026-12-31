import AVFoundation
import Foundation
import FrameTransport
import Testing

@testable import CameraKit

/// The check of settings against a format, without a camera.
@Suite("SettingsLimits")
struct SettingsLimitsTests {

    /// The iPad (A16)'s 1080p format for 120 and 240 fps, locked to 120.
    private let fast = SettingsLimits(
        size: Size(width: 1920, height: 1080), fps: 120, iso: 18...720, exposureNs: 16_000...8_333_333,
        zoom: 1...16, evCompensation: -8...8)

    private func manual(iso: Int, exposureTimeNs: Int64 = 5_000_000) -> CameraSettings {
        CameraSettings(isoMode: .manual, iso: iso, exposureMode: .manual, exposureTimeNs: exposureTimeNs)
    }

    /// The reason `check` refuses `settings` with, or `nil` if it accepts them.
    private func refusal(of settings: CameraSettings) -> String? {
        do {
            try fast.check(settings)
            return nil
        } catch EngineError.settingsConflict(let reason) {
            return reason
        } catch {
            Issue.record("expected settingsConflict, got \(error)")
            return nil
        }
    }

    @Test("values in range, the limits included, are accepted")
    func acceptsValuesInRange() {
        #expect(refusal(of: CameraSettings()) == nil)
        #expect(refusal(of: manual(iso: 720, exposureTimeNs: 8_333_333)) == nil)
        #expect(refusal(of: manual(iso: 18, exposureTimeNs: 16_000)) == nil)
        #expect(refusal(of: CameraSettings(focusDistance: 1, zoomRatio: 16, evCompensation: -8)) == nil)
    }

    @Test("a refusal names the setting, its value, the allowed range and the format")
    func refusalNamesTheSetting() {
        #expect(
            refusal(of: manual(iso: 1000))
                == "At 1920x1080 and 120 fps the camera does not take ISO 1000 (allowed: 18 to 720).")
        #expect(
            refusal(of: manual(iso: 200, exposureTimeNs: 20_000_000))
                == "At 1920x1080 and 120 fps the camera does not take an exposure time of 20 ms "
                + "(allowed: 0.016 to 8.333 ms).")
    }

    @Test(
        "zoom, exposure compensation and focus out of range are refused",
        arguments: [
            CameraSettings(zoomRatio: 0.5), CameraSettings(zoomRatio: 17), CameraSettings(zoomRatio: .nan),
            CameraSettings(evCompensation: 9), CameraSettings(focusDistance: 1.5),
        ])
    func refusesOtherValues(settings: CameraSettings) {
        #expect(refusal(of: settings) != nil)
    }

    @Test("manual values left over in automatic exposure do not count")
    func ignoresManualValuesInAuto() {
        var settings = manual(iso: 1000, exposureTimeNs: 20_000_000)
        settings.isoMode = .auto
        settings.exposureMode = .auto
        #expect(refusal(of: settings) == nil)
        #expect(fast.clamping(settings) == settings)
    }

    @Test("clamping moves each value to the nearest limit and leaves the rest")
    func clampingMovesValuesIntoRange() {
        var settings = manual(iso: 1000, exposureTimeNs: 20_000_000)
        settings.zoomRatio = 20
        settings.evCompensation = -12
        settings.wbMode = .auto
        var expected = manual(iso: 720, exposureTimeNs: 8_333_333)
        expected.zoomRatio = 16
        expected.evCompensation = -8
        expected.wbMode = .auto
        #expect(fast.clamping(settings) == expected)
        #expect(refusal(of: expected) == nil)
    }
}

/// How the engine answers values out of range, on a stand-in camera.
///
/// It takes ISO 30 to 3200, exposures of 1 to 33.3 ms, zoom 1 to 8 and compensation -3 to 3.
/// `.usesCamera` because the engine stores its settings, which `open()` in another suite reads.
@Suite("SettingsRefusalTests", .serialized, .usesCamera)
struct SettingsRefusalTests {

    private let auto = CameraSettings(isoMode: .auto, exposureMode: .auto, zoomRatio: 1)

    private func engine() async throws -> CameraEngine {
        let engine = CameraEngine(initialPhase: .active)
        try await engine._installPipelineForTest(
            captureSize: Size(width: 1280, height: 960), camera: FakeCaptureDeviceProviding())
        return engine
    }

    @Test(
        "updateSettings refuses a value out of range and keeps the settings in force",
        arguments: [
            CameraSettings(isoMode: .manual, iso: 5000, exposureMode: .manual, exposureTimeNs: 5_000_000),
            CameraSettings(isoMode: .manual, iso: 100, exposureMode: .manual, exposureTimeNs: 40_000_000),
            CameraSettings(zoomRatio: 9), CameraSettings(evCompensation: 4), CameraSettings(focusDistance: 2),
        ])
    func updateSettingsRefuses(settings: CameraSettings) async throws {
        let engine = try await engine()
        try await engine.updateSettings(auto)
        let before = await engine.currentSettingsSnapshot()
        do {
            try await engine.updateSettings(settings)
            Issue.record("expected settingsConflict")
        } catch EngineError.settingsConflict(let reason) {
            #expect(reason.contains("allowed"))
        }
        #expect(await engine.currentSettingsSnapshot() == before)
    }

    @Test("recovery moves settings into range and says so, without a fatal error")
    func recoveryReportsClampedSettings() async throws {
        let engine = try await engine()
        let session = try #require(await engine.cameraSession)
        var errors = await engine.errorStream().makeAsyncIterator()
        await engine._setCurrentSettingsForTest(
            CameraSettings(
                isoMode: .manual, iso: 5000, exposureMode: .manual, exposureTimeNs: 5_000_000, zoomRatio: 9))

        await engine.restoreSettingsAfterRecovery(on: session)

        let restored = await engine.currentSettingsSnapshot()
        #expect(restored?.iso == 3200)
        #expect(restored?.exposureTimeNs == 5_000_000)
        #expect(restored?.zoomRatio == 8)
        let error = try #require(await errors.next())
        #expect(error.code == .settingsConflict)
        #expect(!error.isFatal)
        #expect(error.message.contains("ISO 5000") && error.message.contains("zoom 9"))
        try await engine.updateSettings(auto)
    }
}

/// What the engine reports about global tone mapping, on a stand-in camera.
///
/// The fake cannot go through a change of format, so these call the check that follows one.
@Suite("GlobalToneMappingTests")
struct GlobalToneMappingTests {

    private static let size = Size(width: 1280, height: 960)

    private func engine(with camera: FakeCaptureDeviceProviding) async throws -> CameraEngine {
        let engine = CameraEngine(initialPhase: .active)
        try await engine._installPipelineForTest(captureSize: Self.size, camera: camera)
        return engine
    }

    @Test("isGlobalToneMappingOn reads the camera", arguments: [true, false])
    func readsTheCamera(toneMapping: Bool) async throws {
        let camera = FakeCaptureDeviceProviding()
        camera.isGlobalToneMappingEnabled = toneMapping
        let engine = try await engine(with: camera)
        #expect(await engine.isGlobalToneMappingOn() == toneMapping)
    }

    @Test("isGlobalToneMappingOn is false without a camera")
    func offWithoutACamera() async {
        #expect(await CameraEngine(initialPhase: .background).isGlobalToneMappingOn() == false)
    }

    @Test("a camera that did not take it is warned about, without a fatal error")
    func warnsWhenOff() async throws {
        let camera = FakeCaptureDeviceProviding()
        camera.isGlobalToneMappingEnabled = false
        let engine = try await engine(with: camera)
        var errors = await engine.errorStream().makeAsyncIterator()

        await engine.checkGlobalToneMapping(of: camera)

        let error = try #require(await errors.next())
        #expect(error.code == .configurationFailed)
        #expect(!error.isFatal)
        #expect(error.message.contains("Global tone mapping"))
    }

    @Test("the published configuration says what was read", arguments: [true, false])
    func configurationReportsIt(toneMapping: Bool) async throws {
        let camera = FakeCaptureDeviceProviding()
        camera.isGlobalToneMappingEnabled = toneMapping
        let engine = try await engine(with: camera)
        var configurations = await engine.streamConfigurationStream().makeAsyncIterator()

        await engine.checkGlobalToneMapping(of: camera)
        try await engine.setCropRegion(Rect(x: 0, y: 0, width: 640, height: 480))

        let configuration = try #require(await configurations.next())
        #expect(configuration.isGlobalToneMappingEnabled == toneMapping)
    }
}

/// Changes of format on the real camera while a manual exposure is in force.
///
/// The faster 1080p format takes less ISO than the 30 fps one. The first two tests end the whole
/// test app, not only themselves, if the engine sets a frame duration while the higher ISO holds.
@Suite("FormatLimitsDeviceTests", .serialized, .progressLogged, .usesCamera)
struct FormatLimitsDeviceTests {

    private static let hd = Size(width: 1920, height: 1080)

    @Test("120 fps with an ISO it does not take is refused, and the camera stays as it was")
    func refusesFrameRateTheSettingsDoNotFit() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let settings = try await Self.openWithISOTooHighFor120(engine)
        await engine.close()
        let camera = try #require(Self.camera)
        let format = camera.activeFormat

        // Both ways to carry the settings over: from the last session, and in the configuration.
        for initial in [nil, settings] {
            do {
                _ = try await Self.openHD(engine, fps: 120, settings: initial)
                Issue.record("expected settingsConflict")
            } catch EngineError.settingsConflict(let reason) {
                #expect(reason.contains("ISO \(try #require(settings.iso)) (allowed: "), "\(reason)")
            }
            #expect(camera.activeFormat == format)
            #expect(camera.exposureMode == .custom)
            #expect(await engine._currentStateForTest == .closed)
        }

        _ = try await Self.openHD(engine, fps: 30, settings: settings)
        #expect(await Self.deliversFrames(engine))
        #expect(await engine.currentSettingsSnapshot()?.iso == settings.iso)
        try await Self.closeInAuto(engine)
    }

    @Test("120 fps opens with settings that fit, whatever the camera still holds")
    func opensAfterAnISOTooHigh() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await Self.openWithISOTooHighFor120(engine)
        await engine.close()

        let fitting = CameraSettings(
            isoMode: .manual, iso: 200, exposureMode: .manual, exposureTimeNs: 5_000_000, zoomRatio: 1)
        let capabilities = try await Self.openHD(engine, fps: 120, settings: fitting)

        #expect(capabilities.activeFrameRate == 120)
        #expect(await Self.deliversFrames(engine))
        let camera = try #require(Self.camera)
        #expect(abs(camera.activeVideoMinFrameDuration.seconds - 1.0 / 120) < 0.0001)
        #expect(await Self.within(seconds: 5) { camera.exposureMode == .custom && abs(camera.iso - 200) < 5 })
        try await Self.closeInAuto(engine)
    }

    @Test("at 120 fps an ISO that only 30 fps takes is refused, and the camera streams on")
    func refusesISOTheFrameRateDoesNotTake() async throws {
        let engine = CameraEngine(initialPhase: .active)
        _ = try await Self.openHD(
            engine, fps: 120, settings: CameraSettings(isoMode: .auto, exposureMode: .auto, zoomRatio: 1))
        let before = await engine.currentSettingsSnapshot()

        await #expect(throws: EngineError.self) {
            try await engine.updateSettings(try Self.settingsTooHighFor120())
        }

        #expect(await engine.currentSettingsSnapshot() == before)
        #expect(await engine._currentStateForTest == .streaming)
        #expect(await Self.deliversFrames(engine))
        try await Self.closeInAuto(engine)
    }

    @Test(
        "a resolution that does not take the settings in force is refused, and the camera streams on",
        .enabled("this camera has no size with a lower highest ISO or zoom") { refusingSize != nil })
    func refusesResolutionTheSettingsDoNotFit() async throws {
        let (start, settings, refusing) = try #require(Self.refusingSize)
        let engine = CameraEngine(initialPhase: .active)
        _ = try await engine.open(
            configuration: OpenConfiguration(captureResolution: start, targetFps: 30, initialSettings: settings))
        #expect(await Self.deliversFrames(engine))
        let camera = try #require(Self.camera)
        let format = camera.activeFormat
        let before = await engine.currentSettingsSnapshot()

        do {
            try await engine.setResolution(size: refusing)
            Issue.record("expected settingsConflict")
        } catch EngineError.settingsConflict(let reason) {
            #expect(reason.contains("\(refusing.width)x\(refusing.height)"), "\(reason)")
        }

        #expect(camera.activeFormat == format)
        #expect(await engine.currentSettingsSnapshot() == before)
        #expect(await engine._currentStateForTest == .streaming)
        #expect(await Self.deliversFrames(engine))
        try await Self.closeInAuto(engine)
    }

    @Test("a change of resolution keeps the manual exposure and the zoom")
    func resolutionChangeKeepsExposure() async throws {
        let engine = CameraEngine(initialPhase: .active)
        let capabilities = try await Self.openHD(
            engine, fps: 30,
            settings: CameraSettings(
                isoMode: .manual, iso: 200, exposureMode: .manual, exposureTimeNs: 5_000_000, zoomRatio: 2))
        let other = try #require(capabilities.supportedSizes.first { $0 != Self.hd })

        try await engine.setResolution(size: other)

        let camera = try #require(Self.camera)
        #expect(camera.videoZoomFactor == 2)
        #expect(await Self.within(seconds: 5) { camera.exposureMode == .custom && abs(camera.iso - 200) < 5 })
        #expect(abs(camera.exposureDuration.seconds - 0.005) < 0.0002)
        #expect(await Self.deliversFrames(engine))
        #expect(camera.isGlobalToneMappingEnabled)
        try await Self.closeInAuto(engine)
    }

    @Test("each setter that raises for a value out of range throws instead")
    func settersCheckFirst() async throws {
        let camera = try #require(Self.camera)
        let format = camera.activeFormat
        #expect(throws: EngineError.self) {
            try camera.setCustomExposure(durationNs: 5_000_000, iso: format.maxISO + 1)
        }
        #expect(throws: EngineError.self) {
            try camera.setCustomExposure(durationNs: 60_000_000_000, iso: format.minISO)
        }
        #expect(throws: EngineError.self) { try camera.setCheckedZoomFactor(0.5) }
        #expect(throws: EngineError.self) { try camera.setCheckedZoomFactor(Double(format.videoMaxZoomFactor) + 1) }
        #expect(throws: EngineError.self) { try camera.setCheckedExposureTargetBias(camera.maxExposureTargetBias + 1) }
        await #expect(throws: EngineError.self) {
            try await LiveCaptureDevice(avDevice: try #require(Self.camera)).setFocusModeLocked(lensPosition: 2)
        }
        let gains = camera.supportedGains(WhiteBalanceGains(red: .nan, green: 0, blue: 1000))
        #expect(gains.redGain == 1 && gains.greenGain == 1 && gains.blueGain == camera.maxWhiteBalanceGain)
    }

    // MARK: - Helpers

    /// The camera itself, to read what it does without going through the engine.
    private static var camera: AVCaptureDevice? {
        .default(.builtInWideAngleCamera, for: .video, position: .back)
    }

    /// A size with its highest ISO and zoom, and a size that does not take them, both at 30 fps.
    private static var refusingSize: (start: Size, settings: CameraSettings, refusing: Size)? {
        let sizes = Set(
            (camera?.formats ?? []).map {
                let dimensions = CMVideoFormatDescriptionGetDimensions($0.formatDescription)
                return Size(width: Int(dimensions.width), height: Int(dimensions.height))
            }
        ).filter { $0.width >= 640 && $0.height >= 480 }
        // A size that is not offered in the engine's pixel format or at 30 fps throws.
        let limits = sizes.compactMap { try? CameraSession._limitsForTest(requestedSize: $0, targetFps: 30) }
        for start in limits {
            let settings = CameraSettings(
                isoMode: .manual, iso: Int(start.iso.upperBound), exposureMode: .manual, exposureTimeNs: 5_000_000,
                zoomRatio: start.zoom.upperBound)
            for other in limits where (try? other.check(settings)) == nil {
                return (start.size, settings, other.size)
            }
        }
        return nil
    }

    /// The highest ISO of 1080p at 30 fps, with a 5 ms exposure that both rates take.
    private static func settingsTooHighFor120() throws -> CameraSettings {
        let slow = try CameraSession._limitsForTest(requestedSize: hd, targetFps: 30)
        let fast = try CameraSession._limitsForTest(requestedSize: hd, targetFps: 120)
        let iso = Int(slow.iso.upperBound)
        try #require(Float(iso) > fast.iso.upperBound, "this camera takes the same ISO at 30 and 120 fps")
        return CameraSettings(
            isoMode: .manual, iso: iso, exposureMode: .manual, exposureTimeNs: 5_000_000, zoomRatio: 1)
    }

    private static func openHD(
        _ engine: CameraEngine, fps: Int, settings: CameraSettings?
    ) async throws -> SessionCapabilities {
        try await engine.open(
            configuration: OpenConfiguration(captureResolution: hd, targetFps: fps, initialSettings: settings))
    }

    /// Opens 1080p at 30 fps and returns once the camera uses `settingsTooHighFor120`.
    private static func openWithISOTooHighFor120(_ engine: CameraEngine) async throws -> CameraSettings {
        let settings = try settingsTooHighFor120()
        let iso = Float(try #require(settings.iso))
        _ = try await openHD(engine, fps: 30, settings: settings)
        let camera = try #require(camera)
        try #require(await within(seconds: 5) { camera.exposureMode == .custom && abs(camera.iso - iso) < 5 })
        return settings
    }

    /// Leaves automatic exposure to the next suite, in the camera and in the stored settings.
    private static func closeInAuto(_ engine: CameraEngine) async throws {
        try await engine.updateSettings(CameraSettings(isoMode: .auto, exposureMode: .auto, zoomRatio: 1))
        await engine.close()
    }

    /// Whether ten frames arrive.
    private static func deliversFrames(_ engine: CameraEngine) async -> Bool {
        let stream = await engine.consumers.subscribe(stream: .primary, buffering: .latestWins)
        let count = FrameCount()
        let task = Task { await count.consume(stream) }
        defer { task.cancel() }
        return await within(seconds: 5) { await count.value >= 10 }
    }

    private static func within(seconds: Int, _ condition: () async -> Bool) async -> Bool {
        for _ in 0..<(seconds * 20) {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private actor FrameCount {
    private(set) var value = 0

    func consume(_ stream: AsyncThrowingStream<Frame, Error>) async {
        do {
            for try await _ in stream { value += 1 }
        } catch {
            Issue.record("frame lane failed: \(error)")
        }
    }
}
