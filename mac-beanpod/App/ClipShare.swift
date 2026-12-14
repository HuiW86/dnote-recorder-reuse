import enum AppModel.RecordingText
import struct AppModel.TranscriptClip
import struct Library.TranscriptSegment
import SwiftUI

/// 分享这一段 on the Mac (features.md X29, #237): a run of transcript lines as an `.m4a`, a picture
/// or copied text. The range and the lines' format are the iPhone's `TranscriptClip`; nothing is
/// sent anywhere.
extension Recording {
    /// The most lines one clip can hold, as on the iPhone.
    static var clipLineLimit: Int { 60 }

    /// Nil without audio, with the lines out of order or range, or when they span no time.
    func clip(first: Int, last: Int) -> TranscriptClip? {
        guard !textOnly, last - first < Self.clipLineLimit else { return nil }
        return TranscriptClip.make(segments: transcriptLines(clean: true), first: first, last: last,
                                   durationMs: Int((duration * 1000).rounded()))
    }

    /// The clip's lines with their times, in the version (polished or original) on screen.
    func clipText(_ clip: TranscriptClip, clean: Bool) -> String {
        clip.text(of: transcriptLines(clean: clean), name: subtitleName)
    }

    /// 「标题 · 00:12:05」, the picture's title.
    func clipTitle(_ clip: TranscriptClip) -> String {
        displayTitle + " · " + RecordingText.clock(seconds: clip.startMs / 1000)
    }
}

nonisolated enum ClipAudio {
    struct Missing: LocalizedError {
        var errorDescription: String? { String(localized: "这台 Mac 上没有这条录音的音频文件") }
    }

    /// Only `rangeMs` of beanpod's WAV, as AAC. The stored recording is only read.
    static func m4a(fromWAV wav: URL, rangeMs: Range<Int>) throws -> Data {
        guard FileManager.default.fileExists(atPath: wav.path) else { throw Missing() }
        let out = FileManager.default.temporaryDirectory.appendingPathComponent("wenjian-clip-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: out) }
        try BridgeFiles.m4a(fromWAV: wav, to: out, rangeMs: rangeMs)
        return try Data(contentsOf: out)
    }
}

/// The line 「分享这一段…」 was chosen on.
struct ClipStart: Identifiable {
    let index: Int
    var id: Int { index }
}

/// What the sheet hands back: exactly what it showed, and how to share it.
private struct ClipChoice {
    enum Kind { case audio, image, copy }
    let kind: Kind
    let clip: TranscriptClip
    let title: String
    let text: String

    /// The same lines and kind, with the title and text as the recording reads now.
    func refreshed(from recording: Recording, clean: Bool) -> ClipChoice {
        ClipChoice(kind: kind, clip: clip, title: recording.clipTitle(clip), text: recording.clipText(clip, clean: clean))
    }
}

extension BeanStore {
    fileprivate func shareClip(_ choice: ClipChoice, of recording: Recording) {
        switch choice.kind {
        case .audio:
            let wav = wavURL(recording.id), range = choice.clip.startMs..<choice.clip.endMs
            saveMeetingFiles(title: recording.displayTitle + " " + String(localized: "片段"), ext: "m4a") {
                [try ClipAudio.m4a(fromWAV: wav, rangeMs: range)]
            }
        case .image:
            exportMeetingDocument(title: choice.title, text: choice.text, format: .png)
        case .copy:
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(choice.text, forType: .string)
            toast("doc.on.doc", String(localized: "已拷贝这一段"))
        }
    }
}

extension View {
    /// Shows 「分享这一段」 while `start` is set. `clean`: the polished lines are on screen.
    /// `gate` is the 外发软关卡 (X23): the picture and the copied text wait for the review list while
    /// items are open; the audio never does.
    func clipSharing(_ recording: Recording, clean: Bool, start: Binding<ClipStart?>,
                     gate: @escaping (OutgoingKind, @escaping () -> Void) -> Void = { $1() }) -> some View {
        modifier(ClipSharing(recording: recording, clean: clean, start: start, gate: gate))
    }
}

private struct ClipSharing: ViewModifier {
    @Environment(BeanStore.self) private var store
    let recording: Recording
    let clean: Bool
    @Binding var start: ClipStart?
    let gate: (OutgoingKind, @escaping () -> Void) -> Void
    @State private var chosen: ClipChoice?

    func body(content: Content) -> some View {
        // The save panel is modal: it opens after the sheet has closed, not over it.
        content.sheet(item: $start, onDismiss: {
            guard let choice = chosen else { return }
            chosen = nil
            let id = recording.id, isClean = clean
            // The text is read again when it leaves, so a review done in between is in it.
            let share: () -> Void = {
                let current = store.recording(id) ?? recording
                store.shareClip(choice.refreshed(from: current, clean: isClean), of: current)
            }
            switch choice.kind {
            case .audio: share()
            case .image: gate(.export, share)
            case .copy: gate(.copy, share)
            }
        }) { start in
            ClipSheet(recording: recording, clean: clean, first: start.index) { chosen = $0 }
        }
    }
}

private struct ClipSheet: View {
    let recording: Recording
    let clean: Bool
    let first: Int
    let choose: (ClipChoice) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var last: Int

    init(recording: Recording, clean: Bool, first: Int, choose: @escaping (ClipChoice) -> Void) {
        self.recording = recording
        self.clean = clean
        self.first = first
        self.choose = choose
        _last = State(initialValue: first)
    }

    var body: some View {
        let lines = recording.transcriptLines(clean: clean)
        let clip = recording.clip(first: first, last: last)
        VStack(alignment: .leading, spacing: 14) {
            Text("分享这一段").font(.title2.bold())
            Text("从「\(lines.indices.contains(first) ? short(lines[first].text) : "")」开始，最多选 \(Recording.clipLineLimit) 句。")
                .foregroundStyle(.secondary)
            Picker("到哪一句", selection: $last) {
                ForEach(Array(lines.indices.dropFirst(first).prefix(Recording.clipLineLimit)), id: \.self) { i in
                    Text(verbatim: clock(Double(lines[i].startMs) / 1000) + "  " + short(lines[i].text)).tag(i)
                }
            }
            if let clip {
                LabeledContent("时长", value: RecordingText.clock(seconds: (clip.durationMs + 999) / 1000))
                ScrollView {
                    Text(verbatim: recording.clipText(clip, clean: clean))
                        .textSelection(.enabled).lineSpacing(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            } else {
                Text("这一段没有时长，往后多选一句再试。").foregroundStyle(.secondary)
                Spacer()
            }
            HStack {
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Group {
                    Button("拷贝文字") { finish(.copy, clip) }
                    Button("导出图片…") { finish(.image, clip) }
                    Button("导出音频（M4A）…") { finish(.audio, clip) }.keyboardShortcut(.defaultAction)
                }
                .disabled(clip == nil)
            }
        }
        .padding(20)
        .frame(width: 520, height: 460)
    }

    private func finish(_ kind: ClipChoice.Kind, _ clip: TranscriptClip?) {
        guard let clip else { return }
        choose(ClipChoice(kind: kind, clip: clip, title: recording.clipTitle(clip), text: recording.clipText(clip, clean: clean)))
        dismiss()
    }

    /// Menu items do not truncate by themselves.
    private func short(_ text: String) -> String {
        let line = text.components(separatedBy: .newlines).joined(separator: " ")
        return line.count > 36 ? String(line.prefix(36)) + "…" : line
    }
}
