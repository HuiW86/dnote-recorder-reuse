import SwiftUI

/// The centre of both recording pages (design-spec.md §3 录音页): a disc in the record red with
/// a soft glow and a thin ring around it, after beanpod's stage. Paused, it goes grey. It does
/// not move by itself: the glyph inside carries the only effect, and Reduce Motion stops that.
struct StageHalo<Content: View>: View {
    let paused: Bool
    @ViewBuilder let content: Content

    var body: some View {
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [Theme.recordGlow, .clear], center: .center,
                                     startRadius: 60, endRadius: 150))
                .frame(width: 300, height: 300)
                .opacity(paused ? 0 : 1)
            Circle()
                .strokeBorder(Theme.onDark.opacity(paused ? 0.08 : 0.16), lineWidth: 1)
                .frame(width: 200, height: 200)
            Circle()
                .fill(paused
                      ? AnyShapeStyle(Theme.onDark.opacity(0.1))
                      : AnyShapeStyle(LinearGradient(colors: [Theme.record, Theme.recordDeep],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing)))
                .frame(width: 140, height: 140)
            content
        }
        .frame(height: 240)
    }
}
