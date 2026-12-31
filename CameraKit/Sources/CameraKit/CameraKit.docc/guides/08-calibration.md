# Calibration

White-balance and black-point calibration, and reading the result.

Assumes you have read <doc:06-controlling-the-camera>.

Calibration is a **two-layer surface**: a one-call procedure per field
(`calibrateWhite` / `calibrateBlack`) that samples, computes, and enables in one
shot, plus independent enable/disable/clear toggles to adjust the result
afterward without recalibrating.

## White-balance calibration

``CameraEngine/calibrateWhite(whitePoint:)`` samples a white field, locks the
hardware white balance, derives **both** the per-channel chroma residual
(neutralizes the color cast) and the white-point level, and enables them. Point
the camera at a bright, evenly-lit white field before calling it.

The `whitePoint` argument selects the look:

- `whitePoint: true` (default) — **brightfield**: chroma + white-point level, so
  the white field maps to solid white.
- `whitePoint: false` — **phase contrast**: chroma only, so a grey field is
  neutralized but its level is preserved (not stretched to white).

```swift
let result = try await engine.calibrateWhite(whitePoint: true)   // brightfield
// ...or engine.calibrateWhite(whitePoint: false) for phase contrast.
```

### Choosing where to sample

``CameraEngine/calibrateWhite(whitePoint:at:)`` samples a square patch around a point
that you choose. Without a point it samples the centre of the image. The point is a
fraction of the delivered frame's width and height: (0, 0) is the top-left corner of the
image that your app displays and (1, 1) the bottom-right one. A crop and the mirroring
that CameraKit applies are already part of that image, so do not convert for them.

```swift
// Before the operator confirms: draw the square that a calibration would read.
let planned = CalibrationSample.region(around: point, in: imageSize)

let result = try await engine.calibrateWhite(at: point)
if let sample = result.sample {
    // Afterwards: draw the square that was read.
    drawBox(sample.normalizedRegion)
}
```

- The patch scales with the image: 44 x 44 pixels of a 1440 x 1440 crop, 33 of 1080,
  17 of 540 and 16 of 512. Near an edge it moves inwards until it fits, so its centre
  is then not the point you gave. Draw the reported square, not the point.
  `calibrationPatchSizePx` is the size of the black-point patch.
- CameraKit starts from the gains in force, reads the patch, and changes the locked gains at
  most twice to bring it within 4% of neutral. It uses the gains with the best reading, and
  the colour-cast correction removes the rest.
- Each reading is the median of at least six frames over at least 0.2 s, so a lamp that
  flickers with the mains does not mislead it. A calibration takes one to three readings of
  about ten frames: 0.4 to 1.5 s at 30 frames per second, and 2 to 7 s at 5.
- ``CalibrationResult/before`` and ``CalibrationResult/after`` are measured on the image
  before CameraKit's own corrections, so an earlier calibration does not affect a new one.

### Refusing an unsuitable patch

``CameraEngine/balanceWhite(at:upTo:)`` measures in the same way and refuses a patch that
does not show the colour of the lamp. It then returns with
``CalibrationResult/refusal`` set, and the white balance is as it was:

- ``WhiteBalanceRefusal/tooBright`` — more than 5% of the patch's pixels are full.
- ``WhiteBalanceRefusal/tooDark`` — no channel reaches 50 of 255.
- ``WhiteBalanceRefusal/coloured`` — the patch has a colour that a lamp does not give to a
  grey surface.

```swift
let result = try await engine.balanceWhite(at: point)
if let refusal = result.refusal {
    showMessage(for: refusal)       // the picture has not changed
}
```

`upTo` says how far to go: ``WhiteBalanceStep/hardwareGains`` only locks the gains,
``WhiteBalanceStep/colourCast`` also corrects what they leave, and
``WhiteBalanceStep/whitePoint`` (the default) also lifts the patch to white. After
`.hardwareGains`, an app can compute its own correction from ``CalibrationResult/after`` and
set it with ``CameraEngine/setProcessingParams(_:)``. An earlier colour-cast correction
stays on until then, and does not fit the new gains.

### When a calibration fails

`calibrateWhite` accepts every patch, also a black, clipped or coloured one. The hardware
gains stay between 1 and the camera's maximum, and the correction stays finite. A dark patch
makes the picture far too bright, and a clipped one can leave a tint, so show the result and
offer Cancel.

Both calls throw ``EngineError/whiteBalanceCalibrationFailed(cause:reason:)``
only when they cannot sample. The ``WhiteBalanceCalibrationFailure`` says why:

- `noFreshFrame` — the camera delivered no new frame, and CameraKit does not sample an
  older one.
- `invalidPoint` — a coordinate of the point is not a number.

### Letting the operator cancel

While a calibration runs, cancel the `Task` that called it. The calibration stops, brings
back the hardware's mode and gains and the corrections from before the call, and throws
`CancellationError`.

A calibration is in force as soon as `calibrateWhite` or `balanceWhite` returns. To offer
Cancel after that, read the white balance once, before the operator can tap, and restore it
on Cancel and after a tap that failed:

```swift
let before = try await engine.whiteBalanceSnapshot()    // the calibrate button is pressed
_ = try await engine.calibrateWhite(at: point)          // any number of taps
try await engine.restoreWhiteBalance(before)            // Cancel, or a tap failed
```

The ``WhiteBalanceSnapshot`` holds the hardware's white balance (automatic, or the locked
gains), the colour-cast correction and the white point. Restoring it changes no other
processing.

A call that throws brings back what was in force before that call. After an earlier,
unconfirmed tap that is the unconfirmed calibration, so restore your own snapshot.

When the snapshot is of automatic white balance, first set the first tap's
``CalibrationResult/beforeGains`` with `updateSettings` (`wbMode: .manual`). Automatic white
balance that starts from gains for another colour can stop before the picture is neutral.

While a calibration runs, `whiteBalanceSnapshot()` and `restoreWhiteBalance(_:)` throw
``EngineError/calibrationInProgress``: wait for the call to end, then restore. A restore takes
up to 400 ms, or four frames if that is longer, and until it returns, calibrating, reading and
changing the white balance throw the same error.

### Adjusting the result

Switch between the two modes later without recapturing a white field:
``CameraEngine/enableWhitePoint()`` / ``CameraEngine/disableWhitePoint()``.
Toggle the chroma residual itself with ``CameraEngine/enableWhiteBalance()`` /
``CameraEngine/disableWhiteBalance()``, and discard the calibration with
``CameraEngine/clearWhiteBalance()``. `enableWhitePoint()` / `enableWhiteBalance()`
**throw** ``EngineError/whiteBalanceNotCalibrated`` if no white field has been
calibrated (white point cannot apply without chroma).

> Note: the chroma residual and white point are **software** normalization, gated
> to a locked hardware white balance. Returning the camera to continuous auto
> white balance is a separate axis — set `wbMode: .auto` — which also switches
> these off (a software residual can't ride on moving auto gains).

## Black-point calibration

``CameraEngine/calibrateBlack()`` derives a per-channel linear black point from a
dark field and applies it (subtracted in linear light, before the grade — a
dark-field/pedestal subtraction, *not* a range-stretching levels black point).
Point the camera at a uniformly dark/black field, then call it. It **throws**
``EngineError/blackPointCalibrationFailed(reason:)`` when the field isn't dark
enough — too little of the sampled patch reads as near-black — leaving any
existing black point untouched.

```swift
do {
    let debug = try await engine.calibrateBlack()
    // The black point is now calibrated and enabled.
} catch {
    // Field wasn't dark enough — show the error and let the user retry.
}
```

Toggle a calibrated black point with ``CameraEngine/enableBlackPoint()`` (throws
``EngineError/blackPointNotCalibrated`` if never calibrated) /
``CameraEngine/disableBlackPoint()``, and discard it with
``CameraEngine/clearBlackPoint()``.

## Toggling calibration on and off

Once calibrated, the coefficients persist. You can disable and re-enable them without recalibrating:

```swift
// After a calibration, disable the white-balance chroma
await engine.disableWhiteBalance()

// ... later, re-enable the same calibration
try await engine.enableWhiteBalance()
```

**White balance chroma** — ``CameraEngine/enableWhiteBalance()`` and ``CameraEngine/disableWhiteBalance()``:

- `enableWhiteBalance()` **throws** ``EngineError/whiteBalanceNotCalibrated`` if no white field has been sampled yet (the stored coefficients are not valid).
- `disableWhiteBalance()` never throws; it also disables the white point (they move as a pair).
- Toggling only changes the enabled flags, not the stored coefficients — so disable→enable re-activates the last calibration without resampling.

**White-point level** — ``CameraEngine/enableWhitePoint()`` and ``CameraEngine/disableWhitePoint()``:

- `enableWhitePoint()` **throws** ``EngineError/whiteBalanceNotCalibrated`` if the chroma residual is not active (white point requires chroma; "level without chroma" is not a valid configuration).
- `disableWhitePoint()` never throws; it leaves chroma active but switches from brightfield to phase-contrast mode (chroma only, level preserved).

**Clearing calibrations** — ``CameraEngine/clearWhiteBalance()`` and ``CameraEngine/clearBlackPoint()``:

- `clearWhiteBalance()` discards the stored white-balance and white-point coefficients entirely and disables both. After clearing, a new `calibrateWhite()` is required to restore them.
- `clearBlackPoint()` is the inverse of `calibrateBlack()` — discards the black-point offsets and disables it.
- Both are nonisolated `async` (no throws) and are idempotent.

## White balance auto vs. locked — the gating rule

The white-balance chroma residual and white-point level are **only active when white balance is locked** (hardware mode is `.manual` or `.locked`). In **auto** white balance, the hardware gains move continuously, so a software chroma residual would chase them and become meaningless — the gate forces them off.

This gating is applied automatically at two points:

1. When you call ``CameraEngine/updateSettings(_:)`` with a mode change (e.g., returning WB to auto after a calibration).
2. When the camera opens (in `open()`) — white balance defaults to auto, so any persisted `wbChromaEnabled == true` starts disabled.

The gate only switches off. The stored coefficients are preserved, but locking white balance again does not switch them on. To bring the last calibration back without resampling, lock the gains and then enable both parts, the chroma residual first:

```swift
// Calibrate; this locks white balance.
let result = try await engine.calibrateWhite(whitePoint: true)

// Return to auto white balance; chroma and white point are forced off.
try await engine.updateSettings(.init(wbMode: .auto))

// Later, bring the calibration back.
try await engine.updateSettings(.init(wbMode: .manual))    // the calibrated gains again
try await engine.enableWhiteBalance()
try await engine.enableWhitePoint()
```

Use `.manual`, not `.locked`: `.manual` sets the calibrated gains, which the engine keeps until the camera is closed, while `.locked` holds the gains that auto white balance has just reached, and the coefficients do not fit those.

> Important: returning the camera to continuous auto white balance is a separate step from disabling the normalization toggles. Use ``CameraEngine/updateSettings(_:)`` with `wbMode: .auto` to transition the hardware; the software chroma and white point are gated automatically.

## Reading CalibrationResult

``CalibrationResult`` reports:

- ``CalibrationResult/before`` and ``CalibrationResult/after`` — the measured
  ``RgbSample`` (``RgbSample/r``, ``RgbSample/g``, ``RgbSample/b``) before the
  hardware gains were set, and with them locked.
- ``CalibrationResult/beforeGains`` and ``CalibrationResult/afterGains`` — the hardware
  gains at which each of the two was measured.
- ``CalibrationResult/converged`` — whether the hardware gains alone brought the patch
  within 4% of neutral.
- ``CalibrationResult/iterations`` — how many other gains were tried, 0 to 2.
- ``CalibrationResult/refusal`` — why `balanceWhite` changed nothing, or `nil`.
- ``CalibrationResult/sample`` — a ``CalibrationSample`` with the square that was
  read, in pixels (``CalibrationSample/region``) and as fractions
  (``CalibrationSample/normalizedRegion``), and the `Frame.timestampNs` of the last frame
  of each of the two readings.

## Convergence and failure

When ``CalibrationResult/converged`` is `false` and ``CalibrationResult/refusal`` is `nil`,
the hardware gains alone did not bring the patch within 4% of neutral, for example because
the lamp changed to one of another colour. The calibration is applied all the same, with a
colour-cast correction for what the gains left. A second call starts from the new gains and
brings them closer. A patch that is unsuitable for black point, and a white calibration that got no new
frame, are reported by **throwing**, and the calibration that was in force before the call
stays in force.
Handle thrown errors as a calibration failure
(<doc:09-observing-state-and-errors>).

## Reference integration

`ios_example_app/ios_example_app/UI/CalibrationViewModel.swift` calls
``CameraEngine/calibrateWhite(whitePoint:)`` and presents the ``CalibrationResult``.
