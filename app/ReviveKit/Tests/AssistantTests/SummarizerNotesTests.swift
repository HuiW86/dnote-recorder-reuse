import Assistant
import Testing

// I1: the user's text notes are the outline of the summary; without them nothing changes.
struct SummarizerNotesTests {
    @Test func notesFollowTheTranscript() {
        let plain = Summarizer.userMessage(material: "第一句。", durationMs: 60_000)
        #expect(Summarizer.userMessage(material: "第一句。", durationMs: 60_000, notes: []) == plain)
        #expect(Summarizer.userMessage(material: "第一句。", durationMs: 60_000, notes: ["  ", ""]) == plain)

        let withNotes = Summarizer.userMessage(material: "第一句。", durationMs: 60_000,
                                               notes: ["[00:00:05] 预算", "[00:00:40] 白板（照片）"])
        #expect(withNotes == plain + "\n\n" + Summarizer.notesHeading + "\n[00:00:05] 预算\n[00:00:40] 白板（照片）")
    }
}
