import Foundation

/// How long 闻笺 may be away before 面容 ID / 触控 ID is asked for again (features.md X37).
public enum AppLockGrace: Int, CaseIterable, Identifiable, Sendable {
    case immediately = 0
    case oneMinute = 60
    case fiveMinutes = 300
    case fifteenMinutes = 900

    public var id: Int { rawValue }
    public var seconds: TimeInterval { TimeInterval(rawValue) }

    public var title: String {
        switch self {
        case .immediately: "立即"
        case .oneMinute: "1 分钟后"
        case .fiveMinutes: "5 分钟后"
        case .fifteenMinutes: "15 分钟后"
        }
    }
}

/// Whether the app's pages are locked (features.md X37). Only what is shown: the card, syncing,
/// recording and the Live Activity go on underneath (CLAUDE.md rule 3), and nothing here knows
/// about them.
public struct AppLockState: Equatable, Sendable {
    public private(set) var isLocked: Bool
    private var leftAt: Date?

    /// At launch: locked when the lock is on.
    public init(enabled: Bool) {
        isLocked = enabled
    }

    /// The app went to the background (iPhone) or stopped being the active app (Mac). The
    /// earliest time counts: going away twice does not restart the wait.
    public mutating func left(at date: Date) {
        if leftAt == nil { leftAt = date }
    }

    /// Back in front: locked when it was away at least `grace`. A clock set back counts as away
    /// long enough.
    public mutating func returned(at date: Date, enabled: Bool, grace: AppLockGrace) {
        defer { leftAt = nil }
        guard enabled, let leftAt else { return }
        let away = date.timeIntervalSince(leftAt)
        if away >= grace.seconds || away < 0 { isLocked = true }
    }

    /// The owner was verified.
    public mutating func unlock() {
        isLocked = false
        leftAt = nil
    }

    /// Turned off in settings: nothing stays locked.
    public mutating func turnedOff() {
        isLocked = false
        leftAt = nil
    }
}

#if canImport(LocalAuthentication)
import LocalAuthentication

/// The device owner's check: 面容 ID or 触控 ID, with the device passcode (or the Mac's password)
/// when biometrics fail or are not set up. Never leaves the device.
public enum DeviceOwnerCheck {
    /// The name of what will be asked for, for buttons: 「面容 ID」「触控 ID」「设备密码」.
    public static var methodName: String {
        let context = LAContext()
        var error: NSError?
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error)
        switch context.biometryType {
        case .faceID: return "面容 ID"
        case .touchID: return "触控 ID"
        case .opticID: return "Optic ID"
        default: return "设备密码"
        }
    }

    /// 「用面容 ID 解锁」「用设备密码解锁」: a space only after a Latin name.
    public static var unlockTitle: String {
        let name = methodName
        return name.hasSuffix("ID") ? "用\(name) 解锁" : "用\(name)解锁"
    }

    /// False when the device has no passcode at all: the lock cannot be turned on.
    public static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Asks for the owner; true once verified.
    public static func verify(reason: String) async -> Bool {
        let context = LAContext()
        context.localizedCancelTitle = "取消"
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
}
#endif
