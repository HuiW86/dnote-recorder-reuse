import BeanKit
import CardProtocol
import Foundation
import Testing

/// docs/adr/014: a D·NOTE recording reaches beanpod as the Ogg that ReviveKit stored
/// (`CardProtocol.OggOpus.wrap`, the same call SyncEngine makes). beanpod must read that
/// container and decode it to the length it holds, or the bridge would store silence.
///
/// The Opus packets come from beanpod's own 20 ms sample (3 s, 16 kHz mono, libopus): a real
/// card file cannot be committed (CLAUDE.md rule 4). CI fetches the sample from upstream.
@Test func beanpodDecodesTheOggReviveKitStores() throws {
    let sample = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("BeanKitTests/Fixtures/card20ms.ogg")
    let packets = BeanKit.OggOpus.packets(fromOgg: try Data(contentsOf: sample))
    #expect(packets.count > 100)

    // What ReviveKit writes to disk for a card recording.
    let stored = CardProtocol.OggOpus.wrap(packets)

    let read = BeanKit.OggOpus.packets(fromOgg: stored)
    #expect(read == packets)
    let perPacket = try #require(BeanKit.OggOpus.samplesPerPacket(read[0]))
    #expect(perPacket == 960)
    let out = FileManager.default.temporaryDirectory.appendingPathComponent("dnote-bridge-\(UUID().uuidString).wav")
    defer { try? FileManager.default.removeItem(at: out) }
    let seconds = try OpusDecoder.writeWAV(packets: read, to: out, framesPerPacket: UInt32(perPacket))
    #expect(abs(seconds - 3) < 0.15)
}
