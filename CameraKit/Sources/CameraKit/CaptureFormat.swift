import Foundation

/// What the choice of a capture format depends on, for one of the camera's full-range 420f formats.
struct CaptureFormat: Sendable, Hashable {
    let size: Size
    /// The frame rates it runs, in whole frames per second.
    let frameRates: [ClosedRange<Int>]
    /// Whether it joins neighbouring photosites of the sensor into one pixel.
    let isBinned: Bool
    let isHDRCapable: Bool

    func runs(_ fps: Int) -> Bool { frameRates.contains { $0.contains(fps) } }
}

/// The choice of a capture format, without a camera.
///
/// `formats` is always the camera's full-range 420f formats, in the camera's order.
enum CaptureFormatChoice {
    /// The index of the format to open.
    ///
    /// The size does not depend on the frame rate: a size that cannot run at `fps` is refused and never swapped for
    /// another. Of several formats that fit, the first one that cannot do HDR is chosen, and otherwise the first.
    ///
    /// - Parameters:
    ///   - size: `nil` is the largest 4:3 size that has a format allowed by `binning`.
    ///   - binning: Which formats are allowed.
    /// - Throws: `EngineError.noSupportedFormat` without any format; `EngineError.settingsConflict` naming what the
    ///   camera has instead when no format fits.
    static func index(
        in formats: [CaptureFormat], size: Size?, fps: Int, binning: BinningPreference
    ) throws -> Int {
        guard !formats.isEmpty else {
            throw EngineError.noSupportedFormat(reason: "device exposes no full-range 420f capture format")
        }
        if let size, !formats.contains(where: { $0.size == size }) {
            throw EngineError.settingsConflict(
                reason: "requested capture resolution \(size.width)x\(size.height) is not a supported format; "
                    + "supported: "
                    + sizes(of: formats).map { "\($0.width)x\($0.height)" }.joined(separator: ", "))
        }
        let allowed = formats.filter { binning.allows($0) }
        let size = size ?? largestFourThreeSize(of: allowed.isEmpty ? formats : allowed)
        let fitting = formats.indices.filter {
            formats[$0].size == size && binning.allows(formats[$0]) && formats[$0].runs(fps)
        }
        guard let chosen = fitting.first(where: { !formats[$0].isHDRCapable }) ?? fitting.first else {
            let kind =
                switch binning {
                case .automatic: ""
                case .binned: " in a binned format"
                case .unbinned: " in an unbinned format"
                }
            throw EngineError.settingsConflict(
                reason: "requested frame rate \(fps) fps is not supported at \(size.width)x\(size.height)\(kind); "
                    + "supported\(kind): " + rateDescription(of: allowed.filter { $0.size == size }))
        }
        return chosen
    }

    /// Unique sizes of at least 640x480, the largest first.
    static func sizes(of formats: [CaptureFormat]) -> [Size] {
        var seen: Set<Size> = []
        return formats.map(\.size)
            .filter { $0.width >= 640 && $0.height >= 480 && seen.insert($0).inserted }
            .sorted { $0.width * $0.height > $1.width * $1.height }
    }

    /// The size to open without a request: the largest 4:3 one, otherwise the largest.
    static func largestFourThreeSize(of formats: [CaptureFormat]) -> Size {
        let sizes = sizes(of: formats)
        return sizes.first { $0.width * 3 == $0.height * 4 } ?? sizes.first
            ?? Size(width: Constants.captureFallbackWidthPx, height: Constants.captureFallbackHeightPx)
    }

    /// What `SessionCapabilities.supportedFrameRates` reports: each combination of a size, a range and a kind of
    /// format once.
    ///
    /// The largest size comes first, then the highest rate, then the unbinned format.
    static func frameRateRanges(of formats: [CaptureFormat]) -> [FrameRateRange] {
        var seen: Set<FrameRateRange> = []
        return
            formats
            .filter { $0.size.width >= 640 && $0.size.height >= 480 }
            .flatMap { format in
                format.frameRates.map {
                    FrameRateRange(
                        size: format.size, minFps: $0.lowerBound, maxFps: $0.upperBound, isBinned: format.isBinned)
                }
            }
            .filter { seen.insert($0).inserted }
            .sorted { first, second in
                let areas = (first.size.width * first.size.height, second.size.width * second.size.height)
                if areas.0 != areas.1 { return areas.0 > areas.1 }
                if first.maxFps != second.maxFps { return first.maxFps > second.maxFps }
                return !first.isBinned && second.isBinned
            }
    }

    /// The ranges of frame rates for an error message, such as "1-60, 2-240", or "none".
    private static func rateDescription(of formats: [CaptureFormat]) -> String {
        var seen: Set<ClosedRange<Int>> = []
        let ranges = formats.flatMap(\.frameRates).filter { seen.insert($0).inserted }
        return ranges.isEmpty ? "none" : ranges.map { "\($0.lowerBound)-\($0.upperBound)" }.joined(separator: ", ")
    }
}

extension BinningPreference {
    func allows(_ format: CaptureFormat) -> Bool {
        switch self {
        case .automatic: true
        case .binned: format.isBinned
        case .unbinned: !format.isBinned
        }
    }
}
