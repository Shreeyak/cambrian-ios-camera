# Camera settings CameraKit writes that change the picture

On the rear camera of an A16 iPad running iPadOS 27.2.1, the system blends each video frame of a still scene with
earlier frames to hide noise (temporal noise reduction). We found no setting an app can reach that turns this off. How
much it blends moving areas is unmeasured.

This lists the settings CameraKit writes to the camera and capture session for the main image processing. It does not
cover CameraKit's own GPU step, which mirrors frames and applies colour processing. Line numbers are for version 2.3.2
(`a0e91be`); `CS` is `CameraKit/Sources/CameraKit/CameraSession.swift`.

| Setting | Value | Where |
|---|---|---|
| Video HDR (two exposures in one frame) and its automatic adjustment | Off | `CS:148-150` at open, `CS:605-607` at size change |
| Stabilisation (warps frames to hide shake) | `.off` | `CS:294`, at open; not written again at size change, and not checked after one |
| Low-light boost (a mode for dim light) | Automatic enabling off, where supported | `CS:168`, at open; not written again at size change, and not checked after one |
| Pixel format | `420f` (8-bit, full range) | `CS:205-207` |
| Camera format (sensor mode) | Chosen by size and frame rate, preferring one without HDR support | `CS:449-461`, `CS:549` |
| Zoom (rescales the picture) | The caller's value | `CameraKit/Sources/CameraKit/SettingsLimits.swift:174` |

Left at the system's default:

- Global tone mapping (one brightness curve for the whole frame) stays off, so the system may brighten different
  regions by different amounts.
- Low-light video noise reduction (new in iPadOS 27) is not set. The A16 iPad reports it as unsupported.
- Lens-distortion correction is not set, so it is on wherever the camera supports it. The A16 iPad's rear camera does
  not.
- Colour space is not set. The formats measured on the A16 iPad offer only sRGB.

The full study, with measurements on an A16 iPad, target values and how to compare settings, is in the
Barreleye-Recorder repository at `docs/research/least-processed-frames.md`.
