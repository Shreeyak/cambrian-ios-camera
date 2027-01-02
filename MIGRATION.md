# Migration guide — v1.5.0 → v2.2.0

`v2.0.0` was the first major release after `v1.5.0`; `v2.1.0` and `v2.2.0` are
additive (and, for the Flutter plugin, corrective) on top of it, so this single
guide covers the whole jump. All breaking changes land at the `v1.5.0` →
`v2.0.0` boundary — calibration renames plus two removals. Per the repo's SemVer
policy, a breaking change to *either* the Swift (`CameraKit`) or the Dart
(`cambrian_ios_camera`) API bumps the major.

As of **v2.2.0 the Swift and Dart calibration APIs are aligned** — both use
`calibrateWhite` / `calibrateBlack`. (The Flutter plugin briefly kept the older
`calibrateWhiteBalance` / `calibrateBlackPoint` names in `v2.0.x` / `v2.1.0`;
v2.2.0 renames them to match Swift. See the note below if you already adopted the
Dart plugin at `v2.0.x` / `v2.1.0`.)

> [!NOTE]
> **Already on `v2.0.x` / `v2.1.0` Dart?** Two call sites changed in `v2.2.0` to
> match the Swift API: `calibrateWhiteBalance(...)` → `calibrateWhite(...)` and
> `calibrateBlackPoint()` → `calibrateBlack()`. Arguments and return types are
> unchanged — it's a pure rename.

> [!NOTE]
> `StreamId.processed` → `.primary` (and the dropped `.natural`) is **not** in
> this guide: that landed *within* the 1.x line (before `v1.5.0`, commit
> `8400f25`). Coming from **≤ v1.2.0**? You'll also need `StreamId.processed →
> .primary` and to stop using `StreamId.natural`.

> [!NOTE]
> **Upgrading past `v2.2.0`?** See "Changes after v2.2.0" and the sections after it.
> `v3.0.0` removes the white calibration calls that this guide names.

---

## 1. Update the dependency

**SwiftPM**
```swift
.package(url: "https://github.com/Shreeyak/cambrian-ios-camera.git", from: "2.2.0")
```

**Flutter**
```yaml
dependencies:
  cambrian_ios_camera:
    git:
      url: https://github.com/Shreeyak/cambrian-ios-camera.git
      path: flutter          # the plugin is at flutter/, not the repo root
      ref: v2.2.0
```

---

## 2. Breaking changes (must fix)

At a glance (Swift and Dart names are identical as of v2.2.0):

| # | v1.5.0 | v2.2.0 | Notes |
|---|--------|--------|-------|
| 1 | `calibrateBlackBalance()` | `calibrateBlack()` | Swift returns `BlackPointDebug`; Dart returns `void` |
| 2 | `calibrateWhiteBalance()` | `calibrateWhite(whitePoint:)` | default `whitePoint: true` **also** levels the white point |
| 3 | gray-world WB (chroma only) | `calibrateWhite(whitePoint: false)` | pass `false` for chroma-only (~v1.5.0 behavior) |
| 4 | `SessionCapabilities.previewTextureId` | **removed** | Swift: read the frame directly. Dart: `createPreviewTexture(stream:)` |
| 5 | `ProcessingParameters.blackR/G/B` (Swift) | **removed** | now computed **and** applied by `calibrateBlack()` |

### 2.1 Black-point calibration renamed

The old black-*balance* API (a fixed per-channel offset) was replaced by a
statistical linear **black point** (`mean + k·σ` measured from a dark field).

**Swift** — renamed to `calibrateBlack()`, and it now returns `BlackPointDebug`
(kept/total sample counts + per-channel stats) instead of `CalibrationResult`:
```swift
// v1.5.0
let result = try await engine.calibrateBlackBalance()
// v2.2.0
let debug = try await engine.calibrateBlack()   // -> BlackPointDebug
```

**Dart** — renamed to `calibrateBlack()`, returns `void` (was `CalibrationResult`):
```dart
// v1.5.0
final result = await engine.calibrateBlackBalance();
// v2.2.0
await engine.calibrateBlack();
```

Also removed (Swift only): the direct fields `ProcessingParameters.blackR/G/B`.
If you set those by hand, drop them — the black point is now computed **and
applied** by `calibrateBlack()` (toggle it later with `enableBlackPoint()` /
`disableBlackPoint()` — see §3).

### 2.2 White-balance calibration → two-layer model

Calibration is now two independent layers: a **WB chroma residual** and an
optional **white-point level**.

**Swift** — renamed to `calibrateWhite(whitePoint:)`:
```swift
// v1.5.0
let result = try await engine.calibrateWhiteBalance()
// v2.2.0 — whitePoint defaults to true (applies chroma + white-point level)
let result = try await engine.calibrateWhite(whitePoint: true)  // -> CalibrationResult
```

**Dart** — renamed to `calibrateWhite({whitePoint})`:
```dart
// v1.5.0
final result = await engine.calibrateWhiteBalance();
// v2.2.0
final result = await engine.calibrateWhite(whitePoint: true);
```

### 2.3 Behavioral change: `calibrateWhite` levels the white point by default

`calibrate*` still **applies** immediately — you do **not** need to call
`enable…()` after calibrating (the procedure is sample → compute → enable).
What changed is *what* `calibrateWhite` applies: v1.5.0's gray-world WB only
neutralized the color cast (chroma), whereas v2.x `calibrateWhite(whitePoint:)`
defaults to `true` and **also** applies a white-point level (brightfield — the
white field is pushed to solid white). For behavior closest to v1.5.0 WB (chroma
only, grey preserved — e.g. phase contrast), pass `whitePoint: false`.

```swift
// v2.2.0 (Swift) — applies on its own; no enable* needed
_ = try await engine.calibrateWhite(whitePoint: false)  // chroma only (~v1.5.0)
_ = try await engine.calibrateWhite()                   // chroma + white-point level (default)
_ = try await engine.calibrateBlack()                   // computes AND enables the black point
```
```dart
// v2.2.0 (Dart)
await engine.calibrateWhite(whitePoint: false);  // chroma only (~v1.5.0)
await engine.calibrateBlack();
```

The new `enable…()` / `disable…()` / `clear…()` toggles are **optional** — they
turn a *stored* calibration on/off without re-shooting the reference field (see
§3). They are not a required post-calibration step.

### 2.4 `SessionCapabilities.previewTextureId` removed

The eager preview-texture id is gone from `SessionCapabilities`.

**Flutter** — allocate the texture on demand:
```dart
// v1.5.0
final textureId = caps.previewTextureId;
// v2.2.0
final textureId = await engine.createPreviewTexture(stream: StreamId.primary);
```

**Swift** — the field was a Flutter texture-registry id and has no meaning for a
direct CameraKit consumer. Render the preview from the frame itself:
`currentPixelBuffer(stream: .primary)` or `lockedPixels(stream: .primary)`.

---

## 3. New in v2.x you may want to adopt (optional)

None of these are required to migrate, but they arrived in this window:

- **Near-focus autofocus** (v2.2.0) — CameraKit now sets
  `autoFocusRangeRestriction = .near` (where supported) so continuous AF is
  faster, lower-power, and less prone to hunting on close subjects (scanning).
  It's a priority hint, not a hard limit, and has no effect once focus is locked.
- **Awaited focus settle** (v2.2.0) — `updateSettings` with a manual
  `focusDistance` now awaits the lens physically settling (AVFoundation
  completion handler, 1 s timeout fallback) before returning, so a follow-up
  capture sees the intended focus. No API change — the call was already `async`.
- **Linear-light normalization** — per-channel affine (black point + WB chroma
  residual + optional white-point level) applied in linear light before the
  gamma grade. This is what the two-layer calibration above drives.
- **Independent calibration toggles** — `enableWhiteBalance()`/`disableWhiteBalance()`,
  `enableWhitePoint()`/`disableWhitePoint()`, `enableBlackPoint()`/`disableBlackPoint()`,
  and `clearWhiteBalance()`/`clearBlackPoint()`. These flip a *stored* calibration
  on/off (or discard it) without re-shooting the reference field. `enable*` throws
  if that layer was never calibrated. White point is a child of chroma — it can't
  be enabled without chroma, and disabling chroma disables it too.
- **Configurable + locked frame rate** — any integer fps, validated against each
  resolution's live ranges; frame rate is decoupled from max-quality format
  selection.
- **Bounded, escalating fault recovery** — quick reopen → full restart → terminal
  fatal, and **subscribed frame streams survive restarts** (consumers see a frame
  gap, not a terminated stream). Only a user `close()` or the terminal fatal ends
  a lane.
- **`captureNaturalPictureBuffer()`** — the graded natural still as an in-memory,
  IOSurface-backed BGRA8 `PixelHandle` (Swift) — no disk write. Exposed on
  `CameraEngineProtocol` in v2.1.0.
- **`photoQualityPrioritization`** on `OpenConfiguration` — `.speed` / `.balanced`
  / `.quality` (default `.speed`; `.balanced` up to v2.2.0). See the note below before
  relying on it.
- **Full `LocalizedError` conformance** across all error types.

---

## 4. Notes

- **`photoQualityPrioritization` above `.speed` replaces a manual exposure time and ISO
  at 4032×3024 (measured).** On the iPad (A16) in a dim room, every natural still taken
  with `.balanced` or `.quality` had another exposure than the one that was set, for
  example 10 ms at ISO 20 instead of 0.25 ms at ISO 752, and took 0.7 s instead of
  0.08 s. With `.speed` the stills kept the set values. At 3840×2160 and 1920×1080 the
  three levels gave the same exposure; only the 4032×3024 format reports
  `isHighestPhotoQualitySupported`. The file's EXIF holds the values that were set, so it
  does not show the replacement.
- **Capture orientation is now owned in Metal.** Preview, tracker, recording,
  `captureImage`, and the natural still share one mirror, and the ISP one-shot is
  compensated for its 180° source rotation — so the natural still matches the
  preview exactly. If you previously worked around an orientation mismatch on the
  still, remove that workaround.

---

## 5. Changes after v2.2.0

These land in `v2.3.0`.

- **Source-breaking: new case `RecordingError.cancelledByReconfiguration`.** A
  `switch` over `RecordingError` without a `default` no longer compiles until it
  handles this case.
- **A crop or resolution change ends an active recording cleanly.** `setCropRegion`,
  `setCenterCrop`, `setCropEnabled` and `setResolution` finalize the MP4 before they
  make the change. `close()` and the engine's own fault recovery do the same.
  Previously the recording stopped receiving frames with no signal. The finished file
  arrives as `.idle(lastUri:)` on `recordingStateStream()`.
- **`recordingStateStream()` always delivers its states in order.** Previously `.idle`
  could occasionally arrive before `.finalizing`.
- **`stopRecording()` after such a change** throws
  `EngineError.recording(.cancelledByReconfiguration)`, not a URI. Take the file from
  `recordingStateStream()`. After `close()` it throws `EngineError.notOpen`. In Dart
  the first error arrives as `CameraErrorCode.unknownError`, as every recording error
  does.
- **`startRecording()` during such a change** throws
  `EngineError.recording(.cancelledByReconfiguration)`, or `.cancelledByPause` if the
  app was backgrounded.
- **`setResolution` rejects a size that cannot run at the locked frame rate** before it
  changes anything. Previously it threw after the session had stopped, and the engine
  delivered no frames until a later `setResolution` succeeded or it was reopened.
- **The colour grade and `Frame.index` continue across a crop or resolution change.**
  Previously the grade reset until the next `setProcessingParams`, and the index
  restarted at 0.
- **A recording made under a crop has the crop's size.** Previously the MP4 had the
  camera's full size and the cropped picture came out stretched.
- **The tracker image keeps its brightness at the border.** Previously the downscaled
  tracker image darkened along its edges.
- **Source-breaking: `EngineError.whiteBalanceCalibrationFailed(reason:)` is now
  `whiteBalanceCalibrationFailed(cause:reason:)`.** Add the new value to every pattern
  that binds it. `cause` is a `WhiteBalanceCalibrationFailure`, to choose a message by.
  In Dart the error still arrives as `CameraErrorCode.calibrationFailed`.
- **`calibrateWhite` accepts every patch.** Previously it threw for a patch below 20%
  brightness. The gains stay within the camera's range and the correction stays finite,
  but a dark or clipped patch gives a poor picture, so let the operator undo it.
- **`calibrateWhite` throws the cause `.noFreshFrame` when no new frame arrives within
  1 s**, and `calibrateBlack` throws `MetalError.noFrameAvailable`. Previously both read
  the last frame they had.
- **A calibration that fails or is interrupted brings back the previous white balance**,
  with its correction. Previously it returned to automatic white balance.
- **`photoQualityPrioritization` defaults to `.speed`**, previously `.balanced`. See the
  notes above. Pass `.balanced` to keep the old behaviour.
- **`Frame.timestampNs` is computed with integers.** A capture time that AVFoundation
  gives in nanoseconds arrives unchanged; previously its last digits could differ.
- **New: `calibrateWhite(whitePoint:at:)`** calibrates from a point the operator chose,
  and `CalibrationResult.sample` reports the square that was read.
- **New: `whiteBalanceSnapshot()` and `restoreWhiteBalance(_:)`** undo calibrations.
  Until a restore returns, the calls that calibrate, read or change the white balance
  throw `EngineError.calibrationInProgress`.
- **New: `CameraFrameMetadata.exposure` and `.device`** give the exposure of the frame
  itself and the newest reading of the camera's settings, with every frame.

---

## 6. Changes in v2.3.1

- **Fault recovery reopens the camera.** In v2.3.0 and earlier, the engine's own reopen
  after a stall or a runtime error threw `EngineError.alreadyOpen`. The state stayed
  `.recovering` and no more frames arrived until you called `close()` and `open()`. Now
  frames resume for the same subscribers and `Frame.index` keeps rising.
- **`stateStream()` after a recovery** shows `.recovering`, then `.streaming` twice, as it
  does after an interruption. Every failed attempt adds a `.recovering`. When the app is
  not in the foreground, `.paused` takes the place of the second `.streaming`.
- **The reopened camera has the resolution, crop, camera settings and colour grade that
  were in force before the fault**, including those you changed after `open()`. The
  differences:
  - A `.locked` white balance comes back as `.manual` with the same gains.
  - An ISO outside the range of the camera's format is moved to the nearest limit.
  - If the camera refuses the settings, it runs without them:
    `currentSettingsSnapshot()` is `nil`, the white-balance correction and the white
    point are off, and `errorStream()` carries a non-fatal `.settingsConflict`. Send your
    settings again.
- **While the camera is being reopened**, calls that need it, such as `updateSettings`,
  `setCropRegion` and `captureImage`, throw `EngineError.notOpen`. Wait for `.streaming`
  and call again.
- **When recovery gives up, the engine closes.** `errorStream()` carries a fatal
  `.maxRetriesExceeded`, the frame lanes throw it, and the state becomes `.closed`.
  Previously the state could stay `.recovering`. Call `open()` to try again; no `close()`
  is needed first.
- **After another app has taken the camera, the state becomes `.closed`** when iOS reports
  the end of the interruption. A fatal `.cameraInUse` and `.error` come first. Previously
  it could become `.streaming` with no frames, and `open()` was refused. Call `open()` to
  go on; it can fail again while the other app still has the camera.
- **`frameResultStream()` finishes when the engine closes itself**, as it does after your
  own `close()`. Call it again after `open()`. The other four streams go on.
- **After an interruption, `.streaming` can appear without frames.** iOS also interrupts
  the camera when your app goes to the background. If the camera does not come back
  afterwards, the state stays `.streaming` until recovery starts, 5 to 6.5 seconds after
  the app is active again. Judge by the frames if you need to know sooner.
- **Backgrounding does not end a recovery.** Previously it left the engine in
  `.recovering` for good. The camera itself stays off until the app is active again.
- **`close()` during a recovery is final.** Previously a retry that was already under way
  could turn the camera on again, or disturb the session of your next `open()`.
- **Dart: `open()` works after the engine closed itself**, because recovery gave up or
  another app had taken the camera. Previously it threw `CameraErrorCode.invalidState`
  until you called `close()`. Preview texture ids stay valid.
- **Dart: `close()` during an `open()` closes the camera.** It waits for the `open()`,
  which then throws `CameraErrorCode.notOpen`, or its own error if it failed. Previously
  the call was ignored and the camera stayed on. A second `open()` during the first throws
  `CameraErrorCode.invalidState`.
- **Dart: backgrounding the app during an `open()` turns the camera off** once the `open()`
  has finished. Previously the engine never heard of it.
- **Dart: the message of a `CameraErrorCode.unknownError` that the plugin itself sends**
  no longer starts with `unknown adapter code "unknownError":`.

## 7. Changes in v2.3.2

- **`open()` no longer ends the app after a manual exposure that the new format does not
  take.** The camera keeps a manual exposure after `close()`. Opening a format with a lower
  highest ISO, such as 120 fps at 1080p, applied that ISO again and raised an Objective-C
  exception, even when `initialSettings` held an ISO that fits. You do not need to lower the
  ISO before `close()` any more.
- **`open()` refuses settings that the requested format does not take.** It checks
  `initialSettings`, merged onto the settings in force before the last `close()`, and throws
  `EngineError.settingsConflict(reason:)`. The engine stays closed, and its settings and the
  camera are unchanged: open again with the earlier configuration to go back. The reason can
  be shown as it is: "At 1920x1080 and 120 fps the camera does not take ISO 1000 (allowed: 18
  to 720)." It names every value that does not fit.
  - This includes an `open()` without `initialSettings`. Pass values that fit, or automatic
    exposure, if you do not want the earlier ones.
  - Only the first `open()` after the app starts, which brings back the stored settings,
    moves them into range instead.
- **`updateSettings` also checks zoom and exposure compensation**, and throws
  `settingsConflict`. Values out of range ended the app. ISO and exposure time are checked
  only in manual exposure, the only mode that uses them.
- **`setResolution` refuses a size that cannot take the settings in force**, before it ends
  a recording or stops the camera. A manual exposure and the zoom now stay in force across
  the change.
- **After a fault, exposure time, zoom and exposure compensation are moved to the nearest
  limit too**, as ISO already was. `errorStream()` now carries a non-fatal
  `.settingsConflict` when a value was moved; `currentSettingsSnapshot()` has the new value.
- **White-balance gains outside the camera's range are moved to the nearest limit** in every
  call that sets them, `restoreWhiteBalance` included.
- **Dart** receives the same refusals as `CameraErrorCode.settingsConflict`.

---

## 8. Changes in v3.0.0

### One call for white balance and white level

`calibrateWhite(whitePoint:)` and `calibrateWhite(whitePoint:at:)` are removed. Call
`calibrateWhitePatch(at:)` with the point the operator tapped; there is no default point.
In Dart it is `calibrateWhitePatch(x:y:)`.

```swift
switch try await engine.calibrateWhitePatch(at: point) {
case .calibrated(let values): show(values.sample.normalizedRegion)
case .refused(let refusal): show(refusal.errorDescription ?? refusal.message)
}
```

- The patch is 0.2 of the image's width by 0.2 of its height, centred on the point and
  shifted inwards at an edge. `CalibrationSample.region(around:in:)` gives the same rectangle.
- A refusal is a result, not an error, and changes nothing. Its `code` is `tooBright`,
  `tooDark`, `noClearPeak`, `coloured` or `noNewPicture`.
- Pixels with a channel of 250 or more, or 15 or less, are left out. A patch with more than
  30% of such pixels is refused. Frames that a flickering lamp leaves too dark for this do
  not count, as long as a quarter of the frames are lit.
- The balance is the mean light over 1.5 s of capture, at every frame rate. The level lifts
  the patch's most frequent brightness to 200 of 255, by a factor from 1 to 2.
- A calibration takes about 2 to 4 s: longer when the gains have to change, and at low
  frame rates.
- Every calibration starts from the automatic white balance gains held before the first one.
- Cancelling the calling `Task` brings back the earlier state.

`CalibrationResult`, `EngineError.whiteBalanceCalibrationFailed` and
`WhiteBalanceCalibrationFailure` are removed.

### Balance and level are separate

- `clearWhiteBalance()` returns to automatic white balance and keeps the level. It now
  throws `calibrationInProgress` during a calibration, so call it with `try`.
- New: `clearWhiteLevel()` removes the level and keeps the balance.
- The level applies without a balance, also in automatic white balance.
  `disableWhiteBalance()` leaves it on, and `enableWhitePoint()` needs only a stored level.

### Capture format

- New: `OpenConfiguration.binning` chooses binned or unbinned formats. The default,
  `.automatic`, opens the same format as before. The frame-rate ranges in
  `SessionCapabilities` say which are binned (`isBinned`).
- Global tone mapping (one tone curve for the whole picture) is now on with every format, so
  pictures differ in levels from v2.x. It also makes `AVCapturePhotoOutput`, which
  `captureNaturalPicture` uses,
  [disable all forms of still image fusion](https://developer.apple.com/documentation/avfoundation/avcapturedevice/isglobaltonemappingenabled),
  so those stills get no automatic stabilization. Read it with `isGlobalToneMappingOn()` (the
  same name in Dart); in Swift, `SessionCapabilities` and `StreamConfiguration` also report it
  as `isGlobalToneMappingEnabled`. A camera that does not take it keeps running and sends a
  non-fatal `configurationFailed` on `errorStream()`.
- Waits for the camera follow the frame rate, so calls that set gains, focus or exposure
  allow longer at low frame rates.

---

## 9. Changes in v3.1.0

This release removes `calibrateBlack()`, so code that calls it has to change.

### Black calibration from a tapped patch

Call `calibrateBlackPatch(at:)` with the point the operator tapped, on a spot that should be
black. In Dart it is `calibrateBlackPatch(x:y:)`.

```swift
switch try await engine.calibrateBlackPatch(at: point) {
case .calibrated(let values): show(values.blackLevel, values.blackBalance)
case .refused(let refusal): show(refusal.errorDescription ?? refusal.message)
}
```

- The patch and the refusal handling are those of `calibrateWhitePatch(at:)`. A refusal
  (`tooBright`, `coloured`, `noNewPicture`) changes nothing.
- The black of each colour is the 95th percentile of the pixels around the patch's dark
  brightness peak, with no margin added. Pixels of value 0 count.
- The white factors of the last white calibration are worked out again whenever the black
  changes. This also holds for `enableBlackPoint()`, `disableBlackPoint()` and the clears.
- New: `clearBlackBalance()` and `clearBlackLevel()`, and `ProcessingParameters.blackBalance`
  and `blackLevel`. `clearBlackPoint()` clears both.
- New: `isBlackLevelSet`, `isBlackBalanceSet`, `isWhiteBalanceSet` and `isWhiteLevelSet` on
  `ProcessingParameters`, and in Dart on `CalibrationValues`. Use them instead of comparing
  values with 0 or 1, which a calibration can measure. `enableBlackPoint()` and
  `enableWhitePoint()` follow them.
- `setProcessingParams(.identity)` and the clears unset. To change one value and keep what is
  set, change it on the value of `currentProcessingParametersSnapshot()`.

Removed: `calibrateBlack()`, `BlackPointDebug`, `BlackPointChannelStats`,
`EngineError.blackPointCalibrationFailed`, `CameraEngine.calibrationPatchSizePx` (use
`CalibrationSample.region(around:in:)`), `CalibrationCompute.blackPointDebug` and
`blackPointOffsets`, and in Dart `CameraErrorCode.calibrationFailed`.

---

## 10. Changes in v3.1.1

Stills play no shutter sound where the iPad allows silence
(`isShutterSoundSuppressionSupported`). No code has to change.

---

## 11. Changes in v3.2.0

Additive, Swift only; no call site changes.

- `CameraEngine.currentCaptureFormatSnapshot()` returns the active camera format and the
  settings that change its frames, as a `Codable` `CaptureFormatInfo`.
  `CameraEngineProtocol` requires it, with a default that returns `nil`.
- `CameraFrameMetadata.systemProcessing` carries each frame's temporal noise-reduction
  strength. Its other processing entries, gains excluded, come from the first frame that carried
  the camera's dictionary after `open`, a resolution change or a crop change.
