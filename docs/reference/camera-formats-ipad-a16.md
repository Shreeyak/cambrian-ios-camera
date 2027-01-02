# Camera formats of the A16 iPad's rear wide camera

Recorded 2026-12-30 on iPadOS 27.2.1. A camera format is one of the sensor's modes: frame size, frame rates, pixel
storage and available features. This camera offers 48. The best combination of format and settings for our applications
is still to be investigated; this table is the starting point.

## What the columns mean

- **Index**: the format's position in `AVCaptureDevice.formats` on this iPad and system version.
- **Pixels**: `420f` stores brightness and colour in 8 bits over the full range 0 to 255; `420v` over the narrower
  video range.
- **Binned**: neighbouring sensor pixels are combined into one (`isVideoBinned`).
- **Video HDR**: the format can combine two exposures into one frame (`isVideoHDRSupported`).
- **Photo quality**: the format supports the highest still quality (`isHighestPhotoQualitySupported`).
- **Largest still**: the largest still size the format offers in `supportedMaxPhotoDimensions`, when it differs from the
  video size.

## Hidden descriptions

Each format also carries an unpublished description, a dictionary of named entries. All 48 were read. No entry name
refers to noise reduction, temporal filtering, image control, fusion or sharpening. The test compared values only for
entry names that mention noise reduction, image control, fusion, HDR, binning or sharpening. Three such entries differ
between formats:

| Hidden entry | Present in formats |
|---|---|
| `HDRSupported` | 46, 47 |
| `VideoIsBinned` | 8-9, 18-23, 28-31, 36-37 |
| `SIFRBinningFactor` | 8-9, 18-23, 28-31, 36-37 |

The values of the other entries (size, sensor crop, frame rates and so on) were not logged. The public Video HDR flag
in the table below is set on more formats than carry the hidden `HDRSupported` entry; what the hidden entry means is
unknown.

## The 48 formats

| Index | Size | Frames per second | Pixels | Binned | Video HDR | Photo quality | Largest still |
|---|---|---|---|---|---|---|---|
| 0 | 192x144 | 1-60 | 420v | no | no | no | 4032x3024 |
| 1 | 192x144 | 1-60 | 420f | no | no | no | 4032x3024 |
| 2 | 352x288 | 1-60 | 420v | no | no | no | 3696x3024 |
| 3 | 352x288 | 1-60 | 420f | no | no | no | 3696x3024 |
| 4 | 480x360 | 1-60 | 420v | no | no | no | 4032x3024 |
| 5 | 480x360 | 1-60 | 420f | no | no | no | 4032x3024 |
| 6 | 640x480 | 1-60 | 420v | no | no | no | 4032x3024 |
| 7 | 640x480 | 1-60 | 420f | no | no | no | 4032x3024 |
| 8 | 640x480 | 2-60 | 420v | yes | no | no | 2016x1512 |
| 9 | 640x480 | 2-60 | 420f | yes | no | no | 2016x1512 |
| 10 | 960x540 | 1-60 | 420v | no | no | no | 4224x2376 |
| 11 | 960x540 | 1-60 | 420f | no | no | no | 4224x2376 |
| 12 | 1024x768 | 1-60 | 420v | no | no | no | 4032x3024 |
| 13 | 1024x768 | 1-60 | 420f | no | no | no | 4032x3024 |
| 14 | 1280x720 | 1-30 | 420v | no | yes | no | 4224x2376 |
| 15 | 1280x720 | 1-30 | 420f | no | yes | no | 4224x2376 |
| 16 | 1280x720 | 1-60 | 420v | no | no | no | 4224x2376 |
| 17 | 1280x720 | 1-60 | 420f | no | no | no | 4224x2376 |
| 18 | 1280x720 | 2-60 | 420v | yes | no | no | 2112x1188 |
| 19 | 1280x720 | 2-60 | 420f | yes | no | no | 2112x1188 |
| 20 | 1280x720 | 2-240 | 420v | yes | no | no | same |
| 21 | 1280x720 | 2-240 | 420f | yes | no | no | same |
| 22 | 1440x1080 | 2-60 | 420v | yes | no | no | 2016x1512 |
| 23 | 1440x1080 | 2-60 | 420f | yes | no | no | 2016x1512 |
| 24 | 1920x1080 | 1-30 | 420v | no | yes | no | 4224x2376 |
| 25 | 1920x1080 | 1-30 | 420f | no | yes | no | 4224x2376 |
| 26 | 1920x1080 | 1-60 | 420v | no | no | no | 4224x2376 |
| 27 | 1920x1080 | 1-60 | 420f | no | no | no | 4224x2376 |
| 28 | 1920x1080 | 2-60 | 420v | yes | no | no | 2112x1188 |
| 29 | 1920x1080 | 2-60 | 420f | yes | no | no | 2112x1188 |
| 30 | 1920x1080 | 2-240 | 420v | yes | no | no | same |
| 31 | 1920x1080 | 2-240 | 420f | yes | no | no | same |
| 32 | 1920x1440 | 1-30 | 420v | no | yes | no | 4032x3024 |
| 33 | 1920x1440 | 1-30 | 420f | no | yes | no | 4032x3024 |
| 34 | 1920x1440 | 1-60 | 420v | no | no | no | 4032x3024 |
| 35 | 1920x1440 | 1-60 | 420f | no | no | no | 4032x3024 |
| 36 | 1920x1440 | 2-60 | 420v | yes | no | no | 2016x1512 |
| 37 | 1920x1440 | 2-60 | 420f | yes | no | no | 2016x1512 |
| 38 | 2592x1944 | 1-30 | 420v | no | yes | no | 4032x3024 |
| 39 | 2592x1944 | 1-30 | 420f | no | yes | no | 4032x3024 |
| 40 | 3264x2448 | 1-30 | 420v | no | yes | no | 4032x3024 |
| 41 | 3264x2448 | 1-30 | 420f | no | yes | no | 4032x3024 |
| 42 | 3840x2160 | 1-30 | 420v | no | yes | no | 4224x2376 |
| 43 | 3840x2160 | 1-30 | 420f | no | yes | no | 4224x2376 |
| 44 | 3840x2160 | 1-60 | 420v | no | no | no | same |
| 45 | 3840x2160 | 1-60 | 420f | no | no | no | same |
| 46 | 4032x3024 | 1-30 | 420v | no | yes | yes | same |
| 47 | 4032x3024 | 1-30 | 420f | no | yes | yes | same |

Every format offers only the sRGB colour space. None offers raw stills once the app chooses it by hand; raw stills
appear only under the photo preset (the camera's still-photo mode, `AVCaptureSession.Preset.photo`).

## Source

Device tests on branch `probe-exposure` (local and not merged): `RawAndHighSpeedDeviceTests` logged the table
(`[rawcap]` lines), and the test "hidden format descriptions" in `BlendingSwitchDeviceTests` read the hidden entries
(`[tnr]` lines).
