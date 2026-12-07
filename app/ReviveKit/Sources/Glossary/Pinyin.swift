/// Toneless pinyin of the GB 2312 characters (ADR-015 item 7), from `PinyinTable.swift`, which
/// `scripts/make_pinyin.py` generates. Not `CFStringTransform`: that is missing on Linux and would
/// not match the Python twin (client/glossary_recall.py).
public enum Pinyin {
    /// Every reading of each character in the table.
    static let readings: [Unicode.Scalar: Set<String>] = {
        var table: [Unicode.Scalar: Set<String>] = [:]
        for row in rows {
            guard let space = row.firstIndex(of: " ") else { continue }
            let syllable = String(row[..<space])
            for scalar in row[row.index(after: space)...].unicodeScalars {
                table[scalar, default: []].insert(syllable)
            }
        }
        return table
    }()

    /// The readings of one character, sorted; empty if it is not in the table.
    public static func readings(of scalar: Unicode.Scalar) -> [String] {
        readings[scalar].map { $0.sorted() } ?? []
    }

    /// The syllable with the usual confusions folded: zh/z, ch/c, sh/s, initial n/l, and
    /// ang/an, eng/en, ing/in.
    static func fuzzy(_ syllable: String) -> String {
        var s = syllable
        if let hard = ["zh", "ch", "sh"].first(where: { s.hasPrefix($0) }) {
            s = String(hard.prefix(1)) + s.dropFirst(2)
        } else if s.hasPrefix("n"), s != "n", s != "ng" {
            s = "l" + s.dropFirst()
        }
        if s.hasSuffix("ang") || s.hasSuffix("eng") || s.hasSuffix("ing") {
            s.removeLast()
        }
        return s
    }

    /// 0 same, 1 same after `fuzzy`, 2 one letter apart, 3 otherwise.
    static func syllableCost(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        if fuzzy(a) == fuzzy(b) { return 1 }
        return editDistance(Array(a.utf8), Array(b.utf8)) == 1 ? 2 : 3
    }

    /// The cheapest pair of readings of two characters that both have readings.
    static func characterCost(_ a: Unicode.Scalar, _ b: Unicode.Scalar) -> Int {
        if a == b { return 0 }
        guard let ra = readings[a], let rb = readings[b] else { return 3 }
        var best = 3
        for x in ra {
            for y in rb {
                best = min(best, syllableCost(x, y))
                if best == 0 { return 0 }
            }
        }
        return best
    }
}

/// Levenshtein distance.
func editDistance<T: Equatable>(_ a: [T], _ b: [T]) -> Int {
    var row = Array(0...b.count)
    for (i, ca) in a.enumerated() {
        var previous = row[0]
        row[0] = i + 1
        for (j, cb) in b.enumerated() {
            let next = min(row[j + 1] + 1, row[j] + 1, previous + (ca == cb ? 0 : 1))
            previous = row[j + 1]
            row[j + 1] = next
        }
    }
    return row[b.count]
}
