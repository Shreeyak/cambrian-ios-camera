import CoreMedia

extension CMTime {
    /// The time in nanoseconds as an `Int64`, or `nil` when the value is
    /// non-finite (invalid, indefinite, or infinite).
    ///
    /// `CMTimeGetSeconds` returns `NaN` or `±infinity` for non-numeric times —
    /// for example `activeFormat.maxExposureDuration` can read non-finite in some
    /// launch contexts where the format is not fully materialized (notably under
    /// `xcodebuild test`). The `Int64(_:)` initializer **traps** on a non-finite
    /// `Double` ("Double value cannot be converted to Int64 because it is either
    /// infinite or NaN"), so callers that build integer-nanosecond ranges must go
    /// through this guard and substitute a safe bound when it returns `nil`.
    var finiteNanoseconds: Int64? {
        let seconds = CMTimeGetSeconds(self)
        guard seconds.isFinite else { return nil }
        return Int64(seconds * 1_000_000_000)
    }

    /// A frame's capture time in whole nanoseconds, or 0 for a time that is not a number.
    ///
    /// Integer arithmetic throughout, so a timestamp that AVFoundation gives in nanoseconds arrives unchanged.
    /// Every capture time that is delivered or compared goes through here: `Frame.timestampNs`, and the natural
    /// tap's time against the one a calibration waits for.
    var timestampNanoseconds: Int64 {
        guard isNumeric else { return 0 }
        return CMTimeConvertScale(self, timescale: 1_000_000_000, method: .roundTowardZero).value
    }
}
