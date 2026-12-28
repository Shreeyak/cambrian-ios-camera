# Capturing stills and video

Producing photo and video files — and which lane each one captures.

Assumes you have read <doc:01-overview>.

## Stills: captureImage vs captureNaturalPicture

Two methods capture a still. **Both apply the current ``ProcessingParameters``**
(brightness, contrast, saturation, black level, gamma) — they differ in the
*source* frame, not in whether processing is applied:

- ``CameraEngine/captureImage(outputURL:photosDestination:)`` snapshots the
  latest **processed streaming frame** — the same pixels the preview shows. It
  works even while the session is paused (it returns the last delivered frame).
- ``CameraEngine/captureNaturalPicture(outputURL:photosDestination:)`` triggers a
  **fresh one-shot capture from the camera's image sensor/ISP** — a dedicated
  photo, not a grab of the live stream — then runs it through the same crop and
  color pipeline. It requires a **running session** and throws if the session is
  paused.

> The name `captureNaturalPicture` is historical: "natural" means it takes a
> dedicated ISP capture, **not** that it skips processing. Its output is graded
> exactly like ``captureImage``. Set ``CameraEngine/setProcessingParams(_:)``
> before capturing to control the look of either one.

Both return a ``StillCaptureOutput`` whose ``StillCaptureOutput/filePath`` is the
written file.

```swift
let output = try await engine.captureImage()        // snapshot of the live preview
// output.filePath is the saved image.
```

### In-memory capture: captureNaturalPictureBuffer

``CameraEngine/captureNaturalPictureBuffer()`` captures the same graded natural
still but returns it **directly as an in-memory buffer** — no encode, no disk
write, no Photos publish. Use it when a downstream consumer (a model, a stitcher,
a custom renderer) needs the pixels immediately and would otherwise write the
image to disk and read it straight back.

The buffer is an **IOSurface-backed BGRA8 `CVPixelBuffer` in the processed-lane
format** — the same surface class ``CameraEngine/currentPixelBuffer(stream:)``
delivers — so a consumer treats it exactly like a streaming-lane frame. It carries
the identical crop and grade as ``captureNaturalPicture``; the two methods share
their capture code and differ only in delivery.

```swift
let handle = try await engine.captureNaturalPictureBuffer()
// handle.width / handle.height / handle.format (.bgra8); handle.baseAddress is the
// locked pixels. Read them, then let the handle deinit (or drop the reference).
```

**Lifetime contract.** The buffer is delivered as a leased ``PixelHandle`` the
caller **owns and must release**. The handle retains the underlying pooled
`CVPixelBuffer`, so its IOSurface stays valid — and is **not** recycled underneath
you — until the handle is released. Hold at most a small number at once (typically
one) so you don't pin the still pool. This is the same lease contract as the
streaming lanes' ``CameraEngine/lockedPixels(stream:)``.

> Flutter: `captureNaturalPictureBuffer()` is **native (Swift) only** for now — a
> raw IOSurface is not a Pigeon value. The Pigeon `captureNaturalPicture` stays
> file-based; routing the in-memory buffer to Dart is a future change.

## Output paths

Pass an `outputURL` to choose the destination; pass `nil` (the default) to write
to a CameraKit-chosen path under the app's Documents directory. The returned
``StillCaptureOutput/filePath`` is always the actual location.

## Recording

Start and stop recording with ``CameraEngine/startRecording(options:)`` and
``CameraEngine/stopRecording()``:

```swift
let options = RecordingOptions(bitrateBps: 10_000_000, fps: 30, outputURL: nil)
let start = try await engine.startRecording(options: options)  // start.uri
// ... later ...
try await engine.stopRecording()
```

``RecordingOptions`` carries ``RecordingOptions/bitrateBps``,
``RecordingOptions/fps``, ``RecordingOptions/outputURL``, and
``RecordingOptions/photosDestination``. ``RecordingStart`` returns the
``RecordingStart/uri`` and ``RecordingStart/displayName`` of the new file.

## Saving to Photos

Set ``RecordingOptions/photosDestination`` (or the `photosDestination:` argument
on a still) to copy or move the output into the Photos library:

- ``PhotosDestination/none`` — leave the file where it is (default).
- ``PhotosDestination/copy`` — also copy it to Photos.
- ``PhotosDestination/move`` — move it to Photos.

Saving to Photos requires `NSPhotoLibraryAddUsageDescription` in `Info.plist`.

## Observing recording state

Subscribe to ``CameraEngine/recordingStateStream()`` to track progress:
``RecordingState/recording``, ``RecordingState/finalizing``, and
``RecordingState/idle(lastUri:)`` after a recording finalizes. See
<doc:09-observing-state-and-errors>.

## Backgrounding while recording

A recording is finalized when you forward ``AppLifecyclePhase`` `.background`
(<doc:03-lifecycle>). Forward lifecycle natively (not over an async hop) so a
backgrounding cannot outrun the finalize and truncate the file.

## Changing crop or resolution while recording

``CameraEngine/setCropRegion(_:)``,
``CameraEngine/setCenterCrop(width:height:offsetX:offsetY:)``,
``CameraEngine/setCropEnabled(_:)`` and ``CameraEngine/setResolution(size:)`` replace the
pipeline that feeds a recording, so they end an active one.
``CameraEngine/close()`` does too, and so does the engine when it tears the camera down
to recover from a fault. An invalid crop, a size missing from
``SessionCapabilities/supportedSizes``, or a size that cannot run at the locked frame
rate throws and leaves the recording running.

The engine finalizes the file first and then makes the change, so the call can take up
to a few seconds longer. With ``RecordingOptions/photosDestination`` set to
``PhotosDestination/copy`` or ``PhotosDestination/move``, it also waits for the file to
be saved to Photos.

The stop arrives on ``CameraEngine/recordingStateStream()``, as it does for a
backgrounding: ``RecordingState/finalizing``, then ``RecordingState/idle(lastUri:)``
with the finished file. `lastUri` is `nil` if no frame had been recorded. After a
successful ``PhotosDestination/move``, the file at `lastUri` is gone, because Photos
owns it. Take the URI from this stream: once a change or a recovery has ended the
recording, ``CameraEngine/stopRecording()`` throws ``EngineError`` (`recording`)
carrying ``RecordingError/cancelledByReconfiguration``.

To record again, call ``CameraEngine/startRecording(options:)``. The new MP4's frame
size is the capture resolution, ``SessionCapabilities/activeCaptureResolution``, even
when a crop is active.

If the change lands while ``CameraEngine/startRecording(options:)`` is still starting,
that call throws ``EngineError`` (`recording`) carrying
``RecordingError/cancelledByReconfiguration``.

## Reference integration

`ios_example_app/ios_example_app/UI/RecordingViewModel.swift` drives
`startRecording`/`stopRecording` and observes `recordingStateStream()`.
