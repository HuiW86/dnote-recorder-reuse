import AppModel
import CardLink
import CardProtocol
import CardService
import CardTestSupport
import Foundation
import Library
import Testing

// The Mac copies a card that stays bonded to its iPhone (#165).

@MainActor
struct CardCopyTests {
    private let library: RecordingLibrary
    private let preferences = Preferences(defaults: UserDefaults(suiteName: "test-\(UUID().uuidString)")!)

    init() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cardcopy-\(UUID().uuidString)")
        library = RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root))
    }

    private func model(_ card: FakeCard) throws -> CardCopyModel {
        try CardCopyModel(link: card, library: library, preferences: preferences, timing: fastTiming,
                          syncOptions: syncOptions)
    }

    private static func file(_ name: String, _ byte: UInt8) -> FakeCard.StoredFile {
        .init(name: name, content: Data(repeating: byte, count: 400))
    }

    /// The card's bond (the iPhone's) is never replaced or cleared, nothing is deleted from the
    /// card, no recording is started, and no rule-1 command is sent.
    private static func expectUntouched(_ card: FakeCard, bond: Data?, files: Int) {
        #expect(card.bondId == bond)
        #expect(card.files.count == files)
        let written = Set(card.writtenFrames.map { $0[$0.startIndex + 1] })
        #expect(written.isDisjoint(with: [0x91, 0xA0, 0xA2, 0x51, 0x93, 0x94, 0xB0, 0xB1]))
        #expect(card.wroteOnlyWhitelistedCommands)
    }

    @Test func copiesACardBondedToItsPhoneWithoutTakingItOver() async throws {
        let card = FakeCard(files: [Self.file("20261101090000.opus", 0x08)], paired: true)
        let bond = card.bondId
        let model = try model(card)
        model.startScan()
        await waitUntil("card found") { !model.candidates.isEmpty }
        await model.connect(try #require(model.candidates.first))
        #expect(model.errorText == nil)
        await waitUntil("copied") { (try? library.recordings().count) == 1 }
        await model.engine.idle()
        #expect(model.isConnected && !model.isScanning)
        #expect(model.card != nil && preferences.currentDeviceId == model.card?.id)
        #expect(model.card?.pairedAt == nil)  // known to this Mac, not paired with it
        Self.expectUntouched(card, bond: bond, files: 1)
    }

    /// A card that was never paired anywhere is copied too: nothing here needs a bond.
    @Test func copiesAnUnpairedCard() async throws {
        let card = FakeCard(files: [Self.file("20261101090000.opus", 0x08)], paired: false)
        let model = try model(card)
        model.startScan()
        await waitUntil("card found") { !model.candidates.isEmpty }
        await model.connect(try #require(model.candidates.first))
        await waitUntil("copied") { (try? library.recordings().count) == 1 }
        Self.expectUntouched(card, bond: nil, files: 1)
    }

    /// 取消 while the card is still answering: nothing is copied and the card is not remembered.
    @Test func cancellingTheConnectCopiesNothing() async throws {
        let card = FakeCard(files: [Self.file("20261101090000.opus", 0x08)], paired: true)
        card.faults = [.delayReply(.deviceInfo, milliseconds: 1_000)]
        let model = try model(card)
        model.startScan()
        await waitUntil("card found") { !model.candidates.isEmpty }
        let candidate = try #require(model.candidates.first)
        let connecting = Task { await model.connect(candidate) }
        await waitUntil("on the link") { model.linkState == .connected }
        model.cancelConnect()
        await connecting.value
        try await Task.sleep(for: .milliseconds(1_500))  // past the delayed 0x80
        #expect(!model.isConnected && model.choosing == nil && model.errorText == nil)
        #expect(try library.recordings().isEmpty)
        #expect(preferences.currentDeviceId == nil)
        #expect(!card.sentRequests.contains { $0.command == .listFiles })
    }

    /// Next launch: the remembered card is connected when it shows up, and its new recording
    /// copied. After 断开 it is not, until the user connects again.
    @Test func remembersTheCardAndConnectsWhenSeenAgain() async throws {
        let first = FakeCard(files: [Self.file("20261101090000.opus", 0x08)], paired: true)
        let earlier = try model(first)
        earlier.startScan()
        await waitUntil("card found") { !earlier.candidates.isEmpty }
        await earlier.connect(try #require(earlier.candidates.first))
        await waitUntil("copied") { (try? library.recordings().count) == 1 }
        await earlier.engine.idle()
        earlier.disconnect()

        // The same card, now with a second recording, seen by a new launch.
        let card = FakeCard(id: first.id, files: [Self.file("20261101090000.opus", 0x08),
                                                  Self.file("20261102090000.opus", 0x09)], paired: true)
        let bond = card.bondId
        let model = try model(card)
        #expect(model.card?.id == earlier.card?.id)
        model.connectRememberedCard()
        card.advertise()
        await waitUntil("second copied") { (try? library.recordings().count) == 2 }
        await model.engine.idle()
        Self.expectUntouched(card, bond: bond, files: 2)

        model.disconnect()
        await waitUntil("dropped") { !model.isConnected }
        model.connectRememberedCard()
        #expect(model.linkState == .disconnected(.requested))  // still dropped: 断开 holds
    }
}
