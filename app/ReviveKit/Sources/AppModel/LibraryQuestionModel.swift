import Assistant
import Foundation
import Library
import Observation

/// "问问你的录音" on 知识库 (features.md G3, X32): one question across the whole library. The
/// transcript sentences and summary points that share words with it are found on the phone
/// (`PassageSearch`); only those go to the user's own service, after the user saw how many
/// (unless they chose not to be asked again). Each citation is one passage: its recording and the
/// time of its first sentence, played from there when tapped. Nothing here runs on its own.
@MainActor
@Observable
public final class LibraryQuestionModel {
    /// The answer and the recordings it cited, in order of first use.
    public struct Answer: Equatable, Sendable, Identifiable {
        public let id: UUID
        public let question: String
        /// What has arrived so far, without the model's `<think>` part.
        public var text: String
        /// Filled in when the whole answer is in: the passages its `[n]` marks name, in order of
        /// first use. A mark naming no passage that was sent is dropped.
        public var sources: [LibraryPassage]
        /// More is still coming (features.md G3 "SSE 流式").
        public var isStreaming: Bool
        /// The reply stopped part way; `text` is what arrived.
        public var isCutOff: Bool

        public init(id: UUID = UUID(), question: String, text: String, sources: [LibraryPassage] = [],
                    isStreaming: Bool = false, isCutOff: Bool = false) {
            self.id = id
            self.question = question
            self.text = text
            self.sources = sources
            self.isStreaming = isStreaming
            self.isCutOff = isCutOff
        }
    }

    /// A question waiting for 「发送」: what would leave the phone (X32, the outgoing soft gate).
    public struct Pending: Equatable, Sendable {
        public let question: String
        public let found: PassageSearch.Found

        /// 「会把 3 条录音里的 12 段原话和纪要发给你的 AI 服务。」
        public var text: String {
            "会把 \(found.recordingCount) 条录音里的 \(found.passages.count) 段原话和纪要发给你在设置里填的 AI 服务。"
        }
    }

    public private(set) var answer: Answer?
    public private(set) var pending: Pending?
    public private(set) var isAsking = false
    public var toast: Toast?

    /// Ask before sending, showing how much leaves the phone. The user can turn it off on the card.
    public var confirmsBeforeSending: Bool {
        get { access(keyPath: \.confirmsBeforeSending); return defaults.object(forKey: Self.confirmKey) as? Bool ?? true }
        set {
            withMutation(keyPath: \.confirmsBeforeSending) { defaults.set(newValue, forKey: Self.confirmKey) }
        }
    }
    static let confirmKey = "revive.askConfirmsSources"

    @ObservationIgnored private let library: RecordingLibrary
    @ObservationIgnored private let assistant: AssistantConfigSource?
    @ObservationIgnored private let asker: LibraryAsker
    @ObservationIgnored private var askTask: Task<Void, Never>?
    @ObservationIgnored private let defaults: UserDefaults

    public init(library: RecordingLibrary, assistant: AssistantConfigSource?, asker: LibraryAsker = LibraryAsker(),
                defaults: UserDefaults = .standard) {
        self.library = library
        self.assistant = assistant
        self.asker = asker
        self.defaults = defaults
    }

    /// A service is set; whether there are summaries to ask about is the page's call.
    public var isConfigured: Bool { assistant?.current() != nil }

    /// What leaves the phone, under the field.
    public var privacyNote: String {
        "提问时，先在这部手机上找出和问题相关的文字稿原话和纪要（最多 \(PassageSearch.passageLimit) 段），只把这些发给你在设置里填的 AI 服务；录音音频和整份文字稿不会发送。"
    }

    /// Finds the passages; sends at once, or waits for `send()` while `confirmsBeforeSending`.
    public func ask(_ question: String) {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isAsking, assistant?.current() != nil else { return }
        let found: PassageSearch.Found
        do {
            let snapshot = try library.snapshotForSync()
            found = PassageSearch.find(question, recordings: snapshot.recordings, transcripts: snapshot.transcripts,
                                       summaries: snapshot.summaries)
        } catch {
            toast = Toast("读不了录音库，请重试")
            return
        }
        guard !found.passages.isEmpty else {
            toast = Toast("还没有转成文字或整理好纪要的录音可以参考")
            return
        }
        let next = Pending(question: question, found: found)
        if confirmsBeforeSending {
            pending = next
        } else {
            send(next)
        }
    }

    /// 「发送」 on the card; `dontAskAgain` sends later questions without it.
    public func send(dontAskAgain: Bool = false) {
        guard let pending else { return }
        if dontAskAgain { confirmsBeforeSending = false }
        send(pending)
    }

    /// 「取消」 on the card: nothing is sent.
    public func cancelPending() {
        pending = nil
    }

    private func send(_ ready: Pending) {
        pending = nil
        guard !isAsking, let config = assistant?.current() else { return }
        let question = ready.question
        let passages = ready.found.passages
        let started: (pieces: AsyncThrowingStream<String, Error>, used: Int)
        do {
            started = try asker.answerStream(question: question, passages: passages, config: config)
        } catch {
            toast = Toast(Self.text(for: error))
            return
        }
        // The answer shows as it arrives; the recordings it cites are listed once it is complete.
        let current = Answer(question: question, text: "", isStreaming: true)
        answer = current
        isAsking = true
        askTask = Task {
            defer { isAsking = false }
            var raw = ""
            var shown: Bool { answer?.id == current.id }
            do {
                for try await piece in started.pieces {
                    raw += piece
                    guard shown else { return }
                    answer?.text = ChatClient.visibleText(raw)
                }
                guard shown else { return }
                let text = ChatClient.visibleText(raw)
                guard !text.isEmpty else {
                    answer = nil
                    toast = Toast(AssistantSettingsModel.text(for: .badReply("回复是空的")))
                    return
                }
                answer?.text = text
                answer?.sources = LibraryAsker.citations(in: text, count: started.used).map { passages[$0 - 1] }
                answer?.isStreaming = false
            } catch is CancellationError {
                // Cleared, or left the page.
            } catch {
                guard shown else { return }
                if ChatClient.visibleText(raw).isEmpty {
                    answer = nil
                    toast = Toast(Self.text(for: error))
                } else {
                    answer?.isStreaming = false
                    answer?.isCutOff = true
                    toast = Toast("回答没有收完整：" + Self.text(for: error))
                }
            }
        }
    }

    /// Clears the answer; one still arriving stops.
    public func clear() {
        askTask?.cancel()
        askTask = nil
        answer = nil
        pending = nil
    }

    private static func text(for error: Error) -> String {
        (error as? AssistantError).map(AssistantSettingsModel.text(for:)) ?? "提问失败，请重试"
    }
}
