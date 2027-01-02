import CoreGraphics
import Foundation

/// What `CameraEngine.calibrateWhitePatch(at:)` did.
public enum WhiteCalibrationResult: Sendable, Hashable {
    /// The white balance and the white level are in force.
    case calibrated(WhiteCalibration)
    /// Nothing changed: the white balance and the white level are as they were before the call.
    case refused(WhiteCalibrationRefusal)
}

/// The values that one patch gave.
public struct WhiteCalibration: Sendable, Hashable {
    /// The hardware gains that are locked.
    public let gains: WhiteBalanceGains
    /// The factors on the light that remove the colour the gains leave; green is 1.
    ///
    /// They are `ProcessingParameters.wbChromaR`, `wbChromaG` and `wbChromaB`.
    public let chroma: RgbSample
    /// The factor on the light that lifts `peak` to 200 of 255, from 1 to 2.
    ///
    /// It is `ProcessingParameters.whitePointLevel`.
    public let level: Double
    /// The colour of the patch at `gains`, as the camera delivers it, gamma-encoded from 0 to 1.
    public let spot: RgbSample
    /// The most frequent brightness of the patch after `chroma`, from 0 to 1.
    public let peak: Double
    /// How often the hardware gains changed, from 0 to 2.
    public let gainChanges: Int
    /// Where and when the patch was read.
    public let sample: CalibrationSample

    public init(
        gains: WhiteBalanceGains, chroma: RgbSample, level: Double, spot: RgbSample, peak: Double,
        gainChanges: Int, sample: CalibrationSample
    ) {
        self.gains = gains
        self.chroma = chroma
        self.level = level
        self.spot = spot
        self.peak = peak
        self.gainChanges = gainChanges
        self.sample = sample
    }
}

/// Why `CameraEngine.calibrateWhitePatch(at:)` changed nothing, in words for the operator.
public struct WhiteCalibrationRefusal: Error, Sendable, Hashable, LocalizedError {
    public enum Code: String, Sendable, Hashable, CaseIterable {
        /// More than 30% of the patch is too close to full, so its colour is lost.
        case tooBright
        /// The patch is too dark to tell its colour, or its brightness is below half of white.
        case tooDark
        /// The patch has no brightness that at least 40% of it shares.
        case noClearPeak
        /// The patch has a colour that a lamp does not give to a grey surface.
        case coloured
        /// The camera delivered no new frame to measure.
        case noNewPicture
    }

    public let code: Code

    public init(code: Code) {
        self.code = code
    }

    /// What is wrong, as a full sentence.
    public var message: String {
        switch code {
        case .tooBright: "The patch is too bright."
        case .tooDark: "The patch is too dark."
        case .noClearPeak: "The patch has no single clear brightness."
        case .coloured: "The patch is coloured, not white."
        case .noNewPicture: "The camera delivered no new picture."
        }
    }

    /// What the operator can do, as a full sentence.
    public var advice: String {
        switch code {
        case .tooBright: "Lower the exposure or the lamp, or choose a spot without glare."
        case .tooDark: "Raise the exposure or the lamp, or choose a brighter spot."
        case .noClearPeak: "Choose a spot of blank glass."
        case .coloured: "Choose a spot of blank glass, without stain or print."
        case .noNewPicture: "Try again."
        }
    }

    public var errorDescription: String? { "\(message) \(advice)" }
}

/// The white balance in force at one moment: the hardware's and CameraKit's own correction.
///
/// `CameraEngine.whiteBalanceSnapshot()` reads it and `CameraEngine.restoreWhiteBalance(_:)`
/// brings it back, for an app that lets the operator undo a calibration.
public struct WhiteBalanceSnapshot: Sendable, Hashable {
    /// The locked hardware gains, or `nil` while the camera adjusts them by itself.
    public let gains: WhiteBalanceGains?
    /// Factors of the colour-cast correction, applied while `isChromaEnabled`.
    public let chroma: RgbSample
    public let isChromaEnabled: Bool
    /// The factor on the light of the white level, applied while `isWhitePointEnabled`.
    public let whitePointLevel: Double
    public let isWhitePointEnabled: Bool
    /// Whether a white level is set, which a calibration can measure as 1.
    public let isWhiteLevelSet: Bool
    /// Whether the factors come from a calibration, so that they can be enabled.
    let isCalibrated: Bool
    /// The automatic gains held before the first calibration, from which the next one starts.
    let automaticGains: WhiteBalanceGains?
    /// What the calibration measured, from which its factors follow for another black.
    let whitePatch: WhitePatch?

    init(
        gains: WhiteBalanceGains?, processing: ProcessingParameters, isCalibrated: Bool,
        automaticGains: WhiteBalanceGains?, whitePatch: WhitePatch? = nil
    ) {
        self.whitePatch = whitePatch
        self.gains = gains
        self.isCalibrated = isCalibrated
        self.automaticGains = automaticGains
        chroma = RgbSample(r: processing.wbChromaR, g: processing.wbChromaG, b: processing.wbChromaB)
        isChromaEnabled = processing.wbChromaEnabled
        whitePointLevel = processing.whitePointLevel
        isWhitePointEnabled = processing.whitePointEnabled
        isWhiteLevelSet = processing.isWhiteLevelSet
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
        next.whiteBalanceMarked = isCalibrated
        next.whiteLevelMarked = isWhiteLevelSet
        return next
    }
}

/// The patch of the image that a white calibration reads, and the frames it read it from.
public struct CalibrationSample: Sendable, Hashable {
    /// Width and height of the patch as fractions of the image's width and height.
    public static let patchFraction = 0.2

    /// The patch, in pixels of the delivered frame, from its top-left corner.
    public let region: Rect
    /// Size of the delivered frame, in pixels.
    public let imageSize: Size
    /// `Frame.timestampNs` of the first frame that was measured.
    public let firstTimestampNs: Int64
    /// `Frame.timestampNs` of the last frame that was measured.
    public let lastTimestampNs: Int64

    public init(region: Rect, imageSize: Size, firstTimestampNs: Int64, lastTimestampNs: Int64) {
        self.region = region
        self.imageSize = imageSize
        self.firstTimestampNs = firstTimestampNs
        self.lastTimestampNs = lastTimestampNs
    }

    /// `region` as fractions of the image's width and height.
    public var normalizedRegion: CGRect {
        let width = Double(imageSize.width)
        let height = Double(imageSize.height)
        return CGRect(
            x: Double(region.x) / width, y: Double(region.y) / height,
            width: Double(region.width) / width, height: Double(region.height) / height)
    }

    /// The patch that a white calibration at `point` reads.
    ///
    /// `calibrateWhitePatch(at:)` uses this function too, so an app can draw exactly the patch.
    ///
    /// - Parameters:
    ///   - point: Centre of the patch as fractions of the delivered frame, (0, 0) at its
    ///     top-left corner and (1, 1) at its bottom-right one. Near an edge the patch moves
    ///     inwards, at its full size, until it fits. A coordinate that is not finite counts as 0.
    ///   - imageSize: Size of the delivered frame, in pixels. With a crop that is the size of the crop.
    public static func region(around point: CGPoint, in imageSize: Size) -> Rect {
        func side(_ length: Int) -> Int {
            max(1, min(length, Int((patchFraction * Double(length)).rounded())))
        }
        func origin(_ fraction: CGFloat, _ length: Int, _ side: Int) -> Int {
            let fraction = fraction.isFinite ? min(max(Double(fraction), 0), 1) : 0
            let start = (fraction * Double(length) - Double(side) / 2).rounded(.down)
            return min(max(Int(start), 0), length - side)
        }
        let width = side(imageSize.width)
        let height = side(imageSize.height)
        return Rect(
            x: origin(point.x, imageSize.width, width), y: origin(point.y, imageSize.height, height),
            width: width, height: height)
    }
}
