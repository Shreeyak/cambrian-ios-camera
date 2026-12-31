# Calibration

White calibration (white balance and white level) and black-point calibration.

Assumes you have read <doc:06-controlling-the-camera>.

Each calibration is one call that measures, computes and applies. Separate calls switch the
stored values off and on, and clear them.

## White calibration

The operator taps a white or grey spot, such as blank glass, and
``CameraEngine/calibrateWhitePatch(at:)`` measures the patch there:

```swift
switch try await engine.calibrateWhitePatch(at: point) {
case .calibrated(let values):
    drawBox(values.sample.normalizedRegion)
case .refused(let refusal):
    show(refusal.message, refusal.advice)     // nothing has changed
}
```

### The patch

The patch is 0.2 of the image's width by 0.2 of its height, centred on the point. Near an
edge it keeps its size and moves inwards. The point is a fraction of the delivered frame's
width and height: (0, 0) is the top-left corner of the image that your app displays and
(1, 1) the bottom-right one. A crop and the mirroring that CameraKit applies are already
part of that image, so do not convert for them.

``CalibrationSample/region(around:in:)`` gives the rectangle that a calibration reads, so an
app can draw exactly that.

### What is measured

Both values come from the image as the camera delivers it, without CameraKit's own
corrections, so an earlier calibration does not affect a new one.

- A pixel with a channel of 250 of 255 or more, or 15 or less, is left out. A patch with
  more than 30% of such pixels is refused. Frames that a flickering lamp leaves too dark for
  this do not count, as long as a quarter of the frames are lit.
- **White balance.** CameraKit starts from the automatic white balance gains that were in
  force before the first calibration, and changes the locked hardware gains at most twice,
  trying each on 0.2 s of capture. A clearly coloured patch is refused before any gain
  changes. The balance is then the mean light of the kept pixels over 1.5 s of capture, at
  every frame rate, and software factors with green as the anchor remove what the gains
  leave.
- **White level.** In the same 1.5 s, each frame's most frequent brightness is found
  (BT.601 luma, smoothed). The highest of them is lifted to 200 of 255 by one factor on the
  light, from 1 to 2.

A call takes about 2 to 4 s: longer when the gains have to change, and at low frame rates.

### Refusals

A refused call returns ``WhiteCalibrationRefusal``, with a `message` and `advice` to show,
and leaves the white balance and the white level as they were. Its
``WhiteCalibrationRefusal/code`` is one of:

- `tooBright` — more than 30% of the patch is left out, mostly full pixels.
- `tooDark` — more than 30% is left out as dark in more than three quarters of the frames,
  no channel reaches 50 of 255, or the brightness peak is below 128.
- `noClearPeak` — fewer than 40% of the kept pixels are within 10 of the brightness peak.
- `coloured` — the patch has a colour that a lamp does not give to a grey surface.
- `noNewPicture` — the camera delivered no new frame.

### Cancelling

While a calibration runs, cancel the `Task` that called it. The calibration stops, brings
back the earlier gains and corrections, and throws `CancellationError`.

To undo a calibration that has succeeded, read the white balance before it and restore it:

```swift
let before = try await engine.whiteBalanceSnapshot()
_ = try await engine.calibrateWhitePatch(at: point)
try await engine.restoreWhiteBalance(before)
```

The ``WhiteBalanceSnapshot`` holds the hardware's white balance (automatic, or the locked
gains), the colour-cast correction and the white level.

While a calibration, a restore or a clear runs, the calls that calibrate, read, clear or
change the white balance throw ``EngineError/calibrationInProgress``.

### Balance and level are separate

| | Switch off and on | Clear |
|---|---|---|
| White balance | ``CameraEngine/disableWhiteBalance()``, ``CameraEngine/enableWhiteBalance()`` | ``CameraEngine/clearWhiteBalance()``: automatic white balance returns |
| White level | ``CameraEngine/disableWhitePoint()``, ``CameraEngine/enableWhitePoint()`` | ``CameraEngine/clearWhiteLevel()`` |

An `enable` call throws ``EngineError/whiteBalanceNotCalibrated`` when there is no stored
value.

The colour-cast correction is in force only while the hardware white balance is locked, so
returning to automatic white balance (`wbMode: .auto`) switches it off. The white level stays
on. To bring a calibration back, lock its gains and switch the correction on:

```swift
try await engine.updateSettings(.init(wbMode: .manual))    // the calibrated gains again
try await engine.enableWhiteBalance()
```

Use `.manual`, not `.locked`: `.manual` sets the calibrated gains, which the engine keeps
through a close and reopen, while `.locked` holds the gains that automatic white balance has
just reached.

## Black-point calibration

``CameraEngine/calibrateBlack()`` derives a per-channel linear black point from a
dark field and applies it (subtracted in linear light, before the grade — a
dark-field/pedestal subtraction, *not* a range-stretching levels black point).
Point the camera at a uniformly dark/black field, then call it. It **throws**
``EngineError/blackPointCalibrationFailed(reason:)`` when the field isn't dark
enough — too little of the sampled patch reads as near-black — leaving any
existing black point untouched. `calibrationPatchSizePx` is the size of its patch,
in the centre of the image.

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

## Reference integration

`ios_example_app/ios_example_app/UI/CalibrationViewModel.swift` calls
``CameraEngine/calibrateWhitePatch(at:)`` with the tapped point.
