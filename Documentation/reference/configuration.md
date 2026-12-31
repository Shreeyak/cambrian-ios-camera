# Configuration

## OpenConfiguration

*Struct*

```swift
struct OpenConfiguration
```

Startup arguments for CameraEngine.open(configuration:).

### init(cameraId:captureResolution:targetFps:cropRegion:cropEnabled:initialSettings:trackerHeight:captureOrientationAngleDeg:photoQualityPrioritization:binning:)

```swift
init(cameraId: String? = nil, captureResolution: Size? = nil, targetFps: Int? = nil, cropRegion: Rect? = nil, cropEnabled: Bool = false, initialSettings: CameraSettings? = nil, trackerHeight: Int? = nil, captureOrientationAngleDeg: CGFloat = 0, photoQualityPrioritization: PhotoQualityPrioritization = .speed, binning: BinningPreference = .automatic)
```

### binning

```swift
var binning: BinningPreference
```

Whether to open a binned format, an unbinned one, or the camera's first that fits. Stays in force until the camera is closed: `setResolution(size:)` and the reopen after a fault choose by it too. `SessionCapabilities.supportedFrameRates` says which sizes and frame rates each kind has. A combination that the camera does not have throws `EngineError.settingsConflict`. Without a `captureResolution`, the largest 4:3 size of the chosen kind is opened. Open-time only — change it by close + reopen.

### cameraId

```swift
var cameraId: String?
```

### captureOrientationAngleDeg

```swift
var captureOrientationAngleDeg: CGFloat
```

Capture-buffer rotation in degrees, applied to the video/photo connections via `videoRotationAngle`. This rotates the *delivered pixel buffers* themselves, so every lane (preview, processed, tracker) and stills inherit it consistently. Valid values are `0` / `90` / `180` / `270`; an unsupported angle throws at `open()`. A host that locks its UI to landscape-left, for example, passes `180` so the delivered frame reads upright.

### captureResolution

```swift
var captureResolution: Size?
```

### cropEnabled

```swift
var cropEnabled: Bool
```

Whether the output is cropped at open. Separates crop *policy* from *geometry* (camera-crop-config). When `cropRegion` is set, that rect is the configured crop and is applied regardless of this flag. Defaults to `false` (full-frame output).

### cropRegion

```swift
var cropRegion: Rect?
```

### initialSettings

```swift
var initialSettings: CameraSettings?
```

Hardware settings to apply during session setup, before the first frame is delivered. Folds the Pigeon contract's `open(cameraId, settings)` shape into CameraKit's structural `OpenConfiguration` so the requested settings are live from frame one (no defaults-then-snap flicker). Applied via the same `updateSettings` merge+coupling+commit path after `setupSession` returns and before the first `startRunning`.

### photoQualityPrioritization

```swift
var photoQualityPrioritization: PhotoQualityPrioritization
```

ISP still-photo quality/latency trade-off for `captureNaturalPicture` / `captureNaturalPictureBuffer` (the `AVCapturePhotoOutput` one-shot). Defaults to `.speed`, the only level that keeps a manual exposure time and ISO at every capture size. `captureImage` reads the latest processed frame and is unaffected. See `PhotoQualityPrioritization`.

### targetFps

```swift
var targetFps: Int?
```

Target capture frame rate, locked in every mode (preview / still / recording). Any integer is accepted but is validated at `open()` against the selected resolution's live `videoSupportedFrameRateRanges` — an unsupported `(captureResolution, targetFps)` pair throws `EngineError.settingsConflict` naming the frame rates valid for that resolution (the valid set is discoverable via `SessionCapabilities`, including slow-mo rates where a binned format supports them). Frame rate and resolution are independent: choosing a lower `targetFps` does not enlarge the default resolution. Because a frame's exposure cannot exceed its frame duration, `targetFps` also caps the max usable manual exposure at `1/targetFps`; open at a lower `targetFps` for longer exposures. Open-time only — change it by close + reopen.

### trackerHeight

```swift
var trackerHeight: Int?
```

Target height (px) of the downsampled `tracker` lane. The tracker width is derived to preserve the output (processed) lane's aspect ratio — the two lanes must share an aspect so a motion vector measured on the tracker scales linearly to the processed frame. `nil` uses the package default. Clamped to `2... outputHeight` (the lane is a downsample, never an upscale) and rounded down to an even value.

## SessionCapabilities

*Struct*

```swift
struct SessionCapabilities
```

### init(supportedSizes:supportedFrameRates:activeFrameRate:activeCaptureResolution:activeCropRegion:streamPixelFormat:isoRange:exposureDurationRangeNs:focusRange:zoomRange:evCompensationRange:trackerResolution:isActiveFormatBinned:isGlobalToneMappingEnabled:)

```swift
init(supportedSizes: [Size], supportedFrameRates: [FrameRateRange] = [], activeFrameRate: Int = 30, activeCaptureResolution: Size, activeCropRegion: Rect, streamPixelFormat: String, isoRange: ClosedRange<Float>, exposureDurationRangeNs: ClosedRange<Int64>, focusRange: ClosedRange<Double>, zoomRange: ClosedRange<Double>, evCompensationRange: ClosedRange<Float>, trackerResolution: Size, isActiveFormatBinned: Bool = false, isGlobalToneMappingEnabled: Bool = false)
```

### activeCaptureResolution

```swift
let activeCaptureResolution: Size
```

### activeCropRegion

```swift
let activeCropRegion: Rect
```

### activeFrameRate

```swift
let activeFrameRate: Int
```

The frame rate the session is locked to (the resolved `OpenConfiguration.targetFps`).

### evCompensationRange

```swift
let evCompensationRange: ClosedRange<Float>
```

`AVCaptureDevice.minExposureTargetBias`... `maxExposureTargetBias`. Reported in EV stops (signed).

### exposureDurationRangeNs

```swift
let exposureDurationRangeNs: ClosedRange<Int64>
```

### focusRange

```swift
let focusRange: ClosedRange<Double>
```

Lens-position range — always `0.0...1.0` on iOS. `AVCaptureDevice.lensPosition` is normalized, not real diopters. Kept for shape parity with the Pigeon contract's `focusMin`/`focusMax`.

### isActiveFormatBinned

```swift
let isActiveFormatBinned: Bool
```

Whether the camera runs a binned format. With `BinningPreference.automatic` this is how to learn which kind was chosen.

### isGlobalToneMappingEnabled

```swift
let isGlobalToneMappingEnabled: Bool
```

Whether one tone curve applies to the whole picture. The engine switches this on with every format. `false` means the camera did not take it, and `CameraEngine.errorStream()` carries a warning.

### isoRange

```swift
let isoRange: ClosedRange<Float>
```

### streamPixelFormat

```swift
let streamPixelFormat: String
```

Always `"BGRA8"` (`kCVPixelFormatType_32BGRA`, `.bgra8Unorm`) — Apple's `CVMetalTextureCache`-canonical 32-bit RGBA-family format on iOS, and the single delivery format for every lane and every surface type. The **texture accessors** — `currentProcessedTexture()`, `currentTrackerTexture()` — return the same BGRA8 IOSurface as the matching `currentPixelBuffer(stream:)`. RGBA16F survives only as an internal Metal-compute intermediate (the camera is 8-bit-locked, so float precision buys nothing at the boundary). Note this is **not** the camera *source* format (YUV `420f`, converted by MetalPipeline Pass-1).

### supportedFrameRates

```swift
let supportedFrameRates: [FrameRateRange]
```

Frame-rate ranges supported per resolution, live from the device's 420f formats. Includes slow-mo where offered. A caller reads this to pick a valid `(captureResolution, targetFps, binning)` before `open()`. It lists every format, whatever `OpenConfiguration.binning` was. See `FrameRateRange`.

### supportedSizes

```swift
let supportedSizes: [Size]
```

### trackerResolution

```swift
let trackerResolution: Size
```

Effective (clamped and even-rounded) tracker lane resolution. Derived from `OpenConfiguration.trackerHeight` (height-driven, aspect-preserved against the primary output size, clamped `2…primaryHeight`, rounded to even). When `trackerHeight == primaryHeight`, this equals `activeCaptureResolution` and the tracker is produced by a 1:1 copy with no resampling.

### zoomRange

```swift
let zoomRange: ClosedRange<Double>
```

`AVCaptureDevice.minAvailableVideoZoomFactor`... `maxAvailableVideoZoomFactor`. Returned for the active format.

## PhotoQualityPrioritization

*Enum*

```swift
enum PhotoQualityPrioritization
```

ISP still-photo quality/latency trade-off. Maps 1:1 to `AVCapturePhotoOutput.QualityPrioritization`. `.speed` (default) keeps a manual exposure time and ISO. `.balanced` and `.quality` allow the system more still processing, and with it another exposure. Applies to the natural still capture (`captureNaturalPicture` / `captureNaturalPictureBuffer`); `captureImage` reads the latest processed frame and is unaffected. Measured on an iPad (A16) in a dim room: at 4032x3024, `.balanced` and `.quality` replaced a manual exposure time and ISO in every photo, for example 0.25 ms at ISO 752 by 10 ms at ISO 20, and a photo took 0.7 s instead of 0.08 s. At 3840x2160 and 1920x1080 the three levels gave the same exposure.

### init(rawValue:)

```swift
init?(rawValue: String)
```

### PhotoQualityPrioritization.balanced

```swift
case balanced
```

### PhotoQualityPrioritization.quality

```swift
case quality
```

### PhotoQualityPrioritization.speed

```swift
case speed
```

## FrameRateRange

*Struct*

```swift
struct FrameRateRange
```

A capture resolution paired with a frame-rate range it supports. One entry per (size, `videoSupportedFrameRateRanges` range) the device offers as a full-range 420f format, so a size can appear more than once — e.g. a full-FOV `1–60` range and a binned slow-mo `2–240` range at the same dimensions (configurable-frame-rate). `minFps`/`maxFps` are the inclusive integer bounds a caller may pass as `OpenConfiguration.targetFps` for that resolution.

### init(size:minFps:maxFps:isBinned:)

```swift
init(size: Size, minFps: Int, maxFps: Int, isBinned: Bool = false)
```

### isBinned

```swift
let isBinned: Bool
```

Whether the format with this range is a binned one. `OpenConfiguration.binning` selects between the entries of a size.

### maxFps

```swift
let maxFps: Int
```

### minFps

```swift
let minFps: Int
```

### size

```swift
let size: Size
```

## BinningPreference

*Enum*

```swift
enum BinningPreference
```

Which of the camera's formats to open at a size, by how they read the sensor. A binned format joins neighbouring photosites of the sensor into one pixel. It is read out faster, so a moving picture is less slanted, and it shows less fine detail than an unbinned format of the same size. The ISO range, the exposure range and the largest photo can differ as well.

### init(rawValue:)

```swift
init?(rawValue: String)
```

### BinningPreference.automatic

```swift
case automatic
```

The camera's first format with the size and the frame rate, whether it is binned or not. On the iPad (A16) that is an unbinned format up to 60 frames per second and a binned one at 120 and 240.

### BinningPreference.binned

```swift
case binned
```

Only binned formats.

### BinningPreference.unbinned

```swift
case unbinned
```

Only formats that are not binned.

## StreamConfiguration

*Struct*

```swift
struct StreamConfiguration
```

Active stream configuration emitted on `CameraEngine.streamConfigurationStream()`. Fires after `setResolution(...)` resolves to a new camera stream size or after `setCropRegion(...)` mutates the active crop.

### init(activeCaptureResolution:activeCropRegion:isGlobalToneMappingEnabled:)

```swift
init(activeCaptureResolution: Size, activeCropRegion: Rect, isGlobalToneMappingEnabled: Bool = false)
```

### activeCaptureResolution

```swift
let activeCaptureResolution: Size
```

### activeCropRegion

```swift
let activeCropRegion: Rect
```

### isGlobalToneMappingEnabled

```swift
let isGlobalToneMappingEnabled: Bool
```

As `SessionCapabilities.isGlobalToneMappingEnabled`.

## Size

*Struct*

```swift
struct Size
```

### init(width:height:)

```swift
init(width: Int, height: Int)
```

### height

```swift
let height: Int
```

### width

```swift
let width: Int
```

## Rect

*Struct*

```swift
struct Rect
```

### init(x:y:width:height:)

```swift
init(x: Int, y: Int, width: Int, height: Int)
```

### height

```swift
let height: Int
```

### width

```swift
let width: Int
```

### x

```swift
let x: Int
```

### y

```swift
let y: Int
```
