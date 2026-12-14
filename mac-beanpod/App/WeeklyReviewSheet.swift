import AppKit
import SwiftUI

/// 每周回顾 on the Mac (闻笺 features.md X34), from 知识库's toolbar: a week at a time, a
/// paragraph from the analysis model (kept per week), and the lists, each opening its recording.
struct WeeklyReviewSheet: View {
    @Environment(BeanStore.self) private var store
    @Environment(Navigator.self) private var nav
    @Environment(\.dismiss) private var dismiss
    @State private var anchor = Date()
    @State private var writing = false
    @AppStorage("weeklyReviews") private var stored: Data = Data()
    /// 外发软关卡 (X23): the week's recordings still have open review items.
    @State private var pending: PendingOutgoing?

    private struct PendingOutgoing: Identifiable {
        let id = UUID()
        let gate: BulkReviewGate
        let run: () -> Void
    }

    private var week: DateInterval { WeeklyDigest.week(containing: anchor) }
    private var digest: WeeklyDigest { WeeklyDigest.make(week: week, from: store.knowledgeRecordings) }
    private var isThisWeek: Bool { week.contains(Date()) }
    private var paragraphs: [String: String] { (try? JSONDecoder().decode([String: String].self, from: stored)) ?? [:] }
    private var key: String { ISO8601DateFormatter().string(from: week.start) }

    var body: some View {
        let digest = digest
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Button { anchor = week.start.addingTimeInterval(-86_400) } label: { Image(systemName: "chevron.left") }
                    .help("上一周")
                VStack(alignment: .leading, spacing: 2) {
                    Text(isThisWeek ? String(localized: "本周回顾") : "每周回顾 \(digest.range())").font(.title2.bold())
                    Text(digest.countLine).foregroundStyle(.secondary)
                }
                Button { anchor = week.end.addingTimeInterval(3600) } label: { Image(systemName: "chevron.right") }
                    .disabled(isThisWeek).help("下一周")
                Spacer()
                MeetingDocumentMenu(label: String(localized: "导出"), title: "每周回顾 \(digest.range())",
                                    text: { digest.text(paragraph: paragraphs[key], markdown: false) },
                                    gate: { outgoing(.export, digest, $0) })
                    .fixedSize()
                Button("拷贝 Markdown") {
                    outgoing(.copy, digest) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(digest.text(paragraph: paragraphs[key], markdown: true), forType: .string)
                        store.toast("doc.on.doc", String(localized: "已拷贝"))
                    }
                }
                .disabled(digest.recordings.isEmpty)
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !digest.recordings.isEmpty { paragraphBox(digest) }
                    group("录了什么") {
                        if digest.recordings.isEmpty { Text("这周还没有录音。").foregroundStyle(.secondary) }
                        ForEach(digest.recordings, id: \.self) { id in
                            row(id, title: digest.titles[id] ?? "", detail: digest.abstracts[id])
                        }
                    }
                    if !digest.decisions.isEmpty {
                        group("做了哪些决定") {
                            ForEach(digest.decisions) { row($0.recordingID, title: $0.text, detail: "来自「\($0.source)」") }
                        }
                    }
                    if !digest.openTodos.isEmpty {
                        group("还没完成的待办") {
                            ForEach(digest.openTodos) { row($0.recordingID, title: "☐ " + $0.text, detail: "来自「\($0.source)」") }
                        }
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(minWidth: 620, minHeight: 560)
        .alert(pending?.gate.gate.title ?? "", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
               presenting: pending) { pending in
            Button(pending.gate.gate.reviewButton) {
                guard let first = store.recording(pending.gate.first) else { return }
                nav.open(first)
                dismiss()
            }
            Button(pending.gate.gate.proceedButton) { pending.run() }
            Button("取消", role: .cancel) {}
        } message: { pending in
            Text(ReviewGate.message + String(localized: "分布在 \(pending.gate.recordings) 条录音里。"))
        }
    }

    /// 外发软关卡 (X23): the week's text waits while its recordings have open review items;
    /// 「核对后再导出」 opens the first of them, 「直接导出」 goes ahead.
    private func outgoing(_ kind: OutgoingKind, _ digest: WeeklyDigest, _ run: @escaping () -> Void) {
        let week = store.recordings.filter { digest.recordings.contains($0.id) }
        if let gate = BulkReviewGate.make(week, kind: kind) { pending = PendingOutgoing(gate: gate, run: run) } else { run() }
    }

    @ViewBuilder private func paragraphBox(_ digest: WeeklyDigest) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let text = paragraphs[key] { Text(text).textSelection(.enabled) }
            HStack {
                if store.analysisAvailable {
                    Button(paragraphs[key] == nil ? "用 AI 写一段回顾" : "重新写", systemImage: "sparkles") { write(digest) }
                        .disabled(writing)
                    if writing { ProgressView().controlSize(.small) }
                } else {
                    Text("设置分析模型后可以写一段回顾文字，下面的清单不需要模型。").foregroundStyle(.secondary)
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(radius: Theme.Radius.panel)
    }

    private func group<Content: View>(_ title: LocalizedStringKey, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content()
        }
    }

    private func row(_ id: UInt32, title: String, detail: String?) -> some View {
        Button {
            guard let r = store.recordings.first(where: { $0.id == id }) else { return }
            nav.open(r)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).lineLimit(2)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10).padding(.vertical, 6)
            .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .help("打开这条录音")
    }

    private func write(_ digest: WeeklyDigest) {
        writing = true
        let material = digest.material
        let weekKey = key
        Task {
            defer { writing = false }
            do {
                let text = try await store.writeWeeklyParagraph(material)
                guard !text.isEmpty else { return }
                var all = paragraphs
                all[weekKey] = text
                stored = (try? JSONEncoder().encode(all)) ?? stored
            } catch {
                store.notice = error.localizedDescription
            }
        }
    }
}
