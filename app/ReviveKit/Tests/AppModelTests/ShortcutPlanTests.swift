import AppModel
import Foundation
import Testing

// X24: 开始录音 records on a connected card, otherwise on the phone; nothing starts twice.
struct ShortcutPlanTests {
    @Test func startUsesTheCardOnlyWhenItIsConnected() {
        #expect(ShortcutPlan.start(card: .idle, phoneBusy: false, phoneAvailable: true) == .card)
        for status in [DeviceStatus.noDevice, .waiting, .connecting, .bluetoothUnavailable] {
            #expect(ShortcutPlan.start(card: status, phoneBusy: false, phoneAvailable: true) == .phone)
            #expect(ShortcutPlan.start(card: status, phoneBusy: false, phoneAvailable: false) == .unavailable)
        }
    }

    @Test func nothingStartsTwice() {
        #expect(ShortcutPlan.start(card: .recording, phoneBusy: false, phoneAvailable: true) == .showCard)
        #expect(ShortcutPlan.start(card: .paused, phoneBusy: false, phoneAvailable: true) == .showCard)
        #expect(ShortcutPlan.start(card: .idle, phoneBusy: true, phoneAvailable: true) == .showPhone)
    }

    @Test func stopAndMarkFollowWhatIsRecording() {
        #expect(ShortcutPlan.running(card: .recording, phoneBusy: false) == .card)
        #expect(ShortcutPlan.running(card: .paused, phoneBusy: false) == .card)
        #expect(ShortcutPlan.running(card: .idle, phoneBusy: true) == .phone)
        #expect(ShortcutPlan.running(card: .idle, phoneBusy: false) == .none)
        #expect(ShortcutPlan.running(card: .waiting, phoneBusy: false) == .none)
    }

    @Test func controlCenterLinkStartsRecording() throws {
        #expect(ShortcutCommand(url: try #require(URL(string: "wenjian://record"))) == .startRecording)
        #expect(ShortcutCommand(url: try #require(URL(string: "wenjian://recording/x"))) == nil)
        #expect(ShortcutCommand(url: try #require(URL(string: "https://record"))) == nil)
    }

    @Test func startSaysWhichRecorder() {
        #expect(ShortcutPlan.text(.card) == "录音卡开始录音")
        #expect(ShortcutPlan.text(.phone) == "录音卡没有连上，用手机开始录音")
    }
}
