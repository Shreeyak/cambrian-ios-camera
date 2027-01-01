# Calibration

White calibration (white balance and white level) and black calibration (black level and black
balance).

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

An `enable` call throws ``EngineError/whiteBalanceNotCalibrated`` when nothing is set.

A calibration can measure white factors of exactly 1, so ask what is set and do not infer it
from the values: ``ProcessingParameters/isWhiteBalanceSet`` and
``ProcessingParameters/isWhiteLevelSet``. A clear unsets, and so does a
``CameraEngine/setProcessingParams(_:)`` with ``ProcessingParameters/identity``. To change
another value and keep the calibration, change it on the value of
``CameraEngine/currentProcessingParametersSnapshot()``.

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

## Black calibration

The operator taps a spot that should be black, and
``CameraEngine/calibrateBlackPatch(at:)`` measures the patch there:

```swift
switch try await engine.calibrateBlackPatch(at: point) {
case .calibrated(let values):
    drawBox(values.sample.normalizedRegion)
case .refused(let refusal):
    show(refusal.message, refusal.advice)     // nothing has changed
}
```

The patch is the one of the white calibration. It is read on the image as the camera delivers
it, over 1.5 s of capture at every frame rate, and every pixel counts. In each frame the tallest
smoothed brightness peak below 64 of 255 that holds at least 5% of the patch is found, and the
black of each colour is the 95th percentile of the pixels within 10 of it. If every frame has
such a peak, the brightest frame counts. If only some do, at least 3, the darkest of them
counts, because the others show a lamp's light.

A refused call returns ``BlackCalibrationRefusal`` and changes nothing:

- `tooBright` — no such peak, or a colour's black is above 64.
- `coloured` — the blacks of the colours are more than 30 apart.
- `noNewPicture` — the camera delivered no new frame.

The black is subtracted from each channel in linear light, before the white balance, the white
level and the grade. It works with or without a white calibration. Whenever the black in force
changes, CameraKit works out the factors of the last white calibration again, without a new
measurement; read them from ``CameraEngine/currentProcessingParametersSnapshot()``.

A black measured with another exposure, ISO or white balance no longer fits, so calibrate again
after changing them.

### Black level and black balance

One tap measures both. The black level, ``ProcessingParameters/blackLevel``, is the smallest of
the three blacks and is subtracted from all channels. The black balance,
``ProcessingParameters/blackBalance``, is what each channel's black has above the level. Both
are in linear light; ``BlackCalibration`` gives them in camera values. Either can be 0 after a
calibration; ``ProcessingParameters/isBlackLevelSet`` and
``ProcessingParameters/isBlackBalanceSet`` say what is set.

| | Clear |
|---|---|
| Black balance | ``CameraEngine/clearBlackBalance()`` |
| Black level | ``CameraEngine/clearBlackLevel()`` |
| Both | ``CameraEngine/clearBlackPoint()`` |

``CameraEngine/disableBlackPoint()`` and ``CameraEngine/enableBlackPoint()`` switch both off and
on; `enable` throws ``EngineError/blackPointNotCalibrated`` when neither is set.

## Reference integration

`ios_example_app/ios_example_app/UI/CalibrationViewModel.swift` calls
``CameraEngine/calibrateWhitePatch(at:)`` and ``CameraEngine/calibrateBlackPatch(at:)`` with the
tapped point.
