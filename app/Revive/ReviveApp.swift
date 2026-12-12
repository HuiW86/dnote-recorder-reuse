// App shell. Screen state lives in ReviveKit's AppModel; device, sync and library logic in
// the other ReviveKit modules.

import AppModel
import CoreSpotlight
import SwiftUI
import UIKit
import UserNotifications
import WidgetFeed

@main
struct ReviveApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate

    var body: some Scene {
        WindowGroup {
            RootView(env: delegate.env)
                .onOpenURL { url in
                    // A reminder or calendar event made from a summary links back to its
                    // recording (features.md X28); opened like a tapped sync notification.
                    if let id = RecordingLink.recordingId(in: url) {
                        delegate.env.notifications.recordingToOpen = id
                    } else if WidgetLink.isTodos(url) {
                        // A widget's to-do count (features.md X35).
                        delegate.env.notifications.todosToOpen = true
                    } else if let command = ShortcutCommand(url: url) {
                        // The Control Center button (features.md X24).
                        ShortcutInbox.shared.send(command)
                    } else {
                        // Audio another app shared or opened in 闻笺 (features.md E2); imported on 录音.
                        delegate.env.incomingAudio.append(url)
                    }
                }
                // A tapped Spotlight result (features.md X36): the recording, or the transcript
                // at the passage found.
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    guard let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String,
                          let target = SpotlightFeed.target(of: identifier) else { return }
                    delegate.env.notifications.openAtMs = target.startMs
                    delegate.env.notifications.recordingToOpen = target.recording
                }
        }
    }
}

/// Builds the environment in `didFinishLaunching`, as Bluetooth state restoration requires.
final class AppDelegate: NSObject, UIApplicationDelegate {
    @MainActor private(set) lazy var env = AppEnvironment()

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        let centrals = options?[.bluetoothCentrals] as? [String] ?? []
        MainActor.assumeIsolated {
            // Before launch ends, so a tap that launched the app is delivered (#85).
            UNUserNotificationCenter.current().delegate = env.notifications
            #if DEBUG
            env.debugLog.add("launch: bluetoothCentrals=\(centrals) state=\(application.applicationState.rawValue)")
            #endif
            // With a paired card, or when iOS relaunched us for one, the stack must exist now so
            // pending connects and restoration work. Once Bluetooth is authorized, creating the
            // manager shows no prompt, so start it too (prewarm launches carry no centrals key).
            // Otherwise first use waits for P01, which asks for the permission.
            if BluetoothStart.atLaunch(hasPairedCard: env.hasPairedDevice, restoringCard: !centrals.isEmpty,
                                       authorization: AppEnvironment.bluetoothAuthorization) {
                env.startBluetooth()
            }
        }
        return true
    }
}
