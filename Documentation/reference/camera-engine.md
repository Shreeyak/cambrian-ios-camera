# Camera Engine

## CameraEngine

*Actor*

```swift
actor CameraEngine
```

### init(initialPhase:clock:)

```swift
init(initialPhase: AppLifecyclePhase, clock: any CameraKitClock = SystemClock())
```

### consumers

```swift
nonisolated let consumers: ConsumerRegistry
```

Lifetime matches the engine; every `open()` passes this same instance to the `MetalPipeline` so publication (nonisolated `yield` on the delivery queue) and subscription (actor-isolated `subscribe` from Swift callers) share state.

### cameraPermissionStatus()

```swift
nonisolated static func cameraPermissionStatus() -> CameraPermissionStatus
```

Camera authorization status (`.video`). `nonisolated static` so the Flutter side can query before instantiating an engine handle (handle creation requires authorization).

### photosAddPermissionStatus()

```swift
nonisolated static func photosAddPermissionStatus() -> CameraPermissionStatus
```

Photos library add-only authorization status.

### requestCameraPermission()

```swift
nonisolated static func requestCameraPermission() async -> CameraPermissionStatus
```

Triggers the system camera-permission prompt. Returns immediately if already prompted. Returns the status after the prompt resolves.

### requestPhotosAddPermission()

```swift
nonisolated static func requestPhotosAddPermission() async -> CameraPermissionStatus
```

Triggers the system Photos add-only prompt.

### calibrateBlackPatch(at:)

```swift
func calibrateBlackPatch(at samplePoint: CGPoint) async throws -> BlackCalibrationResult
```

Calibrates the black level and the black balance from one dark patch of the image. The patch is the one of `calibrateWhitePatch(at:)`, `CalibrationSample.region(around:in:)`, read on what the camera delivers, without CameraKit's own corrections, over 1.5 s of capture at every frame rate. Every pixel counts. In each frame the tallest smoothed brightness peak (BT.601 luma) below 64 of 255 that holds at least 5% of the patch is found, and the black of each colour is the 95th percentile of the pixels within 10 of it. If every frame has such a peak, the brightest frame counts; if only some do, at least 3, the darkest of them counts, because the others show a lamp's light. On success the black is in force: it is subtracted from each channel in linear light, before the white balance and the white level. The factors of an earlier white calibration are worked out again for it, without a new measurement. The black is there whether or not white is calibrated. It takes about 2 s. A black measured with other exposure, ISO or white balance gains no longer fits; calibrate again after changing them.

- Parameter samplePoint: Centre of the patch, as for `calibrateWhitePatch(at:)`.
- Returns: The values in force, or why nothing changed, in words for the operator.
- Throws: The errors of `calibrateWhitePatch(at:)`, under the same conditions. While it runs, the same other calls are refused.

### calibrateWhitePatch(at:)

```swift
func calibrateWhitePatch(at samplePoint: CGPoint) async throws -> WhiteCalibrationResult
```

Calibrates white balance and white level from one patch of the image. The patch is 0.2 of the image's width by 0.2 of its height, `CalibrationSample.region(around:in:)`. Both values are measured on what the camera delivers, without CameraKit's own corrections. **Balance.** A pixel with a channel of 250 of 255 or more, or 15 or less, is left out, and a patch with more than 30% of such pixels is refused. Frames that a flickering lamp leaves too dark for this do not count, as long as a quarter of the frames are lit. A clearly coloured patch is refused before any gains change. The hardware gains start from the automatic ones held before the first calibration and change at most twice; the colour that is left is removed by the colour-cast correction, with green as the anchor. Each gain is tried on 0.2 s of capture. The balance is the mean light of the kept pixels over a last window of 1.5 s, at every frame rate. **Level.** In that window, the most frequent luma of the patch in each frame gives the white level that lifts it to 200 of 255, at least 1 and at most 2; the highest peak of the frames counts, so a flickering lamp does not mislead it. A patch whose peak is below 128, or has less than 40% of the pixels within 10 of it, is refused. On success both are in force, with the hardware white balance locked. On a refusal or a cancellation the white balance and the white level are as before. It takes about 2 to 4 s, more when the gains have to change and at low frame rates.

- Parameter samplePoint: Centre of the patch as fractions of the delivered frame, (0, 0) at its top-left corner and (1, 1) at its bottom-right one: where the operator tapped. Near an edge the patch keeps its size and is moved inwards.
- Returns: The values in force, or why nothing changed, in words for the operator.
- Throws: `EngineError.notOpen` if the camera is not open; `EngineError.calibrationInProgress` while another `calibrate*()`, a `restoreWhiteBalance(_:)` or a `clearWhiteBalance()` is in flight; `CancellationError` when the calling `Task`, `close()` or an interruption cancels it; `MetalError` if the GPU fails; `EngineError.settingsConflict` for a point that is not finite. While it runs, `updateSettings(...)` touching white balance and `setResolution(...)` throw `.calibrationInProgress`.

### captureImage(outputURL:photosDestination:)

```swift
func captureImage(outputURL: URL? = nil, photosDestination: PhotosDestination = .none) async throws -> StillCaptureOutput
```

If `photosDestination` is `.copy` or `.move`, the file is also published to Photos before this method returns; failures emit on `errorStream()` and the file at `output.filePath` is always preserved (even when `.move` was requested and failed). See `PhotosLibraryClient` for the full contract and known error codes.

- Parameters:
- outputURL: Resolved per `OutputPathResolver.image`. `nil` → `<Documents>/<timestamp>.png` (PNG). A name's extension picks the format: `.png` / `.jpg`/`.jpeg` / `.tif`/`.tiff`. A name with no extension, or an unsupported one, throws.
- photosDestination: See `PhotosDestination`. Independent of `outputURL`; defaults to `.none` (no Photos interaction).
- Returns: A `StillCaptureOutput` with the on-disk file path. With `.move` and a successful Photos publish, that file no longer exists.
- Throws: `EngineError.notOpen` if the engine is not open or not running.
- Throws: `EngineError.invalidOutputPath(_:)` if `outputURL` resolves outside the app sandbox.
- Throws: `EngineError.capture(_:)` wrapping any `StillCaptureError` — including `.missingFileExtension` / `.unsupportedImageFormat`.

### captureNaturalPicture(outputURL:photosDestination:)

```swift
func captureNaturalPicture(outputURL: URL? = nil, photosDestination: PhotosDestination = .none) async throws -> StillCaptureOutput
```

### captureNaturalPictureBuffer()

```swift
func captureNaturalPictureBuffer() async throws -> PixelHandle
```

Captures the graded natural still as an in-memory buffer, skipping disk. still-capture-return-buffer: returns the graded still as an IOSurface-backed BGRA8 `CVPixelBuffer` in the processed-lane format — the same surface a downstream consumer treats like a `currentPixelBuffer(stream:)` frame — and does NOT encode, write a file, or publish to Photos. Same crop+grade as `captureNaturalPicture` (both share `renderNaturalStill`); same `notOpen` / `bufferUnavailable` guards. The buffer is delivered as a leased ``PixelHandle`` the caller owns and MUST release. The handle retains the underlying `CVPixelBuffer`, so its pooled IOSurface is not recycled until the handle is released (the `CVPixelBufferPool` only reclaims buffers with no external references). Hold at most a small number at once (typically one) to avoid pinning the still pool.

### clearBlackBalance()

```swift
func clearBlackBalance() async
```

Discards the black balance and keeps the black level: every channel then has the smallest of the three blacks subtracted. The white factors follow, as after `clearBlackPoint()`.

### clearBlackLevel()

```swift
func clearBlackLevel() async
```

Discards the black level and keeps the black balance: each channel then has only what its black had above the smallest one subtracted. The white factors follow, as after `clearBlackPoint()`.

### clearBlackPoint()

```swift
func clearBlackPoint() async
```

Discards the black level and the black balance. The white balance stays, and its factors and the white level follow the black.

### clearWhiteBalance()

```swift
func clearWhiteBalance() async throws
```

Discards the white balance. The hardware returns to automatic white balance and the colour-cast correction is removed. The white level stays.

- Throws: `EngineError.calibrationInProgress` during a calibration or a restore.

### clearWhiteLevel()

```swift
func clearWhiteLevel() async throws
```

Discards the white level. The white balance stays.

- Throws: `EngineError.calibrationInProgress` during a calibration or a restore.

### close()

```swift
func close() async
```

Closes the camera session and releases all resources. Finishes consumer lane subscriptions cleanly (no throw). Recovery/restart uses `teardown(preserveConsumers:)` instead, which leaves them open. An active recording is finalized first and reported on `recordingStateStream()`, as `setCropRegion(_:)` describes.

### currentPixelBuffer(stream:)

```swift
nonisolated func currentPixelBuffer(stream: StreamId) -> CVPixelBuffer?
```

Returns the latest IOSurface-backed `CVPixelBuffer` for the requested lane, or `nil` if no frame has been delivered yet (or post-pause/close). **Format:** All three lanes return `kCVPixelFormatType_32BGRA` (BGRA8).

- `.primary`: Pass-7 RGBA16F→BGRA8 conversion.
- `.tracker`: fused — `trackerPool` is BGRA8; Pass-4 writes BGRA8 directly.

### currentProcessedTexture()

```swift
nonisolated func currentProcessedTexture() -> (any MTLTexture)?
```

Exposes the live processed-lane texture for the right-half MTKView draw. `.bgra8Unorm` — see `currentTexture()`. Same live-mailbox contract; re-evaluate per draw.

### currentProcessingParametersSnapshot()

```swift
func currentProcessingParametersSnapshot() -> ProcessingParameters?
```

Returns the last applied `ProcessingParameters`, or nil if none have been applied. Symmetric with `currentSettingsSnapshot()`. Used by `CalibrationViewModel` to refresh its mirror after engine-side calibration.

### currentSettingsSnapshot()

```swift
func currentSettingsSnapshot() -> CameraSettings?
```

Returns the last successfully committed settings, or nil if none have been applied.

### currentStateSnapshot()

```swift
func currentStateSnapshot() -> SessionState
```

Returns the engine's actual current `SessionState` (the state machine's live value). A fresh point-in-time read — NOT a replay of a past event. Lets a late observer (e.g. a Flutter preview widget that subscribes after `open()` already published `.streaming`) learn the true current state instead of waiting for the next transition. `.closed` before `open()`.

### currentTrackerTexture()

```swift
nonisolated func currentTrackerTexture() -> (any MTLTexture)?
```

Returns `.bgra8Unorm`. Pass-4's tracker downsample kernel writes `float4` via `texture2d<float, access::write>` into a BGRA8 pool texture — the hardware clamps [0,1] and stores 8-bit BGRA with no shader change. `nonisolated` so callers can access synchronously without an actor hop. Reads `latestTrackerTex` from the pipeline's `Mailbox<T>`. Returns nil if no frame has been encoded yet or the engine is closed.

### disableBlackPoint()

```swift
func disableBlackPoint() async
```

Switches the black off and keeps it, so that `enableBlackPoint()` can restore it without recalibrating.

### disableWhiteBalance()

```swift
func disableWhiteBalance() async
```

Disables the white-balance chroma residual and keeps its factors. The white level and the hardware white balance are not changed.

### disableWhitePoint()

```swift
func disableWhitePoint() async
```

Disables the white level and keeps it.

### dumpDeviceFormats()

```swift
func dumpDeviceFormats() async -> [String]
```

Debug: dump every `AVCaptureDevice.Format` the active device exposes. Includes FourCC + dimensions + FPS ranges + bit-depth/range tag. Returns `[]` when no live device is bound (e.g., closed engine or fake provider in tests). Used by `ViewModel.dumpCapabilities` to snapshot the format table to `Documents/capabilities.txt`.

### enableBlackPoint()

```swift
func enableBlackPoint() async throws
```

Switches the stored black, level and balance, on again without recalibrating. Throws `EngineError.blackPointNotCalibrated` if the stored offsets are all 0 (never calibrated, or cleared) — there is nothing to enable.

### enableWhiteBalance()

```swift
func enableWhiteBalance() async throws
```

Enables the white-balance chroma residual (neutralizes the cast). Throws `EngineError.whiteBalanceNotCalibrated` if no white patch has been calibrated, or if white balance is in auto (a software residual can't sit on continuously-moving hardware gains).

### enableWhitePoint()

```swift
func enableWhitePoint() async throws
```

Enables the stored white level. Throws `EngineError.whiteBalanceNotCalibrated` when the stored level is 1, which is none.

### errorStream()

```swift
func errorStream() -> AsyncStream<CameraError>
```

Stream of error notifications (non-fatal + fatal). Subscribe once per consumer lifetime; same instance returned thereafter.

### frameResultStream()

```swift
func frameResultStream() -> AsyncStream<FrameResult>
```

Sensor-metadata heartbeat at `frameRateTargetFPS / frameResultHeartbeatIntervalFrames` Hz.

### getPersistedProcessingParameters()

```swift
nonisolated func getPersistedProcessingParameters() -> ProcessingParameters?
```

### isGlobalToneMappingOn()

```swift
func isGlobalToneMappingOn() async -> Bool
```

Whether global tone mapping (one tone curve for the whole picture) is on, read from the camera now. The engine switches it on with every format; there is no setter. `false` while no camera is open.

### lockedPixels(stream:)

```swift
nonisolated func lockedPixels(stream: StreamId) -> PixelHandle?
```

Returns a lease-holding ``FrameTransport/PixelHandle`` for the lane's latest buffer. The handle keeps the IOSurface read lock held for its lifetime, so a consumer may retain the pixels across a bounded pipeline hold. Returns nil when no buffer is available or the lock cannot be taken.

### open(configuration:)

```swift
func open(configuration: OpenConfiguration = OpenConfiguration()) async throws -> SessionCapabilities
```

Opens the camera session and returns capabilities.

- Throws: `EngineError.alreadyOpen` if already open.
- Throws: `EngineError.cameraDenied` if permission not granted.
- Throws: `EngineError.noBackCamera` if no back camera found.
- Throws: `EngineError.settingsConflict` if the camera does not offer the requested resolution or frame rate, or if the settings do not fit them. The settings are `initialSettings` merged onto those in force before the last `close()`. The camera and the engine's settings are then unchanged, so `open` works with the earlier configuration.
- Throws: `EngineError.metal(_:)` if MetalPipeline fails to initialise.

### recordingStateStream()

```swift
func recordingStateStream() -> AsyncStream<RecordingState>
```

Returns a stream of `RecordingState` transitions. Cached — multiple callers receive the same stream.

### restoreWhiteBalance(_:)

```swift
func restoreWhiteBalance(_ state: WhiteBalanceSnapshot) async throws
```

Brings back a white balance read with `whiteBalanceSnapshot()`: the hardware's mode and gains, the colour-cast correction and the white point. Other processing, such as brightness and the black point, is not changed. Gains that were held by `.locked` come back as `.manual` with the same values. It works after a calibration that succeeded and after one that threw. During a calibration it throws: cancel the `Task` that calibrates, which brings back the white balance from before that call, and wait for it to end. It returns once the camera uses the gains, after up to 400 ms or four frames, whichever is longer. Until then the calls that calibrate, read or change the white balance throw `EngineError.calibrationInProgress`.

- Throws: `EngineError.notOpen` if the camera is not open; `EngineError.calibrationInProgress` during a calibration or another restore.

### setCenterCrop(width:height:offsetX:offsetY:)

```swift
func setCenterCrop(width: Int, height: Int, offsetX: Double = 0, offsetY: Double = 0) async throws
```

Sets a crop by output size plus an optional center displacement, computing the pixel ROI for the existing crop machinery (camera-crop-config D2). `offsetX`/`offsetY` are ratios of the active resolution's width/height (default `0`, centered) measured from the resolution center. The center is `evenNearest(resW/2 + offsetX*resW)` (and likewise for Y); `width`/`height` are snapped down to even, each capped at the resolution dimension; the origin is derived from the center, clamped fully in-bounds, and even-snapped. The derived rect is routed through `setCropRegion` (so it reuses the validation + rebuild + remembered-geometry path), which enables crop. Note the clamp is applied *after* the offset, so an offset on a crop sized to fill a dimension is a no-op in that axis (the only legal origin is the edge).

- Throws: `EngineError.notOpen` if the session is not open; `EngineError.calibrationInProgress` during calibration; `EngineError.settingsConflict` if the normalized rect is degenerate.

### setCropEnabled(_:)

```swift
func setCropEnabled(_ enabled: Bool) async throws
```

Enables or disables crop without re-specifying geometry (camera-crop-config D3). Disabling rebuilds at full capture resolution (full-frame output) while preserving `configuredCrop` so a later enable restores it. An active recording is finalized first and reported on `recordingStateStream()`, as `setCropRegion(_:)` describes.

- Throws: `EngineError.notOpen` if the session is not open; `EngineError.calibrationInProgress` during calibration; `EngineError.settingsConflict` if a remembered crop no longer fits the active resolution.

### setCropRegion(_:)

```swift
func setCropRegion(_ rect: Rect) async throws
```

P2a: applies a TRUE crop — the natural/processed output resolution becomes the crop-region size. The AVCaptureSession keeps producing full capture-resolution buffers; Pass-1 reads the `rect`-offset sub-region at 1:1 into `rect.width × rect.height` output textures (no zoom, no masking). Implemented by recreating the `MetalPipeline` with the new `outputSize`/`cropOrigin` — the capture resolution is unchanged, so (unlike `setResolution`) the AVF session is NOT reconfigured. The change replaces the pipeline that feeds a recording, so an active recording ends first. The engine finalizes the file, publishes `.finalizing` then `.idle(lastUri:)` on `recordingStateStream()`, and only then applies the crop. `lastUri` is the finished file, or `nil` if no frame had been recorded. A later `stopRecording()` throws `EngineError.recording(.cancelledByReconfiguration)`. A rejected `rect` throws without ending the recording. With `RecordingOptions.photosDestination` `.copy` or `.move`, this call also waits for the Photos publish, and after a successful `.move` the file at `lastUri` is gone.

- Throws: `EngineError.notOpen` if the session is not open.
- Throws: `EngineError.calibrationInProgress` if a calibration is in flight (the rebuild would invalidate its pipeline reference).
- Throws: `EngineError.settingsConflict` if the rect is degenerate, out of capture-resolution bounds, or has odd coordinates (4:2:0 chroma).

### setLifecyclePhase(_:)

```swift
func setLifecyclePhase(_ phase: AppLifecyclePhase) async
```

Update the host's current lifecycle phase. Never throws; safe on every transition and before `open()`. Writes `currentPhase` unconditionally and reconciles hardware (gate, session, watchdogs, label) only when the engine is open — before `open()` the phase is recorded, and `open()` applies it by running the same routine against `currentPhase`. Concurrency: the **latest call wins** — a superseded, still-in-flight reconciliation is abandoned rather than allowed to apply stale work, so rapid bounces (lock/unlock, app-switch) are safe. Calling convention:

- **SwiftUI:** observe `@Environment(\.scenePhase)` and forward the matching case — `.active` / `.inactive` / `.background` map 1:1.
- **Flutter (cam2fd):** the plugin's *native* Swift layer implements `FlutterSceneLifeCycleDelegate` (registered via `addSceneDelegate`) and maps the UIScene callbacks to this call — `sceneDidBecomeActive →.active`, `sceneWillResignActive →.inactive`, `sceneDidEnterBackground →.background`. Do **not** forward lifecycle from Dart over the method channel: observe natively so a backgrounding can't outrun an in-flight recording's finalize and corrupt the `.mp4`.

### setProcessingParams(_:)

```swift
func setProcessingParams(_ params: ProcessingParameters) async
```

Wholesale replacement. **Pipeline order (`Shaders/ColorShaders.metal`):** 0. Normalization (linear light, pre-grade: black point / WB chroma / white point, fused affine) → 1. Brightness → 2. Contrast → 3. Saturation → 4. Gamma. The black point is part of the pre-grade normalization (linear light); `calibrateBlackPatch(at:)` measures it. When the black in force changes, the factors of a white calibration are worked out again for it, unless `params` also sets other white factors. The parameters stay in effect across `setCropRegion`, `setCropEnabled` and `setResolution`.

### setResolution(size:)

```swift
func setResolution(size: Size) async throws
```

Session-only teardown + re-select format + restart for new resolution. The requested `size` is validated against the device's supported formats (camera-crop-config D1) before the reconfigure; the rebuilt pipeline is full-frame, so any active crop is dropped (re-apply via `setCropEnabled`/ `setCropRegion`). An active recording is finalized first and reported on `recordingStateStream()`, as `setCropRegion(_:)` describes. A `size` the device does not offer, cannot run at the locked frame rate, or cannot run with the settings in force (see `updateSettings(_:)`) throws and changes nothing. A manual exposure and the zoom stay in force across the change. If the device then refuses the change itself, the engine goes back to the previous resolution and crop and throws, but the recording has ended.

- Throws: `EngineError.notOpen` if not yet open; `EngineError.settingsConflict` if `size` is not a supported format, or cannot run at the locked frame rate or with the settings in force; `EngineError.calibrationInProgress` during calibration.

### startRecording(options:)

```swift
func startRecording(options: RecordingOptions) async throws -> RecordingStart
```

Starts a recording session using the current capture pipeline. The recording ends when `stopRecording()` is called, or earlier when the app is backgrounded, the crop or resolution changes, the engine closes, or the engine tears the camera down to recover from a fault. An early end finalizes the file and is reported on `recordingStateStream()`; see `setCropRegion(_:)`.

- Throws: `EngineError.notOpen` if the engine has not been opened.
- Throws: `EngineError.recording(_:)` with `.cancelledByReconfiguration` or `.cancelledByPause` if one of those events lands while the writer is starting.

### stateStream()

```swift
func stateStream() -> AsyncStream<SessionState>
```

Returns an AsyncStream of SessionState events. The stream is cached — multiple callers receive the same stream instance.

### stopRecording()

```swift
func stopRecording() async throws -> String
```

Stops the active recording session and returns the output file URI. If `RecordingOptions.photosDestination` was `.copy` or `.move`, the resulting `.mp4` is also published to the Photos library before this method returns. The Photos round-trip adds a few hundred ms to wall time. Failures are non-fatal: the file at `uri` is always preserved (even when `.move` was requested), and a non-fatal `CameraError` is emitted on `errorStream()`. See `PhotosLibraryClient` for the full contract and known error codes.

- Returns: The on-disk URI of the recorded file. With `.move` and a successful Photos publish, the file at this URI no longer exists — Photos owns the bytes.
- Throws: `EngineError.recording(.cancelledByReconfiguration)` if a crop change, a resolution change or a recovery teardown has already ended the recording. The file's URI was delivered by `.idle(lastUri:)` on `recordingStateStream()`.
- Throws: `EngineError.notOpen` if no recording is active or the engine is not open.

### streamConfigurationStream()

```swift
func streamConfigurationStream() -> AsyncStream<StreamConfiguration>
```

Active stream configuration changes — fires when `setResolution(...)` resolves to a new size or `setCropRegion(...)` mutates the active crop. Cached stream — multiple callers receive the same instance. `.bufferingOldest` so every config change is delivered.

### updateSettings(_:)

```swift
func updateSettings(_ settings: CameraSettings) async throws
```

### whiteBalanceSnapshot()

```swift
func whiteBalanceSnapshot() async throws -> WhiteBalanceSnapshot
```

The white balance in force now, to bring back later with `restoreWhiteBalance(_:)`. Read it once, before the first `calibrateWhitePatch(at:)` that the operator may cancel, and keep it through further calls: it then undoes all of them together.

- Throws: `EngineError.notOpen` if the camera is not open; `EngineError.calibrationInProgress` during a calibration or a restore, when the gains are temporary.

## CameraEngineProtocol

*Protocol*

```swift
protocol CameraEngineProtocol : Actor
```

Public surface of `CameraEngine` that the Flutter iOS adapter consumes. Mirrors every public method the adapter calls. `CameraEngine` (an `actor`) conforms automatically via member parity — see the `extension CameraEngine: CameraEngineProtocol {}` at the bottom of this file. Adapter unit tests (`flutter/example/ios/RunnerTests/`) mock against this protocol so the adapter can be tested without standing up a real capture session. Not for general public consumption — most call sites should hold a concrete `CameraEngine`. The protocol exists for testability.

### consumers

```swift
nonisolated var consumers: ConsumerRegistry { get }
```

### calibrateBlackPatch(at:)

```swift
func calibrateBlackPatch(at samplePoint: CGPoint) async throws -> BlackCalibrationResult
```

### calibrateWhitePatch(at:)

```swift
func calibrateWhitePatch(at samplePoint: CGPoint) async throws -> WhiteCalibrationResult
```

### captureImage(outputURL:photosDestination:)

```swift
func captureImage(outputURL: URL?, photosDestination: PhotosDestination) async throws -> StillCaptureOutput
```

### captureNaturalPicture(outputURL:photosDestination:)

```swift
func captureNaturalPicture(outputURL: URL?, photosDestination: PhotosDestination) async throws -> StillCaptureOutput
```

### captureNaturalPictureBuffer()

```swift
func captureNaturalPictureBuffer() async throws -> PixelHandle
```

In-memory natural (pre-grade) still as a leased ``PixelHandle`` (no disk/Photos).

### clearBlackBalance()

```swift
func clearBlackBalance() async
```

### clearBlackLevel()

```swift
func clearBlackLevel() async
```

### clearBlackPoint()

```swift
func clearBlackPoint() async
```

### clearWhiteBalance()

```swift
func clearWhiteBalance() async throws
```

### clearWhiteLevel()

```swift
func clearWhiteLevel() async throws
```

### close()

```swift
func close() async
```

### currentPixelBuffer(stream:)

```swift
nonisolated func currentPixelBuffer(stream: StreamId) -> CVPixelBuffer?
```

### currentProcessingParametersSnapshot()

```swift
func currentProcessingParametersSnapshot() -> ProcessingParameters?
```

### currentSettingsSnapshot()

```swift
func currentSettingsSnapshot() -> CameraSettings?
```

### currentStateSnapshot()

```swift
func currentStateSnapshot() -> SessionState
```

### disableBlackPoint()

```swift
func disableBlackPoint() async
```

### disableWhiteBalance()

```swift
func disableWhiteBalance() async
```

### disableWhitePoint()

```swift
func disableWhitePoint() async
```

### enableBlackPoint()

```swift
func enableBlackPoint() async throws
```

### enableWhiteBalance()

```swift
func enableWhiteBalance() async throws
```

### enableWhitePoint()

```swift
func enableWhitePoint() async throws
```

### errorStream()

```swift
func errorStream() -> AsyncStream<CameraError>
```

### frameResultStream()

```swift
func frameResultStream() -> AsyncStream<FrameResult>
```

### isGlobalToneMappingOn()

```swift
func isGlobalToneMappingOn() async -> Bool
```

### open(configuration:)

```swift
func open(configuration: OpenConfiguration) async throws -> SessionCapabilities
```

### recordingStateStream()

```swift
func recordingStateStream() -> AsyncStream<RecordingState>
```

### setCenterCrop(width:height:offsetX:offsetY:)

```swift
func setCenterCrop(width: Int, height: Int, offsetX: Double, offsetY: Double) async throws
```

### setCropEnabled(_:)

```swift
func setCropEnabled(_ enabled: Bool) async throws
```

### setCropRegion(_:)

```swift
func setCropRegion(_ rect: Rect) async throws
```

### setLifecyclePhase(_:)

```swift
func setLifecyclePhase(_ phase: AppLifecyclePhase) async
```

### setProcessingParams(_:)

```swift
func setProcessingParams(_ params: ProcessingParameters) async
```

### setResolution(size:)

```swift
func setResolution(size: Size) async throws
```

### startRecording(options:)

```swift
func startRecording(options: RecordingOptions) async throws -> RecordingStart
```

### stateStream()

```swift
func stateStream() -> AsyncStream<SessionState>
```

### stopRecording()

```swift
func stopRecording() async throws -> String
```

### streamConfigurationStream()

```swift
func streamConfigurationStream() -> AsyncStream<StreamConfiguration>
```

### updateSettings(_:)

```swift
func updateSettings(_ settings: CameraSettings) async throws
```
