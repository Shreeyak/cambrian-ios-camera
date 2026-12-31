import Foundation
import Testing

@testable import CameraKit

/// The arithmetic of a white calibration, without a camera or a GPU.
@Suite("White balance search")
struct WhiteBalanceSearchTests {
    /// A camera over one patch, as far as the search can tell: each gain multiplies the light of its channel.
    private struct Camera {
        /// The light of the patch at gains of 1, from 0 to 1.
        var light: RgbSample
        var gains = WhiteBalanceGains(red: 1.36, green: 1, blue: 2.52)
        /// The light of each frame, over and over.
        var flicker = [1.0]
        /// The number of the frame at which the next reading begins.
        var frame = 0

        /// Frames at 30 fps until there are enough, as the engine reads them.
        mutating func read() -> WhiteBalanceSearch.Reading {
            func value(_ light: Double, _ gain: Float) -> Double {
                let light = min(light * Double(gain) * flicker[frame % flicker.count], 1)
                return light <= 0.0031308 ? light * 12.92 : 1.055 * pow(light, 1 / 2.4) - 0.055
            }
            var samples = PatchSamples()
            while !samples.isEnough {
                let colour = RgbSample(
                    r: value(light.r, gains.red), g: value(light.g, gains.green), b: value(light.b, gains.blue))
                let isFull = max(colour.r, colour.g, colour.b) >= WhiteBalanceSearch.fullValue
                samples.add(
                    colour, fullShare: isFull ? 1 : 0, atNs: 1_000_000_000 + Int64(frame) * 1_000_000_000 / 30)
                frame += 1
            }
            return .init(gains: gains, spot: samples.median, fullShare: samples.fullShare, timestampNs: samples.lastNs)
        }

        /// Does what `CameraEngine.searchWhite` does.
        mutating func search(
            refusesUnsuitable: Bool = true
        ) -> (outcome: WhiteBalanceSearch.Step, changes: Int) {
            var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: refusesUnsuitable)
            while true {
                let step = search.take(read())
                guard case .tryGains(let next) = step else { return (step, search.changes) }
                gains = next
            }
        }
    }

    private static let start = WhiteBalanceGains(red: 1.36, green: 1, blue: 2.52)
    /// The patch 135,129,123 of a log of 2026-12-31, where single frames took the gains to 1.15,1,1.93.
    private static let nearlyGrey = RgbSample(r: 0.1779, g: 0.2195, b: 0.0786)

    /// A reading of a patch with these values of 255.
    private func reading(
        _ red: Double, _ green: Double, _ blue: Double, fullShare: Double = 0,
        at gains: WhiteBalanceGains = start
    ) -> WhiteBalanceSearch.Reading {
        .init(
            gains: gains, spot: RgbSample(r: red / 255, g: green / 255, b: blue / 255), fullShare: fullShare,
            timestampNs: 0)
    }

    private func leastLightShare(of reading: WhiteBalanceSearch.Reading) -> Double {
        let light = [reading.spot.r, reading.spot.g, reading.spot.b].map(CalibrationCompute.srgbToLinear)
        return light.min()! / light.max()!
    }

    // MARK: Samples

    @Test("six frames over 0.2 s are enough, and neither alone is")
    func enoughFrames() {
        func samples(count: Int, everyNs: Int64) -> PatchSamples {
            var samples = PatchSamples()
            for index in 0..<count {
                samples.add(RgbSample(r: 0, g: 0, b: 0), fullShare: 0, atNs: Int64(index) * everyNs)
            }
            return samples
        }
        #expect(!samples(count: 0, everyNs: 1).isEnough)
        #expect(!samples(count: 5, everyNs: 200_000_000).isEnough)
        #expect(samples(count: 6, everyNs: 200_000_000).isEnough)
        #expect(!samples(count: 24, everyNs: 8_333_333).isEnough)
        #expect(samples(count: 26, everyNs: 8_333_333).isEnough)
    }

    @Test("the median is taken per channel, and the largest share of full pixels is kept")
    func median() {
        var samples = PatchSamples()
        #expect(samples.median == RgbSample(r: 0, g: 0, b: 0))
        for (index, (value, share)) in [(0.5, 0.0), (0.01, 0.2), (0.7, 0.1), (0.6, 0)].enumerated() {
            samples.add(RgbSample(r: value, g: value / 2, b: 1 - value), fullShare: share, atNs: Int64(index) + 7)
        }
        #expect(abs(samples.median.r - 0.55) < 1e-9)
        #expect(abs(samples.median.g - 0.275) < 1e-9)
        #expect(abs(samples.median.b - 0.45) < 1e-9)
        #expect(samples.fullShare == 0.2)
        #expect(samples.greenRange == 0.005...0.35)
        #expect(samples.firstNs == 7 && samples.lastNs == 10)
    }

    // MARK: Search

    @Test("a grey patch keeps the gains")
    func greyKeepsTheGains() {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: true)
        let grey = reading(200, 197, 196)
        #expect(search.take(grey) == .finish(grey))
        #expect(search.changes == 0 && grey.isNeutral)
    }

    /// Lamps on 50 Hz mains repeat their light every third frame at 30 fps.
    ///
    /// A short exposure leaves one of the three almost dark, and any of them can come first.
    @Test(
        "a nearly grey patch reaches neutral under a flickering lamp",
        arguments: [[1.0], [0.05, 0.9, 1], [0.9, 1, 0.05], [1, 0.05, 0.9], [0.3, 1, 0.6]])
    func flicker(flicker: [Double]) throws {
        var camera = Camera(light: Self.nearlyGrey, flicker: flicker)
        let (outcome, changes) = camera.search()
        let found = try #require(outcome.finished)
        #expect((1...2).contains(changes))
        #expect(found.isNeutral)
        #expect(leastLightShare(of: found) > 0.9)
        #expect(abs(Double(found.gains.blue / found.gains.red) - 0.1779 / 0.0786) < 0.15)
    }

    @Test("a tinted patch takes two changes and no more")
    func tinted() throws {
        var camera = Camera(light: RgbSample(r: 0.2, g: 0.35, b: 0.09))
        let start = camera.read()
        let (outcome, changes) = camera.search()
        let found = try #require(outcome.finished)
        #expect(changes == 2)
        #expect(found.cast < start.cast / 2)
        #expect([found.gains.red, found.gains.green, found.gains.blue].min() == 1)
    }

    /// The lamp went out of the picture, or somebody moved the slide.
    @Test("gains that make it worse are not used", arguments: [true, false])
    func worseGains(refusesUnsuitable: Bool) {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: refusesUnsuitable)
        let first = reading(135, 129, 123)
        _ = search.take(first)
        let step = search.take(reading(135, 100, 90, at: WhiteBalanceGains(red: 1.3, green: 1, blue: 2.64)))
        #expect(step == .finish(first))
    }

    /// Full pixels are grey whatever their colour was.
    @Test("a patch that the new gains fill does not count", arguments: [true, false])
    func filledByNewGains(refusesUnsuitable: Bool) {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: refusesUnsuitable)
        let first = reading(240, 235, 215)
        _ = search.take(first)
        let full = reading(255, 255, 255, fullShare: 1, at: WhiteBalanceGains(red: 1.3, green: 1, blue: 2.8))
        #expect(search.take(full) == .finish(first))
        #expect(!full.isNeutral)
    }

    /// The first two are red print from a log of 2026-12-31, for which the gains turned the live image green.
    static let coloured = [
        [199.0, 39, 38], [190, 42, 42], [200, 80, 180], [110, 60, 160], [120, 90, 170], [60, 160, 80], [230, 210, 60],
        [200, 140, 50], [40, 60, 170],
    ]

    @Test("a coloured patch is refused before any gain changes", arguments: coloured)
    func colouredIsRefused(spot: [Double]) {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: true)
        #expect(search.take(reading(spot[0], spot[1], spot[2])) == .refuse(.coloured))
        #expect(search.changes == 0)
    }

    @Test("a search that refuses nothing tries other gains for a coloured patch", arguments: coloured)
    func colouredIsAccepted(spot: [Double]) {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: false)
        guard case .tryGains = search.take(reading(spot[0], spot[1], spot[2])) else {
            Issue.record("It asked for no other gains")
            return
        }
    }

    /// Clear glass from logs of December 2026, and by calculation a lamp of one colour under gains for another:
    /// 2700 K for 6500 K, 3000 K for 6500 K, 6500 K for 2700 K and a fluorescent lamp for 2700 K.
    @Test(
        "the cast of a lamp is corrected",
        arguments: [
            [209.0, 186, 154], [230, 210, 170], [108, 93, 75], [147, 175, 174], [110, 142, 205], [128, 170, 245],
            [203, 141, 70], [203, 150, 86], [70, 103, 203], [70, 110, 203],
        ])
    func lampCast(spot: [Double]) {
        var search = WhiteBalanceSearch(maxGain: 8, refusesUnsuitable: true)
        guard case .tryGains(let gains) = search.take(reading(spot[0], spot[1], spot[2])) else {
            Issue.record("It asked for no other gains")
            return
        }
        // The gains move against the cast.
        #expect((gains.blue / gains.red > Self.start.blue / Self.start.red) == (spot[0] > spot[2]))
    }

    /// Only the first reading tells the colour of the patch: later ones have the gains of a trial.
    @Test("a trial does not make a patch coloured")
    func colouredByATrial() {
        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: true)
        let first = reading(180, 165, 145)
        _ = search.take(first)
        let step = search.take(reading(83, 148, 8, at: WhiteBalanceGains(red: 1, green: 1.1, blue: 3)))
        #expect(step == .finish(first))
    }

    @Test("a patch without usable light is refused at once, or keeps the gains")
    func withoutUsableLight() {
        for (patch, reason) in [
            (reading(252, 252, 252, fullShare: 1), WhiteBalanceRefusal.tooBright), (reading(12, 10, 6), .tooDark),
            (reading(0, 0, 0), .tooDark),
        ] {
            var strict = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: true)
            #expect(strict.take(patch) == .refuse(reason))
            var lenient = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: false)
            #expect(lenient.take(patch) == .finish(patch))
            #expect(!patch.isNeutral)
        }
    }

    @Test("gains stay within the camera's range, and the search ends when the range leaves nothing to change")
    func gainLimits() {
        var search = WhiteBalanceSearch(maxGain: 2, refusesUnsuitable: false)
        let atTheLimit = reading(120, 120, 60, at: WhiteBalanceGains(red: 1, green: 1, blue: 2))
        #expect(search.take(atTheLimit) == .finish(atTheLimit))
        #expect(search.changes == 0)

        var other = WhiteBalanceSearch(maxGain: 2, refusesUnsuitable: false)
        guard case .tryGains(let gains) = other.take(reading(200, 100, 90, at: .init(red: 1.9, green: 1, blue: 1.9)))
        else {
            Issue.record("It asked for no other gains")
            return
        }
        #expect([gains.red, gains.green, gains.blue].allSatisfy { (1...2).contains($0) })
    }

    /// Whatever is accepted leaves each channel at least half of the brightest one's light, and no gain is under 1.
    @Test("no accepted balance leaves a channel with less than half the light", arguments: [true, false])
    func sweep(refusesUnsuitable: Bool) {
        var accepted = 0
        var patches = 0
        for red in stride(from: 0.05, through: 0.6, by: 0.05) {
            for green in stride(from: 0.05, through: 0.8, by: 0.15) {
                for blue in stride(from: 0.02, through: 0.35, by: 0.066) {
                    var camera = Camera(light: RgbSample(r: red, g: green, b: blue), flicker: [1, 0.05, 0.8])
                    let (outcome, changes) = camera.search(refusesUnsuitable: refusesUnsuitable)
                    patches += 1
                    #expect(changes <= 2)
                    guard let found = outcome.finished else { continue }
                    accepted += 1
                    if refusesUnsuitable { #expect(leastLightShare(of: found) >= 0.5) }
                    let gains = [found.gains.red, found.gains.green, found.gains.blue]
                    #expect(gains.allSatisfy { (1...4).contains($0) }, "\(gains)")
                }
            }
        }
        #expect(refusesUnsuitable ? accepted > 100 : accepted == patches, "\(accepted) of \(patches)")
    }

    @Test("any sample gives finite, legal gains, also with channels at 0 or 1")
    func extremeSamples() {
        for red in [0, 1e-6, 0.02, 0.5, 1] {
            for green in [0, 1e-6, 0.02, 0.5, 1] {
                for blue in [0, 1e-6, 0.02, 0.5, 1] {
                    for refusesUnsuitable in [true, false] {
                        var search = WhiteBalanceSearch(maxGain: 4, refusesUnsuitable: refusesUnsuitable)
                        let patch = reading(red * 255, green * 255, blue * 255)
                        #expect(patch.cast.isFinite)
                        guard case .tryGains(let gains) = search.take(patch) else { continue }
                        #expect([gains.red, gains.green, gains.blue].allSatisfy { (1...4).contains($0) })
                    }
                }
            }
        }
    }
}

extension WhiteBalanceSearch.Step {
    /// The reading that the search ended with, or `nil` when it refused.
    fileprivate var finished: WhiteBalanceSearch.Reading? {
        guard case .finish(let reading) = self else { return nil }
        return reading
    }
}
