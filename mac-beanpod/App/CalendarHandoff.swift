import AppKit
import MeetingDocuments
import SwiftUI

/// A calendar event the user is still editing (闻笺 features.md X28, #237). macOS has no
/// EKEventEditViewController, so the Mac never writes to the calendar store itself: the user edits
/// this draft, it goes to the system's Calendar app as an .ics file, and Calendar asks before adding
/// it. scripts/check-m1-rules.sh keeps direct EventKit event writes out of mac-beanpod.
nonisolated struct CalendarDraft: Identifiable, Equatable, Sendable {
    let id: UUID
    var title: String
    var allDay: Bool
    private(set) var start: Date
    /// For an all-day event, a moment on its last day (inclusive).
    var end: Date
    var notes: String

    init(id: UUID = UUID(), title: String, time: FoundTime, notes: String) {
        self.id = id
        self.title = title
        self.notes = notes
        allDay = !time.hasTime
        start = time.date
        end = time.hasTime ? time.date.addingTimeInterval(3600) : time.date
    }

    /// Moves the event, keeping its length.
    mutating func move(to newStart: Date) {
        end = end.addingTimeInterval(newStart.timeIntervalSince(start))
        start = newStart
    }

    mutating func setAllDay(_ on: Bool) {
        allDay = on
        if !on, end <= start { end = start.addingTimeInterval(3600) }
    }

    var isValid: Bool {
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // Whole days compare by day: the pickers may leave any time of day in them.
        return allDay ? Calendar.current.compare(end, to: start, toGranularity: .day) != .orderedAscending : end > start
    }

    /// One VEVENT (RFC 5545). The UID is new for every hand-off, so Calendar never takes it for an
    /// update of an event it already has.
    func ics(uid: UUID = UUID(), now: Date = Date(), timeZone: TimeZone = .current) -> String {
        var local = Calendar(identifier: .gregorian)
        local.timeZone = timeZone
        var lines = ["BEGIN:VCALENDAR", "VERSION:2.0", "PRODID:-//Revive//Mac//ZH", "BEGIN:VEVENT",
                     "UID:\(uid.uuidString)", "DTSTAMP:\(Self.utc(now))"]
        if allDay {
            // DTEND is the day after the last one.
            let after = local.date(byAdding: .day, value: 1, to: end) ?? end.addingTimeInterval(86_400)
            lines += ["DTSTART;VALUE=DATE:\(Self.day(start, local))", "DTEND;VALUE=DATE:\(Self.day(after, local))"]
        } else {
            lines += ["DTSTART:\(Self.utc(start))", "DTEND:\(Self.utc(end))"]
        }
        lines += ["SUMMARY:\(Self.escape(title.trimmingCharacters(in: .whitespacesAndNewlines)))",
                  "DESCRIPTION:\(Self.escape(notes))", "END:VEVENT", "END:VCALENDAR"]
        return lines.map(Self.fold).joined(separator: "\r\n") + "\r\n"
    }

    private static func day(_ date: Date, _ calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private static func utc(_ date: Date) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.hour, .minute, .second], from: date)
        return day(date, calendar) + String(format: "T%02d%02d%02dZ", c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// Text values escape these, so a summary line can never add a property of its own.
    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: ";", with: "\\;")
            .replacingOccurrences(of: ",", with: "\\,")
            .components(separatedBy: "\r\n").joined(separator: "\n")
            .components(separatedBy: .newlines).joined(separator: "\\n")
    }

    /// Lines hold at most 75 octets; a longer one continues after CRLF and a space.
    private static func fold(_ line: String) -> String {
        var out = String.UnicodeScalarView()
        var used = 0
        for scalar in line.unicodeScalars {
            let size = String(scalar).utf8.count
            if used + size > 75 {
                out.append(contentsOf: "\r\n ".unicodeScalars)
                used = 1
            }
            out.append(scalar)
            used += size
        }
        return String(out)
    }
}

/// Opens a draft in the system's Calendar app, which asks before adding it. No calendar permission
/// is involved, and whether the user confirmed there is not known here.
enum CalendarHandoff {
    struct NoCalendarApp: LocalizedError {
        var errorDescription: String? { String(localized: "这台 Mac 上找不到系统的「日历」App，没有加入。") }
    }

    private static let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("wenjian-calendar", isDirectory: true)

    static func open(_ draft: CalendarDraft) async throws {
        // Calendar itself, not the default app for .ics files, which may add without asking.
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.iCal") else {
            throw NoCalendarApp()
        }
        let file = try write(draft, in: folder)
        do {
            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, any Error>) in
                NSWorkspace.shared.open([file], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { @Sendable _, error in
                    if let error { done.resume(throwing: error) } else { done.resume() }
                }
            }
        } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
    }

    /// Calendar reads the file after `open` returns, so it stays for now; files over an hour old go.
    static func write(_ draft: CalendarDraft, in folder: URL, now: Date = Date()) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        for old in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
            let changed = (try? old.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            if let changed, now.timeIntervalSince(changed) > 3600 { try? fm.removeItem(at: old) }
        }
        let file = folder.appendingPathComponent("\(UUID().uuidString).ics")
        try Data(draft.ics().utf8).write(to: file, options: .atomic)
        return file
    }
}

/// Edits one event before it goes to Calendar. 「取消」 hands nothing over.
struct CalendarDraftSheet: View {
    @State var draft: CalendarDraft
    let onOpened: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var opening = false
    @State private var problem: String?

    private var parts: DatePickerComponents { draft.allDay ? [.date] : [.date, .hourAndMinute] }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("加到日历").font(.title2.bold())
            Form {
                TextField("标题", text: $draft.title)
                Toggle("全天", isOn: Binding(get: { draft.allDay }, set: { draft.setAllDay($0) }))
                DatePicker("开始时间", selection: Binding(get: { draft.start }, set: { draft.move(to: $0) }), displayedComponents: parts)
                DatePicker("结束时间", selection: $draft.end, in: draft.start..., displayedComponents: parts)
                TextField("备注", text: $draft.notes, axis: .vertical).lineLimit(2...5)
            }
            Text("下一步会打开系统的「日历」，在那里确认后才会加入；在那里取消就不会加入。")
                .font(.caption).foregroundStyle(.secondary)
            if let problem { Text(problem).foregroundStyle(Theme.rec) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction).disabled(opening)
                Button("到「日历」里确认…") { open() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!draft.isValid || opening)
            }
        }
        .padding(20)
        .frame(width: 460)
        .interactiveDismissDisabled(opening)
    }

    private func open() {
        opening = true
        problem = nil
        Task {
            defer { opening = false }
            do {
                try await CalendarHandoff.open(draft)
                onOpened()
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
