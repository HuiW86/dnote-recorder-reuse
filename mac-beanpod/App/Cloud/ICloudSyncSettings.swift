import SwiftUI

/// 设置 → 连接 → iCloud 同步 (features.md X31, ADR-017): the same switch and words as the
/// iPhone's 设置 → iCloud 同步.
struct ICloudSyncGroup: View {
    @Environment(BeanStore.self) private var store
    @State private var confirmingOn = false
    @State private var confirmingOff = false
    @State private var showingDownloads = false

    var body: some View {
        @Bindable var cloud = store.cloud
        SettingsGroup(String(localized: "iCloud 同步"), footer: cloud.enabled
            ? String(localized: "录音、文字稿、纪要、重点标记和项目在登录同一个 Apple 账户的 iPhone 和 Mac 之间同步。关掉「同步音频」时只同步文字，另一台设备上的录音要等这里再打开才能播放。语音输入和只有文字的笔记留在这台 Mac 上。")
            : String(localized: "打开后，录音和文字存进你自己的 iCloud，iPhone 上的闻笺和这台 Mac 用同一个录音库。不经过闻笺的服务器，也不需要登录闻笺账号。")) {
            SettingRow(icon: "icloud", title: String(localized: "在 iPhone 和 Mac 之间同步"), detail: cloud.status) {
                Toggle("在 iPhone 和 Mac 之间同步", isOn: Binding(get: { cloud.enabled }, set: { on in
                    if on { confirmingOn = true } else { confirmingOff = true }
                }))
                .labelsHidden().toggleStyle(.switch)
            }
            if cloud.enabled {
                SettingRow(icon: "waveform", title: String(localized: "同步音频"), detail: String(localized: "Mac 上录的音频转成 AAC 再上传，一小时约 14 MB。")) {
                    Toggle("同步音频", isOn: $cloud.uploadsAudio).labelsHidden().toggleStyle(.switch)
                }
                SettingRow(icon: "arrow.triangle.2.circlepath", title: String(localized: "立即同步"),
                           detail: String(localized: "录音、录音卡和播放都不依赖 iCloud；没有网络时照常使用，联网后再同步。")) {
                    Button(cloud.syncing ? String(localized: "正在同步…") : String(localized: "立即同步")) {
                        Task { await cloud.syncNow() }
                    }
                    .disabled(cloud.syncing)
                }
                let downloads = cloud.audioDownloads
                if !downloads.items.isEmpty || !downloads.finished.isEmpty || downloads.isBusy {
                    SettingRow(icon: "icloud.and.arrow.down", title: String(localized: "另一台设备的录音"),
                               detail: downloads.items.isEmpty
                                   ? String(localized: "音频都下载好了，在录音库里。")
                                   : String(localized: "\(downloads.items.count) 条只同步了文字，下载音频后才能在这台 Mac 上播放。")) {
                        Button(downloads.isBusy ? String(localized: "正在下载…") : String(localized: "查看")) {
                            showingDownloads = true
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingDownloads) { MirrorAudioDownloadsSheet() }
        .confirmationDialog("打开 iCloud 同步？", isPresented: $confirmingOn, titleVisibility: .visible) {
            Button("打开") { cloud.setEnabled(true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("录音和文字稿会存进你的 iCloud，占用 iCloud 空间。中国大陆的 Apple 账户，iCloud 由云上贵州运营。")
        }
        .confirmationDialog("关闭 iCloud 同步？", isPresented: $confirmingOff, titleVisibility: .visible) {
            Button("关闭，iCloud 里的副本留着") { Task { await cloud.stop(deleteFromICloud: false) } }
            Button("关闭，并删掉 iCloud 里的副本", role: .destructive) {
                Task { await cloud.stop(deleteFromICloud: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这台 Mac 上的录音都会留着。删掉 iCloud 里的副本后，其他设备也不再从 iCloud 收到这些录音，它们自己已有的不受影响。")
        }
    }
}
