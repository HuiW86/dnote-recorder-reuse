import Foundation
import Library
import Testing

// I1: notes and photos taken while recording or listening (test-spec.md T-M2-65).
struct RecordingNotesTests {
    private func makeLibrary() throws -> (RecordingLibrary, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notes-\(UUID().uuidString)")
        return (RecordingLibrary(database: try AppDatabase.inMemory(), store: try AudioStore(root: root)), root)
    }

    private func phoneRecording(_ lib: RecordingLibrary, startedAt: Date, durationMs: Int) throws -> Recording {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("phone-\(UUID().uuidString).m4a")
        try Data("m4a".utf8).write(to: file)
        return try lib.addPhoneRecording(file: file, startedAt: startedAt, durationMs: durationMs)
    }

    /// Notes made while the phone records find their recording once it is stored.
    @Test func notesFollowThePhoneRecordingTheyWereMadeIn() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let start = Date(timeIntervalSince1970: 1_800_000_000.123)
        let key = NoteSource.phone(startedAt: start)
        try lib.addNote(sourceKey: key, offsetMs: 9_000, text: "  第二页 PPT  ")
        try lib.addNote(sourceKey: key, offsetMs: 2_000, text: "开场")
        try lib.addNote(sourceKey: key, offsetMs: 60_000, text: "录音之后")
        #expect(try lib.addNote(sourceKey: key, offsetMs: 1, text: "   ") == nil)

        let stored = try phoneRecording(lib, startedAt: start, durationMs: 30_000)
        #expect(try lib.notes(for: stored).map(\.text) == ["开场", "第二页 PPT"])
        #expect(try lib.notes(sourceKey: key).count == 3)
    }

    @Test func cardNotesUseTheCardFile() {
        let device = UUID()
        #expect(NoteSource.card(deviceId: device, fileName: "a.opus") == "card:\(device.uuidString):a.opus")
        #expect(NoteSource.recording(device) == "rec:\(device.uuidString)")
    }

    /// Deleting hides a note; undo brings it back; after 30 days it goes for good with its photo.
    @Test func deletedNotesFollowTheTrashRules() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try phoneRecording(lib, startedAt: Date(timeIntervalSince1970: 1_800_000_000), durationMs: 30_000)
        let note = try #require(try lib.addNote(sourceKey: NoteSource.recording(stored.id), offsetMs: 5_000,
                                                text: "白板", photo: Data([0xFF, 0xD8])))
        let photo = try #require(lib.photoURL(of: note))
        #expect(FileManager.default.fileExists(atPath: photo.path))

        let deletedAt = Date(timeIntervalSince1970: 1_800_000_100)
        try lib.trashNote(id: note.id, now: deletedAt)
        #expect(try lib.notes(for: stored).isEmpty)
        try lib.restoreNote(id: note.id)
        #expect(try lib.notes(for: stored).map(\.id) == [note.id])

        try lib.trashNote(id: note.id, now: deletedAt)
        try lib.purgeTrash(trashedBefore: deletedAt.addingTimeInterval(-1))
        #expect(FileManager.default.fileExists(atPath: photo.path))
        try lib.purgeTrash(trashedBefore: deletedAt)
        #expect(!FileManager.default.fileExists(atPath: photo.path))
        try lib.restoreNote(id: note.id)
        #expect(try lib.notes(for: stored).isEmpty)
    }

    @Test func deletingTheRecordingRemovesItsNotesAndPhotos() throws {
        let (lib, root) = try makeLibrary()
        defer { try? FileManager.default.removeItem(at: root) }
        let stored = try phoneRecording(lib, startedAt: Date(timeIntervalSince1970: 1_800_000_000), durationMs: 30_000)
        let note = try #require(try lib.addNote(sourceKey: NoteSource.phone(startedAt: stored.startedAt),
                                                offsetMs: 1_000, text: "", photo: Data([1])))
        let photo = try #require(lib.photoURL(of: note))
        try lib.deleteRecording(id: stored.id)
        #expect(!FileManager.default.fileExists(atPath: photo.path))
        #expect(try lib.notes(sourceKey: note.sourceKey).isEmpty)
    }
}
