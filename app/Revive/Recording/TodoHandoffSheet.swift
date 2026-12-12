import AppModel
import EventKit
import EventKitUI
import MeetingDocuments
import SwiftUI
import UIKit

/// 「加到提醒事项和日历」 (features.md X28): picked to-dos go to Reminders in one step; each date
/// the summary mentions opens the system's event editor, so the user checks the title and time
/// before it is saved. Everything stays on this device; Reminders access is asked for only when
/// 「加入」 is tapped, and the calendar editor needs no access at all (iOS 17).
struct TodoHandoffSheet: View {
    let reminders: [ReminderDraft]
    let events: [EventDraft]
    let onAdded: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var picked: Set<Int>
    @State private var denied = false
    @State private var failed = false
    @State private var adding = false
    @State private var editing: EditingEvent?
    @State private var store = EKEventStore()

    init(reminders: [ReminderDraft], events: [EventDraft], done: [Bool], onAdded: @escaping (String) -> Void) {
        self.reminders = reminders
        self.events = events
        self.onAdded = onAdded
        // Open to-dos are picked; ticked ones are left out unless the user picks them.
        _picked = State(initialValue: Set(reminders.map(\.todoIndex).filter { !(done.indices.contains($0) && done[$0]) }))
    }

    var body: some View {
        NavigationStack {
            List {
                if denied {
                    Section {
                        Text("闻笺没有使用「提醒事项」的权限。可以到「设置 → 闻笺 → 提醒事项」里打开。")
                        Button("去设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                }
                if !reminders.isEmpty { reminderSection }
                if !events.isEmpty { eventSection }
            }
            .navigationTitle("加到提醒事项和日历")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                if !reminders.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(picked.isEmpty ? "加入" : "加入 \(picked.count) 条") { addReminders() }
                            .disabled(picked.isEmpty || adding)
                    }
                }
            }
            .alert("没能加到提醒事项，请重试", isPresented: $failed) {
                Button("好", role: .cancel) {}
            }
            .sheet(item: $editing) { item in
                EventEditor(store: store, draft: item.draft) { saved in
                    editing = nil
                    if saved { onAdded("已加到日历") }
                }
                .ignoresSafeArea()
            }
        }
    }

    private var reminderSection: some View {
        Section {
            ForEach(reminders, id: \.todoIndex) { draft in
                Button { toggle(draft.todoIndex) } label: {
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Image(systemName: picked.contains(draft.todoIndex) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(picked.contains(draft.todoIndex) ? Theme.accent : Theme.inkMuted)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draft.title).foregroundStyle(Theme.ink)
                            if let due = draft.due {
                                Text("截止 " + Self.timeText(due)).font(.subheadline).foregroundStyle(Theme.inkMuted)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(picked.contains(draft.todoIndex) ? .isSelected : [])
            }
        } header: {
            Text("待办加到提醒事项")
        } footer: {
            Text("提醒的备注里带着这条录音的链接，点一下回到闻笺。")
        }
    }

    private var eventSection: some View {
        Section {
            ForEach(Array(events.enumerated()), id: \.offset) { _, draft in
                Button { editing = EditingEvent(draft: draft) } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(draft.title).foregroundStyle(Theme.ink)
                            Text(Self.timeText(draft.time) + "（原文「\(draft.time.text)」）")
                                .font(.subheadline).foregroundStyle(Theme.inkMuted)
                        }
                        Spacer()
                        Image(systemName: "calendar.badge.plus").foregroundStyle(Theme.accent)
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("打开日历，改好标题和时间再存")
            }
        } header: {
            Text("提到的时间加到日历")
        } footer: {
            Text("时间按录音那天推算，加入前可以改标题和时间。")
        }
    }

    private func toggle(_ index: Int) {
        if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
    }

    /// 「12月16日 周三 15:00」, or without the time for a whole day.
    static func timeText(_ time: FoundTime) -> String {
        let weekdays = ["周日", "周一", "周二", "周三", "周四", "周五", "周六"]
        let calendar = Calendar.current
        let c = calendar.dateComponents([.month, .day, .weekday], from: time.date)
        let day = "\(c.month ?? 0)月\(c.day ?? 0)日 \(weekdays[((c.weekday ?? 1) - 1) % 7])"
        return time.hasTime ? day + " " + RecordingText.time(time.date) : day
    }

    private func addReminders() {
        adding = true
        store.requestFullAccessToReminders { granted, _ in
            Task { @MainActor in
                guard granted else {
                    adding = false
                    denied = true
                    return
                }
                saveReminders()
            }
        }
    }

    private func saveReminders() {
        defer { adding = false }
        guard let list = store.defaultCalendarForNewReminders() else {
            failed = true
            return
        }
        let chosen = reminders.filter { picked.contains($0.todoIndex) }
        do {
            for draft in chosen {
                let reminder = EKReminder(eventStore: store)
                reminder.calendar = list
                reminder.title = draft.title
                reminder.notes = draft.notes + "\n" + draft.link.absoluteString
                reminder.url = draft.link
                if let due = draft.due {
                    let parts: Set<Calendar.Component> = due.hasTime
                        ? [.year, .month, .day, .hour, .minute] : [.year, .month, .day]
                    reminder.dueDateComponents = Calendar.current.dateComponents(parts, from: due.date)
                }
                try store.save(reminder, commit: false)
            }
            try store.commit()
            onAdded("已加到提醒事项 \(chosen.count) 条")
            dismiss()
        } catch {
            store.reset()
            failed = true
        }
    }
}

private struct EditingEvent: Identifiable {
    let id = UUID()
    let draft: EventDraft
}

/// The system's event editor, filled in from a draft. On iOS 17 it runs outside the app, so it
/// needs no calendar access: the user saves or cancels there.
private struct EventEditor: UIViewControllerRepresentable {
    let store: EKEventStore
    let draft: EventDraft
    let onEnd: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onEnd: onEnd) }

    func makeUIViewController(context: Context) -> EKEventEditViewController {
        let event = EKEvent(eventStore: store)
        event.title = draft.title
        event.startDate = draft.time.date
        event.endDate = draft.end
        event.isAllDay = !draft.time.hasTime
        event.notes = draft.notes + "\n" + draft.link.absoluteString
        event.url = draft.link
        let controller = EKEventEditViewController()
        controller.eventStore = store
        controller.event = event
        controller.editViewDelegate = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: EKEventEditViewController, context: Context) {}

    // UIKit calls the delegate on the main thread; the SDK does not say so yet.
    @MainActor final class Coordinator: NSObject, @preconcurrency EKEventEditViewDelegate {
        let onEnd: (Bool) -> Void

        init(onEnd: @escaping (Bool) -> Void) { self.onEnd = onEnd }

        func eventEditViewController(_ controller: EKEventEditViewController,
                                     didCompleteWith action: EKEventEditViewAction) {
            onEnd(action == .saved)
        }
    }
}
