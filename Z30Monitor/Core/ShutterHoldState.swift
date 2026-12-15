import Foundation

/// One press of the app's shutter control, from finger-down until its run ends.
///
/// Port of OpenCine `StillShutterHold` (Kotlin twin `StillShutterHold.kt`, driven by OpenZCine's
/// `StillCaptureController`). A tap takes exactly one frame in every drive mode, so the first
/// release of a press is always a plain single-frame release that a finger-up never cancels or
/// terminates. Only while the finger stays down in a continuous drive does the press chain burst
/// runs: those open the remote-mode bracket (`ChangeCameraMode [1]` + `BurstNumber 65535`) and a
/// finger-up terminates the run in flight — frames already taken are kept.
public struct ShutterHoldState: Equatable, Sendable {
    /// What the next release of this press is.
    public enum Release: Equatable, Sendable {
        /// The press's first release: one frame, outside the burst bracket.
        case singleFrame
        /// A chained release while the finger stays down, inside the burst bracket.
        case burstRun
    }

    /// What a finger-up asks the caller to do.
    public enum FingerUp: Equatable, Sendable {
        /// Let the release in flight (or still queued) finish on its own.
        case letReleaseFinish
        /// Stop the burst: drop a chained release not sent yet, or terminate the one in flight.
        case endBurst
    }

    /// Chained burst runs one press may add; backstops a finger-up the system swallowed.
    public static let maximumBurstRuns = 30

    /// Whether the body's drive mode keeps firing while the shutter is held.
    public let continuousDrive: Bool
    /// Whether the finger is still on the control.
    public private(set) var isHeld = true
    /// Burst runs chained after the first release.
    public private(set) var burstRuns = 0

    /// Starts a press (finger-down).
    public init(continuousDrive: Bool) {
        self.continuousDrive = continuousDrive
    }

    /// The kind of the release to send next.
    public var nextRelease: Release { burstRuns == 0 ? .singleFrame : .burstRun }

    /// Finger-up. Only a press that already chained a burst run has anything to end.
    public mutating func fingerUp() -> FingerUp {
        guard isHeld else { return .letReleaseFinish }
        isHeld = false
        return burstRuns > 0 ? .endBurst : .letReleaseFinish
    }

    /// A release completed. True when the press chains a burst run next.
    public mutating func releaseCompleted() -> Bool {
        guard continuousDrive, isHeld, burstRuns < Self.maximumBurstRuns else { return false }
        burstRuns += 1
        return true
    }
}
