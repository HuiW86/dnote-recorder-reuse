import Foundation

/// Rebuild from the current transcript only. A third occurrence must stay ambiguous.
public struct MeetingSources: Sendable {
    private var unique = [String: Int]()

    public init(lines: [String]) {
        var seen = Set<String>()
        for (index, line) in lines.enumerated() {
            let key = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard key.filter({ $0.isLetter || $0.isNumber }).count >= 6 else { continue }
            unique[key] = seen.insert(key).inserted ? index : nil
        }
    }

    public func line(for point: String) -> Int? {
        unique[SummaryMarkup.plain(point).trimmingCharacters(in: .whitespacesAndNewlines)]
    }
}
