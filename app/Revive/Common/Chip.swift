import SwiftUI

/// A person or a tag under a summary; one line, cut short when wider than the page.
struct Chip: View {
    let text: String
    let symbol: String?
    /// Waits for 核对 (a name not in the glossary, X23): outlined in amber.
    var flagged = false

    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).imageScale(.small) }
            Text(text).lineLimit(1)
        }
        .font(.footnote)
        .foregroundStyle(Theme.ink)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(Theme.amberWash, in: RoundedRectangle(cornerRadius: Theme.Radius.chip))
        .overlay {
            if flagged {
                RoundedRectangle(cornerRadius: Theme.Radius.chip).strokeBorder(Theme.amber, lineWidth: 1.5)
            }
        }
    }
}

/// A row's leading icon on a rounded tile (design-spec.md §3): amber for things (recordings,
/// summaries, tags), the accent for something to do (set up, transcribe).
struct IconTile: View {
    enum Tint { case amber, accent }
    let symbol: String
    var tint: Tint = .amber
    var size: CGFloat = 40

    var body: some View {
        Image(systemName: symbol)
            // Scales with the tile, which keeps its size at every text size.
            .font(.system(size: size * 0.45, weight: .semibold))
            .foregroundStyle(tint == .amber ? Theme.amber : Theme.accent)
            .frame(width: size, height: size)
            .background(tint == .amber ? Theme.amberWash : Theme.accentWash,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.control))
            .accessibilityHidden(true)
    }
}
