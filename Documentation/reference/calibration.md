# Calibration

## CalibrationResult

*Struct*

```swift
struct CalibrationResult
```

Returned by `CameraEngine.calibrateWhite()`. The first four fields mirror the Pigeon contract's `CamCalibrationResult`.

### init(before:after:converged:iterations:sample:)

```swift
init(before: RgbSample, after: RgbSample, converged: Bool, iterations: Int, sample: CalibrationSample? = nil)
```

### after

```swift
let after: RgbSample
```

Colour of the sampled patch with the new hardware gains locked. Also measured on the uncorrected image: the colour-cast correction and the white point are computed from this value and are not included in it.

### before

```swift
let before: RgbSample
```

Colour of the sampled patch *before* the calibration was applied. Measured on the uncorrected image, so an earlier calibration does not show in it.

### converged

```swift
let converged: Bool
```

Whether the hardware gains brought the sampled patch close to neutral. Always `true` for a calibration without a sample point.

### iterations

```swift
let iterations: Int
```

How many times the hardware gains were set. Always `1` for a calibration without a sample point.

### sample

```swift
let sample: CalibrationSample?
```

Where and when the patch was read. `calibrateWhite` always sets it.

## CalibrationSample

*Struct*

```swift
struct CalibrationSample
```

The square of the image that a white calibration read, and the frames it read it from.

### init(region:imageSize:beforeTimestampNs:afterTimestampNs:)

```swift
init(region: Rect, imageSize: Size, beforeTimestampNs: Int64, afterTimestampNs: Int64)
```

### afterTimestampNs

```swift
let afterTimestampNs: Int64
```

`Frame.timestampNs` of the frame behind `CalibrationResult.after`.

### beforeTimestampNs

```swift
let beforeTimestampNs: Int64
```

`Frame.timestampNs` of the frame behind `CalibrationResult.before`.

### imageSize

```swift
let imageSize: Size
```

Size of the delivered frame, in pixels.

### normalizedRegion

```swift
var normalizedRegion: CGRect { get }
```

`region` as fractions of the image's width and height.

### region

```swift
let region: Rect
```

The square, in pixels of the delivered frame, from its top-left corner.

### region(around:in:)

```swift
static func region(around point: CGPoint?, in imageSize: Size) -> Rect
```

The square that a white calibration at `point` reads. `calibrateWhite(whitePoint:at:)` uses this function too, so an app can draw the square before the operator confirms it.

- Parameters:
- point: Centre of the square as fractions of the delivered frame, (0, 0) at its top-left corner and (1, 1) at its bottom-right one. Near an edge the square moves inwards until it fits. `nil`, or a coordinate that is not finite, is the centre.
- imageSize: Size of the delivered frame, in pixels.

## WhiteBalanceSnapshot

*Struct*

```swift
struct WhiteBalanceSnapshot
```

The white balance in force at one moment: the hardware's and CameraKit's own correction. `CameraEngine.whiteBalanceSnapshot()` reads it and `CameraEngine.restoreWhiteBalance(_:)` brings it back, for an app that lets the operator cancel a calibration.

### chroma

```swift
let chroma: RgbSample
```

Factors of the colour-cast correction, applied while `isChromaEnabled`.

### gains

```swift
let gains: WhiteBalanceGains?
```

The locked hardware gains, or `nil` while the camera adjusts them by itself.

### isChromaEnabled

```swift
let isChromaEnabled: Bool
```

### isWhitePointEnabled

```swift
let isWhitePointEnabled: Bool
```

### whitePointLevel

```swift
let whitePointLevel: Double
```

The brightness that becomes white, applied while `isWhitePointEnabled`.

## RgbSample

*Struct*

```swift
struct RgbSample
```

Per-channel trimmed-mean sample from the calibration center-patch sampler.

### init(r:g:b:)

```swift
init(r: Double, g: Double, b: Double)
```

### b

```swift
var b: Double
```

### g

```swift
var g: Double
```

### r

```swift
var r: Double
```

## WhiteBalanceGains

*Struct*

```swift
struct WhiteBalanceGains
```

### init(red:green:blue:)

```swift
init(red: Float, green: Float, blue: Float)
```

### blue

```swift
let blue: Float
```

### green

```swift
let green: Float
```

### red

```swift
let red: Float
```

## BlackPointDebug

*Struct*

```swift
struct BlackPointDebug
```

Per-channel black-point calibration diagnostics.

### init(keptCount:totalCount:r:g:b:)

```swift
init(keptCount: Int, totalCount: Int, r: BlackPointChannelStats, g: BlackPointChannelStats, b: BlackPointChannelStats)
```

### b

```swift
let b: BlackPointChannelStats
```

### g

```swift
let g: BlackPointChannelStats
```

### keptCount

```swift
let keptCount: Int
```

Pixels that passed the per-pixel near-black gate (all channels < threshold).

### r

```swift
let r: BlackPointChannelStats
```

### totalCount

```swift
let totalCount: Int
```

Total pixels in the sampled patch.

## BlackPointChannelStats

*Struct*

```swift
struct BlackPointChannelStats
```

Per-channel diagnostics from a black-point calibration (linear-normalization-stage). Surfaced to the demo app so an operator can see *why* a calibration produced the offset it did — e.g. a too-bright surface yields `keptCount == 0` and a high `maxGamma`, explaining a zero (no-op) black point.

### init(offsetLinear:meanGamma:minGamma:maxGamma:)

```swift
init(offsetLinear: Double, meanGamma: Double, minGamma: Double, maxGamma: Double)
```

### maxGamma

```swift
let maxGamma: Double
```

Max over ALL patch pixels (gamma) — if this exceeds the near-black threshold, those pixels were gated out.

### meanGamma

```swift
let meanGamma: Double
```

Mean of the *kept* (near-black) pixels, in gamma/display space (0…1).

### minGamma

```swift
let minGamma: Double
```

Min over ALL patch pixels (gamma) — shows how dark the darkest pixel was.

### offsetLinear

```swift
let offsetLinear: Double
```

The applied linear black-point offset (`mean + k·σ` over the kept pixels).
