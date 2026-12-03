import AppModel
import CardLink
import SwiftUI

/// The card strip at the top of the sidebar (#165): which card this Mac copies, what it is
/// doing, and the few things to do about it. The Mac only copies: it never deletes from the
/// card and leaves the card's pairing with the iPhone alone.
struct CardStatusBar: View {
    let env: MacEnvironment
    @State private var connecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let cards = env.cards {
                CardStatusContent(model: cards, connecting: $connecting)
            } else {
                HStack {
                    Label("录音卡", systemImage: "rectangle.portrait")
                        .font(.headline)
                    Spacer()
                    Button("连接录音卡…") {
                        if env.startCards() != nil {
                            connecting = true
                        } else {
                            // Launch recovery could not run yet (the revive command holds the library).
                            env.browser?.toast = Toast("录音库正被别的程序使用，稍后再点一次「连接录音卡」")
                        }
                    }
                }
                Text("把卡上的录音复制到这台 Mac。不会删卡上的录音，也不影响 iPhone。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(.regularMaterial)
        .sheet(isPresented: $connecting) {
            if let cards = env.cards {
                CardConnectSheet(model: cards)
            }
        }
    }
}

private struct CardStatusContent: View {
    let model: CardCopyModel
    @Binding var connecting: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(model.isConnected ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            Text(model.card?.name ?? "录音卡")
                .font(.headline)
                .lineLimit(1)
            if model.isConnected, let battery = model.info?.battery {
                Text("\(battery)%")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                    .motionNumber(Double(battery))
            }
            Spacer()
            Menu {
                if model.card != nil {
                    Button("立即同步") { model.syncNow() }
                        .disabled(!model.isConnected || model.engine.isRunning)
                    if model.isConnected || model.linkState == .connecting {
                        Button("断开") { model.disconnect() }
                    } else {
                        Button("连接") { model.connectRememberedCard(afterUserChoice: true) }
                    }
                    Divider()
                }
                Button(model.card == nil ? "连接录音卡…" : "换一张卡…") { connecting = true }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("录音卡")
        }
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if model.engine.isRunning {
                ProgressView().controlSize(.small).motionTransition(.fade)
            }
            Text(model.statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .motion(Motion.standard, value: model.statusText)
        if model.unverifiedFirmware != nil {
            Label(FirmwareText.unverified, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

/// Finds cards nearby and connects the chosen one; closes once it is connected.
struct CardConnectSheet: View {
    let model: CardCopyModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("连接录音卡").font(.title2.weight(.semibold))
            Text("按一下卡上的录音键唤醒它。这台 Mac 只把卡上的录音复制过来：不会删除卡上的录音，也不会改动卡和 iPhone 的配对。")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text("iPhone 连着这张卡时，Mac 找不到它：先在 iPhone 的「录音卡」页点「断开连接」。")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let problem = model.bluetoothProblem {
                Label(problem.userText ?? "蓝牙暂时不可用", systemImage: "exclamationmark.triangle")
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
                                .font(.caption)
                                .foregroundStyle(.secondary)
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
                Text(error).foregroundStyle(.red)  // errors keep the system red (design-spec.md §2.1)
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
        .motion(Motion.standard, reduced: .instant, value: model.candidates.map(\.id))
        .motion(Motion.standard, value: model.errorText)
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
