import Foundation
import Glossary
import Observation

/// 用户可调的选项，存在 UserDefaults 里。
@Observable
final class AppSettings {
    enum Engine: String, CaseIterable, Identifiable {
        case qwen, apple, cloud
        var id: String { rawValue }
        var name: String {
            switch self {
            case .qwen: String(localized: "Qwen3‑ASR（本机）")
            case .apple: String(localized: "系统语音识别")
            case .cloud: String(localized: "云端转写")
            }
        }
        /// 这台机器上能选的引擎。手机上跑不动本机模型。
        static var available: [Engine] {
            #if os(macOS)
            [.qwen, .apple, .cloud]
            #else
            [.cloud, .apple]
            #endif
        }
    }

    enum Appearance: String, CaseIterable, Identifiable {
        case system, light, dark
        var id: String { rawValue }
        var name: String { self == .system ? String(localized: "跟随系统") : self == .light ? String(localized: "浅色") : String(localized: "深色") }
    }

    /// 从链接导入视频时，要不要连画面一起留着。
    enum KeepVideo: String, CaseIterable, Identifiable {
        case short, always, never
        var id: String { rawValue }
        var name: String {
            switch self {
            case .short: String(localized: "短视频")
            case .always: String(localized: "都保留")
            case .never: String(localized: "都不保留")
            }
        }
    }
    /// 「短视频」的界线：这么长以内的视频保留画面。
    static let shortVideoSeconds: TimeInterval = 5 * 60

    /// 整理纪要用哪边的模型。
    enum AnalysisMode: String, CaseIterable, Identifiable {
        case auto, cloud, local
        var id: String { rawValue }
        var name: String {
            switch self {
            case .auto: String(localized: "云端优先，连不上时用本机")
            case .cloud: String(localized: "只用云端")
            case .local: String(localized: "只用本机")
            }
        }
    }

    var analysisMode: AnalysisMode { didSet { save("analysisMode", analysisMode.rawValue) } }
    var appearance: Appearance { didSet { save("appearance", appearance.rawValue) } }
    var profession: Profession { didSet { save("profession", profession.rawValue) } }
    /// 纪要写多细：按时长自动（默认）、精简、详尽
    var summaryDetail: SummaryDetail { didSet { save("summaryDetail", summaryDetail.rawValue) } }
    /// 生成纪要时用纪要标题替换录音名（自己改过的名字不动）
    var autoTitleOnSummary: Bool { didSet { save("autoTitleOnSummary", autoTitleOnSummary) } }
    var engine: Engine { didSet { save("engine", engine.rawValue) } }
    var language: String { didSet { save("language", language) } }
    var autoProcess: Bool { didSet { save("autoProcess", autoProcess) } }
    /// MCP 的网址入口（http://127.0.0.1:8792/mcp）。默认关：它不校验调用方，这台 Mac 上的其他账户也能读到录音
    /// （#181 审查）。只给只认网址的工具用；命令行方式（stdio）不受影响。
    var httpMCP: Bool { didSet { save("httpMCP", httpMCP) } }
    /// 录完一条就自动从录音豆下载。
    var autoDownload: Bool { didSet { save("autoDownload", autoDownload) } }
    /// 录完一条先问一句「留着还是不要」。
    var askKeep: Bool { didSet { save("askKeep", askKeep) } }
    /// 录音时边录边出字。
    var liveTranscribe: Bool { didSet { save("liveTranscribe", liveTranscribe) } }
    /// 边录边总结（闻笺 X33）：实时出字时每隔几分钟更新「到目前为止」的要点。
    var livePoints: Bool { didSet { save("livePoints", livePoints) } }
    /// 录完自动区分发言人（闻笺 X30）：转写完用本机已有的分离模型重算发言人，默认关；不下载模型（`SpeakerRelabel`）。
    var autoSpeakers: Bool { didSet { save("autoSpeakers", autoSpeakers) } }
    /// 术语与人名词库（X23，ADR-015，prd.md §5.15）：和 iPhone、ReviveMac 同一套 `Glossary` 规则，
    /// 存在录音库旁边的 glossary.json（`GlossaryFile`），由 `BeanStore` 启动时 `openGlossary` 读进来。
    /// 只能经 `changeGlossary` 改：先写盘，写成了才换掉内存里的这份。
    private(set) var glossary = Glossary()
    /// glossary.json 的位置；nil 时（还没打开，或文件读不了又挪不开）改动一律拒绝，不只改内存。
    private(set) var glossaryURL: URL?

    /// 启动时读 glossary.json：还没有这个文件、也从没迁移过时，把 `defaults` 里的旧纠错词库迁进来、
    /// 马上写盘，并在 `defaults` 里记下已迁移（`GlossaryFile.migratedKey`），以后不再迁。
    @discardableResult
    func openGlossary(at url: URL, defaults: UserDefaults, now: Date = .now) -> GlossaryFile.Outcome {
        use(GlossaryFile.load(at: url, defaults: defaults, now: now), at: url)
    }

    /// 同上，旧纠错词库和「迁移过没有」直接给出（测试用，不碰 UserDefaults）。
    @discardableResult
    func openGlossary(at url: URL, legacy: [(wrong: String, right: String)], alreadyMigrated: Bool = false,
                      now: Date = .now) -> GlossaryFile.Outcome {
        use(GlossaryFile.load(at: url, legacy: legacy, alreadyMigrated: alreadyMigrated, now: now), at: url)
    }

    private func use(_ loaded: (Glossary, GlossaryFile.Outcome), at url: URL) -> GlossaryFile.Outcome {
        glossary = loaded.0
        glossaryURL = loaded.1.writable ? url : nil
        return loaded.1
    }

    /// 用 `Glossary` 自己的方法改词库，改完写盘。`body` 抛错、没有可写的文件
    /// （`GlossaryFileError.notWritable`）或写盘失败时什么都不变，错误抛给调用方，由界面说「没保存」。
    @discardableResult
    func changeGlossary<T>(_ body: (inout Glossary) throws -> T) throws -> T {
        guard let glossaryURL else { throw GlossaryFileError.notWritable }
        var copy = glossary
        let result = try body(&copy)
        guard copy != glossary else { return result }
        try GlossaryFile.save(copy, to: glossaryURL)
        glossary = copy
        return result
    }

    /// 转写时提示给识别引擎的热词（ADR-015 第 9 条）：只取「ASR 热词提示」开着的词条，人名在前、
    /// 确认过的在前、最近改过的在前（`Glossary.hotwordTerms`）。截断交给各引擎（`Hotwords.fit`）。
    var hotwords: [String] { glossary.hotwordTerms.map(\.canonical) }
    /// 实验：本机 Qwen3‑ASR 转写时把热词放进 system 上下文。默认关。
    var qwenHotwords: Bool { didSet { save("qwenHotwords", qwenHotwords) } }
    /// 给本机 Qwen3‑ASR 的热词上下文：开关关着或词库是空的时为 nil（请求和以前一样）。
    /// 整条录音、按键听写、实时字幕三条路径都用它，开关对三条路径一起生效。
    var qwenContext: String? { Self.qwenContext(enabled: qwenHotwords, hotwords: hotwords) }

    nonisolated static func qwenContext(enabled: Bool, hotwords: [String]) -> String? {
        enabled ? Hotwords.prompt(hotwords, .qwenContext) : nil
    }
    /// 转写后自动检查术语（X23，ADR-015 第 3 条）：词库里有可能听错的词时，把那几句交给分析模型裁决。默认开；
    /// 没有候选时不发任何请求。关掉后只能在文字稿里手动「检查术语」。
    var autoTermCheck: Bool { didSet { save("autoTermCheck", autoTermCheck) } }
    /// 实时字幕里去掉语气词。
    var liveTidy: Bool { didSet { save("liveTidy", liveTidy) } }
    var liveFontSize: Double { didSet { save("liveFontSize", liveFontSize) } }
    /// 语音输入：按住右 Option 说话，松开把文字打进当前 App。
    var dictationEnabled: Bool { didSet { save("dictationEnabled", dictationEnabled) } }
    /// 语音输入时用分析模型把口语理顺。更通顺，但要多等几秒。
    /// 按住哪个键说话。存的是按键码，默认右 Option（61）。
    var dictationKey: Int { didSet { save("dictationKey", dictationKey) } }
    var dictationPolish: Bool { didSet { save("dictationPolish", dictationPolish) } }
    /// 语音输入说的话，同时记进侧栏的「语音输入」（默认开）。不进录音列表。
    var dictationSave: Bool { didSet { save("dictationSave", dictationSave) } }
    /// 语音输入的原声留几天，到期只删声音、文字一直留着。0 = 一直留着。
    var dictationAudioDays: Int { didSet { save("dictationAudioDays", dictationAudioDays) } }
    /// 知识库（和 AI 助手的查询）里也搜语音输入说过的话（默认不搜）。
    var dictationInKnowledge: Bool { didSet { save("dictationInKnowledge", dictationInKnowledge) } }
    /// 给录音豆起的名字。只存在这台 Mac 上，设备本身不支持改名。
    var deviceAlias: String { didSet { save("deviceAlias", deviceAlias) } }

    /// 分析模型：任何兼容 OpenAI 接口的服务，本机的 Ollama、LM Studio 或云端都行。
    var llmBaseURL: String { didSet { save("llmBaseURL", llmBaseURL) } }
    var llmModel: String { didSet { save("llmModel", llmModel) } }
    /// 密钥存在钥匙串里（Keychain.swift），不进 UserDefaults。
    var llmKey: String { didSet { Keychain.set(llmKey, for: "llmKey") } }

    /// 翻译：译成什么语言、默认用哪种风格、自定义风格的提示词、外语素材导入后要不要自动翻译。
    var translateTo: String { didSet { save("translateTo", translateTo) } }
    var translateStyle: TranslateStyle { didSet { save("translateStyle", translateStyle.rawValue) } }
    var translatePrompt: String { didSet { save("translatePrompt", translatePrompt) } }
    var autoTranslate: Bool { didSet { save("autoTranslate", autoTranslate) } }
    /// 剪贴板里出现视频链接时提示导入。
    var watchClipboard: Bool { didSet { save("watchClipboard", watchClipboard) } }
    /// 视频素材保留画面的规则（默认：5 分钟以内的保留 720p 画面）。
    var keepVideo: KeepVideo { didSet { save("keepVideo", keepVideo.rawValue) } }

    /// 云端转写：任何兼容 OpenAI「/audio/transcriptions」接口的服务。
    var asrBaseURL: String { didSet { save("asrBaseURL", asrBaseURL) } }
    var asrModel: String { didSet { save("asrModel", asrModel) } }
    var asrKey: String { didSet { Keychain.set(asrKey, for: "asrKey") } }
    var asrConfig: ASRConfig? {
        asrBaseURL.isEmpty || asrModel.isEmpty ? nil : ASRConfig(baseURL: asrBaseURL, model: asrModel, key: asrKey)
    }

    var llamaServerPath: String { didSet { save("llamaServerPath", llamaServerPath) } }
    var exportFolder: String { didSet { save("exportFolder", exportFolder) } }

    var llmConfigured: Bool { !llmBaseURL.isEmpty && !llmModel.isEmpty }
    var llmIsLocal: Bool { llmBaseURL.contains("127.0.0.1") || llmBaseURL.contains("localhost") }

    init() {
        let d = UserDefaults.standard
        analysisMode = AnalysisMode(rawValue: d.string(forKey: "analysisMode") ?? "") ?? .auto
        #if os(macOS)
        appearance = Appearance(rawValue: d.string(forKey: "appearance") ?? "") ?? .dark
        #else
        appearance = Appearance(rawValue: d.string(forKey: "appearance") ?? "") ?? .system
        #endif
        profession = Profession(rawValue: d.string(forKey: "profession") ?? "") ?? .general
        summaryDetail = SummaryDetail(rawValue: d.string(forKey: "summaryDetail") ?? "") ?? .auto
        autoTitleOnSummary = d.object(forKey: "autoTitleOnSummary") as? Bool ?? true
        #if os(macOS)
        engine = Engine(rawValue: d.string(forKey: "engine") ?? "") ?? .qwen
        #else
        engine = Engine(rawValue: d.string(forKey: "engine") ?? "") ?? .cloud
        #endif
        language = d.string(forKey: "language") ?? "zh-CN"
        autoProcess = d.object(forKey: "autoProcess") as? Bool ?? true
        httpMCP = d.object(forKey: "httpMCP") as? Bool ?? false
        autoDownload = d.object(forKey: "autoDownload") as? Bool ?? true
        liveTranscribe = d.object(forKey: "liveTranscribe") as? Bool ?? true
        livePoints = d.object(forKey: "livePoints") as? Bool ?? true
        autoSpeakers = d.object(forKey: "autoSpeakers") as? Bool ?? false
        askKeep = d.object(forKey: "askKeep") as? Bool ?? true
        liveFontSize = d.object(forKey: "liveFontSize") as? Double ?? 22
        liveTidy = d.object(forKey: "liveTidy") as? Bool ?? true
        qwenHotwords = d.object(forKey: "qwenHotwords") as? Bool ?? false
        autoTermCheck = d.object(forKey: "autoTermCheck") as? Bool ?? true
        dictationEnabled = d.object(forKey: "dictationEnabled") as? Bool ?? false
        dictationPolish = d.object(forKey: "dictationPolish") as? Bool ?? false
        dictationSave = d.object(forKey: "dictationSave") as? Bool ?? true
        dictationAudioDays = d.object(forKey: "dictationAudioDays") as? Int ?? 30
        dictationInKnowledge = d.object(forKey: "dictationInKnowledge") as? Bool ?? false
        dictationKey = d.object(forKey: "dictationKey") as? Int ?? 61
        deviceAlias = d.string(forKey: "deviceAlias") ?? ""
        llmBaseURL = d.string(forKey: "llmBaseURL") ?? ""
        llmModel = d.string(forKey: "llmModel") ?? ""
        llmKey = Keychain.migrate("llmKey")
        translateTo = d.string(forKey: "translateTo") ?? "简体中文"
        translateStyle = TranslateStyle(rawValue: d.string(forKey: "translateStyle") ?? "") ?? .general
        translatePrompt = d.string(forKey: "translatePrompt") ?? ""
        autoTranslate = d.object(forKey: "autoTranslate") as? Bool ?? true
        watchClipboard = d.object(forKey: "watchClipboard") as? Bool ?? true
        keepVideo = KeepVideo(rawValue: d.string(forKey: "keepVideo") ?? "") ?? .short
        asrBaseURL = d.string(forKey: "asrBaseURL") ?? ""
        asrModel = d.string(forKey: "asrModel") ?? ""
        asrKey = Keychain.migrate("asrKey")
        llamaServerPath = d.string(forKey: "llamaServerPath") ?? ""
        exportFolder = d.string(forKey: "exportFolder") ?? ""
    }

    private func save(_ key: String, _ value: Any) { UserDefaults.standard.set(value, forKey: key) }

    /// 整理用的云端服务预设。都是兼容 OpenAI 接口的地址（11-15 逐个探测过：不带密钥时都回 401，地址是对的）。
    /// model 是选了这家之后先填上的模型，空着就让用户从列表里挑；keyPage 是「去获取密钥」打开的页面。
    struct Provider: Identifiable, Hashable {
        var name: String
        var url: String
        var model = ""
        var keyPage = ""
        var local = false
        var id: String { url }
        var badge: String { String(name.first(where: { $0.isLetter && $0.isASCII }) ?? name.first ?? "?").uppercased() }
    }

    static let presets: [Provider] = [
        Provider(name: String(localized: "小米 MiMo"), url: "https://api.xiaomimimo.com/v1", model: "mimo-v2.6-pro", keyPage: "https://platform.xiaomimimo.com"),
        Provider(name: "DeepSeek", url: "https://api.deepseek.com/v1", model: "deepseek-chat", keyPage: "https://platform.deepseek.com/api_keys"),
        Provider(name: String(localized: "通义千问"), url: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-plus", keyPage: "https://bailian.console.aliyun.com"),
        Provider(name: "Kimi", url: "https://api.moonshot.cn/v1", keyPage: "https://platform.moonshot.cn/console/api-keys"),
        Provider(name: String(localized: "豆包"), url: "https://ark.cn-beijing.volces.com/api/v3", keyPage: "https://console.volcengine.com/ark"),
        Provider(name: String(localized: "智谱 GLM"), url: "https://open.bigmodel.cn/api/paas/v4", keyPage: "https://open.bigmodel.cn"),
        Provider(name: "MiniMax", url: "https://api.minimaxi.com/v1", keyPage: "https://platform.minimaxi.com"),
        Provider(name: String(localized: "硅基流动"), url: "https://api.siliconflow.cn/v1", keyPage: "https://cloud.siliconflow.cn/account/ak"),
        Provider(name: "OpenRouter", url: "https://openrouter.ai/api/v1", keyPage: "https://openrouter.ai/keys"),
        Provider(name: "Gemini", url: "https://generativelanguage.googleapis.com/v1beta/openai", keyPage: "https://aistudio.google.com/apikey"),
        Provider(name: "Claude", url: "https://api.anthropic.com/v1", keyPage: "https://console.anthropic.com/settings/keys"),
        Provider(name: "OpenAI", url: "https://api.openai.com/v1", keyPage: "https://platform.openai.com/api-keys"),
        Provider(name: String(localized: "本机 Ollama"), url: "http://127.0.0.1:11434/v1", local: true),
        Provider(name: String(localized: "本机 LM Studio"), url: "http://127.0.0.1:1234/v1", local: true),
    ]
}
