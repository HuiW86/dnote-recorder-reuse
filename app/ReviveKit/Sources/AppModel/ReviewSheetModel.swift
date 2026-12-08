import Foundation
import Glossary
import Observation

/// The sheet for one review item (X23 PR E2, prd.md §5.16, T-M2-57/58), on the iPhone and the
/// Mac: the item in context, 「听原声」, the spellings to pick, the other places with the same
/// text and their ticks, and 「记住这个词」. The decisions go through `RecordingDetailModel`,
/// which writes them (E1); this holds only what the sheet shows and the user's choices so far.
@MainActor
@Observable
public final class ReviewSheetModel: Identifiable {
    public nonisolated let id: UUID
    public let detail: RecordingDetailModel
    /// The item as stored now; nil once it is gone.
    public private(set) var flag: ReviewFlag?
    public private(set) var snippet: ReviewSnippet?
    /// Other places with the same text (prd.md §5.16), each with whether it is ticked.
    public private(set) var places: [ReviewPlace] = []
    public var ticked: [Bool] = []
    /// 「改成其他写法」.
    public var customSpelling = ""
    /// 「记住这个词，以后转写时优先识别」: on by default (prd.md §5.16 写回词库).
    public var remember = true

    public init(flag: ReviewFlag, detail: RecordingDetailModel) {
        id = flag.id
        self.detail = detail
        reload()
    }

    /// Reads the item, its context and the other places again.
    public func reload() {
        detail.reloadReviewFlags()
        flag = detail.reviewFlag(id: id)
        guard let flag else {
            snippet = nil
            places = []
            ticked = []
            return
        }
        snippet = detail.reviewSnippet(for: flag)
        places = flag.status == .open ? detail.reviewPlaces(for: flag) : []
        ticked = places.map(\.isSelectedByDefault)
    }

    public var title: String { flag.map { ReviewText.title(for: $0) } ?? "核对" }

    /// The text changed since the item was made: nothing can be changed through it.
    public var isStale: Bool { flag?.status == .stale }

    /// Decided (or gone): the sheet closes.
    public var isClosed: Bool {
        guard let flag else { return true }
        return flag.status != .open && flag.status != .stale
    }

    public var candidates: [String] { flag.map { ReviewText.candidates(for: $0) } ?? [] }

    /// 「听原声」 only for an item with a time in a recording with audio (T-M2-57).
    public var canListen: Bool { flag.map { detail.canPlaySnippet($0) } ?? false }
    public var isListening: Bool { flag.map { detail.isPlayingSnippet(of: $0) } ?? false }
    public var listenTitle: String { isListening ? ReviewText.stopListening : ReviewText.listen }

    public func toggleListening() {
        guard let flag else { return }
        if isListening { detail.stopSnippet() } else { detail.playSnippet(for: flag) }
    }

    public var placesTitle: String { ReviewText.places(count: places.count) }

    /// The trimmed custom spelling, nil when empty or the same as the text there.
    public var customChoice: String? {
        let trimmed = customSpelling.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let flag, !sameScalars(trimmed, flag.text) else { return nil }
        return trimmed
    }

    /// 「采用「…」」: writes `spelling` at this item's place and the ticked places only.
    public func accept(_ spelling: String) {
        guard let flag, flag.status == .open else { return }
        let chosen = zip(places, ticked).filter(\.1).map(\.0)
        detail.acceptReview(flag, spelling: spelling, alsoAt: chosen, writeBack: remember)
        reload()
    }

    /// 「原词无误」.
    public func keep() {
        guard let flag, flag.status == .open else { return }
        detail.keepReview(flag, writeBack: remember)
        reload()
    }

    /// 「这次不管」.
    public func dismiss() {
        guard let flag, flag.status == .open else { return }
        detail.dismissReview(flag)
        reload()
    }

    /// Leaving the sheet stops its snippet.
    public func close() {
        if isListening { detail.stopSnippet() }
    }
}
