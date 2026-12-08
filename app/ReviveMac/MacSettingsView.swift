import AppModel
import Assistant
import Glossary
import Library
import SwiftUI
import UniformTypeIdentifiers

/// 闻笺 → 设置… on the Mac: the user's own AI service (features.md X11, ADR-009), 本机转写
/// (X9) and 术语与人名 (X23). The same settings models as the iPhone (`AssistantSettingsModel`,
/// `CorrectionsModel`); the Mac keeps its own copy, since the two apps do not share settings,
/// keys or libraries.
struct MacSettingsView: View {
    @Bindable var preferences: Preferences
    /// Nil when the library could not be opened; then there is no 术语与人名 tab.
    let library: RecordingLibrary?

    var body: some View {
        TabView {
            AssistantSettingsForm(preferences: preferences)
                .tabItem { Label("AI 服务", systemImage: "sparkles") }
            Form {
                Toggle("本机转写（试验）", isOn: $preferences.onDeviceTranscriptEnabled)
                Text("打开后，可以在这台 Mac 上用系统的离线语音识别把录音转成文字，不联网，不区分说话人；第一次使用时系统会询问语音识别权限。准确度还没有充分验证。打开时优先用它，不会上传音频。")
                    .font(.callout).foregroundStyle(.secondary)
            }
            .formStyle(.grouped)
            .tabItem { Label("转文字", systemImage: "text.quote") }
            if let library {
                MacGlossaryView(library: library)
                    .tabItem { Label("术语与人名", systemImage: "character.book.closed") }
            }
        }
        .frame(width: 560, height: 520)
    }
}

private struct AssistantSettingsForm: View {
    @State private var model: AssistantSettingsModel
    @State private var confirmingClear = false
    /// 纪要详略 and 生成纪要时自动更新名称 apply at once, without 保存.
    @Bindable private var preferences: Preferences

    init(preferences: Preferences) {
        _model = State(initialValue: AssistantSettingsModel(preferences: preferences, keyStore: KeychainKeyStore()))
        self.preferences = preferences
    }

    var body: some View {
        Form {
            Section {
                Picker("服务商", selection: Binding(get: { model.selectedPreset?.id ?? "" },
                                                 set: { id in
                                                     if let preset = model.presets.first(where: { $0.id == id }) {
                                                         model.choose(preset)
                                                     }
                                                 })) {
                    Text("自定义").tag("")
                    ForEach(model.presets) { preset in Text(preset.name).tag(preset.id) }
                }
                TextField("地址", text: $model.baseURL, prompt: Text("例如 https://api.deepseek.com/v1"))
                    .autocorrectionDisabled()
                TextField("模型", text: $model.model).autocorrectionDisabled()
                SecureField("密钥", text: $model.apiKey)
            } footer: {
                Text("兼容 OpenAI 接口的服务都可以用。密钥只保存在这台 Mac 的钥匙串里，不会发给我们。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("转写模型（可选）", text: $model.transcriptionModel).autocorrectionDisabled()
                if model.transcriptionModel.isEmpty, let suggested = model.suggestedTranscriptionModel {
                    Button("填入 \(suggested)") { model.transcriptionModel = suggested }
                }
            } footer: {
                Text("填了转写模型，就能用这个服务把录音转成文字，这时录音音频会上传给它。留空则不会上传任何音频。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TextField("你的职业（可选）", text: $model.profession, prompt: Text("比如：产品经理、律师、老师"))
            } footer: {
                Text("填了以后，生成纪要时会侧重这个职业关心的结论、数字和后续动作；职业会随文字稿一起发给 AI 服务。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                Picker("纪要详略", selection: $preferences.summaryDetailLevel) {
                    ForEach(SummaryDetailLevel.allCases) { Text($0.name).tag($0) }
                }
                Toggle("生成纪要时自动更新名称", isOn: $preferences.autoTitleOnSummary)
            } footer: {
                Text("按时长自动：15 分钟以内写精简版，45 分钟以上写详尽版，中间写标准版。详尽会保留各方观点、数字和结论，适合长会议，生成要多花些时间。打开「自动更新名称」后，生成纪要时会用纪要标题替换默认名称和导入的文件名；你自己改过的名称不会被替换。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            // X23: checks the glossary's words after each transcription (prd.md §5.16).
            Section {
                Toggle("转写后自动检查术语", isOn: $preferences.autoTermCheck)
            } footer: {
                Text("只把匹配到词库的句子发给你的 AI 服务核对，不会发整篇文字稿或音频。拿不准的词和新人名只标黄，不自动改。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section {
                HStack {
                    Button("保存") { model.save() }.disabled(!model.canSave)
                    Button("测试连接") { model.test() }.disabled(model.isTesting)
                    if model.isTesting { ProgressView().controlSize(.small) }
                    Spacer()
                    if model.hasSavedService {
                        Button("清除这个服务", role: .destructive) { confirmingClear = true }
                    }
                }
                if let result = model.testResult {
                    Text(result).font(.callout).foregroundStyle(.secondary).motionTransition(.fade)
                }
                if let toast = model.toast {
                    Text(toast.text).font(.callout).motionTransition(.fade)
                }
            } footer: {
                Text("生成纪要时，录音的文字稿会发送给这个服务。服务怎样处理这些文字，以它自己的隐私政策为准。不填就不会发送任何内容。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        // 测试连接's result and the saved note appear in place, as on the iPhone.
        .motion(Motion.standard, reduced: .instant, value: model.testResult)
        .motion(Motion.standard, reduced: .instant, value: model.toast?.id)
        .motion(Motion.standard, reduced: .instant, value: model.isTesting)
        // As on the iPhone: a filled-in form is kept even without 保存.
        .onDisappear { model.saveOnLeave() }
        .confirmationDialog("清除 AI 服务？", isPresented: $confirmingClear) {
            Button("清除", role: .destructive) { model.clear() }
        } message: {
            Text("会移除已保存的地址、模型和密钥，下次使用需重新填写。已生成的文字稿和纪要会保留。")
        }
    }
}

/// 术语与人名 on the Mac (X23, prd.md §5.15, §5.17): the iPhone's P09 page in a settings tab.
private struct MacGlossaryView: View {
    @State private var model: CorrectionsModel
    @State private var adding = false
    @State private var importing = false

    init(library: RecordingLibrary) {
        _model = State(initialValue: CorrectionsModel(library: library))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                if let error = model.importError {
                    Section("词包没有导入") {
                        Label(error, systemImage: "exclamationmark.triangle")
                        Text("词库没有改动。改好文件后再导入一次。").font(.caption).foregroundStyle(.secondary)
                        Button("知道了") { model.importError = nil }
                    }
                }
                if !model.conflicts.isEmpty {
                    Section("\(model.conflicts.count) 个错写本机已指向别的写法，没有改") {
                        ForEach(Array(model.conflicts.enumerated()), id: \.offset) { _, conflict in
                            Text("「\(conflict.alias)」本机指向「\(conflict.local)」，词包里是「\(conflict.pack)」")
                        }
                        Text("想用词包里的写法，先在下面删掉本机的这个常听错成，再导入一次。")
                            .font(.caption).foregroundStyle(.secondary)
                        Button("知道了") { model.conflicts = [] }
                    }
                }
                if model.terms.isEmpty {
                    Text(CorrectionsModel.emptyText).foregroundStyle(.secondary)
                } else {
                    ForEach(model.terms) { term in
                        Section {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(term.canonical).font(.headline)
                                    Text(subtitle(term)).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("删除词条", role: .destructive) { model.deleteTerm(term) }
                                    .buttonStyle(.borderless)
                            }
                            Toggle("ASR 热词提示", isOn: Binding(get: { term.asrHint },
                                                             set: { model.setASRHint($0, term: term) }))
                            ForEach(term.aliases, id: \.text) { alias in
                                HStack {
                                    Toggle(isOn: Binding(get: { alias.forceReplace },
                                                         set: { model.setForceReplace($0, alias: alias.text) })) {
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text("常听错成「\(alias.text)」")
                                            Text("强制替换 · \(CorrectionsModel.sourceLabel(alias.source))")
                                                .font(.caption).foregroundStyle(.secondary)
                                        }
                                    }
                                    Button("删除") { model.deleteAlias(alias.text) }
                                        .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                    Text(CorrectionsModel.hintFooter).font(.caption).foregroundStyle(.secondary)
                }
                if let toast = model.toast {
                    Text(toast.text).font(.callout).motionTransition(.fade)
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("手动添加…") { adding = true }
                Button("导入词包…") { importing = true }
                Menu("导出词包") {
                    ForEach(CorrectionsModel.PackFormat.allCases) { format in
                        Button(format.title) { export(format) }
                    }
                }
                .fixedSize()
                .disabled(model.terms.isEmpty)
                Spacer()
            }
            .padding(16)
        }
        .motion(Motion.standard, reduced: .instant, value: model.toast?.id)
        .onAppear { model.reload() }
        .sheet(isPresented: $adding) { MacAddTermSheet(model: model) }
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
    }

    private func subtitle(_ term: GlossaryTerm) -> String {
        var parts = [CorrectionsModel.kindLabel(term.kind), CorrectionsModel.sourceLabel(term.source)]
        if let note = term.note, !note.isEmpty { parts.append(note) }
        return parts.joined(separator: " · ")
    }

    private func export(_ format: CorrectionsModel.PackFormat) {
        do {
            let url = try model.exportPack(format)
            FileSaver.save(url)
            try? FileManager.default.removeItem(at: url)
        } catch {
            model.toast = Toast("导出失败，请重试")
        }
    }
}

/// 手动添加 on the Mac.
private struct MacAddTermSheet: View {
    let model: CorrectionsModel
    @Environment(\.dismiss) private var dismiss
    @State private var canonical = ""
    @State private var kind: TermKind = .term
    @State private var note = ""
    @State private var misheard = ""
    @State private var forceReplace = false
    @State private var similar: [GlossaryTerm] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Form {
                TextField("标准写法", text: $canonical, prompt: Text("例如 Claude、李彬"))
                if canonical.count > 40 {
                    Text("建议 40 字以内。").font(.caption).foregroundStyle(.secondary)
                }
                Picker("类型", selection: $kind) {
                    Text("术语").tag(TermKind.term)
                    Text("人名").tag(TermKind.person)
                }
                .pickerStyle(.segmented)
                TextField("说明（可选）", text: $note, prompt: Text("例如「AI 模型」"))
                TextField("常听错成（可选）", text: $misheard, prompt: Text("多个用顿号隔开"))
                Toggle("强制替换", isOn: $forceReplace)
                Text("打开后，以后转写出这些错写会直接换成标准写法；关着时只作提示和候选。")
                    .font(.caption).foregroundStyle(.secondary)
                if let toast = model.toast {
                    Text(toast.text).font(.callout).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(canonical.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(16)
        }
        .frame(minWidth: 420, minHeight: 360)
        .confirmationDialog("已有相近的词条", isPresented: Binding(get: { !similar.isEmpty },
                                                            set: { if !$0 { similar = [] } })) {
            ForEach(similar) { term in
                Button("加到「\(term.canonical)」") { add(to: term.canonical) }
            }
            Button("仍然新建") { add(to: canonical) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("「\(canonical.trimmingCharacters(in: .whitespacesAndNewlines))」和已有的词条只差大小写或全半角。")
        }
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
