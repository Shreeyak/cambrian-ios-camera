import Foundation

/// How long to wait for something that the camera shows or confirms with its frames.
///
/// Each limit has a part in seconds, for what takes the same time at every frame rate, and a part in frames. At 30
/// frames per second and more the part in seconds decides nearly alone. They are upper limits: every wait ends as soon
/// as the camera has answered.
///
/// All functions take the duration of one frame. One that is not a positive number counts as no frames.
enum CameraWait {
    /// The camera confirms a change with the first frame that has it, 1 to 3 frames later.
    private static let confirmingFrames = 4.0
    /// Automatic exposure and white balance move with every frame, so they need as many frames at each rate.
    ///
    /// These are the frames in 2 s at 30 frames per second.
    private static let settlingFrames = 60.0

    /// For the camera to confirm white-balance gains: four frames, and at least 400 ms.
    static func whiteBalance(frame: Duration) -> Duration { longer(.milliseconds(400), confirmingFrames, frame) }

    /// For the lens to reach its position and the camera to confirm it: 1 s and four frames.
    ///
    /// The lens takes its time at every frame rate, and the frames come on top of it.
    static func focus(frame: Duration) -> Duration { .seconds(1) + usable(frame) * confirmingFrames }

    /// For automatic exposure or automatic white balance to come to rest: 60 frames, and at least 2 s.
    static func settling(frame: Duration) -> Duration { longer(.seconds(2), settlingFrames, frame) }

    /// Before a search of automatic exposure is reported as too long: 150 frames, and at least 5 s.
    static func exposureSearch(frame: Duration) -> Duration {
        longer(.milliseconds(Constants.aeConvergenceTimeoutMs), 2.5 * settlingFrames, frame)
    }

    /// For the next frame of a running camera: four frames, and at least 1 s.
    static func nextFrame(frame: Duration) -> Duration { longer(.seconds(1), confirmingFrames, frame) }

    /// For the first frame of a camera that starts: ten frames, and at least 2 s.
    static func firstFrame(frame: Duration) -> Duration {
        longer(.seconds(Constants.firstFrameTimeoutSeconds), 10, frame)
    }

    /// For the session to start or stop: ten frames, and at least 2 s.
    static func session(frame: Duration) -> Duration {
        longer(.seconds(Constants.sessionLifecycleTimeoutSeconds), 10, frame)
    }

    /// The duration of one frame at `fps` frames per second.
    static func frame(fps: Int) -> Duration { fps > 0 ? .seconds(1) / fps : .zero }

    private static func longer(_ least: Duration, _ frames: Double, _ frame: Duration) -> Duration {
        max(least, usable(frame) * frames)
    }

    private static func usable(_ frame: Duration) -> Duration { max(.zero, frame) }
}
