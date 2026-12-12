import EventKit
import MeetingDocuments
import SwiftUI

/// 加到提醒事项和日历 on the Mac (闻笺 features.md X28, #237): a summary's to-dos become reminders
/// in one step; each dated line is edited and then confirmed in the system's Calendar app
/// (CalendarHandoff.swift). Nothing is sent anywhere; Reminders access is asked for only when the
/// user adds reminders, and Calendar needs none.
nonisolated struct MacHandoffItem: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case reminder, event }
    let id: String
    let kind: Kind
    let title: String
    let line: String
    let due: FoundTime?

    static let titleLimit = 40

    /// To-dos (open ones picked by the sheet), then every date in every line, as events.
    static func items(for r: Recording, calendar: Calendar = .current) -> [MacHandoffItem] {
        let reference = r.date ?? Date()
        var out: [MacHandoffItem] = []
        for (i, todo) in r.todos.enumerated() {
            let task = SummaryMarkup.todoParts(todo.text)?.task ?? SummaryMarkup.plain(todo.text)
            let due = ChineseDateFinder.find(in: todo.text, reference: reference, calendar: calendar).first
            out.append(MacHandoffItem(id: "todo-\(i)", kind: .reminder, title: clip(task), line: SummaryMarkup.plain(todo.text), due: due))
        }
        var lines = r.todos.map { SummaryMarkup.plain($0.text) }
        lines += (r.summary ?? "").split(whereSeparator: { "。；;\n".contains($0) }).map { SummaryMarkup.plain(String($0)) }
        lines += r.sections.flatMap(\.allLines).map(SummaryMarkup.plain)
        var seen = Set<String>()
        for line in lines {
            let title = clip(SummaryMarkup.todoParts(line)?.task ?? line)
            for time in ChineseDateFinder.find(in: line, reference: reference, calendar: calendar) {
                let key = "\(time.date.timeIntervalSince1970)-\(title)"
                guard seen.insert(key).inserted else { continue }
                out.append(MacHandoffItem(id: "event-\(seen.count)", kind: .event, title: title, line: line, due: time))
            }
        }
        return out
    }

    static func clip(_ text: String) -> String {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.count > titleLimit ? String(t.prefix(titleLimit)) + "…" : t
    }
}

struct TodoHandoffMacSheet: View {
    let recording: Recording
    @Environment(BeanStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<String> = []
    @State private var adding = false
    @State private var problem: String?
    @State private var notice: String?
    @State private var editing: CalendarDraft?

    private var source: String { String(localized: "来自闻笺录音「\(recording.displayTitle)」") }

    var body: some View {
        let items = MacHandoffItem.items(for: recording)
        let reminders = items.filter { $0.kind == .reminder }
        let events = items.filter { $0.kind == .event }
        VStack(alignment: .leading, spacing: 14) {
            Text("加到提醒事项和日历").font(.title2.bold())
            Text("只交给这台 Mac 的「提醒事项」和「日历」，闻笺不会发给任何服务。").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if !reminders.isEmpty {
                        Text("待办加到提醒事项").font(.headline).padding(.top, 6)
                        ForEach(reminders) { reminderRow($0) }
                    }
                    if !events.isEmpty {
                        Text("提到的时间加到日历").font(.headline).padding(.top, 6)
                        Text("时间按录音那天推算。点一条，改好标题和时间，再到系统的「日历」里确认。")
                            .font(.caption).foregroundStyle(.secondary)
                        ForEach(events) { eventRow($0) }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let problem { Text(problem).foregroundStyle(Theme.rec) }
            if let notice { Text(notice).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
                if !reminders.isEmpty {
                    Button("加入提醒事项") { addReminders(reminders.filter { picked.contains($0.id) }) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(picked.isEmpty || adding)
                }
            }
        }
        .padding(20)
        .frame(width: 520, height: 520)
        .onAppear {
            // Open to-dos are picked; ticked ones are the user's choice.
            picked = Set(recording.todos.indices.filter { !recording.todos[$0].done }.map { "todo-\($0)" })
        }
        .sheet(item: $editing) { draft in
            CalendarDraftSheet(draft: draft) {
                // Calendar does not report back, so this never says the event was added.
                notice = String(localized: "已在「日历」里打开，在那里确认后才会加入。")
            }
        }
    }

    private func reminderRow(_ item: MacHandoffItem) -> some View {
        Toggle(isOn: Binding(get: { picked.contains(item.id) },
                             set: { if $0 { picked.insert(item.id) } else { picked.remove(item.id) } })) {
            label(item)
        }
        .toggleStyle(.checkbox)
    }

    private func eventRow(_ item: MacHandoffItem) -> some View {
        Button {
            guard let due = item.due else { return }
            notice = nil
            editing = CalendarDraft(title: item.title, time: due, notes: item.line + "\n" + source)
        } label: {
            HStack {
                label(item)
                Spacer()
                Image(systemName: "calendar.badge.plus").foregroundStyle(Theme.accent)
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("先改标题和时间，再到系统的「日历」里确认"))
    }

    private func label(_ item: MacHandoffItem) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(item.title)
            if let due = item.due {
                Text(due.date.formatted(date: .abbreviated, time: due.hasTime ? .shortened : .omitted) + "（\(due.text)）")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func addReminders(_ chosen: [MacHandoffItem]) {
        adding = true
        problem = nil
        Task {
            defer { adding = false }
            let eventStore = EKEventStore()
            do {
                guard try await eventStore.requestFullAccessToReminders() else {
                    problem = String(localized: "闻笺没有「提醒事项」的权限：到系统设置的「隐私与安全性 → 提醒事项」里打开。"); return
                }
                for item in chosen {
                    let r = EKReminder(eventStore: eventStore)
                    r.title = item.title
                    r.notes = item.line == item.title ? source : item.line + "\n" + source
                    r.calendar = eventStore.defaultCalendarForNewReminders()
                    if let due = item.due {
                        r.dueDateComponents = Calendar.current.dateComponents(
                            due.hasTime ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day], from: due.date)
                    }
                    try eventStore.save(r, commit: false)
                }
                try eventStore.commit()
                store.toast("checkmark.circle", String(localized: "已加到提醒事项 \(chosen.count) 条"))
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
