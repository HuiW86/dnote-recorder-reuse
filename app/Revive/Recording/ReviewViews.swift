import AppModel
import Glossary
import SwiftUI

// 术语与人名核对 on P06 (X23 PR E2, prd.md §5.16, product-spec.md P06): the yellow marks, the bar
// at the top, the sheet for one item and the list (also the 外发软关卡 before sharing).

/// Marks the open items in a line or field: a soft amber wash with an amber underline
/// (design-spec.md §2.1 `amberWash`, `amber`). Where the text is not inside a button, the mark is
/// also a link that opens its item (`ReviewLink`, handled by the page's `openURL`).
struct ReviewHighlighter {
    var flags: [ReviewFlag] = []

    /// `text` as stored, drawn as `rendered` (e.g. `RichText.attributed(text)`) when given.
    func callAsFunction(_ text: String, _ unit: ReviewUnit, rendered: AttributedString? = nil,
                        links: Bool = true) -> AttributedString {
        var string = rendered ?? AttributedString(text)
        let marks = ReviewMarks.marks(in: unit, text: text, flags: flags)
        for found in ReviewMarks.ranges(of: marks, in: string) {
            string[found.range].backgroundColor = Theme.amberWash
            string[found.range].underlineStyle = Text.LineStyle(pattern: .solid, color: Theme.amber)
            if links {
                string[found.range].link = ReviewLink.url(for: found.mark.flagId)
                string[found.range].foregroundColor = Theme.ink
            }
        }
        return string
    }

    func flags(in unit: ReviewUnit) -> [ReviewFlag] {
        flags.filter { $0.status == .open && $0.location.unit == unit }
    }
}

extension EnvironmentValues {
    /// The page's open review items, for the summary cards' marks.
    @Entry var reviewHighlighter = ReviewHighlighter()
}

/// 「有 N 处人名或术语待核对」 with 「去核对」, at the top of P06 while items are open.
struct ReviewBanner: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.bubble.fill")
                .foregroundStyle(Theme.amber)
                .accessibilityHidden(true)
            Text(ReviewText.banner(count: count))
                .font(.subheadline)
                .foregroundStyle(Theme.ink)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(ReviewText.bannerAction, action: open)
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Theme.amberWash, in: RoundedRectangle(cornerRadius: Theme.Radius.control))
        .accessibilityElement(children: .combine)
    }
}

/// 「核对「李斌」」 buttons under a transcript line with open items (the line itself plays).
struct ReviewChips: View {
    let flags: [ReviewFlag]
    let open: (ReviewFlag) -> Void

    var body: some View {
        FlowLayout(spacing: 6, lineSpacing: 6) {
            ForEach(flags) { flag in
                Button { open(flag) } label: {
                    Label("核对「\(flag.text)」", systemImage: flag.kind == .unverifiedName ? "person.fill.questionmark" : "questionmark.circle")
                        .font(.caption)
                        .foregroundStyle(Theme.ink)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Theme.amberWash, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
                        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.chip).strokeBorder(Theme.amber))
                }
                .buttonStyle(.borderless)
            }
        }
    }
}

/// The item in its context: the words around it, the item marked.
private func snippetText(_ snippet: ReviewSnippet) -> AttributedString {
    var marked = AttributedString(snippet.text)
    marked.backgroundColor = Theme.amberWash
    marked.underlineStyle = Text.LineStyle(pattern: .solid, color: Theme.amber)
    return AttributedString(snippet.before) + marked + AttributedString(snippet.after)
}

/// The sheet for one item: context, 「听原声」, spellings, the other places, 「原词无误」 and
/// 「这次不管」 (prd.md §5.16, T-M2-57/58). Closes once the item is decided.
struct ReviewSheet: View {
    @Bindable var model: ReviewSheetModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var typing: Bool

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let snippet = model.snippet {
                        Text(snippetText(snippet))
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(snippet.location).font(.caption).foregroundStyle(Theme.inkMuted)
                    } else if let flag = model.flag {
                        Text(flag.text).foregroundStyle(Theme.ink)
                    }
                    // T-M2-57: not for a recording without audio, nor a name only in the summary.
                    if model.canListen {
                        Button { model.toggleListening() } label: {
                            Label(model.listenTitle, systemImage: model.isListening ? "stop.fill" : "waveform")
                        }
                    }
                }
                .surfaceRows()

                if model.isStale {
                    Section {
                        Label(ReviewText.stale, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(Theme.ink)
                    }
                    .surfaceRows()
                } else {
                    if !model.candidates.isEmpty {
                        Section {
                            ForEach(model.candidates, id: \.self) { candidate in
                                Button(ReviewText.accept(candidate)) { model.accept(candidate) }
                            }
                        }
                        .surfaceRows()
                    }
                    Section {
                        HStack {
                            TextField(ReviewText.customPlaceholder, text: $model.customSpelling)
                                .focused($typing)
                                .submitLabel(.done)
                                .onSubmit { if let spelling = model.customChoice { model.accept(spelling) } }
                            Button(ReviewText.customAccept) {
                                if let spelling = model.customChoice { model.accept(spelling) }
                            }
                            .disabled(model.customChoice == nil)
                            .buttonStyle(.borderless)
                        }
                        Toggle(ReviewText.remember, isOn: $model.remember)
                    }
                    .surfaceRows()

                    if !model.places.isEmpty {
                        Section {
                            ForEach(Array(model.places.enumerated()), id: \.offset) { index, place in
                                Toggle(isOn: tick(index)) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(snippetText(ReviewSnippet(before: place.before, text: place.pointer.text,
                                                                       after: place.after, location: "")))
                                            .foregroundStyle(Theme.ink)
                                            .fixedSize(horizontal: false, vertical: true)
                                        Text(ReviewText.location(of: place.pointer))
                                            .font(.caption)
                                            .foregroundStyle(Theme.inkMuted)
                                    }
                                }
                            }
                        } header: {
                            Text(model.placesTitle)
                        } footer: {
                            Text(ReviewText.placesNote)
                        }
                        .surfaceRows()
                    }

                    Section {
                        Button(ReviewText.keep) { model.keep() }
                        Button(ReviewText.dismiss) { model.dismiss() }
                            .foregroundStyle(Theme.inkMuted)
                    }
                    .surfaceRows()
                }
            }
            .listStyle(.insetGrouped)
            .paperBackground()
            .navigationTitle(model.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .toast(Binding(get: { model.detail.toast }, set: { model.detail.toast = $0 }))
        .presentationDetents([.medium, .large])
        .onChange(of: model.isClosed) { _, closed in if closed { dismiss() } }
        .onDisappear { model.close() }
    }

    /// A tick that survives the list of places being read again under it.
    private func tick(_ index: Int) -> Binding<Bool> {
        Binding(get: { model.ticked.indices.contains(index) && model.ticked[index] },
                set: { if model.ticked.indices.contains(index) { model.ticked[index] = $0 } })
    }
}

/// What the review list was opened for.
struct ReviewListRequest: Identifiable {
    let id = UUID()
    /// Nil when opened from 「去核对」 or the menu; otherwise the export or copy waiting on it
    /// (外发软关卡).
    var kind: OutgoingKind?
    /// The export or copy, run once the list has closed (a share sheet cannot open over it).
    var run: (() -> Void)?
}

/// 待核清单: the open items, each opening its sheet. Before an export or copy (外发软关卡,
/// T-M2-57) it says why and offers 「核对后再导出」 / 「直接导出」; otherwise it also lists the
/// automatic changes with 「撤销」.
struct ReviewListSheet: View {
    @Bindable var model: RecordingDetailModel
    let request: ReviewListRequest
    /// The page runs the waiting export or copy after the sheet has gone.
    let proceed: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var reviewing: ReviewSheetModel?

    private var gate: ReviewGate? {
        request.kind.flatMap { ReviewGate(kind: $0, openCount: model.openReviewFlags.count) }
    }

    var body: some View {
        NavigationStack {
            List {
                if request.kind != nil {
                    Section {
                        Text(ReviewGate.message)
                            .font(.subheadline)
                            .foregroundStyle(Theme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .listRowBackground(Color.clear)
                }
                Section {
                    if model.openReviewFlags.isEmpty {
                        Label(ReviewText.allDone, systemImage: "checkmark.circle")
                            .foregroundStyle(Theme.ink)
                    }
                    ForEach(model.openReviewFlags) { flag in
                        Button { open(flag) } label: { row(flag) }
                    }
                } header: {
                    Text(ReviewText.listTitle)
                }
                .surfaceRows()
                if request.kind == nil, !model.automaticChanges.isEmpty {
                    Section {
                        ForEach(model.automaticChanges) { flag in
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(flag.original ?? "").strikethrough().foregroundStyle(Theme.inkMuted)
                                        Image(systemName: "arrow.right").font(.caption).foregroundStyle(Theme.inkMuted)
                                            .accessibilityHidden(true)
                                        Text(flag.text).foregroundStyle(Theme.ink)
                                    }
                                    Text(ReviewText.location(of: flag.pointer)).font(.caption).foregroundStyle(Theme.inkMuted)
                                }
                                .accessibilityElement(children: .ignore)
                                .accessibilityLabel("\(flag.original ?? "") 自动改成了 \(flag.text)，\(ReviewText.location(of: flag.pointer))")
                                Spacer(minLength: 8)
                                Button("撤销") { model.undoAutomaticChange(flag) }
                                    .buttonStyle(.borderless)
                            }
                        }
                    } header: {
                        Text(ReviewText.automaticTitle)
                    } footer: {
                        Text(ReviewText.automaticNote)
                    }
                    .surfaceRows()
                }
            }
            .listStyle(.insetGrouped)
            .paperBackground()
            .navigationTitle(gate?.title ?? (request.kind == nil ? "核对人名和术语" : ReviewText.allDone))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(request.kind == nil ? "完成" : "取消") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let kind = request.kind {
                    gateButtons(kind)
                }
            }
            .sheet(item: $reviewing, onDismiss: { model.reloadReviewFlags() }) { sheet in
                ReviewSheet(model: sheet)
            }
        }
        .toast($model.toast)
        .motion(Motion.standard, reduced: .instant, value: model.openReviewFlags.count)
        .onAppear { model.reloadReviewFlags() }
    }

    private func open(_ flag: ReviewFlag) {
        reviewing = ReviewSheetModel(flag: flag, detail: model)
    }

    private func row(_ flag: ReviewFlag) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(flag.text).font(.body.weight(.semibold)).foregroundStyle(Theme.ink)
                Text(ReviewText.kind(of: flag)).font(.caption).foregroundStyle(Theme.inkMuted)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(Theme.inkMuted)
                    .accessibilityHidden(true)
            }
            if let snippet = model.reviewSnippet(for: flag) {
                Text(snippetText(snippet)).font(.subheadline).foregroundStyle(Theme.ink).lineLimit(2)
                Text(snippet.location).font(.caption).foregroundStyle(Theme.inkMuted)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func gateButtons(_ kind: OutgoingKind) -> some View {
        VStack(spacing: 10) {
            if let gate {
                Button {
                    if let first = model.openReviewFlags.first { open(first) }
                } label: {
                    Text(gate.reviewButton).frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary)
                Button(gate.proceedButton) { proceed() }
                    .font(.subheadline)
            } else {
                // Every item decided: the export or copy can go on.
                Button {
                    proceed()
                } label: {
                    Text(ReviewGate.continueButton(for: kind)).frame(maxWidth: .infinity)
                }
                .buttonStyle(.primary)
            }
        }
        .padding(.horizontal, Theme.Space.page)
        .padding(.vertical, 12)
        .background(Theme.paper)
    }
}
