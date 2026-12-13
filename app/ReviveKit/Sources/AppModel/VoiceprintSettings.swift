import Diarization
import Foundation
import Library
import Observation

/// 「说话人管理」 in settings (features.md X38, ADR-018 decisions 1, 2 and 7; like 讯飞听见):
/// everyone whose voice is kept, 「我」 first; add, rename, delete one, delete all. Voiceprints
/// stay on this device.
@MainActor
@Observable
public final class VoiceprintSettings {
    public private(set) var people: [Voiceprint] = []
    /// What went wrong last, for the sheet that added or renamed someone; nil when it worked.
    public var problem: String?

    @ObservationIgnored private let library: RecordingLibrary

    public init(library: RecordingLibrary) {
        self.library = library
        reload()
    }

    public func reload() {
        people = (try? library.voiceprints()) ?? []
    }

    /// There is no 「我」 yet, so 「这是我」 can be offered.
    public var canAddMe: Bool { !people.contains { $0.isMe } }

    /// Adds someone without a sample yet; their voice comes from 「保存为说话人」 or a reading.
    /// Returns nil and sets `problem` when it cannot.
    @discardableResult
    public func add(name: String, isMe: Bool, consented: Bool) -> Voiceprint? {
        defer { reload() }
        do {
            let person = try library.addVoiceprint(name: name, isMe: isMe, consented: consented)
            problem = nil
            return person
        } catch {
            problem = Self.text(for: error)
            return nil
        }
    }

    /// Renames someone here and on every transcript where they were recognised.
    public func rename(_ id: UUID, to name: String) {
        do {
            try library.renameVoiceprint(id: id, to: name)
            problem = nil
        } catch {
            problem = Self.text(for: error)
        }
        reload()
    }

    public func delete(_ id: UUID) {
        try? library.deleteVoiceprint(id: id)
        reload()
    }

    /// 「删除全部声纹」, also offered when 「声纹认人」 is turned off.
    public func deleteAll() {
        try? library.deleteAllVoiceprints()
        reload()
    }

    /// How many samples each person has, for 「已录 N 段」.
    public func sampleCounts() -> [UUID: Int] {
        let samples = (try? library.voiceprintSamples(model: SpeakerRecognizer.model)) ?? []
        return Dictionary(samples.map { ($0.voiceprintId, 1) }, uniquingKeysWith: +)
    }

    static func text(for error: Error) -> String {
        switch error as? VoiceprintError {
        case .emptyName: "先填名字"
        case .consentRequired: "要先确认对方同意保存声纹"
        case .meExists: "已经有「我」了"
        case .notFound: "这个人已被删除"
        case .changedMeanwhile: "发言人名字已更改，请重新确认"
        case .differentPeople: "两位发言人已关联不同身份，无法合并"
        case nil: "没能保存，请重试"
        }
    }
}
