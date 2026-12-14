import SwiftUI

/// 设置 → 连接 → iCloud 同步 → 另一台设备的录音: recordings whose text came over from the iPhone
/// and whose audio is downloaded when asked (ADR-017 decision 6). One at a time; each lands in the
/// library once it is downloaded.
struct MirrorAudioDownloadsSheet: View {
    @Environment(BeanStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let downloads = store.cloud.audioDownloads
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("另一台设备的录音").font(.title2.bold())
                Text("这些录音的文字已经同步过来，音频还在 iCloud 里。下载后会出现在录音库里，可以在这台 Mac 上播放；没有网络时，已经在这台 Mac 上的录音照常播放和导出。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let progress = downloads.progress {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在下载第 \(progress.current) 条，共 \(progress.total) 条").font(.callout)
                }
            }
            if downloads.items.isEmpty && downloads.finished.isEmpty {
                Text(downloads.isAvailable ? "没有等待下载的音频。" : "iCloud 同步没有打开。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                List {
                    if !downloads.items.isEmpty {
                        Section("等待下载") {
                            ForEach(downloads.items) { item in
                                row(item, phase: downloads.phases[item.id], downloads: downloads)
                            }
                        }
                    }
                    if !downloads.finished.isEmpty {
                        Section("已放进录音库") {
                            ForEach(downloads.finished) { item in
                                MirrorAudioItemLabel(item: item)
                            }
                        }
                    }
                }
                .frame(minHeight: 220)
            }
            HStack {
                Button("全部下载") { downloads.downloadAll() }
                    .disabled(!downloads.isAvailable
                        || downloads.items.allSatisfy { downloads.phases[$0.id]?.isActive == true })
                Spacer()
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .onAppear { downloads.refresh() }
    }

    @ViewBuilder
    private func row(_ item: MirrorAudioDownloads.Item, phase: MirrorAudioDownloads.Phase?,
                     downloads: MirrorAudioDownloads) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                MirrorAudioItemLabel(item: item)
                if case let .failed(message, _)? = phase {
                    Text(message).font(.caption).foregroundStyle(Theme.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            switch phase {
            case .queued?:
                Text("排队中").font(.callout).foregroundStyle(.secondary)
            case .downloading?:
                ProgressView().controlSize(.small)
            case .importing?:
                Text("正在放进录音库…").font(.callout).foregroundStyle(.secondary)
            case let .failed(_, canRetry)?:
                // Not retryable (sync off, another account): asking again is a new ask, not a retry.
                Button(canRetry ? LocalizedStringKey("重试") : action(item)) { downloads.download(item.id) }
                    .disabled(!downloads.isAvailable)
            case nil:
                Button(action(item)) { downloads.download(item.id) }.disabled(!downloads.isAvailable)
            }
        }
    }

    private func action(_ item: MirrorAudioDownloads.Item) -> LocalizedStringKey {
        item.downloaded ? "放进录音库" : "下载"
    }
}

private struct MirrorAudioItemLabel: View {
    let item: MirrorAudioDownloads.Item

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title).lineLimit(1)
            Text("\(item.startedAt.formatted(date: .abbreviated, time: .shortened)) · \(Duration.milliseconds(item.durationMs).formatted(.time(pattern: .hourMinuteSecond)))")
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}
