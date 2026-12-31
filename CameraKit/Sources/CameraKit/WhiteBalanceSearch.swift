import Foundation

/// Why `CameraEngine.balanceWhite(at:upTo:)` left the white balance as it was.
public enum WhiteBalanceRefusal: String, Sendable, Hashable, CaseIterable {
    /// In at least one frame more than 5% of the patch's pixels were full, so their colour is lost.
    case tooBright
    /// No channel of the patch reaches 50 of 255, so its colour is mostly noise.
    case tooDark
    /// The patch has a colour that a lamp does not give to a grey surface, or the camera's gains leave one channel
    /// with less than half the light of another.
    case coloured
}

/// The colour of one patch in frames that follow each other.
///
/// Under a lamp on mains power a short exposure gives some frames a dark band, which can lie over the patch. With
/// 50 Hz mains and 30 frames per second that repeats every third frame. The median leaves those frames out as long as
/// they are the smaller part.
struct PatchSamples: Sendable {
    private static let leastFrames = 6
    private static let leastNs: Int64 = 200_000_000

    private(set) var colours: [RgbSample] = []
    /// The largest share of full pixels in one of the frames, from 0 to 1.
    private(set) var fullShare = 0.0
    private(set) var firstNs: Int64 = 0
    private(set) var lastNs: Int64 = 0

    /// Takes the patch of the next frame, captured at `timestampNs`.
    mutating func add(_ colour: RgbSample, fullShare: Double, atNs timestampNs: Int64) {
        if colours.isEmpty { firstNs = timestampNs }
        lastNs = timestampNs
        colours.append(colour)
        self.fullShare = max(self.fullShare, fullShare)
    }

    /// Whether there are at least six frames over at least 0.2 s, which is several turns of the flicker.
    var isEnough: Bool { colours.count >= Self.leastFrames && lastNs - firstNs >= Self.leastNs }

    /// The median of each channel; black without a frame.
    var median: RgbSample {
        func median(_ channel: KeyPath<RgbSample, Double>) -> Double {
            let values = colours.map { $0[keyPath: channel] }.sorted()
            return values.isEmpty ? 0 : (values[(values.count - 1) / 2] + values[values.count / 2]) / 2
        }
        return RgbSample(r: median(\.r), g: median(\.g), b: median(\.b))
    }

    /// The lowest and the highest green value, which show in a log whether the light flickers.
    var greenRange: ClosedRange<Double> {
        let greens = colours.map(\.g)
        return (greens.min() ?? 0)...(greens.max() ?? 0)
    }
}

/// Finds the hardware gains at which a patch is grey, from one reading of the patch at each gains.
///
/// The best reading counts and not the latest, so the search never ends at worse gains than it began with. The
/// colour-cast correction takes what is left of the colour.
struct WhiteBalanceSearch: Sendable {
    /// The colour of the patch at some gains, without CameraKit's own corrections.
    struct Reading: Sendable, Hashable {
        let gains: WhiteBalanceGains
        /// The median of several frames, gamma-encoded from 0 to 1.
        let spot: RgbSample
        /// The largest share of full pixels in one of the frames.
        let fullShare: Double
        /// Capture time of the last of the frames.
        let timestampNs: Int64

        /// How far the patch is from grey: 0 for grey or black, 1 when one of the channels has no light.
        var cast: Double {
            let high = max(spot.r, spot.g, spot.b)
            return high > 0 ? 1 - min(spot.r, spot.g, spot.b) / high : 0
        }

        /// Why this reading tells nothing about the light, or `nil` when it does.
        var fault: WhiteBalanceRefusal? {
            if fullShare > WhiteBalanceSearch.mostFullShare { return .tooBright }
            if max(spot.r, spot.g, spot.b) < WhiteBalanceSearch.darkValue { return .tooDark }
            return nil
        }

        /// Whether the gains alone made the patch grey; a full patch looks grey and does not count.
        var isNeutral: Bool { fault == nil && cast <= WhiteBalanceSearch.neutralCast }
    }

    enum Step: Sendable, Hashable {
        /// Set these gains, and read the patch again.
        case tryGains(WhiteBalanceGains)
        /// Use the gains and the colour of this reading.
        case finish(Reading)
        /// Bring back the gains from before the first reading.
        case refuse(WhiteBalanceRefusal)
    }

    /// A patch with at most this cast needs no other gains, because the correction then takes little light.
    static let neutralCast = 0.04
    /// A pixel with a channel at this value or more counts as full: 250 of 255 and up.
    static let fullValue = 249.5 / 255
    private static let mostFullShare = 0.05
    /// The least that the brightest channel of a usable patch may have.
    private static let darkValue = 50.0 / 255
    /// The least light that the gains may leave in one channel, as a share of the brightest channel's light.
    private static let leastLightShare = 0.5
    /// The most that a lamp may raise or lower the green light of a grey surface against its red and blue light, as a
    /// factor.
    private static let mostGreenShift = 2.0
    /// The least that a lamp may leave of the darkest channel of a grey surface, as a share of the brightest value.
    private static let leastChannelShare = 0.28
    /// How often the gains may change, each of which takes about 0.4 s at 30 frames per second.
    private static let mostChanges = 2
    /// The most that one change may multiply or divide a gain by.
    private static let mostPerChange = 2.0
    /// A channel under one of 255 counts as one.
    private static let leastValue = 1.0 / 255

    private let maxGain: Float
    private let refusesUnsuitable: Bool
    private var best: Reading?
    /// How often the search asked for other gains.
    private(set) var changes = 0

    /// - Parameters:
    ///   - maxGain: The largest gain that the camera takes.
    ///   - refusesUnsuitable: `false` ends with a reading in every case.
    init(maxGain: Float, refusesUnsuitable: Bool) {
        self.maxGain = maxGain
        self.refusesUnsuitable = refusesUnsuitable
    }

    /// Takes the next reading of the patch, the first of them at the gains that were in force.
    mutating func take(_ reading: Reading) -> Step {
        if let fault = reading.fault {
            // Higher gains can fill the patch, and a full patch looks grey, so it is no reading to go by.
            if let best { return finish(with: best, otherwise: fault) }
            return refusesUnsuitable ? .refuse(fault) : .finish(reading)
        }
        // Gains that turn a coloured patch grey give the whole live image a strong colour, so none are tried.
        if best == nil, refusesUnsuitable, Self.isColoured(reading.spot) { return .refuse(.coloured) }
        if let best, reading.cast >= best.cast { return finish(with: best, otherwise: .coloured) }
        best = reading
        let next = gains(after: reading)
        // The limits of the camera can leave nothing to change.
        guard !reading.isNeutral, changes < Self.mostChanges, next != reading.gains else {
            return finish(with: reading, otherwise: .coloured)
        }
        changes += 1
        return .tryGains(next)
    }

    private func finish(with reading: Reading, otherwise refusal: WhiteBalanceRefusal) -> Step {
        let light = Self.light(of: reading.spot)
        let share = min(light.r, light.g, light.b) / max(light.r, light.g, light.b)
        return refusesUnsuitable && share < Self.leastLightShare ? .refuse(refusal) : .finish(reading)
    }

    /// Gains that bring the three channels of the patch closer together, the smallest of them 1.
    ///
    /// A channel changes by less than its gain, so a gain that moves by the ratio of the gamma-encoded values does
    /// not overshoot.
    private func gains(after reading: Reading) -> WhiteBalanceGains {
        let spot = reading.spot
        let mean = (spot.r + spot.g + spot.b) / 3
        func moved(_ gain: Float, _ value: Double) -> Double {
            let ratio = mean / max(value, Self.leastValue)
            return Double(gain) * min(max(ratio, 1 / Self.mostPerChange), Self.mostPerChange)
        }
        let red = moved(reading.gains.red, spot.r)
        let green = moved(reading.gains.green, spot.g)
        let blue = moved(reading.gains.blue, spot.b)
        let least = min(red, green, blue)
        func supported(_ gain: Double) -> Float { min(maxGain, max(1, Float(gain / least))) }
        return WhiteBalanceGains(red: supported(red), green: supported(green), blue: supported(blue))
    }

    /// Whether a patch has a colour that a lamp does not give to a grey surface, even at gains for another lamp.
    ///
    /// Lamps differ from yellow to blue. That moves red against blue and leaves green close to their geometric mean: by
    /// calculation within a factor of 1.4 between 2700 K and 6500 K, with the darkest channel at 0.34 of the brightest
    /// value or more. Clear glass that Barreleye Recorder measured in December 2026 stays within 1.3 and above 0.5. Red
    /// print has a factor of 5 and a share of 0.2.
    static func isColoured(_ spot: RgbSample) -> Bool {
        let light = light(of: spot)
        let greenShift = light.g / (light.r * light.b).squareRoot()
        let darkest = max(min(spot.r, spot.g, spot.b), leastValue)
        let brightest = max(spot.r, spot.g, spot.b, leastValue)
        return max(greenShift, 1 / greenShift) > mostGreenShift || darkest / brightest < leastChannelShare
    }

    /// The linear light of a gamma-encoded colour.
    private static func light(of spot: RgbSample) -> RgbSample {
        RgbSample(
            r: CalibrationCompute.srgbToLinear(max(spot.r, leastValue)),
            g: CalibrationCompute.srgbToLinear(max(spot.g, leastValue)),
            b: CalibrationCompute.srgbToLinear(max(spot.b, leastValue)))
    }
}
