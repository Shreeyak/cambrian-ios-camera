import Foundation

/// Tells whether the camera delivers clearly fewer frames than it should at the chosen frame rate.
///
/// It counts the frames of one window after another. A window lasts 1 s, or ten frames if that is longer, so that one
/// late frame does not decide it at a low rate. After three slow windows in a row it reports, and then counts anew.
struct FrameRateMonitor: Sendable {
    /// What was delivered in the last of the slow windows.
    struct Shortfall: Sendable, Hashable {
        /// Frames per second that arrived.
        let delivered: Double
        /// Frames per second that should have arrived.
        let expected: Double

        var message: String { String(format: "%.1f of %.1f fps", delivered, expected) }
    }

    private static let leastWindowMs = 1000.0
    private static let leastWindowFrames = 10.0

    private var windowStartMs: UInt64?
    private var frames = 0
    private var slowWindows = 0

    /// The frames per second that a camera locked to `fps` delivers with this manual exposure time.
    ///
    /// A frame cannot expose for longer than it lasts, so a longer exposure lowers the rate.
    ///
    /// - Parameter exposureNs: `nil` in automatic exposure, which never lowers the locked rate.
    static func expectedRate(fps: Int, exposureNs: Int64?) -> Double {
        guard let exposureNs, exposureNs > 0 else { return Double(fps) }
        return min(Double(fps), 1_000_000_000 / Double(exposureNs))
    }

    /// Takes a frame that arrived at `nowMs`, and returns a shortfall when this frame completes the third slow window.
    mutating func takeFrame(atMs nowMs: UInt64, expected: Double) -> Shortfall? {
        guard let start = windowStartMs, nowMs >= start, expected > 0 else {
            windowStartMs = nowMs
            frames = 0
            return nil
        }
        frames += 1
        let elapsedMs = Double(nowMs - start)
        guard elapsedMs >= max(Self.leastWindowMs, Self.leastWindowFrames * 1000 / expected) else { return nil }

        let delivered = Double(frames) * 1000 / elapsedMs
        windowStartMs = nowMs
        frames = 0
        guard delivered < expected * Constants.fpsDegradedFraction else {
            slowWindows = 0
            return nil
        }
        slowWindows += 1
        guard slowWindows >= Constants.fpsDegradedStreakCount else { return nil }
        slowWindows = 0
        return Shortfall(delivered: delivered, expected: expected)
    }
}
