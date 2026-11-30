@testable import BeanKit
import Foundation
import Testing

/// A restore that stopped half way must not block the next attempt (#181 review).
@Test func everyRestoreAttemptSetsAsideUnderANewName() {
    let file = URL(fileURLWithPath: "/lib/1700000000.wav")
    let entry = UUID()
    let first = RestoreAside.url(for: file, entry: entry)
    let second = RestoreAside.url(for: file, entry: entry)
    #expect(first != second)
    #expect(first.deletingLastPathComponent() == file.deletingLastPathComponent())
    for aside in [first, second] {
        let parsed = RestoreAside.parse(aside.lastPathComponent)
        #expect(parsed?.original == "1700000000.wav")
        #expect(parsed?.entry == entry)
    }
}

@Test func onlyAsideNamesParse() {
    #expect(RestoreAside.parse("1700000000.wav") == nil)
    #expect(RestoreAside.parse("library.json") == nil)
    #expect(RestoreAside.parse(".replaced-x") == nil)
    // A user's own backup next to the library is never taken for one (#181 review).
    #expect(RestoreAside.parse("library.json.replaced-local-backup") == nil)
    #expect(RestoreAside.parse("1.wav.replaced-\(UUID().uuidString)") == nil)
    #expect(RestoreAside.parse("1.wav.replaced-\(UUID().uuidString)-\(UUID().uuidString).bak") == nil)
}
