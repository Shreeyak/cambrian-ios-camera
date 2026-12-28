import AVFoundation
import CoreMedia
import Foundation

/// KVO → AsyncStream<DeviceStateSnapshot> adapter per ADR-14.
///
/// Tokens-box lifetime: observations are held in a reference-type box whose
/// `deinit` invalidates them. The stream's `onTermination` keeps the box alive
/// until the consumer ends its `for await` loop; on termination the box drops
/// and KVO detaches deterministically.
final class DeviceKVOObserver: @unchecked Sendable {

    /// Internal visibility so the Stage 03 test-only factory extension
    /// can construct token boxes.
    // @unchecked Sendable: mutations are single-threaded (inside the AsyncStream
    // build closure); deinit is deterministic via onTermination.
    final class Tokens: @unchecked Sendable {
        var values: [NSKeyValueObservation] = []
        deinit { values.forEach { $0.invalidate() } }
    }

    fileprivate var tokens: Tokens?

    /// Shared producer.
    ///
    /// `install` populates `box.values` with KVO observations
    /// that call `cont.yield(snap)` per change. Production and test factories
    /// both call this helper to share lifetime + buffering logic.
    static func makeStreamFromObservations(
        install:
            @escaping @Sendable (
                _ cont: AsyncStream<DeviceStateSnapshot>.Continuation,
                _ box: Tokens
            ) -> Void
    ) -> (AsyncStream<DeviceStateSnapshot>, DeviceKVOObserver) {
        let observer = DeviceKVOObserver()
        // Newest, unlike the state-transition streams of ADR-22: each snapshot is complete, and
        // if an overflow dropped the last one before the camera locked, every later frame would
        // carry outdated values.
        let stream = AsyncStream<DeviceStateSnapshot>(
            DeviceStateSnapshot.self,
            bufferingPolicy: .bufferingNewest(Constants.stateStreamBufferSize)
        ) { [weak observer] cont in
            let box = Tokens()
            install(cont, box)
            observer?.tokens = box
            cont.onTermination = { _ in _ = box }
        }
        return (stream, observer)
    }

    /// Production entry — wraps a live `AVCaptureDevice`.
    static func makeStream(
        avDevice: AVCaptureDevice
    ) -> (AsyncStream<DeviceStateSnapshot>, DeviceKVOObserver) {
        // AVCaptureDevice is not Sendable; nonisolated(unsafe) is safe here
        // because KVO callbacks only read device properties — all mutations are
        // gated by lockForConfiguration() on sessionQueue (ADR-07).
        nonisolated(unsafe) let device = avDevice
        return makeStreamFromObservations { cont, box in
            box.values = [
                device.observe(\.iso, options: [.initial, .new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.exposureDuration, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.lensPosition, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.deviceWhiteBalanceGains, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                // frame-metadata-signals: the adjusting flags must refresh the
                // snapshot when they flip, else `exposureState`/`focusState`/`wbState`
                // go stale exactly when they matter (mid-search).
                device.observe(\.isAdjustingExposure, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.isAdjustingFocus, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.isAdjustingWhiteBalance, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                // Locking an axis at its present value changes nothing but its mode.
                device.observe(\.exposureMode, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.focusMode, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
                device.observe(\.whiteBalanceMode, options: [.new]) { dev, _ in
                    cont.yield(Self.snapshot(avDevice: dev))
                },
            ]
        }
    }

    /// Snapshot builder for AVCaptureDevice.
    static func snapshot(avDevice d: AVCaptureDevice) -> DeviceStateSnapshot {
        // Guard non-finite exposure (see `CMTime.finiteNanoseconds`): `Int64(_:)`
        // traps on NaN/inf, which a non-materialized device can momentarily report.
        let ns = d.exposureDuration.finiteNanoseconds ?? 0
        // One read, so the three gains belong together.
        let gains = d.deviceWhiteBalanceGains
        return DeviceStateSnapshot(
            iso: d.iso,
            exposureDurationNs: ns,
            lensPosition: d.lensPosition,
            whiteBalanceGains: WhiteBalanceGains(
                red: gains.redGain, green: gains.greenGain, blue: gains.blueGain),
            isAdjustingExposure: d.isAdjustingExposure,
            isAdjustingFocus: d.isAdjustingFocus,
            isAdjustingWhiteBalance: d.isAdjustingWhiteBalance,
            isExposureLocked: d.exposureMode == .locked || d.exposureMode == .custom,
            isFocusLocked: d.focusMode == .locked,
            isWhiteBalanceLocked: d.whiteBalanceMode == .locked,
            systemPressureLevel: .nominal,
            readNs: CMClockGetTime(CMClockGetHostTimeClock()).timestampNanoseconds)
    }
}
