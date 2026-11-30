import AppModel
import SwiftUI

/// 转成文字 when a recording has no text yet (design-spec.md §3 「下一步」卡片).
///
/// It must not read like a line of the transcript: a tinted card with an icon, a bold line that
/// says what is missing, and one filled button. While the text is being made, the same card
/// shows the progress in place, so the page does not jump.
struct TranscribeCallout: View {
    let model: RecordingDetailModel
    /// What having the text unlocks on this pane, in one sentence.
    let reason: String
    let start: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: model.isTranscribing ? "waveform" : "text.quote")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 44, height: 44)
                    .background(Theme.surface, in: .rect(cornerRadius: Theme.Radius.control))
                    .motionSymbolReplace()
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(model.isTranscribing ? "正在转成文字" : "还没转成文字")
                        .font(.headline)
                        .foregroundStyle(Theme.ink)
                        .accessibilityAddTraits(.isHeader)
                    Text(model.isTranscribing ? model.transcriptionProgressText : reason)
                        .font(.subheadline)
                        // `inkMuted` is under 4.5:1 on `accentWash`; the card's text uses `ink`.
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if model.isTranscribing {
                HStack(spacing: 8) {
                    ProgressView()
                    // #75: learned from earlier runs on this phone; refreshed every few seconds.
                    TimelineView(.periodic(from: .now, by: 5)) { _ in
                        Text(model.transcriptionRemainingText ?? "正在处理，请稍候")
                            .font(.footnote)
                            .foregroundStyle(Theme.ink)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 50)
                .motionTransition(.fade)
            } else {
                Button(action: start) {
                    Label("转成文字", systemImage: "text.badge.plus")
                }
                .buttonStyle(.primary)
                .motionTransition(.fade)
                // Where the audio goes, before the tap.
                Text(model.transcriptionFootnote)
                    .font(.caption)
                    .foregroundStyle(Theme.ink)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Space.card)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.accentWash, in: .rect(cornerRadius: Theme.Radius.card))
        .motion(Motion.standard, value: model.isTranscribing)
        .accessibilityElement(children: .contain)
    }
}
