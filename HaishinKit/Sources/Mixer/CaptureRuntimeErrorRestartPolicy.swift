import Foundation

/// Bounds the capture session restarts that runtime errors trigger.
///
/// The capture session keeps its running intent when a start fails, and a failed start posts
/// another runtime error. Without a bound, an error that every start repeats would restart the
/// session without end. The first restart runs at once, as before; the next ones in a row wait
/// longer, and after ``maxRestarts`` the session waits for a quiet period or for the app.
struct CaptureRuntimeErrorRestartPolicy {
    /// Restarts in a row before the policy gives up until ``quietPeriod`` has passed.
    static let maxRestarts = 3
    /// Seconds without a restart after which the next runtime error counts as a new one.
    static let quietPeriod: TimeInterval = 30

    private(set) var restartsInARow = 0
    private var lastRestartAt: TimeInterval?

    /// The delay before the next restart, or nil when the restarts in a row are used up.
    /// Changes nothing: only ``recordRestart(now:)`` counts a restart, once it really runs.
    func nextRestartDelay(now: TimeInterval) -> TimeInterval? {
        let restarts = currentRestartsInARow(now: now)
        guard restarts < Self.maxRestarts else {
            return nil
        }
        // 0, 1, 2 seconds.
        return restarts == 0 ? 0 : TimeInterval(1 << (restarts - 1))
    }

    /// Counts a restart that runs now.
    mutating func recordRestart(now: TimeInterval) {
        restartsInARow = currentRestartsInARow(now: now) + 1
        lastRestartAt = now
    }

    private func currentRestartsInARow(now: TimeInterval) -> Int {
        if let lastRestartAt, now - lastRestartAt > Self.quietPeriod {
            return 0
        }
        return restartsInARow
    }
}
