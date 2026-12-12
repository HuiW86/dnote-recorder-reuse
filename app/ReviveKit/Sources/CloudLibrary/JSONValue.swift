import Foundation

/// A JSON value as stored in one field of an exchange record (ADR-017). Fields are kept as JSON,
/// not as typed values, so a field written by a newer app version survives a round trip through
/// an older one unchanged.
public enum JSONValue: Equatable, Hashable, Sendable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() {
            self = .null
        } else if let i = try? c.decode(Int64.self) {
            // Numbers first: a decoder that turned 0 and 1 into booleans would change a duration.
            self = .int(i)
        } else if let d = try? c.decode(Double.self) {
            self = .double(d)
        } else if let b = try? c.decode(Bool.self) {
            self = .bool(b)
        } else if let s = try? c.decode(String.self) {
            self = .string(s)
        } else if let a = try? c.decode([JSONValue].self) {
            self = .array(a)
        } else {
            self = .object(try c.decode([String: JSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .null: try c.encodeNil()
        case .bool(let b): try c.encode(b)
        case .int(let i): try c.encode(i)
        case .double(let d): try c.encode(d)
        case .string(let s): try c.encode(s)
        case .array(let a): try c.encode(a)
        case .object(let o): try c.encode(o)
        }
    }
}

/// One encoder and decoder for every typed view, so dates and keys read the same on all devices:
/// dates are whole milliseconds since 1970, keys are the Swift property names.
enum ExchangeCoding {
    static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        // Whole milliseconds, rounded: a date read back from a database that keeps milliseconds
        // must encode to the same number, or each device would see a change that is not there.
        e.dateEncodingStrategy = .custom { date, encoder in
            var c = encoder.singleValueContainer()
            try c.encode(Int64((date.timeIntervalSince1970 * 1000).rounded()))
        }
        e.outputFormatting = [.sortedKeys]
        return e
    }

    static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .millisecondsSince1970
        return d
    }

    /// A Codable value as the JSON object of its top-level properties.
    static func object<T: Encodable>(_ value: T) throws -> [String: JSONValue] {
        let data = try encoder().encode(value)
        guard case .object(let o) = try decoder().decode(JSONValue.self, from: data) else {
            throw ExchangeError.notAnObject
        }
        return o
    }

    static func value<T: Decodable>(_ type: T.Type, from object: [String: JSONValue]) throws -> T {
        try decoder().decode(T.self, from: encoder().encode(JSONValue.object(object)))
    }
}

public enum ExchangeError: Error, Equatable, Sendable {
    case notAnObject
    case wrongType(expected: RecordType, found: RecordType)
    case badRecordName(String)
    case badContentKey(String)
    case newerSchema(Int)
}
