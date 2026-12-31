import AVFoundation
import Atomics
import CoreMedia
import CoreVideo
import FrameTransport
import Metal
import Photos
import Synchronization
import UniformTypeIdentifiers

/// The public actor that orchestrates the entire camera pipeline.
/// This is the ONLY type callers interact with at the API layer.
///
/// ADR-07: All AVCaptureSession mutations go through sessionQueue.
/// ADR-09: submissionGate guards every commandBuffer.commit() on the delivery queue.
/// ADR-22: stateStream() returns AsyncStream<SessionState> buffered with .bufferingOldest.
/// ADR-30: async-with-timeout (runOnQueue) for session lifecycle — see Recording.swift finalize.
/// ADR-32: Production code never creates AVCaptureDevice directly — CameraSession handles that.

/// Test-only seam for the `.background` reconcile path (P2).
///
/// Nil in production, so the ordered suspend pays no array allocation and no park
/// `await`. Consolidates the action trace and the one-shot latest-intent-wins
/// interleave park that the suspend path used to thread through four standalone
/// actor fields. Mutated only from `CameraEngine`'s actor-isolated methods, so it
/// needs no `Sendable` conformance — the actor serializes every access and the
/// instance never crosses an isolation boundary.
final class LifecycleTestHook {
    /// Ordered trace of the suspend steps (`disarm` / `finalize` / `drain` / `stop`).
    var actions: [String] = []
    /// One-shot: when set, the next `.background` reconcile parks at its
    /// post-disarm checkpoint and suspends until released.
    var parkArmed = false
    /// True once an armed reconcile has parked.
    var parked = false
    /// Continuation the parked reconcile suspends on.
    var parkRelease: CheckedContinuation<Void, Never>?
    /// Calls that have reached the wait for another call's recording drain.
    var recordingStopWaiters = 0
}

public actor CameraEngine {

    // MARK: - Private state

    var cameraSession: CameraSession?
    var captureDelegate: CaptureDelegate?
    var metalPipeline: MetalPipeline?
    private var stillCapture: StillCapture?
    /// Stage 06: public consumer registry per D-01 / D-03.
    ///
    /// Lifetime matches the engine; every `open()` passes this same instance to
    /// the `MetalPipeline` so publication (nonisolated `yield` on the delivery
    /// queue) and subscription (actor-isolated `subscribe` from Swift callers)
    /// share state.
    public nonisolated let consumers: ConsumerRegistry = ConsumerRegistry()
    private var deliveryQueue: DispatchQueue?
    // Bug 3 fix (docs/stage-11-pre-existing-bugs.md): continuations live in nonisolated
    // Mutex boxes so the AsyncStream init closure can install them synchronously. The
    // previous `Task { await self?.setXContinuation(c) }` hop returned to the caller
    // before the continuation was non-nil; emits during that window were dropped.
    private nonisolated let stateContinuationBox =
        Mutex<AsyncStream<SessionState>.Continuation?>(nil)
    // Bug 5: eagerly constructed in init() so the continuation is installed in
    // the box BEFORE any publishX(...) can fire. Write-once-before-read mailbox
    // per `Mailbox<T>` contract.
    private let cachedStateStream = Mailbox<AsyncStream<SessionState>>()
    private nonisolated let errorContinuationBox =
        Mutex<AsyncStream<CameraError>.Continuation?>(nil)
    private let cachedErrorStream = Mailbox<AsyncStream<CameraError>>()
    /// Authoritative SessionState — see `SessionStateMachine`.
    var stateMachine = SessionStateMachine()

    /// Derived: open if any state other than `.closed`.
    ///
    /// Post-Stage-12 hardening: the prior stored `isOpen: Bool` was a
    /// 2-state degenerate view of a 7-case enum; `SessionStateMachine` is
    /// now the single source of truth. See DECISIONS entry 2026-05-15.
    var isOpen: Bool { stateMachine.current != .closed }
    // internal (not private) so `CameraEngine+TestSupport.swift` can reach it.
    var currentSettings: CameraSettings?
    /// Latest `ProcessingParameters` applied via `setProcessingParams(_:)`.
    ///
    /// `nil` until first apply / post-`close()`. Read by
    /// `currentProcessingParametersSnapshot()` (Phase-2 §2b — VM mirror sync
    /// after engine-side calibration).
    private var currentProcessing: ProcessingParameters?
    /// In-flight calibration sentinel (Phase-2 §2b).
    ///
    /// Non-nil while `calibrateWhite()` / `calibrateBlack()` is
    /// running — `updateSettings()` (when WB fields are present) and
    /// `setResolution()` throw `.calibrationInProgress`. `close()` and the
    /// `.interrupted` `SessionState` route call `cancel()` here.
    private var calibrationTask: Task<CalibrationResult, Error>?
    /// True while `restoreWhiteBalance(_:)` runs, which waits for the camera to apply the gains.
    private var isRestoringWhiteBalance = false
    /// True while a calibration or a restore writes the white balance, so that no other call may.
    private var isWhiteBalanceBusy: Bool { calibrationTask != nil || isRestoringWhiteBalance }
    /// True when the stored colour-cast factors and white level come from a calibration.
    ///
    /// The factors alone do not tell: a sample with three equal channels gives exactly 1.
    private var isWhiteBalanceCalibrated = false
    /// Diagnostics from the most recent `calibrateBlack()` — the calibration
    /// task shares the `calibrationTask` exclusivity guard (typed `CalibrationResult`),
    /// so the black-point debug payload is stashed here and returned by the caller.
    private var lastBlackPointDebug: BlackPointDebug?
    private nonisolated let frameResultContinuationBox =
        Mutex<AsyncStream<FrameResult>.Continuation?>(nil)
    private let cachedFrameResultStream = Mailbox<AsyncStream<FrameResult>>()
    private var frameCounter: UInt64 = 0

    // Defensive first-frame gate: `open()` waits for the first delivered frame so a
    // configured-but-dead session fails at the call site instead of silently
    // stalling. Set true by `onFrameTick` on the first frame; reset in `close()`.
    private var firstFrameArrived = false
    private var firstFrameContinuation: CheckedContinuation<Bool, Never>?

    // Set by `performTeardownAndReopen` immediately before its `open()` so that
    // reopen skips the first-frame check (recovery owns stall detection there).
    // Read-and-cleared at the top of `open()`.
    private var pendingRecoveryReopen = false

    // The coordinator whose reopen is under way. A recovery teardown moves it here from
    // `recovery`, so that late faults from the outgoing session reach no coordinator while
    // a reopen that throws is still retried. Released by the reopen or by `close()`.
    private var reopeningRecovery: RecoveryCoordinator?

    // Names the recovery that may act on the engine. Every coordinator takes a new number,
    // which its hooks carry; a full close, or another app taking the camera, ends it.
    // Entering recovery suspends between its steps, so a coordinator can outlive its
    // session at any of them, and the steps that are left must then do nothing.
    var recoveryID: UInt64 = 0

    // Test-only: how many of the next recovery reopens throw.
    var recoveryReopenFailuresForTest = 0

    // Test-only override for the first-frame deadline (seconds); `nil` = the
    // `Constants.firstFrameTimeoutSeconds` default. Set to a tiny value to force
    // the timeout path deterministically. See `_setFirstFrameTimeoutForTest`.
    var firstFrameTimeoutOverride: Double?

    // recovery-restart-budget: engine-level recovery escalation budgets. They
    // persist across reopens (the RecoveryCoordinator is recreated per open(), so
    // its own attempt counter cannot). Reset to 0 on a delivered frame (onFrameTick)
    // and on a user-initiated open(); incremented per recovery reopen; drive the
    // quick → full-restart → terminal-fatal escalation in performTeardownAndReopen.
    private var recoveryReopensWithoutFrame = 0
    private var fullRestartCount = 0

    // The configuration in force, which a recovery reopen opens with. `open()` sets it, and
    // `publishStreamConfiguration()` keeps its resolution and crop up to date, so recovery
    // brings back what the host was last told.
    // Internal (not private) so tests can see whether `open()` ran.
    var activeConfiguration: OpenConfiguration?

    // Test-only: when true, onFrameTick drops the frame (no first-frame signal, no
    // budget reset) so a test can simulate a persistent no-frame fault and exercise
    // the recovery escalation deterministically without the watchdog.
    var suppressFrameDeliveryForTest = false

    // Test-only: shrink the escalation budgets so a test reaches the terminal fatal
    // in a few reopens instead of ~24. `nil` = the Constants defaults.
    var recoveryMaxRetriesOverride: Int?
    var maxFullRestartsOverride: Int?

    // Phase-2 §2c — active stream-configuration stream.
    private nonisolated let streamConfigContinuationBox =
        Mutex<AsyncStream<StreamConfiguration>.Continuation?>(nil)
    private let cachedStreamConfigStream = Mailbox<AsyncStream<StreamConfiguration>>()
    private var currentCropRegion: Rect?
    // Crop policy/geometry split (camera-crop-config D3). `cropEnabled` is the
    // policy (full-frame when false); `configuredCrop` remembers the last geometry
    // so disable→re-enable restores it. Both default to disabled/full-frame.
    private var cropEnabled: Bool = false
    private var configuredCrop: Rect?
    // Consumer-requested tracker-lane height (`OpenConfiguration.trackerHeight`),
    // persisted so pipeline rebuilds (`setResolution`, `setCropRegion`) preserve
    // it. `nil` → package default (`Constants.trackerHeightPx`).
    private var currentTrackerHeight: Int?

    var watchdogs: WatchdogPair?
    var recovery: RecoveryCoordinator?
    // internal (not private) so `CameraEngine+TestSupport.swift` can reach it.
    let clock: any CameraKitClock
    private var aeMonitorTask: Task<Void, Never>?
    private var fpsWindowStartMs: UInt64 = 0
    private var fpsFrameCount: Int = 0
    private var fpsLowStreak: Int = 0

    // ADR-09: GPU submission gate. Shared by reference with MetalPipeline.
    // Reads: delivery queue (.acquiring load). Writes: engine actor (.sequentiallyConsistent store).
    // `let` — same instance for the lifetime of the engine; nonisolated for synchronous
    // access by tests and by MetalPipeline (which holds it as a reference).
    nonisolated let submissionGate: ManagedAtomic<Bool> = ManagedAtomic(true)

    /// Session identity.
    ///
    /// Bumped on every close() and on entry to recovery. Completion handlers,
    /// watchdogs, and retry tasks compare against this to detect that they were
    /// armed for a stale session (D-10, Inv 9, Inv 12).
    nonisolated let sessionToken: ManagedAtomic<UInt64> = ManagedAtomic(0)

    // Bug 4 fix: previewTex accessors forward live to MetalPipeline mailboxes
    // (`latestProcessedBgra8Tex`) — which the pipeline rewrites every frame.
    // (remove-natural-lane: the natural BGRA8 preview texture was removed.)
    // The previous capture-once snapshot pattern sat on whichever
    // pool buffer was dequeued at open() time and froze whenever pool rotation
    // moved past it (typical after any transient back-pressure). Tracker tex
    // already followed this live-forward pattern (line ~565).

    // Bug 4 / G-13: pipeline handle lives in a `Mailbox<T>` — single writer
    // (engine actor in `open()` / `close()`); readers wherever the pipeline's
    // own mailboxes need to be consulted (`currentTexture(stream:)`,
    // `currentPixelBuffer(stream:)`). Written exactly once per open / cleared
    // once per close; the mailbox holds a single pointer-sized reference.
    // internal (not private) so `CameraEngine+TestSupport.swift` can reach it.
    let _metalPipeline = Mailbox<MetalPipeline>()

    /// `Frame.index` of the next pipeline's first frame.
    ///
    /// The index is monotonic within a session and a rebuild does not end the session,
    /// so each swap saves it here (`saveNextFrameNumber()`) and `open()` resets it.
    private var nextFrameNumber: UInt64 = 0

    // frame-metadata-signals: latest device report, shared by reference with every
    // MetalPipeline (passed into init, like the gate/token). `renderFrame` reads
    // `.latest` to build `CameraFrameMetadata` for each arriving frame. Engine-owned
    // so it survives pipeline rebuilds (setResolution/recovery); written by
    // `snapshotForwardTask` from the device KVO stream, and refreshed by `onFrameTick`.
    private let deviceReportMailbox = Mailbox<DeviceReport>()
    // Forwards every `device.snapshotStream()` value into `deviceReportMailbox`.
    // Separate from `aeMonitorTask` (whose timeout branch can early-return) so
    // snapshot forwarding never stops mid-session. Cancelled in `close()`.
    private var snapshotForwardTask: Task<Void, Never>?

    // MARK: - Public API

    // Lifecycle reconciliation state (this block through `lifecycleTestHook`).
    // The methods that read and mutate it live in `CameraEngine+Lifecycle.swift`;
    // these are `internal` rather than `private` only so that extension can reach
    // them. The "only the reconciliation path mutates phase/generation" invariant
    // is by convention, not access control.

    /// The host's current lifecycle phase — the single source of truth the
    /// reconciliation routine reads.
    ///
    /// Set at construction (`initialPhase`) and on every `setLifecyclePhase(_:)`;
    /// no `previousPhase`, no sticky flag. Mutated by the reconciliation path
    /// (Task 5+); at construction it is only recorded.
    var currentPhase: AppLifecyclePhase

    /// Reconcile's last session-running *decision* — observability only.
    ///
    /// Never read by `reconcile` (so it is not a "sticky flag" the design
    /// forbids — that rule bans reconcile *reading* prior phase/state). The test
    /// pattern has no real `AVCaptureSession` to mirror (`_markOpenForTest`
    /// leaves `cameraSession` nil), so this records the decision instead; tests
    /// read it via `_isSessionRunningForTest`.
    var reconciledSessionRunning = false

    /// Monotonic generation for latest-intent-wins (F1).
    ///
    /// Bumped on every `reconcile` entry so a later call supersedes an in-flight
    /// one; the `.background` path re-checks it after each suspending step and
    /// aborts a superseded reconcile before it applies stale work.
    var reconcileGeneration: UInt64 = 0

    /// Camera-permission probe the `.active` reconcile reads to detect mid-session
    /// revocation — injectable for tests (defaults to the live AVFoundation check).
    ///
    /// See `_setPermissionStatusForTest`. Only relevant on a `.background → .active`
    /// resume: backgrounding stops the session, so the app survives a permission
    /// revocation in Settings that would otherwise terminate a process holding a
    /// live capture session.
    var permissionStatusProvider: () -> CameraPermissionStatus = {
        CameraEngine.cameraPermissionStatus()
    }

    /// Test-only seam for the `.background` reconcile path — nil in production (P2).
    ///
    /// Holds the ordered action trace (so a unit test can assert
    /// `disarm < drain < stop` without real hardware) and the one-shot
    /// latest-intent-wins interleave park. Installed by
    /// `_installLifecycleTestHookForTest()` / `_armBackgroundReconcileParkForTest()`;
    /// when nil the suspend records nothing and the park is a no-op. See
    /// `LifecycleTestHook`.
    var lifecycleTestHook: LifecycleTestHook?

    public init(initialPhase: AppLifecyclePhase, clock: any CameraKitClock = SystemClock()) {
        self.currentPhase = initialPhase
        self.clock = clock
        // Bug 5 (docs/stage-11-pre-existing-bugs.md): eagerly construct each
        // cached stream so its continuation is installed in the box *before*
        // any publishX(...) can fire. The lazy first-call pattern dropped the
        // .streaming emit fired inside engine.open() because ViewModel.start()
        // did not call stateStream() until after open() returned.
        self.cachedStateStream.store(
            AsyncStream<SessionState>(
                SessionState.self,
                bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
            ) { [weak self] continuation in
                self?.stateContinuationBox.withLock { $0 = continuation }
            })
        self.cachedErrorStream.store(
            AsyncStream<CameraError>(
                CameraError.self,
                bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
            ) { [weak self] continuation in
                self?.errorContinuationBox.withLock { $0 = continuation }
            })
        self.cachedFrameResultStream.store(
            AsyncStream<FrameResult>(
                FrameResult.self,
                bufferingPolicy: .bufferingNewest(1)
            ) { [weak self] continuation in
                self?.frameResultContinuationBox.withLock { $0 = continuation }
            })
        self.cachedStreamConfigStream.store(
            AsyncStream<StreamConfiguration>(
                StreamConfiguration.self,
                bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
            ) { [weak self] continuation in
                self?.streamConfigContinuationBox.withLock { $0 = continuation }
            })
        self.cachedRecordingStream.store(
            AsyncStream<RecordingState>(
                RecordingState.self,
                bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
            ) { [weak self] continuation in
                self?.recordingContinuationBox.withLock { $0 = continuation }
            })
    }

    /// Returns the engine's actual current `SessionState` (the state machine's
    /// live value).
    ///
    /// A fresh point-in-time read — NOT a replay of a past event. Lets a late
    /// observer (e.g. a Flutter preview widget that subscribes after `open()`
    /// already published `.streaming`) learn the true current state instead of
    /// waiting for the next transition. `.closed` before `open()`.
    public func currentStateSnapshot() -> SessionState { stateMachine.current }

    /// Returns the last successfully committed settings, or nil if none have been applied.
    public func currentSettingsSnapshot() -> CameraSettings? { currentSettings }

    /// Returns the last applied `ProcessingParameters`, or nil if none have been applied.
    ///
    /// Symmetric with `currentSettingsSnapshot()`. Used by
    /// `CalibrationViewModel` to refresh its mirror after engine-side
    /// calibration. Phase-2 §2b.
    public func currentProcessingParametersSnapshot() -> ProcessingParameters? {
        currentProcessing
    }

    /// Opens the camera session and returns capabilities.
    ///
    /// - Throws: `EngineError.alreadyOpen` if already open.
    /// - Throws: `EngineError.cameraDenied` if permission not granted.
    /// - Throws: `EngineError.noBackCamera` if no back camera found.
    /// - Throws: `EngineError.settingsConflict` if the camera does not offer the requested
    ///   resolution or frame rate, or if the settings do not fit them. The settings are
    ///   `initialSettings` merged onto those in force before the last `close()`. The camera and
    ///   the engine's settings are then unchanged, so `open` works with the earlier configuration.
    /// - Throws: `EngineError.metal(_:)` if MetalPipeline fails to initialise.
    public func open(configuration: OpenConfiguration = OpenConfiguration()) async throws
        -> SessionCapabilities
    {
        // Read-and-clear the recovery-reopen flag (set by performTeardownAndReopen
        // just before this call). On a recovery reopen the first-frame check is
        // skipped — the watchdog + recovery budget own stall detection there.
        let fromRecovery = pendingRecoveryReopen
        pendingRecoveryReopen = false
        let recoveryAtEntry = recoveryID
        // Recovery reopens an engine that is still open (`.recovering`) but has no session.
        guard !isOpen || (fromRecovery && isAwaitingRecoveryReopen) else {
            throw EngineError.alreadyOpen
        }
        if !fromRecovery {
            // User-driven open starts with a fresh recovery escalation budget.
            recoveryReopensWithoutFrame = 0
            fullRestartCount = 0
        }
        #if DEBUG
        if fromRecovery, recoveryReopenFailuresForTest > 0 {
            recoveryReopenFailuresForTest -= 1
            throw EngineError.sessionLifecycleTimeout
        }
        #endif
        CameraKitLog.notice(.engine, "open: requesting camera permission")

        // 1. Camera permission (ADR-32: permission check uses AVFoundation directly —
        //    it's a process-level gate, not a device operation).
        let granted = await AVCaptureDevice.requestAccess(for: .video)
        guard granted else { throw EngineError.cameraDenied }

        // 1b. Eager Photos auth — request alongside camera so the user sees both
        //     prompts at first launch, not mid-capture. Photos is optional;
        //     denial does not fail open() (RecordingOptions.photosDestination
        //     default is .none).
        let photosStatus = await PhotosLibraryClient.authorizationProvider()
        CameraKitLog.notice(.engine, "open: photos auth status=\(photosStatus.rawValue)")
        // The host may have closed the engine during the two requests above. A close that is
        // still under way has changed `recoveryID` but not yet published `.closed`.
        if fromRecovery, recoveryID != recoveryAtEntry || !isAwaitingRecoveryReopen {
            throw EngineError.notOpen
        }

        // 2. Set up queues and delegates.
        let session = CameraSession()
        let delegate = CaptureDelegate()
        let delivery = DispatchQueue(label: "com.cambrian.camerakit.delivery", qos: .userInitiated)

        // 3. Configure the session on sessionQueue (ADR-07, ADR-30).
        //    session.configure() runs synchronously on the queue; the closure only
        //    touches session internals — no actor re-entry.
        //    The settings to come are checked first, against the format that is about to be
        //    chosen. A recovery reopen is not refused: it moves them into range (step 9a).
        let settingsToCome =
            fromRecovery
            ? nil : configuration.initialSettings.map(mergedOntoCurrentSettings) ?? currentSettings
        let (device, captureSize): (any CaptureDeviceProviding, Size) = try session.sessionQueue.sync {
            // Validate-and-apply the requested capture resolution against the device's
            // supported formats (camera-crop-config D1): unsupported → settingsConflict;
            // nil → device default.
            try session.configure(
                deliveryQueue: delivery,
                sampleBufferDelegate: delegate,
                requestedSize: configuration.captureResolution,
                targetFps: configuration.targetFps ?? Constants.frameRateTargetFPS,
                orientationAngleDeg: configuration.captureOrientationAngleDeg,
                photoQualityPrioritization: configuration.photoQualityPrioritization,
                checkSettings: { limits in
                    if let settingsToCome { try limits.check(SettingsCoupling.coupled(settingsToCome)) }
                })
        }

        // 4. Metal pipeline.
        // Crop-on-open (camera-crop-config D3): separate crop *policy* (enabled vs
        // full-frame) from *geometry* so a later toggle/re-enable doesn't lose the
        // rect.
        //   • cropRegion != nil   → that rect is the configured crop, enabled.
        //   • cropRegion == nil && cropEnabled → centered Constants.cropDefault*
        //                            clamped to the capture resolution (first frame
        //                            already cropped — no full-frame-then-crop step).
        //   • otherwise           → full-frame output (the default).
        // The rect is a TRUE crop: validated against the active capture resolution
        // (in-bounds, even coords for 4:2:0); Pass-1 reads the sub-region.
        let openOutputSize: Size?
        let openCropOrigin: (x: Int, y: Int)
        let openCrop: Rect?
        if let crop = configuration.cropRegion {
            try validateCropRegion(crop, captureSize: captureSize)
            openCrop = crop
        } else if configuration.cropEnabled {
            openCrop = Self.centeredDefaultCrop(in: captureSize)
        } else {
            openCrop = nil
        }
        if let crop = openCrop {
            openOutputSize = Size(width: crop.width, height: crop.height)
            openCropOrigin = (crop.x, crop.y)
        } else {
            openOutputSize = nil
            openCropOrigin = (0, 0)
        }
        // A crop that was switched off before the fault can still be switched on after it.
        if !fromRecovery { configuredCrop = openCrop }
        self.cropEnabled = (openCrop != nil)
        currentTrackerHeight = configuration.trackerHeight
        // A recovery reopen continues the session: `Frame.index` keeps rising, and a later
        // `stopRecording()` still learns that recovery ended the recording.
        if !fromRecovery {
            nextFrameNumber = 0
            recordingEndedByChange = false
        }
        let pipeline = try makePipeline(
            captureSize: captureSize, outputSize: openOutputSize, cropOrigin: openCropOrigin)

        // 5. Wire sample buffer → Metal encode.
        //    Closure runs on delivery queue (ADR-02); pipeline is @unchecked Sendable.
        //    Capture `self` and dispatch through `_metalPipeline` — that slot is
        //    rewritten by `setResolution()` when the pipeline is rebuilt, so the
        //    closure must read it live each frame rather than capture the original
        //    `pipeline` reference (which goes nil at the first `setResolution`).
        delegate.onSampleBuffer = { [weak self] sampleBuffer in
            try? self?._metalPipeline.latest?.renderFrame(sampleBuffer: sampleBuffer)
        }
        delegate.engine = self

        // 6. Store state.
        self.cameraSession = session
        session.onSessionEvent = { [weak self, weak session] event in
            Task { [weak self, weak session] in
                guard let session else { return }
                await self?.onSessionEvent(event, from: session)
            }
        }
        self.captureDelegate = delegate
        self.metalPipeline = pipeline
        activeConfiguration = configuration
        updateActiveConfiguration(from: pipeline)
        self._metalPipeline.store(pipeline)
        // Seed the preview mailboxes with blank pool buffers so the natural and
        // processed lanes are non-nil on first open(), before the first frame —
        // otherwise the Flutter texture bridge registers id 0 and the natural
        // lane stays black until a close→open cycle (measurements 2026-05-20 §1, P2b).
        pipeline.seedPreviewMailboxes()
        stillCapture = StillCapture()
        self.deliveryQueue = delivery

        // Install KVO ingest so `lastSnapshot` is populated for Rule 3.
        await device.installKVOIngest()
        if fromRecovery, cameraSession !== session {
            await device.cancelKVO()
            throw EngineError.notOpen
        }

        // 7. Stage 09: watchdogs + recovery coordinator. Construct the pair +
        //    coordinator here (reconcile()/armWatchdogs reference self.watchdogs);
        //    the gate-open and watchdog *arm* are deferred to the reconcile() below
        //    — it is the sole lifecycle actuator (P1), so open() no longer eagerly
        //    actuates state the gated phases would immediately undo.
        let gpu = Watchdog(kind: .gpu, clock: clock) { [weak self] fire in
            Task { [weak self] in await self?.handleWatchdogFire(fire) }
        }
        let cap = Watchdog(kind: .capture, clock: clock) { [weak self] fire in
            Task { [weak self] in await self?.handleWatchdogFire(fire) }
        }
        let pair = WatchdogPair(gpu: gpu, capture: cap)
        self.watchdogs = pair
        delegate.watchdogs = pair
        installRecoveryCoordinator { [weak self] id in
            try await self?.performRecoveryReopen(for: id)
        }
        reopeningRecovery = nil

        startAEMonitor(device: device)
        startSnapshotForwarder(device: device)

        // 9a. Apply initialSettings (Phase-2 §2a) BEFORE startRunning so the first
        //     frame is at the requested settings — no defaults-then-snap flicker.
        //     If the caller passes initialSettings, skip the persisted-load path:
        //     caller is authoritative (Phase-3 Flutter open(cameraId, settings) maps
        //     here directly). When initialSettings is nil, fall back to the
        //     existing dev-harness persisted-settings restore.
        // A recovery reopen restores the latest settings, a white-balance lock included,
        // not the ones the host opened with.
        if fromRecovery {
            await restoreSettingsAfterRecovery(on: session)
        } else if let initial = configuration.initialSettings {
            try await self.updateSettings(initial)
        } else if let persisted = SettingsPersistence.load() {
            // Apply persisted settings if any, moved into this format's range: they can come
            // from a session in another format, and one value out of range would make
            // `updateSettings` refuse all of them. Swallow remaining failures (Rule 3).
            do {
                let limits = await SettingsLimits(activeOn: device, fps: session.lockedFps)
                try await self.updateSettings(limits.clamping(persisted))
            } catch {
                // intentional — don't block open() on a transient Rule 3
            }
        }

        // 9b. Reconcile hardware to the host's current phase, and publish the
        //     phase-appropriate `SessionState` label. This is the SOLE lifecycle
        //     actuator at open (P1): it sets the gate, starts the session, arms
        //     the watchdogs, and publishes the label from `currentPhase` alone.
        //     Opening into `.background` skips `startRunning` (F4 — no camera with
        //     no foreground UI) and publishes `.paused`; `.inactive` starts with
        //     the gate closed and publishes `.paused`; `.active` goes fully live
        //     (gate open + watchdogs armed) and publishes `.streaming`. (ADR-07:
        //     `startRunning` runs on sessionQueue inside the routine.)
        //
        //     `reconcile` owns the post-open label now (spec *OS-authoritative
        //     label*): no separate `publishState(.streaming)` follows — that would
        //     clobber the gated phases' `.paused` back to `.streaming` (the old
        //     background-launch label-vs-gate mismatch). open() reaches here at
        //     `.closed`, so the `.opening → .paused` defer rider does not bite.
        //
        //     A recovery reopen reaches here at `.recovering`, where `reconcile()`
        //     neither starts the session nor arms the watchdogs, so clear that state
        //     first, as `.otherInterruptionEnded` does. A fault raised by the new
        //     session keeps the state: its retry is already scheduled.
        if fromRecovery {
            let newFaults = await recovery?.attempt ?? 0
            // No suspension between this check and `reconcile()`, which would publish
            // `.streaming` for an engine that `close()` has already closed.
            guard cameraSession === session else { throw EngineError.notOpen }
            if newFaults == 0, stateMachine.current == .recovering {
                publishState(.streaming, kind: .event)
            }
        }
        await reconcile()

        // Apply persisted ProcessingParameters if any (07-settings.md §Persistence).
        // §5.3 — gate the restored WB chroma / white-point toggles to the effective
        // WB mode. Manual WB is NOT silently restored into a stale lock (persistence
        // strips `.manual`), so WB is auto here unless `initialSettings` set a lock;
        // a persisted `wbChromaEnabled == true` must therefore start disabled rather
        // than applying chroma on top of moving auto gains. Coefficients are kept, so
        // `enableWhiteBalance()` can bring them back once WB is locked.
        // After a fault `makePipeline` has restored the grade in force, and the store,
        // which is written asynchronously, may still hold an older one.
        if !fromRecovery, let persistedProcessing = SettingsPersistence.loadProcessing() {
            let effectiveWB = currentSettings?.wbMode ?? .auto
            await self.setProcessingParams(
                Self.gateWBNormalization(persistedProcessing, wbMode: effectiveWB))
        }

        // Mirror the resolved open-time crop (explicit rect or the on-open default)
        // into `currentCropRegion` so subsequent `publishStreamConfiguration()`
        // callers reflect it even before any `setCropRegion(_:)`. Source of truth for
        // published config is pipeline state (`Self.activeCropRect(for:)`), not this
        // mirror.
        currentCropRegion = openCrop

        // 11. Build and return SessionCapabilities.
        let supportedSizes = await device.supportedSizes
        let supportedFrameRates = await device.supportedFrameRates
        // P2a — the REAL crop rect, derived from the pipeline's outputSize +
        // cropOrigin: full-frame Rect(0,0,captureW,captureH) when uncropped.
        let activeCropRegion = Self.activeCropRect(for: pipeline)
        let isoRange = await device.isoRange
        // configurable-frame-rate: report the fps-constrained exposure ceiling
        // (min(sensorMax, 1/lockedFps)) so callers see the real max exposure up front.
        let exposureDurationRangeNs = Self.fpsConstrainedExposureRange(
            sensorRange: await device.exposureDurationRangeNs, lockedFps: session.lockedFps)
        let zoomMin = await device.minAvailableVideoZoomFactor
        let zoomMax = await device.maxAvailableVideoZoomFactor
        let evMin = await device.minExposureTargetBias
        let evMax = await device.maxExposureTargetBias
        CameraKitLog.notice(
            .engine,
            "open: pipeline ready — \(captureSize.width)×\(captureSize.height)"
        )

        // Defensive first-frame check. Only on a user-driven open in the active
        // phase: `.inactive`/`.background` deliberately deliver no frames (gate
        // closed / no startRunning), and recovery reopens are covered by the
        // watchdog + recovery budget (running the check there would fight recovery).
        // If a started session delivers no frame within the deadline, tear down and
        // throw so the caller detects a dead session at the call site rather than
        // seeing a frozen preview. Normal first-frame latency is ~100–200 ms.
        if currentPhase == .active && !fromRecovery {
            let timeoutS = firstFrameTimeoutOverride ?? Constants.firstFrameTimeoutSeconds
            let delivered = await awaitFirstFrame(timeout: .seconds(timeoutS))
            if !delivered {
                CameraKitLog.error(
                    .engine,
                    "open: no frame within \(timeoutS)s — tearing down and throwing "
                        + "sessionLifecycleTimeout")
                await close()
                throw EngineError.sessionLifecycleTimeout
            }
        }

        return SessionCapabilities(
            supportedSizes: supportedSizes,
            supportedFrameRates: supportedFrameRates,
            activeFrameRate: session.lockedFps,
            activeCaptureResolution: captureSize,
            activeCropRegion: activeCropRegion,
            // Lane-buffer format (what `currentPixelBuffer(stream:)` returns),
            // NOT camera source format. Phase-2 §2d.7; BGRA8 is unconditional.
            streamPixelFormat: Constants.streamPixelFormatString,
            isoRange: isoRange,
            exposureDurationRangeNs: exposureDurationRangeNs,
            focusRange: 0.0...1.0,
            zoomRange: zoomMin...zoomMax,
            evCompensationRange: evMin...evMax,
            trackerResolution: pipeline.resolvedTrackerSize
        )
    }

    /// Closes the camera session and releases all resources.
    ///
    /// Finishes consumer lane subscriptions cleanly (no throw). Recovery/restart
    /// uses `teardown(preserveConsumers:)` instead, which leaves them open.
    ///
    /// An active recording is finalized first and reported on
    /// `recordingStateStream()`, as `setCropRegion(_:)` describes.
    public func close() async {
        await teardown(preserveConsumers: false)
        // A user close resets the recovery escalation budgets.
        recoveryReopensWithoutFrame = 0
        fullRestartCount = 0
    }

    /// Tears down the live session and pipeline.
    ///
    /// When `preserveConsumers` is true (recovery/restart), consumer lane
    /// subscriptions and the `frameResultStream` are LEFT OPEN and no `.closed`
    /// state is published, so a subsequent reopen resumes delivery to the same
    /// subscribers — the restart is transparent to consumers (they see only a frame
    /// gap). A restart is transparent to consumers IFF it skips
    /// `ConsumerRegistry.release()` / `failAllLanes()`; lanes are terminated only by
    /// a user `close()` (clean finish) or the terminal fatal (`failAllLanes` throws).
    ///
    /// Internal (not private) so the DEBUG test-support extension can drive it.
    func teardown(preserveConsumers: Bool) async {
        sessionToken.wrappingIncrement(ordering: .sequentiallyConsistent)
        // Phase-2 §2b — abort any in-flight calibration.
        calibrationTask?.cancel()
        watchdogs?.disarmAll()
        aeMonitorTask?.cancel()
        aeMonitorTask = nil
        snapshotForwardTask?.cancel()
        snapshotForwardTask = nil
        if preserveConsumers { keepLockedWhiteBalanceGains() }
        deviceReportMailbox.store(nil)
        fpsWindowStartMs = 0
        fpsFrameCount = 0
        fpsLowStreak = 0
        // A recovery teardown runs inside the coordinator's retry task: cancelling it here
        // would cut the settle delay short, and releasing it would end the retries.
        // A full close ends the recovery before its first suspension; the retry timers are
        // cancelled last, when nothing here can touch a newer session.
        let endedRecoveries = preserveConsumers ? [] : [recovery, reopeningRecovery].compactMap(\.self)
        if preserveConsumers {
            reopeningRecovery = recovery ?? reopeningRecovery
        } else {
            recoveryID &+= 1
            reopeningRecovery = nil
        }
        watchdogs = nil
        recovery = nil
        guard isOpen else { return }
        CameraKitLog.notice(
            .engine, "teardown: tearing down pipeline (preserveConsumers=\(preserveConsumers))")
        // Disarm watchdogs (placeholder; real watchdog disarm arrives Stage 09).
        submissionGate.store(false, ordering: .sequentiallyConsistent)
        let session = cameraSession
        // Close the MP4 while its pipeline still exists.
        await endRecording(before: "teardown")
        // Finalizing can suspend for seconds, long enough for another close to finish
        // and for the host to open a new session, which is not this call's to end. A nil
        // session is one a recovery teardown removed; a close must still complete then.
        guard isOpen, cameraSession === session || cameraSession == nil else { return }
        if preserveConsumers { saveNextFrameNumber() }
        // All of this session's state is cleared before the awaits below. An overlapping
        // close can finish during them, and the state then belongs to a newer session.
        cameraSession = nil
        metalPipeline = nil
        // The end of an interruption that began while the recording was finalized would be
        // reported for the removed session, so recovery owns the state from here. `.error`
        // stays: another app has the camera, and `reopenForRecovery` closes the engine.
        if preserveConsumers, stateMachine.current != .recovering, stateMachine.current != .error {
            publishState(.recovering, kind: .event)
        }
        // Reset the reconcile decision so a later open() re-issues startRunning.
        // Without this, `startSessionIfNeeded` sees `reconciledSessionRunning == true`
        // (set on the first open, never cleared by close) and SKIPS startRunning on
        // reopen — the new AVCaptureSession is configured but never started, so it
        // delivers no frames. This is the structural close→reopen stall that broke
        // every engine reuse (setTargetFps, setResolution-via-reopen) at all
        // resolutions, independent of timing (a settle gap did not help).
        reconciledSessionRunning = false
        if let session {
            session.sessionQueue.sync { session.stopRunning() }
        }
        captureDelegate = nil
        stillCapture = nil
        _metalPipeline.store(nil)
        deliveryQueue = nil
        // Diagnostics stream: finished only on a full close; a restart preserves it
        // so a subscribed consumer keeps receiving after the reopen.
        if !preserveConsumers {
            frameResultContinuationBox.withLock {
                $0?.finish()
                $0 = nil
            }
            cachedFrameResultStream.store(nil)
        }
        frameCounter = 0
        // Reset the first-frame gate and release any waiter (e.g. a concurrent
        // open() blocked in awaitFirstFrame) so teardown can't leave it hung.
        firstFrameArrived = false
        if let cont = firstFrameContinuation {
            firstFrameContinuation = nil
            cont.resume(returning: false)
        }
        // Consumer lanes: released (clean finish) only on a full close; a restart
        // PRESERVES them so surviving subscribers resume from the rebuilt pipeline —
        // a transparent restart (skips release()/failAllLanes()).
        if !preserveConsumers {
            await consumers.release()
        }
        await session?.device?.cancelKVO()
        for ended in endedRecoveries { await ended.cancelPendingRetry() }
        // The reopen restores the remembered settings, so a cancelled calibration must
        // have put the previous white balance back into them first.
        if preserveConsumers { _ = await calibrationTask?.result }
        // A restart does not publish `.closed` (recovery publishes `.recovering`,
        // the reopen publishes `.streaming`); only a full close publishes `.closed`,
        // unless an overlapping close already has.
        if !preserveConsumers, isOpen, cameraSession == nil {
            publishState(.closed, kind: .command)
        }
    }

    /// Returns an AsyncStream of SessionState events.
    ///
    /// ADR-22: buffered with .bufferingOldest(Constants.stateStreamBufferSize).
    /// The stream is cached — multiple callers receive the same stream instance.
    public func stateStream() -> AsyncStream<SessionState> {
        if let existing = cachedStateStream.latest { return existing }
        let stream = AsyncStream<SessionState>(
            SessionState.self,
            bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
        ) { [weak self] continuation in
            // Synchronous install via nonisolated box — see Bug 3.
            self?.stateContinuationBox.withLock { $0 = continuation }
        }
        cachedStateStream.store(stream)
        return stream
    }

    /// Sensor-metadata heartbeat at `frameRateTargetFPS / frameResultHeartbeatIntervalFrames` Hz.
    /// `.bufferingNewest(1)` per ADR-22 (frame-rate stream).
    public func frameResultStream() -> AsyncStream<FrameResult> {
        if let existing = cachedFrameResultStream.latest { return existing }
        let stream = AsyncStream<FrameResult>(
            FrameResult.self,
            bufferingPolicy: .bufferingNewest(1)
        ) { [weak self] continuation in
            self?.frameResultContinuationBox.withLock { $0 = continuation }
        }
        cachedFrameResultStream.store(stream)
        return stream
    }

    /// Active stream configuration changes — fires when `setResolution(...)` resolves
    /// to a new size or `setCropRegion(...)` mutates the active crop.
    ///
    /// Phase-2 design §2c. Cached stream — multiple callers receive the same instance.
    /// `.bufferingOldest` so every config change is delivered.
    public func streamConfigurationStream() -> AsyncStream<StreamConfiguration> {
        if let s = cachedStreamConfigStream.latest { return s }
        let stream = AsyncStream<StreamConfiguration>(
            StreamConfiguration.self,
            bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
        ) { [weak self] continuation in
            self?.streamConfigContinuationBox.withLock { $0 = continuation }
        }
        cachedStreamConfigStream.store(stream)
        return stream
    }

    /// P2a — the REAL active crop rect for a pipeline: the sub-region the output
    /// textures cover.
    ///
    /// `Rect(cropOrigin.x, cropOrigin.y, outputSize.width, outputSize.height)`,
    /// which collapses to full-frame `Rect(0, 0, captureW, captureH)` when
    /// uncropped. Single source of truth for `activeCropRegion` in both
    /// `open()`'s `SessionCapabilities` and `publishStreamConfiguration()` —
    /// derived from pipeline state, not the `currentCropRegion` mirror.
    private static func activeCropRect(for pipeline: MetalPipeline) -> Rect {
        Rect(
            x: pipeline.cropOrigin.x,
            y: pipeline.cropOrigin.y,
            width: pipeline.outputSize.width,
            height: pipeline.outputSize.height)
    }

    private func publishStreamConfiguration() {
        guard let pipeline = metalPipeline else { return }
        updateActiveConfiguration(from: pipeline)
        let cfg = StreamConfiguration(
            activeCaptureResolution: pipeline.captureSize,
            activeCropRegion: Self.activeCropRect(for: pipeline))
        streamConfigContinuationBox.withLock { $0?.yield(cfg) }
    }

    /// Records the resolution and crop that `pipeline` runs at, for a recovery reopen.
    private func updateActiveConfiguration(from pipeline: MetalPipeline) {
        let crop = Self.activeCropRect(for: pipeline)
        let isFullFrame = Size(width: crop.width, height: crop.height) == pipeline.captureSize
        activeConfiguration?.captureResolution = pipeline.captureSize
        activeConfiguration?.cropRegion = isFullFrame ? nil : crop
        activeConfiguration?.cropEnabled = false  // would select the default crop
    }

    /// Stream of error notifications (non-fatal + fatal).
    ///
    /// ADR-22: .bufferingOldest so every error is delivered. Subscribe once per consumer
    /// lifetime; same instance returned thereafter.
    public func errorStream() -> AsyncStream<CameraError> {
        if let cached = cachedErrorStream.latest { return cached }
        let stream = AsyncStream<CameraError>(
            CameraError.self,
            bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
        ) { [weak self] continuation in
            self?.errorContinuationBox.withLock { $0 = continuation }
        }
        cachedErrorStream.store(stream)
        return stream
    }

    // Internal (not private) so the reconciliation extension can surface a
    // `.permissionDenied` on mid-session revocation — mirrors `publishState`.
    func publishError(_ err: CameraError) {
        errorContinuationBox.withLock { $0?.yield(err) }
        // Terminal-vs-transient (frame-delivery-rework): CameraKit owns the
        // judgement. Only a fatal error finishes the per-lane streams by
        // throwing; transient faults leave them open (delivery resumes after
        // recovery). `errorStream()` above carries both for observability.
        if err.isFatal {
            consumers.failAllLanes(err)
        }
    }

    /// Called from `CaptureDelegate` on every sample buffer (nonisolated — delivery queue).
    nonisolated func tickFrame() {
        Task { await self.onFrameTick() }
    }

    private func onFrameTick() async {
        // Test-only: simulate a persistent no-frame fault (drop before any signal).
        if suppressFrameDeliveryForTest { return }
        frameCounter &+= 1
        // Signal the first delivered frame to a waiting open() (defensive gate).
        if !firstFrameArrived {
            firstFrameArrived = true
            firstFrameContinuation?.resume(returning: true)
            firstFrameContinuation = nil
            // recovery-restart-budget: a delivered frame proves recovery succeeded —
            // reset the escalation budgets.
            recoveryReopensWithoutFrame = 0
            fullRestartCount = 0
        }
        guard frameCounter % UInt64(Constants.frameResultHeartbeatIntervalFrames) == 0,
            let session = cameraSession, let device = session.device,
            let snap = await device.readSnapshot(),
            // The camera can close, or reopen, during the read.
            cameraSession === session
        else { return }
        // Confirms the per-frame device values even if KVO has gone quiet: without this, a
        // stalled observer would look the same as a locked camera. A newer KVO snapshot wins,
        // and once `teardown` has ended the forwarding the mailbox stays empty.
        if snapshotForwardTask != nil, snap.readNs >= deviceReportMailbox.latest?.reading.reportedNs ?? 0 {
            deviceReportMailbox.store(DeviceReport(snap))
        }
        // frame-metadata-signals: heavyweight debug detail rides the JSON payload —
        // AF/WB/AE convergence state plus the grade params (formerly delivered as
        // per-frame ProcessingMetadata). Nothing branches on these; decision data
        // is the typed CameraFrameMetadata on each Frame.
        let diagnostics = FrameDiagnostics.json(
            snapshot: snap,
            processing: currentProcessing,
            crop: currentCropRegion)
        let r = FrameResult(
            iso: Int(snap.iso),
            exposureTimeNs: snap.exposureDurationNs,
            focusDistance: Double(snap.lensPosition),
            wbGainR: Double(snap.whiteBalanceGains.red),
            wbGainG: Double(snap.whiteBalanceGains.green),
            wbGainB: Double(snap.whiteBalanceGains.blue),
            diagnosticsJSON: diagnostics)
        frameResultContinuationBox.withLock { $0?.yield(r) }
    }

    /// Wait up to `timeout` for the first delivered frame after the session starts.
    ///
    /// Returns true if a frame arrived, false on timeout. Resolved exactly once —
    /// by `onFrameTick` (frame), the deadline task (timeout), or `close()` — each
    /// guarded by the actor and the `firstFrameContinuation` nil-check.
    private func awaitFirstFrame(timeout: Duration) async -> Bool {
        if firstFrameArrived { return true }
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            firstFrameContinuation = cont
            Task { [weak self] in
                try? await Task.sleep(for: timeout)
                await self?.firstFrameTimedOut()
            }
        }
    }

    /// Deadline branch for `awaitFirstFrame`: resumes `false` if still pending.
    private func firstFrameTimedOut() {
        if let cont = firstFrameContinuation {
            firstFrameContinuation = nil
            cont.resume(returning: false)
        }
    }

    // recovery-restart-budget: one recovery reopen attempt, with two-tier escalation
    // driven by the engine-level budgets (which persist across the coordinator's
    // per-open recreation). Called from the RecoveryCoordinator's backoff each cycle:
    //   • quick reopen while within recoveryMaxRetries — preserve consumers, reopen;
    //   • else a full restart (heavier: settle delay) while within maxFullRestarts,
    //     resetting the quick budget and emitting a NON-fatal signal;
    //   • else the terminal permanent fatal — failAllLanes via publishError(isFatal),
    //     then a full close(); no further reopen.
    // Every teardown here preserves consumers so a restart is transparent to them;
    // lanes terminate only at the terminal fatal. A reopen that throws is rethrown so
    // the coordinator reschedules the next cycle (which re-enters here and escalates).
    // Internal (not private) so the DEBUG test-support extension can drive it.
    func performRecoveryReopen(for id: UInt64) async throws {
        guard id == recoveryID else { return }
        let maxQuick = recoveryMaxRetriesOverride ?? Constants.recoveryQuickReopens
        let maxRestarts = maxFullRestartsOverride ?? Constants.maxFullRestarts
        recoveryReopensWithoutFrame += 1
        if recoveryReopensWithoutFrame <= maxQuick {
            CameraKitLog.warning(
                .engine, "[recovery] quick reopen \(recoveryReopensWithoutFrame)/\(maxQuick)")
            await teardown(preserveConsumers: true)
            try await reopenForRecovery(for: id)
            return
        }
        if fullRestartCount < maxRestarts {
            fullRestartCount += 1
            // Linear escalation: the quick counter is NOT reset, so once quick
            // reopens are exhausted we go straight through the full restarts to the
            // terminal fatal (quick×maxQuick → full×maxRestarts → fatal). We do not
            // grant a fresh quick round after each full restart — a quick reopen
            // already fully restarts the session, so extra rounds only delay the
            // clean fatal (~7s/cycle, watchdog-dominated) without added recovery power.
            CameraKitLog.warning(
                .engine, "[recovery] full restart \(fullRestartCount)/\(maxRestarts)")
            publishError(
                CameraError(
                    code: .captureFailure,
                    message: "camera full restart \(fullRestartCount)/\(maxRestarts)",
                    isFatal: false))
            await teardown(preserveConsumers: true)
            try? await clock.sleep(
                milliseconds: Int(Constants.fullRestartSettleSeconds * 1000))
            try await reopenForRecovery(for: id)
            return
        }
        CameraKitLog.error(
            .engine, "[recovery] escalation exhausted — permanent fatal, terminating lanes")
        publishError(
            CameraError(
                code: .maxRetriesExceeded,
                message:
                    "camera could not recover after \(maxQuick) reopens × \(maxRestarts) restarts",
                isFatal: true))
        // Full close: failAllLanes already fired via publishError(isFatal); release
        // the rest. No reopen — the loop stops here.
        await close()
    }

    /// The open half of a recovery reopen.
    ///
    /// Does nothing, and swallows a failed open, once the host has closed the engine or a
    /// newer recovery is in charge.
    private func reopenForRecovery(for id: UInt64) async throws {
        if isAwaitingRecoveryReopen, stateMachine.current == .error {
            // Another app took the camera while recovery removed the session. Its return
            // is reported to that session only, so nothing else would end `.error`.
            await close()
            return
        }
        guard id == recoveryID, isAwaitingRecoveryReopen else { return }
        pendingRecoveryReopen = true
        do {
            _ = try await open(configuration: activeConfiguration ?? OpenConfiguration())
        } catch {
            guard id == recoveryID, isAwaitingRecoveryReopen else { return }
            throw error
        }
    }

    /// Builds the coordinator of a new session and puts it in charge of recovery.
    ///
    /// Its steps act only while it is in charge; see `recoveryID`. `reopen` receives the
    /// coordinator's number and checks it itself.
    ///
    /// Internal (not private) so `CameraEngine+TestSupport.swift` can reach it.
    func installRecoveryCoordinator(reopen: @escaping @Sendable (UInt64) async throws -> Void) {
        recoveryID &+= 1
        let id = recoveryID
        recovery = RecoveryCoordinator(
            clock: clock,
            hooks: RecoveryCoordinator.Hooks(
                performTeardownAndReopen: { try await reopen(id) },
                emitStateRecovering: { [weak self] in
                    await self?.ifInCharge(id) { $0.publishState(.recovering, kind: .event) }
                },
                emitError: { [weak self] err in await self?.publishRecoveryError(err, for: id) },
                disarmWatchdogs: { [weak self] in
                    await self?.ifInCharge(id) { $0.watchdogs?.disarmAll() }
                },
                incrementSessionToken: { [weak self] in
                    await self?.ifInCharge(id) {
                        $0.sessionToken.wrappingIncrement(ordering: .sequentiallyConsistent)
                    }
                }
            ))
    }

    /// Runs one step of the recovery `id`, unless it is no longer in charge.
    private func ifInCharge(_ id: UInt64, _ step: @Sendable (isolated CameraEngine) -> Void) {
        guard id == recoveryID else { return }
        step(self)
    }

    /// Publishes an error of the recovery `id`; a fatal one means it gave up.
    ///
    /// Nobody retries after that, so the engine closes, as it does when
    /// `performRecoveryReopen(for:)` gives up, and the host can open it again.
    private func publishRecoveryError(_ error: CameraError, for id: UInt64) async {
        guard id == recoveryID else { return }
        publishError(error)
        if error.isFatal { await close() }
    }

    /// Whether recovery's teardown still stands, so its reopen may go ahead.
    ///
    /// False once the user has closed the engine, or closed and opened it again, while
    /// recovery was suspended. A recovery teardown leaves the engine open with no session.
    private var isAwaitingRecoveryReopen: Bool { isOpen && cameraSession == nil }

    /// Full settings merge→couple→validate→commit→persist pipeline (Stage 03).
    ///
    /// - Merges onto prior state
    /// - Applies coupling rules (Rules 1/2/3 from 07-settings.md)
    /// - Validates ranges against device capabilities
    /// - Commits to device via sessionQueue (ADR-07)
    /// - Persists asynchronously (detached Task)
    ///
    /// - Throws: `EngineError.notOpen` if engine not open
    /// - Throws: `EngineError.settingsConflict` if range validation fails or Rule 3 pre-readback
    /// - Throws: `EngineError.calibrationInProgress` if a `calibrate*()` or a
    ///   `restoreWhiteBalance(_:)` is in flight and `settings` touches white balance
    ///   (Phase-2 §2b).
    ///
    /// Exposure duration range bounded by the locked frame rate.
    ///
    /// A frame's exposure can't exceed its frame duration, so at a locked `fps` the max
    /// usable exposure is `min(sensorMax, 1/fps)` (configurable-frame-rate). Keeps the
    /// sensor lower bound; never inverts (clamps the upper to at least the lower).
    static func fpsConstrainedExposureRange(
        sensorRange: ClosedRange<Int64>, lockedFps: Int
    ) -> ClosedRange<Int64> {
        let ceilingNs = Int64(1_000_000_000 / max(1, lockedFps))
        let upper = min(sensorRange.upperBound, ceilingNs)
        return sensorRange.lowerBound...max(sensorRange.lowerBound, upper)
    }

    public func updateSettings(_ settings: CameraSettings) async throws {
        // Phase-2 §2b — block conflicting WB writes during a calibration or a restore.
        if isWhiteBalanceBusy && settingsTouchesWhiteBalance(settings) {
            throw EngineError.calibrationInProgress
        }
        try await _updateSettingsBypassingCalibrationGuard(settings)
    }

    /// Same body as `updateSettings(_:)` but skips the calibration-guard.
    ///
    /// Used by `calibrateWhite()` so the in-flight calibration can
    /// commit its own `.manual` lock without tripping its own guard.
    private func _updateSettingsBypassingCalibrationGuard(_ settings: CameraSettings) async throws {
        guard let session = cameraSession, let device = session.device else {
            throw EngineError.notOpen
        }

        // 1. Merge onto prior state, then promote a single-field manual request
        //    so it pins both ISO and exposure (iOS couples them in one
        //    setIsoExposureManual call — measurements 2026-05-20 §1, case #4).
        let merged = mergedOntoCurrentSettings(settings)

        // 2. Couple (Rules 1/2/3). Reads the last KVO snapshot for Rule 3.
        let latched = await device.lastSnapshot
        let resolved = try SettingsCoupling.apply(rules: merged, latched: latched)

        // 3. Range-validate against the device's supported ranges (brief §7), with no silent
        // clamp. The locked frame rate caps the exposure at 1/targetFps
        // (configurable-frame-rate); a longer one needs a lower targetFps at `open`.
        try await SettingsLimits(activeOn: device, fps: session.lockedFps).check(resolved)

        // 4. Commit through session (ADR-07).
        try await session.applySettings(resolved, on: device)
        currentSettings = resolved

        // 4b. §5.3 — keep the WB chroma / white-point normalization gated to a
        //     locked white balance. Whenever WB is (or returns to) auto, disable
        //     those toggles so a software residual never chases moving hardware
        //     gains. Idempotent and coefficient-preserving; only re-pushes the
        //     uniforms when a toggle actually flips (so a non-WB settings change in
        //     auto is a no-op here).
        let effectiveWB = resolved.wbMode ?? .auto
        if let cur = currentProcessing {
            let gated = Self.gateWBNormalization(cur, wbMode: effectiveWB)
            if gated != cur { await setProcessingParams(gated) }
        }

        // 5. Persist. Detached so the actor doesn't block on I/O.
        let toSave = resolved
        Task.detached { SettingsPersistence.save(toSave) }
    }

    /// What `request` makes of the settings in force, before the ISO-exposure coupling.
    private func mergedOntoCurrentSettings(_ request: CameraSettings) -> CameraSettings {
        SettingsCoupling.promoteSingleFieldManual(
            request: request, merged: request.merging(onto: currentSettings ?? CameraSettings()))
    }

    /// Applies the settings in force before a fault to the session that replaces it.
    ///
    /// Values that the camera does not take are moved to its nearest limit. The reopen goes
    /// ahead without the settings if the camera refuses them all the same; the engine then no
    /// longer claims them. In both cases a non-fatal `.settingsConflict` tells the host.
    ///
    /// Internal (not private) so tests can run it on a stand-in camera.
    func restoreSettingsAfterRecovery(on session: CameraSession) async {
        guard let device = session.device else { return }
        let limits = await SettingsLimits(activeOn: device, fps: session.lockedFps)
        // Read after the wait, during which the host may have changed the settings.
        guard let settings = currentSettings else { return }
        do {
            try await _updateSettingsBypassingCalibrationGuard(limits.clamping(settings))
            guard cameraSession === session else { return }
            do { try limits.check(settings) } catch {
                CameraKitLog.notice(.engine, "[recovery] settings moved into range: \(error)")
                publishError(
                    CameraError(
                        code: .settingsConflict,
                        message: "Camera settings changed to the nearest limit after recovery. "
                            + error.localizedDescription,
                        isFatal: false))
            }
        } catch {
            // A session that is already gone did not refuse them; its successor gets them.
            guard cameraSession === session else { return }
            currentSettings = nil
            if let grade = currentProcessing {
                await setProcessingParams(Self.gateWBNormalization(grade, wbMode: .auto))
            }
            CameraKitLog.error(.engine, "[recovery] settings not restored: \(error)")
            publishError(
                CameraError(
                    code: .settingsConflict,
                    message: "camera settings were not restored after recovery: \(error)",
                    isFatal: false))
        }
    }

    /// Turns a `.locked` white balance into the gains it holds, for the next session.
    ///
    /// `.locked` freezes whatever the camera has at that moment, and a reopened camera
    /// need not have the same gains.
    private func keepLockedWhiteBalanceGains() {
        guard currentSettings?.wbMode == .locked, let gains = deviceReportMailbox.latest?.reading.whiteBalanceGains
        else { return }
        currentSettings?.setWhiteBalance(gains)
    }

    /// True when `settings` would mutate white-balance fields.
    ///
    /// Used by the calibration-guard in `updateSettings`. Phase-2 §2b.
    private func settingsTouchesWhiteBalance(_ settings: CameraSettings) -> Bool {
        settings.wbMode != nil
            || settings.wbGainR != nil
            || settings.wbGainG != nil
            || settings.wbGainB != nil
    }

    /// Gates the WB-derived normalization toggles (chroma residual + white point)
    /// to a locked white balance (linear-normalization-stage §5.3, design D5).
    ///
    /// In **auto** WB the hardware gains move continuously, so a software chroma
    /// residual layered on top would chase them; the residual is only meaningful
    /// once gains are locked (`.manual` / `.locked`). This returns `p` unchanged
    /// when WB is locked, and with `wbChromaEnabled`/`whitePointEnabled` forced off
    /// otherwise. It does **not** touch the stored coefficients — only the toggles.
    /// It never switches a toggle on: after re-locking, a caller brings the last
    /// calibration back with `enableWhiteBalance()` and then `enableWhitePoint()`.
    ///
    /// Applied at the two points WB mode is established: the `updateSettings`
    /// chokepoint (explicit transitions, incl. calibrate's cancel→auto path) and
    /// the persisted-parameter restore in `open()` (where WB defaults to auto and a
    /// stale `wbChromaEnabled == true` would otherwise apply chroma in auto).
    // Internal (not private) so gating unit tests can call it directly via
    // `@testable import` (linear-normalization-stage §9.1).
    static func gateWBNormalization(
        _ p: ProcessingParameters, wbMode: WhiteBalanceMode?
    ) -> ProcessingParameters {
        let locked = (wbMode == .manual || wbMode == .locked)
        guard !locked else { return p }
        var g = p
        g.wbChromaEnabled = false
        g.whitePointEnabled = false
        return g
    }

    /// Session-only teardown + re-select format + restart for new resolution.
    ///
    /// Pool-resize is a placeholder until Stage 06 introduces the trio (brief §4).
    /// The requested `size` is validated against the device's supported formats
    /// (camera-crop-config D1) before the reconfigure; the rebuilt pipeline is
    /// full-frame, so any active crop is dropped (re-apply via `setCropEnabled`/
    /// `setCropRegion`).
    ///
    /// An active recording is finalized first and reported on
    /// `recordingStateStream()`, as `setCropRegion(_:)` describes. A `size` the device
    /// does not offer, cannot run at the locked frame rate, or cannot run with the
    /// settings in force (see `updateSettings(_:)`) throws and changes nothing. A manual
    /// exposure and the zoom stay in force across the change. If the device then refuses
    /// the change itself, the engine goes back to the previous resolution and crop and
    /// throws, but the recording has ended.
    ///
    /// - Throws: `EngineError.notOpen` if not yet open;
    ///   `EngineError.settingsConflict` if `size` is not a supported format, or cannot
    ///   run at the locked frame rate or with the settings in force;
    ///   `EngineError.calibrationInProgress` during calibration.
    public func setResolution(size: Size) async throws {
        guard let session = cameraSession else { throw EngineError.notOpen }
        // Phase-2 §2b: setResolution restarts the session, which would invalidate
        // an in-flight calibration's pipeline reference.
        if calibrationTask != nil { throw EngineError.calibrationInProgress }

        // Reject an unsupported resolution up front with a clear error naming the
        // supported set (camera-crop-config D1). `reconfigureSize` would otherwise
        // throw a thinner `noSupportedFormat`; this richer check wins first.
        if let device = session.device {
            try Self.validateRequestedResolution(size, supportedSizes: await device.supportedSizes)
            try await session.validateReconfigure(to: size, keeping: currentSettings ?? CameraSettings())
        }

        await endRecording(before: "resolution change")
        // Finalizing can suspend for seconds and the actor is reentrant, so a close, a
        // calibration or a settings change may have run meanwhile.
        if cameraSession === session, session.device != nil {
            try await session.validateReconfigure(to: size, keeping: currentSettings ?? CameraSettings())
        }
        guard cameraSession === session else { throw EngineError.notOpen }
        if calibrationTask != nil { throw EngineError.calibrationInProgress }

        submissionGate.store(false, ordering: .sequentiallyConsistent)
        drainSubmittedFrame()

        // Cleared before the awaits below so that a `startRecording` arriving during
        // them throws `.notOpen` instead of attaching to the outgoing pipeline, which
        // stays in the mailbox until its replacement exists.
        metalPipeline = nil
        await session.stopRunningAsync()
        do {
            try await session.reconfigureSize(size, keeping: currentSettings ?? CameraSettings())
            guard cameraSession === session else { throw EngineError.notOpen }
            saveNextFrameNumber()
            let pipeline = try makePipeline(captureSize: size)
            metalPipeline = pipeline
            _metalPipeline.store(pipeline)
            // Seed preview mailboxes for the new pipeline so the lanes don't blank
            // during a resolution change (measurements 2026-05-20 §1, P2b).
            pipeline.seedPreviewMailboxes()
        } catch {
            CameraKitLog.error(.engine, "[resolution] change failed, going back: \(error)")
            await restorePipelineAfterFailedChange(on: session)
            throw error
        }
        await resumeDelivery(on: session)
        CameraKitLog.notice(
            .engine,
            "[resolution] startRunning returned sessionRunning=\(session.avSession.isRunning)")
        guard cameraSession === session else { throw EngineError.notOpen }
        // The rebuilt pipeline is full-frame — keep crop policy honest. The
        // remembered geometry (`configuredCrop`) may no longer fit the new
        // resolution, so it is cleared; a later enable uses the default
        // (camera-crop-config D3).
        currentCropRegion = nil
        cropEnabled = false
        configuredCrop = nil
        // Phase-2 §2c: emit active-config-changed.
        publishStreamConfiguration()
    }

    /// Puts the last working pipeline back in service after a failed `setResolution`.
    private func restorePipelineAfterFailedChange(on session: CameraSession) async {
        guard cameraSession === session, let previous = _metalPipeline.latest else { return }
        // Undoes the device change when it was the new pipeline that failed. If the
        // device refused the change, it is still at this size.
        try? await session.reconfigureSize(
            previous.captureSize, keeping: currentSettings ?? CameraSettings())
        guard cameraSession === session else { return }
        metalPipeline = previous
        await resumeDelivery(on: session)
    }

    /// Reopens the GPU gate and restarts a stopped session, as far as the phase allows.
    ///
    /// The host may have left the foreground while the session was stopped;
    /// `reconcile()` does the rest when it returns.
    private func resumeDelivery(on session: CameraSession) async {
        captureDelegate?.framesToLog = 1
        setGate(currentPhase == .active)
        if currentPhase != .background {
            await session.startRunningAsync()
        }
    }

    // MARK: - App lifecycle (reconciliation)
    //
    // The host-intent reconciliation cluster — `setLifecyclePhase` / `reconcile` /
    // `startSessionIfNeeded` / the OS-owned guard / command-label publish — lives
    // in CameraEngine+Lifecycle.swift.

    /// Debug: dump every `AVCaptureDevice.Format` the active device exposes.
    ///
    /// Includes FourCC + dimensions + FPS ranges + bit-depth/range tag.
    /// Returns `[]` when no live device is bound (e.g., closed engine or
    /// fake provider in tests). Used by `ViewModel.dumpCapabilities` to
    /// snapshot the format table to `Documents/capabilities.txt`.
    public func dumpDeviceFormats() async -> [String] {
        guard let device = cameraSession?.device else { return [] }
        return await device.dumpAllFormats()
    }

    /// Exposes the live processed-lane texture for the right-half MTKView draw.
    ///
    /// `.bgra8Unorm` — see `currentTexture()`. Same live-mailbox contract;
    /// re-evaluate per draw.
    public nonisolated func currentProcessedTexture() -> (any MTLTexture)? {
        _metalPipeline.latest?.latestProcessedBgra8Tex
    }

    /// Stage 06: returns the latest tracker texture for external consumers.
    ///
    /// Returns `.bgra8Unorm`. Pass-4's tracker downsample kernel writes `float4` via
    /// `texture2d<float, access::write>` into a BGRA8 pool texture — the hardware
    /// clamps [0,1] and stores 8-bit BGRA with no shader change. `nonisolated` so
    /// callers can access synchronously without an actor hop. Reads `latestTrackerTex`
    /// from the pipeline's `Mailbox<T>` (G-13). Returns nil if no frame has been
    /// encoded yet or the engine is closed.
    public nonisolated func currentTrackerTexture() -> (any MTLTexture)? {
        _metalPipeline.latest?.latestTrackerTex
    }

    /// Returns the latest IOSurface-backed `CVPixelBuffer` for the requested
    /// lane, or `nil` if no frame has been delivered yet (or post-pause/close).
    ///
    /// `nonisolated` + synchronous — Phase-3's `FlutterTexture.copyPixelBuffer()`
    /// is called on the GPU thread and must not suspend.
    ///
    /// **Format:** All three lanes return `kCVPixelFormatType_32BGRA` (BGRA8).
    ///
    /// - `.primary`: Pass-7 RGBA16F→BGRA8 conversion.
    /// - `.tracker`: fused — `trackerPool` is BGRA8; Pass-4 writes BGRA8 directly.
    public nonisolated func currentPixelBuffer(stream: StreamId) -> CVPixelBuffer? {
        switch stream {
        case .primary: return _metalPipeline.latest?.latestProcessedBuffer
        case .tracker: return _metalPipeline.latest?.latestTrackerBuffer
        }
    }

    /// Returns a lease-holding ``FrameTransport/PixelHandle`` for the lane's
    /// latest buffer (frame-delivery-rework §4.1).
    ///
    /// The handle keeps the IOSurface read lock held for its lifetime, so a
    /// consumer may retain the pixels across a bounded pipeline hold. Returns
    /// nil when no buffer is available or the lock cannot be taken.
    public nonisolated func lockedPixels(stream: StreamId) -> PixelHandle? {
        guard let buffer = currentPixelBuffer(stream: stream) else { return nil }
        return PixelHandle(pixelBuffer: buffer, format: .bgra8)
    }

    /// Stage 05: writes color-transform uniforms through `Mutex<UniformStorage>` (ADR-34, D-17, Inv 6).
    ///
    /// Wholesale replacement (no merge — `ProcessingParameters` is non-nullable per
    /// architecture/07-settings.md §ProcessingParameters).
    ///
    /// **Pipeline order (`Shaders/ColorShaders.metal`):**
    ///   0. Normalization (linear light, pre-grade: black point / WB chroma /
    ///      white point, fused affine) → 1. Brightness → 2. Contrast →
    ///      3. Saturation → 4. Gamma.
    ///
    /// The black point is part of the pre-grade normalization (linear light),
    /// derived statistically by `calibrateBlack()` from the raw natural lane.
    ///
    /// The parameters stay in effect across `setCropRegion`, `setCropEnabled` and
    /// `setResolution`.
    public func setProcessingParams(_ params: ProcessingParameters) async {
        // Route through the mutex so the delivery-queue snapshot in encode() is always coherent.
        metalPipeline?.uniforms.withLock { storage in
            storage.color = ColorUniform(params)
        }
        // An app may pass back what a calibration stored, whole or with another field
        // changed, or factors that it kept from an earlier session.
        let previous = currentProcessing ?? .identity
        isWhiteBalanceCalibrated =
            params.hasWhiteBalanceFactors
            || (isWhiteBalanceCalibrated && !previous.hasWhiteBalanceFactors)
        // Mirror for `currentProcessingParametersSnapshot()` (Phase-2 §2b).
        currentProcessing = params
        // Persist on every successful update (07-settings.md §Write path).
        let toSave = params
        Task.detached { SettingsPersistence.saveProcessing(toSave) }
    }

    /// Validates a P2a true-crop rect against the active capture-resolution
    /// bounds and the 4:2:0 chroma-alignment constraint.
    ///
    /// The crop is expressed in the pixel space of the active capture
    /// resolution (`activeCaptureResolution`), not the physical sensor; that
    /// bound moves whenever `setResolution(size:)` selects a different format.
    ///
    /// - Throws: `EngineError.settingsConflict` if the rect is degenerate (zero
    ///   width/height), extends past the capture-resolution bounds, or has any
    ///   odd coordinate. Odd luma offsets/extents skew the half-resolution
    ///   chroma plane sampling and cause color fringing, so all four fields must
    ///   be even (4:2:0). Shared by `open()` and `setCropRegion(_:)`.
    private func validateCropRegion(_ rect: Rect, captureSize: Size) throws {
        guard rect.width > 0, rect.height > 0,
            rect.x >= 0, rect.y >= 0,
            rect.x + rect.width <= captureSize.width,
            rect.y + rect.height <= captureSize.height
        else {
            throw EngineError.settingsConflict(
                reason:
                    "crop rect \(rect) outside capture-resolution bounds \(captureSize.width)x\(captureSize.height)"
            )
        }
        guard rect.x % 2 == 0, rect.y % 2 == 0,
            rect.width % 2 == 0, rect.height % 2 == 0
        else {
            throw EngineError.settingsConflict(
                reason: "crop rect \(rect) has odd coordinate(s); 4:2:0 chroma requires even x/y/width/height")
        }
    }

    /// P2a: applies a TRUE crop — the natural/processed output resolution becomes
    /// the crop-region size.
    ///
    /// The AVCaptureSession keeps producing full capture-resolution buffers;
    /// Pass-1 reads the `rect`-offset sub-region at 1:1 into `rect.width ×
    /// rect.height` output textures (no zoom, no masking). Implemented by
    /// recreating the `MetalPipeline` with the new `outputSize`/`cropOrigin` —
    /// the capture resolution is unchanged, so (unlike `setResolution`) the AVF
    /// session is NOT reconfigured. Overrides state.md #67 (which recommended
    /// dropping this API); see DECISIONS.md.
    ///
    /// The change replaces the pipeline that feeds a recording, so an active recording
    /// ends first. The engine finalizes the file, publishes `.finalizing` then
    /// `.idle(lastUri:)` on `recordingStateStream()`, and only then applies the crop.
    /// `lastUri` is the finished file, or `nil` if no frame had been recorded. A later
    /// `stopRecording()` throws `EngineError.recording(.cancelledByReconfiguration)`.
    /// A rejected `rect` throws without ending the recording.
    ///
    /// With `RecordingOptions.photosDestination` `.copy` or `.move`, this call also
    /// waits for the Photos publish, and after a successful `.move` the file at
    /// `lastUri` is gone.
    ///
    /// - Throws: `EngineError.notOpen` if the session is not open.
    /// - Throws: `EngineError.calibrationInProgress` if a calibration is in
    ///   flight (the rebuild would invalidate its pipeline reference).
    /// - Throws: `EngineError.settingsConflict` if the rect is degenerate,
    ///   out of capture-resolution bounds, or has odd coordinates (4:2:0 chroma).
    public func setCropRegion(_ rect: Rect) async throws {
        guard let pipeline = metalPipeline else { throw EngineError.notOpen }
        // A pipeline rebuild would strand an in-flight calibration's reference.
        if calibrationTask != nil { throw EngineError.calibrationInProgress }

        try validateCropRegion(rect, captureSize: pipeline.captureSize)
        try await rebuildPipelineForCrop(rect)

        // Setting a crop region implies crop is enabled; remember the geometry so a
        // later disable→re-enable restores it (camera-crop-config D3).
        currentCropRegion = rect
        configuredCrop = rect
        cropEnabled = true
        // Phase-2 §2c: emit active-config-changed.
        publishStreamConfiguration()
    }

    /// Sets a crop by output size plus an optional center displacement, computing
    /// the pixel ROI for the existing crop machinery (camera-crop-config D2).
    ///
    /// `offsetX`/`offsetY` are ratios of the active resolution's width/height
    /// (default `0`, centered) measured from the resolution center. The center is
    /// `evenNearest(resW/2 + offsetX*resW)` (and likewise for Y); `width`/`height`
    /// are snapped down to even, each capped at the resolution dimension; the origin
    /// is derived from the center, clamped fully in-bounds, and even-snapped. The
    /// derived rect is routed through `setCropRegion` (so it reuses the validation +
    /// rebuild + remembered-geometry path), which enables crop.
    ///
    /// Note the clamp is applied *after* the offset, so an offset on a crop sized to
    /// fill a dimension is a no-op in that axis (the only legal origin is the edge).
    ///
    /// - Throws: `EngineError.notOpen` if the session is not open;
    ///   `EngineError.calibrationInProgress` during calibration;
    ///   `EngineError.settingsConflict` if the normalized rect is degenerate.
    public func setCenterCrop(
        width: Int, height: Int, offsetX: Double = 0, offsetY: Double = 0
    ) async throws {
        guard let pipeline = metalPipeline else { throw EngineError.notOpen }
        let rect = Self.centerCropRect(
            width: width, height: height, offsetX: offsetX, offsetY: offsetY,
            resolution: pipeline.captureSize)
        try await setCropRegion(rect)
    }

    /// Enables or disables crop without re-specifying geometry (camera-crop-config D3).
    ///
    /// Enabling applies the remembered `configuredCrop`, or — if no geometry was
    /// ever configured — a centered `Constants.cropDefault*` (1440×1440) clamped to
    /// the active resolution. Disabling rebuilds at full capture resolution
    /// (full-frame output) while preserving `configuredCrop` so a later enable
    /// restores it.
    ///
    /// An active recording is finalized first and reported on
    /// `recordingStateStream()`, as `setCropRegion(_:)` describes.
    ///
    /// - Throws: `EngineError.notOpen` if the session is not open;
    ///   `EngineError.calibrationInProgress` during calibration;
    ///   `EngineError.settingsConflict` if a remembered crop no longer fits the
    ///   active resolution.
    public func setCropEnabled(_ enabled: Bool) async throws {
        guard let pipeline = metalPipeline else { throw EngineError.notOpen }
        if calibrationTask != nil { throw EngineError.calibrationInProgress }
        let captureSize = pipeline.captureSize

        if enabled {
            let rect = configuredCrop ?? Self.centeredDefaultCrop(in: captureSize)
            try validateCropRegion(rect, captureSize: captureSize)
            try await rebuildPipelineForCrop(rect)
            currentCropRegion = rect
            configuredCrop = rect
            cropEnabled = true
        } else {
            try await rebuildPipelineForCrop(nil)
            currentCropRegion = nil
            cropEnabled = false
            // configuredCrop intentionally retained for a later re-enable.
        }
        publishStreamConfiguration()
    }

    /// Rebuilds the `MetalPipeline` for a crop change.
    ///
    /// End any recording, gate-off, drain, recreate with the new output size and
    /// origin (the AVF session is unchanged, unlike `setResolution`), re-seed,
    /// gate-on. Shared by `setCropRegion`/`setCropEnabled`.
    ///
    /// `rect == nil` → full-frame output at the capture resolution. Callers validate
    /// first, so that a rejected request leaves the recording running.
    private func rebuildPipelineForCrop(_ rect: Rect?) async throws {
        let session = cameraSession
        await endRecording(before: "crop change")
        // Finalizing can suspend for seconds and the actor is reentrant, so a close, a
        // reopen, a calibration or a resolution change may have run meanwhile.
        guard cameraSession === session, let pipeline = metalPipeline else {
            throw EngineError.notOpen
        }
        if calibrationTask != nil { throw EngineError.calibrationInProgress }
        let captureSize = pipeline.captureSize
        if let rect { try validateCropRegion(rect, captureSize: captureSize) }

        // Runs on failure too: the current pipeline then stays in service. The host may
        // have left the foreground while the recording finalized; `reconcile()` reopens
        // the gate when it returns.
        defer { setGate(currentPhase == .active) }
        submissionGate.store(false, ordering: .sequentiallyConsistent)
        drainSubmittedFrame()

        saveNextFrameNumber()
        let newPipeline = try makePipeline(
            captureSize: captureSize,
            outputSize: rect.map { Size(width: $0.width, height: $0.height) },
            cropOrigin: rect.map { ($0.x, $0.y) } ?? (0, 0))
        metalPipeline = newPipeline
        _metalPipeline.store(newPipeline)
        // Seed preview mailboxes so the lanes don't blank during the crop change
        // (measurements 2026-05-20 §1, P2b).
        newPipeline.seedPreviewMailboxes()
    }

    /// Builds a `MetalPipeline` that carries the engine state a new one lacks.
    ///
    /// A new pipeline starts at the identity grade, so `currentProcessing` is written
    /// into its uniforms here, before any caller can publish it to the delivery queue.
    /// `open()`, `setResolution` and the crop rebuild all construct through this
    /// function. `open()` then applies the persisted parameters on top. Numbering
    /// continues from `nextFrameNumber`.
    private func makePipeline(
        captureSize: Size,
        outputSize: Size? = nil,
        cropOrigin: (x: Int, y: Int) = (0, 0)
    ) throws -> MetalPipeline {
        guard let mtlDevice = MTLCreateSystemDefaultDevice() else {
            throw EngineError.metal(MetalError.unsupportedFormat)
        }
        let pipeline = try MetalPipeline(
            device: mtlDevice,
            captureSize: captureSize,
            outputSize: outputSize,
            cropOrigin: cropOrigin,
            gate: submissionGate,
            consumers: consumers,
            engineSessionToken: sessionToken,
            deviceReport: deviceReportMailbox,
            trackerHeight: currentTrackerHeight,
            firstFrameNumber: nextFrameNumber
        )
        if let currentProcessing {
            pipeline.uniforms.withLock { $0.color = ColorUniform(currentProcessing) }
        }
        pipeline.onMetalError = { [weak self] mErr in
            Task { [weak self] in
                let err = CameraError(
                    code: .unknownError,
                    message: "metal: \(mErr)",
                    isFatal: false
                )
                await self?.publishErrorAsync(err)
                await self?.recovery?.enterRecovery(error: err)
            }
        }
        return pipeline
    }

    /// Ends the live pipeline's numbering and stores it for the pipeline replacing it.
    ///
    /// Closes the gate, which an overlapping change or `reconcile()` may have reopened;
    /// the empty sync then waits out a `renderFrame` that had passed the gate check, so
    /// the number is final. The caller must swap without suspending and then reopen the
    /// gate. Reads the mailbox, which holds the pipeline that numbered the latest frame
    /// even while a `setResolution` has `metalPipeline` cleared.
    private func saveNextFrameNumber() {
        guard let live = _metalPipeline.latest else { return }
        submissionGate.store(false, ordering: .sequentiallyConsistent)
        deliveryQueue?.sync {}
        nextFrameNumber = live.frameNumber
    }

    /// Largest even integer `≤ v` (for non-negative `v`).
    private static func evenDown(_ v: Int) -> Int { v - (v % 2) }

    /// Nearest even integer to `d` (round-to-nearest, then to even).
    private static func evenNearest(_ d: Double) -> Int { Int((d / 2).rounded()) * 2 }

    /// Pure ROI math for `setCenterCrop` (camera-crop-config D2).
    ///
    /// Extracted as a static so it is unit-testable without a live session.
    ///
    /// `offsetX`/`offsetY` are ratios of `resolution`, measured from its center.
    /// Extents snap down to even, capped at the resolution; the center is the
    /// nearest even integer to `res/2 + offset*res`; the origin is derived, clamped
    /// fully in-bounds, and even-snapped. The result always satisfies the crop
    /// invariants (even x/y/w/h, in-bounds) for a non-degenerate size.
    static func centerCropRect(
        width: Int, height: Int, offsetX: Double, offsetY: Double, resolution res: Size
    ) -> Rect {
        let w = evenDown(min(width, res.width))
        let h = evenDown(min(height, res.height))
        let centerX = evenNearest(Double(res.width) / 2 + offsetX * Double(res.width))
        let centerY = evenNearest(Double(res.height) / 2 + offsetY * Double(res.height))
        let x = evenDown(max(0, min(centerX - w / 2, res.width - w)))
        let y = evenDown(max(0, min(centerY - h / 2, res.height - h)))
        return Rect(x: x, y: y, width: w, height: h)
    }

    /// A centered crop of `Constants.cropDefault*` (1440×1440), clamped to `res`
    /// (never upscales) with even origin and extents (camera-crop-config D3/D4).
    static func centeredDefaultCrop(in res: Size) -> Rect {
        let w = evenDown(min(Constants.cropDefaultWidthPx, res.width))
        let h = evenDown(min(Constants.cropDefaultHeightPx, res.height))
        let x = evenDown((res.width - w) / 2)
        let y = evenDown((res.height - h) / 2)
        return Rect(x: x, y: y, width: w, height: h)
    }

    /// Validates a requested capture resolution against the device's supported sizes (camera-crop-config D1).
    ///
    /// `nil` is always valid (device default). An unsupported size throws
    /// `settingsConflict` naming the request + supported set. Shared rule for
    /// `setResolution`; the `open()` path enforces the equivalent in
    /// `CameraSession.configure(requestedSize:)`.
    static func validateRequestedResolution(_ size: Size?, supportedSizes: [Size]) throws {
        guard let size else { return }
        guard supportedSizes.contains(size) else {
            throw EngineError.settingsConflict(
                reason:
                    "requested capture resolution \(size.width)x\(size.height) is not a "
                    + "supported format; supported: "
                    + supportedSizes.map { "\($0.width)x\($0.height)" }.joined(separator: ", "))
        }
    }

    /// Test-only: the *measured* dimensions of the device's active capture
    /// format (`CMVideoFormatDescription`), not the echoed requested size.
    ///
    /// `SessionCapabilities.activeCaptureResolution` echoes the requested size
    /// (`configure` returns it verbatim), so asserting against it is tautological.
    /// This reads the real format actually set on the hardware, letting a device
    /// test confirm a requested resolution was applied. Throws `notOpen` when no
    /// session is live.
    func _activeFormatSizeForTest() async throws -> Size {
        guard let device = cameraSession?.device else {
            throw EngineError.notOpen
        }
        return await device.activeFormatSize
    }

    /// Test-only: the live locked frame-rate range, derived from the hardware's
    /// `activeVideoMin/MaxFrameDuration`.
    ///
    /// `minFps` comes from the max frame duration, `maxFps` from the min frame
    /// duration. A correct lock reads back `minFps == maxFps == targetFps`; a
    /// value like `(1, 30)` after requesting 15 means the lock was reset (e.g. by
    /// a `sessionPreset` change). Throws `notOpen` when no session is live.
    func _activeFrameRateRangeForTest() async throws -> (minFps: Double, maxFps: Double) {
        guard let device = cameraSession?.device else {
            throw EngineError.notOpen
        }
        let (minDur, maxDur) = await device.activeFrameDurationSecondsForTest
        let maxFps = minDur > 0 ? 1.0 / minDur : 0
        let minFps = maxDur > 0 ? 1.0 / maxDur : 0
        return (minFps: minFps, maxFps: maxFps)
    }

    /// Test-only: the live applied crop rectangle, derived from the Metal
    /// pipeline's `outputSize`/`cropOrigin` (the same source `open()` and
    /// `publishStreamConfiguration()` use), not the `currentCropRegion` mirror.
    ///
    /// Lets a device test read the *effective* crop after a live
    /// `setCropEnabled`/`setCropRegion` change. Throws `notOpen` when no pipeline
    /// is live.
    func _activeCropRegionForTest() async throws -> Rect {
        guard let pipeline = metalPipeline else {
            throw EngineError.notOpen
        }
        return Self.activeCropRect(for: pipeline)
    }

    /// Current AVCaptureDevice WB gains — whatever continuous AWB or a prior
    /// manual lock most recently set.
    ///
    /// Phase-2 §2b: demoted to `internal`.
    func currentDeviceWBGains() async throws -> WhiteBalanceGains {
        guard let device = cameraSession?.device else {
            throw EngineError.notOpen
        }
        return await device.currentDeviceWBGains
    }

    /// Device's max legal WB gain.
    ///
    /// Feeds the per-channel clamp of `WhiteBalanceSearch`. Phase-2 §2b: demoted to `internal`.
    func maxWhiteBalanceGain() async throws -> Float {
        guard let device = cameraSession?.device else {
            throw EngineError.notOpen
        }
        return await device.maxWhiteBalanceGain
    }

    /// Apple's gray-world gains for the current scene.
    ///
    /// Phase-2 §2b: demoted to `internal`.
    func grayWorldDeviceWBGains() async throws -> WhiteBalanceGains {
        guard let device = cameraSession?.device else {
            throw EngineError.notOpen
        }
        return await device.grayWorldDeviceWBGains
    }

    /// Awaits AE/AWB convergence after a mode switch (KVO-backed, 2s timeout).
    ///
    /// Phase-2 §2b: demoted to `internal`.
    func awaitWBSettled() async {
        guard let device = cameraSession?.device else { return }
        await device.awaitWBSettled()
    }

    /// Locks WB to one of Apple's named presets via the one-shot AVF API.
    ///
    /// Awaits both (a) AVF's confirmation of the first buffer with new gains
    /// (handler-bridged) and (b) the natural-pipeline encode catching up to
    /// that buffer's PTS (`naturalTap(appliedAt:of:)`). On return, sampling the natural
    /// texture is guaranteed to read post-preset content.
    ///
    /// Bypasses the `wbGainR/G/B` settings path — gains are computed inside
    /// AVFoundation from sensor-calibrated temperature/tint constants. Used as
    /// the stable baseline for `calibrateWB` (`.daylight`). Locks/unlocks the
    /// device for the call (ADR-07). Phase-2 §2b: demoted to `internal`.
    func setWBPreset(_ preset: WhiteBalancePreset) async throws {
        guard let device = cameraSession?.device, let pipeline = metalPipeline else {
            throw EngineError.notOpen
        }
        try await device.lockForConfiguration()
        let tApply: CMTime
        do {
            tApply = await device.setWhiteBalanceModeLockedToPresetAwaitingApply(preset)
            await device.unlockForConfiguration()
        } catch {
            await device.unlockForConfiguration()
            throw error
        }
        _ = try await naturalTap(appliedAt: tApply, of: pipeline)
    }

    /// Locks the hardware gains, and returns the capture time of the first frame that has them.
    ///
    /// The time is not valid when the camera missed the deadline for confirming the gains
    /// (`whiteBalanceApplyDeadline(frameDuration:)`). `gains` have to be within
    /// `[1.0, maxWhiteBalanceGain]`, because `CameraSession.applySettings` is not involved.
    private func lockGains(_ gains: WhiteBalanceGains) async throws -> CMTime {
        guard let device = cameraSession?.device else { throw EngineError.notOpen }
        try await device.lockForConfiguration()
        let applied = await device.setWhiteBalanceModeLockedToGainsAwaitingApply(gains)
        await device.unlockForConfiguration()
        return applied
    }

    /// A natural frame that carries a change the camera applied at `applied`.
    ///
    /// `applied` is not valid when the camera missed the deadline for confirming the
    /// change. The change is then at least four frames old, so the next frame carries it.
    private func naturalTap(
        appliedAt applied: CMTime, of pipeline: MetalPipeline
    ) async throws -> MetalPipeline.NaturalTap {
        guard applied.isNumeric else { return try await nextNaturalTap(of: pipeline) }
        return try await naturalTap(from: applied.timestampNanoseconds, of: pipeline)
    }

    /// A natural frame captured after the newest one the pipeline holds.
    ///
    /// The tap is written only while armed (opt C), so what the pipeline holds when a
    /// calibration starts can be a frame of an earlier calibration, or the blank seed.
    private func nextNaturalTap(of pipeline: MetalPipeline) async throws -> MetalPipeline.NaturalTap {
        try await naturalTap(from: (pipeline.latestNaturalTap?.timestampNs ?? 0) + 1, of: pipeline)
    }

    /// Waits up to 1 s, or three frames if that is longer, for a natural frame captured at `timestampNs` or later.
    ///
    /// - Throws: `MetalError.noFrameAvailable` when none arrives, so that a calibration
    ///   never falls back to an older frame.
    private func naturalTap(
        from timestampNs: Int64, of pipeline: MetalPipeline
    ) async throws -> MetalPipeline.NaturalTap {
        let fps = max(1, cameraSession?.lockedFps ?? Constants.frameRateTargetFPS)
        let deadline = ContinuousClock.now + .seconds(max(1, 3 / Double(fps)))
        while true {
            if let tap = pipeline.latestNaturalTap, tap.timestampNs >= timestampNs { return tap }
            guard ContinuousClock.now < deadline else { throw MetalError.noFrameAvailable }
            try await Task.sleep(for: .milliseconds(8))
        }
    }

    /// Awaits `isAdjustingExposure == false` after a WB-preset apply.
    ///
    /// AE drift (often triggered by the user repointing the camera at the gray
    /// card) can move the patch's overall brightness during the sample window;
    /// gating on AE settle pins the sample to a stable exposure.
    /// Phase-2 §2b: demoted to `internal`.
    func awaitAESettled() async {
        guard let device = cameraSession?.device else { return }
        await device.awaitAESettled()
    }

    // MARK: - Phase 2 §2b — Engine-side calibration orchestration

    /// Calibrates white from the patch at the centre of the image.
    ///
    /// The same as `calibrateWhite(whitePoint:at:)` with no sample point.
    public func calibrateWhite(whitePoint: Bool = true) async throws -> CalibrationResult {
        try await calibrateWhite(whitePoint: whitePoint, at: nil)
    }

    /// Calibrates white from one patch of the image (Phase-2 design §2b).
    ///
    /// Locks the hardware white balance, then derives the colour-cast correction and the
    /// white point from the patch, and enables them. `CalibrationResult.sample` reports
    /// the square that was read; draw that square, not the point that was asked for.
    ///
    /// It measures as `balanceWhite(at:upTo:)` does: from the gains in force, with at most
    /// two changes, and by the median of at least six frames for each.
    ///
    /// Every patch is accepted, also a dark, clipped or coloured one. A dark or clipped patch
    /// keeps the gains in force. The hardware gains stay within the camera's range and the
    /// correction stays finite, but the picture can be useless; let the operator bring back a
    /// `whiteBalanceSnapshot()`, or use `balanceWhite(at:upTo:)`, which refuses such a patch.
    ///
    /// - Parameters:
    ///   - whitePoint: `true` maps the patch to white (brightfield); `false` only removes
    ///     its colour cast.
    ///   - samplePoint: Centre of the patch as fractions of the delivered frame, (0, 0) at
    ///     its top-left corner and (1, 1) at its bottom-right one. The patch is moved
    ///     inwards at an edge. `nil` is the centre of the image.
    /// - Throws: `EngineError.whiteBalanceCalibrationFailed(cause:reason:)`; its `cause`
    ///   says whether no new frame arrived or the point is not a number. The white balance
    ///   that was in force before this call, which can be that of an earlier, unconfirmed
    ///   call, is then in force again.
    ///
    /// Concurrency contract:
    /// - **Exclusive**: throws `EngineError.calibrationInProgress` while another
    ///   `calibrate*()` or a `restoreWhiteBalance(_:)` is in flight.
    /// - **Conflict guard**: `updateSettings(...)` touching white balance and
    ///   `setResolution(...)` throw `.calibrationInProgress` while live.
    /// - **Cancellation**: cancelling the calling `Task`, `close()` and the
    ///   `.interrupted` SessionState transition all stop the calibration. It restores
    ///   the previous white balance before it throws `CancellationError`.
    public func calibrateWhite(
        whitePoint: Bool = true, at samplePoint: CGPoint?
    ) async throws -> CalibrationResult {
        try await calibrateWhite(
            at: samplePoint, upTo: whitePoint ? .whitePoint : .colourCast, refusesUnsuitable: false)
    }

    /// Balances the white on one patch of the image, and refuses a patch that does not show what the lamp's colour is.
    ///
    /// It locks the hardware gains at which the patch is grey, then corrects what is left of
    /// the colour cast, then lifts the patch to white; `lastStep` says after which of these it
    /// stops. The gains start from the ones in force and change at most twice. They are judged
    /// by the median of at least six frames each, so a lamp that flickers with the mains does
    /// not mislead them. The gains with the best reading are used.
    ///
    /// A patch that is too bright, too dark or clearly coloured is refused: the call returns,
    /// `CalibrationResult.refusal` says why, and the white balance is as it was before. Nearly
    /// every such patch is refused by its first reading, before the picture changes.
    ///
    /// Cancel the `Task` that calls it to stop. The hardware's mode and gains and CameraKit's
    /// corrections are then as before, and the call throws `CancellationError`. To let the
    /// operator undo a balance that succeeded, keep a `whiteBalanceSnapshot()` from before.
    ///
    /// It takes one to three readings of about ten frames, but of at least 0.2 s: up to 1.5 s
    /// at 30 frames per second and 7 s at 5.
    ///
    /// - Parameters:
    ///   - samplePoint: Centre of the patch, as in `calibrateWhite(whitePoint:at:)`. `nil` is
    ///     the centre of the image.
    ///   - lastStep: How far to go.
    /// - Throws: As `calibrateWhite(whitePoint:at:)`, whose concurrency contract also holds here.
    public func balanceWhite(
        at samplePoint: CGPoint? = nil, upTo lastStep: WhiteBalanceStep = .whitePoint
    ) async throws -> CalibrationResult {
        try await calibrateWhite(at: samplePoint, upTo: lastStep, refusesUnsuitable: true)
    }

    private func calibrateWhite(
        at samplePoint: CGPoint?, upTo lastStep: WhiteBalanceStep, refusesUnsuitable: Bool
    ) async throws -> CalibrationResult {
        if isWhiteBalanceBusy { throw EngineError.calibrationInProgress }
        if let samplePoint, !samplePoint.x.isFinite || !samplePoint.y.isFinite {
            throw EngineError.whiteBalanceCalibrationFailed(
                cause: .invalidPoint, reason: "The sample point is not a position in the image.")
        }
        let task = Task<CalibrationResult, Error> { [self] in
            // Held for the whole calibration: a recovery that replaces the pipeline
            // leaves this one without frames, and the calibration then throws.
            guard let pipeline = metalPipeline else { throw EngineError.notOpen }
            // opt C: the natural tap is written only while armed.
            pipeline.naturalTapArmed.store(true, ordering: .releasing)
            defer { pipeline.naturalTapArmed.store(false, ordering: .releasing) }
            do {
                // Without frames the calibration ends here, before it changes the camera.
                _ = try await nextNaturalTap(of: pipeline)
                let maxGain = try await maxWhiteBalanceGain()
                let earlier = try await earlierWhiteBalance(maxGain: maxGain)
                try Task.checkCancellation()
                do {
                    return try await searchWhite(
                        in: CalibrationSample.region(around: samplePoint, in: pipeline.outputSize), of: pipeline,
                        upTo: lastStep, after: earlier,
                        with: WhiteBalanceSearch(maxGain: maxGain, refusesUnsuitable: refusesUnsuitable))
                } catch {
                    // Gains of an unfinished calibration belong to no patch.
                    await bringBack(earlier)
                    throw error
                }
            } catch MetalError.noFrameAvailable {
                throw EngineError.whiteBalanceCalibrationFailed(
                    cause: .noFreshFrame,
                    reason: "The camera delivered no new picture to calibrate from. Try again.")
            }
        }
        calibrationTask = task
        defer { calibrationTask = nil }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// Runs `search` on a square of the image and puts its outcome in force.
    ///
    /// When it throws, the caller has to bring `earlier` back.
    private func searchWhite(
        in region: Rect, of pipeline: MetalPipeline, upTo lastStep: WhiteBalanceStep,
        after earlier: EarlierWhiteBalance, with search: WhiteBalanceSearch
    ) async throws -> CalibrationResult {
        var search = search
        let first = try await readPatch(region, at: earlier.gains, of: pipeline)
        var latest = first
        var step = search.take(first)
        while case .tryGains(let gains) = step {
            latest = try await readPatch(region, at: gains, of: pipeline)
            step = search.take(latest)
        }

        var found = first
        var refusal: WhiteBalanceRefusal?
        if case .finish(let best) = step {
            found = best
            // The latest gains can be worse than the ones before them.
            if found.gains != latest.gains { _ = try await lockGains(found.gains) }
            try await keepWhite(found, upTo: lastStep)
        } else if case .refuse(let reason) = step {
            refusal = reason
            await bringBack(earlier)
        }
        let refused = refusal?.rawValue ?? "no"
        CameraKitLog.notice(
            .engine,
            "[wb] calibrate done region=(\(region.x), \(region.y), \(region.width)) "
                + "of \(pipeline.outputSize.width)x\(pipeline.outputSize.height) "
                + "gains=(\(found.gains.red), \(found.gains.green), \(found.gains.blue)) changes=\(search.changes) "
                + "upTo=\(lastStep.rawValue) refused=\(refused)")
        return CalibrationResult(
            before: first.spot, after: found.spot, converged: refusal == nil && found.isNeutral,
            iterations: search.changes,
            sample: CalibrationSample(
                region: region, imageSize: pipeline.outputSize,
                beforeTimestampNs: first.timestampNs, afterTimestampNs: found.timestampNs),
            beforeGains: earlier.gains, afterGains: found.gains, refusal: refusal)
    }

    /// Reads a square of the image at `gains`, from enough frames for a steady median.
    private func readPatch(
        _ region: Rect, at gains: WhiteBalanceGains, of pipeline: MetalPipeline
    ) async throws -> WhiteBalanceSearch.Reading {
        // Remembered at once, so that a change of other settings meanwhile does not
        // return the camera to automatic white balance or to the earlier gains.
        rememberWhiteBalance(gains)
        var tap = try await naturalTap(appliedAt: lockGains(gains), of: pipeline)
        for _ in 0..<Constants.wbSettleFrames {
            tap = try await naturalTap(from: tap.timestampNs + 1, of: pipeline)
        }
        var samples = PatchSamples()
        while true {
            try Task.checkCancellation()
            let (colour, fullShare) = try await pipeline.measurePatch(region, of: tap)
            samples.add(colour, fullShare: fullShare, atNs: tap.timestampNs)
            if samples.isEnough { break }
            tap = try await naturalTap(from: tap.timestampNs + 1, of: pipeline)
        }
        let spot = samples.median
        CameraKitLog.notice(
            .engine,
            "[wb] read spot=(\(spot.r), \(spot.g), \(spot.b)) gains=(\(gains.red), \(gains.green), \(gains.blue)) "
                + "frames=\(samples.colours.count) green=\(samples.greenRange) full=\(samples.fullShare)")
        return WhiteBalanceSearch.Reading(
            gains: gains, spot: spot, fullShare: samples.fullShare, timestampNs: samples.lastNs)
    }

    /// Stores the gains of `reading`, and the corrections up to `lastStep` for what they leave.
    private func keepWhite(_ reading: WhiteBalanceSearch.Reading, upTo lastStep: WhiteBalanceStep) async throws {
        try Task.checkCancellation()
        var manual = CameraSettings()
        manual.setWhiteBalance(reading.gains)
        try await _updateSettingsBypassingCalibrationGuard(manual)
        try Task.checkCancellation()
        if lastStep == .hardwareGains { return }
        // §5.1 — decompose the locked white field into the per-channel chroma
        // residual + scalar white-point level and store both. Chroma is enabled now
        // that WB is locked to manual (it neutralizes the residual cast). `lastStep`
        // selects the resulting look: `.whitePoint` = brightfield (white → solid
        // white); `.colourCast` = phase contrast (chroma only, grey preserved).
        // Toggle later without recalibrating via `enableWhitePoint()` /
        // `disableWhitePoint()`.
        let residual = CalibrationCompute.whiteBalanceResidual(whiteSample: reading.spot)
        var proc = currentProcessing ?? .identity
        proc.wbChromaR = residual.chroma.r
        proc.wbChromaG = residual.chroma.g
        proc.wbChromaB = residual.chroma.b
        proc.whitePointLevel = residual.level
        proc.wbChromaEnabled = true
        proc.whitePointEnabled = lastStep == .whitePoint
        await setProcessingParams(proc)
        isWhiteBalanceCalibrated = true
    }

    /// What a calibration that is refused, cancelled or fails has to bring back.
    private struct EarlierWhiteBalance {
        let state: WhiteBalanceSnapshot
        /// The gains in force, also when automatic white balance had set them.
        let gains: WhiteBalanceGains
        /// What `currentSettings` said, which in automatic white balance can include the gains of an earlier lock.
        let settings: CameraSettings?
    }

    private func earlierWhiteBalance(maxGain: Float) async throws -> EarlierWhiteBalance {
        let state = try await currentWhiteBalance()
        let settings = currentSettings
        if let gains = state.gains { return EarlierWhiteBalance(state: state, gains: gains, settings: settings) }
        let automatic = try await currentDeviceWBGains()
        func supported(_ gain: Float) -> Float { min(maxGain, max(1, gain)) }
        return EarlierWhiteBalance(
            state: state,
            gains: WhiteBalanceGains(
                red: supported(automatic.red), green: supported(automatic.green), blue: supported(automatic.blue)),
            settings: settings)
    }

    /// Undoes what a calibration changed.
    private func bringBack(_ earlier: EarlierWhiteBalance) async {
        // Remembered before the camera is asked: when a recovery has removed the session,
        // the calls below fail, and the reopen applies what is remembered.
        rememberWhiteBalance(earlier.state.gains)
        if earlier.state.gains == nil {
            currentSettings?.wbGainR = earlier.settings?.wbGainR
            currentSettings?.wbGainG = earlier.settings?.wbGainG
            currentSettings?.wbGainB = earlier.settings?.wbGainB
        }
        do {
            // Automatic white balance that starts from gains for another colour stops
            // before the picture is neutral, so it gets back the gains it had reached.
            if earlier.state.gains == nil { _ = try await lockGains(earlier.gains) }
            try await applyWhiteBalance(earlier.state)
        } catch {
            await applyWhiteBalanceProcessing(earlier.state)
        }
    }

    /// Puts a white balance in `currentSettings` without setting it on the camera; `nil` is automatic.
    private func rememberWhiteBalance(_ gains: WhiteBalanceGains?) {
        var settings = currentSettings ?? CameraSettings()
        settings.setWhiteBalance(gains)
        currentSettings = settings
    }

    /// The white balance in force now, to bring back later with `restoreWhiteBalance(_:)`.
    ///
    /// Read it once, before the first `calibrateWhite` that the operator may cancel, and
    /// keep it through further calls: it then undoes all of them together.
    ///
    /// - Throws: `EngineError.notOpen` if the camera is not open;
    ///   `EngineError.calibrationInProgress` during a calibration or a restore, when the
    ///   gains are temporary.
    public func whiteBalanceSnapshot() async throws -> WhiteBalanceSnapshot {
        if isWhiteBalanceBusy { throw EngineError.calibrationInProgress }
        return try await currentWhiteBalance()
    }

    private func currentWhiteBalance() async throws -> WhiteBalanceSnapshot {
        guard let device = cameraSession?.device else { throw EngineError.notOpen }
        let processing = currentProcessing ?? .identity
        let isCalibrated = isWhiteBalanceCalibrated
        guard isWhiteBalanceLocked else {
            return WhiteBalanceSnapshot(gains: nil, processing: processing, isCalibrated: isCalibrated)
        }
        // `.locked` freezes the gains that automatic white balance had reached, and only
        // the device knows those.
        guard currentSettings?.wbMode == .manual, let red = currentSettings?.wbGainR,
            let green = currentSettings?.wbGainG, let blue = currentSettings?.wbGainB
        else {
            return WhiteBalanceSnapshot(
                gains: await device.currentDeviceWBGains, processing: processing, isCalibrated: isCalibrated)
        }
        let maxGain = await device.maxWhiteBalanceGain
        func supported(_ gain: Double) -> Float { min(maxGain, max(1, Float(gain))) }
        return WhiteBalanceSnapshot(
            gains: WhiteBalanceGains(red: supported(red), green: supported(green), blue: supported(blue)),
            processing: processing, isCalibrated: isCalibrated)
    }

    /// Brings back a white balance read with `whiteBalanceSnapshot()`: the hardware's mode and
    /// gains, the colour-cast correction and the white point.
    ///
    /// Other processing, such as brightness and the black point, is not changed. Gains
    /// that were held by `.locked` come back as `.manual` with the same values.
    ///
    /// It works after a calibration that succeeded and after one that threw. During a
    /// calibration it throws: cancel the `Task` that calibrates, which brings back the
    /// white balance from before that call, and wait for it to end.
    ///
    /// It returns once the camera uses the gains, after up to 400 ms or four frames,
    /// whichever is longer. Until then the calls
    /// that calibrate, read or change the white balance throw
    /// `EngineError.calibrationInProgress`.
    ///
    /// - Throws: `EngineError.notOpen` if the camera is not open;
    ///   `EngineError.calibrationInProgress` during a calibration or another restore.
    public func restoreWhiteBalance(_ state: WhiteBalanceSnapshot) async throws {
        if isWhiteBalanceBusy { throw EngineError.calibrationInProgress }
        isRestoringWhiteBalance = true
        defer { isRestoringWhiteBalance = false }
        try await applyWhiteBalance(state)
    }

    private func applyWhiteBalance(_ state: WhiteBalanceSnapshot) async throws {
        var settings = CameraSettings()
        settings.setWhiteBalance(state.gains)
        // Waits until frames carry the gains, so that the correction below does not
        // meet frames of the other calibration.
        if let gains = state.gains { _ = try await lockGains(gains) }
        try await _updateSettingsBypassingCalibrationGuard(settings)
        await applyWhiteBalanceProcessing(state)
    }

    /// The software half of a white balance: the colour-cast correction and the white point.
    private func applyWhiteBalanceProcessing(_ state: WhiteBalanceSnapshot) async {
        await setProcessingParams(state.applied(to: currentProcessing ?? .identity))
        isWhiteBalanceCalibrated = state.isCalibrated
    }

    /// Calibrates the linear black point from a dark-field readback (linear-normalization-stage).
    ///
    /// Reads back the centered sampled patch of the natural (pre-grade) lane —
    /// extracted on the GPU, so calibration never touches the full-frame CPU path —
    /// derives per-channel **linear** offsets (`mean + k·σ` over the near-black
    /// pixels), writes them into `ProcessingParameters.blackPoint{R,G,B}`, and
    /// enables the black point. The shader folds the offset into the normalization
    /// affine pre-grade.
    ///
    /// Fails (throwing `EngineError.blackPointCalibrationFailed`) when too little of
    /// the patch is near-black — `keptFraction < Constants.blackPointMinKeptFraction`
    /// — so a sliver of dark pixels on an otherwise bright surface can't drive the
    /// black point. On failure the existing black point is left untouched.
    /// Throws `MetalError.noFrameAvailable` when the camera delivers no new frame within 1 s
    /// or three frames, whichever is longer.
    /// Same exclusive + abort-on-lifecycle contract as `calibrateWhite()`.
    ///
    /// Toggle the calibrated black point on/off without recalibrating via
    /// `enableBlackPoint()` / `disableBlackPoint()`; `clearBlackPoint()` discards it.
    public func calibrateBlack() async throws -> BlackPointDebug {
        if isWhiteBalanceBusy { throw EngineError.calibrationInProgress }
        // The task returns `CalibrationResult` to share `calibrationTask`'s type;
        // the real payload (BlackPointDebug) is stashed in `lastBlackPointDebug`.
        let task = Task<CalibrationResult, Error> { [self] in
            guard let pipeline = metalPipeline else { throw EngineError.notOpen }
            // opt C: arm the natural tap for the readback, then await a fresh natural.
            pipeline.naturalTapArmed.store(true, ordering: .releasing)
            defer { pipeline.naturalTapArmed.store(false, ordering: .releasing) }
            _ = try await nextNaturalTap(of: pipeline)
            // Read back only the centered sampled patch (not the full frame) — the
            // GPU extracts it, so calibration never touches the multi-megapixel CPU
            // path.
            let rb = try await pipeline.readbackNaturalCenterRegion(
                side: Constants.centerPatchSizePx)
            try Task.checkCancellation()
            let debug = CalibrationCompute.blackPointDebug(
                pixels: rb.pixels, width: rb.width, height: rb.height,
                patch: Constants.centerPatchSizePx)
            lastBlackPointDebug = debug
            let keptFraction =
                debug.totalCount > 0 ? Double(debug.keptCount) / Double(debug.totalCount) : 0
            CameraKitLog.notice(
                .engine,
                "[blackpoint] kept \(debug.keptCount)/\(debug.totalCount) "
                    + "(\(Int((keptFraction * 100).rounded()))%) "
                    + "offsets r=\(debug.r.offsetLinear) g=\(debug.g.offsetLinear) "
                    + "b=\(debug.b.offsetLinear) maxγ r=\(debug.r.maxGamma) "
                    + "g=\(debug.g.maxGamma) b=\(debug.b.maxGamma) region \(rb.width)x\(rb.height)")
            // Require most of the patch to be near-black; otherwise a stray sliver
            // of dark pixels on a bright surface would set a bogus black point.
            // Below the floor ⇒ fail with an operator-facing reason; leave any
            // existing black point untouched.
            guard keptFraction >= Constants.blackPointMinKeptFraction else {
                throw EngineError.blackPointCalibrationFailed(
                    reason:
                        "Only \(Int((keptFraction * 100).rounded()))% of the sampled patch "
                        + "was near-black (need ≥ "
                        + "\(Int(Constants.blackPointMinKeptFraction * 100))%). Point the "
                        + "camera at a uniformly dark field and try again.")
            }
            var next = currentProcessing ?? .identity
            next.blackPointR = debug.r.offsetLinear
            next.blackPointG = debug.g.offsetLinear
            next.blackPointB = debug.b.offsetLinear
            next.blackPointEnabled = true
            await setProcessingParams(next)
            return CalibrationResult(
                before: RgbSample(r: 0, g: 0, b: 0), after: RgbSample(r: 0, g: 0, b: 0),
                converged: true, iterations: 1)
        }
        calibrationTask = task
        defer { calibrationTask = nil }
        _ = try await task.value
        return lastBlackPointDebug
            ?? CalibrationCompute.blackPointDebug(pixels: [], width: 0, height: 0, patch: 0)
    }

    // MARK: - Normalization toggles (independent enable/disable, no resampling)
    //
    // The `calibrate*` procedures above do the full job (sample → compute → enable).
    // These let a caller live with the result afterward: toggle each setting on/off,
    // or clear it, operating only on the already-stored coefficients (no patch
    // resampling). `enable*` throws if the setting was never calibrated. The three
    // settings — WB chroma, white point, black point — map to the fused affine in
    // `ColorUniform.init` (chroma·level → `a`, black point → `b`). White point is a
    // child of chroma: it can't be enabled without it, and disabling chroma disables
    // it too ("level without chroma" is not a valid state — design D4).

    /// True when white balance is locked (manual/locked) — software chroma/white
    /// point can only apply on non-moving hardware gains (§5.3).
    private var isWhiteBalanceLocked: Bool {
        currentSettings?.wbMode == .manual || currentSettings?.wbMode == .locked
    }

    /// Enables the white-balance chroma residual (neutralizes the cast).
    ///
    /// Throws `EngineError.whiteBalanceNotCalibrated` if no white field has been
    /// calibrated, or if white balance is in auto (a software residual can't sit on
    /// continuously-moving hardware gains — lock or `calibrateWhite()` first).
    public func enableWhiteBalance() async throws {
        guard isWhiteBalanceCalibrated, isWhiteBalanceLocked else {
            throw EngineError.whiteBalanceNotCalibrated
        }
        var next = currentProcessing ?? .identity
        next.wbChromaEnabled = true
        await setProcessingParams(next)
    }

    /// Disables the white-balance chroma residual.
    ///
    /// Also disables the white point (it is meaningless without chroma — design D4).
    /// Coefficients are kept, so `enableWhiteBalance()` restores them without
    /// recalibrating. The hardware WB mode is untouched (use the WB-mode control to
    /// return the camera to auto).
    public func disableWhiteBalance() async {
        var next = currentProcessing ?? .identity
        next.wbChromaEnabled = false
        next.whitePointEnabled = false
        await setProcessingParams(next)
    }

    /// Enables the white-point level (brightfield: lifts the neutralized white to the
    /// target).
    ///
    /// Throws `EngineError.whiteBalanceNotCalibrated` unless the chroma residual is
    /// active — white point is a child of white balance ("level without chroma" is
    /// not valid). Toggle freely after a `calibrateWhite()`; no resampling.
    public func enableWhitePoint() async throws {
        guard currentProcessing?.wbChromaEnabled == true else {
            throw EngineError.whiteBalanceNotCalibrated
        }
        var next = currentProcessing ?? .identity
        next.whitePointEnabled = true
        await setProcessingParams(next)
    }

    /// Disables the white-point level (back to phase contrast: chroma only).
    public func disableWhitePoint() async {
        var next = currentProcessing ?? .identity
        next.whitePointEnabled = false
        await setProcessingParams(next)
    }

    /// Discards the white-balance + white-point coefficients (software only) and
    /// disables both. The inverse of `calibrateWhite()`'s normalization effect.
    ///
    /// The hardware WB mode is left as-is — to return the camera to continuous auto
    /// white balance use the WB-mode control (`updateSettings(wbMode: .auto)`); the
    /// §5.3 gate then keeps these off until the next `calibrateWhite()`.
    public func clearWhiteBalance() async {
        var next = currentProcessing ?? .identity
        next.wbChromaR = 1.0
        next.wbChromaG = 1.0
        next.wbChromaB = 1.0
        next.wbChromaEnabled = false
        next.whitePointLevel = 1.0
        next.whitePointEnabled = false
        await setProcessingParams(next)
        isWhiteBalanceCalibrated = false
    }

    /// Re-enables a previously-calibrated black point without recalibrating.
    ///
    /// Throws `EngineError.blackPointNotCalibrated` if the stored offsets are still
    /// identity (never calibrated, or cleared) — there is nothing to enable.
    public func enableBlackPoint() async throws {
        guard let p = currentProcessing,
            p.blackPointR != 0 || p.blackPointG != 0 || p.blackPointB != 0
        else {
            throw EngineError.blackPointNotCalibrated
        }
        var next = p
        next.blackPointEnabled = true
        await setProcessingParams(next)
    }

    /// Disables the black point, keeping its offsets so `enableBlackPoint()` can
    /// restore them without recalibrating.
    public func disableBlackPoint() async {
        var next = currentProcessing ?? .identity
        next.blackPointEnabled = false
        await setProcessingParams(next)
    }

    /// Discards the black-point offsets and disables it (full reset).
    ///
    /// The demo app's "undo". Distinct from `disableBlackPoint()`, which keeps the
    /// offsets. Other processing parameters are untouched.
    public func clearBlackPoint() async {
        var next = currentProcessing ?? .identity
        next.blackPointR = 0
        next.blackPointG = 0
        next.blackPointB = 0
        next.blackPointEnabled = false
        await setProcessingParams(next)
    }

    /// Side length (px) of the centered square patch that calibration samples from
    /// the primary frame.
    ///
    /// Black-point calibration reads back this centered patch and computes its
    /// statistics over it. Hosts draw their calibration reticle to this size —
    /// mapped through the preview's aspect-fit scale — so the on-screen rectangle
    /// marks **exactly** the sampled region, leaving no ambiguity about where
    /// pixels come from.
    public static var calibrationPatchSizePx: Int { Constants.centerPatchSizePx }

    /// Stage 04: returns the persisted ProcessingParameters without requiring
    /// an active session. Implementation per architecture/07-settings.md
    /// §Load path: "static / nonisolated accessor so the UI can pre-populate
    /// sliders before `open()`."
    public nonisolated func getPersistedProcessingParameters() -> ProcessingParameters? {
        SettingsPersistence.loadProcessing()
    }

    /// Stage 07: captures the current processed frame as a still image.
    ///
    /// If `photosDestination` is `.copy` or `.move`, the file is also
    /// published to Photos before this method returns; failures emit on
    /// `errorStream()` and the file at `output.filePath` is always preserved
    /// (even when `.move` was requested and failed). See `PhotosLibraryClient`
    /// for the full contract and known error codes.
    ///
    /// - Parameters:
    ///   - outputURL: Resolved per `OutputPathResolver.image`. `nil` →
    ///     `<Documents>/<timestamp>.png` (PNG). A name's extension picks the
    ///     format: `.png` / `.jpg`/`.jpeg` / `.tif`/`.tiff`. A name with no
    ///     extension, or an unsupported one, throws.
    ///   - photosDestination: See `PhotosDestination`. Independent of
    ///     `outputURL`; defaults to `.none` (no Photos interaction).
    /// - Returns: A `StillCaptureOutput` with the on-disk file path. With
    ///   `.move` and a successful Photos publish, that file no longer exists.
    /// - Throws: `EngineError.notOpen` if the engine is not open or not running.
    /// - Throws: `EngineError.invalidOutputPath(_:)` if `outputURL` resolves
    ///   outside the app sandbox.
    /// - Throws: `EngineError.capture(_:)` wrapping any `StillCaptureError` —
    ///   including `.missingFileExtension` / `.unsupportedImageFormat`.
    public func captureImage(
        outputURL: URL? = nil,
        photosDestination: PhotosDestination = .none
    ) async throws -> StillCaptureOutput {
        guard isOpen, let pipeline = metalPipeline, let capture = stillCapture else {
            throw EngineError.notOpen
        }
        // Source the latest processed-lane BGRA8 buffer directly (no Pass-6 GPU
        // readback). Like captureNaturalPicture, gating is by buffer
        // availability rather than session-running state — capture during pause
        // returns the last delivered frame, which is the right "capture the
        // current picture" semantics.
        guard let buffer = pipeline.latestProcessedBuffer else {
            CameraKitLog.warning(.engine, "[still] no processed-lane buffer available")
            throw EngineError.capture(.bufferUnavailable)
        }
        CameraKitLog.notice(
            .engine,
            "[still] capture start size=\(pipeline.captureSize.width)x\(pipeline.captureSize.height)"
        )

        let snap = await cameraSession?.device?.lastSnapshot

        let apertureValue: Double
        if let device = cameraSession?.device {
            apertureValue = Double(await device.lensAperture)
        } else {
            apertureValue = 0
        }

        let writeURL: URL
        let format: ImageFileFormat
        do {
            (writeURL, format) = try OutputPathResolver.image(outputURL)
        } catch let e as StillCaptureError {
            throw EngineError.capture(e)
        } catch let e as EngineError {
            throw e
        }

        let output: StillCaptureOutput
        do {
            output = try await capture.encode(
                buffer: buffer,
                captureSize: pipeline.captureSize,
                deviceSnapshot: snap,
                focalLengthMm: 0,
                apertureValue: apertureValue,
                outputURL: writeURL,
                format: format,
                laneTag: "processed"
            )
        } catch let e as StillCaptureError {
            throw EngineError.capture(e)
        }

        // Optional Photos publish — non-fatal; file at output.filePath is
        // preserved. Failures emit on `errorStream()` so callers can react.
        if photosDestination != .none {
            let url = URL(fileURLWithPath: output.filePath)
            do {
                try await PhotosLibraryClient.publish(
                    url: url, kind: .photo, destination: photosDestination
                )
                CameraKitLog.notice(
                    .engine,
                    "[still] published-to-photos path=\(output.filePath) destination=\(photosDestination.rawValue)"
                )
            } catch {
                let detail = PhotosLibraryClient.describe(error)
                CameraKitLog.error(
                    .engine,
                    "[still] photos publish failed (destination=\(photosDestination.rawValue)): \(detail)"
                )
                publishError(
                    CameraError(
                        code: .unknownError,
                        message: "photos publish failed (destination=\(photosDestination.rawValue)): \(detail)",
                        isFatal: false
                    )
                )
            }
        }

        return output
    }

    /// ISP one-shot via `AVCapturePhotoOutput` → live Metal crop+grade → still
    /// cropped to the active region.
    ///
    /// Same device and grade settings as `captureImage`, differing only by
    /// source: this method fires an ISP one-shot rather than reading the latest
    /// processed-lane buffer. The graded output is encoded at `outputSize` in the
    /// format chosen by `outputURL`'s extension (see `OutputPathResolver.image`).
    /// EXIF carries `"lane": "natural"` inside the `CamPlugin/v1` envelope so
    /// consumers can distinguish natural-lane stills from processed-lane stills
    /// written by `captureImage` (`"lane": "processed"`). Errors cleanly when
    /// the session is not running (no last-frame fallback on pause — reverses
    /// D-2P-10).
    ///
    /// - Parameters:
    ///   - outputURL: Resolved per `OutputPathResolver.image`. `nil` →
    ///     `<Documents>/<timestamp>.png` (PNG). A name's extension picks the
    ///     format: `.png` / `.jpg`/`.jpeg` / `.tif`/`.tiff`. A name with no
    ///     extension, or an unsupported one, throws.
    ///   - photosDestination: See `PhotosDestination`. Independent of
    ///     `outputURL`; defaults to `.none` (no Photos interaction).
    /// - Returns: A `StillCaptureOutput` with the on-disk file path. With
    ///   `.move` and a successful Photos publish, that file no longer exists.
    /// - Throws: `EngineError.notOpen` if the engine is not open.
    /// - Throws: `EngineError.capture(.bufferUnavailable)` if the session is
    ///   not running (paused or not yet started).
    /// - Throws: `EngineError.invalidOutputPath(_:)` if `outputURL` resolves
    ///   outside the app sandbox.
    /// - Throws: `EngineError.capture(_:)` wrapping any other `StillCaptureError`.
    /// Shared capture prefix for both natural-still entry points.
    ///
    /// still-capture-return-buffer: guards `isOpen` + a running session (`notOpen` /
    /// capture-`bufferUnavailable`), shoots the ISP one-shot (`capturePhoto`,
    /// sessionQueue/ADR-07), and crops+grades it through `renderStill` → the graded
    /// BGRA8 IOSurface-backed `CVPixelBuffer` (same format/surface as the processed
    /// lane). Both `captureNaturalPicture` (encode→file) and
    /// `captureNaturalPictureBuffer` (hand back the buffer) call this, differing only
    /// in delivery. No last-frame fallback on pause (R6).
    private func renderNaturalStill() async throws -> CVPixelBuffer {
        guard isOpen, let pipeline = metalPipeline, let session = cameraSession else {
            throw EngineError.notOpen
        }
        guard reconciledSessionRunning else {
            throw EngineError.capture(.bufferUnavailable)
        }
        CameraKitLog.notice(
            .engine,
            "[natural] ISP capture start size=\(pipeline.outputSize.width)x\(pipeline.outputSize.height)"
        )
        let photoBuffer = try await session.capturePhoto()
        return try await pipeline.renderStill(pixelBuffer: photoBuffer)
    }

    /// Captures the graded natural still as an in-memory buffer, skipping disk.
    ///
    /// still-capture-return-buffer: returns the graded still as an IOSurface-backed
    /// BGRA8 `CVPixelBuffer` in the processed-lane format — the same surface a
    /// downstream consumer treats like a `currentPixelBuffer(stream:)` frame — and
    /// does NOT encode, write a file, or publish to Photos. Same crop+grade as
    /// `captureNaturalPicture` (both share `renderNaturalStill`); same
    /// `notOpen` / `bufferUnavailable` guards.
    ///
    /// The buffer is delivered as a leased ``PixelHandle`` the caller owns and MUST
    /// release. The handle retains the underlying `CVPixelBuffer`, so its pooled
    /// IOSurface is not recycled until the handle is released (the `CVPixelBufferPool`
    /// only reclaims buffers with no external references). Hold at most a small number
    /// at once (typically one) to avoid pinning the still pool.
    public func captureNaturalPictureBuffer() async throws -> PixelHandle {
        let graded = try await renderNaturalStill()
        guard let handle = PixelHandle(pixelBuffer: graded, format: .bgra8) else {
            throw EngineError.capture(.bufferUnavailable)
        }
        CameraKitLog.notice(.engine, "[natural] ISP capture complete → in-memory buffer")
        return handle
    }

    public func captureNaturalPicture(
        outputURL: URL? = nil,
        photosDestination: PhotosDestination = .none
    ) async throws -> StillCaptureOutput {
        // 1–2. Shared capture prefix: guard + ISP one-shot + crop/grade → graded
        //      BGRA8 IOSurface buffer (still-capture-return-buffer; see renderNaturalStill).
        let graded = try await renderNaturalStill()
        // Re-resolve for the encode tail after the capture awaits (state may have
        // changed during capturePhoto/renderStill; the helper guarded at its start).
        guard let pipeline = metalPipeline, let capture = stillCapture,
            let session = cameraSession
        else {
            throw EngineError.notOpen
        }

        // 3. Encode in the extension-chosen format with the same EXIF/lane tag
        //    contract as before.
        let snap = await session.device?.lastSnapshot
        let apertureValue: Double
        if let device = session.device {
            apertureValue = Double(await device.lensAperture)
        } else {
            apertureValue = 0
        }

        let writeURL: URL
        let format: ImageFileFormat
        do {
            (writeURL, format) = try OutputPathResolver.image(outputURL)
        } catch let e as StillCaptureError {
            throw EngineError.capture(e)
        } catch let e as EngineError {
            throw e
        }

        let output: StillCaptureOutput
        do {
            output = try await capture.encode(
                buffer: graded,
                captureSize: pipeline.outputSize,
                deviceSnapshot: snap,
                focalLengthMm: 0,
                apertureValue: apertureValue,
                outputURL: writeURL,
                format: format,
                laneTag: "natural"
            )
        } catch let e as StillCaptureError {
            throw EngineError.capture(e)
        }
        CameraKitLog.notice(.engine, "[natural] ISP capture complete path=\(output.filePath)")

        // 4. Optional Photos publish — same non-fatal contract as captureImage.
        if photosDestination != .none {
            let url = URL(fileURLWithPath: output.filePath)
            do {
                try await PhotosLibraryClient.publish(
                    url: url, kind: .photo, destination: photosDestination
                )
                CameraKitLog.notice(
                    .engine,
                    "[natural] published-to-photos path=\(output.filePath) destination=\(photosDestination.rawValue)"
                )
            } catch {
                let detail = PhotosLibraryClient.describe(error)
                CameraKitLog.error(
                    .engine,
                    "[natural] photos publish failed (destination=\(photosDestination.rawValue)): \(detail)"
                )
                publishError(
                    CameraError(
                        code: .unknownError,
                        message: "photos publish failed (destination=\(photosDestination.rawValue)): \(detail)",
                        isFatal: false
                    )
                )
            }
        }

        return output
    }

    // MARK: - Stage 10: Recording

    var recording: Recording?
    /// The writer drain in progress, if any; every concurrent stop awaits this one.
    private var recordingStop: Task<String, Never>?
    /// Whether the most recent recording was ended by `endRecording(before:)`.
    private var recordingEndedByChange = false
    private nonisolated let recordingContinuationBox =
        Mutex<AsyncStream<RecordingState>.Continuation?>(nil)
    private let cachedRecordingStream = Mailbox<AsyncStream<RecordingState>>()
    // internal (not private) so `CameraEngine+TestSupport.swift` can reach it.
    var assetWriterFactory: AssetWriterFactory = DefaultAssetWriterFactory.make
    // Publishes a finished recording to Photos; tests swap it to hold the publish open.
    var recordingPublisher: @Sendable (URL, PhotosDestination) async throws -> Void = {
        try await PhotosLibraryClient.publish(url: $0, kind: .video, destination: $1)
    }

    /// Returns a stream of `RecordingState` transitions.
    ///
    /// Buffered with `.bufferingOldest` per ADR-22. Cached — multiple callers receive the same stream.
    public func recordingStateStream() -> AsyncStream<RecordingState> {
        if let s = cachedRecordingStream.latest { return s }
        let stream = AsyncStream<RecordingState>(
            RecordingState.self,
            bufferingPolicy: .bufferingOldest(Constants.stateStreamBufferSize)
        ) { [weak self] c in
            self?.recordingContinuationBox.withLock { $0 = c }
        }
        cachedRecordingStream.store(stream)
        return stream
    }

    // Nonisolated so that `Recording` can call it synchronously: a hop onto the engine
    // through a Task per state would let two states change places.
    nonisolated private func publishRecordingState(_ s: RecordingState) {
        recordingContinuationBox.withLock { $0?.yield(s) }
    }

    /// Starts a recording session using the current capture pipeline.
    ///
    /// The recording ends when `stopRecording()` is called, or earlier when the app is
    /// backgrounded, the crop or resolution changes, the engine closes, or the engine
    /// tears the camera down to recover from a fault. An early end finalizes the file
    /// and is reported on `recordingStateStream()`; see `setCropRegion(_:)`.
    ///
    /// - Throws: `EngineError.notOpen` if the engine has not been opened.
    /// - Throws: `EngineError.recording(_:)` with `.cancelledByReconfiguration` or
    ///   `.cancelledByPause` if one of those events lands while the writer is starting.
    public func startRecording(options: RecordingOptions) async throws -> RecordingStart {
        // Let the previous file close first; the check after `rec.start` below relies on
        // any drain it sees being this recording's own.
        if let recordingStop {
            lifecycleTestHook?.recordingStopWaiters += 1
            _ = await recordingStop.value
        }
        guard isOpen, let session = cameraSession, let pipeline = metalPipeline else {
            throw EngineError.notOpen
        }
        CameraKitLog.notice(
            .engine,
            "[recording] startRecording entry: pipeline.isRecording=\(pipeline.isRecording.load(ordering: .acquiring)) recording==nil:\(self.recording == nil)"
        )
        try await session.setRecordingFrameRateRange()
        pipeline.onEncodedBufferReady = { [weak self] buf, pts in
            Task { [weak self] in
                await self?.onEncodedBufferReady(buf, pts: pts)
            }
        }
        let hooks = Recording.Hooks(
            publishState: { [weak self] s in self?.publishRecordingState(s) },
            emitError: { [weak self] err in
                Task { [weak self] in await self?.publishErrorAsync(err) }
            }
        )
        let rec = Recording(clock: clock, hooks: hooks, writerFactory: assetWriterFactory)
        self.recording = rec
        recordingEndedByChange = false
        let start: RecordingStart
        do {
            // The writer's size must be the size of the buffers it is fed: the crop's.
            start = try await rec.start(options: options, captureSize: pipeline.outputSize)
        } catch {
            // `recording` non-nil means active; a start that threw is not.
            if recording === rec { recording = nil }
            throw error
        }
        // An engine stop may have run since this call began. It found nothing to finalize
        // yet, so the writer that has started since is closed here. The phase check
        // covers a backgrounding that landed before `recording` was set.
        guard recording === rec, metalPipeline === pipeline, recordingStop == nil,
            currentPhase != .background
        else {
            _ = await rec.stopOrDiscardIfEmpty()
            if recording === rec { recording = nil }
            throw EngineError.recording(
                currentPhase == .background ? .cancelledByPause : .cancelledByReconfiguration)
        }
        pipeline.isRecording.store(true, ordering: .sequentiallyConsistent)
        return start
    }

    /// Ends every active recording before `change` replaces or removes the pipeline.
    ///
    /// The app sees the same transitions as for a backgrounding: `.finalizing`, then
    /// `.idle(lastUri:)`. Returns with no recording active and no drain in progress; it
    /// loops because a new `startRecording` can arrive while a file is published to
    /// Photos.
    private func endRecording(before change: String) async {
        while recording != nil || recordingStop != nil {
            // A drain already in progress was started by someone else's stop.
            if recordingStop == nil { recordingEndedByChange = true }
            CameraKitLog.notice(.engine, "[recording] \(change) — finalizing the active recording first")
            _ = await finalizeActiveRecording(discardIfEmpty: true)
        }
    }

    /// Stops the active recording session and returns the output file URI.
    ///
    /// If `RecordingOptions.photosDestination` was `.copy` or `.move`, the
    /// resulting `.mp4` is also published to the Photos library before this
    /// method returns. The Photos round-trip adds a few hundred ms to wall
    /// time. Failures are non-fatal: the file at `uri` is always preserved
    /// (even when `.move` was requested), and a non-fatal `CameraError` is
    /// emitted on `errorStream()`. See `PhotosLibraryClient` for the full
    /// contract and known error codes.
    ///
    /// - Returns: The on-disk URI of the recorded file. With `.move` and a
    ///   successful Photos publish, the file at this URI no longer exists —
    ///   Photos owns the bytes.
    /// - Throws: `EngineError.recording(.cancelledByReconfiguration)` if a crop change,
    ///   a resolution change or a recovery teardown has already ended the recording. The
    ///   file's URI was delivered by `.idle(lastUri:)` on `recordingStateStream()`.
    /// - Throws: `EngineError.notOpen` if no recording is active or the engine is not open.
    public func stopRecording() async throws -> String {
        if isOpen, recording == nil, recordingEndedByChange {
            throw EngineError.recording(.cancelledByReconfiguration)
        }
        guard recording != nil,
            metalPipeline != nil,
            let session = cameraSession
        else { throw EngineError.notOpen }
        let stopStartMs = clock.nowMs()
        CameraKitLog.notice(.engine, "[recording] stopRecording entry")
        let uri = await finalizeActiveRecording()
        try? await session.setPreviewFrameRateRange()
        let stopDurationMs = clock.nowMs() - stopStartMs
        CameraKitLog.notice(
            .engine,
            "[recording] stopRecording exit: durationMs=\(stopDurationMs)"
        )
        return uri
    }

    /// Finalizes the active recording.
    ///
    /// Drains the writer — the drain is wrapped in a `UIApplication`
    /// background-task assertion inside `Recording.stop`,
    /// 06-capture-and-recording.md §Background drain — then optionally
    /// publishes the result to Photos. Shared by `stopRecording()`,
    /// `reconcile()`'s `.background` path and `endRecording(before:)`. Returns the
    /// output URI, or `""` when no recording is active or an empty one was discarded.
    ///
    /// The drain is single-flight: a caller that arrives during one waits for it and
    /// returns its URI, so the file is closed for every caller and published to Photos
    /// once.
    func finalizeActiveRecording(discardIfEmpty: Bool = false) async -> String {
        if let recordingStop {
            lifecycleTestHook?.recordingStopWaiters += 1
            return await recordingStop.value
        }
        guard let rec = recording else { return "" }
        let pipeline = metalPipeline
        pipeline?.isRecording.store(false, ordering: .sequentiallyConsistent)
        let stop = Task {
            let uri = discardIfEmpty ? await rec.stopOrDiscardIfEmpty() : await rec.stop()
            // A `startRecording` that overlapped the drain may have replaced both.
            if recording === rec {
                recording = nil
                pipeline?.onEncodedBufferReady = nil
            }
            recordingStop = nil
            return uri
        }
        recordingStop = stop
        let uri = await stop.value
        let destination = await rec.photosDestination
        guard !uri.isEmpty else { return uri }

        // Optional Photos publish — runs after Recording.stop so it does not
        // pin the recording state machine. Bug-14 stop-promptness is preserved
        // for `destination == .none` (the default); for `.copy`/`.move` this
        // adds the PHPhotoLibrary roundtrip latency, which is acceptable
        // because the caller opted into Photos.
        if destination != .none {
            let url = URL(fileURLWithPath: uri)
            do {
                try await recordingPublisher(url, destination)
                CameraKitLog.notice(
                    .engine,
                    "[recording] published-to-photos uri=\(uri) destination=\(destination.rawValue)"
                )
            } catch {
                // Non-fatal: file is safe at outputURL. Log richly + surface
                // to the public errorStream so the caller can react.
                let detail = PhotosLibraryClient.describe(error)
                CameraKitLog.error(
                    .engine,
                    "[recording] photos publish failed (destination=\(destination.rawValue)): \(detail)"
                )
                publishError(
                    CameraError(
                        code: .unknownError,
                        message: "photos publish failed (destination=\(destination.rawValue)): \(detail)",
                        isFatal: false
                    )
                )
            }
        }
        return uri
    }

    func onEncodedBufferReady(_ buffer: CVPixelBuffer, pts: CMTime) async {
        guard let rec = recording else { return }
        _ = await rec.submitEncodedBuffer(buffer, pts: pts)
    }

    // MARK: - Internal helpers (accessible via @testable import)

    /// Sets the GPU submission gate (ADR-09, D-06).
    /// `.inactive` policy is strict — always gates, regardless of UIApplication state.
    func setGate(_ open: Bool) {
        submissionGate.store(open, ordering: .sequentiallyConsistent)
    }

    /// Waits for the most recently committed command buffer to be scheduled.
    ///
    /// Bounds the drain window to FRAME_LATENCY_BUDGET_MS (ADR-09).
    /// No-op if no buffer has been committed yet this session.
    /// Synchronous so that a pipeline swap that drains first cannot be interleaved.
    func drainSubmittedFrame() {
        metalPipeline?.drainLastBuffer()
    }

    /// Internal accessor for gate state — used by Stage02Tests.
    var isGateOpen: Bool {
        submissionGate.load(ordering: .acquiring)
    }

    // MARK: - Private helpers

    func publishState(
        _ state: SessionState,
        kind: SessionStateMachine.Kind,
        function: String = #function
    ) {
        let from = stateMachine.current
        let classification = stateMachine.transition(to: state, kind: kind)
        if classification == .offMap {
            // Observability-first: log with full context, then apply. Off-map is
            // NOT fatal in any config — the OS event space (interruptions,
            // runtime errors, system-pressure orderings) is not fully
            // enumerable, and a DEBUG-only `assertionFailure` here aborted device
            // builds on legitimate-but-rare lifecycle races while RELEASE handled
            // the same transition gracefully (measurements 2026-05-20 §1: the
            // DEBUG/RELEASE divergence was itself the bug-amplifier). The log is
            // the diagnostic instrument; correlate an off-map entry with the
            // preceding OS notification to tell a legitimate ordering from a
            // genuine state-logic regression.
            CameraKitLog.warning(
                .engine,
                "[state] off-map transition from=\(from.rawValue) "
                    + "to=\(state.rawValue) kind=\(kind.rawValue) caller=\(function)"
            )
        }
        stateContinuationBox.withLock { $0?.yield(state) }
    }

    // MARK: - Stage 09 internal hooks

    func publishErrorAsync(_ e: CameraError) { publishError(e) }
    func disarmWatchdogsAsync() { watchdogs?.disarmAll() }

    /// Arm both stall watchdogs against the current session token.
    ///
    /// `Watchdog.arm` is self-canceling (it cancels any prior poller), so this
    /// is safe to call to (re-)arm on `open()`, on `reconcile()`'s `.active` path,
    /// and on `.otherInterruptionEnded`. No-op when the engine is closed
    /// (`watchdogs == nil`).
    ///
    /// Gate-guarded: if `submissionGate` is closed, arming is skipped (HITL
    /// 2026-05-20 §1 case #14). On backgrounding, `stopRunning` triggers an OS
    /// interruption whose `.otherInterruptionEnded` fires while the app is still
    /// backgrounded; the unconditional re-arm armed the stall watchdog with no
    /// frames flowing, it fired ~9 s later, and drove `interrupted → recovering`
    /// (off-map — it aborted DEBUG builds before Fix 2, and still spuriously
    /// recovers a backgrounded session). The watchdog must only arm when frames
    /// can actually flow, which the gate tracks. `open()` and reconcile()'s
    /// `.active` path both open the gate before calling this, so they are unaffected.
    func armWatchdogs() {
        guard let pair = watchdogs else { return }
        guard submissionGate.load(ordering: .acquiring) else {
            CameraKitLog.notice(
                .engine, "[watchdog] arm skipped — submission gate closed (HITL §1 #14)")
            return
        }
        let token = sessionToken.load(ordering: .acquiring)
        pair.gpu.arm(sessionToken: token)
        pair.capture.arm(sessionToken: token)
    }

    /// Mirrors every device KVO snapshot into `deviceReportMailbox`.
    ///
    /// Lets the MetalPipeline build per-frame `CameraFrameMetadata` on the delivery
    /// queue without an actor hop. No early-return path: forwarding continues across
    /// recovery (the device — and its KVO stream — persist).
    private func startSnapshotForwarder(device: any CaptureDeviceProviding) {
        snapshotForwardTask?.cancel()
        let mailbox = deviceReportMailbox
        snapshotForwardTask = Task {
            for await snap in device.snapshotStream() {
                if Task.isCancelled { return }
                mailbox.store(DeviceReport(snap))
            }
        }
    }

    private func startAEMonitor(device: any CaptureDeviceProviding) {
        aeMonitorTask?.cancel()
        let clock = self.clock
        let tokenAtStart = sessionToken.load(ordering: .acquiring)
        aeMonitorTask = Task { [weak self] in
            var searchStartMs: UInt64?
            for await snap in device.snapshotStream() {
                if Task.isCancelled { return }
                if snap.isAdjustingExposure {
                    if searchStartMs == nil { searchStartMs = clock.nowMs() }
                } else {
                    // Resume-latency instrumentation (t2): log AE convergence after
                    // a search. After a Control Center / interruption resume the
                    // camera may re-converge exposure — if frames arrive fast (t1
                    // small) but the preview still looks delayed, this is the cause.
                    if let start = searchStartMs {
                        CameraKitLog.notice(
                            .engine, "[ae] converged (t2) after \(clock.nowMs() &- start)ms searching")
                    }
                    searchStartMs = nil
                }
                if let start = searchStartMs,
                    clock.nowMs() >= start + UInt64(Constants.aeConvergenceTimeoutMs)
                {
                    guard let self,
                        self.sessionToken.load(ordering: .acquiring) == tokenAtStart
                    else { return }
                    let err = CameraError(
                        code: .aeConvergenceTimeout,
                        message: "AE searching > \(Constants.aeConvergenceTimeoutMs)ms",
                        isFatal: false
                    )
                    await self.publishErrorAsync(err)
                    searchStartMs = nil
                }
            }
        }
    }

    func handleWatchdogFire(_ fire: WatchdogFire) async {
        let liveToken = sessionToken.load(ordering: .acquiring)
        guard fire.armedSessionToken == liveToken else { return }
        let msg = "\(fire.kind.messagePrefix) no frame in \(fire.thresholdMs)ms"
        let err = CameraError(code: .frameStall, message: msg, isFatal: false)
        publishError(err)
        if fire.kind == .capture {
            await recovery?.enterRecovery(error: err)
        }
    }

    func noteCaptureFailure(message: String) async {
        await recovery?.noteHardwareFailure(message: message)
    }

    func noteFrameDelivered() async {
        let now = clock.nowMs()
        if fpsWindowStartMs == 0 {
            fpsWindowStartMs = now
            fpsFrameCount = 1
            return
        }
        fpsFrameCount += 1
        if fpsFrameCount >= Constants.fpsMeasurementWindowFrames {
            let elapsedMs = max(1, now - fpsWindowStartMs)
            let fps = Double(fpsFrameCount) * 1000.0 / Double(elapsedMs)
            let expectedFps: Double
            if currentSettings?.exposureMode == .manual,
                let expNs = currentSettings?.exposureTimeNs, expNs > 0
            {
                expectedFps = min(1_000_000_000.0 / Double(expNs), Double(Constants.frameRateTargetFPS))
            } else {
                expectedFps = Double(Constants.frameRateTargetFPS)
            }
            let degradedThreshold = expectedFps * Constants.fpsDegradedFraction
            if fps < degradedThreshold {
                fpsLowStreak += 1
                if fpsLowStreak >= Constants.fpsDegradedStreakCount {
                    publishError(
                        CameraError(
                            code: .fpsDegraded,
                            message: String(
                                format: "%.1f fps over %d-frame window", fps, Constants.fpsMeasurementWindowFrames),
                            isFatal: false
                        ))
                    fpsLowStreak = 0
                }
            } else {
                fpsLowStreak = 0
            }
            fpsWindowStartMs = now
            fpsFrameCount = 0
        }
        await recovery?.noteHardwareSuccess()
    }

    func resetFromTerminal() async {
        await close()
    }

    /// Handles an event of `session`, unless a close or a recovery has removed it since.
    private func onSessionEvent(_ event: CameraSession.SessionEvent, from session: CameraSession) async {
        guard cameraSession === session else {
            CameraKitLog.notice(.engine, "[session] ignoring \(event) of a removed session")
            return
        }
        await onSessionEvent(event)
    }

    func onSessionEvent(_ event: CameraSession.SessionEvent) async {
        switch event {
        case .cameraInUseBegan:
            let err = CameraError(
                code: .cameraInUse,
                message: "videoDeviceInUseByAnotherClient",
                isFatal: true
            )
            watchdogs?.disarmAll()
            // Ends the recovery under way: a step still to come would replace `.error`.
            recoveryID &+= 1
            publishError(err)
            publishState(.error, kind: .event)
            await recovery?.cancelPendingRetry()
        case .cameraInUseEnded:
            // D-14 + OQ-04: return to .closed; host must call open() again.
            await resetFromTerminal()
        case .runtimeError(let msg):
            let err = CameraError(code: .cameraAccessError, message: msg, isFatal: false)
            publishError(err)
            await recovery?.enterRecovery(error: err)
        case .otherInterruption(let raw):
            // Another app has the camera. `.interrupted` would hide that from the end of the
            // interruption, which then has to close the engine.
            guard stateMachine.current != .error else { return }
            CameraKitLog.notice(
                .engine, "[interruption] entering .interrupted (raw=\(raw))")
            // Phase-2 §2b — abort any in-flight calibration on .interrupted.
            calibrationTask?.cancel()
            // HITL crash fix (measurements 2026-05-20 §1): the OS stopped frame
            // delivery, so the stall watchdogs would fire spuriously and drive
            // recovery — interrupted → recovering is off-map (it aborted DEBUG
            // builds before Fix 2; still a spurious recovery). Disarm them and
            // cancel any pending retry (mirror of the .cameraInUseBegan path);
            // re-armed on .otherInterruptionEnded only when the gate is open.
            // The cancelled recovery needs no resuming: the watchdogs armed at the end of
            // the interruption start a new one if the camera still delivers nothing.
            watchdogs?.disarmAll()
            // Published before the cancel suspends: the interruption can end meanwhile, and
            // its `.streaming` must be the later of the two.
            publishState(.interrupted, kind: .event)
            await recovery?.cancelPendingRetry()
        case .otherInterruptionEnded:
            // iOS gives no reason when an interruption ends, so this is also how another
            // app's use of the camera ends (D-14, as `.cameraInUseEnded`).
            if stateMachine.current == .error {
                await resetFromTerminal()
                return
            }
            // Resume-latency instrumentation (t0): arm the one-shot first-frame
            // log so the capture delegate's `[resume] first frame (t1)` measures
            // AVF's re-delivery latency after the OS ends the interruption (t1−t0).
            captureDelegate?.framesToLog = 1
            CameraKitLog.notice(
                .engine, "[resume] interruption ended (t0) — reconciling against currentPhase")
            // OS → phase, the third `reconcile` actuation site (spec *The OS-owned
            // guard*): OS recovery must not fight the host. Clear the OS-owned
            // state FIRST with an `.event`-kind `.streaming` (the OS's
            // authoritative "interruption ended"), so `osOwnsDevice` is already
            // false when `reconcile` runs — otherwise `reconcile`'s own
            // `publishCommandLabel(.streaming)` would defer under `osOwnsDevice`
            // and the label would stay stuck at `.interrupted`. THEN reconcile
            // against `currentPhase`: while `.background` the session stays
            // stopped (no camera LED — the gate gates GPU submission, not
            // `AVCaptureSession` running) and the label settles at `.paused`;
            // while `.inactive` it restarts gate-closed; only `.active` goes fully
            // live (re-arming the watchdogs disarmed on `.otherInterruption`).
            publishState(.streaming, kind: .event)
            await reconcile()
        }
    }

}
