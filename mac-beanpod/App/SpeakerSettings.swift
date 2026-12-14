import class AppModel.SpeakerModelSetup
import SwiftUI

/// 「录完自动区分发言人」 (闻笺 X30): the switch, and whether the speaker models are on this Mac.
/// The models download only when the user taps 「下载模型」 (the iPhone's `SpeakerModelSetup`);
/// with the switch on and no models, recordings are simply left as they are (`SpeakerRelabel`).
struct SpeakerSettingsRows: View {
    @Binding var enabled: Bool
    /// One for the app, so a download keeps showing its progress when Settings is reopened.
    private static let sharedSetup = SpeakerModelSetup()
    @State private var setup = SpeakerSettingsRows.sharedSetup

    var body: some View {
        SettingRow(icon: "person.2.wave.2", title: String(localized: "录完自动区分发言人"),
                   detail: String(localized: "转写完用这台 Mac 上的发言人模型重新区分谁在说话，全在本机完成，不联网。只给还没标过发言人的文字稿编号；你改过的名字、标过的发言人和文字都不动。没成功也不影响录音和文字稿。")) {
            Toggle("录完自动区分发言人", isOn: $enabled).labelsHidden().toggleStyle(.switch)
        }
        if enabled {
            SettingRow(icon: "shippingbox", title: String(localized: "发言人模型"), detail: modelDetail) {
                switch setup.state {
                case .missing, .failed:
                    if setup.isSupported {
                        Menu("下载模型") {
                            Button("从 HuggingFace 下载") { setup.download(mirror: false) }
                            Button("从国内镜像下载") { setup.download(mirror: true) }
                        }
                        .fixedSize()
                    }
                case .downloading(let fraction):
                    ProgressView(value: fraction).frame(width: 120)
                case .ready:
                    Text("已在本机").foregroundStyle(.secondary)
                }
            }
        }
    }

    private var modelDetail: String {
        guard setup.isSupported else { return String(localized: "这个系统版本不支持本机区分发言人。") }
        switch setup.state {
        case .missing: return String(localized: "还没在这台 Mac 上，开关暂不生效。点「下载模型」才会联网下载。")
        case .failed(let why): return why
        case .downloading: return String(localized: "正在下载，完成后新转写的录音会自动区分发言人。")
        case .ready: return String(localized: "新转写的录音会在纪要整理好后区分发言人。")
        }
    }
}
