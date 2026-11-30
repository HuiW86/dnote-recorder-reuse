import Foundation

/// Writing into a folder the user picked (an export into their notes) without ever replacing a
/// file already there (闻笺 #181 review).
public enum NewFile {
    /// Writes `data` as 「name.ext」 in `folder`, or 「name (2).ext」, 「name (3).ext」… when taken.
    /// Returns the URL written, or nil when nothing could be written.
    public static func write(_ data: Data, in folder: URL, name: String, ext: String) -> URL? {
        for n in 1...999 {
            let url = folder.appendingPathComponent(n == 1 ? "\(name).\(ext)" : "\(name) (\(n)).\(ext)")
            do {
                try data.write(to: url, options: .withoutOverwriting)
                return url
            } catch CocoaError.fileWriteFileExists {
                continue
            } catch {
                return nil
            }
        }
        return nil
    }
}
