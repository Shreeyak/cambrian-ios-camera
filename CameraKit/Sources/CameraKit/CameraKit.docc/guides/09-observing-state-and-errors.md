# Observing state and errors

The event streams, session state, errors, and automatic recovery.

Assumes you have read <doc:02-getting-started>.

## The five streams

``CameraEngine`` publishes five `AsyncStream`s:

| Stream | Element | Reports |
| --- | --- | --- |
| ``CameraEngine/stateStream()`` | ``SessionState`` | session lifecycle |
| ``CameraEngine/errorStream()`` | ``CameraError`` | runtime errors |
| ``CameraEngine/frameResultStream()`` | ``FrameResult`` | per-frame metadata |
| ``CameraEngine/recordingStateStream()`` | ``RecordingState`` | recording progress |
| ``CameraEngine/streamConfigurationStream()`` | ``StreamConfiguration`` | resolution/crop changes |

```swift
for await state in await engine.stateStream() {
    // react to state transitions
}
```

## Streams do not replay

The streams buffer only the newest value(s) and do not replay history.
**Subscribe before or around ``CameraEngine/open(configuration:)``** — a
subscription started afterwards misses earlier events. Start your `for await`
loops as part of your open sequence.

## Session state

``SessionState`` describes what the session itself is doing:
``SessionState/opening``, ``SessionState/streaming``, ``SessionState/paused``,
``SessionState/interrupted``, ``SessionState/recovering``,
``SessionState/error``, and ``SessionState/closed``. Drive UI (for example, paint
the preview versus a placeholder) from this stream rather than from your app's
own lifecycle, because it reflects what the camera is actually doing.

## Errors

There are two error surfaces:

- **Commands throw ``EngineError``.** A failed `await` on a command — `open`,
  `updateSettings`, `setCropRegion`, `captureImage` — throws synchronously (for
  example ``EngineError`` `notOpen` or `settingsConflict`). Handle it at the call
  site.
- **Runtime errors arrive on ``CameraEngine/errorStream()``.** A ``CameraError``
  carries a ``CameraError/code`` (``ErrorCode``), a ``CameraError/message``, and
  ``CameraError/isFatal``. Non-fatal errors are informational (for example
  `fpsDegraded`); a fatal error means the session cannot continue.

## Automatic recovery

When iOS interrupts the camera, the engine reports
``SessionState/interrupted``, and ``SessionState/streaming`` once the
interruption ends (<doc:03-lifecycle>).

When the camera fails or stops delivering frames, the engine reports
``SessionState/recovering``, reopens the camera, and reports
``SessionState/streaming``. The frame lanes continue, and the resolution, crop,
camera settings and colour grade come back. An active recording ends
(<doc:05-capturing-stills-and-video>). Until the camera is open again, calls that
need it throw ``EngineError`` `notOpen`.

Neither case needs any action from the host. Two others end with
``SessionState/closed``, after a fatal ``CameraError``:

- Recovery gave up after several attempts (`maxRetriesExceeded`).
- Another app took the camera (`cameraInUse`). The state is
  ``SessionState/error`` until iOS reports the end of an interruption. That can
  come before the other app releases the camera, and opening can then fail again.

Then call ``CameraEngine/open(configuration:)`` again, and subscribe to the frame
lanes and ``CameraEngine/frameResultStream()`` again, because those have ended.
The state and error streams are independent, so ``SessionState/closed`` can
reach you before the error does.

## FrameResult versus FrameSet

``CameraEngine/frameResultStream()`` emits a lightweight ``FrameResult``
(``FrameResult/iso``, ``FrameResult/exposureTimeNs``,
``FrameResult/focusDistance``, white-balance gains) suitable for live UI
readback. The full per-frame payload — both lanes plus metadata — is the
``FrameSet`` delivered to zero-copy consumers (<doc:10-advanced-zero-copy-consumers>).

## The camera's values on every frame

Every `Frame` from ``ConsumerRegistry`` carries a ``CameraFrameMetadata`` in
`metadata`. Besides the convergence states it holds the camera's values, so a
recording can show that its settings stayed locked:

- ``CameraFrameMetadata/exposure`` is the exposure time and gain of this very
  frame, which the camera wrote on the frame's buffer. The gain is a multiple of
  the camera's lowest ISO. ``FrameExposure/exifISO`` is the same amplification
  rounded to photography's standard ISO steps. `exposure` is `nil` when the
  buffer carries none, and is never filled in from elsewhere.
- ``CameraFrameMetadata/device`` is the newest reading of the camera device when
  the frame arrived: exposure time, ISO, lens position, white-balance gains, and
  whether each setting is locked. iOS gives lens position and gains for the
  device only, not for a frame.

CameraKit reads the device when it announces a change, and at least every 10th
frame. ``DeviceReading/reportedNs`` says when, so a recording shows that a locked
camera was confirmed again and again. Around a change, a frame can carry the
reading from the other side of it for a few frames.

```swift
for try await frame in await engine.consumers.subscribe(stream: .primary, buffering: .latestWins) {
    guard let camera = frame.metadata as? CameraFrameMetadata else { continue }
    print(frame.timestampNs, camera.exposure?.durationNs ?? 0, camera.device?.isWhiteBalanceLocked ?? false)
}
```

`Frame.timestampNs` is the capture time that AVFoundation stamped on the buffer,
not the time of delivery.

## What the system does to the frames

A recording can state how the system processed it, from two values. Both are
`Codable`.

- In ``CameraFrameMetadata/systemProcessing``, only
  ``SystemProcessing/temporalNoiseReductionStrength`` comes from this frame's
  buffer, and it is `nil` if the buffer does not say.
  ``SystemProcessing/firstFrameEntries`` comes from the first frame that carried
  the camera's dictionary after the pipeline was configured (at `open`, a
  resolution change or a crop change), and a later frame holds it even when that
  frame has no dictionary. It holds the other entries about noise, HDR, binning,
  sharpening and tone; each frame's gain is ``FrameExposure/gain``. The value is
  `nil` until a frame has carried the dictionary. Apple documents none of these
  entries.
- ``CameraEngine/currentCaptureFormatSnapshot()`` returns the active format as a
  ``CaptureFormatInfo``: size, frame rates, binning, HDR, low-light boost, colour
  space, stabilisation, tone mapping, exposure and ISO ranges, and the system's
  own description. Read it after `open`, and after each
  `streamConfigurationStream()` event.

## Reference integration

`ios_example_app/ios_example_app/UI/ViewModel.swift` consumes `stateStream()` and
`frameResultStream()`; `UI/ErrorPresenterViewModel.swift` consumes
`errorStream()`.
