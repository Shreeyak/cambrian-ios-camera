# Image Processing

## ProcessingParameters

*Struct*

```swift
struct ProcessingParameters
```

GPU color-processing shader parameters. All fields required.

### init(brightness:contrast:saturation:gamma:blackPointR:blackPointG:blackPointB:blackPointEnabled:wbChromaR:wbChromaG:wbChromaB:wbChromaEnabled:whitePointLevel:whitePointEnabled:)

```swift
init(brightness: Double = 0.0, contrast: Double = 0.0, saturation: Double = 0.0, gamma: Double = 1.0, blackPointR: Double = 0.0, blackPointG: Double = 0.0, blackPointB: Double = 0.0, blackPointEnabled: Bool = false, wbChromaR: Double = 1.0, wbChromaG: Double = 1.0, wbChromaB: Double = 1.0, wbChromaEnabled: Bool = false, whitePointLevel: Double = 1.0, whitePointEnabled: Bool = false)
```

### init(from:)

```swift
init(from decoder: any Decoder) throws
```

Migration-safe decode: old `…v2` blobs predate the normalization fields, and Swift's synthesized `Decodable` throws on missing keys. Decoding every field via `decodeIfPresent` with the identity default keeps persisted brightness/contrast/saturation/gamma *values* (so settings don't reset) while normalization fields default to identity/disabled. This does NOT preserve the old operation order: the order is linear normalization (WB / white point / black point) then the gamma-space grade. Legacy `blackR/G/B` keys in old blobs are ignored (the legacy black-balance was removed — a breaking change); the linear black point is recalibrated fresh.

### identity

```swift
static let identity: ProcessingParameters
```

### blackBalance

```swift
var blackBalance: RgbSample { get }
```

The black balance: what each channel's black has above `blackLevel`. `CameraEngine.clearBlackBalance()` removes it and keeps `blackLevel`.

### blackLevel

```swift
var blackLevel: Double { get }
```

The black level: the part of the black that all channels share, the smallest of the three. `CameraEngine.clearBlackLevel()` removes it and keeps `blackBalance`.

### blackPointB

```swift
var blackPointB: Double
```

### blackPointEnabled

```swift
var blackPointEnabled: Bool
```

### blackPointG

```swift
var blackPointG: Double
```

### blackPointR

```swift
var blackPointR: Double
```

Per-channel black, as light (sRGB-decoded), that is subtracted from each pixel (identity `0`). Folded into the normalization affine `b` term when `blackPointEnabled`. `CameraEngine.calibrateBlackPatch(at:)` measures it. It is the sum of the black level, `blackLevel`, and the black balance, `blackBalance`.

### brightness

```swift
var brightness: Double
```

### contrast

```swift
var contrast: Double
```

Contrast adjustment in `[-1, 1]`, `0.0` = identity. Linear scale around the 0.5 luma midpoint via a `1 + contrast` multiplier: `-1.0` = fully flat grey, `+1.0` = 2× contrast. Shares the `[-1, 1]` / `0.0`-identity convention with `brightness` and `saturation`. See `Shaders/ColorShaders.metal`.

### gamma

```swift
var gamma: Double
```

### isBlackBalanceSet

```swift
var isBlackBalanceSet: Bool { get }
```

Whether a black balance is set, which a calibration can measure as 0 in every channel.

### isBlackLevelSet

```swift
var isBlackLevelSet: Bool { get }
```

Whether a black level is set, which a calibration can measure as 0.

### isWhiteBalanceSet

```swift
var isWhiteBalanceSet: Bool { get }
```

Whether colour-cast factors are set, which a calibration can measure as 1.

### isWhiteLevelSet

```swift
var isWhiteLevelSet: Bool { get }
```

Whether a white level is set, which a calibration can measure as 1.

### saturation

```swift
var saturation: Double
```

### wbChromaB

```swift
var wbChromaB: Double
```

### wbChromaEnabled

```swift
var wbChromaEnabled: Bool
```

### wbChromaG

```swift
var wbChromaG: Double
```

### wbChromaR

```swift
var wbChromaR: Double
```

Per-channel white-balance chroma residual gain (identity `1`). Brightness-preserving cast neutralization applied on top of the locked hardware gains; gated to manual WB mode (identity in auto — enforced by `CameraEngine`, so the stored value is always "effective"). Folded into the affine `a` term when `wbChromaEnabled`.

### whitePointEnabled

```swift
var whitePointEnabled: Bool
```

### whitePointLevel

```swift
var whitePointLevel: Double
```

White level: one factor on the light of every channel (identity `1`). `CameraEngine.calibrateWhitePatch(at:)` sets it to lift the patch to 200 of 255. It applies with or without `wbChroma`, also in automatic white balance.
