import AVFoundation
import Atomics
import Foundation
import Synchronization

// MARK: - ADR-32 test seam

/// ADR-32: engine depends on this protocol, never on AVCaptureDevice directly.
///
/// The fake in tests supplies canned format data without touching AVFoundation.
public protocol CaptureDeviceProviding: AnyObject, Sendable {
    var uniqueID: String { get async }
    var activeFormatSize: Size { get async }
    var supportedSizes: [Size] { get async }
    /// Frame-rate ranges per resolution, from the device's 420f formats (incl. slow-mo).
    ///
    /// Defaulted to `[]` in an extension so format-less test fakes need not model it;
    /// `LiveCaptureDevice` supplies the real data.
    var supportedFrameRates: [FrameRateRange] { get async }
    /// Whether the active format is a binned one (`AVCaptureDevice.Format.isVideoBinned`).
    var isActiveFormatBinned: Bool { get async }
    /// Whether one tone curve applies to the whole picture (`AVCaptureDevice.isGlobalToneMappingEnabled`).
    var isGlobalToneMappingEnabled: Bool { get async }
    /// Test-only: the live `activeVideoMin/MaxFrameDuration` in seconds.
    ///
    /// Reads the real values set on the hardware so a device test can confirm the
    /// fps lock actually stuck (min == max == 1/targetFps) and was not reset — e.g.
    /// by a later `sessionPreset` change (`activeVideoMinFrameDuration` docs).
    /// Defaulted to `(0, 0)` for format-less fakes.
    var activeFrameDurationSecondsForTest: (min: Double, max: Double) { get async }
    var isoRange: ClosedRange<Float> { get async }
    var exposureDurationRangeNs: ClosedRange<Int64> { get async }
    var maxWhiteBalanceGain: Float { get async }

    // Phase-2 §2c capability range fields.
    /// `AVCaptureDevice.minAvailableVideoZoomFactor` for the active format.
    var minAvailableVideoZoomFactor: Double { get async }
    /// `AVCaptureDevice.maxAvailableVideoZoomFactor` for the active format.
    var maxAvailableVideoZoomFactor: Double { get async }
    /// `AVCaptureDevice.minExposureTargetBias` (EV stops, signed).
    var minExposureTargetBias: Float { get async }
    /// `AVCaptureDevice.maxExposureTargetBias` (EV stops, signed).
    var maxExposureTargetBias: Float { get async }

    func lockForConfiguration() async throws
    func unlockForConfiguration() async

    func setIsoExposureManual(durationNs: Int64, iso: Float) async throws
    func setContinuousAutoExposure() async throws

    func setFocusModeLocked(lensPosition: Float) async throws
    /// Locks focus at a lens position.
    ///
    /// - Parameter waitsForLens: `true` returns once the lens is there. `false` returns at once, for a camera that
    ///   delivers no frames: it confirms a position only with a frame.
    func setFocusModeLocked(lensPosition: Float, waitsForLens: Bool) async throws
    func setContinuousAutoFocus() async throws

    func setWhiteBalanceModeLocked(gains: WhiteBalanceGains) async throws
    func setContinuousAutoWhiteBalance() async throws
    func setWhiteBalanceLocked() async throws

    /// Locks WB to one of Apple's named temperature/tint presets and awaits
    /// the first delivered buffer that has the new gains applied.
    ///
    /// Wraps `AVCaptureDevice.setWhiteBalanceModeLocked(whiteBalanceTemperatureAndTintValues:handler:)`
    /// (iOS 26.0+) and bridges its `handler` to async/await with the deadline
    /// `CameraWait.whiteBalance(frame:)`. AVF fires the handler within
    /// 1–3 frames in steady state; a longer deadline blocks the calibration flow
    /// unnecessarily on a genuine miss. Returns the buffer timestamp AVF reports as the first frame
    /// carrying the preset gains (`CMTime.invalid` if the deadline fired —
    /// logged at error level). Caller must hold `lockForConfiguration()`.
    func setWhiteBalanceModeLockedToPresetAwaitingApply(_ preset: WhiteBalancePreset) async -> CMTime

    /// Locks WB to explicit gains and awaits buffer-with-gains, same shape as
    /// the preset variant. A white calibration calls it before each reading, so
    /// that it reads only frames with the gains that it set.
    func setWhiteBalanceModeLockedToGainsAwaitingApply(_ gains: WhiteBalanceGains) async -> CMTime

    /// Awaits `isAdjustingExposure == false` via KVO.
    ///
    /// Returns immediately if already settled; times out after `CameraWait.settling(frame:)`. Mirrors
    /// `awaitWBSettled`.
    func awaitAESettled() async

    /// Current WB gains applied by the device (continuous AWB or a prior manual lock).
    var currentDeviceWBGains: WhiteBalanceGains { get async }

    /// Apple's built-in gray-world gains for the current scene.
    ///
    /// `AVCaptureDevice.grayWorldDeviceWhiteBalanceGains` — assumes a neutral
    /// subject (gray card) fills the center 50% of the frame. Available
    /// regardless of WB mode. Apply via `setWhiteBalanceModeLocked(gains:)`.
    var grayWorldDeviceWBGains: WhiteBalanceGains { get async }

    /// Awaits AWB convergence.
    ///
    /// Returns immediately if already settled; times out after `CameraWait.settling(frame:)`.
    func awaitWBSettled() async

    func setZoomFactor(_ factor: Double) async throws
    func setExposureCompensation(_ steps: Int) async throws

    func setVideoFrameDurationRange(
        minFrameDurationFps: Int,
        maxFrameDurationFps: Int
    ) async throws

    // Stage 03 — KVO-backed device-state stream (ADR-14). Rule 3 of
    // ISO/exposure coupling reads `lastSnapshot`.
    func snapshotStream() -> AsyncStream<DeviceStateSnapshot>
    var lastSnapshot: DeviceStateSnapshot? { get async }

    /// Reads the device's values now, whether or not KVO announced a change.
    func readSnapshot() async -> DeviceStateSnapshot?

    /// Begins ingesting KVO snapshots into `lastSnapshot`. No-op if already running.
    ///
    /// Called by `CameraEngine.open()` after the session is built so that Rule 3
    /// of the ISO/exposure coupling has a populated `lastSnapshot` to read.
    func installKVOIngest() async

    /// Cancels the KVO ingest task and drops the observer. No-op if not running.
    func cancelKVO() async

    /// Returns a per-format dump of every `AVCaptureDevice.Format`
    /// (FourCC, dimensions, FPS ranges, bit-depth tag, FOV, zoom, color spaces).
    ///
    /// Used by `ViewModel.dumpCapabilities` to snapshot the format table to
    /// `Documents/capabilities.txt`. Returns `[]` on fakes that don't surface
    /// real AVFoundation formats.
    func dumpAllFormats() async -> [String]

    /// Current lens aperture (f-number) reported by the device — written into
    /// still-capture EXIF. Returns `0` on fakes that don't model optics.
    var lensAperture: Float { get async }
}

extension CaptureDeviceProviding {
    /// Default: the last snapshot, for fakes without a device to read.
    public func readSnapshot() async -> DeviceStateSnapshot? { await lastSnapshot }

    /// Default: no frame-rate data, for format-less test fakes.
    ///
    /// `LiveCaptureDevice` overrides this with the real per-resolution ranges.
    public var supportedFrameRates: [FrameRateRange] {
        get async { [] }
    }

    /// Default: not binned, for format-less fakes.
    public var isActiveFormatBinned: Bool {
        get async { false }
    }

    /// Default: on, for fakes without tone mapping, so that they raise no warning.
    public var isGlobalToneMappingEnabled: Bool {
        get async { true }
    }

    /// Default: the setter without the choice, for fakes without a lens.
    public func setFocusModeLocked(lensPosition: Float, waitsForLens: Bool) async throws {
        try await setFocusModeLocked(lensPosition: lensPosition)
    }

    /// Default: `(0, 0)` for format-less fakes; `LiveCaptureDevice` reads the
    /// real hardware durations.
    public var activeFrameDurationSecondsForTest: (min: Double, max: Double) {
        get async { (0, 0) }
    }
}

// MARK: - DeviceStateSnapshot (ADR-14; KVO stream wired Stage 03)

public struct DeviceStateSnapshot: Sendable, Hashable {
    public let iso: Float
    public let exposureDurationNs: Int64
    public let lensPosition: Float
    public let whiteBalanceGains: WhiteBalanceGains
    public let isAdjustingExposure: Bool
    /// Mid-autofocus flag (`AVCaptureDevice.isAdjustingFocus`).
    ///
    /// KVO-observed so a focus transition pushes a fresh snapshot. Feeds
    /// `CameraFrameMetadata.focusState`.
    public let isAdjustingFocus: Bool
    /// White-balance-adjusting flag (`AVCaptureDevice.isAdjustingWhiteBalance`).
    ///
    /// KVO-observed; feeds `CameraFrameMetadata.wbState`.
    public let isAdjustingWhiteBalance: Bool
    /// Exposure mode is `.locked` or `.custom`, so exposure time and ISO are both fixed.
    public let isExposureLocked: Bool
    public let isFocusLocked: Bool
    public let isWhiteBalanceLocked: Bool
    public let systemPressureLevel: SystemPressureLevel
    /// When the values were read, in nanoseconds on the host clock; 0 if not known.
    public let readNs: Int64

    public init(
        iso: Float, exposureDurationNs: Int64, lensPosition: Float,
        whiteBalanceGains: WhiteBalanceGains, isAdjustingExposure: Bool,
        isAdjustingFocus: Bool = false, isAdjustingWhiteBalance: Bool = false,
        isExposureLocked: Bool = false, isFocusLocked: Bool = false, isWhiteBalanceLocked: Bool = false,
        systemPressureLevel: SystemPressureLevel, readNs: Int64 = 0
    ) {
        self.iso = iso
        self.exposureDurationNs = exposureDurationNs
        self.lensPosition = lensPosition
        self.whiteBalanceGains = whiteBalanceGains
        self.isAdjustingExposure = isAdjustingExposure
        self.isAdjustingFocus = isAdjustingFocus
        self.isAdjustingWhiteBalance = isAdjustingWhiteBalance
        self.isExposureLocked = isExposureLocked
        self.isFocusLocked = isFocusLocked
        self.isWhiteBalanceLocked = isWhiteBalanceLocked
        self.systemPressureLevel = systemPressureLevel
        self.readNs = readNs
    }
}

public enum SystemPressureLevel: String, Sendable, Hashable {
    case nominal
    case fair
    case serious
    case critical
    case shutdown
}

// MARK: - Production implementation

/// Production implementation: wraps a single back-facing wide-angle AVCaptureDevice (D-08).
/// CameraSession receives avDevice for sessionQueue work; tests never reach this type.
final actor LiveCaptureDevice: CaptureDeviceProviding {
    // nonisolated(unsafe): accessed from nonisolated snapshotStream() factory;
    // AVCaptureDevice mutations always gate through lockForConfiguration() on
    // sessionQueue (ADR-07), so cross-isolation reads are safe.
    nonisolated(unsafe) let avDevice: AVCaptureDevice

    init(avDevice: AVCaptureDevice) {
        self.avDevice = avDevice
    }

    var uniqueID: String { avDevice.uniqueID }

    var activeFormatSize: Size {
        let dims = CMVideoFormatDescriptionGetDimensions(avDevice.activeFormat.formatDescription)
        return Size(width: Int(dims.width), height: Int(dims.height))
    }

    var activeFrameDurationSecondsForTest: (min: Double, max: Double) {
        (
            CMTimeGetSeconds(avDevice.activeVideoMinFrameDuration),
            CMTimeGetSeconds(avDevice.activeVideoMaxFrameDuration)
        )
    }

    var supportedSizes: [Size] {
        // `avDevice.formats` returns one entry per (dimensions, FPS range,
        // binned/full readout, pixel-range) combination — so each resolution
        // typically appears 4–8 times. Callers (and the public picker) want
        // a *unique* list of selectable resolutions, sorted by area.
        //
        // Filter: FullRange ('420f') only; VideoRange ('420v') is rejected
        // per user directive 2026-05-13. Minimum 640×480 ("480p floor") —
        // smaller formats (352×288, 480×360) are not user-meaningful for
        // this app. Contradicts G-17 / architecture/03-camera-session.md
        // §Enumeration which accepts VideoRange.
        CaptureFormatChoice.sizes(of: avDevice.fullRangeFormats.map(\.captureFormat))
    }

    var supportedFrameRates: [FrameRateRange] {
        // Matches `supportedSizes`. A size can appear more than once — e.g. a full-FOV
        // 1–60 range and a binned 2–240 slow-mo range at the same dimensions.
        CaptureFormatChoice.frameRateRanges(of: avDevice.fullRangeFormats.map(\.captureFormat))
    }

    var isActiveFormatBinned: Bool { avDevice.activeFormat.isVideoBinned }

    var isGlobalToneMappingEnabled: Bool { avDevice.isGlobalToneMappingEnabled }

    /// Internal debug helper — enumerates every `AVCaptureDevice.Format`.
    ///
    /// Each entry: FourCC, dimensions, FPS ranges, and bit-depth/range tag.
    /// Called from `ViewModel.dumpCapabilities` to write a one-shot
    /// snapshot to `Documents/capabilities.txt`. No filtering — includes
    /// formats we explicitly reject (VideoRange, 10-bit, sub-480p) so we
    /// can see what the device actually surfaces.
    func dumpAllFormats() -> [String] {
        avDevice.formats.map { format in
            let desc = format.formatDescription
            let dims = CMVideoFormatDescriptionGetDimensions(desc)
            let pixelFormat = CMFormatDescriptionGetMediaSubType(desc)
            let four = fourCC(pixelFormat)
            let tag = bitDepthRangeTag(pixelFormat)
            let fps = format.videoSupportedFrameRateRanges
                .map { r -> String in
                    let mn = Int(r.minFrameRate.rounded())
                    let mx = Int(r.maxFrameRate.rounded())
                    return mn == mx ? "\(mn)" : "\(mn)-\(mx)"
                }
                .joined(separator: ",")
            let binned = format.isVideoBinned ? "binned" : "full"
            let hdr = format.isVideoHDRSupported ? " hdr" : ""
            let fov = String(format: "%.0f°", format.videoFieldOfView)
            let zoom = String(format: "%.1fx", format.videoMaxZoomFactor)
            let colorSpaces = format.supportedColorSpaces
                .map { space -> String in
                    switch space {
                    case .sRGB: return "sRGB"
                    case .P3_D65: return "P3"
                    case .HLG_BT2020: return "HLG"
                    case .appleLog: return "AppleLog"
                    @unknown default: return "cs?"
                    }
                }
                .joined(separator: "+")
            return
                "'\(four)' \(dims.width)×\(dims.height) fps=\(fps) \(tag) "
                + "[\(binned)\(hdr) fov=\(fov) zoom≤\(zoom) cs=\(colorSpaces)]"
        }
    }

    var isoRange: ClosedRange<Float> {
        avDevice.activeFormat.minISO...avDevice.activeFormat.maxISO
    }

    var exposureDurationRangeNs: ClosedRange<Int64> { avDevice.activeFormat.exposureDurationRangeNs }

    var maxWhiteBalanceGain: Float { avDevice.maxWhiteBalanceGain }

    var minAvailableVideoZoomFactor: Double { Double(avDevice.minAvailableVideoZoomFactor) }
    var maxAvailableVideoZoomFactor: Double { Double(avDevice.maxAvailableVideoZoomFactor) }
    var minExposureTargetBias: Float { avDevice.minExposureTargetBias }
    var maxExposureTargetBias: Float { avDevice.maxExposureTargetBias }

    var lensAperture: Float { avDevice.lensAperture }

    func lockForConfiguration() throws { try avDevice.lockForConfiguration() }
    func unlockForConfiguration() { avDevice.unlockForConfiguration() }

    func setIsoExposureManual(durationNs: Int64, iso: Float) throws {
        try avDevice.setCustomExposure(durationNs: durationNs, iso: iso)
    }

    func setContinuousAutoExposure() throws {
        guard avDevice.isExposureModeSupported(.continuousAutoExposure) else { return }
        avDevice.exposureMode = .continuousAutoExposure
    }

    /// Locks focus and awaits the lens settling at `lensPosition`.
    ///
    /// The AVF completion handler fires when the lens reaches the position
    /// (`CameraWait.focus(frame:)` as timeout fallback); the `async` return is the
    /// "focus settled" signal to callers — awaiting this call resolves only once
    /// the lens has physically settled.
    func setFocusModeLocked(lensPosition: Float) async throws {
        try await setFocusModeLocked(lensPosition: lensPosition, waitsForLens: true)
    }

    func setFocusModeLocked(lensPosition: Float, waitsForLens: Bool) async throws {
        // Raises for a position outside 0...1, and on a camera whose lens cannot be set.
        guard avDevice.isLockingFocusWithCustomLensPositionSupported, (0...1).contains(lensPosition) else {
            throw EngineError.settingsConflict(
                reason: "The camera does not take lens position \(lensPosition) (allowed: 0 to 1, "
                    + "on a camera with a movable lens).")
        }
        if waitsForLens {
            _ = await focusApplyAwait(avDevice: avDevice, lensPosition: lensPosition)
        } else {
            avDevice.setFocusModeLocked(lensPosition: lensPosition, completionHandler: nil)
        }
    }

    func setContinuousAutoFocus() throws {
        guard avDevice.isFocusModeSupported(.continuousAutoFocus) else { return }
        avDevice.focusMode = .continuousAutoFocus
    }

    func setWhiteBalanceModeLocked(gains: WhiteBalanceGains) throws {
        guard avDevice.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
            throw EngineError.settingsConflict(reason: "The camera does not take manual white-balance gains.")
        }
        avDevice.setWhiteBalanceModeLocked(with: avDevice.supportedGains(gains), completionHandler: nil)
    }

    func setContinuousAutoWhiteBalance() throws {
        guard avDevice.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) else { return }
        avDevice.whiteBalanceMode = .continuousAutoWhiteBalance
    }

    func setWhiteBalanceLocked() throws {
        guard avDevice.isWhiteBalanceModeSupported(.locked) else { return }
        avDevice.whiteBalanceMode = .locked
    }

    func setWhiteBalanceModeLockedToPresetAwaitingApply(_ preset: WhiteBalancePreset) async -> CMTime {
        let avPreset: AVCaptureDevice.WhiteBalanceTemperatureAndTintValues
        switch preset {
        case .daylight: avPreset = .daylight
        case .cloudy: avPreset = .cloudy
        case .shadow: avPreset = .shadow
        case .tungsten: avPreset = .tungsten
        case .fluorescent: avPreset = .fluorescent
        }
        return await wbApplyAwait(avDevice: avDevice, kind: .preset(avPreset, label: preset.rawValue))
    }

    func setWhiteBalanceModeLockedToGainsAwaitingApply(_ gains: WhiteBalanceGains) async -> CMTime {
        return await wbApplyAwait(avDevice: avDevice, kind: .gains(avDevice.supportedGains(gains)))
    }

    func awaitAESettled() async {
        await aeSettledWait(avDevice: avDevice)
    }

    func setZoomFactor(_ factor: Double) throws {
        try avDevice.setCheckedZoomFactor(factor)
    }

    func setExposureCompensation(_ steps: Int) throws {
        try avDevice.setCheckedExposureTargetBias(Float(steps))
    }

    func setVideoFrameDurationRange(minFrameDurationFps: Int, maxFrameDurationFps: Int) throws {
        // Clamp to the active format's supported range — an fps beyond what the
        // current format supports makes setActiveVideoMin/MaxFrameDuration: throw
        // an uncaught NSException. See clampFrameDuration.
        let ranges = avDevice.activeFormat.videoSupportedFrameRateRanges
        avDevice.activeVideoMinFrameDuration = clampFrameDuration(
            CMTimeMake(value: 1, timescale: Int32(minFrameDurationFps)), toSupportedRanges: ranges)
        avDevice.activeVideoMaxFrameDuration = clampFrameDuration(
            CMTimeMake(value: 1, timescale: Int32(maxFrameDurationFps)), toSupportedRanges: ranges)
    }

    private var kvoObserver: DeviceKVOObserver?
    private var _lastSnapshot: DeviceStateSnapshot?
    private var ingestTask: Task<Void, Never>?

    var lastSnapshot: DeviceStateSnapshot? { _lastSnapshot }

    func readSnapshot() -> DeviceStateSnapshot? { DeviceKVOObserver.snapshot(avDevice: avDevice) }

    nonisolated func snapshotStream() -> AsyncStream<DeviceStateSnapshot> {
        let (stream, _) = DeviceKVOObserver.makeStream(avDevice: avDevice)
        return stream
    }

    func installKVOIngest() {
        guard ingestTask == nil else { return }
        let (stream, observer) = DeviceKVOObserver.makeStream(avDevice: avDevice)
        kvoObserver = observer
        ingestTask = Task { [weak self] in
            for await snap in stream {
                if Task.isCancelled { return }
                await self?.setLastSnapshot(snap)
            }
        }
    }

    func cancelKVO() {
        ingestTask?.cancel()
        ingestTask = nil
        kvoObserver = nil
    }

    private func setLastSnapshot(_ snap: DeviceStateSnapshot) {
        _lastSnapshot = snap
    }

    /// Current WB gains applied by AVCaptureDevice — whatever continuous AWB or a
    /// prior manual lock most recently set.
    ///
    /// Reads `avDevice.deviceWhiteBalanceGains`.
    var currentDeviceWBGains: WhiteBalanceGains {
        let g = avDevice.deviceWhiteBalanceGains
        return WhiteBalanceGains(red: g.redGain, green: g.greenGain, blue: g.blueGain)
    }

    /// Apple's built-in gray-world gains for the current scene.
    ///
    /// Reads `avDevice.grayWorldDeviceWhiteBalanceGains`. Apple computes these
    /// from the center 50% of the frame assuming a neutral subject; readable
    /// regardless of WB mode. Apply via `setWhiteBalanceModeLocked(gains:)`.
    var grayWorldDeviceWBGains: WhiteBalanceGains {
        let g = avDevice.grayWorldDeviceWhiteBalanceGains
        return WhiteBalanceGains(red: g.redGain, green: g.greenGain, blue: g.blueGain)
    }

    /// Awaits `isAdjustingWhiteBalance == false` via KVO.
    ///
    /// Returns immediately if already settled. Times out after
    /// `CameraWait.settling(frame:)` (defensive — a rarely-stalled AWB shouldn't
    /// hang calibration). Source: WWDC 2014 §508 manual-controls flow.
    func awaitWBSettled() async {
        await wbSettledWait(avDevice: avDevice)
    }
}

// MARK: - KVO convergence helper (nonisolated free function)

/// Discriminator for `wbApplyAwait`, which bridges the handler of two AVF entry points.
///
/// They take a preset or gains. The preset case carries a string label that's surfaced in the
/// deadline-miss error log, so field traces identify which apply call missed.
private enum WBApplyKind {
    case preset(AVCaptureDevice.WhiteBalanceTemperatureAndTintValues, label: String)
    case gains(AVCaptureDevice.WhiteBalanceGains)
}

/// The completion handler for a setting: hands the time of the confirming frame to `resumeOnce`.
///
/// A handler that comes after the deadline is logged with its delay. With the line of the missed deadline that tells
/// a camera that confirms late from one that never does.
private func confirmation(
    of setting: String, _ value: String, _ resumeOnce: @escaping @Sendable (CMTime) -> Bool
) -> @Sendable (CMTime) -> Void {
    let start = ContinuousClock.now
    return { time in
        guard !resumeOnce(time) else { return }
        CameraKitLog.notice(.engine, "\(setting) handler came late, after \(ContinuousClock.now - start) (\(value))")
    }
}

/// Locks WB via the requested AVF API and resumes when AVF reports the first
/// buffer carrying the new gains.
///
/// Returns the AVF-supplied buffer timestamp, or `CMTime.invalid` if the
/// deadline fired (logged at error level so field traces surface the miss
/// frequency). CAS-races the handler against the deadline so a missed callback
/// can't hang calibration. Mirrors the `wbSettledWait` pattern (ADR-30 —
/// `withTaskGroup` over an unresumed continuation is forbidden).
private func wbApplyAwait(
    avDevice: AVCaptureDevice,
    kind: WBApplyKind
) async -> CMTime {
    // The gains setter raises on a camera without this.
    guard avDevice.isLockingWhiteBalanceWithCustomDeviceGainsSupported else {
        CameraKitLog.error(.engine, "the camera does not take a manual white balance")
        return .invalid
    }
    nonisolated(unsafe) let dev = avDevice

    return await withCheckedContinuation { (cont: CheckedContinuation<CMTime, Never>) in
        let resumed = ManagedAtomic<Bool>(false)
        let resumeOnce: @Sendable (CMTime) -> Bool = { t in
            let (won, _) = resumed.compareExchange(
                expected: false, desired: true,
                ordering: .sequentiallyConsistent
            )
            if won { cont.resume(returning: t) }
            return won
        }

        let kindLabel: String =
            switch kind {
            case .preset(_, let label): "preset=\(label)"
            case .gains(let g): "gains=(\(g.redGain), \(g.greenGain), \(g.blueGain))"
            }
        let confirm = confirmation(of: "wb-apply", kindLabel, resumeOnce)
        switch kind {
        case .preset(let avPreset, _):
            dev.setWhiteBalanceModeLocked(
                whiteBalanceTemperatureAndTintValues: avPreset, handler: confirm)
        case .gains(let avGains):
            dev.setWhiteBalanceModeLocked(with: avGains, completionHandler: confirm)
        }

        let deadline = CameraWait.whiteBalance(frame: dev.frameDuration)
        Task {
            try? await Task.sleep(for: deadline)
            if resumeOnce(.invalid) {
                CameraKitLog.error(
                    .engine,
                    "wb-apply handler missed its deadline of \(deadline) (\(kindLabel))")
            }
        }
    }
}

/// Locks focus at `lensPosition` and resumes when AVF reports the lens has
/// reached the requested position.
///
/// Returns the AVF-supplied buffer timestamp, or `CMTime.invalid` if the
/// deadline `CameraWait.focus(frame:)` fired (logged at error level so field
/// traces surface the miss frequency). CAS-races the completion handler against
/// the deadline so a missed callback can't hang the caller. Mirrors
/// `wbApplyAwait` (ADR-30 — `withTaskGroup` over an unresumed continuation is
/// forbidden).
private func focusApplyAwait(
    avDevice: AVCaptureDevice,
    lensPosition: Float
) async -> CMTime {
    nonisolated(unsafe) let dev = avDevice

    return await withCheckedContinuation { (cont: CheckedContinuation<CMTime, Never>) in
        let resumed = ManagedAtomic<Bool>(false)
        let resumeOnce: @Sendable (CMTime) -> Bool = { t in
            let (won, _) = resumed.compareExchange(
                expected: false, desired: true,
                ordering: .sequentiallyConsistent
            )
            if won { cont.resume(returning: t) }
            return won
        }

        dev.setFocusModeLocked(
            lensPosition: lensPosition,
            completionHandler: confirmation(of: "focus-apply", "lensPosition=\(lensPosition)", resumeOnce))

        let deadline = CameraWait.focus(frame: dev.frameDuration)
        Task {
            try? await Task.sleep(for: deadline)
            if resumeOnce(.invalid) {
                CameraKitLog.error(
                    .engine,
                    "focus-apply handler missed its deadline of \(deadline) (lensPosition=\(lensPosition))")
            }
        }
    }
}

/// Awaits `AVCaptureDevice.isAdjustingExposure == false` via KVO, for `CameraWait.settling(frame:)` at most.
///
/// Mirrors `wbSettledWait` exactly — same CAS+deadline structure.
private func aeSettledWait(avDevice: AVCaptureDevice) async {
    if !avDevice.isAdjustingExposure { return }

    nonisolated(unsafe) let dev = avDevice

    // `NSKeyValueObservation` is non-Sendable; share it across the @Sendable KVO
    // closure and deadline Task via `Mutex<…>`, which is unconditionally Sendable.
    // CAS still owns the resume-once invariant; Mutex only serializes token I/O.
    let tokenSlot = Mutex<NSKeyValueObservation?>(nil)

    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let resumed = ManagedAtomic<Bool>(false)

        let resumeOnce: @Sendable () -> Void = {
            let (won, _) = resumed.compareExchange(
                expected: false, desired: true,
                ordering: .sequentiallyConsistent
            )
            guard won else { return }
            tokenSlot.withLock { token in
                token?.invalidate()
                token = nil
            }
            cont.resume()
        }

        tokenSlot.withLock { token in
            token = dev.observe(
                \.isAdjustingExposure, options: [.new]
            ) { _, change in
                guard change.newValue == false else { return }
                resumeOnce()
            }
        }

        if !dev.isAdjustingExposure {
            resumeOnce()
            return
        }

        let deadline = CameraWait.settling(frame: dev.frameDuration)
        Task {
            try? await Task.sleep(for: deadline)
            resumeOnce()
        }
    }
}

/// Awaits `AVCaptureDevice.isAdjustingWhiteBalance == false` via KVO, for `CameraWait.settling(frame:)` at most.
///
/// Uses `ManagedAtomic<Bool>` CAS to guarantee exactly-once continuation resume
/// across the KVO and deadline branches (ADR-30). `withTaskGroup`
/// is explicitly NOT used: a child task suspended on an unresumed
/// `withCheckedContinuation` cannot respond to cancellation, causing the group to
/// hang indefinitely when AWB stalls.
private func wbSettledWait(avDevice: AVCaptureDevice) async {
    if !avDevice.isAdjustingWhiteBalance { return }

    // `AVCaptureDevice` is not `Sendable`; capture via `nonisolated(unsafe) let`
    // so the `@Sendable` closure can close over it without a concurrency diagnostic.
    // Mutations always gate through `lockForConfiguration()` on sessionQueue (ADR-07).
    nonisolated(unsafe) let dev = avDevice

    // `NSKeyValueObservation` is non-Sendable; share it across the @Sendable KVO
    // closure and deadline Task via `Mutex<…>`, which is unconditionally Sendable.
    // CAS still owns the resume-once invariant; Mutex only serializes token I/O.
    let tokenSlot = Mutex<NSKeyValueObservation?>(nil)

    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
        let resumed = ManagedAtomic<Bool>(false)

        let resumeOnce: @Sendable () -> Void = {
            let (won, _) = resumed.compareExchange(
                expected: false, desired: true,
                ordering: .sequentiallyConsistent
            )
            guard won else { return }
            tokenSlot.withLock { token in
                token?.invalidate()
                token = nil
            }
            cont.resume()
        }

        // KVO branch: resumes as soon as AWB settles.
        tokenSlot.withLock { token in
            token = dev.observe(
                \.isAdjustingWhiteBalance, options: [.new]
            ) { _, change in
                guard change.newValue == false else { return }
                resumeOnce()
            }
        }

        // Pre-check: if already settled by the time the observer is wired up,
        // resume immediately rather than waiting for the next KVO firing.
        if !dev.isAdjustingWhiteBalance {
            resumeOnce()
            return
        }

        // Deadline branch: resumes if AWB hasn't settled by then.
        let deadline = CameraWait.settling(frame: dev.frameDuration)
        Task {
            try? await Task.sleep(for: deadline)
            resumeOnce()
        }
    }
}

// MARK: - Format-dump helpers (file-private, used by LiveCaptureDevice.dumpAllFormats)

private func fourCC(_ code: FourCharCode) -> String {
    let bytes: [UInt8] = [
        UInt8((code >> 24) & 0xFF),
        UInt8((code >> 16) & 0xFF),
        UInt8((code >> 8) & 0xFF),
        UInt8(code & 0xFF),
    ]
    return String(bytes: bytes, encoding: .ascii) ?? "????"
}

private func bitDepthRangeTag(_ pixelFormat: FourCharCode) -> String {
    switch pixelFormat {
    case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange: return "8-bit 4:2:0 FullRange"
    case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange: return "8-bit 4:2:0 VideoRange"
    case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange: return "10-bit 4:2:0 FullRange"
    case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange: return "10-bit 4:2:0 VideoRange"
    case kCVPixelFormatType_422YpCbCr8: return "8-bit 4:2:2"
    case kCVPixelFormatType_422YpCbCr8_yuvs: return "8-bit 4:2:2 (yuvs)"
    case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange: return "10-bit 4:2:2 VideoRange"
    case kCVPixelFormatType_32BGRA: return "8-bit BGRA"
    default: return "unknown"
    }
}

// MARK: - Frame-rate clamping (crash guard)

/// Clamp a desired frame duration to what the active format actually supports.
///
/// `AVCaptureDevice.setActiveVideoMinFrameDuration:` throws an uncaught
/// `NSInvalidArgumentException` — aborting the process — when the duration is
/// shorter than the format's shortest supported frame duration (i.e. the
/// requested fps exceeds the format's max). Some supported resolutions cap at
/// 30 fps while the default 1920×1440 supports 60, so opening at such a
/// resolution with the unclamped `frameRateTargetFPS` (60) crashed
/// (`CameraCropConfigDeviceTests.appliesRequestedSupportedResolution`).
/// Comparing `CMTime`s against the format's own bounds — rather than rounding a
/// `Double` max-fps back into a timescale — avoids landing one tick past a
/// non-integer supported edge (e.g. 29.97). `minFrameDuration` is the *shortest*
/// supported duration (= max fps); `maxFrameDuration` the longest (= min fps).
func clampFrameDuration(_ desired: CMTime, toSupportedRanges ranges: [AVFrameRateRange]) -> CMTime {
    guard
        let shortest = ranges.map(\.minFrameDuration).min(by: { CMTimeCompare($0, $1) < 0 }),
        let longest = ranges.map(\.maxFrameDuration).max(by: { CMTimeCompare($0, $1) < 0 })
    else {
        return desired
    }
    if CMTimeCompare(desired, shortest) < 0 { return shortest }  // fps too high → cap to max
    if CMTimeCompare(desired, longest) > 0 { return longest }  // fps too low → floor to min
    return desired
}
