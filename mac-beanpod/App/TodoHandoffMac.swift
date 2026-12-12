import EventKit
import MeetingDocuments
import SwiftUI

/// 加到提醒事项和日历 on the Mac (闻笺 features.md X28, #237): a summary's to-dos become reminders,
/// and its dated lines calendar events, in the system's own stores on this Mac. Nothing is sent
/// anywhere; access is asked the first time.
nonisolated struct MacHandoffItem: Identifiable, Equatable, Sendable {
    enum Kind: Sendable { case reminder, event }
    let id: String
    let kind: Kind
    let title: String
    let line: String
    let due: FoundTime?

    static let titleLimit = 40

    /// To-dos (open ones picked by the sheet), then every line with a date, as events.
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
        for (i, line) in lines.enumerated() {
            guard let time = ChineseDateFinder.find(in: line, reference: reference, calendar: calendar).first else { continue }
            let title = clip(SummaryMarkup.todoParts(line)?.task ?? line)
            let key = "\(time.date.timeIntervalSince1970)-\(title)"
            guard seen.insert(key).inserted else { continue }
            out.append(MacHandoffItem(id: "event-\(i)", kind: .event, title: title, line: line, due: time))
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

    private var items: [MacHandoffItem] { MacHandoffItem.items(for: recording) }

    var body: some View {
        let items = items
        VStack(alignment: .leading, spacing: 14) {
            Text("加到提醒事项和日历").font(.title2.bold())
            Text("只存进这台 Mac 的「提醒事项」和「日历」，不会发给任何服务。").foregroundStyle(.secondary)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    section("待办 → 提醒事项", items.filter { $0.kind == .reminder })
                    section("写了日期的 → 日历", items.filter { $0.kind == .event })
                }
            }
            if let problem { Text(problem).foregroundStyle(Theme.rec) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }
                Button("加入") { add(items.filter { picked.contains($0.id) }) }
                    .keyboardShortcut(.defaultAction)
                    .disabled(picked.isEmpty || adding)
            }
        }
        .padding(20)
        .frame(width: 520, height: 520)
        .onAppear {
            // Open to-dos are picked; ticked ones and events are the user's choice.
            picked = Set(items.filter { item in
                guard item.kind == .reminder, let n = Int(item.id.dropFirst(5)) else { return false }
                return recording.todos.indices.contains(n) && !recording.todos[n].done
            }.map(\.id))
        }
    }

    @ViewBuilder private func section(_ title: LocalizedStringKey, _ list: [MacHandoffItem]) -> some View {
        if !list.isEmpty {
            Text(title).font(.headline).padding(.top, 6)
            ForEach(list) { item in
                Toggle(isOn: Binding(get: { picked.contains(item.id) },
                                     set: { if $0 { picked.insert(item.id) } else { picked.remove(item.id) } })) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                        if let due = item.due {
                            Text(due.date.formatted(date: .abbreviated, time: due.hasTime ? .shortened : .omitted) + "（\(due.text)）")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
        }
    }

    private func add(_ chosen: [MacHandoffItem]) {
        adding = true
        problem = nil
        let source = String(localized: "来自闻笺录音「\(recording.displayTitle)」")
        Task {
            defer { adding = false }
            let eventStore = EKEventStore()
            let reminders = chosen.filter { $0.kind == .reminder }
            let events = chosen.filter { $0.kind == .event }
            do {
                if !reminders.isEmpty {
                    guard try await eventStore.requestFullAccessToReminders() else {
                        problem = String(localized: "闻笺没有「提醒事项」的权限：到系统设置的「隐私与安全性 → 提醒事项」里打开。"); return
                    }
                    for item in reminders {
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
                }
                if !events.isEmpty {
                    guard try await eventStore.requestWriteOnlyAccessToEvents() else {
                        problem = String(localized: "闻笺没有「日历」的权限：到系统设置的「隐私与安全性 → 日历」里打开。"); return
                    }
                    for item in events {
                        guard let due = item.due else { continue }
                        let e = EKEvent(eventStore: eventStore)
                        e.title = item.title
                        e.notes = item.line + "\n" + source
                        e.isAllDay = !due.hasTime
                        e.startDate = due.date
                        e.endDate = due.date.addingTimeInterval(due.hasTime ? 3600 : 86_400)
                        e.calendar = eventStore.defaultCalendarForNewEvents
                        try eventStore.save(e, span: .thisEvent, commit: false)
                    }
                }
                try eventStore.commit()
                store.toast("checkmark.circle", String(localized: "已加入 \(chosen.count) 项"))
                dismiss()
            } catch {
                problem = error.localizedDescription
            }
        }
    }
}
