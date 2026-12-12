import BeanKit
import Foundation

/// 「最近删除」里的一条：删掉时整条录音的记录（文字稿、纪要、标签、标记、改写、做的视频都在里面）
/// 和它的文件（音频、画面、成片、封面），文件挪到录音库旁边的 Trash/<folder>/ 里。
nonisolated struct TrashedRecording: Codable, Identifiable, Equatable {
    var id = UUID()
    var recording: Recording
    var deletedAt: Date
    /// Trash/ 下面放这一条文件的子文件夹。
    var folder: String
    /// 挪进去的文件名（原来的名字，恢复时原样挪回去）。
    var files: [String]

    static let keepDays = 7
    var expires: Date { deletedAt.addingTimeInterval(Double(Self.keepDays) * 86_400) }

    /// 还剩几天（按日历天算：今天到期是 0，明天到期是 1）。
    func daysLeft(now: Date = .now) -> Int {
        let cal = Calendar.current
        return max(0, cal.dateComponents([.day], from: cal.startOfDay(for: now), to: cal.startOfDay(for: expires)).day ?? 0)
    }
}

/// 本机删除先进「最近删除」，放 7 天，期间可以原样恢复；到期自动彻底删除。
/// 从录音豆、录音卡上删除不走这里：设备上的文件删了就没了，那两处照旧先确认。
extension BeanStore {
    var trashFolder: URL { folder.appendingPathComponent("Trash", isDirectory: true) }
    private var trashURL: URL { folder.appendingPathComponent("trash.json") }

    func loadTrash() {
        guard let data = try? Data(contentsOf: trashURL),
              let list = try? JSONDecoder().decode([TrashedRecording].self, from: data) else { return }
        trash = list
    }

    func saveTrash() {
        if let data = try? JSONEncoder().encode(trash) { try? data.write(to: trashURL, options: .atomic) }
        cloud.libraryChanged()
    }

    /// 这条录音在录音库文件夹里的所有文件：`<id>.ogg/.wav/.video.mp4/.video.jpg`、做的视频 `<id>-video-…`。
    private func files(of id: UInt32) -> [String] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        return names.filter { $0.hasPrefix("\(id).") || $0.hasPrefix("\(id)-video-") }
    }

    /// 新录音的编号：录音豆用开始录音的 Unix 秒，这里也按时间取，撞了往后挪。Never one in
    /// 最近删除 either: restoring that entry would replace the new recording (#181 review).
    /// Every new local recording takes its id here (scripts/check-m1-rules.sh).
    func newRecordingID(near date: Date) -> UInt32 {
        var id = UInt32(max(0, min(Double(UInt32.max - 1), date.timeIntervalSince1970)))
        while recordings.contains(where: { $0.id == id }) || trash.contains(where: { $0.recording.id == id }) { id &+= 1 }
        return id
    }

    /// Whether `existing`, in the library under the trashed recording's id, is the same original:
    /// the same card recording, or the same source and start (a 录音豆 file downloaded again).
    /// Anything else is another recording that happens to hold the id, and is never replaced.
    func sameOriginal(_ existing: Recording, _ trashed: Recording) -> Bool {
        if existing.cardRecording != nil || trashed.cardRecording != nil { return existing.cardRecording == trashed.cardRecording }
        return existing.origin == trashed.origin && existing.date == trashed.date
    }

    /// 把一条录音移到「最近删除」。返回这一条在最近删除里的编号（撤销用）。
    @discardableResult
    func moveToTrash(_ id: UInt32) -> UUID? {
        guard let i = recordings.firstIndex(where: { $0.id == id }), recordings[i].downloaded else { return nil }
        if playingID == id { stop() }
        let fm = FileManager.default
        let sub = "\(id)-\(Int(Date.now.timeIntervalSince1970))-\(UUID().uuidString.prefix(4))"
        let dest = trashFolder.appendingPathComponent(sub, isDirectory: true)
        do { try fm.createDirectory(at: dest, withIntermediateDirectories: true) } catch {
            addLog("最近删除的文件夹建不了：\(error.localizedDescription)")
            problem = Problem(title: String(localized: "没能删除"), detail: String(localized: "「最近删除」的文件夹建不了：\(error.localizedDescription)"))
            return nil
        }
        var moved: [String] = []
        for name in files(of: id) {
            do { try fm.moveItem(at: folder.appendingPathComponent(name), to: dest.appendingPathComponent(name)); moved.append(name) }
            catch { addLog("挪进最近删除失败 \(name)：\(error.localizedDescription)") }
        }
        var rec = recordings[i]
        rec.onDevice = false; rec.inProgress = false
        let entry = TrashedRecording(recording: rec, deletedAt: .now, folder: sub, files: moved)
        trash.insert(entry, at: 0)
        saveTrash()
        // 和以前一样：录音豆里还有原件的，列表里留一条「没下载」的；没有的就从列表拿掉
        if recordings[i].onDevice {
            recordings[i] = Recording(id: id, size: recordings[i].size, date: recordings[i].date, duration: recordings[i].duration, onDevice: true)
        } else {
            recordings.remove(at: i)
        }
        saveLibrary()
        addLog("移到最近删除：\(id)（\(moved.count) 个文件）")
        return entry.id
    }

    /// 移到最近删除，并在顶上提示一条带「撤销」的。
    func trashWithUndo(_ ids: [UInt32]) {
        let entries = ids.compactMap { moveToTrash($0) }
        guard !entries.isEmpty else { return }
        toast("trash", entries.count == 1 ? String(localized: "已移到最近删除") : String(localized: "已把 \(entries.count) 条移到最近删除"), undo: entries)
    }

    /// 原样恢复：文件挪回去，记录（文字稿、纪要、标签……）放回录音库。
    ///
    /// All or nothing per entry (#181 review): files are copied back, and the trash copy is removed
    /// only after every file is back and library.json is on disk. A failure, or the app stopping
    /// half way, leaves the full copy in 最近删除; the recording's only copy is never deleted.
    func restore(_ entryIDs: [UUID]) {
        var restored = 0
        var failed = 0
        var blocked = 0
        for entryID in entryIDs {
            guard let k = trash.firstIndex(where: { $0.id == entryID }) else { continue }
            let entry = trash[k]
            let fm = FileManager.default
            let src = trashFolder.appendingPathComponent(entry.folder, isDirectory: true)
            if let other = recordings.first(where: { $0.id == entry.recording.id }), !sameOriginal(other, entry.recording) {
                addLog("恢复 \(entry.recording.id) 跳过：这个编号现在是另一条录音")
                blocked += 1
                continue
            }
            var moved: [String] = []
            var replaced: [(original: URL, aside: URL)] = []
            var ok = true
            for name in entry.files {
                let to = folder.appendingPathComponent(name)
                // 这期间又从录音豆下载过同一条：用回删掉前的那份（同一段录音），新下的那份先挪到一边，成功后再删
                // The name is new on every attempt, so one left behind by a run that stopped half way
                // never blocks a retry (#181 review); `recoverInterruptedRestores` sorts those out.
                if fm.fileExists(atPath: to.path) {
                    let aside = RestoreAside.url(for: to, entry: entryID)
                    do { try fm.moveItem(at: to, to: aside); replaced.append((to, aside)) }
                    catch { addLog("恢复文件失败 \(name)：\(error.localizedDescription)"); ok = false; break }
                }
                do { try fm.copyItem(at: src.appendingPathComponent(name), to: to); moved.append(name) }
                catch { addLog("恢复文件失败 \(name)：\(error.localizedDescription)"); ok = false; break }
            }
            var rec = entry.recording
            rec.downloaded = true
            let previous = recordings.firstIndex(where: { $0.id == rec.id }).map { recordings[$0] }
            if ok {
                if let i = recordings.firstIndex(where: { $0.id == rec.id }) {
                    rec.onDevice = recordings[i].onDevice
                    recordings[i] = rec
                } else {
                    recordings.append(rec)
                }
                recordings.sort { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
                ok = saveLibrary()
                if !ok {
                    addLog("恢复 \(rec.id) 时录音库索引没能写盘")
                    if let previous, let i = recordings.firstIndex(where: { $0.id == rec.id }) { recordings[i] = previous }
                    else { recordings.removeAll { $0.id == rec.id } }
                }
            }
            if !ok {
                // Put everything back where it was: drop the copies (the trash still has the files), the set-aside ones home.
                for name in moved { try? fm.removeItem(at: folder.appendingPathComponent(name)) }
                for r in replaced { try? fm.moveItem(at: r.aside, to: r.original) }
                failed += 1
                continue
            }
            for r in replaced { try? fm.removeItem(at: r.aside) }
            try? fm.removeItem(at: src)
            trash.remove(at: k)
            restored += 1
            addLog("从最近删除恢复：\(rec.id)")
        }
        if restored > 0 { saveTrash() }
        if blocked > 0 {
            problem = Problem(title: String(localized: "有 \(blocked) 条没能恢复"),
                              detail: String(localized: "它原来的编号现在被另一条录音占着，恢复会把那条盖掉，所以没有恢复。录音还在「最近删除」里，没有丢。"))
        }
        if failed > 0 {
            problem = Problem(title: String(localized: "有 \(failed) 条没能恢复"),
                              detail: String(localized: "录音还在「最近删除」里，没有丢。可能是磁盘满了或录音文件夹暂时写不进去，稍后再试一次。"))
        }
    }

    /// A restore that stopped half way (the app quit or crashed) leaves `RestoreAside` files: what
    /// was in the library before. Run at launch with library.json as written, after the trash is
    /// loaded and before `loadLibrary` drops entries whose audio is missing (one set aside here is not).
    /// library.json is the commit point: if it already describes the restored recording, the
    /// set-aside files are stale; otherwise they go back in place of the half-copied ones.
    func recoverInterruptedRestores(library: [Recording]) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: folder.path)) ?? [] {
            guard let parsed = RestoreAside.parse(name) else { continue }
            let aside = folder.appendingPathComponent(name)
            let original = folder.appendingPathComponent(parsed.original)
            // Only a file this entry's restore set aside; anything else is left alone (#181 review).
            guard let entry = trash.first(where: { $0.id == parsed.entry }), entry.files.contains(parsed.original) else {
                continue
            }
            let rollBack = !fm.fileExists(atPath: original.path) || !restoreCommitted(entry, in: library)
            if rollBack {
                // `original` is a copy of a file the trash entry holds, so this drops nothing.
                try? fm.removeItem(at: original)
                if (try? fm.moveItem(at: aside, to: original)) != nil { addLog("中断的恢复已撤回：\(original.lastPathComponent)") }
            } else {
                try? fm.removeItem(at: aside)
                addLog("中断的恢复已收尾：\(original.lastPathComponent)")
            }
        }
    }

    /// library.json holds the trashed recording as it was restored (`restore` writes it before
    /// touching the trash).
    func restoreCommitted(_ entry: TrashedRecording, in library: [Recording]) -> Bool {
        guard var current = library.first(where: { $0.id == entry.recording.id }) else { return false }
        current.downloaded = entry.recording.downloaded
        current.onDevice = entry.recording.onDevice
        current.inProgress = entry.recording.inProgress
        return current == entry.recording
    }

    /// 彻底删除（不能恢复）。
    func deleteForever(_ entryIDs: [UUID]) {
        for entryID in entryIDs {
            guard let k = trash.firstIndex(where: { $0.id == entryID }) else { continue }
            try? FileManager.default.removeItem(at: trashFolder.appendingPathComponent(trash[k].folder, isDirectory: true))
            addLog("彻底删除：\(trash[k].recording.id)")
            trash.remove(at: k)
        }
        saveTrash()
    }

    func emptyTrash() { deleteForever(trash.map(\.id)) }

    /// 到期的彻底删掉。启动时做一次，之后每隔几个小时做一次。
    func purgeTrash() {
        let expired = trash.filter { $0.expires <= .now }.map(\.id)
        if !expired.isEmpty { addLog("最近删除里有 \(expired.count) 条放满 7 天，彻底删除"); deleteForever(expired) }
    }
}
