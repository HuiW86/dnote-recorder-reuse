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

    /// For a name in the library folder made by `url(for:entry:)`: the file it stood in for, and
    /// the trash entry (nil when that part is unreadable). nil for any other name.
    public static func parse(_ name: String) -> (original: String, entry: UUID?)? {
        guard let r = name.range(of: marker), r.lowerBound > name.startIndex else { return nil }
        return (String(name[..<r.lowerBound]), UUID(uuidString: String(name[r.upperBound...].prefix(36))))
    }
}
