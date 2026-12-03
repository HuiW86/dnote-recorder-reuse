import SwiftUI
import UIKit

/// Design tokens (docs/design-spec.md §2, 2.0 aligned with beanpod's look). Views take colours
/// from here, not from literals (scripts/check-theme.sh).
enum Theme {
    /// Page background: a neutral warm grey, not a yellow paper.
    static let paper = dynamic(light: 0xF9F7F5, dark: 0x1C1917)
    /// Cards, input fields, the player bar.
    static let surface = dynamic(light: 0xFFFFFF, dark: 0x2A2623)
    /// Card outline.
    static let line = dynamic(light: 0xECE8E3, dark: 0x3A3430)
    /// Body text and titles.
    static let ink = dynamic(light: 0x2E2925, dark: 0xF4F2EF)
    /// Secondary text, times. 4.5:1 on `paper` and `surface`.
    static let inkMuted = dynamic(light: 0x7A7066, dark: 0xB8B0A6)
    /// Selection, links, playback progress, primary buttons. The icon's red, one step deeper so
    /// text on `paper` still reaches 4.5:1.
    static let accent = dynamic(light: 0xD7261E, dark: 0xFF7A5C)
    /// Behind accent glyphs: the sentence being played, the 转成文字 card, selected chips.
    static let accentWash = dynamic(light: 0xFEF2F0, dark: 0x3B201B)
    /// Recording-row icon tiles and scene icons: warm amber, so the list is not all red.
    static let amber = dynamic(light: 0xC2620A, dark: 0xF5B041)
    static let amberWash = dynamic(light: 0xFDF1E1, dark: 0x3A2A15)
    /// The app icon's red. Recording only, and only behind white glyphs, never as text.
    static let record = Color(uiColor: UIColor(hex: 0xF52100))
    /// The lower end of the record key's gradient.
    static let recordDeep = Color(uiColor: UIColor(hex: 0xD41A00))
    /// The recording page, dark in both colour schemes.
    static let stage = Color(uiColor: UIColor(hex: 0x14110F))
    /// Connected, stored.
    static let ok = dynamic(light: 0x3F8F4F, dark: 0x6FBF7C)
    /// White glyphs and text on `record` and the `stage` page.
    static let onDark = Color.white
    /// Text and glyphs on an `accent` fill: white in light mode, near-black in dark mode, where
    /// the accent is light (white on #FF7A5C is 2.6:1; this is 7:1).
    static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x1C1917)
    /// Card lift: barely there in light mode, none in dark (the surface is lighter instead).
    static let shadow = Color.black.opacity(0.06)
    /// The record key's glow.
    static let recordGlow = Color(uiColor: UIColor(hex: 0xF52100)).opacity(0.35)

    enum Radius {
        /// Cards, the player bar, the bottom bar.
        static let card: CGFloat = 16
        /// Buttons, input fields, icon tiles.
        static let control: CGFloat = 12
        /// Tags, small labels.
        static let chip: CGFloat = 8
    }

    enum Space {
        /// Page margin left and right.
        static let page: CGFloat = 16
        /// Inside a card.
        static let card: CGFloat = 16
    }

    private static func dynamic(light: UInt32, dark: UInt32) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(hex: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }
}

private extension UIColor {
    convenience init(hex: UInt32) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: 1)
    }
}

extension View {
    /// The warm page background behind a `List` or `ScrollView`, replacing the system one.
    func paperBackground() -> some View {
        scrollContentBackground(.hidden).background(Theme.paper)
    }

    /// Puts list rows on the card surface instead of the system row colour, which does not match
    /// `Theme.surface` in dark mode. Apply to each `Section` (or row) of a `.paperBackground()` list;
    /// rows meant to float directly on the paper use `.listRowBackground(Color.clear)` instead.
    func surfaceRows() -> some View {
        listRowBackground(Theme.surface)
    }

    /// The paper background for a page that is not a list (empty states, spinners, step lists),
    /// filling the screen whatever the content's size.
    func paperPage() -> some View {
        frame(maxWidth: .infinity, maxHeight: .infinity).background(Theme.paper)
    }

    /// A card on the page (design-spec.md §3): `surface`, a hairline, radius 16, a faint lift.
    func card(padding: CGFloat = Theme.Space.card) -> some View {
        modifier(CardStyle(padding: padding))
    }
}

private struct CardStyle: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.card))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.card).strokeBorder(Theme.line))
            .shadow(color: scheme == .dark ? .clear : Theme.shadow, radius: 6, y: 2)
    }
}

/// The heading of a card: an icon in the accent colour and a bold title (beanpod's section look).
struct CardHeading: View {
    let title: String
    var symbol: String?

    var body: some View {
        HStack(spacing: 8) {
            if let symbol {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.headline)
                .foregroundStyle(Theme.ink)
        }
        .accessibilityAddTraits(.isHeader)
    }
}

/// The one thing to do next on a page, filled in the accent colour, full width, 50 high.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Theme.onAccent)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(Theme.accent.opacity(isEnabled ? 1 : 0.45), in: .rect(cornerRadius: Theme.Radius.control))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

/// A compact filled button in the accent colour (empty-state actions, inline retry, card actions).
/// Uses `Theme.onAccent` so dark mode keeps 6.8:1 contrast instead of SwiftUI's `.borderedProminent`
/// white text over `#FF7A5C` (2.56:1, fails WCAG 2.2 AA).
struct AccentProminentButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.headline)
            .foregroundStyle(Theme.onAccent)
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .frame(minHeight: 44)
            .background(Theme.accent.opacity(isEnabled ? 1 : 0.45), in: .rect(cornerRadius: Theme.Radius.control))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

extension ButtonStyle where Self == PrimaryButtonStyle {
    static var primary: PrimaryButtonStyle { PrimaryButtonStyle() }
}

extension ButtonStyle where Self == AccentProminentButtonStyle {
    static var accentProminent: AccentProminentButtonStyle { AccentProminentButtonStyle() }
}
