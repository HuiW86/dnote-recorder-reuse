import AppLock
import SwiftUI
import UIKit

/// What covers the pages while 闻笺 is locked (features.md X37). Asks for 面容 ID on its own
/// when it appears and when the app comes back; the button asks again after a cancel.
struct AppLockView: View {
    let env: AppEnvironment

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "lock.fill")
                .font(.system(size: 44, weight: .regular))
                .foregroundStyle(Theme.inkMuted)
                .accessibilityHidden(true)
            Text("闻笺已锁定").font(.title2.weight(.semibold)).foregroundStyle(Theme.ink)
            Text("录音卡同步和录音照常进行。").font(.subheadline).foregroundStyle(Theme.inkMuted)
            Button(DeviceOwnerCheck.unlockTitle) { Task { await env.unlockApp() } }
                .buttonStyle(.primary)
                .disabled(env.unlocking)
                .padding(.horizontal, 32)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .paperBackground()
        // At launch; coming back is asked from `AppEnvironment.appReturned`.
        .task { await env.unlockApp() }
    }
}

/// While 闻笺 is in the app switcher or behind the system's own sheets, with the lock on: nothing
/// of the page shows.
struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThickMaterial)
            Image(systemName: "lock.fill").font(.system(size: 36)).foregroundStyle(Theme.inkMuted)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

enum LockCover: Equatable {
    case none, locked, privacy
}

/// A window above the app's own, alerts and sheets included, for the lock and the privacy
/// cover (features.md X37).
@MainActor
final class LockWindow {
    static let shared = LockWindow()
    private var window: UIWindow?
    private var showing: LockCover = .none

    func show(_ kind: LockCover, _ view: some View) {
        guard kind != showing || window == nil else { return }
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        let window = self.window ?? UIWindow(windowScene: scene)
        window.windowLevel = .alert + 1
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        showing = kind
    }

    func hide() {
        window?.isHidden = true
        window?.rootViewController = nil
        window = nil
        showing = .none
    }
}
