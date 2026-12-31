import CoreGraphics
import Foundation
import Testing

@testable import CameraKit

/// Statistics of a patch of one colour, as the GPU would count it.
private func patch(of spot: RgbSample, pixels: Int = 1000) -> PatchStatistics {
    var red = [Int](repeating: 0, count: PatchStatistics.channelBins)
    var green = red
    var blue = red
    var luma = [Int](repeating: 0, count: PatchStatistics.lumaBins)
    let brightest = max(spot.r, spot.g, spot.b)
    let darkest = min(spot.r, spot.g, spot.b)
    var bright = 0
    var dark = 0
    var coloured = 0
    if brightest >= PatchStatistics.brightValue {
        bright = pixels
    } else if darkest < PatchStatistics.darkValue {
        if brightest >= PatchStatistics.colouredValue { coloured = pixels } else { dark = pixels }
    } else {
        red[Int((spot.r * 1023).rounded())] = pixels
        green[Int((spot.g * 1023).rounded())] = pixels
        blue[Int((spot.b * 1023).rounded())] = pixels
        luma[Int(((0.299 * spot.r + 0.587 * spot.g + 0.114 * spot.b) * 255).rounded())] = pixels
    }
    return PatchStatistics(
        bright: bright, dark: dark, coloured: coloured, red: red, green: green, blue: blue, luma: luma)
}

private func histogram(_ bins: [Int: Int]) -> [Int] {
    var values = [Int](repeating: 0, count: PatchStatistics.lumaBins)
    for (bin, number) in bins { values[bin] = number }
    return values
}

private func frameNs(_ index: Int, fps: Int = 30) -> Int64 {
    1_000_000_000 + Int64(index) * 1_000_000_000 / Int64(fps)
}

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

        /// Frames at 30 fps over one reading, as the engine reads them.
        mutating func read() -> WhiteBalanceSearch.Reading {
            func value(_ light: Double, _ gain: Float) -> Double {
                CalibrationCompute.linearToSrgb(min(light * Double(gain) * flicker[frame % flicker.count], 1))
            }
            var samples = PatchSamples(lasting: PatchSamples.readingNs)
            while !samples.isEnough {
                let colour = RgbSample(
                    r: value(light.r, gains.red), g: value(light.g, gains.green), b: value(light.b, gains.blue))
                samples.take(patch(of: colour), atNs: frameNs(frame))
                frame += 1
            }
            return .init(gains: gains, spot: samples.spot, dropFault: samples.dropFault)
        }

        /// Does what the engine does.
        mutating func search() throws -> (found: WhiteBalanceSearch.Reading, changes: Int) {
            var search = WhiteBalanceSearch(maxGain: 4)
            while true {
                switch try search.take(read()) {
                case .tryGains(let next): gains = next
                case .finish(let found): return (found, search.changes)
                }
            }
        }
    }

    private static let start = WhiteBalanceGains(red: 1.36, green: 1, blue: 2.52)
    /// The patch 135,129,123 of a log of 2026-12-31, where single frames took the gains to 1.15,1,1.93.
    private static let nearlyGrey = RgbSample(r: 0.1779, g: 0.2195, b: 0.0786)

    /// A reading of a patch with these values of 255.
    private func reading(
        _ red: Double, _ green: Double, _ blue: Double, dropFault: WhiteCalibrationRefusal.Code? = nil,
        at gains: WhiteBalanceGains = start
    ) -> WhiteBalanceSearch.Reading {
        .init(gains: gains, spot: RgbSample(r: red / 255, g: green / 255, b: blue / 255), dropFault: dropFault)
    }

    private func leastLightShare(of reading: WhiteBalanceSearch.Reading) -> Double {
        let light = [reading.spot.r, reading.spot.g, reading.spot.b].map(CalibrationCompute.srgbToLinear)
        return light.min()! / light.max()!
    }

    private func refusal(_ body: () throws -> Void) -> WhiteCalibrationRefusal.Code? {
        do {
            try body()
        } catch let refusal as WhiteCalibrationRefusal {
            return refusal.code
        } catch {
            Issue.record("threw \(error)")
        }
        return nil
    }

    // MARK: Samples

    @Test("the window lasts 1.5 s of capture at every frame rate", arguments: [10, 30, 60, 240])
    func windowByTime(fps: Int) {
        var samples = PatchSamples(lasting: PatchSamples.windowNs)
        let frame = patch(of: Self.nearlyGrey)
        while !samples.isEnough { samples.take(frame, atNs: frameNs(samples.frames, fps: fps)) }
        #expect(samples.frames == fps * 3 / 2 + 1)
        #expect(samples.lastNs - samples.firstNs == PatchSamples.windowNs)
    }

    @Test("the mean is taken in linear light over every frame")
    func mean() {
        var samples = PatchSamples(lasting: PatchSamples.readingNs)
        let dim = RgbSample(r: 0.2, g: 0.3, b: 0.4)
        let lit = RgbSample(r: 0.6, g: 0.7, b: 0.8)
        for (index, colour) in [dim, lit].enumerated() { samples.take(patch(of: colour), atNs: frameNs(index)) }
        let expected = CalibrationCompute.linearToSrgb(
            (CalibrationCompute.srgbToLinear(0.3) + CalibrationCompute.srgbToLinear(0.7)) / 2)
        #expect(abs(samples.spot.g - expected) < 0.002, "\(samples.spot)")
        #expect(samples.droppedShare == 0 && samples.dropFault == nil)
    }

    @Test("a patch with more than 30% left out is refused for the reason behind most of the pixels")
    func dropped() {
        #expect(PatchSamples.fault(bright: 5, dark: 1, coloured: 1) == .tooBright)
        #expect(PatchSamples.fault(bright: 1, dark: 5, coloured: 1) == .tooDark)
        #expect(PatchSamples.fault(bright: 1, dark: 1, coloured: 5) == .coloured)
        for (share, fault) in [(300, nil), (301, WhiteCalibrationRefusal.Code.tooBright)] {
            var kept = [Int](repeating: 0, count: PatchStatistics.channelBins)
            kept[500] = 1000 - share
            let frame = PatchStatistics(
                bright: share, dark: 0, coloured: 0, red: kept, green: kept, blue: kept,
                luma: histogram([120: 1000 - share]))
            var samples = PatchSamples(lasting: PatchSamples.readingNs)
            for index in 0..<7 { samples.take(frame, atNs: frameNs(index)) }
            #expect(samples.dropFault == fault, "\(share) of 1000")
        }
    }

    /// Lamps on 50 Hz mains repeat their light every third frame at 30 fps, and any of the three can come first.
    @Test(
        "frames without light do not count while a quarter of the frames are lit",
        arguments: [[0.0, 1, 1], [1, 0, 1], [1, 1, 0], [0, 0, 1], [0, 1, 0], [1, 0, 0]],
        [PatchSamples.readingNs, PatchSamples.windowNs])
    func unlitFrames(flicker: [Double], lastingNs: Int64) {
        let lit = RgbSample(r: 0.6, g: 0.7, b: 0.65)
        let black = RgbSample(r: 0, g: 0, b: 0)
        var samples = PatchSamples(lasting: lastingNs)
        while !samples.isEnough {
            let colour = flicker[samples.frames % 3] == 0 ? black : lit
            samples.take(patch(of: colour), atNs: frameNs(samples.frames))
        }
        #expect(samples.dropFault == nil, "\(samples.litFrames) of \(samples.frames) lit")
        #expect(abs(samples.spot.g - lit.g) < 0.001 && abs(samples.spot.r - lit.r) < 0.001)
    }

    @Test("a patch that is dark, or lit in less than a quarter of the frames, is refused as too dark")
    func mostlyUnlit() {
        for litEvery in [Int.max, 5] {
            var samples = PatchSamples(lasting: PatchSamples.windowNs)
            while !samples.isEnough {
                let value = samples.frames % litEvery == litEvery - 1 ? 0.7 : 0.02
                samples.take(patch(of: RgbSample(r: value, g: value, b: value)), atNs: frameNs(samples.frames))
            }
            #expect(samples.dropFault == .tooDark, "\(samples.litFrames) of \(samples.frames) lit")
        }
    }

    @Test("full pixels in the lit frames still refuse the patch")
    func fullWhenLit() {
        var samples = PatchSamples(lasting: PatchSamples.windowNs)
        while !samples.isEnough {
            let value = [0, 0.7, 1][samples.frames % 3]
            samples.take(patch(of: RgbSample(r: value, g: value, b: value)), atNs: frameNs(samples.frames))
        }
        #expect(samples.dropFault == .tooBright)
    }

    // MARK: Search

    @Test("a grey patch keeps the gains")
    func greyKeepsTheGains() throws {
        var search = WhiteBalanceSearch(maxGain: 4)
        let grey = reading(200, 197, 196)
        #expect(try search.take(grey) == .finish(grey))
        #expect(search.changes == 0 && grey.isNeutral)
    }

    /// Lamps on 50 Hz mains repeat their light every third frame at 30 fps, and any of the three can come first.
    @Test(
        "a nearly grey patch reaches neutral under a flickering lamp",
        arguments: [[1.0], [0.3, 0.9, 1], [0.9, 1, 0.3], [1, 0.3, 0.9], [0.3, 1, 0.6], [0, 0.9, 1], [1, 0, 0]])
    func flicker(flicker: [Double]) throws {
        var camera = Camera(light: Self.nearlyGrey, flicker: flicker)
        let (found, changes) = try camera.search()
        #expect((1...2).contains(changes))
        #expect(found.isNeutral)
        #expect(leastLightShare(of: found) > 0.9)
        #expect(abs(Double(found.gains.blue / found.gains.red) - 0.1779 / 0.0786) < 0.15)
    }

    @Test("a tinted patch takes two changes and no more")
    func tinted() throws {
        var camera = Camera(light: RgbSample(r: 0.2, g: 0.35, b: 0.09))
        let start = camera.read()
        let (found, changes) = try camera.search()
        #expect(changes == 2)
        #expect(found.cast < start.cast / 2)
        #expect([found.gains.red, found.gains.green, found.gains.blue].min() == 1)
    }

    /// The lamp went out of the picture, or somebody moved the slide.
    @Test(
        "gains that make it worse, or fill the patch, are not used",
        arguments: [nil, WhiteCalibrationRefusal.Code.tooBright])
    func worseGains(fault: WhiteCalibrationRefusal.Code?) throws {
        var search = WhiteBalanceSearch(maxGain: 4)
        let first = reading(200, 180, 170)
        guard case .tryGains(let gains) = try search.take(first) else {
            Issue.record("It asked for no other gains")
            return
        }
        #expect(try search.take(reading(220, 150, 140, dropFault: fault, at: gains)) == .finish(first))
    }

    @Test(
        "a coloured patch is refused before any gain changes",
        arguments: [[200.0, 40, 40], [60, 200, 60], [200, 200, 30]])
    func coloured(spot: [Double]) {
        var search = WhiteBalanceSearch(maxGain: 4)
        #expect(refusal { _ = try search.take(reading(spot[0], spot[1], spot[2])) } == .coloured)
        #expect(search.changes == 0)
    }

    @Test("a patch without usable light is refused at once")
    func withoutUsableLight() {
        var search = WhiteBalanceSearch(maxGain: 4)
        #expect(refusal { _ = try search.take(reading(30, 30, 30)) } == .tooDark)
        #expect(refusal { _ = try search.take(reading(250, 250, 250, dropFault: .tooBright)) } == .tooBright)
        #expect(search.changes == 0)
    }

    @Test("a final window that the gains no longer suit is refused")
    func finalWindow() {
        #expect(refusal { try WhiteBalanceSearch.confirm(reading(200, 197, 196)) } == nil)
        #expect(refusal { try WhiteBalanceSearch.confirm(reading(200, 100, 100)) } == .coloured)
        #expect(refusal { try WhiteBalanceSearch.confirm(reading(30, 30, 30)) } == .tooDark)
        let filled = reading(200, 197, 196, dropFault: .tooBright)
        #expect(refusal { try WhiteBalanceSearch.confirm(filled) } == .tooBright)
    }

    @Test("gains stay within the camera's range, and the search ends when the range leaves nothing to change")
    func gainLimits() throws {
        var search = WhiteBalanceSearch(maxGain: 2)
        let atTheLimit = reading(150, 150, 125, at: WhiteBalanceGains(red: 1, green: 1, blue: 2))
        #expect(try search.take(atTheLimit) == .finish(atTheLimit))
        #expect(search.changes == 0)

        var other = WhiteBalanceSearch(maxGain: 2)
        let tinted = reading(200, 160, 150, at: WhiteBalanceGains(red: 1.9, green: 1, blue: 1.9))
        guard case .tryGains(let gains) = try other.take(tinted) else {
            Issue.record("It asked for no other gains")
            return
        }
        #expect([gains.red, gains.green, gains.blue].allSatisfy { (1...2).contains($0) })
    }

    /// Whatever is accepted leaves each channel at least half of the brightest one's light, and no gain is under 1.
    @Test("no accepted balance leaves a channel with less than half the light")
    func sweep() {
        var accepted = 0
        for red in stride(from: 0.05, through: 0.6, by: 0.05) {
            for green in stride(from: 0.05, through: 0.8, by: 0.15) {
                for blue in stride(from: 0.02, through: 0.35, by: 0.066) {
                    var camera = Camera(light: RgbSample(r: red, g: green, b: blue), flicker: [1, 0.4, 0.8])
                    guard let (found, changes) = try? camera.search() else { continue }
                    accepted += 1
                    #expect(changes <= 2)
                    #expect(leastLightShare(of: found) >= 0.5)
                    let gains = [found.gains.red, found.gains.green, found.gains.blue]
                    #expect(gains.allSatisfy { (1...4).contains($0) }, "\(gains)")
                }
            }
        }
        #expect(accepted > 100)
    }

    @Test(
        "the colour-cast factors bring red and blue light to the green light, above the black point",
        arguments: [(0.0, 0.0, 0.0), (0.02, 0.005, 0.04)])
    func chroma(black: (r: Double, g: Double, b: Double)) {
        let spot = RgbSample(r: 0.62, g: 0.55, b: 0.48)
        var processing = ProcessingParameters.identity
        processing.blackPointR = black.r
        processing.blackPointG = black.g
        processing.blackPointB = black.b
        processing.blackPointEnabled = true
        let offsets = RgbSample(r: black.r, g: black.g, b: black.b)
        let factors = WhiteBalanceSearch.chroma(for: spot, above: offsets)
        processing.wbChromaR = factors.r
        processing.wbChromaG = factors.g
        processing.wbChromaB = factors.b
        processing.wbChromaEnabled = true
        // What the shader makes of the spot, in linear light.
        let shader = ColorUniform(processing)
        let red = Float(CalibrationCompute.srgbToLinear(spot.r)) * shader.aR + shader.bR
        let green = Float(CalibrationCompute.srgbToLinear(spot.g)) * shader.aG + shader.bG
        let blue = Float(CalibrationCompute.srgbToLinear(spot.b)) * shader.aB + shader.bB
        #expect(factors.g == 1)
        #expect(abs(red - green) < 1e-6 && abs(blue - green) < 1e-6, "\(red) \(green) \(blue)")
        // With these factors the colour is grey, so its luma is the green value.
        let luma = WhiteLevelSearch.luma(of: spot, above: offsets, times: factors)
        #expect(abs(luma - CalibrationCompute.linearToSrgb(Double(green))) < 1e-6)
    }

    // MARK: White level

    @Test("the tallest peak of the smoothed histogram wins over a single tall count")
    func peak() throws {
        let broad = try #require(LumaPeak(histogram: histogram([199: 300, 200: 300, 201: 300, 100: 320])))
        #expect(broad.value == 200)
        #expect(abs(broad.share - 900.0 / 1220) < 1e-9)
        #expect(LumaPeak(histogram: histogram([255: 10]))?.value == 255)
        #expect(LumaPeak(histogram: histogram([:])) == nil)
    }

    private func level(_ frames: [[Int: Int]], shiftedBy shift: Double = 0) throws -> (level: Double, peak: Double) {
        var search = WhiteLevelSearch()
        let empty = [Int](repeating: 0, count: PatchStatistics.channelBins)
        for bins in frames {
            search.take(
                PatchStatistics(
                    bright: 0, dark: 0, coloured: 0, red: empty, green: empty, blue: empty, luma: histogram(bins)))
        }
        return try search.result(shiftedBy: shift)
    }

    @Test("the level lifts the highest peak of the frames to 200, at least 1 and at most 2")
    func levelFromPeaks() throws {
        func light(_ value: Double) -> Double { CalibrationCompute.srgbToLinear(value / 255) }
        let found = try level([[100: 50], [170: 50], [130: 50]])
        #expect(found.peak == 170.0 / 255)
        #expect(abs(found.level - light(200) / light(170)) < 1e-9)
        #expect(try level([[200: 50]]).level == 1)
        #expect(try level([[230: 50]]).level == 1)
        #expect(try level([[128: 50]]).level == 2)
        #expect(abs(try level([[170: 50]], shiftedBy: 10.0 / 255).peak - 180.0 / 255) < 1e-9)
    }

    /// The dark edge of a flickering lamp's band lies in the patch in the frame that happens to peak highest.
    @Test("a peak is judged by the clearest of the frames that are about as bright")
    func shareOfTheBrightestFrames() throws {
        let clear = [180: 50]
        let halfDark = [182: 34, 60: 33, 90: 33]
        for frames in [[clear, halfDark], [halfDark, clear]] {
            #expect(try level(frames).peak == 182.0 / 255)
        }
        // A clear peak of a much darker moment says nothing about the brightest one.
        #expect(refusal { _ = try level([[150: 50], halfDark]) } == .noClearPeak)
    }

    @Test("a low, a spread out or a missing peak is refused")
    func levelRefusals() {
        #expect(refusal { _ = try level([[127: 50]]) } == .tooDark)
        let spread = Dictionary(uniqueKeysWithValues: (130...250).map { ($0, 10) })
        #expect(refusal { _ = try level([spread]) } == .noClearPeak)
        #expect(refusal { _ = try level([[180: 39, 100: 31, 220: 30]]) } == .noClearPeak)
        #expect(refusal { _ = try level([[:]]) } != nil)
    }

    // MARK: Patch

    @Test(
        "the patch is 0.2 of each side, centred on the point and shifted inwards at the edges",
        arguments: [Size(width: 4032, height: 3024), Size(width: 1440, height: 1440), Size(width: 640, height: 480)])
    func region(size: Size) {
        let width = Int((Double(size.width) * 0.2).rounded())
        let height = Int((Double(size.height) * 0.2).rounded())
        let centre = CalibrationSample.region(around: CGPoint(x: 0.5, y: 0.5), in: size)
        #expect(centre.width == width && centre.height == height)
        #expect(abs(centre.x - (size.width - width) / 2) <= 1 && abs(centre.y - (size.height - height) / 2) <= 1)
        #expect(
            CalibrationSample.region(around: CGPoint(x: -3, y: 0), in: size)
                == Rect(x: 0, y: 0, width: width, height: height))
        #expect(
            CalibrationSample.region(around: CGPoint(x: 1, y: 7), in: size)
                == Rect(x: size.width - width, y: size.height - height, width: width, height: height))
    }
}
