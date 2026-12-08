import AppModel
import Assistant
import SwiftUI

/// 设置 → AI 服务 (features.md X11, ADR-009): the user's own OpenAI-compatible service.
struct AssistantSettingsView: View {
    @State private var model: AssistantSettingsModel
    @State private var confirmingClear = false
    /// 纪要详略 and 生成纪要时自动更新名称 apply at once, without 保存.
    @Bindable private var preferences: Preferences
    @Environment(\.tabIsShown) private var tabIsShown
    /// Called once the service is stored; the sheet a task opened this page in closes on it.
    private let onSaved: () -> Void

    init(preferences: Preferences, onSaved: @escaping () -> Void = {}) {
        _model = State(initialValue: AssistantSettingsModel(preferences: preferences, keyStore: KeychainKeyStore()))
        self.preferences = preferences
        self.onSaved = onSaved
    }

    var body: some View {
        List {
            Section {
                Menu {
                    ForEach(model.presets) { preset in
                        Button(preset.name) { model.choose(preset) }
                    }
                } label: {
                    LabeledContent("服务商", value: model.selectedPreset?.name ?? "自定义")
                }
                TextField("地址，例如 https://api.deepseek.com/v1", text: $model.baseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                TextField("模型", text: $model.model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                SecureField("密钥", text: $model.apiKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } footer: {
                Text("兼容 OpenAI 接口的服务都可以用。密钥只保存在这部手机的钥匙串里，不会进入备份，换手机后需要重新填写。")
            }
            .surfaceRows()

            Section {
                TextField("转写模型（可选）", text: $model.transcriptionModel)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                if model.transcriptionModel.isEmpty, let suggested = model.suggestedTranscriptionModel {
                    Button("填入 \(suggested)") { model.transcriptionModel = suggested }
                }
            } header: {
                Text("用这个服务转文字")
            } footer: {
                Text("填了转写模型，录音详情里就能用这个服务把录音转成文字。这时录音音频会上传给它。留空则不会上传任何音频。")
            }
            .surfaceRows()

            Section {
                TextField("比如：产品经理、律师、老师", text: $model.profession)
            } header: {
                Text("你的职业（可选）")
            } footer: {
                Text("填了以后，生成纪要时会侧重这个职业关心的结论、数字和后续动作。职业会随文字稿一起发送给 AI 服务。")
            }
            .surfaceRows()

            Section {
                Picker("纪要详略", selection: $preferences.summaryDetailLevel) {
                    ForEach(SummaryDetailLevel.allCases) { Text($0.name).tag($0) }
                }
                Toggle("生成纪要时自动更新名称", isOn: $preferences.autoTitleOnSummary)
            } header: {
                Text("纪要")
            } footer: {
                Text("按时长自动：15 分钟以内写精简版，45 分钟以上写详尽版，中间写标准版。详尽会保留各方观点、数字和结论，适合长会议，生成要多花些时间。打开「自动更新名称」后，生成纪要时会用纪要标题替换默认名称和导入的文件名；你自己改过的名称不会被替换。")
            }
            .surfaceRows()

            // X23: checks the glossary's words after each transcription (prd.md §5.16).
            Section {
                Toggle("转写后自动检查术语", isOn: $preferences.autoTermCheck)
            } footer: {
                Text("只把匹配到词库的句子发给你的 AI 服务核对，不会发整篇文字稿或音频。拿不准的词和新人名只标黄，不自动改。")
            }
            .surfaceRows()

            Section {
                Button("保存") { model.save() }
                    .disabled(!model.canSave)
                Button {
                    model.test()
                } label: {
                    HStack {
                        Text("测试连接")
                        Spacer()
                        if model.isTesting { ProgressView() }
                    }
                }
                .disabled(model.isTesting)
                if let result = model.testResult {
                    Text(result)
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                }
            }
            .surfaceRows()

            Section {
                // Nothing to clear until a service is stored.
                if model.hasSavedService {
                    Button("清除这个服务", role: .destructive) { confirmingClear = true }
                }
            } footer: {
                Text("用这个服务生成纪要时，录音的文字稿会发送给它；录音音频不会发送。服务怎样处理这些文字，以它自己的隐私政策为准。不填就不会发送任何内容。")
            }
            .surfaceRows()
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        // 测试连接's spinner and its result line, and 清除这个服务 appearing once saved.
        .motion(Motion.standard, reduced: .instant, value: model.isTesting)
        .motion(Motion.standard, reduced: .instant, value: model.testResult)
        .motion(Motion.standard, reduced: .instant, value: model.hasSavedService)
        .navigationTitle("AI 服务")
        .navigationBarTitleDisplayMode(.inline)
        .toast($model.toast)
        // A filled-in form is kept even without 保存; half a service is not stored.
        .onDisappear { model.saveOnLeave() }
        // Switching tabs leaves the page too, without onDisappear (#153).
        .onChange(of: tabIsShown) { _, shown in if !shown { model.saveOnLeave() } }
        .onChange(of: model.savedCount) { _, _ in if model.isConfigured { onSaved() } }
        .confirmationDialog("清除 AI 服务？", isPresented: $confirmingClear, titleVisibility: .visible) {
            Button("清除", role: .destructive) { model.clear() }
        } message: {
            Text("会移除已保存的地址、模型和密钥，下次使用需重新填写。已生成的文字稿和纪要会保留。")
        }
    }
}
