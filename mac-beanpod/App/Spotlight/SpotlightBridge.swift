import Foundation
import Observation
import Spotlight

/// 设置 → 连接 → 在系统搜索中显示 (features.md X36): beanpod's recordings in Spotlight, with the
/// same entries as the iPhone (`SpotlightContent`). On unless turned off; the index stays on this
/// Mac and nothing here uses the network.
@MainActor
@Observable
final class SpotlightBridge {
    private static let enabledKey = "spotlightEnabled"

    private(set) var enabled = UserDefaults.standard.object(forKey: SpotlightBridge.enabledKey) as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }

    @ObservationIgnored private weak var store: BeanStore?
    @ObservationIgnored private var indexer: SpotlightIndexer?
    @ObservationIgnored private var task: Task<Void, Never>?

    func attach(_ store: BeanStore) {
        self.store = store
        guard !BeanStore.demo else { return }
        if enabled { refresh() }
    }

    /// beanpod saved its library: the index follows a moment later.
    func libraryChanged() {
        guard enabled, store != nil else { return }
        refresh()
    }

    func setEnabled(_ on: Bool) {
        enabled = on
        if on {
            refresh()
            return
        }
        let running = task
        running?.cancel()
        task = nil
        guard let indexer = currentIndexer() else { return }
        Task { [weak self] in
            await running?.value
            do {
                try await indexer.removeAll()
            } catch {
                self?.store?.addLog("清空系统搜索索引失败：\(error)")
            }
        }
    }

    private func currentIndexer() -> SpotlightIndexer? {
        if let indexer { return indexer }
        guard let store else { return nil }
        let made = SpotlightIndexer(stateURL: store.folder.appendingPathComponent("spotlight.json"))
        indexer = made
        return made
    }

    private func refresh() {
        guard let indexer = currentIndexer() else { return }
        let previous = task
        previous?.cancel()
        task = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, let store = self.store else { return }
            await previous?.value
            // With the lock on (X37), names and dates only.
            let titlesOnly = store.lock.enabled
            let feed = store.recordings.filter { $0.downloaded && !$0.isDictation }.map { Self.entry($0, titlesOnly: titlesOnly) }
            do {
                _ = try await Task.detached { try await indexer.update(feed) }.value
            } catch {
                store.addLog("更新系统搜索索引失败：\(error)")
            }
        }
    }

    nonisolated static func entry(_ r: Recording, titlesOnly: Bool = false) -> SpotlightRecording {
        if titlesOnly {
            return SpotlightRecording(id: String(r.id), title: r.displayTitle, startedAt: r.date ?? .distantPast,
                                      durationSeconds: r.duration > 0 ? r.duration : nil)
        }
        var lines: [String] = r.sections.flatMap { [$0.heading] + $0.allLines }
        lines += r.todos.map(\.text)
        lines += r.outline.flatMap { [$0.title] + $0.points }
        var spoken = r.segments.map { SpotlightRecording.Line(startMs: Int(($0.start * 1000).rounded()), text: $0.clean ?? $0.text) }
        if spoken.isEmpty, let text = r.transcript, !text.isEmpty { spoken = [SpotlightRecording.Line(startMs: 0, text: text)] }
        return SpotlightRecording(id: String(r.id), title: r.displayTitle, startedAt: r.date ?? .distantPast,
                                  durationSeconds: r.duration > 0 ? r.duration : nil, synopsis: r.summary,
                                  summaryLines: lines, keywords: r.tags + r.people, lines: spoken)
    }
}
