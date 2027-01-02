import Foundation

/// What `CameraEngine.calibrateBlackPatch(at:)` did.
public enum BlackCalibrationResult: Sendable, Hashable {
    /// The black point is in force.
    case calibrated(BlackCalibration)
    /// Nothing changed.
    case refused(BlackCalibrationRefusal)
}

/// The values that one dark patch gave.
public struct BlackCalibration: Sendable, Hashable {
    /// The black of each colour, as the camera delivers it, gamma-encoded from 0 to 1.
    ///
    /// Times 255 it is the camera value. `ProcessingParameters.blackPointR`, `blackPointG` and
    /// `blackPointB` hold the same black as light (sRGB-decoded), which the shader subtracts.
    public let black: RgbSample
    /// The brightness of the dark peak that the black was read around, from 0 to 1.
    public let peak: Double
    /// The colour-cast factors after this black, `ProcessingParameters.wbChromaR`, `wbChromaG`
    /// and `wbChromaB`.
    public let whiteChroma: RgbSample
    /// The white level after this black, `ProcessingParameters.whitePointLevel`.
    public let whiteLevel: Double
    /// Where and when the patch was read.
    public let sample: CalibrationSample

    /// The black level, the smallest of the three values of `black`.
    public var blackLevel: Double { min(black.r, black.g, black.b) }

    /// The black balance, what each value of `black` has above `blackLevel`.
    public var blackBalance: RgbSample {
        RgbSample(r: black.r - blackLevel, g: black.g - blackLevel, b: black.b - blackLevel)
    }

    public init(
        black: RgbSample, peak: Double, whiteChroma: RgbSample, whiteLevel: Double, sample: CalibrationSample
    ) {
        self.black = black
        self.peak = peak
        self.whiteChroma = whiteChroma
        self.whiteLevel = whiteLevel
        self.sample = sample
    }
}

/// Why `CameraEngine.calibrateBlackPatch(at:)` changed nothing, in words for the operator.
public struct BlackCalibrationRefusal: Error, Sendable, Hashable, LocalizedError {
    public enum Code: String, Sendable, Hashable, CaseIterable {
        /// The patch has no dark brightness that enough of it shares, or a colour's black is above 64 of 255.
        case tooBright
        /// The blacks of the colours are more than 30 of 255 apart.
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
        case .tooBright: "The patch is too bright to be black."
        case .coloured: "The patch is coloured, not black."
        case .noNewPicture: "The camera delivered no new picture."
        }
    }

    /// What the operator can do, as a full sentence.
    public var advice: String {
        switch code {
        case .tooBright: "Cover the light, or choose a dark spot."
        case .coloured: "Choose a dark spot of no particular colour."
        case .noNewPicture: "Try again."
        }
    }

    public var errorDescription: String? { "\(message) \(advice)" }
}
