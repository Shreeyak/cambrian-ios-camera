# cambrian_ios_camera

Flutter plugin wrapping CameraKit for iOS-only camera access.

For full design: `docs/superpowers/specs/2026-05-22-flutter-plugin-phase-b-design.md`.
For lifecycle contract: `CameraKit/README.md`.

## Quick start

```yaml
dependencies:
  cambrian_ios_camera:
    git:
      url: https://github.com/Shreeyak/cambrian-ios-camera.git
      path: flutter
      ref: v1.0.0
```

```dart
import 'package:cambrian_ios_camera/cambrian_ios_camera.dart';

final engine = CameraEngine();
final caps = await engine.open();
final textureId = await engine.createPreviewTexture(stream: StreamId.primary);
// ...build a Texture(textureId: textureId) into your widget tree
await engine.close();
```

Android: every host method throws `PlatformException(code: 'iOSOnly')`.

## When the camera fails

CameraKit reopens a camera that fails or stops delivering frames. `stateStream()`
shows `recovering`, then `streaming`. The texture id stays valid and shows new frames
after the reopen; the resolution, crop, settings and colour grade come back.

- A recording ends. `recordingStateStream()` delivers `idle` with the file's URI, and
  a later `stopRecording()` throws `CameraErrorCode.unknownError`.
- Until the state is `streaming` again, calls that need the camera throw
  `CameraErrorCode.notOpen`.

If the camera cannot be reopened, `errorStream()` delivers a fatal
`maxRetriesExceeded` and the state becomes `closed`. When another app takes the camera,
the error is `cameraInUse`, the state becomes `error`, and `closed` follows when iOS
reports the end of the interruption. Then call `open()` on the same `CameraEngine`; it
can fail again while the other app still has the camera. Do not call `close()` first,
because that ends the texture ids. State and errors travel on separate channels, so
`closed` can arrive before the error.

```dart
engine.stateStream().listen((state) async {
  if (state == SessionState.closed && wantsCamera) await engine.open();
});
```

The changes per version are in [`MIGRATION.md`](../MIGRATION.md).

## Testing

- Dart unit: `flutter test` (from `flutter/`)
- Swift adapter: `example/scripts/test-swift-adapter.sh` (physical iPad)
- Integration: `example/scripts/test-integration.sh` (physical iPad)

Phase B's lifecycle correctness depends on `CameraKit/Tests/CameraKitTests/LifecycleTests.swift`
remaining green.
