import CardLink
import CardProtocol
@testable import CardService
import CardTestSupport
import Foundation
import Testing

// CardService against the fake card (prd.md §2.3, §3; test-spec.md T-M1-10…15).

/// Patient timeouts for every reply a test expects to arrive. In a parallel run all main-actor
/// suites share one thread, which on CI stays busy for about 5 s at the start; 100 ms and later
/// 2 s request timeouts both expired there before the fake card's reply was handled. A reply
/// that arrives returns at once, so this costs nothing when the run is quick. The two tests
/// that wait for a timeout connect with these and then shorten only the timeout they wait for.
private let fastTiming = CardService.Timing(request: .seconds(30), listFiles: .seconds(30),
                                            downloadStall: .seconds(30))

@MainActor
private final class ManualClock {
    private var current: Duration = .zero
    private var sleepers: [(id: UUID, wakeAt: Duration, resume: CheckedContinuation<Void, Never>)] = []

    var serviceClock: ServiceClock {
        ServiceClock(
            now: { self.current },
            sleep: { duration in await self.sleep(for: duration) }
        )
    }

    func sleep(for duration: Duration) async {
        let target = current + duration
        guard target > current else { return }
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { cont in
                if Task.isCancelled {
                    cont.resume()
                } else {
                    sleepers.append((id, target, cont))
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.cancel(id)
            }
        }
    }

    private func cancel(_ id: UUID) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: i).resume.resume()
    }

    func advance(by duration: Duration) async {
        current += duration
        let due = sleepers.filter { $0.wakeAt <= current }
        sleepers.removeAll { $0.wakeAt <= current }
        for s in due { s.resume.resume() }
        await Task.yield()
    }
}

@MainActor
private final class EventReader {
    private var buffer: [CardEvent] = []
    private var waiter: CheckedContinuation<CardEvent, Never>?

    init(_ service: CardService) {
        let events = service.events
        Task { [weak self] in
            for await e in events { self?.deliver(e) }
        }
    }

    private func deliver(_ e: CardEvent) {
        if let w = waiter {
            waiter = nil
            w.resume(returning: e)
        } else {
            buffer.append(e)
        }
    }

    func next() async -> CardEvent {
        if !buffer.isEmpty { return buffer.removeFirst() }
        return await withCheckedContinuation { waiter = $0 }
    }

    /// Events up to and including the first one matching `stop`.
    func until(_ stop: (CardEvent) -> Bool) async -> [CardEvent] {
        var out: [CardEvent] = []
        while true {
            let e = await next()
            out.append(e)
            if stop(e) { return out }
        }
    }
}

@MainActor
private func connected(_ card: FakeCard, store: InMemoryBondStore = InMemoryBondStore(),
                       timing: CardService.Timing = fastTiming) async throws -> CardService {
    let service = CardService(link: card, bondStore: store, timing: timing)
    try await service.connect(card.id)
    return service
}

/// CMD bytes written since index `from`.
@MainActor
private func commands(_ card: FakeCard, from: Int = 0) -> [UInt8] {
    card.writtenFrames.dropFirst(from).map { $0[$0.startIndex + 1] }
}

private func isDeviceInfo(_ e: CardEvent) -> Bool {
    if case .deviceInfo = e { true } else { false }
}

@MainActor
struct CardServiceTests {
    // MARK: Connect

    @Test func connectReadsInfoAndSyncsTime() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        #expect(commands(card) == [0x80, 0x87])
        #expect(service.lastInfo?.serial == card.serial)
    }

    @Test func unverifiedFirmwareWarnsButConnects() async throws {
        let card = FakeCard(firmware: "1.60")
        let service = CardService(link: card, bondStore: InMemoryBondStore(), timing: fastTiming)
        let events = EventReader(service)
        let info = try await service.connect(card.id)
        #expect(info.firmware == "1.60")
        let seen = await events.until { if case .firmwareUnverified = $0 { true } else { false } }
        #expect(seen.last == .firmwareUnverified(version: "1.60"))
    }

    @Test func reconnectRunsAfterConnectRoutine() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let events = EventReader(service)
        card.dropLink()
        _ = await events.until { $0 == .disconnected(.lost) }
        let before = card.writtenFrames.count
        card.advertise()
        _ = await events.until(isDeviceInfo)
        #expect(commands(card, from: before).first == 0x80)
        #expect(service.linkState == .connected)
    }

    // MARK: Requests

    @Test func noResponseIsRequestTimeout() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        service.timing.request = .seconds(2)
        card.faults = [.noResponse(.switches)]
        await #expect(throws: CardServiceError.requestTimeout(.switches)) { try await service.switches() }
    }

    @Test func requestWithoutLinkIsDisconnected() async throws {
        let card = FakeCard()
        let service = CardService(link: card, bondStore: InMemoryBondStore(), timing: fastTiming)
        await #expect(throws: CardServiceError.disconnected) { try await service.info() }
    }

    @Test func sameCommandRequestsAreQueued() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let before = card.writtenFrames.count
        async let a = service.info()
        async let b = service.info()
        async let s = service.switches()
        let (ia, ib, sw) = try await (a, b, s)
        #expect(ia.serial == card.serial && ib.serial == card.serial)
        #expect(sw.gain == card.switches.gain)
        #expect(commands(card, from: before).filter { $0 == 0x80 }.count == 2)
    }

    @Test func setWritesAndReadsBack() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        try await service.set(.gain(7))
        #expect(card.switches.gain == 7)
        #expect(commands(card).suffix(2) == [0x8C, 0x81])
    }

    @Test func setOutOfRangeIsRejectedBeforeSending() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let before = card.writtenFrames.count
        await #expect(throws: CardServiceError.invalidArgument("level 10")) { try await service.set(.gain(10)) }
        #expect(card.writtenFrames.count == before)
    }

    // MARK: Recording

    @Test func startRecordingOnUnpairedCardIsNotPaired() async throws {
        let card = FakeCard(paired: false)
        let service = try await connected(card)
        await #expect(throws: CardServiceError.notPaired) { try await service.startRecording() }
    }

    @Test func recordingControlRoundTrip() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let name = try await service.startRecording()
        #expect(name.hasSuffix(".opus"))
        try await service.pause()
        #expect(try await service.recordingStatus().state == .paused)
        try await service.resume()
        #expect(try await service.recordingStatus().state == .recording)
        try await service.stopRecording()
        #expect(try await service.listFiles().map(\.name) == [name])
    }

    // MARK: Events

    @Test func buttonRecordingPushesEvents() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let events = EventReader(service)
        card.pressButtonToRecord()
        let started = await events.until { if case .recordingStarted = $0 { true } else { false } }
        guard case .recordingStarted(let name) = started.last else { Issue.record("no start"); return }
        card.pressButtonToStop()
        card.pushDeviceInfo()
        let rest = await events.until(isDeviceInfo)
        // 0x56 {rec:0} and 0x55 both arrive; the stop is reported once.
        #expect(rest.filter { $0 == .recordingStopped }.count == 1)
        #expect(card.files.map(\.name) == [name])
    }

    @Test func linkLossIsDisconnectedEvent() async throws {
        let card = FakeCard()
        let service = try await connected(card)
        let events = EventReader(service)
        card.dropLink()
        let seen = await events.until { if case .disconnected = $0 { true } else { false } }
        #expect(seen.last == .disconnected(.lost))
    }

    // MARK: Files

    /// #38 E: an unpaired card still lists files, so the list says nothing about pairing.
    @Test func listFilesOnUnpairedCardStillLists() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))], paired: false)
        let service = try await connected(card)
        #expect(try await service.listFiles().map(\.name) == ["a.opus"])
        #expect(try await !service.isPairedWithThisPhone())
    }

    /// A list that never ends is a timeout, not "not paired".
    @Test func listTimeoutIsRequestTimeout() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))])
        let service = try await connected(card)
        service.timing.listFiles = .milliseconds(100)
        card.faults = [.noResponse(.listFiles)]
        await #expect(throws: CardServiceError.requestTimeout(.listFiles)) { try await service.listFiles() }
    }

    /// #38: a bare 0x40 reply to 0x70.
    @Test func refusedDownloadIsCardBusy() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 500))])
        let service = try await connected(card)
        card.faults = [.refuseDownloads]
        await #expect(throws: CardServiceError.cardBusy) {
            _ = try await service.download(CardFile(name: "a.opus", size: 500))
        }
    }

    @Test func listFilesWhileRecordingIsBusy() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))])
        let service = try await connected(card)
        _ = try await service.startRecording()
        await #expect(throws: CardServiceError.cardBusyRecording) { try await service.listFiles() }
    }

    @Test func emptyIdleCardListsNothing() async throws {
        let service = try await connected(FakeCard())
        #expect(try await service.listFiles().isEmpty)
    }

    @Test func downloadWholeAndFromOffset() async throws {
        let content = Data((0..<1234).map { UInt8($0 % 251) })
        let card = FakeCard(files: [.init(name: "a.opus", content: content)])
        let service = try await connected(card)
        let file = try #require(try await service.listFiles().first)
        #expect(file.size == content.count)
        #expect(try await service.download(file) == content)
        #expect(try await service.download(file, from: 777) == content.dropFirst(777))
        #expect(try await service.download(file, from: content.count).isEmpty)
    }

    @Test func downloadResumesAfterDrop() async throws {
        let content = Data((0..<2000).map { UInt8($0 % 241) })
        let card = FakeCard(files: [.init(name: "a.opus", content: content)])
        let service = try await connected(card)
        let file = CardFile(name: "a.opus", size: content.count)
        card.faults = [.disconnectAfterChunks(4)]
        var partial = Data()
        await #expect(throws: CardServiceError.disconnected) {
            try await service.download(file) { partial.append($0) }
        }
        #expect(partial == content.prefix(4 * card.chunkSize))

        let events = EventReader(service)
        card.advertise()
        _ = await events.until(isDeviceInfo)
        let rest = try await service.download(file, from: partial.count)
        #expect(partial + rest == content)
    }

    @Test(arguments: [(UInt8(0x40), CardServiceError.transferFailed), (0x30, .transferFailed)])
    func downloadErrorStatus(status: UInt8, expected: CardServiceError) async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 1000))])
        let service = try await connected(card)
        card.faults = [.chunkStatus(index: 2, status: status)]
        await #expect(throws: expected) { _ = try await service.download(CardFile(name: "a.opus", size: 1000)) }
    }

    @Test func downloadMissingFileIsNotFound() async throws {
        let service = try await connected(FakeCard())
        await #expect(throws: CardServiceError.fileNotFound) {
            _ = try await service.download(CardFile(name: "gone.opus", size: 10))
        }
    }

    @Test func downloadTruncatedChunkFails() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 1000))])
        let service = try await connected(card)
        card.faults = [.truncatedChunk(index: 1)]
        await #expect(throws: CardServiceError.transferFailed) {
            _ = try await service.download(CardFile(name: "a.opus", size: 1000))
        }
    }

    @Test func downloadOutOfOrderChunksFail() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 1000))])
        let service = try await connected(card)
        card.faults = [.reorderNotifications]
        await #expect(throws: CardServiceError.transferFailed) {
            _ = try await service.download(CardFile(name: "a.opus", size: 1000))
        }
    }

    @Test func downloadSizeMismatchFails() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 1000))])
        let service = try await connected(card)
        await #expect(throws: CardServiceError.transferFailed) {
            _ = try await service.download(CardFile(name: "a.opus", size: 1200))
        }
    }

    /// A slow-but-steady stream (total time > `downloadStall`) succeeds as long as chunks arrive
    /// within the per-chunk stall limit.
    @Test func downloadResetsStallTimeoutOnEachChunk() async throws {
        let content = Data((0..<800).map { UInt8($0 % 251) })
        let card = FakeCard(files: [.init(name: "slow.opus", content: content)])
        let service = try await connected(card)
        let clock = ManualClock()
        service.clock = clock.serviceClock
        service.timing.downloadStall = .seconds(15)
        card.faults = [.noResponse(.fileData)]

        let file = CardFile(name: "slow.opus", size: content.count)
        let before = card.writtenFrames.count
        let downloadTask = Task { try await service.download(file) }
        while !commands(card, from: before).contains(Command.fileData.rawValue) {
            await Task.yield()
        }

        // 4 chunks × 10 s apart = 40 s virtual time (> 15 s stall limit), each gap < 15 s.
        for i in 0..<4 {
            await clock.advance(by: .seconds(10))
            let start = i * 200
            let chunk = content.subdata(in: start..<(start + 200))
            let status: UInt8 = (i == 3) ? 0x28 : UInt8(0x10 + (i % 16))
            card.replay([Self.chunkFrame(status: status, offset: UInt32(start), chunk)])
            await Task.yield()
        }
        let downloaded = try await downloadTask.value
        #expect(downloaded == content)
    }

    /// Silence longer than `downloadStall` mid-transfer times out and preserves received chunks.
    @Test func downloadStallMidTransferTimesOut() async throws {
        let content = Data((0..<1000).map { UInt8($0 % 241) })
        let card = FakeCard(files: [.init(name: "stall.opus", content: content)])
        let service = try await connected(card)
        let clock = ManualClock()
        service.clock = clock.serviceClock
        service.timing.downloadStall = .seconds(15)
        card.faults = [.stallDownloadAfterChunks(2)]

        var partial = Data()
        let downloadTask = Task {
            try await service.download(CardFile(name: "stall.opus", size: content.count)) { partial.append($0) }
        }
        while partial.count < 2 * card.chunkSize {
            await Task.yield()
        }
        await clock.advance(by: .seconds(15))
        await #expect(throws: CardServiceError.requestTimeout(.fileData)) {
            try await downloadTask.value
        }
        #expect(partial == content.prefix(2 * card.chunkSize))
    }

    private static func chunkFrame(status: UInt8, offset: UInt32, _ data: Data) -> Data {
        var body = Data([status])
        var be = offset.bigEndian
        withUnsafeBytes(of: &be) { body.append(contentsOf: $0) }
        body.append(data)
        return FakeCard.frame(Command.fileData.rawValue, body)
    }

    @Test func deleteRemovesFile() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))])
        let service = try await connected(card)
        try await service.delete("a.opus")
        #expect(try await service.listFiles().isEmpty)
    }
}

// MARK: - Pairing (test-spec.md T-M1-10…15)

@MainActor
struct PairingTests {
    static let forbidden: Set<UInt8> = [0x93, 0x94, 0xB0, 0xB1, 0x89]

    /// T-M1-10
    @Test func newCardPairsInOrder() async throws {
        let card = FakeCard(paired: false)
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        let before = card.writtenFrames.count
        let bondId = try await service.pair { Issue.record("no prompt for a new card"); return false }
        #expect(commands(card, from: before) == [0x80, 0xA1, 0x87, 0xA2, 0xA0, 0xA1])
        #expect(bondId.count == 16)
        #expect(card.bondId == bondId)
        #expect(store.bonds[card.serial] == bondId)
        #expect(card.encryptionKey == AudioCrypto.deviceKey(serial: card.serial))
        #expect(try await service.isPairedWithThisPhone())
    }

    /// #38 D: 0xA2 must be acked; a refusal stops before any bond write.
    @Test func rejectedEncryptionKeyFailsBeforeBonding() async throws {
        let card = FakeCard(paired: false)
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        card.faults = [.rejectEncryptionKey]
        let before = card.writtenFrames.count
        await #expect(throws: CardServiceError.unexpectedReply(.setEncryptionKey)) {
            _ = try await service.pair { true }
        }
        #expect(commands(card, from: before) == [0x80, 0xA1, 0x87, 0xA2])
        #expect(card.bondId == nil)
        #expect(store.bonds.isEmpty)
    }

    /// T-M1-11
    @Test func alreadyPairedCardIsLeftAlone() async throws {
        let card = FakeCard()
        let store = InMemoryBondStore([card.serial: card.bondId!])
        let service = try await connected(card, store: store)
        let before = card.writtenFrames.count
        let bondId = try await service.pair { Issue.record("no prompt for our own card"); return false }
        #expect(bondId == card.bondId)
        #expect(commands(card, from: before) == [0x80, 0xA1])
    }

    /// T-M1-12, declined: only queries go out.
    @Test func foreignBondDeclinedWritesNothing() async throws {
        let card = FakeCard()
        let foreign = card.bondId
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        let before = card.writtenFrames.count
        var asked = false
        await #expect(throws: CardServiceError.pairCancelled) {
            _ = try await service.pair { asked = true; return false }
        }
        #expect(asked)
        #expect(commands(card, from: before) == [0x80, 0xA1])
        #expect(card.bondId == foreign)
        #expect(store.bonds.isEmpty)
    }

    /// T-M1-12, confirmed: unbond before bond; recordings survive.
    @Test func foreignBondConfirmedRebinds() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))])
        let foreign = card.bondId
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        let before = card.writtenFrames.count
        let bondId = try await service.pair { true }
        #expect(commands(card, from: before) == [0x80, 0xA1, 0x87, 0xA2, 0xA0, 0xA0, 0xA1])
        let bondWrites = card.sentRequests.filter { $0.command == .bond }
        #expect(bondWrites == [.unbond, .bond(bondId: bondId)])
        #expect(bondId != foreign && card.bondId == bondId && store.bonds[card.serial] == bondId)
        #expect(card.files.count == 1)
    }

    /// T-M1-13
    @Test func mismatchedBondStatusIsVerifyFailed() async throws {
        let card = FakeCard(paired: false)
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        card.faults = [.ignoreBondWrites]
        await #expect(throws: CardServiceError.pairVerifyFailed) { _ = try await service.pair { true } }
        #expect(store.bonds.isEmpty)
    }

    /// T-M1-14: no forbidden command in any pairing path above or here.
    @Test func pairingNeverSendsForbiddenCommands() async throws {
        let card = FakeCard()
        let store = InMemoryBondStore()
        let service = try await connected(card, store: store)
        _ = try await service.pair { true }
        try await service.unpair()
        _ = try await service.pair { true }
        #expect(card.wroteOnlyWhitelistedCommands)
        #expect(Set(commands(card)).isDisjoint(with: Self.forbidden))
    }

    /// T-M1-15
    @Test func unpairClearsBondKeepsFiles() async throws {
        let card = FakeCard(files: [.init(name: "a.opus", content: Data(count: 10))])
        let store = InMemoryBondStore([card.serial: card.bondId!])
        let service = try await connected(card, store: store)
        let before = card.writtenFrames.count
        try await service.unpair()
        #expect(card.sentRequests.dropFirst(before).filter { $0.command == .bond } == [.unbond])
        #expect(commands(card, from: before) == [0xA0, 0xA1])
        #expect(card.bondId == nil)
        #expect(store.bonds.isEmpty)
        #expect(card.files.count == 1)
    }

    @Test func unpairNotTakingEffectIsVerifyFailed() async throws {
        let card = FakeCard()
        let store = InMemoryBondStore([card.serial: card.bondId!])
        let service = try await connected(card, store: store)
        card.faults = [.ignoreBondWrites]
        await #expect(throws: CardServiceError.pairVerifyFailed) { try await service.unpair() }
        #expect(store.bonds[card.serial] != nil)
    }
}
