import AppModel
import Library
import SwiftUI

/// 说话人管理 (features.md X38, ADR-018; like 讯飞听见): everyone whose voice is kept on this
/// phone, 「我」 first. A voice comes from 「保存为说话人」 on a transcript.
struct VoiceprintsView: View {
    let env: AppEnvironment
    @State private var model: VoiceprintSettings?

    var body: some View {
        Group {
            if let model, let library = env.library {
                VoiceprintsContent(model: model, preferences: env.preferences, library: library)
            } else {
                ContentUnavailableView("无法读取声纹", systemImage: "exclamationmark.triangle")
                    .paperPage()
            }
        }
        .navigationTitle("说话人管理")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            if model == nil, let library = env.library { model = VoiceprintSettings(library: library) }
            model?.reload()
        }
    }
}

private struct VoiceprintsContent: View {
    @Bindable var model: VoiceprintSettings
    @Bindable var preferences: Preferences
    let library: RecordingLibrary
    @State private var adding = false
    /// 朗读录入 for this person.
    @State private var reading: Voiceprint?
    @State private var renaming: Voiceprint?
    @State private var newName = ""
    @State private var pendingDelete: Voiceprint?
    @State private var confirmingDeleteAll = false

    var body: some View {
        let counts = model.sampleCounts()
        List {
            Section {
                Toggle("声纹认人", isOn: $preferences.voiceprintsEnabled)
            } footer: {
                Text("区分发言人后，按这里存的声纹直接标上名字；没把握时会问「可能是 X？」。声纹只存在这部手机上，不上传、不同步、不随录音导出。")
            }
            .surfaceRows()
            Section {
                if model.people.isEmpty {
                    Text("还没有人。点「新增说话人」后朗读约 30 秒，或在录音的文字稿里点发言人名字，选「保存为说话人」。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                }
                ForEach(model.people) { person in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.isMe ? "\(person.name)（我）" : person.name)
                        Text(counts[person.id].map { "已存 \($0) 段声音，点一下再朗读一段" } ?? "还没有声音：点一下朗读约 30 秒，或在文字稿里「保存为说话人」")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkMuted)
                    }
                    .contentShape(Rectangle())
                    .onTapGesture { reading = person }
                    .swipeActions {
                        Button("删除", role: .destructive) { pendingDelete = person }
                        Button("改名") {
                            newName = person.name
                            renaming = person
                        }
                    }
                }
                Button("新增说话人", systemImage: "person.badge.plus") { adding = true }
            } header: {
                Text("说话人")
            } footer: {
                Text("给别人存声纹前，请先征得对方同意。删除后，已经标在文字稿里的名字会保留。")
            }
            .surfaceRows()
            if !model.people.isEmpty {
                Section {
                    Button("删除全部声纹", role: .destructive) { confirmingDeleteAll = true }
                }
                .surfaceRows()
            }
        }
        .paperBackground()
        .sheet(isPresented: $adding) {
            NewSpeakerSheet(canBeMe: model.canAddMe, problem: model.problem) { name, isMe, consented in
                guard let person = model.add(name: name, isMe: isMe, consented: consented) else { return false }
                // Straight on to the reading, once this sheet has gone.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(600))
                    reading = person
                }
                return true
            }
        }
        .sheet(item: $reading, onDismiss: { model.reload() }) { person in
            ReadingSheet(person: person, reading: VoiceReading(library: library))
        }
        .alert("改名", isPresented: renamingBinding, presenting: renaming) { person in
            TextField("名字", text: $newName)
            Button("保存") { model.rename(person.id, to: newName) }
            Button("取消", role: .cancel) {}
        } message: { _ in
            Text("所有录音里认出的这个人会一起改名。")
        }
        .confirmationDialog("删除这个人的声纹？", isPresented: deleteBinding, titleVisibility: .visible,
                            presenting: pendingDelete) { person in
            Button("删除", role: .destructive) { model.delete(person.id) }
        } message: { person in
            Text("「\(person.name)」的声纹会从这部手机上删除，以后不再自动认出。已标好的文字稿不变。")
        }
        .confirmationDialog("删除全部声纹？", isPresented: $confirmingDeleteAll, titleVisibility: .visible) {
            Button("全部删除", role: .destructive) { model.deleteAll() }
        } message: {
            Text("这部手机上存的所有声纹都会删除，无法恢复。已标好的文字稿不变。")
        }
    }

    private var renamingBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var deleteBinding: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }
}

/// 新增说话人, also used by 「保存为说话人」: a name, 「这是我」, and for anyone else the consent
/// tick (ADR-018 decision 1). `save` returns false when it could not be saved.
struct NewSpeakerSheet: View {
    let canBeMe: Bool
    var problem: String?
    let save: (String, Bool, Bool) -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var isMe = false
    @State private var consented = false

    var body: some View {
        NavigationStack {
            Form {
                TextField("名字", text: $name)
                if canBeMe { Toggle("这是我", isOn: $isMe) }
                if !isMe {
                    Toggle("对方已同意我保存声纹", isOn: $consented)
                }
                if let problem {
                    Text(problem).font(.footnote).foregroundStyle(Theme.inkMuted)
                }
            }
            .navigationTitle("新增说话人")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { if save(name, isMe, consented) { dismiss() } }
                        .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || (!isMe && !consented))
                }
            }
        }
        .presentationDetents([.medium])
    }
}

/// 朗读录入 (features.md X38, like 讯飞听见): read the passage aloud for about 30 seconds; only
/// the voiceprint is kept, the recording is removed.
private struct ReadingSheet: View {
    let person: Voiceprint
    @State var reading: VoiceReading
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text(person.isMe ? "请你用平常说话的音量，朗读下面这段话：" : "请「\(person.name)」用平常说话的音量，朗读下面这段话：")
                    .font(.subheadline)
                    .foregroundStyle(Theme.inkMuted)
                Text(VoiceReading.passage)
                    .font(.title3)
                    .foregroundStyle(Theme.ink)
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    switch reading.state {
                    case .recording:
                        let seconds = Int(reading.elapsed)
                        ProgressView(value: min(reading.elapsed, VoiceReading.targetSeconds), total: VoiceReading.targetSeconds)
                            .tint(Theme.accent)
                        Text(seconds < Int(VoiceReading.targetSeconds) ? "已读 \(seconds) 秒，读到 30 秒左右最好" : "已读 \(seconds) 秒，可以点「完成」")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkMuted)
                    case .saving:
                        HStack(spacing: 8) {
                            ProgressView()
                            Text("正在本机生成声纹").font(.footnote).foregroundStyle(Theme.inkMuted)
                        }
                    case .saved:
                        Label("已保存声纹，录音已删除", systemImage: "checkmark.circle")
                            .font(.footnote)
                            .foregroundStyle(Theme.ok)
                    case .idle:
                        Text("只保存由声音算出的声纹，朗读的录音用完即删。")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkMuted)
                    }
                }
                if let problem = reading.problem {
                    Text(problem).font(.footnote).foregroundStyle(.red)
                }
                Spacer()
                switch reading.state {
                case .idle:
                    Button("开始朗读") { Task { await reading.start() } }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                case .recording:
                    Button("完成") { Task { await reading.finish(as: person.id) } }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                case .saving:
                    EmptyView()
                case .saved:
                    Button("好") { dismiss() }
                        .buttonStyle(.borderedProminent)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding()
            .navigationTitle("朗读录入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        reading.cancel()
                        dismiss()
                    }
                    .disabled(reading.state == .saving)
                }
            }
        }
        .interactiveDismissDisabled(reading.state == .recording || reading.state == .saving)
    }
}
