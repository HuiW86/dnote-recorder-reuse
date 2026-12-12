#if canImport(CoreSpotlight)
import CoreSpotlight
import Foundation
import UniformTypeIdentifiers

/// Keeps the system index in step with the library (features.md X36). Remembers a digest per
/// recording in a small JSON file, so after a change only the recordings that changed are
/// written again, and the ones gone (deleted, or moved to 最近删除) are removed.
///
/// On this device only: the index is the system's, and nothing here uses the network.
///
/// Not an actor: CoreSpotlight's items are not `Sendable`, so they are made and handed over in
/// the same (nonisolated) call. Callers run one `update` or `removeAll` at a time.
public final class SpotlightIndexer: @unchecked Sendable {
    private let index: CSSearchableIndex
    private let stateURL: URL
    private var digests: [String: String]

    public init(stateURL: URL, indexName: String = "recordings") {
        #if os(iOS)
        // Readable once the phone was unlocked after a restart, so syncing in the background
        // can still update it.
        index = CSSearchableIndex(name: indexName, protectionClass: .completeUntilFirstUserAuthentication)
        #else
        index = CSSearchableIndex(name: indexName)
        #endif
        self.stateURL = stateURL
        digests = (try? Data(contentsOf: stateURL)).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) } ?? [:]
    }

    /// Makes the index hold exactly `recordings`. Returns how many were written and removed.
    @discardableResult
    public func update(_ recordings: [SpotlightRecording]) async throws -> (written: Int, removed: Int) {
        let current = Dictionary(recordings.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let gone = digests.keys.filter { current[$0] == nil }
        if !gone.isEmpty {
            try await index.deleteSearchableItems(withDomainIdentifiers: gone)
            gone.forEach { digests[$0] = nil }
            save()
        }
        var written = 0
        var batch: [CSSearchableItem] = []
        var batchIDs: [String: String] = [:]
        for r in recordings {
            let digest = SpotlightContent.digest(r)
            guard digests[r.id] != digest else { continue }
            // Passages from an older transcript would linger: the recording's items go first.
            if digests[r.id] != nil { try await index.deleteSearchableItems(withDomainIdentifiers: [r.id]) }
            batch += SpotlightContent.entries(for: r).map(Self.item)
            batchIDs[r.id] = digest
            written += 1
            if batch.count >= 400 {
                try await flush(&batch, &batchIDs)
            }
        }
        try await flush(&batch, &batchIDs)
        return (written, gone.count)
    }

    /// Turning the setting off: nothing of the library stays in the system index.
    public func removeAll() async throws {
        try await index.deleteAllSearchableItems()
        digests = [:]
        save()
    }

    private func flush(_ batch: inout [CSSearchableItem], _ ids: inout [String: String]) async throws {
        guard !batch.isEmpty else { return }
        try await index.indexSearchableItems(batch)
        for (id, digest) in ids { digests[id] = digest }
        save()
        batch = []
        ids = [:]
    }

    private func save() {
        guard let data = try? JSONEncoder().encode(digests) else { return }
        try? data.write(to: stateURL, options: .atomic)
    }

    static func item(_ e: SpotlightEntry) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: e.startMs == nil ? .audio : .text)
        attributes.title = e.title
        attributes.displayName = e.title
        attributes.contentDescription = e.summary
        attributes.textContent = e.text
        attributes.keywords = e.keywords
        attributes.contentCreationDate = e.date
        attributes.duration = e.durationSeconds.map { NSNumber(value: $0) }
        let item = CSSearchableItem(uniqueIdentifier: e.identifier, domainIdentifier: e.domain, attributeSet: attributes)
        // Kept until the library says otherwise, not the system's default month.
        item.expirationDate = .distantFuture
        return item
    }
}
#endif
