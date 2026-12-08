// The JSON reader for term-correction replies (TermCorrector.parse). Not JSONDecoder: how it
// treats `0.0` for an Int, duplicate keys and keys that differ only in Unicode normalization is
// not the same on Darwin and Linux, nor the same as the backend's `json.loads`. These rules are
// written out here and in backend/revive_api/term_correction.py (`parse`), and both run the
// shared samples in Fixtures/prompts/term-correct-cases.json (`parse`):
//
// - RFC 8259 syntax only: no NaN or Infinity, no trailing commas, no leading zeros, no raw control
//   characters in strings, nothing but whitespace (space, tab, CR, LF) after the value.
// - A number is an integer only as written without a fraction or exponent: `0.0` and `1e2` are not.
//   An integer outside Int64 is kept as `.integer(nil)`.
// - A key twice in one object (compared as written: Unicode scalars) makes the text unreadable.
// - An escaped surrogate that is not half of a pair makes the text unreadable.
// - Nesting deeper than `maxDepth` makes the text unreadable.

enum StrictJSON: Equatable {
    case object([[Unicode.Scalar]: StrictJSON])
    case array([StrictJSON])
    case string(String)
    /// An integer literal; nil when it does not fit in Int.
    case integer(Int?)
    /// A number with a fraction or exponent.
    case fraction
    case bool(Bool)
    case null

    static let maxDepth = 64

    /// The value `text` holds, or nil when it is not readable by the rules above.
    static func read(_ text: String) -> StrictJSON? {
        var reader = Reader(scalars: Array(text.unicodeScalars))
        guard let value = reader.value(depth: 1) else { return nil }
        reader.skipSpace()
        return reader.index == reader.scalars.count ? value : nil
    }

    subscript(key: String) -> StrictJSON? {
        guard case .object(let members) = self else { return nil }
        return members[Array(key.unicodeScalars)]
    }

    private struct Reader {
        let scalars: [Unicode.Scalar]
        var index = 0

        private var next: Unicode.Scalar? { index < scalars.count ? scalars[index] : nil }

        mutating func skipSpace() {
            while let c = next, c == " " || c == "\t" || c == "\n" || c == "\r" { index += 1 }
        }

        private mutating func take(_ word: String) -> Bool {
            let word = Array(word.unicodeScalars)
            guard scalars.count - index >= word.count,
                  scalars[index..<index + word.count].elementsEqual(word) else { return false }
            index += word.count
            return true
        }

        mutating func value(depth: Int) -> StrictJSON? {
            skipSpace()
            switch next {
            case "{": return depth > maxDepth ? nil : object(depth: depth)
            case "[": return depth > maxDepth ? nil : array(depth: depth)
            case "\"": return string().map(StrictJSON.string)
            case "t": return take("true") ? .bool(true) : nil
            case "f": return take("false") ? .bool(false) : nil
            case "n": return take("null") ? .null : nil
            default: return number()
            }
        }

        private mutating func object(depth: Int) -> StrictJSON? {
            index += 1
            var members: [[Unicode.Scalar]: StrictJSON] = [:]
            skipSpace()
            if next == "}" { index += 1; return .object(members) }
            while true {
                skipSpace()
                guard next == "\"", let key = string() else { return nil }
                skipSpace()
                guard next == ":" else { return nil }
                index += 1
                guard let value = value(depth: depth + 1) else { return nil }
                let scalarKey = Array(key.unicodeScalars)
                guard members[scalarKey] == nil else { return nil }
                members[scalarKey] = value
                skipSpace()
                switch next {
                case ",": index += 1
                case "}": index += 1; return .object(members)
                default: return nil
                }
            }
        }

        private mutating func array(depth: Int) -> StrictJSON? {
            index += 1
            var items: [StrictJSON] = []
            skipSpace()
            if next == "]" { index += 1; return .array(items) }
            while true {
                guard let item = value(depth: depth + 1) else { return nil }
                items.append(item)
                skipSpace()
                switch next {
                case ",": index += 1
                case "]": index += 1; return .array(items)
                default: return nil
                }
            }
        }

        private mutating func hex4() -> UInt32? {
            guard scalars.count - index >= 4 else { return nil }
            var value: UInt32 = 0
            for c in scalars[index..<index + 4] {
                guard let digit = Int(String(c), radix: 16) else { return nil }
                value = value * 16 + UInt32(digit)
            }
            index += 4
            return value
        }

        private mutating func string() -> String? {
            index += 1
            var out = String.UnicodeScalarView()
            while let c = next {
                index += 1
                switch c {
                case "\"":
                    return String(out)
                case "\\":
                    guard let e = next else { return nil }
                    index += 1
                    switch e {
                    case "\"", "\\", "/": out.append(e)
                    case "b": out.append("\u{08}")
                    case "f": out.append("\u{0C}")
                    case "n": out.append("\n")
                    case "r": out.append("\r")
                    case "t": out.append("\t")
                    case "u":
                        guard var code = hex4() else { return nil }
                        if (0xD800...0xDBFF).contains(code) {
                            guard take("\\u"), let low = hex4(), (0xDC00...0xDFFF).contains(low) else { return nil }
                            code = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        }
                        guard let scalar = Unicode.Scalar(code) else { return nil }  // a lone low surrogate
                        out.append(scalar)
                    default:
                        return nil
                    }
                case _ where c.value < 0x20:
                    return nil
                default:
                    out.append(c)
                }
            }
            return nil
        }

        private mutating func digits() -> Int {
            let from = index
            while let c = next, ("0"..."9").contains(c) { index += 1 }
            return index - from
        }

        private mutating func number() -> StrictJSON? {
            let from = index
            if next == "-" { index += 1 }
            guard let first = next, ("0"..."9").contains(first) else { return nil }
            if first == "0" { index += 1 } else { _ = digits() }
            var integer = true
            if next == "." {
                index += 1
                guard digits() > 0 else { return nil }
                integer = false
            }
            if next == "e" || next == "E" {
                index += 1
                if next == "+" || next == "-" { index += 1 }
                guard digits() > 0 else { return nil }
                integer = false
            }
            guard integer else { return .fraction }
            var literal = String.UnicodeScalarView()
            literal.append(contentsOf: scalars[from..<index])
            return .integer(Int(String(literal)))
        }
    }
}
