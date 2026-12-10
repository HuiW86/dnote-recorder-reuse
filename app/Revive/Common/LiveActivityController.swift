import ActivityKit
import LiveStatus
import Observation

/// Starts, updates and ends the one Live Activity (features.md X25) from what the app is doing.
/// Updates are local (`pushType: nil`): no push service, no network. When the user turned Live
/// Activities off in Settings, or iOS refuses one (it only starts while the app is in front),
/// nothing happens and the app works as before.
@MainActor
final class LiveActivityController {
    private var activity: Activity<RecordingActivityAttributes>?
    private var last: LiveActivityState?
    private var read: (@MainActor @Sendable () -> LiveActivityState?)?

    /// Follows `read` with Observation: it is evaluated again whenever something it read
    /// changes, also while the app runs in the background (Bluetooth or audio).
    func follow(_ read: @escaping @MainActor @Sendable () -> LiveActivityState?) {
        // Already following: only the reading changes, so registrations do not pile up.
        let following = self.read != nil
        self.read = read
        if !following { track() }
    }

    private func track() {
        guard let read else { return }
        let state = withObservationTracking { read() } onChange: {
            Task { @MainActor [weak self] in self?.track() }
        }
        apply(state)
    }

    private func apply(_ state: LiveActivityState?) {
        if let state {
            guard state != last else { return }
            if let activity {
                last = state
                let box = ActivityBox(activity)
                Task.detached { await box.activity.update(ActivityContent(state: state, staleDate: nil)) }
            } else if ActivityAuthorizationInfo().areActivitiesEnabled {
                activity = try? Activity.request(attributes: RecordingActivityAttributes(),
                                                 content: ActivityContent(state: state, staleDate: nil),
                                                 pushType: nil)
                last = activity == nil ? nil : state
            }
        } else if let activity, let last {
            let final = ActivityPlan.finished(after: last)
            self.activity = nil
            self.last = nil
            let box = ActivityBox(activity)
            Task.detached {
                await box.activity.end(ActivityContent(state: final, staleDate: nil),
                                       dismissalPolicy: .after(.now.addingTimeInterval(ActivityPlan.finishedLinger)))
            }
        }
    }

    /// Activities left from a run the system ended (the app was killed) show stale work: gone.
    func endLeftovers() {
        for leftover in Activity<RecordingActivityAttributes>.activities where leftover.id != activity?.id {
            let box = ActivityBox(leftover)
            Task.detached { await box.activity.end(nil, dismissalPolicy: .immediate) }
        }
    }
}

/// ActivityKit's `Activity` may be used from any thread but is not marked `Sendable`; its
/// updates run off the main actor in a detached task.
private struct ActivityBox: @unchecked Sendable {
    let activity: Activity<RecordingActivityAttributes>
    init(_ activity: Activity<RecordingActivityAttributes>) { self.activity = activity }
}
