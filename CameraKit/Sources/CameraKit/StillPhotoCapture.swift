import AVFoundation
import ImageIO

/// One-shot still photo via AVCapturePhotoOutput.
///
/// `capture(using:on:)` dispatches the `capturePhoto` call onto the supplied
/// queue (sessionQueue per ADR-07); the delegate callback (nonisolated) bridges
/// the resulting CVPixelBuffer back through a checked continuation. There is no
/// separate photo-settings surface; the user controls exposure, ISO, white balance
/// and focus via the existing `CameraSettings` mechanism and this capture inherits
/// them. With a quality above `.speed` the system can replace the exposure time and
/// the ISO (see `PhotoQualityPrioritization`).
///
/// `@unchecked Sendable`: the AVF delegate callback is nonisolated; the
/// `continuation` write happens inside the `withCheckedThrowingContinuation`
/// closure, which runs synchronously before `queue.async` executes —
/// `capturePhoto`'s enqueue creates a happens-before edge making that write
/// visible to the delegate callback. Single-in-flight capture is assumed:
/// the sessionQueue caller serializes (ADR-07), so at most one continuation
/// is live at a time.
final class StillPhotoCapture: NSObject, AVCapturePhotoCaptureDelegate, @unchecked Sendable {

    /// Builds the fixed photo settings.
    ///
    /// Requests 420f to match the video format so `MetalPipeline.renderStill`
    /// consumes the buffer directly. Flash off; ISP quality prioritization from the
    /// caller's `PhotoQualityPrioritization` (default `.speed`). Does NOT set
    /// `maxPhotoDimensions` — photo dims default to the active format dims so
    /// `renderStill`'s 1:1 crop mapping holds.
    ///
    /// - Parameter suppressesShutterSound: Pass the output's `isShutterSoundSuppressionSupported`. Asking for
    ///   silence from an output that does not support it raises an exception.
    static func makeSettings(
        quality: PhotoQualityPrioritization, suppressesShutterSound: Bool = false
    ) -> AVCapturePhotoSettings {
        let fmt = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let s = AVCapturePhotoSettings(
            format: [kCVPixelBufferPixelFormatTypeKey as String: fmt])
        s.flashMode = .off
        s.photoQualityPrioritization = quality.avQualityPrioritization
        if suppressesShutterSound { s.isShutterSoundSuppressionEnabled = true }
        return s
    }

    // Written before `capturePhoto` returns (happens-before the delegate callback);
    // read only in the nonisolated delegate callback. Single-in-flight invariant
    // enforced by the sessionQueue caller (ADR-07).
    private var continuation: CheckedContinuation<CVPixelBuffer, Error>?

    /// Must be handed the sessionQueue (ADR-07): the capturePhoto request is
    /// dispatched onto `queue`; the delegate result returns via the continuation.
    func capture(
        using output: AVCapturePhotoOutput, on queue: DispatchQueue,
        quality: PhotoQualityPrioritization
    ) async throws -> CVPixelBuffer {
        try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            queue.async { [self] in
                let settings = Self.makeSettings(
                    quality: quality, suppressesShutterSound: output.isShutterSoundSuppressionSupported)
                output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    // MARK: - AVCapturePhotoCaptureDelegate

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        defer { continuation = nil }
        if let error {
            continuation?.resume(throwing: error)
            return
        }
        guard let pb = photo.pixelBuffer else {
            continuation?.resume(throwing: StillCaptureError.bufferUnavailable)
            return
        }
        CameraKitLog.notice(.engine, "[natural] photo taken with \(Self.exposureText(photo.metadata))")
        continuation?.resume(returning: pb)
    }

    /// The exposure time and ISO that the photo itself reports.
    ///
    /// With a quality above `.speed` the system may replace the values set on the
    /// device when the scene is dark, and only the photo's own metadata shows that.
    static func exposureText(_ metadata: [String: Any]) -> String {
        let exif = metadata[kCGImagePropertyExifDictionary as String] as? [String: Any]
        let seconds = (exif?[kCGImagePropertyExifExposureTime as String] as? NSNumber)?.doubleValue
        let isos = exif?[kCGImagePropertyExifISOSpeedRatings as String] as? [NSNumber]
        let exposureNs = seconds.map { "\(Int64(($0 * 1e9).rounded()))" } ?? "?"
        return "exposureNs=\(exposureNs) iso=\(isos?.first.map { "\($0.intValue)" } ?? "?")"
    }
}

extension PhotoQualityPrioritization {
    /// Maps to the AVFoundation still-quality knob.
    var avQualityPrioritization: AVCapturePhotoOutput.QualityPrioritization {
        switch self {
        case .speed: return .speed
        case .balanced: return .balanced
        case .quality: return .quality
        }
    }
}
