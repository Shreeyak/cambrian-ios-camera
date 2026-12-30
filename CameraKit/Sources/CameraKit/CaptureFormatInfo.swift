/// The camera format in use, and the settings of the camera and session that change its frames.
///
/// Read back from the camera when it is configured, before it starts: at `open`, a recovery
/// reopen and a resolution change.
/// See ``CameraEngine/currentCaptureFormatSnapshot()``.
public struct CaptureFormatInfo: Sendable, Hashable, Codable {
    /// Width of the camera's buffers, before any crop.
    public let width: Int
    public let height: Int
    /// The frame-rate range in use.
    public let minFrameRate: Double
    public let maxFrameRate: Double
    /// The highest frame rate the format offers.
    public let formatMaxFrameRate: Double
    /// The format's pixel format as a four-character code, such as `420f`.
    public let pixelFormat: String
    public let isVideoBinned: Bool
    public let isVideoHDRSupported: Bool
    public let isVideoHDREnabled: Bool
    public let automaticallyAdjustsVideoHDREnabled: Bool
    public let isLowLightBoostEnabled: Bool
    /// The active colour space: `sRGB`, `P3_D65`, `HLG_BT2020`, `appleLog` or `unknown(n)`.
    public let colorSpace: String
    /// The stabilisation the video connection applies, such as `off`, or `nil` without a connection.
    public let videoStabilizationMode: String?
    public let isGlobalToneMappingEnabled: Bool
    /// The format's own exposure range, which the frame rate does not cap here.
    public let minExposureDurationNs: Int64
    public let maxExposureDurationNs: Int64
    public let minISO: Float
    public let maxISO: Float
    public let sessionPreset: String
    /// The system's description of the format, for a human reader.
    ///
    /// Its wording can change.
    public let formatDescription: String

    public init(
        width: Int, height: Int, minFrameRate: Double, maxFrameRate: Double, formatMaxFrameRate: Double,
        pixelFormat: String, isVideoBinned: Bool, isVideoHDRSupported: Bool, isVideoHDREnabled: Bool,
        automaticallyAdjustsVideoHDREnabled: Bool, isLowLightBoostEnabled: Bool, colorSpace: String,
        videoStabilizationMode: String?, isGlobalToneMappingEnabled: Bool, minExposureDurationNs: Int64,
        maxExposureDurationNs: Int64, minISO: Float, maxISO: Float, sessionPreset: String, formatDescription: String
    ) {
        self.width = width
        self.height = height
        self.minFrameRate = minFrameRate
        self.maxFrameRate = maxFrameRate
        self.formatMaxFrameRate = formatMaxFrameRate
        self.pixelFormat = pixelFormat
        self.isVideoBinned = isVideoBinned
        self.isVideoHDRSupported = isVideoHDRSupported
        self.isVideoHDREnabled = isVideoHDREnabled
        self.automaticallyAdjustsVideoHDREnabled = automaticallyAdjustsVideoHDREnabled
        self.isLowLightBoostEnabled = isLowLightBoostEnabled
        self.colorSpace = colorSpace
        self.videoStabilizationMode = videoStabilizationMode
        self.isGlobalToneMappingEnabled = isGlobalToneMappingEnabled
        self.minExposureDurationNs = minExposureDurationNs
        self.maxExposureDurationNs = maxExposureDurationNs
        self.minISO = minISO
        self.maxISO = maxISO
        self.sessionPreset = sessionPreset
        self.formatDescription = formatDescription
    }

    var logLine: String {
        "\(width)x\(height) \(pixelFormat) fps=\(minFrameRate)-\(maxFrameRate) formatMaxFps=\(formatMaxFrameRate) "
            + "binned=\(isVideoBinned) hdrSupported=\(isVideoHDRSupported) hdr=\(isVideoHDREnabled) "
            + "autoHDR=\(automaticallyAdjustsVideoHDREnabled) lowLightBoost=\(isLowLightBoostEnabled) "
            + "colorSpace=\(colorSpace) stabilization=\(videoStabilizationMode ?? "none") "
            + "globalToneMapping=\(isGlobalToneMappingEnabled) "
            + "exposureNs=\(minExposureDurationNs)-\(maxExposureDurationNs) iso=\(minISO)-\(maxISO) "
            + "preset=\(sessionPreset) format=\(formatDescription)"
    }
}
