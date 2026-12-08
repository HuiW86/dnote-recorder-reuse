import AppKit
import Glossary
import SwiftUI

// 术语与人名核对 in mac-beanpod (X23 PR E3, prd.md §5.16, product-spec.md P06): the yellow marks,
// the bar at the top of a recording, the review list (also the 外发软关卡 before an export or a
// copy) and the sheet for one item with 「听原声（前后 3 秒）」. The same words and rules as the
// iPhone app and ReviveMac (ReviewScreens.swift); decisions go through `BeanStore` (Review.swift).

/// A soft amber wash under items waiting for a person, and an amber underline.
enum ReviewStyle {
    static let wash = Theme.amber.opacity(0.22)
    static let line = Theme.amber
}

/// Marks the open items in a line or field. Outside a button a mark is also a link that opens
/// its item (`ReviewLink`, handled by the page's `openURL`).
struct ReviewHighlighter {
    var flags: [ReviewFlag] = []

    func callAsFunction(_ stored: String, _ unit: ReviewUnit, rendered: AttributedString? = nil,
                        links: Bool = true) -> AttributedString {
        var string = rendered ?? AttributedString(stored)
        let marks = ReviewMarks.marks(in: unit, text: stored, flags: flags)
        for found in ReviewMarks.ranges(of: marks, in: string) {
            string[found.range].backgroundColor = ReviewStyle.wash
            string[found.range].underlineStyle = Text.LineStyle(pattern: .solid, color: ReviewStyle.line)
            if links { string[found.range].link = ReviewLink.url(for: found.mark.flagId) }
        }
        return string
    }

    func flags(in unit: ReviewUnit) -> [ReviewFlag] {
        flags.filter { $0.status == .open && $0.location.unit == unit }
    }
}

extension EnvironmentValues {
    /// The open items of the recording on screen, for the marks in its notes.
    @Entry var reviewHighlighter = ReviewHighlighter()
}

private func snippetText(_ snippet: ReviewSnippet) -> AttributedString {
    var marked = AttributedString(snippet.text)
    marked.backgroundColor = ReviewStyle.wash
    marked.underlineStyle = Text.LineStyle(pattern: .solid, color: ReviewStyle.line)
    return AttributedString(snippet.before) + marked + AttributedString(snippet.after)
}

/// 「有 N 处人名或术语待核对」 with 「去核对」, at the top of a recording.
struct ReviewBanner: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(ReviewStyle.line)
                .accessibilityHidden(true)
            Text(ReviewText.banner(count: count)).foregroundStyle(Theme.warm800)
            Spacer()
            Button(ReviewText.bannerAction, action: open).buttonStyle(.borderedProminent).tint(Theme.amber)
        }
        .font(.callout)
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(ReviewStyle.wash, in: .rect(cornerRadius: Theme.Radius.card))
    }
}

/// 「核对「李斌」」 buttons under a transcript line (a click on the line itself still plays it).
struct ReviewChips: View {
    let flags: [ReviewFlag]
    let open: (UUID) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(flags) { flag in
                Button(ReviewText.chip(flag.text)) { open(flag.id) }
                    .buttonStyle(.bordered).controlSize(.small).tint(Theme.amber)
            }
        }
    }
}

/// What the review list was opened for: browsing, or an export or copy waiting on it.
struct ReviewRequest: Identifiable {
    let id = UUID()
    var kind: OutgoingKind?
    var run: (() -> Void)?
}

/// One item to open in `ReviewItemSheet`.
struct ReviewItemRef: Identifiable, Equatable {
    let id: UUID
}

/// 待核清单, also the 外发软关卡 before an export or a copy (T-M2-57). Browsing it also lists the
/// automatic changes with 「撤销」.
struct ReviewListSheet: View {
    @Environment(BeanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let recordingID: UInt32
    let request: ReviewRequest
    /// The export or copy goes ahead (after the sheet closes).
    let proceed: () -> Void
    @State private var reviewing: ReviewItemRef?

    private var recording: Recording? { store.recordings.first { $0.id == recordingID } }
    private var open: [ReviewFlag] { recording?.openReviewFlags ?? [] }
    private var gate: ReviewGate? { request.kind.flatMap { ReviewGate(kind: $0, openCount: open.count) } }

    var body: some View {
        let open = self.open
        let document = recording?.reviewDocument ?? ReviewDocument()
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(gate?.title ?? (request.kind == nil ? String(localized: "核对人名和术语") : ReviewText.allDone))
                    .font(.headline)
                if request.kind != nil { Text(ReviewGate.message).foregroundStyle(.secondary) }
            }
            .padding([.horizontal, .top], 16)
            Form {
                Section(ReviewText.listTitle) {
                    if open.isEmpty { Label(ReviewText.allDone, systemImage: "checkmark.circle") }
                    ForEach(open) { flag in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(flag.text).fontWeight(.semibold)
                                    Text(ReviewText.kind(of: flag)).font(.caption).foregroundStyle(.secondary)
                                }
                                if let snippet = ReviewSnippet.make(for: flag, in: document) {
                                    Text(snippetText(snippet)).lineLimit(2)
                                    Text(snippet.location).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button(String(localized: "核对")) { reviewing = ReviewItemRef(id: flag.id) }
                        }
                    }
                }
                let automatic = recording?.undoableReviewFlags ?? []
                if request.kind == nil, !automatic.isEmpty {
                    Section {
                        ForEach(automatic) { flag in
                            HStack {
                                Text("\(flag.original ?? "") → \(flag.text)")
                                Text(ReviewText.location(of: flag.pointer)).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button(ReviewText.undo) { undo(flag) }
                            }
                        }
                    } header: {
                        Text(ReviewText.automaticTitle)
                    } footer: {
                        Text(ReviewText.automaticNote).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                if request.kind != nil {
                    Button(String(localized: "取消")) { dismiss() }.keyboardShortcut(.cancelAction)
                    if let gate {
                        Button(gate.proceedButton) { proceed() }
                        Button(gate.reviewButton) {
                            if let first = open.first { reviewing = ReviewItemRef(id: first.id) }
                        }
                        .keyboardShortcut(.defaultAction)
                    } else if let kind = request.kind {
                        Button(kind == .export ? String(localized: "继续导出") : String(localized: "继续拷贝")) { proceed() }
                            .keyboardShortcut(.defaultAction)
                    }
                } else {
                    Button(String(localized: "完成")) { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 520, minHeight: 460)
        .sheet(item: $reviewing) { ref in
            ReviewItemSheet(recordingID: recordingID, flagID: ref.id)
        }
    }

    private func undo(_ flag: ReviewFlag) {
        let result = store.undoAutomaticChange(recordingID, flagId: flag.id)
        store.toastReview(result, done: ReviewText.undone(stoppedForcing: result.stoppedForcing))
    }
}

/// One item: context, 「听原声」, spellings, other places, 「原词无误」, 「这次不管」.
struct ReviewItemSheet: View {
    @Environment(BeanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let recordingID: UInt32
    let flagID: UUID
    @State private var customSpelling = ""
    /// 「记住这个词，以后转写时优先识别」: on by default (prd.md §5.16 写回词库).
    @State private var remember = true
    @State private var places: [ReviewPlace] = []
    @State private var ticked: [Bool] = []
    @State private var note: String?

    private var recording: Recording? { store.recordings.first { $0.id == recordingID } }
    /// The item as it stands now: stale when its text changed.
    private var flag: ReviewFlag? { recording?.currentReviewFlags.first { $0.id == flagID } }
    private var isStale: Bool { flag?.status == .stale }
    /// Decided (or gone): the sheet closes.
    private var isClosed: Bool { flag.map { $0.status != .open && $0.status != .stale } ?? true }

    var body: some View {
        let flag = self.flag
        VStack(alignment: .leading, spacing: 0) {
            Text(flag.map(ReviewText.title(for:)) ?? String(localized: "核对")).font(.headline).padding([.horizontal, .top], 16)
            Form {
                Section {
                    if let flag, let recording, let snippet = ReviewSnippet.make(for: flag, in: recording.reviewDocument) {
                        Text(snippetText(snippet)).fixedSize(horizontal: false, vertical: true)
                        Text(snippet.location).font(.caption).foregroundStyle(.secondary)
                    } else if let flag {
                        Text(flag.text)
                    }
                    // T-M2-57: not for a recording without audio, nor a name the transcript never says.
                    if let flag, store.snippetSpan(recordingID, flag) != nil {
                        let listening = store.isPlayingSnippet(flag)
                        Button(listening ? ReviewText.stopListening : ReviewText.listen,
                               systemImage: listening ? "stop.fill" : "play.fill") {
                            if listening { store.stopSnippet() } else { store.playSnippet(recordingID, flag) }
                        }
                    }
                }
                if isStale {
                    Section { Label(ReviewText.stale, systemImage: "exclamationmark.triangle") }
                } else if let flag {
                    let candidates = ReviewText.candidates(for: flag)
                    if !candidates.isEmpty {
                        Section {
                            ForEach(candidates, id: \.self) { candidate in
                                Button(ReviewText.accept(candidate)) { accept(candidate) }
                            }
                        }
                    }
                    Section {
                        HStack {
                            TextField(ReviewText.customPlaceholder, text: $customSpelling)
                                .onSubmit { if let spelling = ReviewText.customChoice(customSpelling, for: flag) { accept(spelling) } }
                            Button(ReviewText.customAccept) {
                                if let spelling = ReviewText.customChoice(customSpelling, for: flag) { accept(spelling) }
                            }
                            .disabled(ReviewText.customChoice(customSpelling, for: flag) == nil)
                        }
                        Toggle(ReviewText.remember, isOn: $remember)
                    }
                    if !places.isEmpty {
                        Section {
                            ForEach(Array(places.enumerated()), id: \.offset) { index, place in
                                Toggle(isOn: tick(index)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(snippetText(ReviewSnippet(before: place.before, text: place.pointer.text,
                                                                       after: place.after, location: "")))
                                        Text(ReviewText.location(of: place.pointer)).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } header: {
                            Text(ReviewText.places(count: places.count))
                        } footer: {
                            Text(ReviewText.placesNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let note { Text(note).font(.callout).foregroundStyle(.secondary) }
            }
            .formStyle(.grouped)
            HStack {
                if !isStale, flag != nil {
                    Button(ReviewText.keep) { keep() }
                    Button(ReviewText.dismiss) { decide(store.dismissReview(recordingID, flagId: flagID)) }
                }
                Spacer()
                Button(String(localized: "关闭")) { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(minWidth: 480, minHeight: 440)
        .onAppear(perform: loadPlaces)
        .onChange(of: isClosed) { _, closed in if closed { dismiss() } }
        // Leaving the sheet stops its snippet.
        .onDisappear { store.stopSnippet() }
    }

    private func loadPlaces() {
        guard let recording, let flag, flag.status == .open else {
            places = []
            ticked = []
            return
        }
        places = recording.reviewBook.places(for: flag.id, in: recording.reviewDocument)
        ticked = places.map(\.isSelectedByDefault)
    }

    private func tick(_ index: Int) -> Binding<Bool> {
        Binding(get: { ticked.indices.contains(index) && ticked[index] },
                set: { if ticked.indices.contains(index) { ticked[index] = $0 } })
    }

    /// 「采用「…」」: this item's place and the ticked places only.
    private func accept(_ spelling: String) {
        let chosen = zip(places, ticked).filter(\.1).map(\.0.pointer)
        decide(store.acceptReview(recordingID, flagId: flagID, spelling: spelling, alsoAt: chosen, remember: remember))
    }

    private func keep() {
        decide(store.keepReview(recordingID, flagId: flagID, remember: remember))
    }

    private func decide(_ result: BeanStore.ReviewResult) {
        switch result.status {
        case .done where result.notSaved:
            note = String(localized: "没能保存，文字没有改动。请再试一次。")
        case .done:
            if let error = result.glossaryError {
                store.toast("exclamationmark.triangle", String(localized: "已改好，但词库保存失败：\(error)"))
            }
            if result.skippedPlaces > 0 {
                store.toast("info.circle", String(localized: "有 \(result.skippedPlaces) 处文字已经改过，没有改动"))
            }
        case .stale:
            note = ReviewText.stale
            places = []
            ticked = []
        case .unavailable:
            dismiss()
        }
    }
}

extension BeanStore {
    /// The toast after a decision made outside the item sheet (撤销).
    func toastReview(_ result: ReviewResult, done: String) {
        switch result.status {
        case .done where result.notSaved:
            toast("exclamationmark.triangle", String(localized: "没能保存，文字没有改动。请再试一次。"))
        case .done:
            if let error = result.glossaryError {
                toast("exclamationmark.triangle", done + String(localized: "，但词库保存失败：\(error)"))
            } else {
                toast("arrow.uturn.backward.circle", done)
            }
        case .stale:
            toast("exclamationmark.triangle", ReviewText.stale)
        case .unavailable:
            break
        }
    }

    /// The toast after 「检查术语」.
    nonisolated static func termCheckText(_ outcome: TermCheckOutcome) -> String {
        guard outcome.requests > 0 else { return String(localized: "没有找到可能写错的术语或人名") }
        guard !outcome.outdated else { return String(localized: "检查期间文字稿有改动，没有保存结果，请再检查一次") }
        if outcome.applied == 0 && outcome.suggestions == 0 {
            return outcome.unreadReplies > 0 ? String(localized: "AI 的回复没能读懂，文字稿没有改动") : String(localized: "没有发现写错的术语或人名")
        }
        var parts: [String] = []
        if outcome.applied > 0 { parts.append(String(localized: "已自动改 \(outcome.applied) 处，可撤销")) }
        if outcome.suggestions > 0 { parts.append(String(localized: "\(outcome.suggestions) 处待核对")) }
        return parts.joined(separator: "，")
    }
}
