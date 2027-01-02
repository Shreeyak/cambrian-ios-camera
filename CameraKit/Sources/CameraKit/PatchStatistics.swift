import Foundation

/// What the GPU counted in the patch of one frame.
///
/// A pixel is left out when a channel is 250 of 255 or more, or 15 or less. The histograms hold the other pixels.
struct PatchStatistics: Sendable, Hashable {
    /// From this value on, a channel is full or close to it.
    static let brightValue = 249.5 / 255
    /// Below this value, noise and the black offset distort a channel.
    static let darkValue = 15.5 / 255
    /// A left-out pixel whose brightest channel reaches this is coloured rather than dark.
    static let colouredValue = 50.0 / 255
    /// The largest share of the patch that may be left out.
    static let mostDroppedShare = 0.3
    static let channelBins = 1024
    static let lumaBins = 256
    /// The counters in the order of the GPU buffer: bright, dark, coloured, then red, green, blue and luma.
    static let counterCount = 3 + 3 * channelBins + lumaBins

    /// Pixels left out because a channel is full.
    let bright: Int
    /// Pixels left out because they are dark.
    let dark: Int
    /// Pixels left out because one channel is missing while another is not.
    let coloured: Int
    let red: [Int]
    let green: [Int]
    let blue: [Int]
    /// BT.601 luma of the colour after the software corrections.
    let luma: [Int]

    init(bright: Int, dark: Int, coloured: Int, red: [Int], green: [Int], blue: [Int], luma: [Int]) {
        self.bright = bright
        self.dark = dark
        self.coloured = coloured
        self.red = red
        self.green = green
        self.blue = blue
        self.luma = luma
    }

    /// - Parameter counters: `counterCount` numbers.
    init(counters: [Int]) {
        precondition(counters.count == Self.counterCount)
        func slice(_ start: Int, _ length: Int) -> [Int] { Array(counters[start..<start + length]) }
        self.init(
            bright: counters[0], dark: counters[1], coloured: counters[2],
            red: slice(3, Self.channelBins), green: slice(3 + Self.channelBins, Self.channelBins),
            blue: slice(3 + 2 * Self.channelBins, Self.channelBins),
            luma: slice(3 + 3 * Self.channelBins, Self.lumaBins))
    }

    var kept: Int { green.reduce(0, +) }

    var droppedShare: Double {
        let dropped = bright + dark + coloured
        let total = dropped + kept
        return total > 0 ? Double(dropped) / Double(total) : 1
    }

    /// Whether too much of the patch is left out, and most of that for too little light in a channel.
    var isUnlit: Bool {
        droppedShare > Self.mostDroppedShare
            && PatchSamples.fault(bright: bright, dark: dark, coloured: coloured) != .tooBright
    }

    /// The mean light of the kept pixels, or `nil` when none is kept.
    var meanLight: RgbSample? {
        func mean(_ histogram: [Int]) -> Double? {
            var sum = 0.0
            var count = 0
            for (bin, number) in histogram.enumerated() where number > 0 {
                sum += Double(number) * CalibrationCompute.srgbToLinear(Double(bin) / Double(histogram.count - 1))
                count += number
            }
            return count > 0 ? sum / Double(count) : nil
        }
        guard let r = mean(red), let g = mean(green), let b = mean(blue) else { return nil }
        return RgbSample(r: r, g: g, b: b)
    }
}

/// The brightness that most of a patch has, in one frame.
struct LumaPeak: Sendable, Hashable {
    /// The standard deviation of the smoothing, in steps of 255.
    private static let sigma = 2.0
    /// How far from the peak a pixel still counts as part of it, in steps of 255.
    static let reach = 10

    /// The brightness, from 0 to 255.
    let value: Int
    /// The share of the kept pixels within 10 of `value`.
    let share: Double

    init(value: Int, share: Double) {
        self.value = value
        self.share = share
    }

    /// The tallest peak of the smoothed histogram, or `nil` without pixels.
    init?(histogram: [Int]) {
        let total = histogram.reduce(0, +)
        guard total > 0 else { return nil }
        var best = 0
        var bestHeight = -1.0
        for (bin, height) in Self.smoothed(histogram).enumerated() where height > bestHeight {
            best = bin
            bestHeight = height
        }
        let near = histogram[max(0, best - Self.reach)...min(histogram.count - 1, best + Self.reach)]
        value = best
        share = Double(near.reduce(0, +)) / Double(total)
    }

    /// `histogram` smoothed with a Gaussian of `sigma`, cut off at its ends.
    static func smoothed(_ histogram: [Int]) -> [Double] {
        let radius = Int((3 * sigma).rounded(.up))
        let weights = (-radius...radius).map { exp(-Double($0 * $0) / (2 * sigma * sigma)) }
        return histogram.indices.map { bin in
            var sum = 0.0
            var weightSum = 0.0
            for offset in -radius...radius where histogram.indices.contains(bin + offset) {
                sum += weights[offset + radius] * Double(histogram[bin + offset])
                weightSum += weights[offset + radius]
            }
            return sum / weightSum
        }
    }
}

/// The white level from the peaks of the frames of one window.
struct WhiteLevelSearch: Sendable {
    static let highestLevel = 2.0
    private static let leastPeak = 128
    private static let leastShare = 0.4

    /// The largest share that a peak at each brightness had, over the frames.
    private var shares: [Int: Double] = [:]
    private var drops = (bright: 0, dark: 0, coloured: 0)

    /// The highest peak so far, which is the brightest moment of a flickering lamp.
    ///
    /// Its share is the largest of the frames that are as bright, to within the width of a peak. The edge of the lamp's
    /// dark band can lie in the patch in one of them and not in another.
    var peak: LumaPeak? {
        guard let highest = shares.keys.max() else { return nil }
        let share = shares.filter { $0.key >= highest - LumaPeak.reach }.values.max() ?? 0
        return LumaPeak(value: highest, share: share)
    }

    mutating func take(_ frame: PatchStatistics) {
        drops.bright += frame.bright
        drops.dark += frame.dark
        drops.coloured += frame.coloured
        guard let found = LumaPeak(histogram: frame.luma) else { return }
        shares[found.value] = max(shares[found.value] ?? 0, found.share)
    }

    /// The level and the peak it lifts to 200 of 255.
    ///
    /// - Parameter shift: Added to the peak, from 0 to 1: what the final colour-cast factors change
    ///   against the factors that the frames were counted with.
    /// - Throws: `WhiteCalibrationRefusal` when the patch has no usable peak.
    func result(shiftedBy shift: Double = 0) throws -> (level: Double, peak: Double) {
        guard let peak else {
            throw WhiteCalibrationRefusal(
                code: PatchSamples.fault(bright: drops.bright, dark: drops.dark, coloured: drops.coloured))
        }
        let value = min(max(Double(peak.value) / 255 + shift, 0), 1)
        if Int((value * 255).rounded()) < Self.leastPeak { throw WhiteCalibrationRefusal(code: .tooDark) }
        if peak.share < Self.leastShare { throw WhiteCalibrationRefusal(code: .noClearPeak) }
        return (Self.level(lifting: value), value)
    }

    /// The BT.601 luma, from 0 to 1, of a gamma-encoded colour after a black point and factors on its light, as the
    /// shader applies them.
    static func luma(of spot: RgbSample, above black: RgbSample, times chroma: RgbSample) -> Double {
        func corrected(_ value: Double, _ black: Double, _ factor: Double) -> Double {
            let light = (CalibrationCompute.srgbToLinear(value) - black) * factor
            return CalibrationCompute.linearToSrgb(min(max(light, 0), 1))
        }
        return 0.299 * corrected(spot.r, black.r, chroma.r) + 0.587 * corrected(spot.g, black.g, chroma.g)
            + 0.114 * corrected(spot.b, black.b, chroma.b)
    }

    /// The factor on the light that lifts a gamma-encoded value to 200 of 255, from 1 to 2.
    static func level(lifting value: Double) -> Double {
        let level =
            CalibrationCompute.srgbToLinear(Constants.whitePointTargetDisplay)
            / CalibrationCompute.srgbToLinear(value)
        return min(max(level, 1), highestLevel)
    }
}
