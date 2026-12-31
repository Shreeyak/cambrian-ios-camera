import Testing

@testable import CameraKit

/// The choice of a capture format, without a camera.
@Suite("Capture format choice")
struct CaptureFormatTests {
    private static let photo = Size(width: 4032, height: 3024)
    private static let threeByFour = Size(width: 1920, height: 1440)
    private static let hd = Size(width: 1920, height: 1080)

    /// The iPad (A16)'s formats of the sizes the recorder uses, in the camera's order.
    private static let iPad = [
        CaptureFormat(size: hd, frameRates: [1...60], isBinned: false, isHDRCapable: false),
        CaptureFormat(size: hd, frameRates: [2...60], isBinned: true, isHDRCapable: false),
        CaptureFormat(size: hd, frameRates: [2...240], isBinned: true, isHDRCapable: false),
        CaptureFormat(size: threeByFour, frameRates: [1...60], isBinned: false, isHDRCapable: false),
        CaptureFormat(size: threeByFour, frameRates: [2...60], isBinned: true, isHDRCapable: false),
        CaptureFormat(size: photo, frameRates: [1...30], isBinned: false, isHDRCapable: true),
    ]

    @Test(
        "each preference opens its kind of format",
        arguments: [
            (hd, 30, BinningPreference.automatic, 0), (hd, 120, .automatic, 2), (hd, 240, .automatic, 2),
            (hd, 30, .unbinned, 0), (hd, 30, .binned, 1), (hd, 240, .binned, 2),
            (threeByFour, 10, .automatic, 3), (threeByFour, 10, .unbinned, 3), (threeByFour, 10, .binned, 4),
            (photo, 5, .automatic, 5), (photo, 5, .unbinned, 5),
        ])
    func choice(size: Size, fps: Int, binning: BinningPreference, index: Int) throws {
        #expect(try CaptureFormatChoice.index(in: Self.iPad, size: size, fps: fps, binning: binning) == index)
    }

    @Test(
        "without a size, the largest 4:3 one of the preferred kind is opened",
        arguments: [(BinningPreference.automatic, 5), (.unbinned, 5), (.binned, 4)])
    func largestSize(binning: BinningPreference, index: Int) throws {
        #expect(try CaptureFormatChoice.index(in: Self.iPad, size: nil, fps: 30, binning: binning) == index)
    }

    @Test("a format without HDR is preferred over an earlier one with it")
    func avoidsHDR() throws {
        let formats = [true, false, false].map {
            CaptureFormat(size: Self.hd, frameRates: [1...60], isBinned: false, isHDRCapable: $0)
        }
        #expect(try CaptureFormatChoice.index(in: formats, size: Self.hd, fps: 30, binning: .automatic) == 1)
    }

    @Test(
        "what the camera does not have is refused, and the error names what it has",
        arguments: [
            (hd, 120, BinningPreference.unbinned, ["120 fps", "1920x1080", "an unbinned format", ": 1-60"]),
            (hd, 1, .binned, ["1 fps", "a binned format", ": 2-60, 2-240"]),
            (threeByFour, 120, .automatic, ["120 fps", "1920x1440", ": 1-60, 2-60"]),
            (photo, 30, .binned, ["4032x3024", "a binned format", ": none"]),
            (Size(width: 640, height: 480), 30, .automatic, ["640x480", "4032x3024, 1920x1440, 1920x1080"]),
        ])
    func refusal(size: Size, fps: Int, binning: BinningPreference, parts: [String]) {
        do {
            _ = try CaptureFormatChoice.index(in: Self.iPad, size: size, fps: fps, binning: binning)
            Issue.record("accepted")
        } catch EngineError.settingsConflict(let reason) {
            for part in parts { #expect(reason.contains(part), "\(reason)") }
        } catch {
            Issue.record("threw \(error)")
        }
    }

    @Test("a size without a frame rate that fits is refused, not swapped for a smaller one")
    func keepsTheSize() {
        #expect(throws: EngineError.self) {
            try CaptureFormatChoice.index(in: Self.iPad, size: nil, fps: 60, binning: .automatic)
        }
        #expect(throws: EngineError.self) {
            try CaptureFormatChoice.index(in: [], size: nil, fps: 30, binning: .automatic)
        }
    }

    @Test("the capabilities list the rates of each kind")
    func frameRateRanges() {
        let small = CaptureFormat(
            size: Size(width: 352, height: 288), frameRates: [1...60], isBinned: true, isHDRCapable: false)
        // The camera lists a size once more for each of its other properties.
        let ranges = CaptureFormatChoice.frameRateRanges(of: Self.iPad + [small] + Self.iPad)
        #expect(
            ranges == [
                FrameRateRange(size: Self.photo, minFps: 1, maxFps: 30),
                FrameRateRange(size: Self.threeByFour, minFps: 1, maxFps: 60),
                FrameRateRange(size: Self.threeByFour, minFps: 2, maxFps: 60, isBinned: true),
                FrameRateRange(size: Self.hd, minFps: 2, maxFps: 240, isBinned: true),
                FrameRateRange(size: Self.hd, minFps: 1, maxFps: 60),
                FrameRateRange(size: Self.hd, minFps: 2, maxFps: 60, isBinned: true),
            ])
        #expect(CaptureFormatChoice.sizes(of: Self.iPad + [small]) == [Self.photo, Self.threeByFour, Self.hd])
    }
}
