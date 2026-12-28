# DECISIONS.md

Append-only stigmergy log. Subagents add one-line entries for decisions or assumptions they don't want to litigate in return text. Coordinator doesn't re-read this file during a stage; the next subagent glances at it before its task.

Format:
```
YYYY-MM-DD [stage-NN task-M] agent-id — one-line decision or assumption
```

Compaction: at stage boundaries, fold entries into `state.md`'s "Decisions taken that weren't in briefs" section, then truncate below the stage separator.

---

## Stage 02 (complete — folded into state.md §Decisions)

No subagent entries this stage; coordinator worked inline.

---

## Stage 08 (complete)

35. **Dual-dispatch yield() chosen over full C++ routing (Stage 08).** Brief D-01 says
    "Swift-side subscribe() is a facade over the same C++ pool." Full C++ routing would
    require reassembling a FrameSet (Swift multi-buffer struct) from per-stream surface
    pointer + metadata in a C-ABI callback — this loses capture/processing metadata
    fidelity and requires a parallel C++ metadata channel. Dual-dispatch (Swift AsyncStream
    subscribers use their existing path; C++ pool consumers are dispatched separately from
    yield()) satisfies all TESTABLE tests including 08:swift-subscribe-is-facade-over-cpp-pool
    (observable equivalence: both paths receive the same frame numbers in order).

36. **CannyStubConsumer uses real OpenCV Canny (Stage 08).** OpenCV v4.13 xcframework
    available at ~/software/opencv2.framework. Converted from versioned macOS-style framework
    to flat iOS-style xcframework (lipo arm64-thin + xcodebuild -create-xcframework).
    CannyStubConsumer.cpp runs cv::Canny with thresholds 50/150 on each tracker frame;
    edge pixel count stored in 64-entry ring buffer per ADR-29.
    HITL 08:external-canny-stub-runs-on-device is PENDING device run.

37. **InteropError.notWired removed; invalidCallbacks is the new guard (Stage 08).**
    notWired existed only as a scaffolding error. Real registerCallback validates both
    onFrame (required per D-03) and onOverwrite and throws invalidCallbacks for nil values.
    Stage06Tests updated accordingly.

38. **ADR-13 C++ interop containment not achievable with current Swift semantics (Stage 08).**
    Swift propagates .interoperabilityMode(.Cxx) transitively to every importer regardless
    of whether C++ types appear in the public API. CameraKit, eva-swift-stitch app, and
    eva-swift-stitchTests all required -cxx-interoperability-mode=default added to
    OTHER_SWIFT_FLAGS. Flag for upstream ADR-13 revision.

---

## Stage 08

2026-04-23 [stage-08 hitl] coordinator — CannyStubConsumer extended to handle kCVPixelFormatType_64RGBAHalf (tracker pool format): CV_16FC4 → CV_32FC4 → cvtColor(RGBA2GRAY) → CV_8UC1 → Canny. Previous else-branch returned 0 for all tracker frames.
2026-04-23 [stage-08 hitl] coordinator — CppCannyStub wired to tracker stream in ViewModel.start() (DEBUG only); edge count read from ring buffer and displayed as text in debug overlay every 10 natural frames.

2026-05-08 [stage-09 bugfix] coordinator — fpsDegradedThresholdFps (fixed 15.0 floor) replaced by fpsDegradedFraction=0.8: threshold = expectedFps×0.8, where expectedFps=min(1e9/exposureNs, targetFps) in manual mode and targetFps in auto mode. Long exposure times are intentional; the 15fps hardcoded floor wrongly fired on valid 13fps delivery from a 75ms shutter setting.

2026-05-14 [stage-11 followup] coordinator — Gap 1 (recording start/stop failures invisible to UI): routed RecordingViewModel's caught errors through ErrorPresenterViewModel.present(_:) → top toast, NOT the plan's suggested bottom-banner (ViewModel.captureResult) pattern. Rationale: single error surface, unified with engine errorStream() failures. RecordingViewModel.init now takes errorPresenter:; ViewModel.init creates `errors` before `recording` to wire it.

2026-05-14 [stage-11 followup] coordinator — Unified error surface (per user): captureImage() failures now route to ErrorPresenterViewModel.present(_:) → top toast too, matching recording failures. `ViewModel.captureResult: Result<StillCaptureOutput,Error>?` narrowed+renamed to `captureConfirmation: StillCaptureOutput?` (success-only) — the `.failure` case is dead. captureBanner is now a success-only green confirmation; the red "Capture failed" bottom banner is gone (errors are top toasts only).

2026-05-14 [stage-11 followup] coordinator — Capture-success confirmation moved from bottom safeAreaInset to a top toast (`captureToast`, green checkmark), stacked in a VStack with `errorToast` under one `.overlay(alignment:.top)`. Kept structurally separate from the error toast per user: own state (`captureConfirmation`), own styling — NOT folded into ErrorPresenterViewModel (which is CameraError-typed). Bottom-edge stack is now expandedBar + bottomBar only. Removed dead `ViewModel.error: EngineError?` (write-only field superseded by ErrorPresenterViewModel).

---

## Migration Phase 1A (Flutter migration — UI decoupling)

2026-05-15 [migration-1a task-1] coordinator — CameraEngine.setGate(_:), drainSubmittedFrame(), dumpDeviceFormats() promoted to public. Required by the relocated ViewModel.swift (cross-module). Per spec §2e these are harness-only debug surface (no Pigeon counterpart). Surface curation (demoting other helpers to internal) is gated on Phase 2's calibration move-down and stays deferred.

2026-05-15 [migration-1a task-3] coordinator — CameraKitInterop temporarily exported as a SwiftPM library product so the relocated DisplayViewModel can import CppCannyStub for the DEBUG Canny edge-count overlay. Bridge state; Phase 1B removes the consumer and un-exports. Alternatives rejected: #if DEBUG-stub (regresses overlay between 1A/1B) and 1B-first ordering.

2026-05-15 [migration-1a task-6] coordinator — OrientationLock.swift moved to app target (file #11), not foreseen by the plan-of-record which kept it in package. The file imports SwiftUI for `UIInterfaceOrientationMask` (a UIKit type SwiftUI re-exports). To satisfy the plan's "zero SwiftUI imports in the package" exit gate without weakening Phase 1A's contract, OrientationLock relocates to the app target alongside the SwiftUI files, and its `import SwiftUI` is corrected to `import UIKit` on move. Sole consumer is `eva_swift_stitchApp.swift` (already in app target). User-selected via AskUserQuestion 2026-05-15.

2026-05-15 [migration-1a task-6] coordinator — CameraSettings.merging(onto:) promoted to public alongside the three CameraEngine helpers. Not foreseen by the plan-of-record but caught by the cross-module access audit during Task 6: relocated `HardwareControlsViewModel.swift:47` calls `delta.merging(onto: self.currentSettings)` and would not compile with the method `internal`. CameraSettings is already public; only the extension method needed promotion.

2026-05-15 [migration-1a task-7] coordinator — Stage11Tests.swift split rather than wholesale-relocated (spec §1A said "moves to the app-target test location"). 4 of 9 suites test CameraKit internals (MetalPipeline.*ForTest, SettingsPersistence, Constants.blackBalanceOverscan, MetalError) via @testable import CameraKit and have zero UI refs — they stay dual-membered in CameraKit/Tests/CameraKitTests/Stage11Tests.swift. 5 UI suites + CalibrationEngineStub + ManagedAtomicSafe move to eva-swift-stitchTests/Stage11UITests.swift (single-target — deliberate CLAUDE.md §8 exception). Total test count unchanged: 35 (20 UI + 15 internals). The split itself used sed line-range deletion/extraction rather than the plan's literal `Write` replacement, which had paraphrased the kept suites and would have stripped their inline `//` rationale comments. Per user direction (keep rationale comments).

2026-05-15 [migration-1a task-7] coordinator — CameraKitCxx now explicitly links CoreFoundation (`.linkedFramework("CoreFoundation")`). CannyStubConsumer.cpp references `_kCFAllocatorDefault`. Pre-Phase-1A the app target got CoreFoundation transitively via UIKit and the package test target never linked CameraKitCxx directly, so the gap was latent. Once CameraKitInterop became a direct dependency of `eva-swift-stitchTests` (Task 4 plan addition), the test target's link surfaced the gap as undefined symbols. Alternative considered: remove `CameraKitInterop` from the test target's dependencies (it isn't imported by any test file). Rejected because making CameraKitCxx self-contained for any consumer is the more durable fix.

---

## Migration Phase 1B (Flutter migration — OpenCV consumer decoupling)

2026-05-15 [migration-1b task-1] coordinator — `CannyStubConsumer : public PixelSink` inheritance dropped on relocation. The C-ABI thunk `canny_stub_on_frame` was the only caller of the virtual `onFrame(PixelFrame)`; the inheritance was structurally dead. Dropping it removed the `PixelSink.hpp` / `PixelFrame` header dependency from `CannyConsumer.cpp`, which is what made the relocation a true byte-move with no header search path back into the package needed for that file (`CounterConsumer.cpp` still needs one for `<PixelSinkCallbacks.h>`). Done as a separate in-place refactor commit prior to the move so a regression there would be bisectable.

2026-05-15 [migration-1b task-5] coordinator — `CppCannyStub.makeCallbacks()` dropped on relocation. Grep over the entire repo (sources + tests + app) showed zero callers — the only hit was a comment string in `Stage08Tests.swift`. The Phase 1A version of the class also exposed the lower-level `onFrameCallback()` + `nativeContext` getters; every actual callsite used those, never `makeCallbacks()`.

2026-05-15 [migration-1b task-5] coordinator — `CppCannyStub` Logger category changed from `"interop"` to `"appcxx"` on relocation. The class is no longer in `CameraKitInterop`; tagging its log lines `appcxx` makes them distinguishable from the package's interop logs (`CppPixelSinkPool`, `CppCaptureAtomic`) in Console.app. Subsystem `com.cambrian.camerakit` preserved.

2026-05-15 [migration-1b task-6] coordinator — `SWIFT_OBJC_BRIDGING_HEADER` set on BOTH the app target and the test target (not just the app, as the spec implied). C symbols exposed via the bridging header on a Swift app target are NOT automatically visible to a test target through `@testable import` — each target compiles its Swift independently and resolves the bridging header per-target. `Stage08CannyTests` (`CppCannyStub`) and `CABIParityTests` (`counter_consumer_*`) both call into the AppCxx C-ABI from the test target, so the test target needs the same bridging header. Plan-of-record corrected during execution.

2026-05-15 [migration-1b task-7] coordinator — `opencv2.xcframework` linked + embed-signed on the app target before removal from the package (split across two commits). Linking first guarantees the app self-contains its OpenCV linkage before we sever the package's binary-target reference; if anything had gone wrong with the xcframework copy/sign, the failure would surface at the link-and-embed step, not at the cleanup step. Alternative considered: drop the package's binary target first, then link app-side. Rejected — would have produced a build-broken intermediate state for an entire commit boundary.

2026-05-15 [migration-1b task-8] coordinator — `CameraKitInterop` SwiftPM product **stays exported** (reversing the Phase 1A memo's prediction). Reasoning: the dual-membered `Stage08Tests.stillCaptureUsesCppAtomic` imports `CppCaptureAtomic` from `CameraKitInterop`; un-exporting would break that test in the Xcode test target. The app target dropped its `CameraKitInterop` dep (DisplayViewModel no longer imports the package's interop after `CppCannyStub` relocated); the test target keeps the dep. CLAUDE.md §8 dual-membership default stays intact. Two acceptable alternatives existed: (a) keep product, drop only app-target dep (chosen); (b) untie the atomic test from dual-membership. (a) is less surgery; chose (a).

2026-05-15 [migration-1b task-10] coordinator — C-ABI parity probe (`CounterConsumer` + `CABIParityTests`) added. The C-ABI path (`pixel_sink_pool_register` against `engine.getNativePipelineHandle()`) is exactly what Phase 3's Flutter plugin native code will use; previously the package's only exercise of that path was through `CppPixelSinkPool.register`, the Swift-wrapped pass-through, not the raw C call from foreign code. The probe is a small C++ consumer (no OpenCV, no image processing) registered via the raw C-ABI plus a Swift test asserting identical frame sequences vs. a `registerCallback`-registered consumer. 2 tests, 0 failures.

2026-05-15 [migration-1b task-11] coordinator — `canny_stub_*` C-ABI declarations removed from `CameraKitCxx/include/PixelSinkCallbacks.h`. The header retains a one-line breadcrumb pointing readers to `eva-swift-stitch/AppCxx/include/CannyConsumer.h` for the relocated declarations. `CameraKit/Package.swift` drops the `opencv2` `binaryTarget` and the `"opencv2"` entry from `CameraKitCxx`'s `dependencies`. Package's CoreFoundation linkage stays (added in Phase 1A; harmless after the move).

2026-05-15 [migration-1b task-12] coordinator — HITL verified the relocated path on iPad via `mcp__XcodeBuildMCP__build_run_device` and `scripts/device-log-live.sh`. The log shows: `registerCallback: stream=2 token=1 cppCount=1` immediately after `engine.open()` (the Swift-API path), then 50+ seconds of `yield: frame=N stream=2 surface=true cppConsumers=1` across frames 0 → 1500 with zero overwrites or Swift drops in any `[metrics] window emit`. Evidence file: `docs/measurements/phase-1b/canny-overlay.md`. The CannyStub `os_log` lines themselves don't appear in `camerakit.log` (they go through `os_log()` not CameraKitLog); the `cppConsumers=1` + `surface=true` invariant is the indirect proof that `canny_stub_on_frame` is being invoked end-to-end.

2026-05-15 [migration-2 D-2P-01] coordinator — `CameraSettings.focusDistance` and `FrameResult.focusDistance` are NOT renamed to `focusDistanceDiopters` to match the Pigeon contract. iOS `AVCaptureDevice.lensPosition` is normalized to `[0.0, 1.0]`, NOT real diopters; the contract name is semantically wrong on iOS (pinning the field to "diopters" would mislead native CameraKit consumers reading the value). Phase-3's Pigeon adapter does the rename when bridging to the Flutter side. Logged per Phase-2 spec §2a working principle: "Anything ambiguous → surfaced to the user for a decision, not decided unilaterally."

2026-05-15 [migration-2 D-2P-02] coordinator — `CalibrationResult` matches the Pigeon `CamCalibrationResult` shape verbatim (`before: RgbSample`, `after: RgbSample`, `converged: Bool`, `iterations: Int`). For the Phase-2 single-shot iOS algorithm, `converged = true` and `iterations = 1` always — semantically correct (single-shot trivially converges in one pass). The future iterative Dart-port (per `docs/superpowers/plans/2026-05-15-wb-calibration-dart-port.md`) populates the fields meaningfully without a contract bump. Alternatives rejected: (a) lean `{before, after}` only — would force a contract change later; (b) Void return + frame-result-stream — would force Phase 3's adapter to synthesize the result.

2026-05-15 [migration-2 D-2P-03] coordinator — `CalibrationViewModel` partially reverses Stage-11 ADR-21 decomposition for WB/BB orchestration only. Engine now owns `calibrateWhiteBalance()`/`calibrateBlackBalance()` (the multi-step sample → compute → apply → resample sequence); VM is a thin caller. Other Stage-11 ADR-21 VM responsibilities (HardwareControls, Display, Recording, Processing, ErrorPresenter) are unchanged. Rationale per spec §2b: orchestration is camera-control logic, the contract expects it engine-side, Phase-3's Pigeon adapter needs it there, and it unlocks shrinking the public surface (11 helper methods demoted to internal). The shrunk `CalibrationEngineProtocol` is now 4 methods (was 11) — the test stub's surface area dropped commensurately.

2026-05-15 [migration-2 D-2P-04] coordinator — Phase-2 `SessionState.interrupted` covers `.otherInterruption` (Control Center, Split View / Stage Manager, phone call) only. `.cameraInUseBegan` (videoDeviceInUseByAnotherClient) keeps its existing route to `.error` + Stage-9 self-heal — Stage 9's recovery loop and tests depend on this routing. A future stage may reconcile if the Flutter contract needs unified treatment. The new `[interruption] entering .interrupted` log line fires only on AVF's `wasInterruptedNotification`; SwiftUI ScenePhase pauses (Control Center pull-down on iPad) route through D-2P-07 below.

2026-05-15 [migration-2 D-2P-05] coordinator — Calibration concurrency contract — `internal var calibrationTask: Task<CalibrationResult, Error>?` flag on the engine actor. Conflict guards: `updateSettings()` throws `EngineError.calibrationInProgress` when the flag is set AND the settings touch any WB field (mode/gainR/gainG/gainB); `setResolution()` throws unconditionally when the flag is set (it would invalidate the pipeline reference the calibration holds). Abort-on-lifecycle: `close()` and the `.otherInterruption` route call `calibrationTask?.cancel()`; the task's catch path restores `wbMode = .auto` via `_updateSettingsBypassingCalibrationGuard(_:)` before propagating `CancellationError`. The WB-restore is best-effort (`try?`) so a teardown can't itself throw.

2026-05-15 [migration-2 D-2P-06] coordinator — Permission helpers are `nonisolated static` on `CameraEngine` (not instance methods). Rationale: the Flutter side needs to query (and prompt) for camera + Photos add-only authorization BEFORE instantiating an engine handle, which today calls `AVCaptureDevice.requestAccess(for: .video)` inside `open()`. Static methods don't require the actor; pre-`open()` callers can use them without lifecycle gymnastics. Mirrors `Photos`/`AVFoundation`'s own static-class-method shape.

2026-05-15 [migration-2 D-2P-07] coordinator — SwiftUI ScenePhase pause routes to `SessionState.paused`/`.streaming` via the new `engine.notifyScenePhasePaused(_:)`. Distinct from Phase-2 §2d.5 `.interrupted` (which is reserved for AVF's `wasInterruptedNotification`). Mid-implementation user feedback drove this addition: the existing scenePhase handler closed the GPU submission gate but left `SessionState` at `.streaming`, leaving any `stateStream()` consumer (Phase-3 Pigeon adapter, ErrorPresenterVM) blind to the visible pause. Reuses the existing `.paused` enum case rather than overloading `.interrupted`. The handler now publishes `.paused` on `.inactive`/`.background` and `.streaming` on `.active`. Verified on device: `[scenePhase] state=.paused` / `state=.streaming` log lines fire at the gate transitions.

2026-05-15 [migration-2 §2c streamPixelFormat semantics] coordinator — `SessionCapabilities.streamPixelFormat` value changed from `"420f"` → `"RGBA16F"`. The previous value reported the camera *source* format (YUV 420f, what AVF delivers in the sample buffer), but downstream consumers — including Phase-3's zero-copy texture bridge — care about the *lane buffer* format (what `currentPixelBuffer(stream:)` returns). CameraKit converts YUV→RGBA16F in MetalPipeline's Pass-1; the lane buffers are `kCVPixelFormatType_64RGBAHalf` IOSurface-backed, MTLPixelFormat.rgba16Float. RGBA16F is `CVMetalTextureCacheCreateTextureFromImage`-compatible (CameraKit itself uses the cache with this format in `TexturePoolManager.makeIOSurfaceBackedRGBA16F`), so Phase-3's bridge stays zero-copy — but it must wrap as `.rgba16Float`, not the BGRA the spec's §2d.7 mentioned as the safe-default. Updated the Phase-3 handoff implication: the bridge wraps RGBA16F directly; no per-frame CPU copy needed.

## 2026-05-15 — Error routing rule documented (#6)

Documented the long-standing sync-throw vs. async-stream routing contract
in the `Errors.swift` header. Sync rejections at the command boundary →
typed `EngineError` throw. Async hardware / session / encoding failures →
`CameraError` on `errorStream()`. `EngineError.fatal(CameraError)` is the
bridge. No code change; this codifies what existing throw / emit sites
already do. Post-Stage-12 hardening per
`docs/superpowers/specs/2026-05-15-post-stage-12-hardening-design.md`.

## 2026-05-15 — Engine-authoritative SessionState (#3 + #5 + #11)

CameraEngine now stores its own SessionState via SessionStateMachine
and is the authoritative source. ViewModel holds a downstream
@Observable mirror updated from stateStream() — used for SwiftUI
invalidation, not as the canonical answer. Synchronous truth is
available to actor-isolated callers via the state machine.

The prior stored `isOpen: Bool` is removed; `isOpen` is now a computed
property (`stateMachine.current != .closed`). sessionToken is unchanged
and remains the identity mechanism for watchdog / D-10 race detection
— different concern from lifecycle, explicitly not folded in.

Every publishState site classifies its trigger as `.command` (host /
engine-self) or `.event` (OS-initiated via onSessionEvent or the
RecoveryCoordinator hook). The classifier consults an
expected-transition map that distinguishes the two kinds; off-map
transitions log + DEBUG-assert + apply (observability-first). The
state machine is a diagnostic instrument: a `paused → recovering` log
correlated with a preceding OS notification is the legitimate
interruption-plus-runtime-error overlap; the same log with no
preceding event is the watchdog-race bug the retrospective predicted.

Stage13Phase2InterruptedStateTests was updated to call
`_markOpenForTest()` before posting `.otherInterruption` — the prior
test bypassed normal lifecycle and would now trip a `.closed →
.interrupted (event)` off-map assertion (AVF only fires interruption
notifications against a running session). The seam itself was
adjusted to drive state without emitting on the state stream, matching
the original `isOpen = true` semantics.

`commandMap` was widened during plan execution to include `.closed →
.paused` after the device build surfaced an off-map assertion on every
app launch: SwiftUI scenePhase fires `.background`/`.inactive` before
`engine.open()` resolves, and `ViewModel.handleScenePhase` calls
`engine.notifyScenePhasePaused(true)` unconditionally. D-2P-07 makes
that pre-open publish intentional (Phase-3 Pigeon adapter and
ErrorPresenter rely on the pause being visible on `stateStream`), so
the table accommodates the transition rather than gating the publish
or silencing the assertion. User-selected via AskUserQuestion
2026-05-15 from three options: widen map (chosen) vs. gate publish
vs. drop DEBUG assertionFailure.

Post-Stage-12 hardening per
docs/superpowers/specs/2026-05-15-post-stage-12-hardening-design.md.

2026-05-15 [migration-2 D-2P-08] coordinator — Calibration host methods adopt Option C: iOS-only Pigeon `@HostApi` declarations, no Android Dart→Kotlin move-down. Amends `docs/superpowers/specs/2026-05-14-camerakit-flutter-migration-design.md` §2d.8 (which originally scoped Phase 3 to move Android's calibration loop from `cambrian_camera_controller.dart` into `CameraController.kt`). Rationale: cross-platform symmetry was a design preference, not a forcing function; Pigeon supports per-platform `@HostApi` method availability; Android's existing Dart calibration loop is working production code that shouldn't be touched without a feature reason. Phase 3's iOS plugin declares + implements `calibrateWhiteBalance` / `calibrateBlackBalance` (routing to the Phase-2 `engine.calibrateWhiteBalance()` / `calibrateBlackBalance()` methods); Android plugin does NOT declare them; the Android Dart caller continues to own the loop unchanged. Engine-divergence (Android: processed-lane sampling + green-pivot math in Dart; iOS: natural-lane sampling + `grayWorldGains` engine-side) is now permanent, not transitional. Pigeon contract asymmetry — methods exist on iOS only — is acceptable; mirrors the existing iOS-specific contract additions (permission helpers, `interrupted` SessionState, photos PHAsset return shape).

2026-05-15 [migration-2 D-2P-09] coordinator — RGBA16F → RGBA8 lane-conversion design Open Q #1 resolved: BGRA8 (`kCVPixelFormatType_32BGRA`) on iOS, Android adds a one-byte-swizzle. iOS stays Metal-cache-canonical (`.bgra8Unorm` zero-copy wrap); Android's `GpuRenderer.cpp` adds a channel-reorder at the eglSwapBuffers boundary (output-channel swizzle in the fragment shader, or `glReadPixels(GL_BGRA, ...)`) to match iOS's wire format byte-for-byte. "Identical outputs" is strict byte-identical, achieved by Android adapting to iOS's canonical pair. Documented in `docs/superpowers/specs/2026-05-15-rgba16f-to-rgba8-conversion-design.md` Open Q #1 (resolved). Phase-3 plan that touches `cambrian_camera/android/` carries this Android-side change.

2026-05-15 [migration-2 D-2P-10] coordinator — `captureNaturalPicture` does NOT use `AVCapturePhotoOutput`. Implementation taps the existing natural lane via `currentPixelBuffer(stream: .natural)` (Phase-2 accessor) and JPEG-encodes the buffer using the existing `StillCapture` encode helper (refactored to accept any `CVPixelBuffer` source). No new `AVCaptureOutput` attached to the session, no new delegate type, no `CaptureAtomic` integration. Rationale: the contract method's purpose is "capture the unprocessed image," not "capture from `AVCapturePhotoOutput` specifically." CameraKit already produces the natural lane as a continuous IOSurface-backed stream; reading the latest frame and encoding it satisfies the contract with ~50 lines of new code instead of a second capture pipeline. RAW/HEIF/DNG/Live Photo/depth-data deferred. Documented in `docs/superpowers/specs/2026-05-15-capture-natural-picture-design.md`.

2026-05-15 [migration-2 D-2P-11] coordinator — Pre-Phase-3 RGBA8 lane-conversion design Open Q's #2–#6 resolved: default-on flag (`OpenConfiguration.lanesEightBit = true`); Option B placement (per-lane Pass-7 bridge tap, RGBA16F end-to-end internally — texture mailboxes `latestNaturalTex` / `latestProcessedTex` / `latestTrackerTex` stay `.rgba16Float`; buffer mailboxes `latestNaturalBuffer` / `latestProcessedBuffer` route to BGRA8 when on); tracker lane does not convert (no Phase-3 Pigeon counterpart, saves one Metal pass/frame); `SessionCapabilities.streamPixelFormat` kept as a single string field with extended semantics (`"BGRA8"` default / `"RGBA16F"` opt-out); per-feature test naming (`RgbaConversionTests.swift`, no stage prefix); harness stays on the new default (no opt-out call site in `eva-swift-stitch/UI/ViewModel.swift`). Texture/buffer asymmetry is the design's load-bearing claim — documented inline on every accessor's doc-comment; future readers must not refactor it away. Parallel `MetalPipeline.latestNaturalBufferRGBA16F` mailbox added so `captureNaturalPicture` preserves HDR-grade precision regardless of the flag — `StillCapture.encode`'s vImage RGBA16F → 8-bit path expects half-float input. HITL on iPad 2026-05-15: 30 fps sustained at 4K with conversion on (0 fps-degraded windows, 0 mailbox-overwrite events across ~2 min); still-capture visually unchanged (architectural: Pass-6 blit + still pool + vImage path is structurally independent of Pass-7); MTKView preview unchanged (texture path untouched). Edge-noise flicker observed in both flag states + Apple's built-in Camera app — camera sensor noise, not the conversion pass. Documented in `docs/superpowers/plans/2026-05-15-rgba16f-to-rgba8-conversion.md` and `docs/measurements/phase-3-prep/rgba8-conversion.md`.

2026-05-20 [migration-2 D-2P-12] coordinator — 8-bit BGRA end-to-end delivery. BGRA8 (`kCVPixelFormatType_32BGRA` / `.bgra8Unorm`) is now the *single* delivery format for every CameraKit consumer (Flutter bridge, native Metal preview, C++ tracker, still capture) and every surface type (`CVPixelBuffer` *and* `MTLTexture`); RGBA16F survives only as an internal Metal-compute intermediate (Pass-1 YUV→RGB, Pass-2 color, Pass-4 tracker downsample, Pass-5 NV12, Pass-7 convert) plus WB/BB calibration sampling — the camera is hard-locked to 8-bit, so float precision buys nothing at the boundary. Per-lane strategy: natural/processed convert via the standalone `rgba16fToBgra8` Pass-7; tracker is *fused* (its pool is BGRA8, so Pass-4 writes 8-bit directly — no extra pass, no shader edit). Each lane exposes one IOSurface as both `currentPixelBuffer(stream:)` and `.bgra8Unorm` `currentTexture()`/`currentProcessedTexture()`/`currentTrackerTexture()`. Removed: the `OpenConfiguration.lanesEightBit` flag (conversion unconditional); the texture(16F)/buffer(8-bit) asymmetry that D-2P-11 declared load-bearing; the parallel `latestNaturalBufferRGBA16F` still mailbox; the entire Pass-6 GPU-readback still pipeline (`makeStillCapturePool`, `armCapture`, the pending-capture continuation) and `StillCapture`'s vImage `convertRGBA16FtoRGBA8`. Still capture now reads the latest BGRA8 lane buffer directly (`captureImage` → processed, `captureNaturalPicture` → natural) and `StillCapture.encode` builds the CGImage with BGRA byte order (`byteOrder32Little | noneSkipFirst`). The internal 16F texture mailboxes are renamed `_latestNaturalTex16F` / `_latestProcessedTex16F` for clarity; the app dev-harness MTKView switches `colorPixelFormat` to `.bgra8Unorm` so the preview blit matches. Supersedes D-2P-11 (the asymmetry it protected is intentionally deleted); retains D-2P-09 (BGRA8 as the cross-platform wire format) and D-2P-10 (no `AVCapturePhotoOutput`). Documented in `docs/superpowers/specs/2026-05-20-8bit-bgra-end-to-end-delivery-design.md` and `docs/superpowers/plans/2026-05-20-8bit-bgra-end-to-end-delivery.md`.
2026-05-20 [P2a true-crop] swift-core — P2a true crop — output resolution = crop region size; removed Stage-04 black-out masking; overrides state.md #67 (which recommended dropping setCropRegion / Option B). Crop = a sub-region resolution change: pipeline recreated on setCropRegion (no AVF reconfigure), even-coords enforced for 4:2:0 chroma. Merged onto migration-2 D-2P-12 (8-bit BGRA): natural/processed/8-bit pools, Pass-7 convert, and seedPreviewMailboxes all size to outputSize; seeding populates the renamed `_latest*Tex16F` / `_latest*Bgra8Tex` / `_latest*Buffer` mailboxes.

2026-05-21 [lifecycle T2] coordinator — Consolidated all lifecycle/interruption tests into one `@Suite struct LifecycleTests` (`CameraKit/Tests/CameraKitTests/LifecycleTests.swift`), per user direction to keep the cross-cutting lifecycle concern in one topical suite. Relocated verbatim: `HitlLifecycleTests` (6 tests, was Stage09Tests.swift) + `ManualClock` (its sole user) + `Stage13Phase2InterruptedStateTests` (1) + `Stage13Phase2ScenePhaseMirrorGuardTests` (4, incl. its private `makeInterruptedEngine` helper) = 11 tests; their old suites removed from Stage09Tests.swift / Stage13Phase2Tests.swift. Pure move, no behavior change: device run is 18/18 green (11 LifecycleTests + 7 SessionStateMachineTests), matching the pre-move baseline. The plan's predicted `scenePhaseActiveFromInterruptedIsSkipped` name collision did not exist (stale plan note — that method lives only in the mirror-guard suite); no rename needed. Canonical filter: `eva-swift-stitchTests/LifecycleTests`. Per `docs/superpowers/plans/2026-05-21-camerakit-lifecycle-ownership.md` Task 2.

2026-05-22 [lifecycle refactor] coordinator — Extracted the App-lifecycle reconciliation cluster from `CameraEngine.swift` into a new `CameraEngine+Lifecycle.swift` (`extension CameraEngine`) — the repo's first `Type+Feature.swift` split (every other source file is flat concept-named; the convention is documented in the new file's header). Moved 10 methods: `setLifecyclePhase` (public), `reconcile` (internal — called by `open()` and `onSessionEvent`), the legacy `backgroundSuspend` / `backgroundResume` / `notifyScenePhasePaused` (internal), and 5 cluster-private helpers (`startSessionIfNeeded`, `osOwnsDevice`, `shouldDeferCommandLabel`, `publishCommandLabel`, `backgroundReconcileParkForTest`). Boundary chosen: host-intent reconciliation (moved) vs OS-event dispatch (`onSessionEvent` + `RecoveryCoordinator`/watchdog handling, kept in `CameraEngine.swift`), which is why `reconcile` is `internal` while its helpers stay `private` to the new file. Swift's cross-file access rule forced 18 members `private → internal` (15 stored/computed properties that cannot live in an extension, plus the `finalizeActiveRecording` / `armWatchdogs` / `publishState` helpers the moved code calls); all widening is intra-module — the public API is unchanged (CONTRACTS public section identical, `setLifecyclePhase` stays `public`). The "only the reconciliation path mutates phase/generation" invariant is now convention-enforced (commented on the lifecycle state block) rather than `private`-enforced. Also corrected the `setLifecyclePhase` Flutter docstring's lifecycle mapping to native UIScene callbacks (`sceneDidBecomeActive → .active`, `sceneWillResignActive → .inactive`, `sceneDidEnterBackground → .background`), matching the same `CameraKit/README.md` fix folded into this commit — `FlutterSceneLifeCycleDelegate` is the correct scene-lifecycle protocol (verified against api.flutter.dev/ios-embedder), but the events were previously the Dart `AppLifecycleState` enum names. Pure move, no behavior change: device build 0 errors / 0 warnings, 208/208 tests in 64 suites green (prior baseline), `swift-format --strict` clean. `CameraEngine.swift` 2211 → 1929 lines.

2026-05-22 [trackertex] coordinator — Tracker lane now downsamples the **processed** (graded) image, not the raw natural lane. `MetalPipeline.encode()` Pass-4 input swapped `naturalTexI → processedTexI` (the `trackerDownsample` shader already documented `processedTex` and uses a generic `inTex` param — host-only change). Rationale (user-directed): brightness/contrast/saturation/gamma/black-balance help the tracker see better too. Ordering is safe — Pass-2 writes `processedTexI` earlier in the same command buffer and Metal hazard tracking inserts the barrier, exactly as Pass-5 (NV12) and Pass-7p already rely on. Also flipped the FrameSet tracker degenerate fallback `trackerBuf ?? naturalForSet → ?? processedForSet` for semantic consistency (rare pool-exhaustion path; never reaches a `.tracker` consumer since `.tracker` only yields when `trackerBuf != nil`). The video-lane natural texture is untouched — it still feeds WB calibration (`dispatchCenterPatchOnNatural`, which requires a pre-grade signal). New test `TrackerSourceFromProcessedTests.trackerReflectsGrade` (in `RgbaConversionTests.swift`) drives a full encode with a strongly-saturated solid color + full-desaturate grade and asserts the tracker output is gray (|R-B|≈0), which only holds when sourced from the graded lane; verified RED (R=210/B=101) → GREEN on physical iPad. Existing tracker/FrameSet suites (Stage06, Stage13Phase2 FrameSet delivery, RgbaConversion tracker + end-to-end) all green on device.

2026-05-22 [trackertex] coordinator — `captureNaturalPicture` re-implemented as an `AVCapturePhotoOutput` one-shot (ISP hardware-processed) → `MetalPipeline.gradeOneShot` (live crop + Pass-2 grade) → **TIFF** cropped to the active region. Now identical to `captureImage` except for its source (ISP one-shot vs live video frame): same shared `AVCaptureDevice` settings (ISO/exposure/WB/focus) and same live `ColorUniform` grade. **Reverses D-2P-10** and supersedes `docs/superpowers/specs/2026-05-15-capture-natural-picture-design.md`; D-2P-12's "retains D-2P-10" note no longer applies. Pieces: `AVCapturePhotoOutput` attached at `open()` (`CameraSession.configure`, `canAddOutput`-guarded, rotation matched ADR-17); `StillPhotoCapture` (settings: 420f, flash off, `.balanced`, no high-res/RAW/HDR override — honors device locks; delegate→continuation bridge, capture fired on `sessionQueue` per ADR-07); `MetalPipeline.gradeOneShot(pixelBuffer:)` runs on the engine actor (NOT sessionQueue) reusing the live PSOs/uniforms, with a 1:1 crop mapping guarded by an input-dims==captureSize check (`MetalError.unsupportedFormat`). Pause contract changed (R6): errors cleanly (`EngineError.capture(.bufferUnavailable)`) when the session isn't running — no last-frame fallback. `captureImage` untouched. Status: code-complete, unit-verified on physical iPad (206/206 suite green, 0 warnings; `gradeOneShot` grade+dimension-guard tests, settings test, not-open guard test). **HITL pending** (ISP visual quality / grade match / crop framing / saved-TIFF orientation / pause-error / capture-returns) — the #1 on-device risk is the photo buffer dims defaulting larger than `captureSize` (would trip the dimension guard → clean throw); prepared fix is pinning `photoOutput.maxPhotoDimensions` to the active format's video dims. Per `docs/superpowers/specs/2026-05-22-isp-natural-capture-design.md` + `docs/superpowers/plans/2026-05-22-isp-natural-capture.md`.

2026-05-22 [image-filename] coordinator — Output file format is now derived from the caller's filename **extension**, at the engine level. Images (`captureImage` + `captureNaturalPicture`, both): nil name → `<Documents>/<timestamp>.png` (PNG); `.png`/`.PNG` → PNG; `.jpg`/`.jpeg` → JPEG (fixed high quality `Constants.jpegCaptureQuality = 0.95` via `kCGImageDestinationLossyCompressionQuality`, never surfaced as a public parameter); `.tif`/`.tiff` → TIFF; a name with no extension throws `StillCaptureError.missingFileExtension`; any other extension throws `StillCaptureError.unsupportedImageFormat`. Video (`startRecording`): nil → `<Documents>/<timestamp>.mp4`; `.mp4` (case-insensitive) → MP4; no extension → `RecordingError.missingFileExtension`; non-mp4 → `RecordingError.unsupportedVideoFormat` (HEVC/bitrate defaults unchanged, not surfaced). Extension matching is case-insensitive throughout. No new dependency: ImageIO (`CGImageDestination`, already imported) natively encodes PNG/JPEG/TIFF — the user's "find a library if needed" contingency did not trigger. **Refactor:** the path-placement + sandbox logic that was `PhotosLibraryClient.resolve(outputURL:defaultExt:)` moved verbatim into a new `OutputPathResolution.swift` (`enum ImageFileFormat` for the extension→`UTType`+quality map; `enum OutputPathResolver` with `image(_:)`/`video(_:)` + private `place`/`defaultURL`); `PhotosLibraryClient.resolve` deleted, `PhotosLibraryClient` shrinks to Photos publish/describe/auth. **Behavior change (intended):** all existing nil-name callers (`ViewModel.swift`, `RecordingViewModel.swift`) now get `.png` stills instead of `.tif` (video unchanged). **Empirical PNG-metadata finding (resolves the advisor's concern):** ImageIO's PNG writer DOES round-trip the EXIF UserComment carrying the `CamPlugin/v1` envelope (lane tag, ISO, exposure, WB gains, lens position) via the `eXIf` chunk on iOS 26 — verified on physical iPad by `CaptureNaturalPictureTests.pngCarriesCamPluginV1`; no metadata loss, so PNG is a first-class format. Resolution tests migrated `PhotosLibraryClientTests` → new `OutputPathResolutionTests` (extension matrix + error cases); `Stage07Tests`/`CaptureNaturalPictureTests` default-ext assertions updated `.tif`/`.jpg` → `.png`. Verified: 39/39 affected suites green on physical iPad (Shreeyak's, iOS 26.4.2), `swift-format --strict` clean. The Flutter/Pigeon Dart bridge (separate repo) is untouched; the new error cases propagate through the existing `EngineError`/error-stream path.

2026-12-28 [rebuild-state] claude — Every `MetalPipeline` is constructed through `CameraEngine.makePipeline`, which writes `currentProcessing` into the new pipeline's uniforms; `setResolution` and the crop rebuild also carry the frame number over, because `Frame.index` is documented as monotonic within a session.

2026-12-28 [recording-stop] claude — A crop change, a resolution change or a teardown finalizes the active recording before it touches the pipeline (owner's decision). It is reported as backgrounding is, by `.finalizing` then `.idle(lastUri:)` on `recordingStateStream()`; that stream carries no reason, so none was added. `finalizeActiveRecording` is single-flight. A recording with no frames is discarded, because finishing an empty `AVAssetWriter` raises a fatal error.

2026-12-28 [rebuild-identity] claude — Work that suspends in `endRecording` compares `cameraSession` by identity afterwards, because the Photos publish can outlast a close and a reopen. `teardown` clears `cameraSession` before its own awaits for the same reason. `stopRecording()` names an ended recording's cause from an engine flag (`recordingEndedByChange`), since the recording itself is already gone.

2026-12-28 [per-frame-camera-values: values] claude — `CameraFrameMetadata` holds two kinds of camera values, always, without a switch. `exposure` (`FrameExposure`) belongs to that very frame: exposure time and gain from the pixel buffer's `MetadataDictionary` attachment, ISO from the sample buffer's Exif attachment. `device` (`DeviceReading`) is a reading of `AVCaptureDevice`: exposure time, ISO, lens position, white-balance gains, the three lock flags, and `reportedNs`, when it was read. iOS gives lens position and white-balance gains for the device only. Apple documents neither attachment for `AVCaptureVideoDataOutput`; on an iPad (A16, iPadOS 27.2.1) both were on every frame of two 20 s recordings, 4800 frames at 240 fps and 1200 frames at 4K 60 fps. With settings locked, no value differs between any two frames of either: 4.086 ms and gain 40 (ISO 720) in the first, 9.984 ms and gain 95.877 (ISO 1725.8) in the second. The device readings behind them were at most 32 ms and 142 ms old. Without the attachments `exposure` is `nil` and is never filled in from the device.

2026-12-28 [per-frame-camera-values: rounding] claude — The Exif record rounds: ISO goes to photography's standard steps (720 → 640, 733.8 → 800, 504 → 500) and exposure time to 1/whole number (4.086 ms → 1/245 s = 4.0816 ms). A change inside a step is invisible there, so `durationNs` and `gain` come from the pixel buffer's own record. gain = `AGC` × `sensorDGain` × `ispDGain` / 256³ / `ispDGainRangeExpansionFactor`; times the format's lowest ISO (18) it gives 18.35, 399.88, 720.0 and 1725.78, equal to the device's ISO in those four cases. The formula was found by fitting; Apple does not publish it. The rounded ISO is named `exifISO` so that nobody takes it for the exact one.

2026-12-28 [per-frame-camera-values: which frame] claude — Three runs with deliberate steps (240 fps and 60 fps) compared the attachments, the device getters and the completion handlers' "first buffer" times. The Exif values changed 0 to 3 frames before the exposure handler's time; the device getters changed on the same frame as the Exif values or one frame later, and exposure time and ISO did not always change together. So a device reading cannot be assigned to a frame, which is why it is a separate type.

2026-12-28 [per-frame-camera-values: cost] claude — `CameraFrameMetadata` stays at 24 bytes, the most Swift keeps inside `any FrameMetadata` without a heap allocation; a test guards it. The device's values sit behind one shared reference, allocated per reading, not per frame. The dictionaries are searched in place. No key-value observation fires per frame while the values hold. A 20 s recording at 1080p 240 fps with a 512x512 crop dropped 0 of 4800 frames at 63 % CPU, peak 68 % (64 % and 70 % before the change), and one at 4K 60 fps with a 1080x1080 crop dropped 0 of 1200 at 38 %, peak 42 % (38 % and 40 %). The cost is below what these tests can show.

2026-12-28 [per-frame-camera-values: heartbeat] claude — Key-value observation alone cannot prove a lock, because an observer that stopped looks like a camera that does not change. `onFrameTick` therefore reads the device every 10th frame, off the delivery queue, and stores the reading unless KVO already delivered a newer one. `reportedNs` advances while the values hold. `isAdjustingExposure` is now observed as well; before, `exposureState` could stay on an old value.

2026-12-28 [per-frame-camera-values: ADR-22] claude — `KVOAsyncStream` buffers `.bufferingNewest(64)`, where ADR-22 prescribes `.bufferingOldest(64)`. Every element is a complete snapshot, so on overflow the newest one must survive; keeping the oldest would leave a stale state as the last word.

2026-12-28 [per-frame-camera-values: timestamps] claude — `Frame.timestampNs` is the sample buffer's presentation time, the capture time, not the time of delivery. On the iPad the session's synchronization clock and the input port's clock are both the host clock, which agrees with `CLOCK_UPTIME_RAW` to within the cost of reading it (under 1 µs). The conversion to nanoseconds is now integer arithmetic; it went through `Double` seconds, which cost about 1 ns. Frame spacing was steady to under 0.5 µs after the first two seconds. The presentation time does not mark the start or middle of the exposure: delivery came about 26 ms after it at both 1 ms and 15 ms of exposure, so it keeps a fixed distance to the end of the exposure or the readout. The middle of the exposure is thus about half the exposure time earlier, plus a constant that is unknown; a flashing light with a known time would measure it.

2026-12-28 [per-frame-camera-values: session clock] claude — `CameraEngine.naturalTap(appliedAt:of:)` compares completion-handler times, which Apple documents as device-clock times, with presentation times on the session clock, without converting. On this iPad both are the host clock, so there is no error, and the code was left alone.

2026-12-28 [per-frame-camera-values: open] claude — Not measured: the constant between the presentation time and the end of the exposure; the iPad clock's error against UTC, and how far it drifts from the capture clock over a long clip; whether other iPad models or system versions write `MetadataDictionary` with the same keys, without which `gain` is `nil` and `durationNs` is the rounded Exif value.

2026-12-28 [white balance at start: preset] claude — Starting with white balance locked to a preset needs a change. `CameraEngine.setWBPreset(_:)` is internal (the `WhiteBalancePreset` enum is public). It needs an open engine, does not record `wbMode` in the current settings, so a later `updateSettings` can return white balance to automatic, and ends by waiting for a natural frame, which outside a calibration nobody produces, so it would throw `noFrameAvailable` after 1 s even though the preset was set. Either make it public and let it record the mode, or, better, add a preset to `CameraSettings` that `CameraSession.applySettings` sets before `startRunning`.

2026-12-28 [white balance at start: stored calibration] claude — Re-applying a calibration at every start works with the public API. After `calibrateWhite()`, keep `wbGainR/G/B` from `currentSettingsSnapshot()` and the parameters from `currentProcessingParametersSnapshot()`. At start, pass `wbMode: .manual` and the gains in `initialSettings` of `open(configuration:)`, which are set before the first frame, and call `setProcessingParams(_:)` after `open()`. The first frames can lack the colour correction. `SettingsPersistence.load()` drops manual white balance on purpose, so the app must store the gains. This was read from the code, not run.

2026-12-28 [tap-to-sample: coordinates] claude — `calibrateWhite(whitePoint:at:)` takes a point as fractions of the delivered frame. The uncorrected image that is sampled and the delivered image are written at the same pixel position by the same kernel (`yuvGradedFused`), after the crop and the mirroring, so no conversion exists that could be wrong. `CalibrationSample.region(around:in:)` is the only place that turns a point into pixels. The engine and an app that draws the square both call it. `calibrateWhite(whitePoint:)` stays in `CameraEngineProtocol`, and calls the new method without a point.

2026-12-28 [tap-to-sample: three faults] claude — Reading the code showed three faults that an off-centre patch would have met. (1) The sampler held a texture without its pixel buffer, so the pool could give the buffer to a later frame while it was read, and the frame's time was published separately. `MetalPipeline.NaturalTap` now holds the texture, the buffer and the time together. (2) After a timeout, the wait for a new frame carried on with the old one. White calibration now throws the cause `noFreshFrame`, and black calibration `MetalError.noFrameAvailable`. (3) The hardware gains came from `grayWorldDeviceWhiteBalanceGains`, which describes the middle of the frame. With a point, the gains are now corrected on the patch itself, in at most 8 settings, until it is within 2% of neutral. Without a point there is one setting, as before.

2026-12-29 [tap-to-sample: every patch is accepted] claude — `calibrateWhite` measures and applies any patch, also a dark, clipped or coloured one, with or without a point. The owner decided this: the operator sees the result and cancels a bad one. The refusal of a patch below 20% brightness, which v2.2.0 has, is removed. A black or clipped patch cannot produce an illegal value: `grayWorldGains` floors each channel at 0.0001, limits each step to a factor of 1.19 and clamps every gain to 1...`maxWhiteBalanceGain`; `whiteBalanceResidual` floors each linear channel at 0.0001, so a channel is multiplied by at most 9,560. `EngineError.whiteBalanceCalibrationFailed` carries a `cause` beside the English `reason`: `noFreshFrame`, or `invalidPoint` when a coordinate is not a number. This changes the case's associated values; the Flutter adapter's switch was adapted.

2026-12-28 [tap-to-sample: cancel] claude — `whiteBalanceSnapshot()` and `restoreWhiteBalance(_:)` were added for the Cancel button. `currentSettingsSnapshot()` and `updateSettings` could not do it safely: settings are merged, so an unset white balance mode cannot be written back; `updateSettings` switches the correction off when it returns to automatic, so the order of the two calls matters; and with `.locked` only the device knows the gains. Gains held by `.locked` come back as `.manual` with the same values. A calibration that throws, or is cancelled by a close or an interruption, now restores what was in force; before, it returned white balance to automatic, which switched off an earlier calibration. That goes back one call only, so after an unconfirmed tap an app restores the snapshot it took when calibration was started. During a calibration both calls throw `calibrationInProgress`; there is no public way to cancel one, so an app waits for the call to end and then restores. A restore suspends for up to 400 ms while the camera applies the gains. The two calibrations, the snapshot, another restore and `updateSettings` with a white balance field are refused with the same error until it returns; otherwise a quick new calibration would keep the cancelled gains as its starting point, and the restore would write into the middle of it.

2026-12-29 [tap-to-sample: calibrated flag] claude — The engine keeps `isWhiteBalanceCalibrated` as its own value. `enableWhiteBalance()` used to infer it from a colour-cast factor other than 1, but a sample with three equal channels gives exactly 1, 1, 1. The camera's 8-bit chroma has no value for exactly grey, so a real sample is always a little off; the flag does not depend on that. `WhiteBalanceSnapshot` carries the flag, so a restore to the time before the first calibration takes it back. Factors that an app or the stored settings bring in count as calibrated when any of them, or the white level, differs from 1.

2026-12-29 [tap-to-sample: iPad proof] claude — On the iPad (A16), the colour that `calibrateWhite` reports equals the mean of the reported square in the delivered frame it names, within 0.48 of 255 levels at all 47 measured points. The mean was computed on the Mac by separate code (`scripts/check_white_calibration.py` in Barreleye Recorder) from the frame that a subscriber stored. The tolerance is 0.6 levels, because rounding the delivered frame to 8 bits moves a mean by up to 0.5.

Three errors are ruled out. *Wrong place:* the square mirrored left-right or up-down, swapped in x and y, or moved to the centre differs by 2.9 levels or more at every point away from the centre. *Corrected picture:* in a second calibration at the same 47 points, the corrected frame differs from the sample by 52 to 230 levels. *Older frame:* the frame before differs by more than 1.8 levels at all points but 1440 none and 1080 corner-left-top.

Cancel after two taps was run 13 times and brought back what was in force before each time: identical gains and correction from a calibration, automatic mode and the same correction from automatic white balance. At crop 1080 the camera's gains were 1.2451, 1.0000, 2.6694 before, 1.2676, 1.0000, 2.6609 after the second tap, and 1.2451, 1.0000, 2.6694 after Cancel. In five of the runs the second tap was on a nearly black square, with 1 to 26 levels per colour. It was accepted with gains between 1 and 2.68 and a white level of up to 1,620, and Cancel undid it.

Not proven with the real camera: a saturated square, because the brightest one in the dim room had 235 to 239 levels per colour (a test with a simulated camera covers it), and the way from a finger to the point (the four-colour card check in Barreleye's `Labs/WhiteCalibration/README.md` covers it).

"Sample" is the second sample, in levels. "Before" and "after" are the largest differences of the first and second sample from the stored frames. "Wrong square" is the smallest difference that a wrong square would have given, and "frame before" the difference that an older frame would have given. In the points "none" and "centre" the wrong squares are the same place.

| Crop | Point | x, y, side | Sample R G B | Before | After | Wrong square | Frame before |
|---|---|---|---|---|---|---|---|
| 1440 | none | 698, 698, 44 | 52.4 54.7 47.3 | 0.17 | 0.20 | - | 1.75 |
| 1440 | centre | 698, 698, 44 | 67.8 67.8 69.7 | 0.07 | 0.16 | - | 7.04 |
| 1440 | corner-left-top | 0, 0, 44 | 169.1 172.9 172.7 | 0.15 | 0.21 | 67.71 | 14.01 |
| 1440 | corner-right-top | 1396, 0, 44 | 104.8 106.0 105.4 | 0.21 | 0.17 | 43.52 | 3.72 |
| 1440 | corner-left-bottom | 0, 1396, 44 | 41.4 43.0 46.0 | 0.05 | 0.09 | 23.02 | 5.70 |
| 1440 | corner-right-bottom | 1396, 1396, 44 | 145.7 144.6 143.9 | 0.08 | 0.15 | 32.23 | 4.37 |
| 1440 | lit-1 | 1388, 8, 44 | 107.3 108.3 112.0 | 0.35 | 0.14 | 22.72 | 9.85 |
| 1440 | lit-2 | 68, 8, 44 | 116.6 116.5 118.9 | 0.11 | 0.06 | 26.17 | 3.13 |
| 1440 | lit-3 | 1328, 1388, 44 | 109.0 109.4 111.5 | 0.13 | 0.16 | 23.36 | 11.59 |
| 1440 | lit-4 | 8, 1268, 44 | 180.3 181.0 181.4 | 0.06 | 0.07 | 72.04 | 13.20 |
| 1440 | lit-5 | 1388, 728, 44 | 109.4 111.1 104.8 | 0.08 | 0.05 | 7.34 | 3.70 |
| 1440 | lit-6 | 668, 1328, 44 | 133.6 134.3 129.1 | 0.10 | 0.20 | 15.21 | 9.88 |
| 1440 | lit-7 | 668, 68, 44 | 184.3 185.4 187.1 | 0.17 | 0.09 | 47.72 | 16.76 |
| 1080 | none | 523, 523, 33 | 46.0 49.7 41.1 | 0.13 | 0.15 | - | 7.86 |
| 1080 | centre | 523, 523, 33 | 65.9 65.1 62.3 | 0.14 | 0.10 | - | 7.23 |
| 1080 | corner-left-top | 0, 0, 33 | 60.0 54.4 64.5 | 0.21 | 0.16 | 11.48 | 1.20 |
| 1080 | corner-right-top | 1047, 0, 33 | 142.4 144.5 143.5 | 0.07 | 0.08 | 81.66 | 21.66 |
| 1080 | corner-left-bottom | 0, 1047, 33 | 194.5 192.0 192.6 | 0.25 | 0.16 | 98.33 | 24.28 |
| 1080 | corner-right-bottom | 1047, 1047, 33 | 54.6 47.3 53.4 | 0.30 | 0.15 | 11.40 | 14.37 |
| 1080 | lit-1 | 1041, 6, 33 | 118.4 121.6 119.2 | 0.09 | 0.04 | 62.33 | 11.19 |
| 1080 | lit-2 | 6, 996, 33 | 133.9 129.7 134.4 | 0.21 | 0.11 | 39.50 | 23.02 |
| 1080 | lit-3 | 96, 6, 33 | 86.0 87.4 89.0 | 0.15 | 0.05 | 23.36 | 3.02 |
| 1080 | lit-4 | 771, 951, 33 | 160.1 163.7 162.8 | 0.25 | 0.14 | 43.36 | 23.07 |
| 1080 | lit-5 | 546, 51, 33 | 106.0 106.8 109.0 | 0.19 | 0.10 | 23.78 | 3.89 |
| 1080 | lit-6 | 6, 546, 33 | 82.1 84.6 85.4 | 0.24 | 0.12 | 18.07 | 19.31 |
| 1080 | lit-7 | 366, 906, 33 | 144.9 145.7 148.2 | 0.32 | 0.18 | 7.30 | 15.56 |
| 540 | none | 261, 261, 17 | 9.4 10.1 7.2 | 0.24 | 0.12 | - | 20.05 |
| 540 | centre | 261, 261, 17 | 27.8 29.6 33.2 | 0.15 | 0.15 | - | 17.92 |
| 540 | corner-left-top | 0, 0, 17 | 27.0 23.8 23.8 | 0.17 | 0.14 | 4.43 | 7.67 |
| 540 | corner-right-top | 523, 0, 17 | 76.3 77.4 80.8 | 0.15 | 0.17 | 15.19 | 30.06 |
| 540 | corner-left-bottom | 0, 523, 17 | 29.0 28.1 27.1 | 0.41 | 0.21 | 11.49 | 82.07 |
| 540 | corner-right-bottom | 523, 523, 17 | 32.7 27.5 37.0 | 0.21 | 0.12 | 3.65 | 25.90 |
| 540 | lit-1 | 25, 385, 17 | 26.4 25.7 25.0 | 0.44 | 0.24 | 5.22 | 74.81 |
| 540 | lit-2 | 227, 2, 17 | 71.2 70.1 71.7 | 0.37 | 0.40 | 37.04 | 24.96 |
| 540 | lit-3 | 205, 70, 17 | 30.3 29.6 29.3 | 0.26 | 0.11 | 7.45 | 88.11 |
| 540 | lit-4 | 70, 340, 17 | 97.8 96.6 97.7 | 0.32 | 0.39 | 38.90 | 18.51 |
| 512 | none | 248, 248, 16 | 26.5 26.8 21.8 | 0.48 | 0.42 | - | 8.45 |
| 512 | centre | 248, 248, 16 | 31.2 28.9 29.9 | 0.36 | 0.07 | - | 14.38 |
| 512 | corner-left-top | 0, 0, 16 | 26.4 24.8 21.2 | 0.07 | 0.12 | 9.13 | 10.22 |
| 512 | corner-right-top | 496, 0, 16 | 23.2 23.6 24.1 | 0.09 | 0.17 | 5.92 | 29.88 |
| 512 | corner-left-bottom | 0, 496, 16 | 53.7 54.3 53.3 | 0.21 | 0.11 | 35.74 | 8.04 |
| 512 | corner-right-bottom | 496, 496, 16 | 29.6 27.9 27.9 | 0.15 | 0.16 | 2.96 | 22.75 |
| 512 | lit-1 | 24, 386, 16 | 28.5 26.1 27.3 | 0.31 | 0.07 | 3.46 | 74.99 |
| 512 | lit-2 | 194, 2, 16 | 40.5 41.8 39.7 | 0.26 | 0.26 | 14.56 | 49.68 |
| 512 | lit-3 | 66, 322, 16 | 102.1 100.7 123.2 | 0.10 | 0.19 | 59.30 | 89.72 |
| 512 | lit-4 | 216, 66, 16 | 107.8 108.8 107.8 | 0.18 | 0.29 | 31.90 | 66.83 |
| 512 | lit-5 | 24, 344, 16 | 109.0 110.2 106.7 | 0.17 | 0.31 | 41.18 | 77.43 |

2026-12-29 [photo quality: manual exposure] claude — `OpenConfiguration.photoQualityPrioritization` now defaults to `.speed`, by the owner's decision, because at 4032x3024 only `.speed` keeps a manual shutter and ISO in `captureNaturalPicture`. On the iPad (A16) in a dim room, photos at 4032x3024 with `.balanced` and `.quality` replaced both values at every one of four levels: 30.29 ms at ISO 752 became 40 ms at ISO 500, and 0.25 ms at ISO 752 became 10 ms at ISO 20. A photo took 0.7 s instead of 0.08 s. With `.speed` the photos kept the values. At 3840x2160 (60 fps) and 1920x1080 (240 fps) all three qualities kept them, because those formats support no higher photo quality. Darkness was made with a shorter shutter, not with less light; a bright scene was not measured. The file's exposure and ISO are written from the camera's settings and not from the photo, so the file does not show the replacement; the log line `[natural] photo taken with` does. The test and its table are in Barreleye Recorder, `Labs/PhotoQuality/README.md`.

<!-- new entries go above this line; keep the stage header last -->
