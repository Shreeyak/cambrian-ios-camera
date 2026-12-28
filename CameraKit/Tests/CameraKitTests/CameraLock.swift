import Testing

/// Swift Testing trait that gives a suite the camera to itself.
///
/// Swift Testing runs suites in parallel and `.serialized` only orders the tests
/// inside one suite, while only one capture session can own the camera. Apply it via
/// `.usesCamera` to every suite that opens the real camera, and to a suite that
/// overwrites the persisted processing parameters `open()` reads.
struct CameraLock: SuiteTrait, TestScoping {
    // Not recursive, so the suite takes the lock once and holds it for all its tests.
    func provideScope(
        for test: Test,
        testCase: Test.Case?,
        performing function: @Sendable () async throws -> Void
    ) async throws {
        await CameraLockState.shared.acquire()
        do {
            try await function()
        } catch {
            await CameraLockState.shared.release()
            throw error
        }
        await CameraLockState.shared.release()
    }
}

/// First-come, first-served async mutex behind `CameraLock`.
private actor CameraLockState {
    static let shared = CameraLockState()

    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    /// Hands the lock straight to the next waiter, so `isHeld` stays true.
    func release() {
        if waiters.isEmpty {
            isHeld = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

extension Trait where Self == CameraLock {
    /// Runs the annotated suite while no other `.usesCamera` suite runs.
    static var usesCamera: Self { CameraLock() }
}
