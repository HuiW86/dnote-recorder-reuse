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

    /// The same name and badge in every state (#199).
    static var title: String { String(localized: "录音卡") }
    static var badge: String { String(localized: "适用于 D·NOTE") }
    static var hint: String {
        String(localized: "按一下卡上的录音键唤醒它；若 iPhone 连着它，请先在 iPhone 的「录音卡」页点「断开连接」。")
    }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                if let error = store.dnote.libraryError {
                    DeviceCardHeader(icon: Recording.Source.dnote.icon, title: Self.title, badge: Self.badge,
                                     status: .warning, statusText: String(localized: "同步库打不开")) {
                        EmptyView()
                    }
                    Label("录音卡的同步库打不开：\(error)", systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(.orange)
                } else if let cards = store.dnote.cards, cards.card != nil {
                    DNoteBoundStatus(model: cards, connecting: $connecting)
                    if !cards.isConnected, cards.linkState != .connecting { DeviceCardHint(text: Self.hint) }
                    DNoteCopyOnlyNote()
                } else {
                    // Unbound (before the first connect, or after cancelling the sheet): one header and
                    // 开始搜索, like the other hardware cards; the search itself runs in the sheet.
                    DeviceCardHeader(icon: Recording.Source.dnote.icon, title: Self.title, badge: Self.badge,
                                     status: .idle, statusText: String(localized: "未连接")) {
                        Button("开始搜索") {
                            if store.dnote.startCards() != nil { connecting = true } else { busyLibrary = true }
                        }
                    }
                    DeviceCardHint(text: Self.hint)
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
}

private struct DNoteBoundStatus: View {
    let model: CardCopyModel
    @Binding var connecting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            DeviceCardHeader(icon: Recording.Source.dnote.icon, title: DNotePanel.title, badge: DNotePanel.badge,
                             status: status, statusText: statusSummary) {
                if model.isConnected {
                    Button("立即同步") { model.syncNow() }
                        .disabled(model.engine.isRunning)
                }
                if model.isConnected || model.linkState == .connecting {
                    Button("断开") { model.disconnect() }
                } else {
                    Button("连接") { model.connectRememberedCard(afterUserChoice: true) }
                }
                Button("换一张卡…") { connecting = true }
            }
            // Firmware other than v1.50 is said, never blocked (CLAUDE.md rule 7).
            if model.unverifiedFirmware != nil {
                Label(FirmwareText.unverified, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var status: DeviceCardStatus {
        if model.bluetoothProblem != nil { return .warning }
        if model.engine.isRunning || (!model.isConnected && model.linkState == .connecting) { return .busy }
        return model.isConnected ? .connected : .idle
    }

    /// The card's own name moves to the status line, so the title reads 录音卡 in every state.
    private var statusSummary: String {
        var parts: [String] = []
        if let name = model.card?.name, !name.isEmpty { parts.append(name) }
        parts.append(model.statusText)
        if model.isConnected, let battery = model.info?.battery { parts.append("\(battery)%") }
        return parts.joined(separator: " · ")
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
                    Text("正在搜索附近的录音卡…").foregroundStyle(.secondary)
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
