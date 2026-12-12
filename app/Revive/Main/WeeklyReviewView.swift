import AppModel
import Library
import MeetingDocuments
import SwiftUI

/// 每周回顾 (features.md X34, product-spec.md): a week at a time from 总览; what was recorded,
/// decided and left to do, each opening its recording; a paragraph from the user's AI service;
/// Markdown, PDF and 提醒事项.
struct WeeklyReviewView: View {
    let env: AppEnvironment
    @State private var model: WeeklyReviewModel?

    var body: some View {
        Group {
            if let model {
                WeeklyReviewList(model: model)
            } else {
                ProgressView().paperPage()
            }
        }
        .navigationTitle("每周回顾")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if model == nil, let library = env.library {
                model = WeeklyReviewModel(library: library, assistant: env.assistantConfig)
            } else {
                model?.reload()
            }
        }
    }
}

private struct WeeklyReviewList: View {
    @Bindable var model: WeeklyReviewModel
    @State private var shareURL: URL?
    @State private var showsHandoff = false

    var body: some View {
        let review = model.review
        List {
            Section {
                HStack {
                    Button { model.previousWeek() } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("上一周")
                    Spacer()
                    VStack(spacing: 2) {
                        Text(model.isThisWeek ? "本周" : review.range()).font(.headline).foregroundStyle(Theme.ink)
                        Text(review.countLine).font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                    Spacer()
                    Button { model.nextWeek() } label: { Image(systemName: "chevron.right") }
                        .disabled(model.isThisWeek)
                        .accessibilityLabel("下一周")
                }
                .buttonStyle(.borderless)
            }
            .surfaceRows()

            if !review.items.isEmpty {
                Section {
                    if let paragraph = model.paragraph {
                        Text(paragraph).foregroundStyle(Theme.ink).textSelection(.enabled)
                    }
                    if model.isConfigured {
                        Button {
                            model.write()
                        } label: {
                            if model.isWriting {
                                HStack(spacing: 8) { ProgressView(); Text("正在写…") }
                            } else {
                                Label(model.paragraph == nil ? "用 AI 写一段回顾" : "重新写", systemImage: "sparkles")
                            }
                        }
                        .disabled(model.isWriting)
                    } else {
                        Text("在「设置 → AI 服务」里填上你的服务后，可以写一段回顾文字。下面的清单不需要 AI。")
                            .font(.subheadline)
                            .foregroundStyle(Theme.inkMuted)
                    }
                } header: {
                    Text("回顾").textCase(nil)
                } footer: {
                    if model.isConfigured {
                        Text("写回顾时会把这周录音的名称、纪要摘要、决定和待办发给你在设置里填的 AI 服务；音频和文字稿不会发送。")
                    }
                }
                .surfaceRows()
            }

            Section {
                if review.items.isEmpty {
                    Text("这周还没有录音。").font(.subheadline).foregroundStyle(Theme.inkMuted)
                }
                ForEach(review.items) { item in
                    NavigationLink(value: Route.recordingSummary(item.recordingId)) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(item.title).font(.headline).foregroundStyle(Theme.ink)
                            if let abstract = item.abstract {
                                Text(abstract).font(.subheadline).foregroundStyle(Theme.ink).lineLimit(2)
                            }
                            Text(RecordingText.dateTime(item.startedAt)).font(.caption).foregroundStyle(Theme.inkMuted)
                                .monospacedDigit()
                        }
                    }
                }
            } header: {
                Text("录了什么").textCase(nil)
            }
            .surfaceRows()

            if !review.decisions.isEmpty {
                lines("做了哪些决定", review.decisions, symbol: "checkmark.seal")
            }
            if !review.openTodos.isEmpty {
                lines("还没完成的待办", review.openTodos, symbol: "circle")
            }
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        .toolbar {
            Menu {
                Button("Markdown", systemImage: "doc.plaintext") { share(markdown: true) }
                Button("PDF 文档", systemImage: "doc.richtext") { share(markdown: false) }
                if !review.openTodos.isEmpty {
                    Button("待办加到提醒事项", systemImage: "checklist") { showsHandoff = true }
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .disabled(review.items.isEmpty)
            .accessibilityLabel("分享")
        }
        .sheet(isPresented: Binding(get: { shareURL != nil }, set: { if !$0 { shareURL = nil } })) {
            if let shareURL { ShareSheet(url: shareURL).presentationDetents([.medium, .large]) }
        }
        .sheet(isPresented: $showsHandoff) {
            TodoHandoffSheet(reminders: review.reminderDrafts(), events: [],
                             done: review.openTodos.map { _ in false }) { text in
                model.toast = Toast(text)
            }
        }
        .toast($model.toast)
    }

    private func lines(_ title: String, _ lines: [WeeklyReview.Line], symbol: String) -> some View {
        Section {
            ForEach(lines) { line in
                NavigationLink(value: Route.recordingSummary(line.recordingId)) {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(line.text, systemImage: symbol).foregroundStyle(Theme.ink)
                        Text("来自「\(line.source)」").font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
            }
        } header: {
            Text(title).textCase(nil)
        }
        .surfaceRows()
    }

    /// Writes the review to a file named after the week and shares it.
    private func share(markdown: Bool) {
        let name = "每周回顾 \(model.review.range())"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(name + (markdown ? ".md" : ".pdf"))
        let text = model.markdown
        let data = markdown ? Data(text.utf8) : MeetingPDF.pdf(title: name, body: text)
        do {
            try data.write(to: url, options: .atomic)
            shareURL = url
        } catch {
            model.toast = Toast("没导出成，请重试")
        }
    }
}
