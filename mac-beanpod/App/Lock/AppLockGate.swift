import AppKit
import AppLock
import Observation
import SwiftUI

/// 设置 → 通用 → 触控 ID 锁 on the Mac (features.md X37): the window is covered at launch and
/// after 闻笺 was not the active app for the chosen time. Recording, the 录音豆, the cards and
/// iCloud sync go on underneath.
@MainActor
@Observable
final class AppLockGate {
    private static let enabledKey = "appLockEnabled"
    private static let graceKey = "appLockGrace"

    private(set) var enabled = UserDefaults.standard.bool(forKey: AppLockGate.enabledKey) {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    var grace: AppLockGrace = (UserDefaults.standard.object(forKey: AppLockGate.graceKey) as? Int)
        .flatMap(AppLockGrace.init(rawValue:)) ?? .fiveMinutes {
        didSet { UserDefaults.standard.set(grace.rawValue, forKey: Self.graceKey) }
    }
    private(set) var state: AppLockState
    private(set) var asking = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    /// Called when the lock is turned on or off: Spotlight shows names only while it is on.
    @ObservationIgnored var onChange: () -> Void = {}

    init() {
        state = AppLockState(enabled: UserDefaults.standard.bool(forKey: AppLockGate.enabledKey) && !BeanStore.demo)
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.state.left(at: Date()) }
        })
        observers.append(center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.state.returned(at: Date(), enabled: self.enabled, grace: self.grace)
                if self.state.isLocked { self.unlock() }
            }
        })
    }

    var isLocked: Bool { state.isLocked }

    func unlock() {
        guard state.isLocked, !asking else { return }
        asking = true
        Task {
            if await DeviceOwnerCheck.verify(reason: String(localized: "解锁闻笺，查看录音")) { state.unlock() }
            asking = false
        }
    }

    /// Both ways ask for the owner first.
    func setEnabled(_ on: Bool) {
        guard on != enabled, !asking else { return }
        asking = true
        Task {
            let reason = on ? String(localized: "打开闻笺的锁") : String(localized: "关闭闻笺的锁")
            if await DeviceOwnerCheck.verify(reason: reason) {
                enabled = on
                if !on { state.turnedOff() }
                onChange()
            }
            asking = false
        }
    }
}

/// Covers the window while locked.
struct AppLockCover: View {
    let gate: AppLockGate

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.fill").font(.system(size: 40)).foregroundStyle(.secondary).accessibilityHidden(true)
            Text("闻笺已锁定").font(.title2.weight(.semibold))
            Text("录音、录音卡和同步照常进行。").foregroundStyle(.secondary)
            Button(DeviceOwnerCheck.unlockTitle) { gate.unlock() }
                .controlSize(.large)
                .keyboardShortcut(.defaultAction)
                .disabled(gate.asking)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial)
        .onAppear { gate.unlock() }
    }
}
