import Testing

@testable import CameraKit

/// When the slow-camera warning fires, without a camera.
@Suite("Frame rate monitor")
struct FrameRateMonitorTests {
    private static let rates = [5, 10, 15, 30, 60, 120, 240]

    /// The seconds at which the warning fires, for frames at `delivered` per second of an `expected` rate.
    private func warnings(
        _ monitor: inout FrameRateMonitor, from start: Double = 0, seconds: Double, delivered: Double, expected: Double
    ) -> [Double] {
        var times: [Double] = []
        for frame in 0...Int(seconds * delivered) {
            let time = start + Double(frame) / delivered
            // Whole milliseconds, as the clock gives them.
            if monitor.takeFrame(atMs: 1 + UInt64(time * 1000), expected: expected) != nil { times.append(time) }
        }
        return times
    }

    @Test("a camera that keeps its frame rate gives no warning", arguments: rates)
    func fullRate(fps: Int) {
        var monitor = FrameRateMonitor()
        #expect(warnings(&monitor, seconds: 60, delivered: Double(fps), expected: Double(fps)).isEmpty)
    }

    @Test("one frame in ten missing is no warning, and four in ten are", arguments: rates)
    func missingFrames(fps: Int) throws {
        let expected = Double(fps)
        var monitor = FrameRateMonitor()
        #expect(warnings(&monitor, seconds: 60, delivered: 0.9 * expected, expected: expected).isEmpty)

        monitor = FrameRateMonitor()
        let times = warnings(&monitor, seconds: 60, delivered: 0.6 * expected, expected: expected)
        // Three windows of 1 s, or of ten frames at the expected rate.
        let window = max(1, 10 / expected)
        let first = try #require(times.first)
        #expect((3 * window...3 * window + 5 / expected).contains(first), "\(first) s")
    }

    @Test("a warning takes three slow windows in a row, and names both rates")
    func streak() {
        // Two slow windows, two at the full rate, and two slow ones. Each part begins with a window of 1 s.
        var monitor = FrameRateMonitor()
        #expect(warnings(&monitor, seconds: 2, delivered: 60, expected: 120).isEmpty)
        #expect(warnings(&monitor, from: 2.01, seconds: 2, delivered: 120, expected: 120).isEmpty)
        #expect(warnings(&monitor, from: 4.02, seconds: 2.2, delivered: 60, expected: 120).isEmpty)

        monitor = FrameRateMonitor()
        var shortfall: FrameRateMonitor.Shortfall?
        for frame in 0...6 where shortfall == nil {
            shortfall = monitor.takeFrame(atMs: UInt64(frame) * 500, expected: 30)
        }
        #expect(shortfall == .init(delivered: 2, expected: 30))
        #expect(shortfall?.message == "2.0 of 30.0 fps")
    }

    @Test("one pause, as when the app is in the background, is no warning")
    func pause() {
        var monitor = FrameRateMonitor()
        #expect(warnings(&monitor, seconds: 3, delivered: 30, expected: 30).isEmpty)
        #expect(warnings(&monitor, from: 600, seconds: 10, delivered: 30, expected: 30).isEmpty)
    }

    @Test("a manual exposure longer than a frame lowers the expected rate")
    func expectedRate() {
        #expect(FrameRateMonitor.expectedRate(fps: 5, exposureNs: nil) == 5)
        #expect(FrameRateMonitor.expectedRate(fps: 240, exposureNs: nil) == 240)
        #expect(FrameRateMonitor.expectedRate(fps: 120, exposureNs: 1_000_000) == 120)
        #expect(FrameRateMonitor.expectedRate(fps: 30, exposureNs: 100_000_000) == 10)
        #expect(FrameRateMonitor.expectedRate(fps: 30, exposureNs: 0) == 30)
    }
}
