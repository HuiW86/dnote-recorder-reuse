// The request of an upload to an OpenAI-compatible `/audio/transcriptions` (`CloudTranscriber`)
// and the order of its fallbacks. Foundation only, apart from the upload itself, so the rules
// are tested on Linux too.

import Foundation
import Glossary

public enum TranscriptionUpload {
    /// One try of the upload.
    public struct Attempt: Equatable, Sendable {
        /// Ask for `verbose_json`, which has sentence timings.
        public var detailed: Bool
        /// The glossary's hotwords as the `prompt` field (ADR-015 item 9); `nil` sends none.
        public var prompt: String?

        public init(detailed: Bool, prompt: String?) {
            self.detailed = detailed
            self.prompt = prompt
        }
    }

    /// A reply other than 200, as the service sent it.
    public struct Refused: Error, Equatable, Sendable {
        public var status: Int
        public var body: String

        public init(status: Int, body: String) {
            self.status = status
            self.body = body
        }
    }

    /// The hotwords as a prompt, or `nil` for a service that is not given one: Xiaomi MiMo
    /// (ADR-015 item 9), and any request when there are no hotwords.
    public static func prompt(hotwords: [String], baseURL: String) -> String? {
        guard !isMiMo(baseURL) else { return nil }
        return Hotwords.prompt(hotwords, .transcriptionPrompt)
    }

    /// Xiaomi MiMo: hotwords are not sent to it (ADR-015 item 9). The host is compared without
    /// case and without the trailing root dot (`api.xiaomimimo.com.` is the same host).
    public static func isMiMo(_ baseURL: String) -> Bool {
        let host = normalizedHost(baseURL)
        return host == "xiaomimimo.com" || host.hasSuffix(".xiaomimimo.com")
    }

    /// The URL's host in lower case with any trailing root dots removed; empty when there is none.
    public static func normalizedHost(_ baseURL: String) -> String {
        var host = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))?.host?.lowercased() ?? ""
        while host.hasSuffix(".") { host.removeLast() }
        return host
    }

    /// The service would not take a field of the request: anything 4xx but a wrong key, a wrong
    /// address, a timeout, a file too large or a rate limit, which no change of fields can fix.
    public static func rejectsFields(_ status: Int) -> Bool {
        (400..<500).contains(status) && ![401, 403, 404, 408, 413, 429].contains(status)
    }

    /// Sends `attempt` and falls back in this order:
    /// 1. detailed, with the prompt when there is one;
    /// 2. a service that refuses the prompt (`rejectsFields`) is asked once more without it;
    /// 3. a service that refuses `verbose_json` (400, 422) gets a plain request.
    /// With no prompt this is the request and the fallback of before X23.
    public static func send<T>(prompt: String?, _ attempt: (Attempt) async throws -> T) async throws -> T {
        var current = Attempt(detailed: true, prompt: prompt)
        while true {
            do {
                return try await attempt(current)
            } catch let refused as Refused {
                if current.prompt != nil, rejectsFields(refused.status) {
                    current.prompt = nil
                } else if current.detailed, refused.status == 400 || refused.status == 422 {
                    current.detailed = false
                } else {
                    throw refused
                }
            }
        }
    }

    /// The form fields, in the order sent. Without a prompt they are those of before X23.
    public static func fields(model: String, language: String, attempt: Attempt) -> [(String, String)] {
        var fields = [("model", model.trimmingCharacters(in: .whitespacesAndNewlines))]
        if let code = language.split(separator: "-").first, !code.isEmpty { fields.append(("language", String(code))) }
        if attempt.detailed { fields.append(("response_format", "verbose_json")) }
        if let prompt = attempt.prompt { fields.append(("prompt", prompt)) }
        return fields
    }

    public static func multipartBody(boundary: String, fields: [(String, String)], fileName: String,
                                     mimeType: String, file: Data) -> Data {
        var body = Data()
        func line(_ text: String) { body.append(Data((text + "\r\n").utf8)) }
        for (name, value) in fields {
            line("--\(boundary)")
            line("Content-Disposition: form-data; name=\"\(name)\"")
            line("")
            line(value)
        }
        line("--\(boundary)")
        line("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"")
        line("Content-Type: \(mimeType)")
        line("")
        body.append(file)
        line("")
        line("--\(boundary)--")
        return body
    }
}
