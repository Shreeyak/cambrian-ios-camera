import CoreGraphics
import Foundation

// MARK: - Core geometry types

public struct Size: Sendable, Hashable {
    public let width: Int
    public let height: Int
    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct Rect: Sendable, Hashable {
    public let x: Int
    public let y: Int
    public let width: Int
    public let height: Int
    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

// MARK: - Session capabilities

/// A capture resolution paired with a frame-rate range it supports.
///
/// One entry per (size, `videoSupportedFrameRateRanges` range) the device offers as a
/// full-range 420f format, so a size can appear more than once — e.g. a full-FOV
/// `1–60` range and a binned slow-mo `2–240` range at the same dimensions
/// (configurable-frame-rate). `minFps`/`maxFps` are the inclusive integer bounds a
/// caller may pass as `OpenConfiguration.targetFps` for that resolution.
public struct FrameRateRange: Sendable, Hashable {
    public let size: Size
    public let minFps: Int
    public let maxFps: Int
    /// Whether the format with this range is a binned one.
    ///
    /// `OpenConfiguration.binning` selects between the entries of a size.
    public let isBinned: Bool

    public init(size: Size, minFps: Int, maxFps: Int, isBinned: Bool = false) {
        self.size = size
        self.minFps = minFps
        self.maxFps = maxFps
        self.isBinned = isBinned
    }
}

/// Which of the camera's formats to open at a size, by how they read the sensor.
///
/// A binned format joins neighbouring photosites of the sensor into one pixel. It is read
/// out faster, so a moving picture is less slanted, and it shows less fine detail than an
/// unbinned format of the same size. The ISO range, the exposure range and the largest
/// photo can differ as well.
public enum BinningPreference: String, Sendable, Hashable, CaseIterable {
    /// The camera's first format with the size and the frame rate, whether it is binned or not.
    ///
    /// On the iPad (A16) that is an unbinned format up to 60 frames per second and a binned
    /// one at 120 and 240.
    case automatic
    /// Only binned formats.
    case binned
    /// Only formats that are not binned.
    case unbinned
}

/// Returned by CameraEngine.open(configuration:) per domain-revised/10-api-contract.md §SessionCapabilities.
public struct SessionCapabilities: Sendable, Hashable {
    public let supportedSizes: [Size]
    /// Frame-rate ranges supported per resolution, live from the device's 420f formats.
    ///
    /// Includes slow-mo where offered. A caller reads this to pick a valid
    /// `(captureResolution, targetFps, binning)` before `open()`. It lists every format,
    /// whatever `OpenConfiguration.binning` was. See `FrameRateRange`.
    public let supportedFrameRates: [FrameRateRange]
    /// The frame rate the session is locked to (the resolved `OpenConfiguration.targetFps`).
    public let activeFrameRate: Int
    // flutter-single-preview: `previewTextureId` (and earlier `naturalTextureId`,
    // in remove-natural-lane) were removed — dead Stage-05 stubs, always 0, with
    // no value-reader. Preview textures are allocated on demand via
    // `createPreviewTexture(stream:)`, so `SessionCapabilities` carries no preview
    // texture id on either the Swift or Pigeon contract.
    public let activeCaptureResolution: Size
    public let activeCropRegion: Rect
    /// Pixel format string of the *lane buffer* returned by
    /// `currentPixelBuffer(stream:)` — what the Phase-3 zero-copy texture
    /// bridge sees.
    ///
    /// Always `"BGRA8"` (`kCVPixelFormatType_32BGRA`, `.bgra8Unorm`) — Apple's
    /// `CVMetalTextureCache`-canonical 32-bit RGBA-family format on iOS, and the
    /// single delivery format for every lane and every surface type. The
    /// **texture accessors** — `currentProcessedTexture()`,
    /// `currentTrackerTexture()` — return the same BGRA8 IOSurface as the
    /// matching `currentPixelBuffer(stream:)`. RGBA16F survives only as an
    /// internal Metal-compute intermediate (the camera is 8-bit-locked, so
    /// float precision buys nothing at the boundary).
    ///
    /// Note this is **not** the camera *source* format (YUV `420f`, converted
    /// by MetalPipeline Pass-1).
    public let streamPixelFormat: String
    public let isoRange: ClosedRange<Float>
    public let exposureDurationRangeNs: ClosedRange<Int64>
    /// Lens-position range — always `0.0...1.0` on iOS.
    ///
    /// `AVCaptureDevice.lensPosition` is normalized, not real diopters. Kept
    /// for shape parity with the Pigeon contract's `focusMin`/`focusMax`.
    /// Phase-2 design §2c.
    public let focusRange: ClosedRange<Double>
    /// `AVCaptureDevice.minAvailableVideoZoomFactor` ... `maxAvailableVideoZoomFactor`.
    ///
    /// Returned for the active format. Phase-2 design §2c.
    public let zoomRange: ClosedRange<Double>
    /// `AVCaptureDevice.minExposureTargetBias` ... `maxExposureTargetBias`.
    ///
    /// Reported in EV stops (signed). Phase-2 design §2c.
    public let evCompensationRange: ClosedRange<Float>
    /// Effective (clamped and even-rounded) tracker lane resolution.
    ///
    /// Derived from `OpenConfiguration.trackerHeight` (height-driven, aspect-preserved against
    /// the primary output size, clamped `2…primaryHeight`, rounded to even). When
    /// `trackerHeight == primaryHeight`, this equals `activeCaptureResolution` and the tracker
    /// is produced by a 1:1 copy with no resampling.
    public let trackerResolution: Size
    /// Whether the camera runs a binned format.
    ///
    /// With `BinningPreference.automatic` this is how to learn which kind was chosen.
    public let isActiveFormatBinned: Bool
    /// Whether one tone curve applies to the whole picture.
    ///
    /// The engine switches this on with every format. `false` means the camera did not take it,
    /// and `CameraEngine.errorStream()` carries a warning.
    public let isGlobalToneMappingEnabled: Bool

    public init(
        supportedSizes: [Size],
        supportedFrameRates: [FrameRateRange] = [],
        activeFrameRate: Int = 30,  // Constants.frameRateTargetFPS (internal); test-constructor default
        activeCaptureResolution: Size,
        activeCropRegion: Rect,
        streamPixelFormat: String,
        isoRange: ClosedRange<Float>,
        exposureDurationRangeNs: ClosedRange<Int64>,
        focusRange: ClosedRange<Double>,
        zoomRange: ClosedRange<Double>,
        evCompensationRange: ClosedRange<Float>,
        trackerResolution: Size,
        isActiveFormatBinned: Bool = false,
        isGlobalToneMappingEnabled: Bool = false
    ) {
        self.supportedSizes = supportedSizes
        self.supportedFrameRates = supportedFrameRates
        self.activeFrameRate = activeFrameRate
        self.activeCaptureResolution = activeCaptureResolution
        self.activeCropRegion = activeCropRegion
        self.streamPixelFormat = streamPixelFormat
        self.isoRange = isoRange
        self.exposureDurationRangeNs = exposureDurationRangeNs
        self.focusRange = focusRange
        self.zoomRange = zoomRange
        self.evCompensationRange = evCompensationRange
        self.trackerResolution = trackerResolution
        self.isActiveFormatBinned = isActiveFormatBinned
        self.isGlobalToneMappingEnabled = isGlobalToneMappingEnabled
    }
}

/// Startup arguments for CameraEngine.open(configuration:).
public struct OpenConfiguration: Sendable, Hashable {
    public var cameraId: String?
    public var captureResolution: Size?
    public var cropRegion: Rect?

    /// Whether the output is cropped at open.
    ///
    /// Separates crop *policy* from *geometry* (camera-crop-config). When
    /// `cropRegion` is set, that rect is the configured crop and is applied
    /// regardless of this flag. When `cropRegion` is `nil` and this is `true`, a
    /// centered `Constants.cropDefault*` (1440×1440) crop, clamped to the active
    /// capture resolution, is applied so the first delivered frame is already
    /// cropped (no full-frame-then-crop transition). Defaults to `false`
    /// (full-frame output).
    public var cropEnabled: Bool

    /// Target capture frame rate, locked in every mode (preview / still / recording).
    ///
    /// `nil` resolves to `Constants.frameRateTargetFPS` (30). Any integer is accepted
    /// but is validated at `open()` against the selected resolution's live
    /// `videoSupportedFrameRateRanges` — an unsupported `(captureResolution, targetFps)`
    /// pair throws `EngineError.settingsConflict` naming the frame rates valid for that
    /// resolution (the valid set is discoverable via `SessionCapabilities`, including
    /// slow-mo rates where a binned format supports them). Frame rate and resolution are
    /// independent: choosing a lower `targetFps` does not enlarge the default resolution.
    /// Because a frame's exposure cannot exceed its frame duration, `targetFps` also caps
    /// the max usable manual exposure at `1/targetFps`; open at a lower `targetFps` for
    /// longer exposures. Open-time only — change it by close + reopen.
    public var targetFps: Int?
    /// Hardware settings to apply during session setup, before the first frame
    /// is delivered.
    ///
    /// Folds the Pigeon contract's `open(cameraId, settings)` shape into
    /// CameraKit's structural `OpenConfiguration` so the requested settings are
    /// live from frame one (no defaults-then-snap flicker). Phase-2 design
    /// §2a. Applied via the same `updateSettings` merge+coupling+commit path
    /// after `setupSession` returns and before the first `startRunning`.
    public var initialSettings: CameraSettings?

    /// Target height (px) of the downsampled `tracker` lane.
    ///
    /// The tracker width is derived to preserve the output (processed) lane's
    /// aspect ratio — the two lanes must share an aspect so a motion vector
    /// measured on the tracker scales linearly to the processed frame. `nil` uses
    /// the package default (`Constants.trackerHeightPx`). Clamped to
    /// `2 ... outputHeight` (the lane is a downsample, never an upscale) and
    /// rounded down to an even value.
    public var trackerHeight: Int?

    /// Capture-buffer rotation in degrees, applied to the video/photo connections
    /// via `videoRotationAngle` (ADR-17).
    ///
    /// This rotates the *delivered pixel buffers* themselves, so every lane
    /// (preview, processed, tracker) and stills inherit it consistently. Valid
    /// values are `0` / `90` / `180` / `270`; an unsupported angle throws at
    /// `open()`. Defaults to `Constants.captureOrientationAngleDeg` (`0`, the
    /// package's landscape-right convention) — leave it unset and existing
    /// consumers are unaffected. A host that locks its UI to landscape-left, for
    /// example, passes `180` so the delivered frame reads upright.
    public var captureOrientationAngleDeg: CGFloat

    /// ISP still-photo quality/latency trade-off for `captureNaturalPicture` /
    /// `captureNaturalPictureBuffer` (the `AVCapturePhotoOutput` one-shot).
    ///
    /// Defaults to `.speed`, the only level that keeps a manual exposure time and ISO at
    /// every capture size. `captureImage` reads the latest processed frame and is
    /// unaffected. See `PhotoQualityPrioritization`.
    public var photoQualityPrioritization: PhotoQualityPrioritization

    /// Whether to open a binned format, an unbinned one, or the camera's first that fits.
    ///
    /// Stays in force until the camera is closed: `setResolution(size:)` and the reopen after
    /// a fault choose by it too. `SessionCapabilities.supportedFrameRates` says which sizes and
    /// frame rates each kind has. A combination that the camera does not have throws
    /// `EngineError.settingsConflict`. Without a `captureResolution`, the largest 4:3 size of
    /// the chosen kind is opened. Open-time only — change it by close + reopen.
    public var binning: BinningPreference

    public init(
        cameraId: String? = nil,
        captureResolution: Size? = nil,
        targetFps: Int? = nil,
        cropRegion: Rect? = nil,
        cropEnabled: Bool = false,
        initialSettings: CameraSettings? = nil,
        trackerHeight: Int? = nil,
        captureOrientationAngleDeg: CGFloat = 0,  // 0 = landscape-right
        photoQualityPrioritization: PhotoQualityPrioritization = .speed,
        binning: BinningPreference = .automatic
    ) {
        self.cameraId = cameraId
        self.captureResolution = captureResolution
        self.targetFps = targetFps
        self.cropRegion = cropRegion
        self.cropEnabled = cropEnabled
        self.initialSettings = initialSettings
        self.trackerHeight = trackerHeight
        self.captureOrientationAngleDeg = captureOrientationAngleDeg
        self.photoQualityPrioritization = photoQualityPrioritization
        self.binning = binning
    }
}

// MARK: - Photo capture quality

/// ISP still-photo quality/latency trade-off.
///
/// Maps 1:1 to `AVCapturePhotoOutput.QualityPrioritization`. `.speed` (default) keeps a
/// manual exposure time and ISO. `.balanced` and `.quality` allow the system more
/// still processing, and with it another exposure. Applies to the natural still capture
/// (`captureNaturalPicture` / `captureNaturalPictureBuffer`); `captureImage` reads
/// the latest processed frame and is unaffected.
///
/// Measured on an iPad (A16) in a dim room: at 4032x3024, `.balanced` and `.quality`
/// replaced a manual exposure time and ISO in every photo, for example 0.25 ms at ISO
/// 752 by 10 ms at ISO 20, and a photo took 0.7 s instead of 0.08 s. At 3840x2160 and
/// 1920x1080 the three levels gave the same exposure.
public enum PhotoQualityPrioritization: String, Sendable, Hashable {
    case speed
    case balanced
    case quality
}

// MARK: - Settings types (compressed here per Stage 01 type-compression decision)

public enum CameraMode: String, Sendable, Hashable, Codable {
    case auto
    case manual
}

public enum WhiteBalanceMode: String, Sendable, Hashable, Codable {
    case auto
    case locked
    case manual
}

/// Apple's named WB temperature/tint presets.
///
/// Each case maps 1:1 to `AVCaptureDevice.WhiteBalanceTemperatureAndTintValues`
/// static properties (iOS 26.0+). Underlying Kelvin/tint values are
/// sensor-calibrated and not published by Apple.
public enum WhiteBalancePreset: String, Sendable, Hashable {
    case daylight
    case cloudy
    case shadow
    case tungsten
    case fluorescent
}

/// Partial-update settings object.
///
/// Per domain-revised/10-api-contract.md §CameraSettings.
/// Every field is optional; null = "do not change." Full merge logic arrives Stage 03.
public struct CameraSettings: Sendable, Hashable, Codable {
    public var isoMode: CameraMode?
    public var iso: Int?
    public var exposureMode: CameraMode?
    public var exposureTimeNs: Int64?
    public var focusMode: CameraMode?
    public var focusDistance: Double?
    public var wbMode: WhiteBalanceMode?
    public var wbGainR: Double?
    public var wbGainG: Double?
    public var wbGainB: Double?
    public var zoomRatio: Double?
    public var evCompensation: Int?

    public init(
        isoMode: CameraMode? = nil,
        iso: Int? = nil,
        exposureMode: CameraMode? = nil,
        exposureTimeNs: Int64? = nil,
        focusMode: CameraMode? = nil,
        focusDistance: Double? = nil,
        wbMode: WhiteBalanceMode? = nil,
        wbGainR: Double? = nil,
        wbGainG: Double? = nil,
        wbGainB: Double? = nil,
        zoomRatio: Double? = nil,
        evCompensation: Int? = nil
    ) {
        self.isoMode = isoMode
        self.iso = iso
        self.exposureMode = exposureMode
        self.exposureTimeNs = exposureTimeNs
        self.focusMode = focusMode
        self.focusDistance = focusDistance
        self.wbMode = wbMode
        self.wbGainR = wbGainR
        self.wbGainG = wbGainG
        self.wbGainB = wbGainB
        self.zoomRatio = zoomRatio
        self.evCompensation = evCompensation
    }
}

/// GPU color-processing shader parameters.
///
/// All fields required. Full implementation Stage 04; linear-light normalization
/// fields added in linear-normalization-stage.
public struct ProcessingParameters: Sendable, Hashable, Codable {
    public var brightness: Double
    /// Contrast adjustment in `[-1, 1]`, `0.0` = identity.
    ///
    /// Linear scale around the 0.5 luma midpoint via a `1 + contrast` multiplier:
    /// `-1.0` = fully flat grey, `+1.0` = 2× contrast. Shares the `[-1, 1]` /
    /// `0.0`-identity convention with `brightness` and `saturation`. See
    /// `Shaders/ColorShaders.metal`.
    public var contrast: Double
    public var saturation: Double
    public var gamma: Double

    // MARK: - linear-normalization-stage (applied in linear light, pre-grade)

    /// Per-channel black, as light (sRGB-decoded), that is subtracted from each pixel (identity `0`).
    ///
    /// Folded into the normalization affine `b` term when `blackPointEnabled`.
    /// `CameraEngine.calibrateBlackPatch(at:)` measures it. It is the sum of the black level,
    /// `blackLevel`, and the black balance, `blackBalance`.
    public var blackPointR: Double
    public var blackPointG: Double
    public var blackPointB: Double
    public var blackPointEnabled: Bool

    /// The black level: the part of the black that all channels share, the smallest of the three.
    ///
    /// `CameraEngine.clearBlackLevel()` removes it and keeps `blackBalance`.
    public var blackLevel: Double { min(blackPointR, blackPointG, blackPointB) }

    /// The black balance: what each channel's black has above `blackLevel`.
    ///
    /// `CameraEngine.clearBlackBalance()` removes it and keeps `blackLevel`.
    public var blackBalance: RgbSample {
        RgbSample(r: blackPointR - blackLevel, g: blackPointG - blackLevel, b: blackPointB - blackLevel)
    }

    /// Per-channel white-balance chroma residual gain (identity `1`).
    ///
    /// Brightness-preserving cast neutralization applied on top of the locked
    /// hardware gains; gated to manual WB mode (identity in auto — enforced by
    /// `CameraEngine`, so the stored value is always "effective"). Folded into
    /// the affine `a` term when `wbChromaEnabled`.
    public var wbChromaR: Double
    public var wbChromaG: Double
    public var wbChromaB: Double
    public var wbChromaEnabled: Bool

    /// White level: one factor on the light of every channel (identity `1`).
    ///
    /// `CameraEngine.calibrateWhitePatch(at:)` sets it to lift the patch to 200 of 255.
    /// It applies with or without `wbChroma`, also in automatic white balance.
    public var whitePointLevel: Double
    public var whitePointEnabled: Bool

    // MARK: - What is set

    // A calibration can measure the identity value (white factors of 1, a black of 0), so the
    // engine marks what it measured, and a clear removes the mark.
    var whiteBalanceMarked = false
    var whiteLevelMarked = false
    var blackLevelMarked = false
    var blackBalanceMarked = false

    /// Whether colour-cast factors are set, which a calibration can measure as 1.
    public var isWhiteBalanceSet: Bool { whiteBalanceMarked || hasColourCastFactors }

    /// Whether a white level is set, which a calibration can measure as 1.
    public var isWhiteLevelSet: Bool { whiteLevelMarked || whitePointLevel != 1 }

    /// Whether a black level is set, which a calibration can measure as 0.
    public var isBlackLevelSet: Bool { blackLevelMarked || blackLevel != 0 }

    /// Whether a black balance is set, which a calibration can measure as 0 in every channel.
    public var isBlackBalanceSet: Bool {
        blackBalanceMarked || blackBalance != RgbSample(r: 0, g: 0, b: 0)
    }

    public init(
        brightness: Double = 0.0,
        contrast: Double = 0.0,
        saturation: Double = 0.0,
        gamma: Double = 1.0,
        blackPointR: Double = 0.0,
        blackPointG: Double = 0.0,
        blackPointB: Double = 0.0,
        blackPointEnabled: Bool = false,
        wbChromaR: Double = 1.0,
        wbChromaG: Double = 1.0,
        wbChromaB: Double = 1.0,
        wbChromaEnabled: Bool = false,
        whitePointLevel: Double = 1.0,
        whitePointEnabled: Bool = false
    ) {
        self.brightness = brightness
        self.contrast = contrast
        self.saturation = saturation
        self.gamma = gamma
        self.blackPointR = blackPointR
        self.blackPointG = blackPointG
        self.blackPointB = blackPointB
        self.blackPointEnabled = blackPointEnabled
        self.wbChromaR = wbChromaR
        self.wbChromaG = wbChromaG
        self.wbChromaB = wbChromaB
        self.wbChromaEnabled = wbChromaEnabled
        self.whitePointLevel = whitePointLevel
        self.whitePointEnabled = whitePointEnabled
    }

    public static let identity = ProcessingParameters()

    /// Whether the colour-cast factors differ from identity.
    private var hasColourCastFactors: Bool {
        wbChromaR != 1 || wbChromaG != 1 || wbChromaB != 1
    }

    // MARK: - Back-compatible decoding (linear-normalization-stage)

    private enum CodingKeys: String, CodingKey {
        case brightness, contrast, saturation, gamma
        case blackPointR, blackPointG, blackPointB, blackPointEnabled
        case wbChromaR, wbChromaG, wbChromaB, wbChromaEnabled
        case whitePointLevel, whitePointEnabled
        case whiteBalanceMarked, whiteLevelMarked, blackLevelMarked, blackBalanceMarked
    }

    /// Migration-safe decode: old `…v2` blobs predate the normalization fields,
    /// and Swift's synthesized `Decodable` throws on missing keys.
    ///
    /// Decoding every field via `decodeIfPresent` with the identity default keeps
    /// persisted brightness/contrast/saturation/gamma *values* (so settings don't
    /// reset) while normalization fields default to identity/disabled. This does
    /// NOT preserve the old operation order: the order is linear normalization
    /// (WB / white point / black point) then the gamma-space grade. Legacy
    /// `blackR/G/B` keys in old blobs are ignored (the legacy black-balance was
    /// removed — a breaking change); the linear black point is recalibrated fresh.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = ProcessingParameters.identity
        brightness = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? d.brightness
        contrast = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? d.contrast
        saturation = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? d.saturation
        gamma = try c.decodeIfPresent(Double.self, forKey: .gamma) ?? d.gamma
        blackPointR = try c.decodeIfPresent(Double.self, forKey: .blackPointR) ?? d.blackPointR
        blackPointG = try c.decodeIfPresent(Double.self, forKey: .blackPointG) ?? d.blackPointG
        blackPointB = try c.decodeIfPresent(Double.self, forKey: .blackPointB) ?? d.blackPointB
        blackPointEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .blackPointEnabled) ?? d.blackPointEnabled
        wbChromaR = try c.decodeIfPresent(Double.self, forKey: .wbChromaR) ?? d.wbChromaR
        wbChromaG = try c.decodeIfPresent(Double.self, forKey: .wbChromaG) ?? d.wbChromaG
        wbChromaB = try c.decodeIfPresent(Double.self, forKey: .wbChromaB) ?? d.wbChromaB
        wbChromaEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .wbChromaEnabled) ?? d.wbChromaEnabled
        whitePointLevel =
            try c.decodeIfPresent(Double.self, forKey: .whitePointLevel) ?? d.whitePointLevel
        whitePointEnabled =
            try c.decodeIfPresent(Bool.self, forKey: .whitePointEnabled) ?? d.whitePointEnabled
        whiteBalanceMarked = try c.decodeIfPresent(Bool.self, forKey: .whiteBalanceMarked) ?? false
        whiteLevelMarked = try c.decodeIfPresent(Bool.self, forKey: .whiteLevelMarked) ?? false
        blackLevelMarked = try c.decodeIfPresent(Bool.self, forKey: .blackLevelMarked) ?? false
        blackBalanceMarked = try c.decodeIfPresent(Bool.self, forKey: .blackBalanceMarked) ?? false
    }
}
