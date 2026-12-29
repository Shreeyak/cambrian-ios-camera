import CameraKit
import Flutter
import UIKit
import XCTest

@testable import cambrian_ios_camera

/// Each UIScene lifecycle callback must forward exactly one
/// `engine.setLifecyclePhase(_:)` with the matching `AppLifecyclePhase`.
/// The callbacks ignore the scene argument, so the host app's live connected
/// scene is reused (UIScene has no public initializer). The callbacks spawn a
/// detached Task, so each test sleeps briefly before reading the actor history.
@MainActor
final class SceneLifecycleTests: XCTestCase {

    private func anyScene() throws -> UIScene {
        try XCTUnwrap(
            UIApplication.shared.connectedScenes.first,
            "app-hosted test expected a connected scene")
    }

    func test_sceneDidBecomeActive_setsPhaseActive() async throws {
        let mock = MockCameraEngine()
        let plugin = CambrianIosCameraPlugin(registrar: StubRegistrar(), engine: mock)
        plugin.sceneDidBecomeActive(try anyScene())
        try await Task.sleep(for: .milliseconds(50))
        let history = await mock.phaseHistory
        XCTAssertEqual(history, [.active])
    }

    func test_sceneWillResignActive_setsPhaseInactive() async throws {
        let mock = MockCameraEngine()
        let plugin = CambrianIosCameraPlugin(registrar: StubRegistrar(), engine: mock)
        plugin.sceneWillResignActive(try anyScene())
        try await Task.sleep(for: .milliseconds(50))
        let history = await mock.phaseHistory
        XCTAssertEqual(history, [.inactive])
    }

    func test_sceneDidEnterBackground_setsPhaseBackground() async throws {
        let mock = MockCameraEngine()
        let plugin = CambrianIosCameraPlugin(registrar: StubRegistrar(), engine: mock)
        plugin.sceneDidEnterBackground(try anyScene())
        try await Task.sleep(for: .milliseconds(50))
        let history = await mock.phaseHistory
        XCTAssertEqual(history, [.background])
    }

    /// The scene callbacks have no engine to tell while `open()` runs.
    func test_phase_change_during_open_reaches_the_engine() async throws {
        let mock = MockCameraEngine()
        await mock.holdOpen()
        let plugin = CambrianIosCameraPlugin(registrar: StubRegistrar())
        var phase = AppLifecyclePhase.active
        var initialPhase: AppLifecyclePhase?
        plugin.scenePhase = { phase }
        plugin.makeEngine = {
            initialPhase = $0
            return mock
        }
        let opened = expectation(description: "open")
        plugin.open(configuration: nil) { _ in opened.fulfill() }
        while await mock.openCalls == 0 { try await Task.sleep(for: .milliseconds(5)) }
        phase = .background
        plugin.sceneDidEnterBackground(try anyScene())
        await mock.releaseOpen()
        await fulfillment(of: [opened], timeout: 2.0)
        XCTAssertEqual(initialPhase, .active)
        let history = await mock.phaseHistory
        XCTAssertEqual(history, [.background])
    }

    // currentState() reads the engine's ACTUAL current state (fresh, not a
    // replay) and maps it to the Pigeon enum. `.streaming` on the mock (CameraKit
    // type) must surface as Pigeon `.streaming` to the caller.
    func test_currentState_reflects_engine_state() async {
        let mock = MockCameraEngine()
        await mock.setCurrentState(.streaming)
        let plugin = CambrianIosCameraPlugin(registrar: StubRegistrar(), engine: mock)
        let exp = expectation(description: "completion")
        plugin.currentState { result in
            if case .success(let state) = result {
                XCTAssertEqual(state, .streaming)
                exp.fulfill()
            }
        }
        await fulfillment(of: [exp], timeout: 1.0)
    }
}
