import AppModel
import SwiftUI
import UIKit

extension View {
    /// Shows `toast` at the top for 2 s (product-spec.md §0.2 Toast); a new one replaces the old.
    /// A toast with an action ("撤销") stays 5 s and calls `onAction` when its button is tapped.
    /// On the four tabs, toasts go into MainContent's top stack instead, under 留着 / 不要.
    func toast(_ toast: Binding<Toast?>, onAction: (() -> Void)? = nil) -> some View {
        overlay(alignment: .top) {
            ToastBanner(toast: toast, onAction: onAction)
                .padding(.top, 8)
        }
    }
}

/// Clears `toast` once it has been up for its time: 2 s, or 5 s with an action ("撤销"). A newer
/// toast is left alone. Cancelled (the caller left the screen), it leaves the toast in place.
@MainActor
func expireToast(_ toast: Binding<Toast?>) async {
    guard let current = toast.wrappedValue else { return }
    guard (try? await Task.sleep(for: .seconds(current.action == nil ? 2 : 5))) != nil else { return }
    if toast.wrappedValue?.id == current.id { toast.wrappedValue = nil }
}

/// One toast, for `.toast(_:onAction:)` or a stack of floating cards. Empty while `toast` is nil;
/// it animates its own coming and going and, unless its owner keeps the time (`timesOut` false),
/// times itself out.
struct ToastBanner: View {
    @Binding var toast: Toast?
    var timesOut = true
    var onAction: (() -> Void)?

    var body: some View {
        ZStack {
            if let current = toast {
                HStack(spacing: 12) {
                    Text(current.text).foregroundStyle(Theme.ink)
                    // 去设置 opens the system 设置 by itself; any other action is the owner's (撤销).
                    if let action = current.action, current.opensSettings || onAction != nil {
                        Button(action) {
                            toast = nil
                            if current.opensSettings {
                                if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                            } else {
                                onAction?()
                            }
                        }
                        .fontWeight(.semibold)
                    }
                }
                .font(.subheadline)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.Radius.card))
                .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).strokeBorder(Theme.line))
                .motionTransition(.top)
                .id(current.id)
                .task(id: current.id) {
                    UIAccessibility.post(notification: .announcement, argument: current.text)
                    if timesOut { await expireToast($toast) }
                }
            }
        }
        .motion(Motion.overlay, value: toast?.id)
    }
}

extension EnvironmentValues {
    /// Set on the tabs: the 录音卡 tab's page hands its toasts, with the card they are about, to
    /// MainContent's top stack instead of drawing them where 留着 / 不要 floats.
    @Entry var tabToast: (@MainActor (Toast, UUID) -> Void)?

    /// False while the page's tab is not the one shown. The four tabs' stacks stay alive behind
    /// the shown one, so switching tabs does not run `onDisappear`; a page that acts on leaving
    /// (AI 服务's 离开即保存) watches this as well.
    @Entry var tabIsShown: Bool = true
}

/// System share sheet for a file (product-spec.md P06 export).
struct ShareSheet: UIViewControllerRepresentable {
    let urls: [URL]

    init(url: URL) { urls = [url] }
    init(urls: [URL]) { self.urls = urls }

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: urls, applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
