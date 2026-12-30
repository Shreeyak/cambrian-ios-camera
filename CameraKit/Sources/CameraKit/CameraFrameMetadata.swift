import CoreMedia
import Foundation
import FrameTransport
import ImageIO

/// The camera's per-frame metadata, carried on every delivered ``Frame``.
///
/// Carries the **typed decision signals** a consumer branches on — convergence
/// state derived from the real device (`DeviceStateSnapshot` / KVO), never a
/// zero-valued placeholder — and the camera's values, so that a recording can
/// show that its settings stayed locked. Heavyweight debug detail (grade params)
/// is NOT here — it rides the low-rate `frameResultStream()` JSON payload
/// (`FrameResult.diagnosticsJSON`). Rule (frame-metadata-signals): anything a
/// consumer makes a control decision on is a typed member here.
///
/// The camera's values come from three places with different meanings:
/// - ``exposure`` and ``SystemProcessing/temporalNoiseReductionStrength`` were written on the
///   frame's own buffer.
/// - ``SystemProcessing/firstFrameEntries`` comes from the first frame that carried the camera's
///   dictionary after the pipeline was configured. A later frame holds it even when that frame
///   has no dictionary. The system's gains are not among its entries, because ``exposure`` has
///   this frame's in ``FrameExposure/gain``.
/// - ``device`` is the newest reading of the camera device when the frame arrived.
///
/// Consumers downcast `Frame.metadata` to this type at the camera-source
/// boundary, then read `settled` (and/or the per-axis states) to gate decisions
/// such as a first-writer-wins mosaic seed.
///
/// The stored size is 24 bytes, which Swift keeps inside `any FrameMetadata`
/// without a heap allocation. A larger value would cost one per frame.
public struct CameraFrameMetadata: FrameMetadata, Hashable {
    /// `true` iff all three axes have converged.
    ///
    /// `AE converged && WB settled && focus converged`. A single Bool would hide
    /// which axis is unconverged, so the per-axis fields below are also exposed
    /// for finer gating.
    public let settled: Bool
    public let focusState: FocusState
    public let wbState: WhiteBalanceState
    public let exposureState: ExposureState

    // `exposure` packed to stay within 24 bytes. A duration of 0 means no exposure, a gain of 0 means no gain.
    private let exposureDurationNs: UInt32
    private let exposureGain: Float
    private let exposureExifISO: Float
    private let shared: FrameValues?

    /// The exposure this very frame was captured with, or `nil` if its buffer did not carry it.
    ///
    /// Never filled in from the device: the device's present values are in ``device``.
    public var exposure: FrameExposure? {
        guard exposureDurationNs != 0 else { return nil }
        return FrameExposure(
            durationNs: Int64(exposureDurationNs), gain: exposureGain == 0 ? nil : exposureGain,
            exifISO: exposureExifISO)
    }

    /// The newest reading of the camera device when this frame arrived, or `nil` before the first one.
    ///
    /// Not measured for this frame; see ``DeviceReading``.
    public var device: DeviceReading? { shared?.report?.reading }

    /// What the system says it did to the frames, or `nil` until a buffer has carried its dictionary.
    ///
    /// Only the noise-reduction strength is read from this frame, and it is `nil` on a frame that
    /// does not say. ``SystemProcessing/firstFrameEntries`` comes from the first frame that carried
    /// the dictionary after the pipeline was configured, which can be an earlier frame.
    public var systemProcessing: SystemProcessing? { shared?.systemProcessing }

    /// Designated init.
    ///
    /// `settled` is computed as the conjunction of the three axes; it is never set
    /// independently. Defaults are `.unknown` (pre-snapshot fail-safe:
    /// `settled == false`, so an unconverged-or-unknown frame never seeds).
    public init(
        focusState: FocusState = .unknown,
        wbState: WhiteBalanceState = .unknown,
        exposureState: ExposureState = .unknown,
        exposure: FrameExposure? = nil,
        device: DeviceReading? = nil,
        systemProcessing: SystemProcessing? = nil
    ) {
        let report = device.map {
            DeviceReport(reading: $0, focusState: focusState, wbState: wbState, exposureState: exposureState)
        }
        self.init(
            focusState: focusState, wbState: wbState, exposureState: exposureState, exposure: exposure,
            shared: FrameValues(report: report, systemProcessing: systemProcessing))
    }

    /// The metadata of a frame that arrived when `report` was the device's newest.
    init(exposure: FrameExposure?, report: DeviceReport?) {
        self.init(exposure: exposure, values: FrameValues(report: report, systemProcessing: nil))
    }

    /// Allocates nothing: the delivery queue's path (ADR-02).
    init(exposure: FrameExposure?, values: FrameValues?) {
        self.init(
            focusState: values?.report?.focusState ?? .unknown, wbState: values?.report?.wbState ?? .unknown,
            exposureState: values?.report?.exposureState ?? .unknown, exposure: exposure, shared: values)
    }

    private init(
        focusState: FocusState, wbState: WhiteBalanceState, exposureState: ExposureState, exposure: FrameExposure?,
        shared: FrameValues?
    ) {
        self.focusState = focusState
        self.wbState = wbState
        self.exposureState = exposureState
        self.settled =
            focusState == .converged && wbState == .settled && exposureState == .converged
        // 4.29 s fits, and iOS cameras expose for 1 s at most.
        self.exposureDurationNs = UInt32(clamping: exposure?.durationNs ?? 0)
        self.exposureGain = exposure?.gain ?? 0
        self.exposureExifISO = exposure?.exifISO ?? 0
        self.shared = shared
    }
}

/// What consecutive frames have in common, held by one reference so that the metadata stays 24 bytes.
final class FrameValues: Sendable, Hashable {
    let report: DeviceReport?
    let systemProcessing: SystemProcessing?

    /// `nil` if there is nothing to hold.
    init?(report: DeviceReport?, systemProcessing: SystemProcessing?) {
        guard report != nil || systemProcessing != nil else { return nil }
        self.report = report
        self.systemProcessing = systemProcessing
    }

    static func == (a: FrameValues, b: FrameValues) -> Bool {
        a === b || (a.report == b.report && a.systemProcessing == b.systemProcessing)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(report)
        hasher.combine(systemProcessing?.temporalNoiseReductionStrength)
    }
}

/// Builds each frame's ``FrameValues``, making a new one only when a value changes.
///
/// One per `MetalPipeline`, and `open`, a resolution change and a crop change each make a new
/// pipeline, so the whole dictionary is read again after each of them. Delivery queue only.
struct FrameValuesCache {
    private var values: FrameValues?
    private var firstFrameEntries: [String: SystemProcessingValue]?

    mutating func values(report: DeviceReport?, attachment: SensorAttachment?) -> FrameValues? {
        if firstFrameEntries == nil { firstFrameEntries = attachment?.processingEntries }
        let strength = attachment?.temporalNoiseReductionStrength
        let hasProcessing = firstFrameEntries != nil
        if let values, values.report === report, (values.systemProcessing != nil) == hasProcessing,
            values.systemProcessing?.temporalNoiseReductionStrength == strength
        {
            return values
        }
        values = FrameValues(
            report: report,
            systemProcessing: firstFrameEntries.map {
                SystemProcessing(temporalNoiseReductionStrength: strength, firstFrameEntries: $0)
            })
        return values
    }
}

/// The exposure one frame was captured with, as the camera wrote it on that frame's buffer.
public struct FrameExposure: Sendable, Hashable {
    /// How long the sensor collected light, in nanoseconds.
    public let durationNs: Int64
    /// How much the signal was amplified, as a multiple of the camera's lowest ISO, or `nil` if not on the buffer.
    ///
    /// Times the active format's lowest ISO this is the frame's exact ISO, so it shows a change that ``exifISO``
    /// rounds away.
    public let gain: Float?
    /// The ISO in the buffer's Exif record, which is rounded to photography's standard steps: 720 becomes 640.
    public let exifISO: Float

    public init(durationNs: Int64, gain: Float?, exifISO: Float) {
        self.durationNs = durationNs
        self.gain = gain
        self.exifISO = exifISO
    }
}

extension FrameExposure {
    /// Reads the attachments of the sample buffer and its pixel buffer; `nil` unless they hold time and ISO.
    init?(sampleBuffer: CMSampleBuffer) {
        self.init(sampleBuffer: sampleBuffer, sensor: SensorAttachment(sampleBuffer: sampleBuffer))
    }

    /// The same, with the pixel buffer's dictionary already fetched.
    ///
    /// Apple documents neither attachment for `AVCaptureVideoDataOutput`. An iPad (A16) with system 27.2.1 writes
    /// both, and a frame without them is not an error. The Exif record rounds the exposure
    /// time as well (4.086 ms becomes 1/245 s), so the pixel buffer's time is used where there is one.
    init?(sampleBuffer: CMSampleBuffer, sensor: SensorAttachment?) {
        guard
            let exif = SensorAttachment(
                CMGetAttachment(sampleBuffer, key: kCGImagePropertyExifDictionary, attachmentModeOut: nil)),
            let exifISO = exif.firstNumber(kCGImagePropertyExifISOSpeedRatings)
        else { return nil }
        guard let seconds = sensor?.number(SensorKey.exposureTime) ?? exif.number(kCGImagePropertyExifExposureTime),
            seconds > 0, seconds < 4
        else { return nil }

        // Three amplifiers in 256ths, and a factor that the last one includes but ISO does not. Checked against
        // `AVCaptureDevice.iso` at 18.35, 399.88 and 720.0.
        var gain: Double?
        if let sensor, let analog = sensor.number(SensorKey.analogGain),
            let digital = sensor.number(SensorKey.digitalGain), let processor = sensor.number(SensorKey.processorGain),
            let expansion = sensor.number(SensorKey.processorGainExpansion), expansion > 0
        {
            gain = analog * digital * processor / (256 * 256 * 256) / expansion
        }
        self.init(durationNs: Int64((seconds * 1e9).rounded()), gain: gain.map(Float.init), exifISO: Float(exifISO))
    }

    // Made once, not per frame. `CFString` is not `Sendable`, but these are immutable.
    private enum SensorKey {
        nonisolated(unsafe) static let exposureTime = "ExposureTime" as CFString
        nonisolated(unsafe) static let analogGain = "AGC" as CFString
        nonisolated(unsafe) static let digitalGain = "sensorDGain" as CFString
        nonisolated(unsafe) static let processorGain = "ispDGain" as CFString
        nonisolated(unsafe) static let processorGainExpansion = "ispDGainRangeExpansionFactor" as CFString
    }
}

/// What the camera device last reported about itself.
///
/// These are the device's values, not measurements of a frame. CameraKit takes a new reading when the device
/// announces a change, and at least every 10th frame, so ``reportedNs`` shows that the values were confirmed again
/// throughout a recording. Around a change, a frame can carry the reading from the other side of it.
public struct DeviceReading: Sendable, Hashable {
    /// When CameraKit read these values, in nanoseconds on the host clock, the one `Frame.timestampNs` is on.
    public let reportedNs: Int64
    public let exposureDurationNs: Int64
    public let iso: Float
    /// 0 is the nearest focus and 1 the farthest; it has no unit of length.
    public let lensPosition: Float
    public let whiteBalanceGains: WhiteBalanceGains
    /// Whether the exposure time and ISO are fixed, at given values or as they were.
    public let isExposureLocked: Bool
    public let isFocusLocked: Bool
    public let isWhiteBalanceLocked: Bool

    public init(
        reportedNs: Int64, exposureDurationNs: Int64, iso: Float, lensPosition: Float,
        whiteBalanceGains: WhiteBalanceGains, isExposureLocked: Bool, isFocusLocked: Bool, isWhiteBalanceLocked: Bool
    ) {
        self.reportedNs = reportedNs
        self.exposureDurationNs = exposureDurationNs
        self.iso = iso
        self.lensPosition = lensPosition
        self.whiteBalanceGains = whiteBalanceGains
        self.isExposureLocked = isExposureLocked
        self.isFocusLocked = isFocusLocked
        self.isWhiteBalanceLocked = isWhiteBalanceLocked
    }
}

/// One device report, allocated when the device is read and shared by every frame until the next reading.
final class DeviceReport: Sendable, Hashable {
    let reading: DeviceReading
    let focusState: FocusState
    let wbState: WhiteBalanceState
    let exposureState: ExposureState

    init(
        reading: DeviceReading, focusState: FocusState, wbState: WhiteBalanceState, exposureState: ExposureState
    ) {
        self.reading = reading
        self.focusState = focusState
        self.wbState = wbState
        self.exposureState = exposureState
    }

    /// The `isAdjusting*` flags are the honest signal of convergence.
    ///
    /// A locked/manual axis is not adjusting, so it reports `.converged`/`.settled` — correct, because a locked
    /// camera IS stable.
    convenience init(_ snapshot: DeviceStateSnapshot) {
        self.init(
            reading: DeviceReading(
                reportedNs: snapshot.readNs, exposureDurationNs: snapshot.exposureDurationNs, iso: snapshot.iso,
                lensPosition: snapshot.lensPosition, whiteBalanceGains: snapshot.whiteBalanceGains,
                isExposureLocked: snapshot.isExposureLocked, isFocusLocked: snapshot.isFocusLocked,
                isWhiteBalanceLocked: snapshot.isWhiteBalanceLocked),
            focusState: snapshot.isAdjustingFocus ? .adjusting : .converged,
            wbState: snapshot.isAdjustingWhiteBalance ? .adjusting : .settled,
            exposureState: snapshot.isAdjustingExposure ? .adjusting : .converged)
    }

    static func == (a: DeviceReport, b: DeviceReport) -> Bool {
        a === b
            || (a.reading == b.reading && a.focusState == b.focusState && a.wbState == b.wbState
                && a.exposureState == b.exposureState)
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(reading)
    }
}

/// Lens convergence state for the frame.
public enum FocusState: String, Sendable, Hashable {
    /// Lens is locked or has finished adjusting.
    case converged
    /// Mid-autofocus — the lens is still moving.
    case adjusting
    /// No device snapshot was available when the frame was built.
    case unknown
}

/// White-balance convergence state for the frame.
public enum WhiteBalanceState: String, Sendable, Hashable {
    /// White balance has settled (locked, manual, or finished adjusting).
    case settled
    /// White balance is still adjusting.
    case adjusting
    /// No device snapshot was available when the frame was built.
    case unknown
}

/// Auto-exposure convergence state for the frame.
public enum ExposureState: String, Sendable, Hashable {
    /// Exposure is locked or has finished converging.
    case converged
    /// Auto-exposure is still searching.
    case adjusting
    /// No device snapshot was available when the frame was built.
    case unknown
}
