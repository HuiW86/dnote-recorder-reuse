import AppModel
import Glossary
import Library
import SwiftUI
import UniformTypeIdentifiers

/// P09 → 术语与人名 (X23, prd.md §5.15, §5.17; replaces 纠错词库): every term with where it came
/// from and its 「ASR 热词提示」 switch, every misheard form with its own 「强制替换」 switch,
/// adding by hand (+), and glossary packs in and out (JSON, CSV) from ⋯.
struct CorrectionsView: View {
    let env: AppEnvironment
    @State private var model: CorrectionsModel?

    var body: some View {
        Group {
            if let model {
                GlossaryList(model: model)
            } else {
                ProgressView().paperPage()
            }
        }
        .navigationTitle("术语与人名")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if model == nil, let library = env.library { model = CorrectionsModel(library: library) }
            model?.reload()
        }
    }
}

private struct GlossaryList: View {
    @Bindable var model: CorrectionsModel
    @State private var adding = false
    @State private var importing = false
    @State private var exportURL: URL?

    var body: some View {
        List {
            if let error = model.importError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Theme.ink)
                    Button("知道了") { model.importError = nil }
                } header: {
                    Text("词包没有导入")
                } footer: {
                    Text("词库没有改动。改好文件后再导入一次。")
                }
                .surfaceRows()
            }
            if !model.conflicts.isEmpty {
                Section {
                    ForEach(Array(model.conflicts.enumerated()), id: \.offset) { _, conflict in
                        Text("「\(conflict.alias)」本机指向「\(conflict.local)」，词包里是「\(conflict.pack)」")
                            .foregroundStyle(Theme.ink)
                    }
                    Button("知道了") { model.conflicts = [] }
                } header: {
                    Text("\(model.conflicts.count) 个错写本机已指向别的写法，没有改")
                } footer: {
                    Text("想用词包里的写法，先在下面删掉本机的这个常听错成，再导入一次。")
                }
                .surfaceRows()
            }
            if model.terms.isEmpty {
                ContentUnavailableView("还没有词条", systemImage: "character.book.closed",
                                       description: Text(CorrectionsModel.emptyText))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(model.terms) { term in
                    TermSection(model: model, term: term)
                }
                Section {
                } footer: {
                    Text(CorrectionsModel.hintFooter)
                }
            }
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    Button("导入词包（JSON、CSV）", systemImage: "square.and.arrow.down") { importing = true }
                    Menu("导出词包", systemImage: "square.and.arrow.up") {
                        ForEach(CorrectionsModel.PackFormat.allCases) { format in
                            Button(format.title) { export(format) }
                        }
                    }
                    .disabled(model.terms.isEmpty)
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("导入或导出词包")
                Button { adding = true } label: { Image(systemName: "plus") }
                    .accessibilityLabel("手动添加")
            }
        }
        .sheet(isPresented: $adding) {
            AddTermSheet(model: model)
        }
        .sheet(isPresented: Binding(get: { exportURL != nil }, set: { if !$0 { exportURL = nil } })) {
            if let exportURL { ShareSheet(url: exportURL).presentationDetents([.medium, .large]) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json, .commaSeparatedText, .plainText]) { result in
            guard case .success(let url) = result else { return }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url) else {
                model.importError = "读不了这个文件"
                return
            }
            model.importPack(data, fileName: url.lastPathComponent)
        }
        .motion(Motion.standard, reduced: .instant, value: model.terms.count)
        .toast($model.toast)
    }

    private func export(_ format: CorrectionsModel.PackFormat) {
        do {
            exportURL = try model.exportPack(format)
        } catch {
            model.toast = Toast("导出失败，请重试")
        }
    }
}

/// One term: its spelling, kind, source and note, 「ASR 热词提示」, then each misheard form with
/// 「强制替换」. Swipe a form or the term to delete it.
private struct TermSection: View {
    let model: CorrectionsModel
    let term: GlossaryTerm

    var body: some View {
        Section {
            VStack(alignment: .leading, spacing: 2) {
                Text(term.canonical).font(.headline).foregroundStyle(Theme.ink)
                Text(subtitle).font(.caption).foregroundStyle(Theme.inkMuted)
            }
            .accessibilityElement(children: .combine)
            .swipeActions {
                Button("删除词条") { model.deleteTerm(term) }.tint(.red)
            }
            Toggle("ASR 热词提示", isOn: Binding(get: { term.asrHint }, set: { model.setASRHint($0, term: term) }))
            ForEach(term.aliases, id: \.text) { alias in
                Toggle(isOn: Binding(get: { alias.forceReplace },
                                     set: { model.setForceReplace($0, alias: alias.text) })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("常听错成「\(alias.text)」").foregroundStyle(Theme.ink)
                        Text("强制替换 · \(CorrectionsModel.sourceLabel(alias.source))")
                            .font(.caption).foregroundStyle(Theme.inkMuted)
                    }
                }
                .accessibilityLabel("常听错成 \(alias.text)，强制替换")
                .swipeActions {
                    Button("删除") { model.deleteAlias(alias.text) }.tint(.red)
                }
            }
        }
        .surfaceRows()
    }

    private var subtitle: String {
        var parts = [CorrectionsModel.kindLabel(term.kind), CorrectionsModel.sourceLabel(term.source)]
        if let note = term.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }
}

/// 手动添加: the spelling, person or term, a note, and misheard forms with 「强制替换」.
private struct AddTermSheet: View {
    let model: CorrectionsModel
    @Environment(\.dismiss) private var dismiss
    @State private var canonical = ""
    @State private var kind: TermKind = .term
    @State private var note = ""
    @State private var misheard = ""
    @State private var forceReplace = false
    /// Near duplicates found on 保存 (only case or width differs), asked about first.
    @State private var similar: [GlossaryTerm] = []

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("标准写法，例如 Claude、李彬", text: $canonical)
                        .autocorrectionDisabled()
                    Picker("类型", selection: $kind) {
                        Text("术语").tag(TermKind.term)
                        Text("人名").tag(TermKind.person)
                    }
                    .pickerStyle(.segmented)
                    TextField("一句话说明（可选），例如「AI 模型」", text: $note)
                } footer: {
                    if canonical.count > 40 { Text("建议 40 字以内。") }
                }
                .surfaceRows()
                Section {
                    TextField("常听错成（可选），多个用顿号隔开", text: $misheard, axis: .vertical)
                        .autocorrectionDisabled()
                    Toggle("强制替换", isOn: $forceReplace)
                } footer: {
                    Text("打开后，以后转写出这些错写会直接换成标准写法；关着时只作提示和候选。")
                }
                .surfaceRows()
            }
            .paperBackground()
            .navigationTitle("添加词条")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .confirmationDialog("已有相近的词条", isPresented: Binding(get: { !similar.isEmpty },
                                                                set: { if !$0 { similar = [] } }),
                                titleVisibility: .visible) {
                ForEach(similar) { term in
                    Button("加到「\(term.canonical)」") { add(to: term.canonical) }
                }
                Button("仍然新建") { add(to: canonical) }
                Button("取消", role: .cancel) {}
            } message: {
                Text("「\(canonical.trimmingCharacters(in: .whitespacesAndNewlines))」和已有的词条只差大小写或全半角。")
            }
        }
        .toast(Binding(get: { model.toast }, set: { model.toast = $0 }))
    }

    private func save() {
        let found = model.similarTerms(to: canonical)
        if found.isEmpty { add(to: canonical) } else { similar = found }
    }

    private func add(to spelling: String) {
        similar = []
        if model.addTerm(canonical: spelling, kind: kind, note: note, misheard: misheard, forceReplace: forceReplace) {
            dismiss()
        }
    }
}
