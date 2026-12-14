import AppKit
import Assistant
import SwiftUI
import UniformTypeIdentifiers

// 我的模板 on the Mac (features.md X26, #237): the settings tab, the editor, and the recording
// page's 「用模板重新整理」 items. Same wording and file format as the iPhone's P09 page
// (app/Revive/Settings/SummaryTemplatesView.swift, product-spec.md §P09).

/// Settings → 模板.
struct SummaryTemplatesPane: View {
    private let templates = MacSummaryTemplates.shared
    @State private var editing: SummaryTemplate?
    @State private var deleting: SummaryTemplate?
    @State private var message: String?

    var body: some View {
        PaneFrame {
            if templates.loadFailed {
                Label("模板文件读不出来，暂时不能修改。", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.amber)
            }
            SettingsGroup(String(localized: "默认模板"),
                          footer: String(localized: "整理纪要没有另外选模板时用它，录完自动整理也用它。选「自动判断场景」时，写了适用场合的模板也会参与判断。")) {
                SettingRow(icon: "star", title: String(localized: "默认模板")) {
                    Picker("默认模板", selection: Binding(get: { templates.defaultTemplate?.id },
                                                          set: { templates.setDefault($0) })) {
                        Text("自动判断场景").tag(UUID?.none)
                        ForEach(templates.templates) { template in
                            Text(template.name).tag(Optional(template.id))
                        }
                    }
                    .labelsHidden().fixedSize()
                    .disabled(templates.loadFailed || templates.templates.isEmpty)
                }
            }
            SettingsGroup(title: String(localized: "我的模板"),
                          footer: String(localized: "按自己的格式整理纪要：自己定栏目和要求，可以设为默认。只存在这台 Mac 上；模板文件可以和 iPhone 互相导入。")) {
                HStack(spacing: 6) {
                    Menu("导入或导出") {
                        Button("导入模板文件…") { importFile() }
                        Button("导出全部模板…") { exportFile() }.disabled(templates.templates.isEmpty)
                    }
                    .fixedSize()
                    Menu("新建模板") {
                        Button("从空白开始") { editing = templates.draft(from: nil) }
                        Section("复制内置场景") {
                            ForEach(RecordingScene.allCases) { scene in
                                Button(scene.displayName) { editing = templates.draft(from: scene) }
                            }
                        }
                    }
                    .fixedSize()
                    .disabled(templates.loadFailed || templates.templates.count >= SummaryTemplate.maxTemplates)
                }
                .controlSize(.small)
            } content: {
                if templates.templates.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("还没有自己的模板").font(.headline)
                        Text("从内置场景复制一份再改，或者从空白开始写。整理纪要时可以选它，也可以设为默认。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(templates.templates) { template in
                        TemplateRow(template: template, isDefault: templates.defaultTemplate?.id == template.id,
                                    edit: { editing = template }, delete: { deleting = template })
                            .disabled(templates.loadFailed)
                    }
                }
            }
        }
        .sheet(item: $editing) { template in
            MacTemplateEditor(template: template, isNew: !templates.templates.contains { $0.id == template.id }) { saved in
                guard templates.save(saved) else { return false }
                editing = nil
                return true
            }
        }
        .confirmationDialog(Text("删除模板「\(deleting?.name ?? "")」？"),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("删除", role: .destructive) {
                if let deleting { templates.delete(deleting.id) }
                deleting = nil
            }
        } message: {
            Text("已经用它整理好的纪要不会变。")
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好", role: .cancel) {}
        }
    }

    private func importFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let count = try templates.importData(Data(contentsOf: url))
            message = count == 0 ? String(localized: "没有新的模板") : String(localized: "导入了 \(count) 个模板")
        } catch let error as SummaryTemplateError {
            message = error.macDescription
        } catch let error as LocalizedError {
            message = error.errorDescription ?? String(localized: "导入失败，请重试")
        } catch {
            message = String(localized: "读不了这个文件")
        }
    }

    private func exportFile() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = String(localized: "闻笺模板") + ".json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try templates.exportData().write(to: url, options: .atomic)
        } catch {
            message = String(localized: "导出失败，请重试")
        }
    }
}

private struct TemplateRow: View {
    let template: SummaryTemplate
    let isDefault: Bool
    let edit: () -> Void
    let delete: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(template.name).font(.headline)
                    if isDefault {
                        Text("默认").font(.caption.weight(.medium)).foregroundStyle(Theme.accent)
                    }
                }
                Text(template.headings.joined(separator: " · "))
                    .font(.callout).foregroundStyle(.secondary).lineLimit(2)
                if !template.useWhen.isEmpty {
                    Text("适用于\(template.useWhen)").font(.callout).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 12)
            Button("编辑", action: edit)
            Button("删除", role: .destructive, action: delete)
        }
        .contentShape(.rect)
        .onTapGesture(count: 2, perform: edit)
    }
}

/// Editing one template: name, the scene it stands for, headings in order, when to use it, and
/// anything else the summary should do.
private struct MacTemplateEditor: View {
    @State var template: SummaryTemplate
    let isNew: Bool
    /// False when it could not be saved; the sheet stays open.
    let save: (SummaryTemplate) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(isNew ? "新建模板" : "编辑模板").font(.title3.weight(.semibold))
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 8)
            Form {
                Section {
                    TextField("名称", text: $template.name, prompt: Text("比如「周报」"))
                    Picker("代表的场景", selection: $template.scene) {
                        ForEach(RecordingScene.allCases) { scene in Text(scene.displayName).tag(scene) }
                    }
                } footer: {
                    Text("纪要上显示的场景。").font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    ForEach(template.headings.indices, id: \.self) { i in
                        HStack(spacing: 6) {
                            TextField("栏目 \(i + 1)", text: heading(i))
                            Button { move(i, by: -1) } label: { Image(systemName: "chevron.up") }
                                .buttonStyle(.borderless).disabled(i == 0).help("上移")
                            Button { move(i, by: 1) } label: { Image(systemName: "chevron.down") }
                                .buttonStyle(.borderless).disabled(i == template.headings.count - 1).help("下移")
                            Button { template.headings.remove(at: i) } label: { Image(systemName: "minus.circle") }
                                .buttonStyle(.borderless).help("删掉这一栏")
                        }
                    }
                    if template.headings.count < SummaryTemplate.maxHeadings {
                        Button("添加栏目", systemImage: "plus") { template.headings.append("") }
                            .buttonStyle(.borderless)
                    }
                } header: {
                    Text("栏目")
                } footer: {
                    Text("纪要按这些栏目、这个顺序分段，最多 \(SummaryTemplate.maxHeadings) 个。某一栏没有内容时不出现。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    TextField("适用场合", text: $template.useWhen, prompt: Text("比如「每周一的部门例会」"), axis: .vertical)
                } header: {
                    Text("适用场合（可不填）")
                } footer: {
                    Text("填了，自动判断场景时遇到这类录音会用这个模板；不填，只在你手动选时用。")
                        .font(.callout).foregroundStyle(.secondary)
                }
                Section {
                    TextField("补充要求", text: $template.instructions, prompt: Text("比如「每个议题写明负责人和截止时间」"), axis: .vertical)
                        .lineLimit(3...8)
                } header: {
                    Text("补充要求（可不填）")
                } footer: {
                    Text("只影响写什么、先写什么、怎么写；纪要里的每一条仍然来自录音原文。")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("取消", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { failed = !save(template) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!template.isUsable)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 520, height: 600)
        .alert("没有存上", isPresented: $failed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("模板需要名称和至少一个栏目；最多存 \(SummaryTemplate.maxTemplates) 个。")
        }
    }

    /// Bounds-checked: a row removed by its own 「−」 button may still be drawn once more.
    private func heading(_ i: Int) -> Binding<String> {
        Binding(get: { template.headings.indices.contains(i) ? template.headings[i] : "" },
                set: { if template.headings.indices.contains(i) { template.headings[i] = $0 } })
    }

    private func move(_ i: Int, by step: Int) {
        let j = i + step
        guard template.headings.indices.contains(j) else { return }
        template.headings.swapAt(i, j)
    }
}

/// The recording page's scene menu: 「我的模板」 with one 「用「周报」重新整理」 per template, and a way
/// to the settings tab. Nothing when there is no template and nothing to manage.
struct SummaryTemplateMenuItems: View {
    let recording: Recording
    @Environment(BeanStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    private let templates = MacSummaryTemplates.shared

    var body: some View {
        Divider()
        Section("我的模板") {
            ForEach(templates.templates) { template in
                Button("用「\(template.name)」重新整理") { store.summarize(recording.id, with: template) }
                    .disabled(recording.transcript == nil || store.stages[recording.id] != nil)
            }
            Button(templates.templates.isEmpty ? "新建我的模板…" : "管理我的模板…") {
                SettingsView.open(.templates, with: openSettings)
            }
        }
    }
}
