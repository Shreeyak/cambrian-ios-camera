import CoreMedia
import Foundation

/// What the camera system says it did to the frames, so that a recording can state it.
///
/// Only ``temporalNoiseReductionStrength`` is read from each frame; ``firstFrameEntries`` is read
/// once per configuration. The system's gains are left out of the entries, because
/// ``FrameExposure/gain`` has each frame's. Apple documents none of this. It comes from the metadata dictionary that the camera attaches
/// to each frame's pixel buffer, and another device or system version may write other keys.
public struct SystemProcessing: Sendable, Hashable, Codable {
    /// The strength of temporal noise reduction on this very frame, or `nil` if the frame did not carry it.
    public let temporalNoiseReductionStrength: Int?
    /// The other entries whose key contains Noise, Temporal, HDR, Binning, Sharp or Tone, and not Gain.
    ///
    /// Read once, from the first frame that carried the dictionary after `open`, a resolution change
    /// or a crop change, and held on later frames, those without a dictionary included. An entry that
    /// follows the scene has moved on since. ``FrameExposure/gain`` has each frame's gain.
    public let firstFrameEntries: [String: SystemProcessingValue]

    public init(temporalNoiseReductionStrength: Int?, firstFrameEntries: [String: SystemProcessingValue]) {
        self.temporalNoiseReductionStrength = temporalNoiseReductionStrength
        self.firstFrameEntries = firstFrameEntries
    }
}

/// One entry of the camera's metadata dictionary; encodes as a plain number or string.
public enum SystemProcessingValue: Sendable, Hashable, Codable {
    case number(Double)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let number): try container.encode(number)
        case .string(let string): try container.encode(string)
        }
    }
}

extension SystemProcessing {
    static let strengthKey = "TemporalNoiseReductionBand0Strength"
    private static let keyParts = ["Noise", "Temporal", "HDR", "Binning", "Sharp", "Tone"]

    /// The entries about processing, without the strength, which is read frame by frame.
    ///
    /// Nested values are left out, as are numbers that JSON cannot hold.
    static func entries(in metadata: [String: Any]) -> [String: SystemProcessingValue] {
        var entries: [String: SystemProcessingValue] = [:]
        for (key, value) in metadata
        where key != strengthKey && !key.contains("Gain") && keyParts.contains(where: key.contains) {
            if let number = value as? NSNumber, number.doubleValue.isFinite {
                entries[key] = .number(number.doubleValue)
            } else if let string = value as? String {
                entries[key] = .string(string)
            }
        }
        return entries
    }
}

/// The camera's metadata dictionary on one frame's pixel buffer.
///
/// Looks numbers up in place: bridging to a Swift dictionary would copy every entry on every frame.
struct SensorAttachment {
    // Made once, not per frame. `CFString` is not `Sendable`, but these are immutable.
    private nonisolated(unsafe) static let dictionaryKey = "MetadataDictionary" as CFString
    private nonisolated(unsafe) static let strengthKey = SystemProcessing.strengthKey as CFString

    private let dictionary: CFDictionary

    init?(_ value: CFTypeRef?) {
        guard let value, CFGetTypeID(value) == CFDictionaryGetTypeID() else { return nil }
        dictionary = unsafeDowncast(value, to: CFDictionary.self)
    }

    init?(sampleBuffer: CMSampleBuffer) {
        guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return nil }
        self.init(CVBufferCopyAttachment(pixels, Self.dictionaryKey, nil))
    }

    private func value(_ key: CFString) -> AnyObject? {
        CFDictionaryGetValue(dictionary, Unmanaged.passUnretained(key).toOpaque())
            .map { Unmanaged<AnyObject>.fromOpaque($0).takeUnretainedValue() }
    }

    func number(_ key: CFString) -> Double? { (value(key) as? NSNumber)?.doubleValue }
    func firstNumber(_ key: CFString) -> Double? {
        ((value(key) as? NSArray)?.firstObject as? NSNumber)?.doubleValue
    }

    var temporalNoiseReductionStrength: Int? { (value(Self.strengthKey) as? NSNumber)?.intValue }

    /// Copies the whole dictionary, so it is for the first frame after a change only.
    var processingEntries: [String: SystemProcessingValue] {
        SystemProcessing.entries(in: dictionary as NSDictionary as? [String: Any] ?? [:])
    }
}
