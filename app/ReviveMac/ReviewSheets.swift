import AppKit
import AppModel
import Glossary
import SwiftUI

// 术语与人名核对 on the Mac (X23 PR E2, prd.md §5.16): the same marks, bar, sheet and list as the
// iPhone's P06, in the Mac's system styling. The rules and words are `AppModel`'s, shared.

/// The yellow of the system's find highlight, softened: the Mac views have no Theme, and no
/// colour literals either (scripts/check-theme.sh).
enum MacReviewStyle {
    static let wash = Color(nsColor: .findHighlightColor).opacity(0.35)
    static let line = Color.orange
}

/// Marks the open items in a line or field; outside a button the mark is also a link that opens
/// its item (`ReviewLink`, handled by the pane's `openURL`).
struct MacReviewHighlighter {
    var flags: [ReviewFlag] = []

    func callAsFunction(_ text: String, _ unit: ReviewUnit, rendered: AttributedString? = nil,
                        links: Bool = true) -> AttributedString {
        var string = rendered ?? AttributedString(text)
        let marks = ReviewMarks.marks(in: unit, text: text, flags: flags)
        for found in ReviewMarks.ranges(of: marks, in: string) {
            string[found.range].backgroundColor = MacReviewStyle.wash
            string[found.range].underlineStyle = Text.LineStyle(pattern: .solid, color: MacReviewStyle.line)
            if links {
                string[found.range].link = ReviewLink.url(for: found.mark.flagId)
                string[found.range].foregroundColor = .primary
            }
        }
        return string
    }

    func flags(in unit: ReviewUnit) -> [ReviewFlag] {
        flags.filter { $0.status == .open && $0.location.unit == unit }
    }
}

extension EnvironmentValues {
    @Entry var macReviewHighlighter = MacReviewHighlighter()
}

private func snippetText(_ snippet: ReviewSnippet) -> AttributedString {
    var marked = AttributedString(snippet.text)
    marked.backgroundColor = MacReviewStyle.wash
    marked.underlineStyle = Text.LineStyle(pattern: .solid, color: MacReviewStyle.line)
    return AttributedString(snippet.before) + marked + AttributedString(snippet.after)
}

/// 「有 N 处人名或术语待核对」 with 「去核对」.
struct MacReviewBanner: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble.fill").foregroundStyle(MacReviewStyle.line)
                .accessibilityHidden(true)
            Text(ReviewText.banner(count: count))
            Spacer()
            Button(ReviewText.bannerAction, action: open)
        }
        .padding(10)
        .background(MacReviewStyle.wash, in: .rect(cornerRadius: 8))
    }
}

/// 「核对「李斌」」 buttons under a transcript line.
struct MacReviewChips: View {
    let flags: [ReviewFlag]
    let open: (ReviewFlag) -> Void

    var body: some View {
        HStack(spacing: 6) {
            ForEach(flags) { flag in
                Button("核对「\(flag.text)」") { open(flag) }
                    .controlSize(.small)
            }
        }
    }
}

/// What the review list was opened for: browsing, or an export waiting on it (外发软关卡).
struct MacReviewRequest: Identifiable {
    let id = UUID()
    var kind: OutgoingKind?
    var run: (() -> Void)?
}

/// One item: context, 「听原声」, spellings, other places, 「原词无误」, 「这次不管」.
struct MacReviewSheet: View {
    @Bindable var model: ReviewSheetModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.title).font(.headline).padding([.horizontal, .top], 16)
            Form {
                Section {
                    if let snippet = model.snippet {
                        Text(snippetText(snippet)).fixedSize(horizontal: false, vertical: true)
                        Text(snippet.location).font(.caption).foregroundStyle(.secondary)
                    } else if let flag = model.flag {
                        Text(flag.text)
                    }
                    // T-M2-57: not for a recording without audio, nor a name only in the summary.
                    if model.canListen {
                        Button(model.listenTitle) { model.toggleListening() }
                    }
                }
                if model.isStale {
                    Section {
                        Label(ReviewText.stale, systemImage: "exclamationmark.triangle")
                    }
                } else {
                    if !model.candidates.isEmpty {
                        Section {
                            ForEach(model.candidates, id: \.self) { candidate in
                                Button(ReviewText.accept(candidate)) { model.accept(candidate) }
                            }
                        }
                    }
                    Section {
                        HStack {
                            TextField(ReviewText.customPlaceholder, text: $model.customSpelling)
                                .onSubmit { if let spelling = model.customChoice { model.accept(spelling) } }
                            Button(ReviewText.customAccept) {
                                if let spelling = model.customChoice { model.accept(spelling) }
                            }
                            .disabled(model.customChoice == nil)
                        }
                        Toggle(ReviewText.remember, isOn: $model.remember)
                    }
                    if !model.places.isEmpty {
                        Section {
                            ForEach(Array(model.places.enumerated()), id: \.offset) { index, place in
                                Toggle(isOn: tick(index)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(snippetText(ReviewSnippet(before: place.before, text: place.pointer.text,
                                                                       after: place.after, location: "")))
                                        Text(ReviewText.location(of: place.pointer))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } header: {
                            Text(model.placesTitle)
                        } footer: {
                            Text(ReviewText.placesNote).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                if let toast = model.detail.toast {
                    Text(toast.text).font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                if !model.isStale {
                    Button(ReviewText.keep) { model.keep() }
                    Button(ReviewText.dismiss) { model.dismiss() }
                }
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            .padding(16)
        }
        .frame(minWidth: 480, minHeight: 440)
        .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
        .onDisappear { model.close() }
    }

    private func tick(_ index: Int) -> Binding<Bool> {
        Binding(get: { model.ticked.indices.contains(index) && model.ticked[index] },
                set: { if model.ticked.indices.contains(index) { model.ticked[index] = $0 } })
    }
}

/// 待核清单, also the 外发软关卡 before an export (T-M2-57); browsing it also lists the automatic
/// changes with 「撤销」.
struct MacReviewListSheet: View {
    @Bindable var model: RecordingDetailModel
    let request: MacReviewRequest
    let proceed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing: ReviewSheetModel?

    private var gate: ReviewGate? {
        request.kind.flatMap { ReviewGate(kind: $0, openCount: model.openReviewFlags.count) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(gate?.title ?? (request.kind == nil ? "核对人名和术语" : ReviewText.allDone)).font(.headline)
                if request.kind != nil {
                    Text(ReviewGate.message).foregroundStyle(.secondary)
                }
            }
            .padding([.horizontal, .top], 16)
            Form {
                Section(ReviewText.listTitle) {
                    if model.openReviewFlags.isEmpty {
                        Label(ReviewText.allDone, systemImage: "checkmark.circle")
                    }
                    ForEach(model.openReviewFlags) { flag in
                        HStack(alignment: .firstTextBaseline) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(flag.text).fontWeight(.semibold)
                                    Text(ReviewText.kind(of: flag)).font(.caption).foregroundStyle(.secondary)
                                }
                                if let snippet = model.reviewSnippet(for: flag) {
                                    Text(snippetText(snippet)).lineLimit(2)
                                    Text(snippet.location).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            Button("核对") { open(flag) }
                        }
                    }
                }
                if request.kind == nil, !model.automaticChanges.isEmpty {
                    Section {
                        ForEach(model.automaticChanges) { flag in
                            HStack {
                                Text("\(flag.original ?? "") → \(flag.text)")
                                Text(ReviewText.location(of: flag.pointer)).font(.caption).foregroundStyle(.secondary)
                                Spacer()
                                Button("撤销") { model.undoAutomaticChange(flag) }
                            }
                        }
                    } header: {
                        Text(ReviewText.automaticTitle)
                    } footer: {
                        Text(ReviewText.automaticNote).font(.caption).foregroundStyle(.secondary)
                    }
                }
                if let toast = model.toast {
                    Text(toast.text).font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                if let kind = request.kind {
                    Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                    if let gate {
                        Button(gate.proceedButton) { proceed() }
                        Button(gate.reviewButton) {
                            if let first = model.openReviewFlags.first { open(first) }
                        }
                        .keyboardShortcut(.defaultAction)
                    } else {
                        Button(ReviewGate.continueButton(for: kind)) { proceed() }
                            .keyboardShortcut(.defaultAction)
                    }
                } else {
                    Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            .padding(16)
        }
        .frame(minWidth: 520, minHeight: 460)
        .sheet(item: $reviewing, onDismiss: { model.reloadReviewFlags() }) { sheet in
            MacReviewSheet(model: sheet)
        }
        .onAppear { model.reloadReviewFlags() }
    }

    private func open(_ flag: ReviewFlag) {
        reviewing = ReviewSheetModel(flag: flag, detail: model)
    }
}
