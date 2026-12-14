import AppLock
import AppModel
import SwiftUI

/// First use until a card is paired or the user chose 先不连卡, then the tabs (product-spec.md §2.1).
struct RootView: View {
    let env: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase

    private var showsTabs: Bool {
        BluetoothStart.showsTabs(hasPairedCard: env.hasPairedDevice, usesWithoutCard: env.preferences.usesWithoutCard)
    }

    private var lockCover: LockCover {
        if env.lockState.isLocked { return .locked }
        if env.preferences.appLockEnabled, scenePhase != .active { return .privacy }
        return .none
    }

    var body: some View {
        Group {
            if let error = env.libraryError {
                ContentUnavailableView {
                    Label("无法读取录音", systemImage: "exclamationmark.triangle")
                } description: {
                    Text("本机录音库打不开，卡上的录音不受影响。请重启 App 后再试。")
                } actions: {
                    ShareLink(item: error) { Text("导出诊断信息") }
                }
                .paperPage()
            } else if showsTabs {
                // 先不连卡 (P01) opens the tabs without a card.
                MainView(env: env).motionTransition(.fade)
            } else {
                OnboardingFlow(env: env).motionTransition(.fade)
            }
        }
        // First use handing over to the tabs (paired, or 先不连卡), and back after the last card
        // is unpaired: one cross-fade instead of a cut.
        .motion(Motion.standard, value: showsTabs)
        .tint(Theme.accent)
        .preferredColorScheme(env.preferences.appearance.colorScheme)
        // 面容 ID 锁 (features.md X37): covered while away, locked when back after the grace. In a
        // window of its own above everything, so an open sheet or alert is covered too.
        .onChange(of: lockCover, initial: true) { _, cover in
            switch cover {
            case .none: LockWindow.shared.hide()
            case .locked: LockWindow.shared.show(.locked, AppLockView(env: env))
            case .privacy: LockWindow.shared.show(.privacy, PrivacyCover())
            }
        }
        .onChange(of: scenePhase, initial: true) { old, phase in
            if phase == .background { env.appLeft() }
            if phase == .active, old == .background { env.appReturned() }
            // Notifications turned off in the system settings turn the switch off here (#85).
            guard phase == .active else { return }
            Task { await SyncNotifier.followSystemSetting(env.preferences) }
        }
        .debugEntry(env)
    }
}

extension View {
    /// DEBUG builds keep the #38/#40 card debug screen reachable, on the app's own Bluetooth stack.
    @ViewBuilder func debugEntry(_ env: AppEnvironment) -> some View {
        #if DEBUG
        // Not on screenshots of the demo library (scripts/shots.sh).
        if LaunchOptions.demoLibrary { self } else { modifier(DebugEntry(env: env)) }
        #else
        self
        #endif
    }
}

#if DEBUG
private struct DebugEntry: ViewModifier {
    let env: AppEnvironment
    @State private var model: CardDebugModel?
    @State private var showing = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                Button {
                    guard let session = env.startBluetooth() else { return }
                    model = model ?? CardDebugModel(session: session, log: env.debugLog)
                    showing = true
                } label: {
                    Image(systemName: "ladybug").padding(8)
                }
                .accessibilityLabel("调试")
                // Below the navigation bar, clear of the settings gear and P06's toolbar.
                .padding(.top, 48)
                .padding(.trailing, 4)
            }
            .sheet(isPresented: $showing, onDismiss: { env.session?.autoSyncEnabled = true }) {
                if let model { CardDebugView(model: model) }
            }
            .onChange(of: showing) { _, shown in
                // Keep #38 evidence logs to the requests the debug screen sends.
                if shown { env.session?.autoSyncEnabled = false }
            }
    }
}
#endif

extension Preferences.Appearance {
    /// Nil follows the system (#89).
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }
}
