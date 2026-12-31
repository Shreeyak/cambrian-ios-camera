import CoreGraphics
import Foundation

/// Returned by `CameraEngine.calibrateWhite()` and `CameraEngine.balanceWhite(at:upTo:)`.
///
/// Each colour is the median of the patch in at least six frames. The first four fields
/// mirror the Pigeon contract's `CamCalibrationResult` (Phase-2 design §2d.8).
public struct CalibrationResult: Sendable, Hashable {
    /// Colour of the sampled patch *before* the calibration was applied, at `beforeGains`.
    ///
    /// Measured on the uncorrected image, so an earlier calibration does not show in it.
    public let before: RgbSample
    /// Colour of the sampled patch at `afterGains`, the gains that are locked now.
    ///
    /// Also measured on the uncorrected image: the colour-cast correction and the
    /// white point are computed from this value and are not included in it. The same as
    /// `before` when the gains stayed as they were.
    public let after: RgbSample
    /// Whether the hardware gains alone brought the sampled patch within 4% of neutral.
    ///
    /// Always `false` for a patch that is too dark or too bright to tell, and after a refusal.
    public let converged: Bool
    /// How many other gains the calibration tried, from 0 to 2.
    public let iterations: Int
    /// Where and when the patch was read.
    ///
    /// `calibrateWhite` and `balanceWhite` always set it.
    public let sample: CalibrationSample?
    /// The hardware gains that were in force, or those that automatic white balance had reached.
    ///
    /// `calibrateWhite` and `balanceWhite` always set it.
    public let beforeGains: WhiteBalanceGains?
    /// The hardware gains that the calibration locked, or `beforeGains` after a refusal.
    ///
    /// `calibrateWhite` and `balanceWhite` always set it.
    public let afterGains: WhiteBalanceGains?
    /// Why `balanceWhite` left the white balance as it was, or `nil` when the calibration is in force.
    ///
    /// Always `nil` from `calibrateWhite`, which accepts every patch.
    public let refusal: WhiteBalanceRefusal?

    public init(
        before: RgbSample, after: RgbSample, converged: Bool, iterations: Int,
        sample: CalibrationSample? = nil, beforeGains: WhiteBalanceGains? = nil,
        afterGains: WhiteBalanceGains? = nil, refusal: WhiteBalanceRefusal? = nil
    ) {
        self.before = before
        self.after = after
        self.converged = converged
        self.iterations = iterations
        self.sample = sample
        self.beforeGains = beforeGains
        self.afterGains = afterGains
        self.refusal = refusal
    }
}

/// How far `CameraEngine.balanceWhite(at:upTo:)` goes; each step includes the ones before it.
public enum WhiteBalanceStep: String, Sendable, Hashable, CaseIterable {
    /// Locks the hardware gains and leaves CameraKit's own corrections as they are.
    ///
    /// For an app that makes its own correction from `CalibrationResult.after` and sets it with
    /// `CameraEngine.setProcessingParams(_:)`. An earlier colour-cast correction stays on and
    /// does not fit the new gains.
    case hardwareGains
    /// Also removes the colour cast that the gains leave. A grey patch keeps its brightness.
    case colourCast
    /// Also lifts the patch to white (brightfield).
    case whitePoint
}

/// The white balance in force at one moment: the hardware's and CameraKit's own correction.
///
/// `CameraEngine.whiteBalanceSnapshot()` reads it and `CameraEngine.restoreWhiteBalance(_:)`
/// brings it back, for an app that lets the operator cancel a calibration.
public struct WhiteBalanceSnapshot: Sendable, Hashable {
    /// The locked hardware gains, or `nil` while the camera adjusts them by itself.
    public let gains: WhiteBalanceGains?
    /// Factors of the colour-cast correction, applied while `isChromaEnabled`.
    public let chroma: RgbSample
    public let isChromaEnabled: Bool
    /// The brightness that becomes white, applied while `isWhitePointEnabled`.
    public let whitePointLevel: Double
    public let isWhitePointEnabled: Bool
    /// Whether the factors and the level come from a calibration, so that they can be enabled.
    let isCalibrated: Bool

    init(gains: WhiteBalanceGains?, processing: ProcessingParameters, isCalibrated: Bool) {
        self.gains = gains
        self.isCalibrated = isCalibrated
        chroma = RgbSample(r: processing.wbChromaR, g: processing.wbChromaG, b: processing.wbChromaB)
        isChromaEnabled = processing.wbChromaEnabled
        whitePointLevel = processing.whitePointLevel
        isWhitePointEnabled = processing.whitePointEnabled
    }

    /// `processing` with its white balance fields replaced by these.
    func applied(to processing: ProcessingParameters) -> ProcessingParameters {
        var next = processing
        next.wbChromaR = chroma.r
        next.wbChromaG = chroma.g
        next.wbChromaB = chroma.b
        next.wbChromaEnabled = isChromaEnabled
        next.whitePointLevel = whitePointLevel
        next.whitePointEnabled = isWhitePointEnabled
        return next
    }
}

/// The square of the image that a white calibration read, and the frames it read it from.
public struct CalibrationSample: Sendable, Hashable {
    /// The square, in pixels of the delivered frame, from its top-left corner.
    public let region: Rect
    /// Size of the delivered frame, in pixels.
    public let imageSize: Size
    /// `Frame.timestampNs` of the last frame behind `CalibrationResult.before`.
    public let beforeTimestampNs: Int64
    /// `Frame.timestampNs` of the last frame behind `CalibrationResult.after`.
    public let afterTimestampNs: Int64

    public init(region: Rect, imageSize: Size, beforeTimestampNs: Int64, afterTimestampNs: Int64) {
        self.region = region
        self.imageSize = imageSize
        self.beforeTimestampNs = beforeTimestampNs
        self.afterTimestampNs = afterTimestampNs
    }

    /// `region` as fractions of the image's width and height.
    public var normalizedRegion: CGRect {
        let width = Double(imageSize.width)
        let height = Double(imageSize.height)
        return CGRect(
            x: Double(region.x) / width, y: Double(region.y) / height,
            width: Double(region.width) / width, height: Double(region.height) / height)
    }

    /// The square that a white calibration at `point` reads.
    ///
    /// `calibrateWhite(whitePoint:at:)` and `balanceWhite(at:upTo:)` use this function too, so
    /// an app can draw the square before the operator confirms it.
    ///
    /// - Parameters:
    ///   - point: Centre of the square as fractions of the delivered frame, (0, 0) at its
    ///     top-left corner and (1, 1) at its bottom-right one. Near an edge the square moves
    ///     inwards until it fits. `nil`, or a coordinate that is not finite, is the centre.
    ///   - imageSize: Size of the delivered frame, in pixels.
    public static func region(around point: CGPoint?, in imageSize: Size) -> Rect {
        let side = min(
            MetalPipeline.scaledCenterPatchSize(captureSize: imageSize), Constants.centerPatchSizePx,
            imageSize.width, imageSize.height)
        func origin(_ fraction: CGFloat?, _ length: Int) -> Int {
            let fraction = fraction.flatMap { $0.isFinite ? min(max(Double($0), 0), 1) : nil } ?? 0.5
            let start = (fraction * Double(length) - Double(side) / 2).rounded(.down)
            return min(max(Int(start), 0), length - side)
        }
        return Rect(
            x: origin(point?.x, imageSize.width), y: origin(point?.y, imageSize.height),
            width: side, height: side)
    }
}
