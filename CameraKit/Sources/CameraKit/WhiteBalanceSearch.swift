import Foundation

/// The mean colour of one patch over a length of capture time.
///
/// Under a lamp on mains power a short exposure gives some frames a dark band, which can lie over the patch. The mean
/// over a span of time takes the lamp's flicker in at any frame rate. It holds running sums and no frame.
///
/// A frame in which the band leaves too little light in more than 30% of the patch is unlit, and says nothing about the
/// patch. A lamp that flickers at 100 Hz can do that to every third frame at 30 frames per second, so unlit frames are
/// left out whole, and the patch is judged by the others. A frame with too many full pixels does count, because the
/// brightest moment of the lamp sets the white level.
struct PatchSamples: Sendable {
    /// The capture time of a reading that only steers the hardware gains.
    static let readingNs: Int64 = 200_000_000
    /// The capture time of the window that gives the white balance and the white level.
    static let windowNs: Int64 = 1_500_000_000
    /// The least share of the frames that has to be lit.
    ///
    /// Below a third, because a reading of seven frames can hold two of a lamp that lights every third one.
    private static let leastLitShare = 0.25

    private let lastingNs: Int64
    /// The sum of the light of every kept pixel.
    private var sum = (r: 0.0, g: 0.0, b: 0.0)
    private var kept = 0
    /// The pixels left out of the lit frames.
    private var drops = (bright: 0, dark: 0, coloured: 0)
    /// The pixels left out of the unlit frames.
    private var unlitDrops = (bright: 0, dark: 0, coloured: 0)
    private(set) var litFrames = 0
    private(set) var frames = 0
    private(set) var firstNs: Int64 = 0
    private(set) var lastNs: Int64 = 0

    /// - Parameter lastingNs: The capture time that the frames must cover.
    init(lasting lastingNs: Int64) {
        self.lastingNs = lastingNs
    }

    /// Whether the frames cover the length of time.
    var isEnough: Bool { frames > 0 && lastNs - firstNs >= lastingNs }

    /// Takes the patch of the next frame, captured at `timestampNs`.
    mutating func take(_ frame: PatchStatistics, atNs timestampNs: Int64) {
        if frames == 0 { firstNs = timestampNs }
        lastNs = timestampNs
        frames += 1
        if frame.isUnlit {
            unlitDrops.bright += frame.bright
            unlitDrops.dark += frame.dark
            unlitDrops.coloured += frame.coloured
            return
        }
        litFrames += 1
        if let light = frame.meanLight {
            let pixels = Double(frame.kept)
            sum.r += light.r * pixels
            sum.g += light.g * pixels
            sum.b += light.b * pixels
            kept += frame.kept
        }
        drops.bright += frame.bright
        drops.dark += frame.dark
        drops.coloured += frame.coloured
    }

    /// The mean light of the kept pixels, gamma-encoded; black without a kept pixel.
    var spot: RgbSample {
        func channel(_ light: Double) -> Double {
            kept > 0 ? CalibrationCompute.linearToSrgb(light / Double(kept)) : 0
        }
        return RgbSample(r: channel(sum.r), g: channel(sum.g), b: channel(sum.b))
    }

    /// The share of the patch that was left out, over the lit frames; 1 without any.
    var droppedShare: Double {
        let dropped = drops.bright + drops.dark + drops.coloured
        return dropped + kept > 0 ? Double(dropped) / Double(dropped + kept) : 1
    }

    /// Why too much of the patch was left out to use it, or `nil`.
    var dropFault: WhiteCalibrationRefusal.Code? {
        if Double(litFrames) < Self.leastLitShare * Double(frames) {
            return Self.fault(bright: unlitDrops.bright, dark: unlitDrops.dark, coloured: unlitDrops.coloured)
        }
        guard droppedShare > PatchStatistics.mostDroppedShare else { return nil }
        return Self.fault(bright: drops.bright, dark: drops.dark, coloured: drops.coloured)
    }

    /// The reason behind most of the left-out pixels.
    static func fault(bright: Int, dark: Int, coloured: Int) -> WhiteCalibrationRefusal.Code {
        if coloured > max(bright, dark) { return .coloured }
        return bright >= dark ? .tooBright : .tooDark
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
        /// The kept pixels' mean light over the frames, gamma-encoded from 0 to 1.
        let spot: RgbSample
        /// Why too much of the patch was left out, or `nil`.
        let dropFault: WhiteCalibrationRefusal.Code?
        /// Capture times of the first and the last of the frames.
        var firstNs: Int64 = 0
        var lastNs: Int64 = 0

        /// How far the patch is from grey: 0 for grey or black, 1 when one of the channels has no light.
        var cast: Double {
            let high = max(spot.r, spot.g, spot.b)
            return high > 0 ? 1 - min(spot.r, spot.g, spot.b) / high : 0
        }

        /// Why this reading tells nothing about the light, or `nil` when it does.
        var fault: WhiteCalibrationRefusal.Code? {
            if let dropFault { return dropFault }
            return max(spot.r, spot.g, spot.b) < WhiteBalanceSearch.darkValue ? .tooDark : nil
        }

        /// Whether the gains alone made the patch grey.
        var isNeutral: Bool { fault == nil && cast <= WhiteBalanceSearch.neutralCast }
    }

    enum Step: Sendable, Hashable {
        /// Set these gains, and read the patch again.
        case tryGains(WhiteBalanceGains)
        /// Use the gains and the colour of this reading.
        case finish(Reading)
    }

    /// A patch with at most this cast needs no other gains, because the correction then takes little light.
    static let neutralCast = 0.04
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
    private var best: Reading?
    /// How often the search asked for other gains.
    private(set) var changes = 0

    /// - Parameter maxGain: The largest gain that the camera takes.
    init(maxGain: Float) {
        self.maxGain = maxGain
    }

    /// Takes the next reading of the patch, the first of them at the gains that the measurement starts from.
    ///
    /// - Throws: `WhiteCalibrationRefusal`. A patch that is unusable or coloured is refused by its first reading,
    ///   before any gains change.
    mutating func take(_ reading: Reading) throws -> Step {
        if let fault = reading.fault {
            // Higher gains can fill the patch, so then it is no reading to go by.
            if let best { return try finish(with: best, otherwise: fault) }
            throw WhiteCalibrationRefusal(code: fault)
        }
        // Gains that turn a coloured patch grey give the whole live image a strong colour, so none are tried.
        if best == nil, Self.isColoured(reading.spot) { throw WhiteCalibrationRefusal(code: .coloured) }
        if let best, reading.cast >= best.cast { return try finish(with: best, otherwise: .coloured) }
        best = reading
        let next = gains(after: reading)
        // The limits of the camera can leave nothing to change.
        guard !reading.isNeutral, changes < Self.mostChanges, next != reading.gains else {
            return try finish(with: reading, otherwise: .coloured)
        }
        changes += 1
        return .tryGains(next)
    }

    private func finish(with reading: Reading, otherwise code: WhiteCalibrationRefusal.Code) throws -> Step {
        if !Self.keepsEnoughLight(reading.spot) { throw WhiteCalibrationRefusal(code: code) }
        return .finish(reading)
    }

    /// Whether each channel has at least half of the brightest channel's light.
    private static func keepsEnoughLight(_ spot: RgbSample) -> Bool {
        let light = light(of: spot)
        return min(light.r, light.g, light.b) >= leastLightShare * max(light.r, light.g, light.b)
    }

    /// Refuses a final window that the accepted gains no longer suit, because the picture has changed.
    static func confirm(_ window: Reading) throws {
        if let fault = window.fault { throw WhiteCalibrationRefusal(code: fault) }
        if !keepsEnoughLight(window.spot) { throw WhiteCalibrationRefusal(code: .coloured) }
    }

    /// The factors on the light that make a gamma-encoded colour grey, with green as the anchor.
    ///
    /// - Parameter black: The black point in force, as light, which the shader subtracts before it applies the factors.
    static func chroma(for spot: RgbSample, above black: RgbSample) -> RgbSample {
        let light = light(of: spot)
        func rest(_ value: Double, _ black: Double) -> Double {
            max(value - black, CalibrationCompute.srgbToLinear(leastValue))
        }
        let green = rest(light.g, black.g)
        return RgbSample(r: green / rest(light.r, black.r), g: 1, b: green / rest(light.b, black.b))
    }

    /// Gains that bring red and blue closer to green, the smallest of the three 1.
    ///
    /// A channel changes by less than its gain, so a gain that moves by the ratio of the gamma-encoded values does
    /// not overshoot.
    private func gains(after reading: Reading) -> WhiteBalanceGains {
        let spot = reading.spot
        func moved(_ gain: Float, _ value: Double) -> Double {
            let ratio = spot.g / max(value, Self.leastValue)
            return Double(gain) * min(max(ratio, 1 / Self.mostPerChange), Self.mostPerChange)
        }
        let red = moved(reading.gains.red, spot.r)
        let green = Double(reading.gains.green)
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
