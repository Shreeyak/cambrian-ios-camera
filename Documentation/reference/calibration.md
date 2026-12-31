# Calibration

## WhiteCalibrationResult

*Enum*

```swift
enum WhiteCalibrationResult
```

What `CameraEngine.calibrateWhitePatch(at:)` did.

### WhiteCalibrationResult.calibrated(_:)

```swift
case calibrated(WhiteCalibration)
```

The white balance and the white level are in force.

### WhiteCalibrationResult.refused(_:)

```swift
case refused(WhiteCalibrationRefusal)
```

Nothing changed: the white balance and the white level are as they were before the call.

## WhiteCalibration

*Struct*

```swift
struct WhiteCalibration
```

The values that one patch gave.

### init(gains:chroma:level:spot:peak:gainChanges:sample:)

```swift
init(gains: WhiteBalanceGains, chroma: RgbSample, level: Double, spot: RgbSample, peak: Double, gainChanges: Int, sample: CalibrationSample)
```

### chroma

```swift
let chroma: RgbSample
```

The factors on the light that remove the colour the gains leave; green is 1. They are `ProcessingParameters.wbChromaR`, `wbChromaG` and `wbChromaB`.

### gainChanges

```swift
let gainChanges: Int
```

How often the hardware gains changed, from 0 to 2.

### gains

```swift
let gains: WhiteBalanceGains
```

The hardware gains that are locked.

### level

```swift
let level: Double
```

The factor on the light that lifts `peak` to 200 of 255, from 1 to 2. It is `ProcessingParameters.whitePointLevel`.

### peak

```swift
let peak: Double
```

The most frequent brightness of the patch after `chroma`, from 0 to 1.

### sample

```swift
let sample: CalibrationSample
```

Where and when the patch was read.

### spot

```swift
let spot: RgbSample
```

The colour of the patch at `gains`, as the camera delivers it, gamma-encoded from 0 to 1.

## WhiteCalibrationRefusal

*Struct*

```swift
struct WhiteCalibrationRefusal
```

Why `CameraEngine.calibrateWhitePatch(at:)` changed nothing, in words for the operator.

### init(code:)

```swift
init(code: Code)
```

### init(rawValue:)

```swift
init?(rawValue: String)
```

### WhiteCalibrationRefusal.Code.coloured

```swift
case coloured
```

The patch has a colour that a lamp does not give to a grey surface.

### WhiteCalibrationRefusal.Code.noClearPeak

```swift
case noClearPeak
```

The patch has no brightness that at least 40% of it shares.

### WhiteCalibrationRefusal.Code.noNewPicture

```swift
case noNewPicture
```

The camera delivered no new frame to measure.

### WhiteCalibrationRefusal.Code.tooBright

```swift
case tooBright
```

More than 30% of the patch is too close to full, so its colour is lost.

### WhiteCalibrationRefusal.Code.tooDark

```swift
case tooDark
```

The patch is too dark to tell its colour, or its brightness is below half of white.

### advice

```swift
var advice: String { get }
```

What the operator can do, as a full sentence.

### code

```swift
let code: Code
```

### errorDescription

```swift
var errorDescription: String? { get }
```

### message

```swift
var message: String { get }
```

What is wrong, as a full sentence.

### WhiteCalibrationRefusal.Code

```swift
enum Code
```

## CalibrationSample

*Struct*

```swift
struct CalibrationSample
```

The patch of the image that a white calibration reads, and the frames it read it from.

### init(region:imageSize:firstTimestampNs:lastTimestampNs:)

```swift
init(region: Rect, imageSize: Size, firstTimestampNs: Int64, lastTimestampNs: Int64)
```

### patchFraction

```swift
static let patchFraction: Double
```

Width and height of the patch as fractions of the image's width and height.

### firstTimestampNs

```swift
let firstTimestampNs: Int64
```

`Frame.timestampNs` of the first frame that was measured.

### imageSize

```swift
let imageSize: Size
```

Size of the delivered frame, in pixels.

### lastTimestampNs

```swift
let lastTimestampNs: Int64
```

`Frame.timestampNs` of the last frame that was measured.

### normalizedRegion

```swift
var normalizedRegion: CGRect { get }
```

`region` as fractions of the image's width and height.

### region

```swift
let region: Rect
```

The patch, in pixels of the delivered frame, from its top-left corner.

### region(around:in:)

```swift
static func region(around point: CGPoint, in imageSize: Size) -> Rect
```

The patch that a white calibration at `point` reads. `calibrateWhitePatch(at:)` uses this function too, so an app can draw exactly the patch.

- Parameters:
- point: Centre of the patch as fractions of the delivered frame, (0, 0) at its top-left corner and (1, 1) at its bottom-right one. Near an edge the patch moves inwards, at its full size, until it fits. A coordinate that is not finite counts as 0.
- imageSize: Size of the delivered frame, in pixels. With a crop that is the size of the crop.

## WhiteBalanceSnapshot

*Struct*

```swift
struct WhiteBalanceSnapshot
```

The white balance in force at one moment: the hardware's and CameraKit's own correction. `CameraEngine.whiteBalanceSnapshot()` reads it and `CameraEngine.restoreWhiteBalance(_:)` brings it back, for an app that lets the operator undo a calibration.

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

The factor on the light of the white level, applied while `isWhitePointEnabled`.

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
