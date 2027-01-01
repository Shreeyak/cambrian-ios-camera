# CameraKit API Reference — Index

This indexes the per-symbol reference under `reference/`. For
task-oriented learning start at `../index.md` and the guides; use this
layer to look up a specific symbol's signature, parameters, returns, and
errors.

## SECTION: HOW THE REFERENCE IS ORGANIZED

Types are grouped by cohesion, one cluster per file. Grep a symbol name
in the table below to find its file.

## SECTION: SYMBOL → FILE

| Symbol | File |
| --- | --- |
| `AppLifecyclePhase` | [lifecycle.md](lifecycle.md) |
| `BinningPreference` | [configuration.md](configuration.md) |
| `BlackCalibration` | [calibration.md](calibration.md) |
| `BlackCalibrationRefusal` | [calibration.md](calibration.md) |
| `BlackCalibrationResult` | [calibration.md](calibration.md) |
| `CalibrationSample` | [calibration.md](calibration.md) |
| `CameraEngine` | [camera-engine.md](camera-engine.md) |
| `CameraEngineProtocol` | [camera-engine.md](camera-engine.md) |
| `CameraError` | [errors.md](errors.md) |
| `CameraFrameMetadata` | [frames.md](frames.md) |
| `CameraKitLog` | [logging.md](logging.md) |
| `CameraMode` | [camera-settings.md](camera-settings.md) |
| `CameraPermissionStatus` | [permissions.md](permissions.md) |
| `CameraPosition` | [camera-settings.md](camera-settings.md) |
| `CameraSettings` | [camera-settings.md](camera-settings.md) |
| `CaptureMetadata` | [frames.md](frames.md) |
| `ConsumerRegistry` | [consumers.md](consumers.md) |
| `DeviceReading` | [frames.md](frames.md) |
| `EngineError` | [errors.md](errors.md) |
| `ErrorCode` | [errors.md](errors.md) |
| `ExposureState` | [frames.md](frames.md) |
| `FocusState` | [frames.md](frames.md) |
| `FrameDeliveryStats` | [frames.md](frames.md) |
| `FrameExposure` | [frames.md](frames.md) |
| `FrameRateRange` | [configuration.md](configuration.md) |
| `FrameResult` | [frames.md](frames.md) |
| `MetalError` | [errors.md](errors.md) |
| `OpenConfiguration` | [configuration.md](configuration.md) |
| `PhotoQualityPrioritization` | [configuration.md](configuration.md) |
| `PhotosDestination` | [recording.md](recording.md) |
| `ProcessingMetadata` | [frames.md](frames.md) |
| `ProcessingParameters` | [image-processing.md](image-processing.md) |
| `RecordingError` | [errors.md](errors.md) |
| `RecordingOptions` | [recording.md](recording.md) |
| `RecordingStart` | [recording.md](recording.md) |
| `RecordingState` | [recording.md](recording.md) |
| `Rect` | [configuration.md](configuration.md) |
| `RgbSample` | [calibration.md](calibration.md) |
| `SessionCapabilities` | [configuration.md](configuration.md) |
| `SessionState` | [session-state.md](session-state.md) |
| `Size` | [configuration.md](configuration.md) |
| `StillCaptureError` | [errors.md](errors.md) |
| `StillCaptureOutput` | [stills.md](stills.md) |
| `StreamConfiguration` | [configuration.md](configuration.md) |
| `StreamId` | [session-state.md](session-state.md) |
| `WhiteBalanceGains` | [calibration.md](calibration.md) |
| `WhiteBalanceMode` | [camera-settings.md](camera-settings.md) |
| `WhiteBalancePreset` | [camera-settings.md](camera-settings.md) |
| `WhiteBalanceSnapshot` | [calibration.md](calibration.md) |
| `WhiteBalanceState` | [frames.md](frames.md) |
| `WhiteCalibration` | [calibration.md](calibration.md) |
| `WhiteCalibrationRefusal` | [calibration.md](calibration.md) |
| `WhiteCalibrationResult` | [calibration.md](calibration.md) |

## SECTION: BY CLUSTER

- [Camera Engine](camera-engine.md): `CameraEngine`, `CameraEngineProtocol`
- [Lifecycle](lifecycle.md): `AppLifecyclePhase`
- [Configuration](configuration.md): `OpenConfiguration`, `SessionCapabilities`, `PhotoQualityPrioritization`, `FrameRateRange`, `BinningPreference`, `StreamConfiguration`, `Size`, `Rect`
- [Camera Settings](camera-settings.md): `CameraSettings`, `CameraMode`, `WhiteBalanceMode`, `WhiteBalancePreset`, `CameraPosition`
- [Image Processing](image-processing.md): `ProcessingParameters`
- [Calibration](calibration.md): `WhiteCalibrationResult`, `WhiteCalibration`, `WhiteCalibrationRefusal`, `CalibrationSample`, `WhiteBalanceSnapshot`, `RgbSample`, `WhiteBalanceGains`, `BlackCalibrationResult`, `BlackCalibration`, `BlackCalibrationRefusal`
- [Recording](recording.md): `RecordingOptions`, `RecordingStart`, `RecordingState`, `PhotosDestination`
- [Stills](stills.md): `StillCaptureOutput`
- [Session State](session-state.md): `SessionState`, `StreamId`
- [Frames](frames.md): `FrameResult`, `CameraFrameMetadata`, `FrameExposure`, `DeviceReading`, `FocusState`, `WhiteBalanceState`, `ExposureState`, `CaptureMetadata`, `ProcessingMetadata`, `FrameDeliveryStats`
- [Errors](errors.md): `CameraError`, `ErrorCode`, `EngineError`, `MetalError`, `RecordingError`, `StillCaptureError`
- [Permissions](permissions.md): `CameraPermissionStatus`
- [Consumers](consumers.md): `ConsumerRegistry`
- [Logging](logging.md): `CameraKitLog`

## SECTION: NOT IN THIS REFERENCE

These public types are development-internal (dependency-injection seams,
test hooks, recovery/watchdog internals). Consumers never call them:

`AssetWriterFactory`, `AssetWriterPixelBufferAdapting`, `AssetWriting`, `BackgroundTaskProviding`, `CalibrationCompute`, `CameraKitClock`, `CaptureDeviceProviding`, `DefaultAssetWriterFactory`, `DeviceStateSnapshot`, `InteropError`, `Mailbox`, `Recording`, `RecoveryCoordinator`, `SystemClock`, `SystemPressureLevel`, `UIApplicationBackgroundTaskProvider`, `Watchdog`, `WatchdogFire`, `WatchdogKind`, `WatchdogPair`.
