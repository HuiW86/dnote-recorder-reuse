#if DEBUG
import AppModel
import CardLink
import SwiftUI

/// The D·NOTE card on beanpod's 设备 page (docs/adr/014), in beanpod's card style. Ported from
/// the old Mac app's card strip (app/ReviveMac/CardViews.swift): this Mac only copies, never
/// deletes from the card, and leaves the card's pairing with the iPhone alone.
struct DNotePanel: View {
    @Environment(BeanStore.self) private var store
    @State private var connecting = false
    @State private var busyLibrary = false

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                if let error = store.dnote.libraryError {
                    headerRow(
                        subtitle: String(localized: "同步库打不开"),
                        statusColor: Theme.amber,
                        syncing: false
                    ) {
                        EmptyView()
                    }
                    Label("录音卡的同步库打不开：\(error)", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                } else if let cards = store.dnote.cards, cards.card != nil {
                    DNoteBoundStatus(model: cards, connecting: $connecting)
                    DNoteCopyOnlyNote()
                } else {
                    // Unbound state (either before first connect or after cancelling the sheet):
                    // show a single clean title and "连接录音卡…", never a duplicate title or "换一张卡…".
                    headerRow(
                        subtitle: String(localized: "未连接"),
                        statusColor: .secondary.opacity(0.5),
                        syncing: false
                    ) {
                        Button("连接录音卡…") {
                            if store.dnote.startCards() != nil { connecting = true } else { busyLibrary = true }
                        }
                        .buttonStyle(.glassProminent).tint(Theme.accent)
                    }
                    DNoteCopyOnlyNote()
                    if busyLibrary {
                        Text("录音卡的同步库正被别的程序使用，稍后再点一次。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .sheet(isPresented: $connecting) {
            if let cards = store.dnote.cards { DNoteConnectSheet(model: cards) }
        }
    }

    @ViewBuilder
    private func headerRow<Actions: View>(
        subtitle: String,
        statusColor: Color,
        syncing: Bool,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: Recording.Source.dnote.icon)
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(Theme.warm700)
                .frame(width: 40, height: 40)
                .background(Theme.warm100, in: .rect(cornerRadius: Theme.Radius.card))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text("录音卡").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.warm900)
                    Text("适用于 D·NOTE")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 2)
                        .background(Theme.warm100, in: .rect(cornerRadius: Theme.Radius.chip))
                }
                HStack(spacing: 6) {
                    if syncing {
                        ProgressView().controlSize(.mini)
                    } else {
                        Circle().fill(statusColor).frame(width: 7, height: 7).accessibilityHidden(true)
                    }
                    Text(subtitle).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 12)
            actions()
        }
    }
}

private struct DNoteBoundStatus: View {
    let model: CardCopyModel
    @Binding var connecting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: Recording.Source.dnote.icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(model.isConnected ? Theme.amber : Theme.warm700)
                    .frame(width: 40, height: 40)
                    .background((model.isConnected ? Theme.amber.opacity(0.16) : Theme.warm100), in: .rect(cornerRadius: Theme.Radius.card))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(model.card?.name ?? String(localized: "录音卡"))
                            .font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.warm900).lineLimit(1)
                        Text("适用于 D·NOTE")
                            .font(.caption).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Theme.warm100, in: .rect(cornerRadius: Theme.Radius.chip))
                    }
                    HStack(spacing: 6) {
                        if model.engine.isRunning {
                            ProgressView().controlSize(.mini)
                        } else {
                            Circle()
                                .fill(model.isConnected ? Theme.ok : Color.secondary.opacity(0.5))
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                        Text(statusSummary)
                            .font(.callout).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 12)
                HStack(spacing: 8) {
                    if model.isConnected {
                        Button("立即同步") { model.syncNow() }
                            .disabled(model.engine.isRunning)
                    }
                    if model.isConnected || model.linkState == .connecting {
                        Button("断开") { model.disconnect() }
                    } else {
                        Button("连接") { model.connectRememberedCard(afterUserChoice: true) }
                            .buttonStyle(.glassProminent).tint(Theme.accent)
                    }
                    Button("换一张卡…") { connecting = true }
                }
            }
            // Firmware other than v1.50 is said, never blocked (CLAUDE.md rule 7).
            if model.unverifiedFirmware != nil {
                Label(FirmwareText.unverified, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var statusSummary: String {
        if model.isConnected, let battery = model.info?.battery {
            return "\(model.statusText) · \(battery)%"
        }
        return model.statusText
    }
}

/// Card recordings are only copied; the app never transcribes or summarizes one on its own
/// (docs/adr/014): the first connect brings every recording already on the card.
private struct DNoteCopyOnlyNote: View {
    var body: some View {
        Text("录音卡的录音只复制到这台 Mac，不会自动转写，也不会发给任何服务。需要时打开那条录音，点「转写并整理」。")
            .font(.caption).foregroundStyle(.tertiary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// Finds cards nearby and connects the chosen one; closes once it is connected.
private struct DNoteConnectSheet: View {
    let model: CardCopyModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接录音卡").font(.title2.weight(.semibold))
            Text("按一下卡上的录音键唤醒它。这台 Mac 只把卡上的录音复制过来：不会删除卡上的录音，也不会改动卡和 iPhone 的配对。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("iPhone 连着这张卡时，Mac 找不到它：先在 iPhone 的「录音卡」页点「断开连接」。")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let problem = model.bluetoothProblem {
                Label(problem.userText ?? String(localized: "蓝牙暂时不可用"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if model.candidates.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在找附近的录音卡…").foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                List(model.candidates) { candidate in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(candidate.displayName)
                            Text(candidate.firmwareUnverified
                                 ? "电量 \(candidate.battery)% · 固件 \(candidate.firmware)（未验证）"
                                 : "电量 \(candidate.battery)% · 固件 \(candidate.firmware)")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("连接") { Task { await model.connect(candidate) } }
                            .disabled(model.choosing != nil)
                    }
                    .padding(.vertical, 2)
                }
                .frame(minHeight: 120)
            }
            if let error = model.errorText {
                Text(error).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("取消", role: .cancel) {
                    model.cancelConnect()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { model.startScan() }
        .onDisappear {
            if model.isScanning { model.stopScan() }
            // Esc or closing the sheet cancels too; a card already connected stays.
            if !model.isConnected { model.cancelConnect() }
        }
        .onChange(of: model.isConnected) { _, connected in
            if connected { dismiss() }
        }
    }
}
#endif
