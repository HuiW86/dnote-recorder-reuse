import CloudLibrary
import Foundation
import LibraryCloud
import Testing

// X31: what the CloudKit layer keeps between launches.
struct CloudStateTests {
    private let id = UUID(uuidString: "6F1C0A52-3C2B-4E0A-9B44-0D6E1A2B3C4D")!

    private func entry(_ title: String) throws -> CloudState.Entry {
        var r = ExchangeRecord(name: .recording(id))
        r.write(["title": .string(title)], stamp: Stamp(millis: 1, node: "n"))
        return CloudState.Entry(record: r, pending: true, local: true)
    }

    @Test func sentOnlyWhenUnchangedSinceHandedOver() throws {
        let state = try CloudState(path: nil)
        let first = try entry("a")
        try state.save(first)
        try state.save(try entry("b"))
        try state.markSent([first.record]) // the server got "a"; "b" still has to go
        #expect(try state.pending().count == 1)
        try state.markSent([try entry("b").record])
        #expect(try state.pending().isEmpty)
    }

    @Test func serverFieldsSurviveARewrite() throws {
        let state = try CloudState(path: nil)
        try state.save(try entry("a"))
        try state.setSystemFields(Data([1, 2, 3]), for: .recording(id))
        try state.save(try entry("b"))
        #expect(try state.systemFields(.recording(id)) == Data([1, 2, 3]))
        try state.markAllPending()
        #expect(try state.systemFields(.recording(id)) == nil)
    }

    @Test func resetForgetsICloudButKeepsTheClock() throws {
        let state = try CloudState(path: nil)
        let clock = try state.clock()
        try state.save(try entry("a"))
        try state.setMeta(Data("x".utf8), for: "ck_engine_state")
        try state.setAlias(local: UUID(), exchange: id)
        try state.reset()
        #expect(try state.entries().isEmpty)
        #expect(try state.meta("ck_engine_state") == nil)
        #expect(try state.localID(forExchange: id) == id)
        #expect(try state.clock().node == clock.node)
    }
}
