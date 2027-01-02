# Camera settings CameraKit writes that change the picture

On the rear wide camera of an A16 iPad running iPadOS 27.2.1 (measured 2026-12-30), the system builds each video frame
partly from earlier frames to hide noise (temporal noise reduction, called "blending" here). On moving content the
earlier frames weigh less. CameraKit leaves the blending on. An unpublished setting switches it off.

## What CameraKit writes

The table lists the settings that change how the system processes a frame. CameraKit also writes exposure, ISO, focus,
white balance, frame duration and rotation, which are not listed. Its own GPU step, which mirrors frames and applies
colour processing, is not covered either. Line numbers are for version 2.3.2 (`a0e91be`); `CS` is
`CameraKit/Sources/CameraKit/CameraSession.swift`.

| Setting | Value | Where |
|---|---|---|
| Video HDR (two exposures in one frame) and its automatic adjustment | Off | `CS:148-150` at open, `CS:605-607` at size change |
| Stabilisation (warps frames to hide shake) | `.off` | `CS:294`, at open; not written again at size change, and not checked after one |
| Low-light boost (a mode for dim light) | Automatic enabling off, where supported | `CS:168`, at open; not written again at size change, and not checked after one |
| Pixel format | `420f` (8-bit, full range) | `CS:205-207` |
| Camera format (sensor mode) | Chosen by size and frame rate, preferring one without HDR support | `CS:449-461`, `CS:549` |
| Zoom (rescales the picture) | The caller's value | `CameraKit/Sources/CameraKit/SettingsLimits.swift:174` |

Left unwritten, so at the system's default:

- Global tone mapping (one brightness curve for the whole frame). It is off by default, which lets the system brighten
  different regions by different amounts. A value of on can outlast the camera session that set it.
- Low-light video noise reduction (new in iPadOS 27). The A16 iPad reports it as unsupported.
- Lens-distortion correction, so it is on wherever the camera supports it. The A16 iPad's rear camera does not.
- Colour space. The formats on the A16 iPad offer only sRGB.
- `imageControlMode`, so frames are blended.

## Switching the blending off (unpublished, not used by CameraKit)

`imageControlMode` is not in the SDK, so call it by selector (the test `BlendingSwitchDeviceTests` on the local branch
`probe-exposure` shows how). Ask `isImageControlModeSupported:` for 4 first, because an unsupported value raises an
Objective-C exception that Swift cannot catch. With the device locked for configuration, set
`automaticallyAdjustsImageControlMode` to false and then `imageControlMode` to 4, before `startRunning` or followed by a
format change; set while frames are flowing, it has no effect until the next rebuild. To restore, set the mode to 0 and
the automatic flag to true, and rebuild again.

- **Gain:** the likeness of noise in successive frames of a still scene (0 unrelated, 1 identical) falls from 0.63 to
  −0.01 at 4032x3024 and 30 frames per second.
- **Cost:** noise rises 1.9 to 2.6 times there (still scene, ISO 55 to 144; 1.7 at 1080p30, 1.4 at 1080p60), sharp edges
  widen and fine detail measures about half as strong (how much of that is only removed sharpening is unknown), and
  processed stills get about 3.4 times noisier.
- **Risk:** any system update may change it, its values are undocumented, and an app using it is not allowed in an App
  Store build. It stays set until restored.

`TemporalNoiseReductionBand0Strength` in the frame metadata reads 255 with the blending on and off, so confirm the
switch by measuring the likeness of successive frames, which falls to about 0.

## The photo preset (not used by CameraKit)

CameraKit does not use `AVCaptureSession.Preset.photo`, so it delivers no RAW stills. Under that preset the video output
delivers 2186x1640 at 22 frames per second by default, with automatic exposure and HDR on. With
`automaticallyConfiguresOutputBufferDimensions = false` and then `deliversPreviewSizedOutputBuffers = false` it
delivers 4032x3024 at 30, where manual exposure, ISO, focus lock and white-balance lock hold. That video is blended like
any other.

Bayer RAW stills (the sensor's one colour value per pixel, 4032x3024, DNG) exist only under this preset. They are not
blended, and arrived at 29.8 per second in a 5 second run in which 2 of 150 requests failed.

Each still capture plays the shutter sound unless `AVCapturePhotoSettings.isShutterSoundSuppressionEnabled = true`,
which this iPad's photo output reports as supported; silence with it set has not been confirmed by ear. CameraKit's own
still capture does not set it.

## Further reading

- [camera-formats-ipad-a16.md](camera-formats-ipad-a16.md) lists the camera's 48 formats. The best combination of
  settings for our applications is still to be investigated.
- The full study, with measurements, target values and how to compare settings, is in the Barreleye-Recorder repository
  at `docs/research/least-processed-frames.md`.
