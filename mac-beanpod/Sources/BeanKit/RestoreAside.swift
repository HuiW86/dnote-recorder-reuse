import Foundation

/// Files that 「最近删除」's restore moves out of the way while it copies a recording back
/// (闻笺 #181 review). The name carries the trash entry and is new on every attempt, so a file
/// left by an attempt that stopped half way never blocks the next one.
public enum RestoreAside {
    static let marker = ".replaced-"

    /// Where `file` goes while trash entry `entry` is being restored.
    public static func url(for file: URL, entry: UUID) -> URL {
        file.deletingLastPathComponent()
            .appendingPathComponent(file.lastPathComponent + marker + entry.uuidString + "-" + UUID().uuidString)
    }

    /// For a name made by `url(for:entry:)` and nothing else (a user's own
    /// 「library.json.replaced-backup」 is not one, #181 review): the file it stood in for and the
    /// trash entry. The name must end in exactly `.replaced-<uuid>-<uuid>`.
    public static func parse(_ name: String) -> (original: String, entry: UUID)? {
        guard let r = name.range(of: marker, options: .backwards), r.lowerBound > name.startIndex else { return nil }
        let tail = name[r.upperBound...]
        guard tail.count == 73, tail[tail.index(tail.startIndex, offsetBy: 36)] == "-",
              let entry = UUID(uuidString: String(tail.prefix(36))),
              UUID(uuidString: String(tail.suffix(36))) != nil else { return nil }
        return (String(name[..<r.lowerBound]), entry)
    }
}
