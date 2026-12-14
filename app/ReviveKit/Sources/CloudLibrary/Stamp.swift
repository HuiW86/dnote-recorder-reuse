import Foundation

/// When a field was last written, as a hybrid logical clock (ADR-017 decision 4): wall-clock
/// milliseconds, a counter for writes within the same millisecond or behind a clock that went back,
/// and the writing device, so two stamps are never equal unless they are the same write.
public struct Stamp: Codable, Hashable, Comparable, Sendable, CustomStringConvertible {
    public var millis: Int64
    public var counter: UInt32
    /// A random id per installation; never a device serial number or anything about the card.
    public var node: String

    public init(millis: Int64, counter: UInt32 = 0, node: String) {
        self.millis = millis
        self.counter = counter
        self.node = node
    }

    public static func < (a: Stamp, b: Stamp) -> Bool {
        (a.millis, a.counter, a.node) < (b.millis, b.counter, b.node)
    }

    public var description: String { "\(millis).\(counter)@\(node)" }

    private enum CodingKeys: String, CodingKey {
        case millis = "t", counter = "c", node = "n"
    }
}

/// Hands out stamps that only go forward on this device, even when the wall clock steps back, and
/// that land after every stamp this device has seen from others.
public struct HybridClock: Sendable, Equatable, Codable {
    public let node: String
    public private(set) var last: Stamp

    public init(node: String, last: Stamp? = nil) {
        self.node = node
        self.last = last ?? Stamp(millis: 0, node: node)
    }

    /// A stamp for a write made now.
    public mutating func tick(now: Date = Date()) -> Stamp {
        let wall = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        if wall > last.millis {
            last = Stamp(millis: wall, counter: 0, node: node)
        } else {
            last = Stamp(millis: last.millis, counter: last.counter + 1, node: node)
        }
        return last
    }

    /// Moves the clock past a stamp received from another device, so the next local write wins
    /// over what was just received.
    public mutating func observe(_ remote: Stamp, now: Date = Date()) {
        let wall = Int64((now.timeIntervalSince1970 * 1000).rounded(.down))
        let top = max(wall, last.millis, remote.millis)
        let counter: UInt32
        if top == last.millis && top == remote.millis {
            counter = max(last.counter, remote.counter) + 1
        } else if top == last.millis {
            counter = last.counter + 1
        } else if top == remote.millis {
            counter = remote.counter + 1
        } else {
            counter = 0
        }
        last = Stamp(millis: top, counter: counter, node: node)
    }
}
