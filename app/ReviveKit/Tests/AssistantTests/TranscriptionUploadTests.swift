import Foundation
import Glossary
import Testing
@testable import Assistant

// Hotwords in the OpenAI-compatible upload (test-spec.md T-M2-55; ADR-015 item 9). Runs on Linux:
// CloudTranscriberTests checks the same against a stub service on macOS.
struct TranscriptionUploadTests {
    private typealias Attempt = TranscriptionUpload.Attempt

    /// Records every attempt and answers with the next status (200 when none is left).
    private actor Service {
        private(set) var attempts: [Attempt] = []
        private var statuses: [Int]

        init(_ statuses: [Int]) { self.statuses = statuses }

        func answer(_ attempt: Attempt) throws -> String {
            attempts.append(attempt)
            let status = statuses.isEmpty ? 200 : statuses.removeFirst()
            guard status == 200 else { throw TranscriptionUpload.Refused(status: status, body: "no") }
            return "ok"
        }
    }

    @Test func promptIsTheHotwordsCutForTheEngine() {
        #expect(TranscriptionUpload.prompt(hotwords: ["林晓", "聚合平台"], baseURL: "https://api.openai.com/v1")
                == "林晓、聚合平台")
        #expect(TranscriptionUpload.prompt(hotwords: [], baseURL: "https://api.openai.com/v1") == nil)
        let many = (0..<200).map { "术语\($0)" }
        let prompt = TranscriptionUpload.prompt(hotwords: many, baseURL: "https://api.groq.com/openai/v1")
        #expect((prompt?.count ?? .max) <= HotwordLimits.transcriptionPrompt.maxCharacters!)
        #expect(prompt?.hasPrefix("术语0、术语1、") == true)
    }

    @Test func miMoGetsNoHotwords() {
        #expect(TranscriptionUpload.prompt(hotwords: ["林晓"], baseURL: "https://api.xiaomimimo.com/v1") == nil)
        #expect(TranscriptionUpload.prompt(hotwords: ["林晓"], baseURL: " https://API.XIAOMIMIMO.COM/v1 ") == nil)
        #expect(TranscriptionUpload.isMiMo("https://xiaomimimo.com/v1"))
        #expect(!TranscriptionUpload.isMiMo("https://notxiaomimimo.com/v1"))
        #expect(!TranscriptionUpload.isMiMo("https://api.siliconflow.cn/v1"))
    }

    /// A host written with the DNS root dot (`api.xiaomimimo.com.`) is the same host: still MiMo.
    @Test(arguments: ["https://api.xiaomimimo.com./v1", "https://API.XIAOMIMIMO.COM../v1", "https://xiaomimimo.com./v1"])
    func miMoWithATrailingDotGetsNoHotwords(url: String) {
        #expect(TranscriptionUpload.isMiMo(url))
        #expect(TranscriptionUpload.prompt(hotwords: ["林晓"], baseURL: url) == nil)
    }

    @Test func normalizedHostDropsCaseAndRootDots() {
        #expect(TranscriptionUpload.normalizedHost("https://Api.Example.COM../v1") == "api.example.com")
        #expect(TranscriptionUpload.normalizedHost("not a url") == "")
        #expect(!TranscriptionUpload.isMiMo("https://notxiaomimimo.com./v1"))
    }

    /// Without hotwords the fields and the body are byte for byte those of before X23.
    @Test func noHotwordsSendsTheRequestOfBefore() {
        let plain = TranscriptionUpload.fields(model: " whisper-1 ", language: "zh-CN",
                                               attempt: Attempt(detailed: true, prompt: nil))
        #expect(plain.map(\.0) == ["model", "language", "response_format"])
        #expect(plain.map(\.1) == ["whisper-1", "zh", "verbose_json"])
        let body = TranscriptionUpload.multipartBody(boundary: "B", fields: plain, fileName: "audio.m4a",
                                                     mimeType: "audio/mp4", file: Data("abc".utf8))
        let before = "--B\r\nContent-Disposition: form-data; name=\"model\"\r\n\r\nwhisper-1\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"language\"\r\n\r\nzh\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"response_format\"\r\n\r\nverbose_json\r\n"
            + "--B\r\nContent-Disposition: form-data; name=\"file\"; filename=\"audio.m4a\"\r\nContent-Type: audio/mp4\r\n\r\nabc\r\n"
            + "--B--\r\n"
        #expect(body == Data(before.utf8))
    }

    @Test func promptGoesInItsOwnField() {
        let fields = TranscriptionUpload.fields(model: "whisper-1", language: "zh-CN",
                                                attempt: Attempt(detailed: true, prompt: "林晓、聚合平台"))
        #expect(fields.map(\.0) == ["model", "language", "response_format", "prompt"])
        #expect(fields.last?.1 == "林晓、聚合平台")
        let body = String(decoding: TranscriptionUpload.multipartBody(
            boundary: "B", fields: fields, fileName: "a.m4a", mimeType: "audio/mp4", file: Data()), as: UTF8.self)
        #expect(body.contains("--B\r\nContent-Disposition: form-data; name=\"prompt\"\r\n\r\n林晓、聚合平台\r\n"))
    }

    @Test func refusedPromptIsDroppedAndTriedOnceMore() async throws {
        let service = Service([400])
        let reply = try await TranscriptionUpload.send(prompt: "林晓") { try await service.answer($0) }
        #expect(reply == "ok")
        #expect(await service.attempts == [Attempt(detailed: true, prompt: "林晓"), Attempt(detailed: true, prompt: nil)])
    }

    /// The prompt is dropped once; after that only the old verbose_json fallback is left.
    @Test func promptIsRetriedOnlyOnce() async throws {
        let service = Service([422, 422, 422])
        await #expect(throws: TranscriptionUpload.Refused(status: 422, body: "no")) {
            try await TranscriptionUpload.send(prompt: "林晓") { try await service.answer($0) }
        }
        #expect(await service.attempts == [
            Attempt(detailed: true, prompt: "林晓"), Attempt(detailed: true, prompt: nil), Attempt(detailed: false, prompt: nil),
        ])
        #expect(await service.attempts.filter { $0.prompt != nil }.count == 1)
    }

    @Test(arguments: [400, 405, 415, 422, 451])
    func anyFieldRejectionDropsThePrompt(status: Int) async throws {
        let service = Service([status])
        _ = try await TranscriptionUpload.send(prompt: "林晓") { try await service.answer($0) }
        #expect(await service.attempts.last == Attempt(detailed: true, prompt: nil))
    }

    /// A wrong key, address, size or a rate limit is not about the prompt: no second upload.
    @Test(arguments: [401, 403, 404, 408, 413, 429, 500, 503])
    func otherFailuresAreNotRetriedWithoutThePrompt(status: Int) async throws {
        let service = Service([status])
        await #expect(throws: TranscriptionUpload.Refused.self) {
            try await TranscriptionUpload.send(prompt: "林晓") { try await service.answer($0) }
        }
        #expect(await service.attempts == [Attempt(detailed: true, prompt: "林晓")])
    }

    /// Without a prompt the tries are those of before X23: detailed, then plain on 400 or 422.
    @Test func noPromptKeepsTheOldFallback() async throws {
        let refused = Service([400])
        _ = try await TranscriptionUpload.send(prompt: nil) { try await refused.answer($0) }
        #expect(await refused.attempts == [Attempt(detailed: true, prompt: nil), Attempt(detailed: false, prompt: nil)])

        let fine = Service([])
        _ = try await TranscriptionUpload.send(prompt: nil) { try await fine.answer($0) }
        #expect(await fine.attempts == [Attempt(detailed: true, prompt: nil)])

        let other = Service([415])
        await #expect(throws: TranscriptionUpload.Refused.self) {
            try await TranscriptionUpload.send(prompt: nil) { try await other.answer($0) }
        }
        #expect(await other.attempts.count == 1)
    }
}
