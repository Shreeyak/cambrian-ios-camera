import AVFoundation
import Foundation

/// The values that the camera takes in one format at one frame rate.
///
/// AVFoundation answers a value outside these ranges with an Objective-C exception, which Swift
/// cannot catch and which ends the app. So every value is checked against the format it will be
/// used in before the camera is changed. A change that the host asks for is refused (`check`);
/// values that the engine brings back by itself are moved into range (`clamping`).
struct SettingsLimits: Sendable, Equatable {
    let size: Size
    let fps: Int
    let iso: ClosedRange<Float>
    /// Ends at one frame duration, because a frame cannot expose for longer.
    let exposureNs: ClosedRange<Int64>
    let zoom: ClosedRange<Double>
    let evCompensation: ClosedRange<Float>

    /// Throws `EngineError.settingsConflict` naming each value out of range and its range.
    ///
    /// ISO and exposure time count only in manual exposure, the only mode in which they reach
    /// the camera; settings keep their last manual values after a return to automatic.
    func check(_ settings: CameraSettings) throws {
        var refused: [String] = []
        if settings.exposureMode == .manual {
            if let iso = settings.iso, !self.iso.contains(Float(iso)) {
                refused.append("ISO \(iso) (allowed: \(isoSteps.lowerBound) to \(isoSteps.upperBound))")
            }
            if let ns = settings.exposureTimeNs, !exposureNs.contains(ns) {
                refused.append(
                    "an exposure time of \(Self.ms(ns)) ms (allowed: \(Self.ms(exposureNs.lowerBound)) to "
                        + "\(Self.ms(exposureNs.upperBound)) ms)")
            }
        }
        if let zoom = settings.zoomRatio, !self.zoom.contains(zoom) {
            refused.append(
                "zoom \(Self.short(zoom)) (allowed: \(Self.short(self.zoom.lowerBound)) to "
                    + "\(Self.short(self.zoom.upperBound)))")
        }
        if let ev = settings.evCompensation, !evCompensation.contains(Float(ev)) {
            refused.append(
                "exposure compensation \(ev) (allowed: \(Self.short(Double(evCompensation.lowerBound))) to "
                    + "\(Self.short(Double(evCompensation.upperBound))))")
        }
        if let focus = settings.focusDistance, !(0.0...1.0).contains(focus) {
            refused.append("focus distance \(Self.short(focus)) (allowed: 0 to 1)")
        }
        guard refused.isEmpty else {
            throw EngineError.settingsConflict(
                reason: "At \(size.width)x\(size.height) and \(fps) fps the camera does not take "
                    + refused.joined(separator: " or ") + ".")
        }
    }

    /// `settings` with ISO, exposure time, zoom and exposure compensation moved to the nearest
    /// limit where `check` would refuse them.
    ///
    /// Focus has the same range in every format, so a value outside it is a mistake and stays.
    func clamping(_ settings: CameraSettings) -> CameraSettings {
        var out = settings
        if settings.exposureMode == .manual {
            out.iso = settings.iso.map { Self.clamp($0, to: isoSteps) }
            out.exposureTimeNs = settings.exposureTimeNs.map { Self.clamp($0, to: exposureNs) }
        }
        out.zoomRatio = settings.zoomRatio.map { Self.clamp($0, to: zoom) }
        out.evCompensation = settings.evCompensation.map { Self.clamp($0, to: Self.steps(in: evCompensation)) }
        return out
    }

    /// The whole ISO values in range.
    private var isoSteps: ClosedRange<Int> { Self.steps(in: iso) }

    private static func steps(in range: ClosedRange<Float>) -> ClosedRange<Int> {
        let lower = Int(range.lowerBound.rounded(.up))
        return lower...max(lower, Int(range.upperBound.rounded(.down)))
    }

    private static func clamp<T: Comparable>(_ value: T, to range: ClosedRange<T>) -> T {
        min(range.upperBound, max(range.lowerBound, value))
    }

    private static func ms(_ ns: Int64) -> String { short(Double(ns) / 1_000_000) }
    private static func short(_ value: Double) -> String { String(format: "%.4g", value) }
}

extension SettingsLimits {
    /// The limits once `format` is active on `device` at `fps`, whatever is active now.
    init(format: AVCaptureDevice.Format, of device: AVCaptureDevice, fps: Int) {
        let dimensions = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
        self.init(
            size: Size(width: Int(dimensions.width), height: Int(dimensions.height)), fps: fps,
            iso: format.minISO...max(format.minISO, format.maxISO),
            exposureNs: CameraEngine.fpsConstrainedExposureRange(
                sensorRange: format.exposureDurationRangeNs, lockedFps: fps),
            // The back wide-angle camera is one physical camera, whose zoom starts at 1.
            zoom: 1...max(1, Double(format.videoMaxZoomFactor)),
            evCompensation: device.minExposureTargetBias...device.maxExposureTargetBias)
    }

    /// The limits of the format that is active on `device` now, at `fps`.
    init(activeOn device: any CaptureDeviceProviding, fps: Int) async {
        self.init(
            size: await device.activeFormatSize, fps: fps, iso: await device.isoRange,
            exposureNs: CameraEngine.fpsConstrainedExposureRange(
                sensorRange: await device.exposureDurationRangeNs, lockedFps: fps),
            zoom: await device.minAvailableVideoZoomFactor...device.maxAvailableVideoZoomFactor,
            evCompensation: await device.minExposureTargetBias...device.maxExposureTargetBias)
    }
}

extension AVCaptureDevice {
    /// The formats that CameraKit opens: full-range 420f, in the camera's order.
    var fullRangeFormats: [AVCaptureDevice.Format] {
        formats.filter {
            CMFormatDescriptionGetMediaSubType($0.formatDescription)
                == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        }
    }

    /// How long a frame lasts at the rate the camera is locked to, or zero while that is not known.
    var frameDuration: Duration {
        activeVideoMaxFrameDuration.isNumeric ? .seconds(activeVideoMaxFrameDuration.seconds) : .zero
    }
}

extension AVCaptureDevice.Format {
    /// What the choice of a format depends on.
    var captureFormat: CaptureFormat {
        let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
        return CaptureFormat(
            size: Size(width: Int(dimensions.width), height: Int(dimensions.height)),
            frameRates: videoSupportedFrameRateRanges.map {
                Int($0.minFrameRate.rounded(.down))...Int($0.maxFrameRate.rounded(.down))
            },
            isBinned: isVideoBinned, isHDRCapable: isVideoHDRSupported)
    }

    /// Shortest and longest exposure time in nanoseconds, each rounded down.
    var exposureDurationRangeNs: ClosedRange<Int64> {
        // Guard non-finite CMTimes: a non-materialized format (seen under
        // `xcodebuild test`) yields NaN/inf durations, and `Int64(_:)` traps on
        // those. Fall back to a collapsed bound rather than crash. See
        // `CMTime.finiteNanoseconds`.
        let minNs = minExposureDuration.finiteNanoseconds ?? 0
        let maxNs = maxExposureDuration.finiteNanoseconds ?? minNs
        // `lo...hi` traps if lo > hi; order defensively (a non-finite max above
        // collapses to minNs, but a malformed format could still invert them).
        return min(minNs, maxNs)...max(minNs, maxNs)
    }
}

// MARK: - Setters that check first

/// `AVCaptureDevice`'s setters that raise `NSRangeException` for a value out of range, each
/// behind a check against the format that is active at that moment.
///
/// The caller holds `lockForConfiguration()`; without it they raise `NSGenericException`.
extension AVCaptureDevice {

    /// Switches global tone mapping on, so that one tone curve applies to the whole picture.
    ///
    /// Has to come after every change of the active format or of the session's preset, and after
    /// the input joins a session: each switches it off. The engine reads it back and warns if it
    /// is off.
    func enableGlobalToneMapping() {
        // Setting it on a format without support raises.
        guard activeFormat.isGlobalToneMappingSupported else {
            CameraKitLog.warning(.engine, "the active format does not support global tone mapping")
            return
        }
        isGlobalToneMappingEnabled = true
    }

    func setCustomExposure(durationNs: Int64, iso: Float) throws {
        let format = activeFormat
        let times = format.exposureDurationRangeNs
        guard isExposureModeSupported(.custom), format.minISO <= iso, iso <= format.maxISO, times.contains(durationNs)
        else {
            throw EngineError.settingsConflict(
                reason: "The camera's format does not take ISO \(iso) with an exposure of \(durationNs) ns "
                    + "(allowed: ISO \(format.minISO) to \(format.maxISO), \(times.lowerBound) to "
                    + "\(times.upperBound) ns).")
        }
        // The limits in nanoseconds are rounded, so either can lie just outside the real one.
        let duration = CMTimeMinimum(
            format.maxExposureDuration,
            CMTimeMaximum(format.minExposureDuration, CMTimeMake(value: durationNs, timescale: 1_000_000_000)))
        setExposureModeCustom(duration: duration, iso: iso, completionHandler: nil)
    }

    /// Hands a custom exposure back to the camera, which has to come before every change of format.
    ///
    /// The camera keeps a custom exposure for as long as the app runs, also after its session has
    /// ended. While it is in force, `activeVideoMinFrameDuration` and `activeVideoMaxFrameDuration`
    /// apply the same ISO again in the new format, and that raises when the new format does not
    /// reach it. `iso` can lag behind the value that was set, so it cannot tell whether it fits.
    func releaseCustomExposure() throws {
        guard exposureMode == .custom else { return }
        if isExposureModeSupported(.continuousAutoExposure) { exposureMode = .continuousAutoExposure }
        // The mode changes at once, or not at all if the camera refused it.
        guard exposureMode != .custom else {
            throw EngineError.settingsConflict(
                reason: "The camera did not release its manual exposure, so its format cannot change.")
        }
    }

    func setCheckedZoomFactor(_ factor: Double) throws {
        let range = Double(minAvailableVideoZoomFactor)...Double(activeFormat.videoMaxZoomFactor)
        guard range.contains(factor) else {
            throw EngineError.settingsConflict(
                reason: "The camera's format does not take zoom \(factor) "
                    + "(allowed: \(range.lowerBound) to \(range.upperBound)).")
        }
        videoZoomFactor = CGFloat(factor)
    }

    func setCheckedExposureTargetBias(_ bias: Float) throws {
        guard minExposureTargetBias <= bias, bias <= maxExposureTargetBias else {
            throw EngineError.settingsConflict(
                reason: "The camera does not take exposure compensation \(bias) "
                    + "(allowed: \(minExposureTargetBias) to \(maxExposureTargetBias)).")
        }
        setExposureTargetBias(bias, completionHandler: nil)
    }

    /// `gains` with each channel moved into the range that the camera takes.
    ///
    /// Gains are measured from a picture, so an extreme patch can ask for more than there is.
    func supportedGains(_ gains: CameraKit.WhiteBalanceGains) -> AVCaptureDevice.WhiteBalanceGains {
        func supported(_ gain: Float) -> Float { min(maxWhiteBalanceGain, max(1, gain)) }
        return AVCaptureDevice.WhiteBalanceGains(
            redGain: supported(gains.red), greenGain: supported(gains.green), blueGain: supported(gains.blue))
    }
}
