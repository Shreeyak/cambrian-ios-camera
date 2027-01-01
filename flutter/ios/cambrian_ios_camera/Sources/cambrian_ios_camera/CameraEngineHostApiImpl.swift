import CameraKit
import Flutter
import Foundation

extension CambrianIosCameraPlugin: CameraEngineHostApi {

    // MARK: - Lifecycle

    func open(
        configuration: OpenConfiguration?,
        completion: @escaping (Result<SessionCapabilities, any Error>) -> Void
    ) {
        // open() returns capabilities for a fresh session. A second open without
        // close — or an open while a previous open or close is still under way —
        // is a programming error the Dart facade surfaces.
        let refusal = PigeonError(
            code: "\(CameraErrorCode.invalidState)",
            message: "engine already open, opening or closing; await close() before reopening",
            details: ["isFatal": false])
        if isOpening || isClosing {
            completion(.failure(refusal))
            return
        }
        isOpening = true
        let current = self.engine
        Task {
            // An engine closes itself when recovery gives up and after another app
            // had the camera. Dart then opens again without a close().
            let hasClosedItself = await current?.currentStateSnapshot() == .closed
            guard current == nil || hasClosedItself else {
                await MainActor.run { self.endFailedOpen { completion(.failure(refusal)) } }
                return
            }
            await MainActor.run { self.discardEngine() }
            let phase = await self.scenePhase()
            let cfg = configuration?.toCameraKit() ?? CameraKit.OpenConfiguration()
            let engine = self.makeEngine(phase)
            do {
                let caps = try await engine.open(configuration: cfg)
                // Texture registry access must happen on the platform/main
                // thread (doing it on this background Task aborts the Flutter
                // engine). EventChannel handlers were already registered at
                // register(with:); here we only spawn the engine-iterating
                // forwarder Tasks now that the engine exists.
                let staysOpen = await MainActor.run {
                    self.engine = engine
                    guard self.closesDuringOpen.isEmpty else {
                        self.endFailedOpen {
                            completion(.failure(CameraKit.EngineError.notOpen.asPigeonError()))
                        }
                        return false
                    }
                    self.isOpening = false
                    self.startStreamForwarders()
                    self.armPendingTextures()  // Per spec §3: pre-open textures wire subscribers now.
                    return true
                }
                guard staysOpen else { return }
                await self.forwardScenePhase(to: engine, openedIn: phase)
                completion(.success(caps.toPigeon()))
            } catch {
                await MainActor.run {
                    self.endFailedOpen { completion(.failure(error.asPigeonError())) }
                }
            }
        }
    }

    /// Ends an `open()` that fails, after carrying out the `close()` calls that came during it.
    ///
    /// Must run on the main thread.
    private func endFailedOpen(_ answer: @escaping () -> Void) {
        isOpening = false
        let closes = closesDuringOpen
        closesDuringOpen = []
        guard !closes.isEmpty else {
            answer()
            return
        }
        shutDown {
            answer()
            for close in closes { close() }
        }
    }

    /// Tells a newly opened engine the scene's phase if it is no longer the one it was opened in.
    ///
    /// While `open()` runs, the scene callbacks have no engine to tell. A callback can also
    /// overtake this call, so the phase is read again until the engine has the current one.
    private func forwardScenePhase(
        to engine: any CameraEngineProtocol, openedIn initialPhase: AppLifecyclePhase
    ) async {
        var known = initialPhase
        while true {
            let phase = await scenePhase()
            if phase == known { return }
            await engine.setLifecyclePhase(phase)
            known = phase
        }
    }

    /// Lets go of an engine that closed itself, so that the next one can take over.
    ///
    /// The textures stay registered under their ids; `armPendingTextures()` hands them the
    /// next engine.
    private func discardEngine() {
        for task in streamTasks { task.cancel() }
        streamTasks = []
        for (texture, subscriber) in textures.values {
            texture.setEngine(nil)
            subscriber.cancel()
        }
        engine = nil
    }

    func close(completion: @escaping (Result<Void, any Error>) -> Void) {
        if isOpening {
            closesDuringOpen.append { completion(.success(())) }
            return
        }
        guard !isClosing, engine != nil else {
            // Already closed, or a close is already in flight — idempotent no-op.
            completion(.success(()))
            return
        }
        shutDown { completion(.success(())) }
    }

    /// Closes the engine, if there is one, and ends the streams and the textures.
    private func shutDown(then finish: @escaping () -> Void) {
        let engine = self.engine
        // Keep `engine` non-nil and mark `isClosing` until teardown finishes, so
        // a concurrent open() is rejected until the old session is fully closed.
        // This reorder (vs niling synchronously up front) is the #3 fix for the
        // close→open AVCaptureSession race.
        isClosing = true
        let oldStreamTasks = self.streamTasks
        let oldTextures = self.textures
        self.streamTasks = []
        self.textures = [:]
        Task {
            for t in oldStreamTasks { t.cancel() }
            // Texture-registry calls must run on the platform/main thread.
            await MainActor.run {
                for (id, entry) in oldTextures {
                    entry.0.setEngine(nil)
                    entry.1.cancel()
                    self.registrar.textures().unregisterTexture(id)
                }
            }
            await engine?.close()
            await MainActor.run {
                self.engine = nil
                self.isClosing = false
            }
            finish()
        }
    }

    // MARK: - Snapshots

    func currentState(
        completion: @escaping (Result<SessionState, any Error>) -> Void
    ) {
        let engine = self.engine
        Task {
            // Fresh read of the engine's actual current state — not a replay.
            // `.closed` when no engine exists yet (before open()).
            let snap = await engine?.currentStateSnapshot() ?? .closed
            completion(.success(snap.toPigeon()))
        }
    }

    func currentSettings(
        completion: @escaping (Result<CameraSettings?, any Error>) -> Void
    ) {
        let engine = self.engine
        Task {
            let snap = await engine?.currentSettingsSnapshot()
            completion(.success(snap?.toPigeon()))
        }
    }

    func currentProcessingParameters(
        completion: @escaping (Result<ProcessingParameters?, any Error>) -> Void
    ) {
        let engine = self.engine
        Task {
            let snap = await engine?.currentProcessingParametersSnapshot()
            completion(.success(snap?.toPigeon()))
        }
    }

    func isGlobalToneMappingOn(
        completion: @escaping (Result<Bool, any Error>) -> Void
    ) {
        let engine = self.engine
        Task {
            completion(.success(await engine?.isGlobalToneMappingOn() ?? false))
        }
    }

    // MARK: - Control

    func updateSettings(
        settings: CameraSettings,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guardOpen(completion) { engine in
            try await engine.updateSettings(settings.toCameraKit())
        }
    }

    func setResolution(
        size: PSize,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guardOpen(completion) { engine in
            try await engine.setResolution(size: size.toCameraKit())
        }
    }

    func setProcessingParams(
        params: ProcessingParameters,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guardOpen(completion) { engine in
            await engine.setProcessingParams(params.toCameraKit())
        }
    }

    func setCropRegion(
        rect: PRect,
        completion: @escaping (Result<Void, any Error>) -> Void
    ) {
        guardOpen(completion) { engine in
            try await engine.setCropRegion(rect.toCameraKit())
        }
    }

    // MARK: - Capture

    func captureImage(
        outputPath: String?,
        photosDestination: PhotosDestination,
        completion: @escaping (Result<String, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            let url = outputPath.flatMap { URL(fileURLWithPath: $0) }
            let result = try await engine.captureImage(
                outputURL: url,
                photosDestination: photosDestination.toCameraKit()
            )
            return result.filePath
        }
    }

    func captureNaturalPicture(
        outputPath: String?,
        photosDestination: PhotosDestination,
        completion: @escaping (Result<String, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            let url = outputPath.flatMap { URL(fileURLWithPath: $0) }
            let result = try await engine.captureNaturalPicture(
                outputURL: url,
                photosDestination: photosDestination.toCameraKit()
            )
            return result.filePath
        }
    }

    // MARK: - Recording

    func startRecording(
        options: RecordingOptions,
        completion: @escaping (Result<RecordingStart, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            let s = try await engine.startRecording(options: options.toCameraKit())
            return s.toPigeon()
        }
    }

    func stopRecording(
        completion: @escaping (Result<String, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            try await engine.stopRecording()
        }
    }

    // MARK: - Calibration

    func calibrateWhitePatch(
        x: Double, y: Double,
        completion: @escaping (Result<WhiteCalibrationResult, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            try await engine.calibrateWhitePatch(at: CGPoint(x: x, y: y)).toPigeon()
        }
    }

    func calibrateBlackPatch(
        x: Double, y: Double,
        completion: @escaping (Result<BlackCalibrationResult, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            try await engine.calibrateBlackPatch(at: CGPoint(x: x, y: y)).toPigeon()
        }
    }

    func calibrationValues(
        completion: @escaping (Result<CalibrationValues?, any Error>) -> Void
    ) {
        guardOpenReturning(completion) { engine in
            await engine.currentProcessingParametersSnapshot()?.toCalibrationValues()
        }
    }

    // Calibration toggles (§8.2). enable* propagate EngineError.{whiteBalance,
    // blackPoint}NotCalibrated → CameraErrorCode.invalidState via asPigeonError();
    // disable* never throw; clearWhite* throw during a calibration.
    func enableWhiteBalance(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { try await $0.enableWhiteBalance() }
    }
    func disableWhiteBalance(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.disableWhiteBalance() }
    }
    func enableWhitePoint(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { try await $0.enableWhitePoint() }
    }
    func disableWhitePoint(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.disableWhitePoint() }
    }
    func clearWhiteBalance(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { try await $0.clearWhiteBalance() }
    }
    func clearWhiteLevel(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { try await $0.clearWhiteLevel() }
    }
    func enableBlackPoint(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { try await $0.enableBlackPoint() }
    }
    func disableBlackPoint(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.disableBlackPoint() }
    }
    func clearBlackPoint(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.clearBlackPoint() }
    }
    func clearBlackBalance(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.clearBlackBalance() }
    }
    func clearBlackLevel(completion: @escaping (Result<Void, any Error>) -> Void) {
        guardOpen(completion) { await $0.clearBlackLevel() }
    }

    // MARK: - Texture bridge (implemented in TextureBridge.swift — Task 10)

    // public func createPreviewTexture(...) — in TextureBridge.swift
    // public func destroyPreviewTexture(...) — in TextureBridge.swift

    // MARK: - Private helpers

    /// Calls `body` on the singleton engine; if absent, fails with `.notOpen`.
    private func guardOpen(
        _ completion: @escaping (Result<Void, any Error>) -> Void,
        body: @escaping (any CameraEngineProtocol) async throws -> Void
    ) {
        guard let engine = self.engine else {
            completion(
                .failure(
                    PigeonError(
                        code: "\(CameraErrorCode.notOpen)",
                        message: "engine not open; call open() first",
                        details: ["isFatal": false]
                    )))
            return
        }
        Task {
            do {
                try await body(engine)
                completion(.success(()))
            } catch {
                completion(.failure(error.asPigeonError()))
            }
        }
    }

    /// Same as `guardOpen` but for methods that return a non-Void result.
    private func guardOpenReturning<T>(
        _ completion: @escaping (Result<T, any Error>) -> Void,
        body: @escaping (any CameraEngineProtocol) async throws -> T
    ) {
        guard let engine = self.engine else {
            completion(
                .failure(
                    PigeonError(
                        code: "\(CameraErrorCode.notOpen)",
                        message: "engine not open; call open() first",
                        details: ["isFatal": false]
                    )))
            return
        }
        Task {
            do {
                let result = try await body(engine)
                completion(.success(result))
            } catch {
                completion(.failure(error.asPigeonError()))
            }
        }
    }
}
