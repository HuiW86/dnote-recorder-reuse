import AppModel
import CardService
import SwiftUI
import UIKit

/// P03 scan and pair (product-spec.md §4.2, §4.3, §7.1).
struct PairingView: View {
    let env: AppEnvironment
    /// "开始使用" after pairing.
    let onFinished: () -> Void
    @State private var model: PairingModel?
    /// No card was paired when this page opened: its last button is 开始使用, else 完成 (#153).
    @State private var firstCard: Bool?

    var body: some View {
        Group {
            if let model {
                PairingContent(model: model, firstCard: firstCard ?? true, onFinished: onFinished)
            } else {
                ContentUnavailableView(CardServiceError.bluetoothUnsupported.userText ?? "",
                                       systemImage: "exclamationmark.triangle")
                    .paperPage()
            }
        }
        .navigationTitle("连接录音卡")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if firstCard == nil { firstCard = !env.hasPairedDevice }
            if model == nil, let session = env.startBluetooth() {
                model = PairingModel(session: session, preferences: env.preferences)
            }
            model?.start()
        }
        .onDisappear {
            model?.stop()
            // Pairing can finish after the user went back; the root then moves on to home.
            env.refreshDevices()
        }
    }
}

private struct PairingContent: View {
    @Bindable var model: PairingModel
    let firstCard: Bool
    let onFinished: () -> Void
    @State private var pairedShown = false

    var body: some View {
        Group {
            if let problem = model.bluetoothProblem {
                BluetoothProblemView(problem: problem) { model.scan() }
                    .paperPage()
            } else {
                switch model.phase {
                case .scanning: scanList.motionTransition(.fade)
                case .notFound: notFound.paperPage().motionTransition(.fade)
                case .working, .failed: PairingStepsView(model: model).paperPage().motionTransition(.fade)
                case .done: done.motionTransition(.fade)
                }
            }
        }
        // One page whose content changes step by step: cross-fade between them, and let a
        // step's circle turn into its check. The phase carries no scan results, so a card
        // found while scanning does not restart the page's fade.
        .motion(Motion.standard, value: model.phase)
        .motion(Motion.standard, value: model.bluetoothProblem)
        // Both buttons answer; the setter must not, or a dismissal ordered before the button
        // action would decline a confirmed re-bind.
        .alert("此卡已被其他设备绑定", isPresented: Binding(get: { model.rebindPending }, set: { _ in })) {
            Button("重新绑定", role: .destructive) { model.answerRebind(true) }
            Button("取消", role: .cancel) { model.answerRebind(false) }
        } message: {
            Text("重新绑定后原设备将无法管理此卡。卡上的录音不受影响。")
        }
    }

    private var scanList: some View {
        List {
            Section {
                ForEach(model.candidates) { card in
                    Button { model.select(card) } label: { CandidateRow(card: card) }
                        .foregroundStyle(Theme.ink)
                }
            } header: {
                HStack(spacing: 8) {
                    Text("正在寻找附近的录音卡…")
                    ProgressView()
                }
                .textCase(nil)
            } footer: {
                Text("看不到你的卡？按住录音键，白灯闪烁后松手")
            }
            .surfaceRows()
        }
        .listStyle(.insetGrouped)
        .paperBackground()
        // A card found joins the list instead of appearing in it.
        .motion(Motion.standard, reduced: .instant, value: model.candidates.map(\.id))
    }

    private var notFound: some View {
        ContentUnavailableView {
            Label("没有找到录音卡", systemImage: "magnifyingglass")
        } description: {
            Text("请把卡靠近手机，按住录音键，白灯闪烁后松手")
        } actions: {
            Button("再试一次") { model.scan() }
                .buttonStyle(.borderedProminent)
        }
    }

    private var done: some View {
        ScrollingPage {
            VStack(spacing: 24) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 64))
                    .foregroundStyle(Theme.ok)
                    // The one moment that is a finish line: the check nods once when it lands.
                    .motionNod(value: pairedShown)
                    .onAppear { pairedShown = true }
                    .accessibilityHidden(true)
                Text("配对完成").font(.title2.bold()).foregroundStyle(Theme.ink)
                if let name = model.selected?.displayName {
                    Text(name).foregroundStyle(Theme.inkMuted)
                }
            }
            .multilineTextAlignment(.center)
            .padding(.vertical, 24)
        } footer: {
            Button(action: onFinished) {
                // 开始使用 for the first card; another card is just 完成 (#153).
                Text(firstCard ? "开始使用" : "完成").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
    }
}

private struct CandidateRow: View {
    let card: CardCandidate
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        // Accessibility text sizes stack the row: side by side it squeezes into a narrow column (#49).
        let stacked = typeSize.isAccessibilitySize
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8)) : AnyLayout(HStackLayout(spacing: 12))
        layout {
            if !stacked {
                Image(systemName: "rectangle.portrait")
                    .font(.title2)
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(card.displayName).font(.body)
                Text("电量 \(card.battery)% · 固件 \(card.firmware)")
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkMuted)
            }
            if !stacked { Spacer() }
            if card.firmwareUnverified {
                // Same warning colour as P07's firmware notice: system orange (design-spec.md §2.1).
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .accessibilityLabel(FirmwareText.unverified)
            }
            if !stacked {
                Image(systemName: "chevron.right")
                    .font(.footnote)
                    .foregroundStyle(Theme.inkMuted)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Connect → read info → pair, with the failed step's message and "重试" (product-spec.md P03).
private struct PairingStepsView: View {
    let model: PairingModel

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            if let name = model.selected?.displayName {
                Text(name).font(.title3.bold()).foregroundStyle(Theme.ink)
            }
            ForEach(PairingModel.Step.allCases, id: \.self) { step in
                StepRow(title: Self.title(step), state: state(of: step))
            }
            if case .failed(_, let error) = model.phase {
                // An error keeps the system red, not the brand red (design-spec.md §2.1).
                Text(error.userText ?? "出了点问题，请重试")
                    .foregroundStyle(.red)
                HStack {
                    Button("重试") { model.retry() }
                        .buttonStyle(.borderedProminent)
                    Button("换一张卡") { model.scan() }
                        .buttonStyle(.bordered)
                }
            }
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    static func title(_ step: PairingModel.Step) -> String {
        switch step {
        case .connecting: "正在连接"
        case .readingInfo: "正在读取信息"
        case .pairing: "正在配对"
        }
    }

    private func state(of step: PairingModel.Step) -> StepRow.State {
        switch model.phase {
        case .working(let current):
            step.rawValue < current.rawValue ? .done : step == current ? .active : .pending
        case .failed(let current, _):
            step.rawValue < current.rawValue ? .done : step == current ? .failed : .pending
        default:
            .pending
        }
    }
}

private struct StepRow: View {
    enum State { case pending, active, done, failed }
    let title: String
    let state: State

    var body: some View {
        HStack(spacing: 12) {
            Group {
                switch state {
                case .pending: Image(systemName: "circle").foregroundStyle(Theme.inkMuted).motionTransition(.fade)
                case .active: ProgressView().motionTransition(.fade)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.ok).motionTransition(.pop)
                case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red).motionTransition(.pop)
                }
            }
            .frame(width: 24, height: 24)
            Text(title).foregroundStyle(state == .pending ? Theme.inkMuted : Theme.ink)
        }
        .accessibilityElement(children: .combine)
        .accessibilityValue(Self.spoken(state))
    }

    private static func spoken(_ s: State) -> String {
        switch s {
        case .pending: "未开始"
        case .active: "进行中"
        case .done: "已完成"
        case .failed: "失败"
        }
    }
}

/// Bluetooth off, not allowed or unavailable (product-spec.md §7.1).
struct BluetoothProblemView: View {
    let problem: CardServiceError
    let retry: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label(problem.userText ?? "", systemImage: "antenna.radiowaves.left.and.right.slash")
        } actions: {
            switch problem {
            case .bluetoothUnauthorized:
                Button("去设置") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(.borderedProminent)
            case .bluetoothUnsupported:
                Button("重试", action: retry).buttonStyle(.borderedProminent)
            default:
                EmptyView()  // bluetoothOff: recovers by itself once Bluetooth is on
            }
        }
    }
}
