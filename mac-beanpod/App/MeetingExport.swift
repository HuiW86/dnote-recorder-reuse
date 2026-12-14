import AppKit
import Foundation
import MeetingDocuments
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum MeetingDocumentFormat: String, CaseIterable, Sendable {
    case pdf, docx, png

    var label: String {
        switch self {
        case .pdf: "PDF"
        case .docx: "Word (.docx)"
        case .png: String(localized: "图片（PNG）")
        }
    }
}

extension Recording {
    /// 纪要导出成 PDF、Word、图片用的纯文本：** 标记去掉，PDF、Word 里不会出现星号。
    var notesExportBody: String {
        var blocks = [SummaryMarkup.plain(summary ?? "")]
        if !currentChapters.isEmpty {
            blocks.append(([String(localized: "章节")] + Chapters.exportLines(currentChapters)).joined(separator: "\n"))
        }
        for section in sections {
            // 子主题、细分要点逐级缩进
            var lines: [String] = []
            section.walk { part, level in
                let indent = String(repeating: "　", count: level - 1)
                lines.append(indent + SummaryMarkup.plain(part.heading))
                lines += part.items.map { indent + "• " + SummaryMarkup.plain($0) }
            }
            blocks.append(lines.joined(separator: "\n"))
        }
        if !todos.isEmpty {
            blocks.append(([String(localized: "待办")] + todos.map { ($0.done ? "☑ " : "☐ ") + SummaryMarkup.plain($0.text) }).joined(separator: "\n"))
        }
        if !people.isEmpty { blocks.append(people.joined(separator: "、")) }
        if !tags.isEmpty { blocks.append(tags.map { "#" + $0 }.joined(separator: " ")) }
        return blocks.filter { !$0.isEmpty }.joined(separator: "\n\n")
    }

    var transcriptExportBody: String {
        if segments.isEmpty { return transcript ?? "" }
        return segments.map { segment in
            let speaker = segment.speaker.flatMap { speakers.indices.contains($0) ? speakers[$0] : nil }
            return [clock(segment.start), speaker, segment.text].compactMap { $0 }.joined(separator: "  ")
        }.joined(separator: "\n\n")
    }
}

struct MeetingDocumentMenu: View {
    @Environment(BeanStore.self) private var store
    let label: String
    let title: String
    /// Read when the export runs, so a review done just before it (外发软关卡) is in the file.
    let text: () -> String
    /// 外发软关卡 (X23): runs the export at once, or after the review list.
    var gate: (@escaping () -> Void) -> Void = { $0() }

    var body: some View {
        Menu(label) {
            ForEach(MeetingDocumentFormat.allCases, id: \.self) { format in
                Button(format.label) {
                    gate { store.exportMeetingDocument(title: title, text: text(), format: format) }
                }
            }
        }
        .disabled(text().trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }
}

extension BeanStore {
    func exportMeetingDocument(title: String, text: String, format: MeetingDocumentFormat) {
        saveMeetingFiles(title: title, ext: format.rawValue) {
            switch format {
            case .pdf: [MeetingPDF.pdf(title: title, body: text)]
            case .docx: [MeetingDOCX.docx(title: title, body: text)]
            case .png: try MeetingImageExport.pages(title: title, body: text)
            }
        }
    }

    func exportMeetingMap(_ recording: Recording) {
        let title = recording.displayTitle
        let outline = recording.meetingOutline
        saveMeetingFiles(title: title + " - " + String(localized: "思维导图"), ext: "png") {
            [try MeetingImageExport.mindMap(title: title, outline: outline)]
        }
    }

    /// Multi-page images are committed as one numbered directory, so a failed write cannot leave a partial set.
    func saveMeetingFiles(title: String, ext: String, render: @escaping @Sendable () throws -> [Data]) {
        toast("doc", String(localized: "正在准备导出…"))
        Task {
            do {
                let files = try await Task.detached(priority: .userInitiated, operation: render).value
                guard !files.isEmpty, files.allSatisfy({ !$0.isEmpty }) else { throw CocoaError(.fileWriteUnknown) }
                let name = Self.exportName(title)
                if files.count == 1 {
                    let panel = NSSavePanel()
                    panel.canCreateDirectories = true
                    panel.allowedContentTypes = [UTType(filenameExtension: ext) ?? .data]
                    panel.nameFieldStringValue = name + "." + ext
                    if !settings.exportFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.exportFolder) }
                    guard panel.runModal() == .OK, let url = panel.url else { return }
                    try await Task.detached(priority: .userInitiated) {
                        try files[0].write(to: url, options: .atomic)
                    }.value
                    settings.exportFolder = url.deletingLastPathComponent().path
                } else {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.canCreateDirectories = true
                    if !settings.exportFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.exportFolder) }
                    guard panel.runModal() == .OK, let folder = panel.url else { return }
                    try await Task.detached(priority: .userInitiated) {
                        try Self.writeMeetingPages(files, to: folder, name: name)
                    }.value
                    settings.exportFolder = folder.path
                }
                toast("checkmark.circle", String(localized: "已导出 \(files.count) 个文件"))
            } catch {
                toast("exclamationmark.triangle", String(localized: "导出失败：\(error.localizedDescription)"))
            }
        }
    }

    private static func exportName(_ title: String) -> String {
        var name = ""
        for character in title {
            let next: Character = "/:\\\n\r".contains(character) ? "-" : character
            guard name.utf8.count + String(next).utf8.count <= 200 else { break }
            name.append(next)
        }
        return name.isEmpty || name == "." || name == ".." ? String(localized: "录音") : name
    }

    nonisolated static func writeMeetingPages(_ pages: [Data], to folder: URL, name: String) throws {
        let manager = FileManager.default
        let staging = folder.appendingPathComponent(".wenjian-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: staging) }
        for (index, data) in pages.enumerated() {
            try data.write(to: staging.appendingPathComponent(String(format: "%04d.png", index + 1)))
        }
        for index in 1...9999 {
            let destination = folder.appendingPathComponent(index == 1 ? name : "\(name) (\(index))", isDirectory: true)
            do {
                try manager.moveItem(at: staging, to: destination)
                return
            } catch let error as CocoaError where error.code == .fileWriteFileExists { continue }
        }
        throw CocoaError(.fileWriteFileExists)
    }
}

struct MeetingMapPane: View {
    @Environment(BeanStore.self) private var store
    let recording: Recording
    /// 外发软关卡 (X23) before the PNG is exported.
    var gate: (OutgoingKind, @escaping () -> Void) -> Void = { $1() }
    @State private var image: NSImage?
    @State private var error: String?
    @State private var fullSize = false

    private var mapDescription: String {
        ([recording.displayTitle] + recording.meetingOutline.flatMap { [$0.title] + $0.points }).joined(separator: "。")
    }

    private struct Input: Equatable {
        var title: String
        var outline: [OutlineItem]
    }

    var body: some View {
        let input = Input(title: recording.displayTitle, outline: recording.meetingOutline)
        VStack(alignment: .leading, spacing: 12) {
            if input.outline.isEmpty && !recording.hasSpokenContent {
                Text("这条录音里没有识别到说话内容。")
            } else if input.outline.isEmpty {
                Text("整理这条录音后，可在这里查看思维导图。")
                Button("生成纪要") { store.process(recording.id) }.disabled(store.stages[recording.id] != nil)
            } else if let image {
                HStack {
                    Button(fullSize ? "适合宽度" : "查看原图") { fullSize.toggle() }
                    Button("导出思维导图 PNG…") {
                        let id = recording.id
                        gate(.export) { if let r = store.recording(id) { store.exportMeetingMap(r) } }
                    }
                }
                if fullSize {
                    ScrollView(.horizontal) { Image(nsImage: image).accessibilityLabel(mapDescription) }
                } else {
                    Image(nsImage: image).resizable().scaledToFit().accessibilityLabel(mapDescription)
                }
            } else if let error {
                Text(error)
            } else {
                ProgressView()
            }
        }
        .task(id: input) {
            image = nil
            error = nil
            guard !input.outline.isEmpty else { return }
            do {
                let title = input.title, outline = input.outline
                let data = try await Task.detached(priority: .userInitiated) {
                    try MeetingImageExport.mindMap(title: title, outline: outline)
                }.value
                try Task.checkCancellation()
                guard let rendered = NSImage(data: data) else { throw CocoaError(.fileReadCorruptFile) }
                image = rendered
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .accessibilityElement(children: .contain)
    }
}
