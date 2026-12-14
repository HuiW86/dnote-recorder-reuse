import AppKit
import CloudSync
import Foundation
import Library
import LibraryCloud
import Observation
import Security

/// 设置 → 连接 → iCloud 同步 on the Mac (features.md X31, ADR-017): beanpod's library and the
/// iPhone's through the user's own iCloud, with the same sync code as the iPhone (`ICloudLibrary`
/// over a ReviveKit library that `MirrorSync` keeps in step with beanpod's).
///
/// Off unless the user turns it on. Nothing about recording, the 录音豆, the cards or playback
/// waits for it (CLAUDE.md rule 3).
@MainActor
@Observable
final class CloudBridge {
    private static let enabledKey = "icloudSyncEnabled"
    nonisolated static let audioKey = "icloudSyncAudio"

    private(set) var enabled = UserDefaults.standard.bool(forKey: CloudBridge.enabledKey) {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }
    var uploadsAudio = UserDefaults.standard.object(forKey: CloudBridge.audioKey) as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(uploadsAudio, forKey: Self.audioKey)
            queueCloud()
        }
    }
    /// One line under the switch: the last sync, or why it is not working.
    private(set) var status: String?
    private(set) var syncing = false
    /// Recordings from another device whose audio waits for 「下载音频」.
    let audioDownloads = MirrorAudioDownloads()

    @ObservationIgnored private weak var store: BeanStore?
    @ObservationIgnored private(set) var sync: MirrorSync?
    @ObservationIgnored private var cloud: ICloudLibrary?
    @ObservationIgnored private var observation: LibraryObservation?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var scheduled: Task<Void, Never>?
    @ObservationIgnored private var queued: Task<Void, Never>?
    @ObservationIgnored private var running = false
    @ObservationIgnored private var again = false
    /// Callers of `reconcileAndWait` waiting for the pass in progress to end.
    @ObservationIgnored private var idle: [CheckedContinuation<Void, Never>] = []

    /// The build carries the iCloud entitlement: signed with a team that has the container
    /// (mac-beanpod/project.yml). An unsigned build would crash on the first CloudKit call.
    static var hasICloudEntitlement: Bool {
        guard let task = SecTaskCreateFromSelf(nil),
              let value = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil)
        else { return false }
        return (value as? [String])?.contains("CloudKit") == true
    }

    func attach(_ store: BeanStore) {
        self.store = store
        if enabled { start() }
    }

    func setEnabled(_ on: Bool) {
        if on {
            enabled = true
            start()
        } else {
            Task { await stop(deleteFromICloud: false) }
        }
    }

    private func start() {
        guard let store, sync == nil, !BeanStore.demo else { return }
        guard Self.hasICloudEntitlement else {
            status = String(localized: "这个版本没有签上 iCloud 权限：在 Xcode 里用自己的开发者团队签名后再打开。")
            return
        }
        do {
            let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("RevivePod/Cloud", isDirectory: true)
            let library = RecordingLibrary(database: try AppDatabase.onDisk(directory: root), store: try AudioStore(root: root))
            try library.recoverAfterLaunch()
            let mirrorSync = MirrorSync(store: store, mirror: library, stateURL: root.appendingPathComponent("bridge.json"))
            #if DEBUG
            mirrorSync.cardOrigin = { [weak store] id in store?.dnote.cardOrigin(of: id) }
            #endif
            let state = try CloudState(path: root.appendingPathComponent("cloud.sqlite").path)
            let audioKey = Self.audioKey
            let cloud = ICloudLibrary(sync: LibraryCloudSync(library: library, state: state), settings: {
                CloudSyncSettings(enabled: true, uploadsAudio: UserDefaults.standard.object(forKey: audioKey) as? Bool ?? true)
            })
            sync = mirrorSync
            self.cloud = cloud
            status = nil
            audioDownloads.connect(MirrorAudioDownloads.Source(
                sync: mirrorSync,
                fetch: { id in await cloud.fetchAudio(recordingId: id) },
                importNow: { [weak self] in await self?.reconcileAndWait() },
                log: { [weak store] line in store?.addLog(line) }))
            // Off the main actor: the first pass reads the whole mirror.
            Task.detached { [weak self] in
                do {
                    try cloud.start()
                } catch {
                    await self?.failed("start", error)
                }
            }
            // Pushes from iCloud let CKSyncEngine fetch what the iPhone sent.
            NSApplication.shared.registerForRemoteNotifications()
            observation = library.observeRecordingList(onError: { _ in }, onChange: { [weak self] _ in
                self?.mirrorChanged()
            })
            // What arrives from iCloud without changing the list (a transcript, a summary) is
            // picked up by this pass.
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.reconcile()
                    try? await Task.sleep(for: .seconds(60))
                }
            }
        } catch {
            store.addLog("iCloud 同步没能启动：\(error)")
            status = String(localized: "iCloud 同步没能启动：\(error.localizedDescription)")
        }
    }

    /// beanpod saved its library, 最近删除 or projects.
    func libraryChanged() {
        guard sync != nil, !running else { return }
        schedule()
    }

    private func mirrorChanged() {
        schedule()
        queueCloud()
    }

    private func schedule() {
        scheduled?.cancel()
        scheduled = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.reconcile()
        }
    }

    private func queueCloud() {
        guard let cloud else { return }
        queued?.cancel()
        queued = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await Task.detached {
                do {
                    try cloud.queueLocalChanges()
                } catch {
                    await self?.failed("queue", error)
                }
            }.value
        }
    }

    private func reconcile() async {
        guard let sync else { return }
        if running {
            again = true
            return
        }
        running = true
        defer {
            running = false
            audioDownloads.refresh()
            let waiting = idle
            idle = []
            for continuation in waiting { continuation.resume() }
        }
        repeat {
            again = false
            do {
                let report = try await sync.reconcile()
                if !report.isEmpty {
                    store?.addLog("iCloud 同步：送出 \(report.pushed + report.uploaded)，收到 \(report.pulled + report.imported)，"
                        + "删除 \(report.deletedInMirror + report.trashedHere)\(report.held ? "（有删除先没动）" : "")")
                }
            } catch {
                failed("mirror", error)
            }
        } while again && self.sync != nil
    }

    /// A reconcile pass that has ended when this returns: one started now, or the one already
    /// running together with the pass it was asked to run again.
    private func reconcileAndWait() async {
        await reconcile()
        while running {
            await withCheckedContinuation { idle.append($0) }
        }
    }

    func syncNow() async {
        guard let cloud else { return }
        syncing = true
        defer { syncing = false }
        await reconcile()
        do {
            try await cloud.syncNow()
            await reconcile()
            status = String(localized: "已同步 \(Date().formatted(date: .omitted, time: .shortened))")
        } catch {
            store?.addLog("iCloud 同步没有完成：\(error)")
            status = String(localized: "同步没有完成：\(error.localizedDescription)")
        }
    }

    /// Turns sync off. Every recording stays on this Mac; with `deleteFromICloud` the copies in
    /// iCloud go too.
    func stop(deleteFromICloud: Bool) async {
        enabled = false
        loop?.cancel()
        scheduled?.cancel()
        queued?.cancel()
        observation?.cancel()
        observation = nil
        sync = nil
        audioDownloads.connect(nil)
        guard let cloud else { return }
        self.cloud = nil
        do {
            try await cloud.stop(deleteFromICloud: deleteFromICloud)
            status = nil
        } catch {
            store?.addLog("关闭 iCloud 同步时出错：\(error)")
            status = deleteFromICloud ? String(localized: "已关闭，但 iCloud 里的副本没能删掉：\(error.localizedDescription)") : nil
        }
    }

    private func failed(_ step: String, _ error: Error) {
        store?.addLog("iCloud 同步出错（\(step)）：\(error)")
        status = String(localized: "iCloud 同步出错：\(error.localizedDescription)")
    }
}
