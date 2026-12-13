import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// 不连录音豆也能录：用这台 Mac（或这台 iPhone）。Mac 上可以录麦克风、录电脑里播放的声音，或者两路一起录；iPhone 上只有麦克风。
/// 录完和录音豆的录音走同一条路——转写、整理、进知识库。
extension BeanStore {
    enum MacRec { case off, recording, paused }

    /// 界面上怎么称呼正在用的这台机器。
    #if os(macOS)
    static let thisDevice = String(localized: "这台 Mac"), deviceShort = "Mac"
    #else
    static let thisDevice = "这台 iPhone", deviceShort = "iPhone"
    #endif

    /// 用 Mac 录音时录哪一路。
    enum MacSource: String, CaseIterable, Identifiable {
        case mic, system, both
        var id: String { rawValue }
        var name: String {
            switch self {
            case .mic: String(localized: "麦克风")
            case .system: String(localized: "电脑里的声音")
            case .both: String(localized: "麦克风 + 电脑里的声音")
            }
        }
        /// 写进录音 origin 的那一路名字，存的是数据，固定中文（旧录音库里就是这么写的）。
        var storedName: String {
            switch self {
            case .mic: "麦克风"
            case .system: "电脑里的声音"
            case .both: "麦克风 + 电脑里的声音"
            }
        }
        var hint: String {
            switch self {
            case .mic: String(localized: "外界的声音：面对面开会、自己口述")
            case .system: String(localized: "电脑里播放的声音：视频、播客、网课")
            case .both: String(localized: "你说的话加对方的声音：线上会议、语音通话")
            }
        }
        var icon: String {
            switch self {
            case .mic: "mic"
            case .system: "desktopcomputer"
            case .both: "mic.badge.plus"
            }
        }
        var usesMic: Bool { self != .system }
        var usesSystem: Bool { self != .mic }
    }

    func startMacRecording(_ source: MacSource? = nil) {
        guard macRec == .off, !macStarting else { return }
        let source = source ?? macSource
        macSource = source
        macStarting = true
        Task {
            defer { macStarting = false }
            var recorder: AVAudioRecorder?
            var tap: SystemAudioTap?
            if source.usesMic {
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    problem = Problem(title: String(localized: "闻笺用不了\(Self.thisDevice)的麦克风"),
                                      detail: String(localized: "到系统设置的「隐私与安全性 → 麦克风」里把闻笺打开，再点一次录音。"), action: .micPermission)
                    return
                }
            }
            if source.usesSystem {
                let t = SystemAudioTap()
                t.setFeedsLive(settings.liveTranscribe)     // 闻笺 X33: live text starts with the file
                do { try await t.start() } catch {
                    problem = Problem(title: String(localized: "闻笺还不能录电脑里的声音"),
                                      detail: String(localized: "系统要你亲自允许一次：到「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」里把闻笺打开，然后退出闻笺再重新打开。\n闻笺只取其中的声音，不会保存屏幕画面。"), action: .screenPermission)
                    addLog("系统声音没开始：\(error.localizedDescription)")
                    return
                }
                tap = t
            }
            if source.usesMic {
                #if os(iOS)
                // 手机上要先向系统申请「我要录音」，否则录音器开不起来；允许蓝牙耳机，别的声音压低
                let session = AVAudioSession.sharedInstance()
                try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
                try? session.setActive(true)
                #endif
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("beanpod-mac-\(UUID().uuidString).wav")
                let format: [String: Any] = [
                    AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1,
                    AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false,
                ]
                guard let r = try? AVAudioRecorder(url: url, settings: format), r.record() else {
                    await tap?.stop()
                    problem = Problem(title: String(localized: "\(Self.thisDevice)的麦克风没有开始录音"), detail: String(localized: "可能有别的软件正占着麦克风，或者没有接入任何麦克风。"))
                    return
                }
                r.isMeteringEnabled = true
                recorder = r
                macMicStarted = .now
            }
            macRecorder = recorder
            macTap = tap
            macRec = .recording
            elapsedBase = 0
            recordingSince = .now
            liveMarks = []; liveSegments = []; liveLevels = []; liveLevelTotal = 0
            livePoints = []; livePointsAt = nil; livePointsCharacters = 0
            liveNote = nil
            addLog("开始用\(Self.thisDevice)录音：\(source.name)")
            #if os(macOS)
            beginMacLiveText()
            #endif
            macMeter?.cancel()
            macMeter = Task { [weak self] in
                while let self, !Task.isCancelled, self.macRec != .off {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard self.macRec == .recording else { continue }
                    var level: Float = 0.02
                    if let r = self.macRecorder {
                        r.updateMeters()
                        // 分贝换成 0…1：-50 dB 以下当作安静，-5 dB 算顶
                        level = max(level, min(1, (r.averagePower(forChannel: 0) + 50) / 45))
                    }
                    if let t = self.macTap { level = max(level, t.takeLevel()) }
                    self.liveLevels = Array((self.liveLevels + [level]).suffix(240))
                    self.liveLevelTotal += 1
                }
            }
        }
    }

    func pauseMacRecording() {
        guard macRec == .recording else { return }
        // Both tracks and live text stop together, now (#240): the live loop only looks every
        // 700 ms, so a quick resume must not find paused microphone sound waiting for it.
        macRecorder?.pause()
        macTap?.setPaused(true)
        macLiveFeed?.setPaused(true)
        elapsedBase = elapsed(); recordingSince = nil
        macRec = .paused
    }

    func resumeMacRecording() {
        guard macRec == .paused else { return }
        macRecorder?.record()
        macTap?.setPaused(false)
        macLiveFeed?.setPaused(false)
        recordingSince = .now
        macRec = .recording
    }

    func finishMacRecording() {
        guard macRec != .off else { return }
        let marks = Self.mergeMarks(liveMarks)
        let recorder = macRecorder, tap = macTap, source = macSource, micStarted = macMicStarted
        // Every track is cut here, before anything is awaited (#240): finishing the live text
        // takes seconds, and the computer's sound must not keep going into the file meanwhile.
        recorder?.stop()
        tap?.cutOff()
        let liveEnding = detachMacLiveText()
        macMeter?.cancel(); macMeter = nil
        macRecorder = nil; macTap = nil
        macRec = .off
        elapsedBase = 0; recordingSince = nil
        Task {
            await tap?.stop()
            await endMacLiveText(liveEnding)
            if let reason = tap?.error { addLog("系统声音采集中途报错：\(reason)") }
            // 把两路声音合成一个文件：各自解成 16 kHz 单声道，按开始时间对齐后相加
            let micURL = recorder?.url, systemURL = tap?.url, systemStarted = tap?.startedAt
            let mix: MacMix = await Task.detached {
                // A track with sound in it that will not decode is a failure, not silence: the raw
                // file is kept (#181 review). Missing or header-only means nothing was captured.
                var unreadable: [String] = []
                func load(_ url: URL?) -> [Float] {
                    guard let url else { return [] }
                    if let samples = Self.decodeAnyAudio(url) { return samples }
                    let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    if size > 4096 { unreadable.append(url.lastPathComponent) }
                    return []
                }
                let mic = load(micURL)
                var system = load(systemURL)
                if !unreadable.isEmpty {
                    return .failed(String(localized: "音轨读不出来（\(unreadable.joined(separator: "、"))）"))
                }
                if let a = micStarted, let b = systemStarted, !mic.isEmpty, !system.isEmpty {
                    // 系统那一路开始得晚就在前面补静音，开始得早就把多出来的头去掉
                    let offset = Int(b.timeIntervalSince(a) * 16000)
                    if offset > 0 { system = [Float](repeating: 0, count: offset) + system }
                    else if offset < 0 { system = Array(system.dropFirst(min(-offset, system.count))) }
                }
                let count = max(mic.count, system.count)
                guard count > 1600 else { return .silent }
                var out = [Float](repeating: 0, count: count)
                for i in 0..<mic.count { out[i] += mic[i] }
                for i in 0..<system.count { out[i] += system[i] }
                if !mic.isEmpty, !system.isEmpty { for i in 0..<count { out[i] = max(-1, min(1, out[i])) } }
                let url = FileManager.default.temporaryDirectory.appendingPathComponent("beanpod-mac-\(UUID().uuidString).wav")
                do {
                    try QwenASR.wav(out).write(to: url, options: .atomic)
                    return .mixed(url)
                } catch {
                    return .failed(error.localizedDescription)
                }
            }.value
            let tracks = [micURL, systemURL].compactMap { $0 }
            let mixedURL: URL
            switch mix {
            case .mixed(let url):
                mixedURL = url
            case .silent:
                for u in tracks { try? FileManager.default.removeItem(at: u) }
                problem = Problem(title: String(localized: "这次没有录到声音"),
                                  detail: source.usesSystem ? String(localized: "电脑里这段时间没有播放任何声音，或者系统没有把声音交给闻笺。") : String(localized: "麦克风没有录到内容。"))
                return
            case .failed(let reason):
                // The mix could not be written (a full disk): keep the raw tracks where the user can
                // find them, never delete the only copy (#181 review).
                let kept = keepUnsavedTracks(tracks)
                addLog("Mac 录音没能合成保存：\(reason)；原始音轨留在 \(kept?.path ?? "临时目录")")
                problem = Problem(title: String(localized: "这次录音没能保存"),
                                  detail: String(localized: "\(reason)\n原始音轨没有删，在「\(kept?.path ?? FileManager.default.temporaryDirectory.path)」。腾出空间后可以把它们导入。"))
                return
            }
            let mixed = mixedURL
            let origin = Self.deviceShort + " · " + source.storedName
            // One library.json write holds the WAV, its origin and the marks (#181 review); the
            // temporary files go only after it is on disk. 标题留空（先显示时间，整理完会自动起名）.
            let result = importFile(mixed, consume: false, processNow: false) { rec in
                rec.origin = origin
                rec.title = nil
                rec.marks = marks.filter { $0 <= rec.duration + 1 }
            }
            let id: UInt32
            switch result {
            case .success(let recordingID):
                id = recordingID
            case .failure(let error):
                let kept = keepUnsavedTracks(tracks + [mixed])
                addLog("Mac 录音没能导入；音轨留在 \(kept?.path ?? "临时目录")")
                problem = Problem(title: String(localized: "这次录音没能保存"),
                                  detail: String(localized: "\(error.reason)\n原始音轨没有删，在「\(kept?.path ?? FileManager.default.temporaryDirectory.path)」。腾出空间后可以把它们导入。"))
                return
            }
            for u in tracks + [mixed] { try? FileManager.default.removeItem(at: u) }
            let seconds = recordings.first(where: { $0.id == id })?.duration ?? 0
            addLog("Mac 录音结束（\(source.name)）：\(Int(seconds)) 秒，\(marks.count) 个标记")
            // 开着「录完先问一句」时先不整理，等用户说留着再整理
            if settings.askKeep { offerKeep(id: id, seconds: seconds, from: Self.thisDevice, onMac: true) }
            else if settings.autoProcess { process(id) }
        }
    }
}

/// What finishing a Mac recording produced (#181 review: a failed write is not "silence").
nonisolated enum MacMix: Sendable {
    case mixed(URL)
    case silent
    case failed(String)
}

extension BeanStore {
    /// Moves the raw tracks of a recording that could not be saved into the library's
    /// 「未保存的录音」 folder, out of the temporary directory the system may clear.
    func keepUnsavedTracks(_ tracks: [URL]) -> URL? {
        let dir = folder.appendingPathComponent("未保存的录音", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        var moved = false
        for track in tracks {
            let target = dir.appendingPathComponent(track.lastPathComponent)
            if (try? FileManager.default.moveItem(at: track, to: target)) != nil { moved = true }
        }
        return moved ? dir : nil
    }
}
