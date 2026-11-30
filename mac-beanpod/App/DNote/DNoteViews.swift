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
        Card(title: String(localized: "录音卡"), icon: "rectangle.portrait") {
            if let error = store.dnote.libraryError {
                Label("录音卡的同步库打不开：\(error)", systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
            } else if let cards = store.dnote.cards {
                DNoteStatus(model: cards, connecting: $connecting)
                DNoteAutoProcess(bridge: store.dnote)
            } else {
                Text("适用于 D·NOTE 录音卡。把卡上的录音复制到这台 Mac：不会删卡上的录音，也不影响卡和 iPhone 的配对。复制过来的录音和其他录音一样转写、整理。")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("连接录音卡…") {
                        if store.dnote.startCards() != nil { connecting = true } else { busyLibrary = true }
                    }
                    .buttonStyle(.borderedProminent)
                }
                if busyLibrary {
                    Text("录音卡的同步库正被别的程序使用，稍后再点一次。")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $connecting) {
            if let cards = store.dnote.cards { DNoteConnectSheet(model: cards) }
        }
    }
}

private struct DNoteStatus: View {
    let model: CardCopyModel
    @Binding var connecting: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle()
                    .fill(model.isConnected ? Theme.ok : Color.secondary)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
                Text(model.card?.name ?? String(localized: "录音卡")).font(.headline).lineLimit(1)
                if model.isConnected, let battery = model.info?.battery {
                    Text("\(battery)%").font(.caption).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
                Button("立即同步") { model.syncNow() }
                    .disabled(!model.isConnected || model.engine.isRunning)
                if model.isConnected || model.linkState == .connecting {
                    Button("断开") { model.disconnect() }
                } else if model.card != nil {
                    Button("连接") { model.connectRememberedCard(afterUserChoice: true) }
                }
                Button("换一张卡…") { connecting = true }
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if model.engine.isRunning { ProgressView().controlSize(.small) }
                Text(model.statusText)
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            // Firmware other than v1.50 is said, never blocked (CLAUDE.md rule 7).
            if model.unverifiedFirmware != nil {
                Label(FirmwareText.unverified, systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

/// Whether card recordings are transcribed and summarized as they arrive. Off by default: the
/// first connect brings every recording already on the card (#181 review).
private struct DNoteAutoProcess: View {
    @Bindable var bridge: DNoteBridge

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("复制过来后自动转写并整理", isOn: $bridge.autoProcess)
            Text(bridge.autoProcess
                 ? "复制过来的每条录音（包括卡上原有的全部录音）会按「设置」里的转写和整理方式处理；用的是云端服务时，音频或文字稿会发给那家服务。"
                 : "关着时只复制到这台 Mac，不转写、不发给任何服务；需要时打开那条录音，点「转写并整理」。")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 4)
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
