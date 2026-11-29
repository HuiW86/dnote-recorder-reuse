import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// The app's one motion language (docs/design-spec.md §2.3), shared by the iPhone and the Mac
/// app (ADR-011). Views animate only through these tokens and helpers; scripts/check-motion.sh
/// fails CI on a raw `withAnimation`, `.animation(` or `.transition(` anywhere else under
/// app/Revive or app/ReviveMac.
///
/// Four kinds of change, four curves. None bounces: the app is a quiet tool, and a change the
/// user makes many times a minute must never be slower than the tap that caused it.
enum Motion {
    /// The answer to a tap: a tick, a star, a selected chip, a pressed key, a swapped icon.
    /// Short enough that a second tap lands on a finished state.
    static let tap = Animation.snappy(duration: 0.18)
    /// Something on the page appears, leaves, grows, shrinks or changes what it says: a status
    /// line, a spinner giving way to a result, a row added or removed.
    static let standard = Animation.smooth(duration: 0.3)
    /// A card that floats over the page from an edge (toast, 留着 / 不要): it travels further,
    /// so it takes a little longer and settles instead of stopping.
    static let overlay = Animation.smooth(duration: 0.38)
    /// The page moving by itself to follow along (the transcript line being played).
    static let follow = Animation.smooth(duration: 0.45)
    /// The connect guide's drawing of the card's white light; the card itself blinks about
    /// once a second.
    static let blink = Animation.easeInOut(duration: 0.5).repeatForever(autoreverses: true)

    /// With Reduce Motion on, nothing travels or scales: changes cross-fade in this time.
    static let reducedFade = Animation.easeInOut(duration: 0.2)

    /// How far a pressed control sinks.
    static let pressedScale: CGFloat = 0.94

    /// `animation`, or what `reduced` asks for when the user asked for less motion.
    static func resolved(_ animation: Animation, reduceMotion: Bool, reduced: MotionReduced = .fade) -> Animation? {
        guard reduceMotion else { return animation }
        switch reduced {
        case .fade: return reducedFade
        case .instant: return nil
        }
    }

    /// The system's Reduce Motion setting, for code outside a view (`withMotion`).
    @MainActor static var systemReducesMotion: Bool {
        #if canImport(UIKit)
        UIAccessibility.isReduceMotionEnabled
        #else
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        #endif
    }
}

/// What a change does when Reduce Motion is on.
enum MotionReduced {
    /// Cross-fades in place: a status, an icon, a card coming or going.
    case fade
    /// Lands at once: a change that moves other things (rows below a growing or vanishing
    /// row, a progress bar's edge). Interpolating it would still slide them.
    case instant
}

/// `withAnimation` through a Motion token, honouring Reduce Motion. The only way views start an
/// explicit animation.
@MainActor
@discardableResult
func withMotion<Result>(_ animation: Animation, reduced: MotionReduced = .fade,
                        _ body: () throws -> Result) rethrows -> Result {
    try withAnimation(Motion.resolved(animation, reduceMotion: Motion.systemReducesMotion, reduced: reduced), body)
}

/// Where an appearing view comes from. Each case says something about the change; with Reduce
/// Motion on, every one of them becomes a cross-fade.
enum MotionEntrance {
    /// Fades in place: a line of text or a status that replaces another.
    case fade
    /// From the top edge: a card floating over the page (toast, 留着 / 不要).
    case top
    /// From the bottom edge: the Mac window's toast, which sits at the bottom.
    case bottom
    /// Grows from its own centre: a mark that confirms something (a check, a star, a spinner
    /// giving way to an icon).
    case pop

    func transition(reduceMotion: Bool) -> AnyTransition {
        if reduceMotion { return .opacity }
        switch self {
        case .fade: return .opacity
        case .top: return .move(edge: .top).combined(with: .opacity)
        case .bottom: return .move(edge: .bottom).combined(with: .opacity)
        case .pop: return .scale(scale: 0.6).combined(with: .opacity)
        }
    }
}

private struct MotionAnimation<Value: Equatable>: ViewModifier {
    let animation: Animation
    let reduced: MotionReduced
    let value: Value
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // nil, under Reduce Motion with .instant, also overrides an animation the change
        // inherited from a parent's transaction.
        content.animation(Motion.resolved(animation, reduceMotion: reduceMotion, reduced: reduced), value: value)
    }
}

private struct MotionTransition: ViewModifier {
    let entrance: MotionEntrance
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.transition(entrance.transition(reduceMotion: reduceMotion))
    }
}

/// A number that rolls to its new value; a cross-fade under Reduce Motion.
private struct MotionNumber: ViewModifier {
    let value: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @ViewBuilder func body(content: Content) -> some View {
        if reduceMotion {
            content.contentTransition(.opacity)
        } else if let value {
            content.contentTransition(.numericText(value: value))
        } else {
            content.contentTransition(.numericText())
        }
    }
}

/// An SF Symbol that morphs into its next glyph; a cross-fade under Reduce Motion.
private struct MotionSymbolReplace: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.contentTransition(reduceMotion ? .opacity : .symbolEffect(.replace))
    }
}

/// An SF Symbol that nods once each time `value` changes; still under Reduce Motion.
private struct MotionNod<Value: Equatable>: ViewModifier {
    let value: Value
    let down: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        // A value that never changes never triggers the effect.
        let trigger: Value? = reduceMotion ? nil : value
        let effect: BounceSymbolEffect = down ? .bounce.down : .bounce
        content.symbolEffect(effect, options: .speed(down ? 1.5 : 1), value: trigger)
    }
}

extension View {
    /// `.contentTransition(.numericText)` for a count, a percentage or a speed.
    func motionNumber(_ value: Double? = nil) -> some View {
        modifier(MotionNumber(value: value))
    }

    /// `.contentTransition(.symbolEffect(.replace))` for one key that changes its icon.
    func motionSymbolReplace() -> some View {
        modifier(MotionSymbolReplace())
    }

    /// A single bounce of the symbol when `value` changes: the tap was taken (a mark set, a
    /// 15 s skip, pairing done). `down` nods it downwards and quicker, for keys tapped in a row.
    func motionNod<Value: Equatable>(value: Value, down: Bool = false) -> some View {
        modifier(MotionNod(value: value, down: down))
    }

    /// `.animation(_:value:)` through a Motion token, honouring Reduce Motion. A list or form
    /// whose rows shift with `value` passes `reduced: .instant`.
    func motion<Value: Equatable>(_ animation: Animation, reduced: MotionReduced = .fade, value: Value) -> some View {
        modifier(MotionAnimation(animation: animation, reduced: reduced, value: value))
    }

    /// `.transition(_:)` from the app's entrances, honouring Reduce Motion.
    func motionTransition(_ entrance: MotionEntrance) -> some View {
        modifier(MotionTransition(entrance: entrance))
    }
}

/// A custom-drawn control (record key, the recording page's round buttons, filter chips, player
/// keys) answers the finger: it sinks while held and comes back when released. It follows the
/// touch, so letting go halfway through simply reverses it. With Reduce Motion on it dims instead.
struct PressableButtonStyle: ButtonStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .scaleEffect(pressed && !reduceMotion ? Motion.pressedScale : 1)
            .opacity(pressed && reduceMotion ? 0.6 : 1)
            .animation(Motion.resolved(Motion.tap, reduceMotion: reduceMotion), value: pressed)
    }
}

extension ButtonStyle where Self == PressableButtonStyle {
    static var pressable: PressableButtonStyle { PressableButtonStyle() }
}
