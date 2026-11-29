import SwiftUI

/// P02 connect guide (product-spec.md §4.2). Official app instruction, with "press" made
/// "press and hold": a short press does not wake a card that has powered off
/// (evidence/v38-card-link 03c). The card drawing is our own line art, not the product photo.
struct ConnectGuideView: View {
    let onContinue: () -> Void

    var body: some View {
        ScrollingPage {
            VStack(spacing: 32) {
                CardSketch()
                    .frame(width: 140, height: 200)
                    .accessibilityHidden(true)
                Text("把录音卡靠近手机，按住**录音键**，等**白灯闪烁**后松手")
                    .font(.title3)
                    .foregroundStyle(Theme.ink)
                    .multilineTextAlignment(.center)
            }
            .padding(.vertical, 24)
        } footer: {
            Button(action: onContinue) {
                Text("继续").frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .navigationTitle("唤醒录音卡")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Outline of a card with its record button and a blinking white light.
private struct CardSketch: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            // A drawing of the physical card, so its corner follows the card, not Theme.Radius.
            RoundedRectangle(cornerRadius: 18)
                .stroke(Theme.ink, lineWidth: 2)
            VStack(spacing: 16) {
                // Swapping views, not reading the setting once on appear: turning Reduce Motion
                // on while the page is open removes the blinking light and its endless animation.
                if reduceMotion {
                    CardLight(lit: true)
                } else {
                    BlinkingCardLight()
                }
                Circle()
                    .stroke(Theme.accent, lineWidth: 3)
                    .frame(width: 44, height: 44)
                    .overlay(Circle().fill(Theme.accentWash).padding(8))
                Text("录音键")
                    .font(.caption)
                    .foregroundStyle(Theme.inkMuted)
            }
        }
    }
}

/// The card's white indicator light, drawn in white on purpose.
private struct CardLight: View {
    let lit: Bool

    var body: some View {
        Circle()
            .fill(.white)
            .overlay(Circle().stroke(Theme.inkMuted, lineWidth: 1))
            .frame(width: 10, height: 10)
            .shadow(color: .white, radius: lit ? 6 : 0)
            .opacity(lit ? 1 : 0.25)
    }
}

/// The light blinking about once a second, as the card does while it waits to be connected.
private struct BlinkingCardLight: View {
    @State private var lit = true

    var body: some View {
        CardLight(lit: lit)
            .onAppear { withMotion(Motion.blink) { lit = false } }
    }
}
