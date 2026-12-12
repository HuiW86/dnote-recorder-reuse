import AppModel
import SwiftUI

/// 设置 → iCloud 同步 (features.md X31, ADR-017): this phone's library and the Mac's through the
/// user's own iCloud. Off until turned on here; the card never needs it.
struct ICloudSyncView: View {
    let env: AppEnvironment
    @State private var confirmingOn = false
    @State private var confirmingOff = false
    @State private var syncing = false

    var body: some View {
        @Bindable var preferences = env.preferences
        List {
            Section {
                Toggle("在 iPhone 和 Mac 之间同步", isOn: enabledBinding)
                if preferences.iCloudSyncEnabled {
                    Toggle("同步音频", isOn: $preferences.iCloudSyncAudio)
                }
            } footer: {
                Text(preferences.iCloudSyncEnabled
                     ? "录音、文字稿、纪要、章节、笔记和文件夹在登录同一个 Apple 账户的设备之间同步。关掉「同步音频」时只同步文字，另一台设备上的录音要等这里再打开才能播放。"
                     : "打开后，录音和文字存进你自己的 iCloud，在登录同一个 Apple 账户的 iPhone 和 Mac 上是同一个录音库。不经过闻笺的服务器，也不需要登录闻笺账号。")
            }
            .surfaceRows()
            if preferences.iCloudSyncEnabled {
                Section {
                    Button(syncing ? "正在同步…" : "立即同步") {
                        syncing = true
                        Task {
                            await env.syncICloudNow()
                            syncing = false
                        }
                    }
                    .disabled(syncing)
                    if let status = env.iCloudStatus {
                        Text(status).foregroundStyle(Theme.inkMuted)
                    }
                } footer: {
                    Text("录音卡的连接、录音、同步到手机和播放都不依赖 iCloud；没有网络时照常使用，联网后再同步。")
                }
                .surfaceRows()
            }
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        .navigationTitle("iCloud 同步")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("打开 iCloud 同步？", isPresented: $confirmingOn, titleVisibility: .visible) {
            Button("打开") { env.setICloudSync(true) }
            Button("取消", role: .cancel) {}
        } message: {
            Text("录音和文字稿会存进你的 iCloud，占用 iCloud 空间。中国大陆的 Apple 账户，iCloud 由云上贵州运营。")
        }
        .confirmationDialog("关闭 iCloud 同步？", isPresented: $confirmingOff, titleVisibility: .visible) {
            Button("关闭，iCloud 里的副本留着") { Task { await env.stopICloudSync(deleteFromICloud: false) } }
            Button("关闭，并删掉 iCloud 里的副本", role: .destructive) {
                Task { await env.stopICloudSync(deleteFromICloud: true) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("这部手机上的录音都会留着。删掉 iCloud 里的副本后，其他设备也不再从 iCloud 收到这些录音，它们自己已有的不受影响。")
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(get: { env.preferences.iCloudSyncEnabled }, set: { on in
            if on { confirmingOn = true } else { confirmingOff = true }
        })
    }
}
