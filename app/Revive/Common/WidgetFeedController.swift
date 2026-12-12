import AppModel
import Library
import Observation
import WidgetFeed
import WidgetKit

/// The newest recordings, observed so the snapshot follows them. At file scope: the
/// Observable macro's extension cannot reach a private nested class.
@MainActor @Observable
private final class WidgetRecents {
    var list: [WidgetSnapshot.Recent] = []
}

/// Keeps the home-screen and lock-screen widgets' snapshot (features.md X35) in step with the
/// app: the current card, the newest recordings and the open to-dos. Writes only when something
/// changed, then asks WidgetKit to reload. Local only: no network, and the widgets never reach
/// the card themselves.
@MainActor
final class WidgetFeedController {
    /// What the snapshot is made of, read with Observation tracking.
    struct Input: Equatable {
        var card: WidgetSnapshot.CardNow?
        var openTodos: Int
        var locked: Bool
    }

    private let store = WidgetSnapshotStore.shared()
    private let recents = WidgetRecents()
    private var observation: LibraryObservation?
    private var read: (@MainActor () -> Input)?

    /// Follows `read` and the library; set again only to change the reading.
    func follow(library: RecordingLibrary?, _ read: @escaping @MainActor () -> Input) {
        guard store != nil else { return }
        let following = self.read != nil
        self.read = read
        if observation == nil, let library {
            observation = library.observeRecordings(onError: { _ in }, onChange: { [recents] in
                recents.list = WidgetFeedPlan.recents($0)
            })
        }
        if !following { track() }
    }

    private func track() {
        guard let read else { return }
        let (input, recent) = withObservationTracking { (read(), recents.list) } onChange: {
            Task { @MainActor [weak self] in self?.track() }
        }
        write(input, recent: recent)
    }

    private func write(_ input: Input, recent: [WidgetSnapshot.Recent]) {
        guard let store else { return }
        let snapshot = WidgetSnapshot.make(card: input.card, recent: recent, openTodos: input.openTodos,
                                           locked: input.locked, previous: store.read(), now: Date())
        if (try? store.write(snapshot)) == true {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }
}
