import AppModel
import Assistant
import SwiftUI
import UniformTypeIdentifiers

/// P09 → 我的模板 (features.md X26, prd.md §5.18): the user's own summary templates, the default
/// one, and template files in and out from ⋯. Everything stays on this phone.
struct SummaryTemplatesView: View {
    let templates: SummaryTemplates
    @State private var editing: SummaryTemplate?
    @State private var importing = false
    @State private var exportURL: URL?
    @State private var toast: Toast?

    var body: some View {
        List {
            if templates.loadFailed {
                Section {
                    Label("模板文件读不出来，暂时不能修改。", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.ink)
                }
                .surfaceRows()
            }
            if templates.templates.isEmpty {
                ContentUnavailableView("还没有自己的模板", systemImage: "doc.text",
                                       description: Text("从内置场景复制一份再改，或者从空白开始写。生成纪要时可以选它，也可以设为默认。"))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            } else {
                Section {
                    Picker("默认模板", selection: Binding(get: { templates.defaultTemplate?.id },
                                                          set: { templates.setDefault($0) })) {
                        Text("自动判断场景").tag(UUID?.none)
                        ForEach(templates.templates) { template in
                            Text(template.name).tag(Optional(template.id))
                        }
                    }
                } footer: {
                    Text("生成纪要没有另外选模板时用它，录完自动整理也用它。选「自动判断场景」时，写了适用场合的模板也会参与判断。")
                }
                .surfaceRows()
                Section("我的模板") {
                    ForEach(templates.templates) { template in
                        Button { editing = template } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(template.name).font(.headline).foregroundStyle(Theme.ink)
                                Text(template.headings.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(Theme.inkMuted).lineLimit(2)
                                if !template.useWhen.isEmpty {
                                    Text("适用于\(template.useWhen)").font(.caption).foregroundStyle(Theme.inkMuted)
                                }
                            }
                        }
                        .swipeActions {
                            Button("删除", role: .destructive) { templates.delete(template.id) }
                        }
                    }
                }
                .surfaceRows()
            }
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        .navigationTitle("我的模板")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("导入模板文件", systemImage: "square.and.arrow.down") { importing = true }
                    Button("导出全部模板", systemImage: "square.and.arrow.up") { export() }
                        .disabled(templates.templates.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("导入或导出模板")
                Menu {
                    Button("从空白开始") { editing = templates.draft(from: nil) }
                    Section("复制内置场景") {
                        ForEach(RecordingScene.allCases) { scene in
                            Button(scene.name) { editing = templates.draft(from: scene) }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新建模板")
                .disabled(templates.loadFailed || templates.templates.count >= SummaryTemplate.maxTemplates)
            }
        }
        .sheet(item: $editing) { template in
            TemplateEditor(template: template, isNew: !templates.templates.contains { $0.id == template.id }) { saved in
                if templates.save(saved) {
                    editing = nil
                    return true
                }
                return false
            }
        }
        .sheet(isPresented: Binding(get: { exportURL != nil }, set: { if !$0 { exportURL = nil } })) {
            if let exportURL { ShareSheet(url: exportURL).presentationDetents([.medium, .large]) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            do {
                let count = try templates.importData(Data(contentsOf: url))
                toast = Toast(count == 0 ? "没有新的模板" : "导入了 \(count) 个模板")
            } catch let error as LocalizedError {
                toast = Toast(error.errorDescription ?? "导入失败，请重试")
            } catch {
                toast = Toast("读不了这个文件")
            }
        }
        .toast($toast)
    }

    private func export() {
        do {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let url = folder.appendingPathComponent("闻笺模板.json")
            try templates.exportData().write(to: url, options: .atomic)
            exportURL = url
        } catch {
            toast = Toast("导出失败，请重试")
        }
    }
}

/// Editing one template: name, the scene it stands for, when to use it, headings in order, and
/// anything else the summary should do.
private struct TemplateEditor: View {
    @State var template: SummaryTemplate
    let isNew: Bool
    /// False when it could not be saved; the sheet stays open.
    let save: (SummaryTemplate) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("名称，比如「周报」", text: $template.name)
                    Picker("代表的场景", selection: $template.scene) {
                        ForEach(RecordingScene.allCases) { scene in Text(scene.name).tag(scene) }
                    }
                } footer: {
                    Text("纪要上显示的场景，用闻笺账号生成时也按这个场景。")
                }
                Section {
                    ForEach(template.headings.indices, id: \.self) { i in
                        TextField("栏目 \(i + 1)", text: $template.headings[i])
                    }
                    .onDelete { template.headings.remove(atOffsets: $0) }
                    .onMove { template.headings.move(fromOffsets: $0, toOffset: $1) }
                    if template.headings.count < SummaryTemplate.maxHeadings {
                        Button("添加栏目", systemImage: "plus") { template.headings.append("") }
                    }
                } header: {
                    Text("栏目")
                } footer: {
                    Text("纪要按这些栏目、这个顺序分段，最多 \(SummaryTemplate.maxHeadings) 个。某一栏没有内容时不出现。")
                }
                Section {
                    TextField("比如「每周一的部门例会」", text: $template.useWhen, axis: .vertical)
                } header: {
                    Text("适用场合（可不填）")
                } footer: {
                    Text("填了，自动判断场景时遇到这类录音会用这个模板；不填，只在你手动选时用。")
                }
                Section {
                    TextField("比如「每个议题写明负责人和截止时间」", text: $template.instructions, axis: .vertical)
                        .lineLimit(3...8)
                } header: {
                    Text("补充要求（可不填）")
                } footer: {
                    Text("只影响写什么、先写什么、怎么写；纪要里的每一条仍然来自录音原文。")
                }
            }
            .navigationTitle(isNew ? "新建模板" : "编辑模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { failed = !save(template) }
                        .disabled(!template.isUsable)
                }
            }
            .alert("没有存上", isPresented: $failed) {
                Button("好", role: .cancel) {}
            } message: {
                Text("模板需要名称和至少一个栏目；最多存 \(SummaryTemplate.maxTemplates) 个。")
            }
        }
    }
}
