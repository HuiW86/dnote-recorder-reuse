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
            if let model {
                VoiceprintsContent(model: model, preferences: env.preferences)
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
    @State private var adding = false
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
                    Text("还没有人。在录音的文字稿里点发言人名字，选「保存为说话人」。")
                        .font(.subheadline)
                        .foregroundStyle(Theme.inkMuted)
                }
                ForEach(model.people) { person in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(person.isMe ? "\(person.name)（我）" : person.name)
                        Text(counts[person.id].map { "已存 \($0) 段声音" } ?? "还没有声音，在文字稿里「保存为说话人」")
                            .font(.footnote)
                            .foregroundStyle(Theme.inkMuted)
                    }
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
                model.add(name: name, isMe: isMe, consented: consented) != nil
            }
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
