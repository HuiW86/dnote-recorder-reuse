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

/// One toast, for `.toast(_:onAction:)` or a stack of floating cards. Empty while `toast` is nil;
/// it times itself out and animates its own coming and going.
struct ToastBanner: View {
    @Binding var toast: Toast?
    var onAction: (() -> Void)?

    var body: some View {
        ZStack {
            if let current = toast {
                HStack(spacing: 12) {
                    Text(current.text).foregroundStyle(Theme.ink)
                    if let action = current.action, let onAction {
                        Button(action) {
                            toast = nil
                            onAction()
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
                    // Leaving the view (another tab) cancels the wait; the toast then stays for
                    // when the view comes back instead of being cleared, and with it 撤销.
                    guard (try? await Task.sleep(for: .seconds(current.action == nil ? 2 : 5))) != nil else { return }
                    if toast?.id == current.id { toast = nil }
                }
            }
        }
        .motion(Motion.overlay, value: toast?.id)
    }
}

/// System share sheet for a file (product-spec.md P06 export).
struct ShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
