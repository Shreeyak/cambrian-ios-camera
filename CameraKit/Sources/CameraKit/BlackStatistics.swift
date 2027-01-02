import Foundation

/// What the GPU counted in the patch of one frame for a black calibration.
///
/// Every pixel counts, also one of value 0. Colours are counted by brightness, because the
/// brightness that the black is read around is known only once the whole patch is counted.
struct BlackStatistics: Sendable {
    /// A dark peak is below this brightness, in steps of 255.
    static let peakLimit = 64
    /// The brightnesses that a pixel near a dark peak can have.
    static let colourRows = peakLimit + LumaPeak.reach
    static let bins = 256
    /// The counters in the order of the GPU buffer: brightness, then for each brightness below
    /// `colourRows` red, green and blue.
    static let counterCount = bins + colourRows * 3 * bins

    /// The least share of the patch within 10 of a dark peak.
    static let leastShare = 0.05
    /// The percentile of each colour of the pixels near the peak that is its black.
    static let percentile = 95

    let counters: [Int]

    /// - Parameter counters: `counterCount` numbers.
    init(counters: [Int]) {
        precondition(counters.count == Self.counterCount)
        self.counters = counters
    }

    /// The tallest smoothed peak below 64 that holds at least 5% of the patch, and the black of
    /// the pixels within 10 of it; `nil` without such a peak.
    var darkPeak: DarkPeak? {
        let luma = Array(counters[0..<Self.bins])
        let total = luma.reduce(0, +)
        guard total > 0 else { return nil }
        let smooth = LumaPeak.smoothed(luma)
        var best: Int?
        for bin in 0..<Self.peakLimit {
            // A slope that still rises at 64 is the side of a brighter peak, and an empty stretch is none.
            guard smooth[bin] > 0, smooth[bin] >= smooth[bin + 1], bin == 0 || smooth[bin] >= smooth[bin - 1]
            else { continue }
            let near = luma[max(0, bin - LumaPeak.reach)...(bin + LumaPeak.reach)].reduce(0, +)
            guard Double(near) >= Self.leastShare * Double(total) else { continue }
            if let best, smooth[best] >= smooth[bin] { continue }
            best = bin
        }
        guard let best else { return nil }
        let rows = max(0, best - LumaPeak.reach)...(best + LumaPeak.reach)
        func black(_ channel: Int) -> Int {
            var histogram = [Int](repeating: 0, count: Self.bins)
            for row in rows {
                let start = Self.bins + (row * 3 + channel) * Self.bins
                for value in 0..<Self.bins { histogram[value] += counters[start + value] }
            }
            // The smallest value that at least 95% of the pixels do not exceed.
            let rank = (histogram.reduce(0, +) * Self.percentile + 99) / 100
            var sum = 0
            for (value, count) in histogram.enumerated() {
                sum += count
                if sum >= rank { return value }
            }
            return Self.bins - 1
        }
        return DarkPeak(value: best, red: black(0), green: black(1), blue: black(2))
    }
}

/// The dark peak of one frame, and the black of each colour, in steps of 255.
struct DarkPeak: Sendable, Hashable {
    let value: Int
    let red: Int
    let green: Int
    let blue: Int
}

/// The black from the dark peaks of the frames of one window.
///
/// Under a flickering lamp a dark surface has a dark peak in every frame, and the brightest of
/// them is the surface at full light. When only some frames have one, the dark is the band that
/// the lamp leaves in them, and the darkest of them is the black.
struct BlackSearch: Sendable {
    /// With a dark peak in only some frames, this many of them are needed.
    static let leastBandFrames = 3
    /// The highest black of a colour, in steps of 255.
    static let highestBlack = 64
    /// The most that the blacks of two colours may differ, in steps of 255.
    static let widestSpread = 30

    private var found: [DarkPeak] = []
    private var frames = 0

    mutating func take(_ peak: DarkPeak?) {
        frames += 1
        if let peak { found.append(peak) }
    }

    /// - Throws: `BlackCalibrationRefusal`.
    func result() throws -> DarkPeak {
        func brightness(_ peak: DarkPeak) -> (Int, Int) { (peak.value, peak.red + peak.green + peak.blue) }
        let chosen: DarkPeak?
        if found.count == frames {
            chosen = found.max { brightness($0) < brightness($1) }
        } else if found.count >= Self.leastBandFrames {
            chosen = found.min { brightness($0) < brightness($1) }
        } else {
            chosen = nil
        }
        guard let chosen else { throw BlackCalibrationRefusal(code: .tooBright) }
        let colours = [chosen.red, chosen.green, chosen.blue]
        if colours.max()! > Self.highestBlack { throw BlackCalibrationRefusal(code: .tooBright) }
        if colours.max()! - colours.min()! > Self.widestSpread { throw BlackCalibrationRefusal(code: .coloured) }
        return chosen
    }
}

/// What a white calibration measured, from which its factors follow for any black.
struct WhitePatch: Sendable, Hashable, Codable {
    /// The mean light of the patch, gamma-encoded.
    private let spotValues: SIMD3<Double>
    /// The black, as light, and the colour-cast factors that `peak` was counted with.
    private let blackValues: SIMD3<Double>
    private let chromaValues: SIMD3<Double>
    /// The brightness peak of the patch after that black and those factors, from 0 to 1.
    let peak: Double
    /// Whether the colour-cast factors in force are still the ones of this patch.
    var followsChroma = true
    /// Whether the white level in force is still the one of this patch.
    var followsLevel = true

    init(spot: RgbSample, peak: Double, black: RgbSample, chroma: RgbSample) {
        spotValues = SIMD3(spot.r, spot.g, spot.b)
        blackValues = SIMD3(black.r, black.g, black.b)
        chromaValues = SIMD3(chroma.r, chroma.g, chroma.b)
        self.peak = peak
    }

    /// `processing` with the factors that the patch gives for the black of `processing`.
    func applied(to processing: ProcessingParameters) -> ProcessingParameters {
        func sample(_ values: SIMD3<Double>) -> RgbSample { RgbSample(r: values.x, g: values.y, b: values.z) }
        let spot = sample(spotValues)
        let black = processing.effectiveBlack
        var next = processing
        if followsChroma {
            let chroma = WhiteBalanceSearch.chroma(for: spot, above: black)
            next.wbChromaR = chroma.r
            next.wbChromaG = chroma.g
            next.wbChromaB = chroma.b
        }
        if followsLevel {
            let chroma = RgbSample(r: next.wbChromaR, g: next.wbChromaG, b: next.wbChromaB)
            let shift =
                WhiteLevelSearch.luma(of: spot, above: black, times: chroma)
                - WhiteLevelSearch.luma(of: spot, above: sample(blackValues), times: sample(chromaValues))
            next.whitePointLevel = WhiteLevelSearch.level(lifting: min(max(peak + shift, 0), 1))
        }
        return next
    }
}

extension ProcessingParameters {
    /// The black point that the shader subtracts, as light.
    var effectiveBlack: RgbSample {
        blackPointEnabled
            ? RgbSample(r: blackPointR, g: blackPointG, b: blackPointB) : RgbSample(r: 0, g: 0, b: 0)
    }
}
