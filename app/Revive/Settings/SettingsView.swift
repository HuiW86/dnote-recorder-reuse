import Account
import AIRoute
import AppLock
import AppModel
import SwiftUI

/// P09 settings (product-spec.md §4.2). M1 has no global settings: "同步后删除" is per card on P07.
struct SettingsView: View {
    let diagnostics: DiagnosticLog
    @Bindable var preferences: Preferences
    /// 发言人区分's models: their state, and 下载 / 删除 (features.md X30).
    let speakerModels: SpeakerModelSetup
    /// Nil unless the build names a server: then there is no 账号 row at all.
    var account: AccountSession?
    /// 「删除模型」 asks first: getting them back means downloading them again.
    @State private var confirmingModelRemoval = false
    /// The system refused notifications when the switch was turned on.
    @State private var notificationsRefused = false
    /// "未登录" or the signed-in account, for the 账号 row.
    @State private var accountName = "未登录"
    /// 录完自动整理 would use the 闻笺 account: confirm before turning it on (§7.3b).
    @State private var confirmingAutoProcess = false
    /// What 录完自动整理 would do now (`AppEnvironment.autoProcessPlan`), read when the page shows.
    var autoProcessPlan: () -> AutoProcessPlan = { AutoProcessPlan() }
    /// Reads the account's sign-in again, so the plan follows a sign-in or sign-out elsewhere.
    var refreshAccount: () async -> Void = {}
    /// 在系统搜索中显示 (features.md X36): on writes the index, off empties it.
    var setSpotlight: (Bool) -> Void = { _ in }
    /// 面容 ID 锁 (features.md X37): asks for the owner, then turns it on or off.
    var setAppLock: (Bool) async -> Void = { _ in }

    var body: some View {
        List {
            Section("外观") {
                Picker("外观", selection: $preferences.appearance) {
                    ForEach(Preferences.Appearance.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            .surfaceRows()
            Section {
                NavigationLink("最近删除", value: Route.trash)
            } header: {
                Text("录音")
            } footer: {
                Text("在这部手机上删除的录音会保留 7 天，期间可以恢复。")
            }
            .surfaceRows()
            Section {
                NavigationLink(value: Route.iCloudSync) {
                    LabeledContent("iCloud 同步", value: preferences.iCloudSyncEnabled ? "已打开" : "未打开")
                }
            } footer: {
                Text("用你自己的 iCloud，让这部手机和 Mac 上的闻笺是同一个录音库。不经过闻笺的服务器，也不需要登录。")
            }
            .surfaceRows()
            Section {
                Toggle(DeviceOwnerCheck.methodName == "设备密码" ? "密码锁" : "\(DeviceOwnerCheck.methodName) 锁",
                       isOn: Binding(get: { preferences.appLockEnabled }, set: { on in Task { await setAppLock(on) } }))
                if preferences.appLockEnabled {
                    Picker("离开多久后要验证", selection: $preferences.appLockGrace) {
                        ForEach(AppLockGrace.allCases) { Text($0.title).tag($0) }
                    }
                }
            } footer: {
                Text("打开后，打开闻笺和离开一段时间再回来时要验证，切到后台时界面会遮住。录音卡同步、录音和锁屏上的实时活动照常进行。锁打开时，系统搜索里只显示录音名称。")
            }
            .surfaceRows()
            Section {
                Toggle("在系统搜索中显示", isOn: Binding(get: { preferences.spotlightEnabled }, set: { setSpotlight($0) }))
            } footer: {
                Text("在 iPhone 的搜索里能搜到录音的名称、纪要和文字稿，点结果直接打开那条录音，搜到的是文字稿时打开到那一句。索引只在这部手机上；关掉后立刻清空。")
            }
            .surfaceRows()
            Section {
                Toggle("同步完成时通知", isOn: notificationsBinding)
                // Refused in the system: the way to change it, as for every refused permission (#153).
                if notificationsRefused {
                    Button("去设置打开通知") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
            } footer: {
                Text(notificationsRefused
                     ? "未开启通知权限，不会收到提醒，录音仍会正常同步。点上方「去设置打开通知」，在「通知」里打开后，再回来打开这个开关。"
                     : "锁屏或切到其他 App 时，录音同步到手机后会提醒你。通知只在这部手机上产生，不经过服务器。")
            }
            .surfaceRows()
            if account != nil {
                Section {
                    NavigationLink(value: Route.account) {
                        LabeledContent("账号", value: accountName)
                    }
                } footer: {
                    Text("登录后可以用闻笺的服务器转写和整理录音。录音卡、录音、同步、播放不需要登录。")
                }
                .surfaceRows()
            }
            Section {
                NavigationLink(value: Route.assistant) {
                    LabeledContent("AI 服务", value: preferences.assistantBaseURL.isEmpty ? "未设置" : "已设置")
                }
            } footer: {
                Text("填上你自己的 AI 服务后，可以把文字稿整理成纪要。")
            }
            .surfaceRows()
            Section {
                NavigationLink("我的模板", value: Route.summaryTemplates)
            } footer: {
                Text("按自己的格式整理纪要：自己定栏目和要求，可以设为默认。只存在这部手机上。")
            }
            .surfaceRows()
            Section {
                NavigationLink("术语与人名", value: Route.corrections)
            } footer: {
                Text("常用的术语和人名，以后转写时优先识别。核对文字稿里的标黄词、或长按一句改正听错的词，都会记在这里。")
            }
            .surfaceRows()
            // §7.3b: replaces 本机转写（试验）. Lists only the ways this phone has; a choice of one is
            // no choice, so it is not shown.
            if choosesTranscription || choosesSummary {
                Section {
                    if needsTranscriptionChoice {
                        // 录完自动整理 skips transcribing on this phone until a way is chosen: even one
                        // way is a choice to make here (#153).
                        Picker("默认转写方式", selection: $preferences.defaultTranscriptionPath) {
                            Text("未选择").tag(AIPath?.none)
                            ForEach(transcriptionPaths) { Text($0.title).tag(AIPath?.some($0)) }
                        }
                    } else if choosesTranscription {
                        Picker("默认转写方式", selection: transcriptionPathBinding) {
                            ForEach(transcriptionPaths) { Text($0.title).tag($0) }
                        }
                    }
                    if choosesSummary {
                        Picker("默认纪要方式", selection: $preferences.defaultSummaryPath) {
                            Text("第一次用时选").tag(AIPath?.none)
                            ForEach(summaryPaths) { Text($0.title).tag(AIPath?.some($0)) }
                        }
                    }
                } footer: {
                Text(account != nil
                     ? "「本机」离线完成，不联网；「你的 AI 服务」和「闻笺账号」会把录音或文字稿发给对应服务。单条录音可在详情页右上角「⋯」里单独换方式。"
                     : "「本机」离线完成，不联网；「你的 AI 服务」会把录音或文字稿发给你设置的服务。单条录音可在详情页右上角「⋯」里单独换方式。")
                }
                .surfaceRows()
            }
            Section {
                Toggle("录完自动整理", isOn: autoProcessBinding)
                if preferences.autoProcessEnabled, autoProcessPlan().needsSpeechPermission {
                    Button("去设置打开语音识别") {
                        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                    }
                }
                // Signed in again (or as another account) since it was agreed to: §7.3b asks again.
                if preferences.autoProcessEnabled, autoProcessPlan().needsAccountConsent {
                    Button("确认用闻笺账号自动整理") { confirmingAutoProcess = true }
                }
            } footer: {
                // On: what it will actually do now, so a skipped step is never silent (#153).
                Text(preferences.autoProcessEnabled
                     ? autoProcessPlan().text + "只处理开启后新存入的录音，只在闻笺运行时进行。"
                     : "开启后，新存入的录音会按上面的默认方式自动转文字、生成纪要。只在闻笺运行时进行。")
            }
            .surfaceRows()
            if speakerModels.isSupported { speakerSection }
            Section {
                NavigationLink("权限说明", value: Route.permissions)
                DiagnosticShareLink(log: diagnostics)
            } header: {
                Text("帮助")
            } footer: {
                Text("诊断信息记录连接和同步的过程，不含录音，序列号已脱敏。只在你分享时离开这部手机。")
            }
            .surfaceRows()
            Section("关于") {
                NavigationLink("关于", value: Route.about)
                NavigationLink("隐私政策", value: Route.privacy)
            }
            .surfaceRows()
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        // Notifications turned off in system Settings: the switch follows, instead of showing
        // a promise the system no longer keeps (#85).
        .task {
            await refreshAccount()
            if let account {
                let user = await account.user
                accountName = user?.displayName ?? "未登录"
            }
            guard preferences.syncNotificationsEnabled, await SyncNotifier.isDenied() else { return }
            preferences.syncNotificationsEnabled = false
            notificationsRefused = true
        }
        .navigationTitle("设置")
        .confirmationDialog("开启录完自动整理？", isPresented: $confirmingAutoProcess,
                            titleVisibility: .visible) {
            Button(AIConsent.autoProcess.button) {
                preferences.grant(.autoProcess)
                preferences.autoProcessEnabled = true
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(AIConsent.autoProcess.message)
        }
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension SettingsView {
    /// Turning the switch on asks for the system permission first; a refusal turns it back off.
    /// This phone, the user's service once it has a transcription model, the account in a build
    /// with a server (§7.3b).
    private var transcriptionPaths: [AIPath] {
        var paths: [AIPath] = [.onDevice]
        if !preferences.assistantTranscriptionModel.trimmingCharacters(in: .whitespaces).isEmpty,
           !preferences.assistantBaseURL.isEmpty { paths.append(.ownService) }
        if account != nil { paths.append(.account) }
        return paths
    }

    /// More than one way, or a stored default that is no longer offered and must be changeable.
    private var choosesTranscription: Bool {
        needsTranscriptionChoice || transcriptionPaths.count > 1
            || !transcriptionPaths.contains(preferences.defaultTranscriptionPath ?? .onDevice)
    }

    /// A phone that had 录完自动整理 on before there were default ways, with nothing chosen since:
    /// it keeps skipping transcription until the user picks one (AppEnvironment.automaticTranscriber).
    private var needsTranscriptionChoice: Bool {
        preferences.defaultTranscriptionPath == nil && preferences.autoTranscriptionSkippedBefore
    }

    /// A way to summarize exists (the user's service is filled in, or the build has the account),
    /// or a default was chosen that can still be put back to 第一次用时选.
    private var choosesSummary: Bool {
        !preferences.assistantBaseURL.isEmpty || account != nil || preferences.defaultSummaryPath != nil
    }

    private var summaryPaths: [AIPath] {
        var paths: [AIPath] = [.ownService]
        if account != nil { paths.append(.account) }
        return paths
    }

    /// Never chosen reads as 本机: that is what 转成文字 does then (§7.3b).
    private var transcriptionPathBinding: Binding<AIPath> {
        Binding(get: { preferences.defaultTranscriptionPath ?? .onDevice },
                set: { preferences.defaultTranscriptionPath = $0 })
    }


    /// 发言人区分（试验）(features.md X30, ADR-016): off by default; runs only on this device.
    @ViewBuilder private var speakerSection: some View {
        Section {
            Toggle("录完自动区分发言人", isOn: $preferences.speakerLabelsEnabled)
            NavigationLink(value: Route.voiceprints) {
                LabeledContent("说话人管理", value: preferences.voiceprintsEnabled ? "声纹认人已开" : "声纹认人已关")
            }
            LabeledContent("模型", value: speakerModels.statusText)
            switch speakerModels.state {
            case .missing, .failed:
                Button("下载模型（HuggingFace）") { speakerModels.download(mirror: false) }
                Button("下载模型（国内镜像）") { speakerModels.download(mirror: true) }
            case .downloading(let fraction):
                ProgressView(value: fraction)
                    .tint(Theme.accent)
                    .accessibilityLabel("模型下载进度")
            case .ready:
                Button("删除模型", role: .destructive) { confirmingModelRemoval = true }
            }
            if case .failed(let reason) = speakerModels.state {
                Text(reason)
                    .font(.footnote)
                    .foregroundStyle(Theme.inkMuted)
            }
        } header: {
            Text("发言人区分（试验）")
        } footer: {
            Text(preferences.speakerLabelsEnabled && !speakerModels.isReady
                 ? "要先下载模型（只需一次）才会自动区分。区分只在这部手机上进行，录音不会上传。"
                 : "转写完成后，按声音把文字稿分成「发言人 1」「发言人 2」等。只在这部手机上进行，录音不会上传；人多、声音相近时可能分错，可在录音详情里重新区分。")
        }
        .surfaceRows()
        .confirmationDialog("删除发言人区分模型？", isPresented: $confirmingModelRemoval, titleVisibility: .visible) {
            Button("删除模型", role: .destructive) { speakerModels.remove() }
        } message: {
            Text("已区分好的文字稿不受影响。之后要用，需要重新下载。")
        }
    }

    private var autoProcessBinding: Binding<Bool> {
        Binding(get: { preferences.autoProcessEnabled }, set: { on in
            if on, AIRoute.autoProcessNeedsConsent(transcribeDefault: preferences.defaultTranscriptionPath,
                                                   summarizeDefault: preferences.defaultSummaryPath,
                                                   consents: preferences.aiConsents) {
                confirmingAutoProcess = true
            } else {
                preferences.autoProcessEnabled = on
            }
        })
    }

    private var notificationsBinding: Binding<Bool> {
        Binding(get: { preferences.syncNotificationsEnabled }, set: { on in
            guard on else {
                preferences.syncNotificationsEnabled = false
                return
            }
            Task {
                let granted = await SyncNotifier.requestAuthorization()
                preferences.syncNotificationsEnabled = granted
                notificationsRefused = !granted
            }
        })
    }
}

/// P10 about: name, version, what it works with, open-source licenses. No update check:
/// TestFlight tells the user itself (ADR-004).
struct AboutView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 6) {
                    Text("闻笺").font(.title2.bold()).foregroundStyle(Theme.ink)
                    Text("版本 \(Self.version)").foregroundStyle(Theme.inkMuted)
                    // The only place the brand may appear (CLAUDE.md rule 5).
                    Text("适用于 D·NOTE 录音卡").foregroundStyle(Theme.inkMuted)
                }
                .font(.subheadline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
            }
            .surfaceRows()
            // Unofficial, and whose names are whose (#75 致谢与免责声明). The brand itself appears
            // only in the line above (CLAUDE.md rule 5).
            Section("声明") {
                Text("闻笺由独立开发者开发，不是录音卡厂商的官方 App，与厂商没有关联。录音卡的名称和商标归各自的所有者所有。")
                    .foregroundStyle(Theme.ink)
            }
            .surfaceRows()
            Section("开源许可") {
                NavigationLink("GRDB.swift") {
                    LicenseView(name: "GRDB.swift", text: Self.grdbLicense)
                }
                // Prompts and scene definitions adapted from it ship in the app (NOTICE); MIT asks
                // for its notice in every copy.
                NavigationLink("beanpod") {
                    LicenseView(name: "beanpod", text: Self.beanpodLicense)
                }
            }
            .surfaceRows()
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        .navigationTitle("关于")
        .navigationBarTitleDisplayMode(.inline)
    }

    static var version: String {
        let info = Bundle.main.infoDictionary
        let short = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(short) (\(build))"
    }

    static let grdbLicense = """
        Copyright (C) 2015-2025 Gwendal Roué

        Permission is hereby granted, free of charge, to any person obtaining a copy of this software and \
        associated documentation files (the "Software"), to deal in the Software without restriction, including \
        without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell \
        copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the \
        following conditions:

        The above copyright notice and this permission notice shall be included in all copies or substantial \
        portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT \
        LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO \
        EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER \
        IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR \
        THE USE OR OTHER DEALINGS IN THE SOFTWARE.
        """

    /// The repository's NOTICE, as it applies to the app.
    static let beanpodLicense = """
        录音场景分类，总结、改写、提问和跨录音提问的提示词，以及常见服务商地址列表，改编自 andyhuo520/beanpod（commit 0d00fab）；界面的底色、卡片样式、圆角和录音键样式参照它的 Theme.swift（commit 0e883bb）。代码由本项目重写。

        MIT License

        Copyright (c) 2026 berryxia

        Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

        The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
        """
}

private struct LicenseView: View {
    let name: String
    let text: String

    var body: some View {
        ScrollView {
            Text(text)
                .font(.footnote.monospaced())
                .foregroundStyle(Theme.ink)
                .textSelection(.enabled)
                .padding()
        }
        .background(Theme.paper)
        .navigationTitle(name)
        .navigationBarTitleDisplayMode(.inline)
    }
}
