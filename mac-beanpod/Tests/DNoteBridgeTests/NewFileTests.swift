import BeanKit
import Foundation
import Testing

/// Markdown export must not replace a note already in the folder (#181 review).
@Test func exportNeverReplacesAFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("newfile-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let mine = dir.appendingPathComponent("2026-11-30 周会.md")
    try Data("我的笔记".utf8).write(to: mine)

    let first = try #require(NewFile.write(Data("导出 1".utf8), in: dir, name: "2026-11-30 周会", ext: "md"))
    let second = try #require(NewFile.write(Data("导出 2".utf8), in: dir, name: "2026-11-30 周会", ext: "md"))

    #expect(first.lastPathComponent == "2026-11-30 周会 (2).md")
    #expect(second.lastPathComponent == "2026-11-30 周会 (3).md")
    #expect(try String(contentsOf: mine, encoding: .utf8) == "我的笔记")
    #expect(try String(contentsOf: second, encoding: .utf8) == "导出 2")
}
