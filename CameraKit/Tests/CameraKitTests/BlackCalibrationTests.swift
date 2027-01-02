import Foundation
import Testing

@testable import CameraKit

@Suite("Black calibration")
struct BlackCalibrationTests {
    /// Counts the pixels as the GPU kernel `blackStatistics` does.
    private func statistics(_ pixels: [(r: Int, g: Int, b: Int, count: Int)]) -> BlackStatistics {
        var counters = [Int](repeating: 0, count: BlackStatistics.counterCount)
        for pixel in pixels {
            let luma = Int(
                (0.299 * Double(pixel.r) + 0.587 * Double(pixel.g) + 0.114 * Double(pixel.b)).rounded())
            counters[luma] += pixel.count
            guard luma < BlackStatistics.colourRows else { continue }
            let row = BlackStatistics.bins + luma * 3 * BlackStatistics.bins
            counters[row + pixel.r] += pixel.count
            counters[row + BlackStatistics.bins + pixel.g] += pixel.count
            counters[row + 2 * BlackStatistics.bins + pixel.b] += pixel.count
        }
        return BlackStatistics(counters: counters)
    }

    private func grey(_ value: Int, _ count: Int) -> (r: Int, g: Int, b: Int, count: Int) {
        (value, value, value, count)
    }

    private func peak(_ value: Int, _ red: Int, _ green: Int, _ blue: Int) -> DarkPeak {
        DarkPeak(value: value, red: red, green: green, blue: blue)
    }

    private func grey(_ value: Int) -> DarkPeak { peak(value, value, value, value) }

    private func result(_ frames: [DarkPeak?]) -> Result<DarkPeak, BlackCalibrationRefusal> {
        var search = BlackSearch()
        for frame in frames { search.take(frame) }
        do {
            return .success(try search.result())
        } catch {
            return .failure(error as? BlackCalibrationRefusal ?? BlackCalibrationRefusal(code: .noNewPicture))
        }
    }

    private func refusal(_ frames: [DarkPeak?]) -> BlackCalibrationRefusal.Code? {
        if case .failure(let refusal) = result(frames) { return refusal.code }
        return nil
    }

    // MARK: One frame

    @Test("each colour's black is its own 95th percentile")
    func percentileOfEachColour() {
        #expect(statistics([(18, 20, 22, 100)]).darkPeak == peak(20, 18, 20, 22))
        #expect(statistics([grey(18, 96), grey(24, 4)]).darkPeak?.green == 18)
        #expect(statistics([grey(18, 94), grey(24, 6)]).darkPeak?.green == 24)
    }

    @Test("pixels of value 0 count")
    func zerosCount() {
        #expect(statistics([grey(0, 100)]).darkPeak == grey(0))
    }

    @Test("a dark peak holds at least 5% of the patch")
    func leastShare() {
        #expect(statistics([grey(10, 4), grey(150, 96)]).darkPeak == nil)
        #expect(statistics([grey(10, 6), grey(150, 94)]).darkPeak == grey(10))
    }

    @Test("a patch without pixels below 64 has no dark peak", arguments: [66, 70, 150])
    func noDarkPeak(value: Int) {
        #expect(statistics([grey(value, 100)]).darkPeak == nil)
    }

    // MARK: The frames of a window

    @Test("a dark peak in every frame gives the brightest frame")
    func brightestWhenAllHaveOne() {
        #expect(result([grey(10), grey(30), grey(20)]) == .success(grey(30)))
    }

    @Test("a dark peak in only some frames gives the darkest, if at least 3 have one")
    func darkestWhenSomeHaveOne() {
        #expect(result([grey(30), nil, grey(10), grey(20), nil]) == .success(grey(10)))
        #expect(refusal([grey(30), grey(10), nil]) == .tooBright)
        #expect(refusal([nil, nil]) == .tooBright)
    }

    @Test("a black above 64, or channels more than 30 apart, are refused")
    func refusals() {
        #expect(result([peak(40, 64, 40, 40)]) == .success(peak(40, 64, 40, 40)))
        #expect(refusal([peak(40, 65, 40, 40)]) == .tooBright)
        #expect(result([peak(20, 40, 10, 10)]) == .success(peak(20, 40, 10, 10)))
        #expect(refusal([peak(20, 41, 10, 10)]) == .coloured)
    }

    // MARK: Level, balance and the white factors

    private func processing(black: (Double, Double, Double)) -> ProcessingParameters {
        var processing = ProcessingParameters.identity
        (processing.blackPointR, processing.blackPointG, processing.blackPointB) = black
        processing.blackPointEnabled = true
        return processing
    }

    @Test("the black level is the smallest black, and the balance what each channel has above it")
    func levelAndBalance() {
        let processing = processing(black: (0.03, 0.01, 0.02))
        #expect(processing.blackLevel == 0.01)
        #expect(abs(processing.blackBalance.r - 0.02) < 1e-12)
        #expect(processing.blackBalance.g == 0)
        #expect(abs(processing.blackBalance.b - 0.01) < 1e-12)
    }

    @Test("the white factors follow the black, and return with it")
    func whiteFollowsBlack() {
        let spot = RgbSample(r: 0.55, g: 0.6, b: 0.5)
        let none = RgbSample(r: 0, g: 0, b: 0)
        let chroma = WhiteBalanceSearch.chroma(for: spot, above: none)
        let peak = WhiteLevelSearch.luma(of: spot, above: none, times: chroma)
        let patch = WhitePatch(spot: spot, peak: peak, black: none, chroma: chroma)

        let without = patch.applied(to: .identity)
        #expect(without.wbChromaR == chroma.r && without.wbChromaB == chroma.b)
        #expect(without.whitePointLevel == WhiteLevelSearch.level(lifting: peak))

        let black = processing(black: (0.02, 0.02, 0.02))
        let with = patch.applied(to: black)
        let expected = WhiteBalanceSearch.chroma(for: spot, above: black.effectiveBlack)
        #expect(with.wbChromaR == expected.r && with.wbChromaB == expected.b)
        #expect(with.whitePointLevel > without.whitePointLevel)

        var disabled = with
        disabled.blackPointEnabled = false
        let back = patch.applied(to: disabled)
        #expect(back.wbChromaR == without.wbChromaR && back.wbChromaB == without.wbChromaB)
        #expect(abs(back.whitePointLevel - without.whitePointLevel) < 1e-9)
    }

    @Test("a white factor that no longer follows the patch is left alone")
    func clearedFactorsStay() {
        let spot = RgbSample(r: 0.55, g: 0.6, b: 0.5)
        var patch = WhitePatch(
            spot: spot, peak: 0.55, black: RgbSample(r: 0, g: 0, b: 0), chroma: RgbSample(r: 1, g: 1, b: 1))
        patch.followsChroma = false
        patch.followsLevel = false
        let black = processing(black: (0.02, 0.02, 0.02))
        #expect(patch.applied(to: black) == black)
    }
}

/// What is set after a calibration, a clear and a reset, on an engine that is not open.
///
/// The engine reads and writes the app's stored processing parameters, so the suite takes the
/// camera lock and puts the stored value back.
@Suite("Calibration state", .serialized, .usesCamera)
struct CalibrationStateTests {
    private let none = RgbSample(r: 0, g: 0, b: 0)

    /// A patch of glass, and the parameters that a white calibration on it stores.
    private func white(spot: Double) -> (ProcessingParameters, WhitePatch) {
        let sample = RgbSample(r: spot, g: spot, b: spot)
        let chroma = WhiteBalanceSearch.chroma(for: sample, above: none)
        let peak = WhiteLevelSearch.luma(of: sample, above: none, times: chroma)
        var params = ProcessingParameters.identity
        params.whitePointEnabled = true
        params.whitePointLevel = WhiteLevelSearch.level(lifting: peak)
        params.whiteBalanceMarked = true
        params.whiteLevelMarked = true
        return (params, WhitePatch(spot: sample, peak: peak, black: none, chroma: chroma))
    }

    private func withStored(
        _ params: ProcessingParameters, _ patch: WhitePatch?,
        _ body: (CameraEngine) async throws -> Void
    ) async throws {
        let saved = SettingsPersistence.loadStoredProcessing()
        defer {
            SettingsPersistence.saveProcessing(saved?.parameters ?? .identity, whitePatch: saved?.whitePatch)
        }
        SettingsPersistence.saveProcessing(params, whitePatch: patch)
        try await body(CameraEngine(initialPhase: .active))
    }

    private func black(_ value: Double, over params: ProcessingParameters) -> ProcessingParameters {
        var next = params
        (next.blackPointR, next.blackPointG, next.blackPointB) = (value, value, value)
        next.blackPointEnabled = true
        next.blackLevelMarked = true
        next.blackBalanceMarked = true
        return next
    }

    @Test("the parameters and the white patch are stored and read as one value")
    func storedTogether() throws {
        let name = "CameraKitTests.CalibrationState.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let (params, patch) = white(spot: 0.6)

        SettingsPersistence.saveProcessing(params, whitePatch: patch, defaults: defaults)
        let stored = try #require(SettingsPersistence.loadStoredProcessing(defaults: defaults))
        #expect(stored.parameters == params && stored.whitePatch == patch)
        #expect(SettingsPersistence.loadProcessing(defaults: defaults) == params)

        SettingsPersistence.saveProcessing(params, defaults: defaults)
        #expect(SettingsPersistence.loadStoredProcessing(defaults: defaults)?.whitePatch == nil)
    }

    @Test("a black follows the stored patch after a relaunch")
    func patchSurvivesRelaunch() async throws {
        let (params, patch) = white(spot: 0.6)
        try await withStored(params, patch) { engine in
            await engine.setProcessingParams(black(0.02, over: params))
            let now = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(now.whitePointLevel > params.whitePointLevel)
            #expect(SettingsPersistence.loadStoredProcessing()?.whitePatch == patch)
        }
    }

    @Test("a white level of 1 stays set when a black changes it")
    func levelOfOneStaysSet() async throws {
        let (params, patch) = white(spot: 201.0 / 255)
        #expect(params.whitePointLevel == 1 && params.isWhiteLevelSet && params.isWhiteBalanceSet)
        try await withStored(params, patch) { engine in
            try await engine.enableWhitePoint()
            await engine.setProcessingParams(black(0.05, over: params))
            let now = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(now.whitePointLevel > 1 && now.isWhiteLevelSet)
        }
    }

    @Test("black does not bring back a white level of 1 that was cleared or reset", arguments: [true, false])
    func clearedLevelStaysOff(byReset: Bool) async throws {
        let (params, patch) = white(spot: 203.0 / 255)
        try await withStored(params, patch) { engine in
            if byReset {
                await engine.setProcessingParams(.identity)
            } else {
                try await engine.clearWhiteLevel()
            }
            let cleared = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(!cleared.isWhiteLevelSet)
            await engine.setProcessingParams(black(0.05, over: cleared))
            let now = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(now.whitePointLevel == 1 && !now.isWhiteLevelSet)
            #expect(SettingsPersistence.loadStoredProcessing()?.whitePatch?.followsLevel == false)
            await #expect(throws: EngineError.self) { try await engine.enableWhitePoint() }
        }
    }

    @Test("an all-zero black is set, can be enabled, and each half clears on its own")
    func zeroBlackIsSet() async throws {
        try await withStored(black(0, over: .identity), nil) { engine in
            await engine.disableBlackPoint()
            try await engine.enableBlackPoint()
            await engine.clearBlackLevel()
            var now = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(!now.isBlackLevelSet && now.isBlackBalanceSet && now.blackPointEnabled)
            await engine.clearBlackBalance()
            now = try #require(await engine.currentProcessingParametersSnapshot())
            #expect(!now.isBlackLevelSet && !now.isBlackBalanceSet && !now.blackPointEnabled)
            await #expect(throws: EngineError.self) { try await engine.enableBlackPoint() }
        }
    }
}
