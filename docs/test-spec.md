# 测试策略

**范围**　M1、M1.5 到用例级；M2～M4 到方法级，进入里程碑时细化
**上游**　`backend-design.md` §7.1（六条验收）、`features.md`（范围）、`prd.md`（契约与状态机）、`product-spec.md`（页面与文案）、`design-spec.md`（视觉）
**日期**　2026-11-06（#28）；M1.5 用例 2026-11-17（#70、#74）

用例编号 `T-<里程碑>-<序号>`，回填到 `features.md` 的「测试覆盖」一栏。M1.5 写作 `M15`（`T-M15-01`）；序号 01～49 是自动用例，50 起是真机用例，和 M1 一样。

---

## 1. 测试分层

| 层 | 测什么 | 怎么跑 | 何时跑 |
|---|---|---|---|
| 单元 | 帧编解码、命令白名单、解密、OGG 封装、广播解析、错误码映射 | `swift test --disable-xctest`（`app/ReviveKit`，在 macOS 上跑，不需要模拟器）；后端 `pytest` | 每次提交 |
| 集成（模拟卡） | 同步状态机、配对流程、断线与重试；在 CardLink 层换成模拟卡 | 同上 | 每次提交 |
| 真机 | 与真卡的完整流程、后台与锁屏、吞吐、多卡 | 人工按脚本执行，证据入库（§4） | 每个里程碑验收前；协议层改动后 |
| 端到端（M2 起） | App + 后端 + 云服务 | TestFlight 构建 + 测试环境后端 | 每个里程碑验收前 |
| AI 评测（M2 起） | 转写字错率、说话人区分、总结质量 | 固定测试集 + 评分表（§6） | 换模型或改提示词时 |

原则：**能在模拟卡上复现的，不靠真机测**。真机时间有限（目前只有 1 张卡），留给模拟卡做不到的部分：时序、射频、系统后台行为、固件差异。

## 2. 模拟卡

在 CardLink 层实现一个模拟卡，行为按 `PROTOCOL.md` 和真机证据编写：

- **数据**：可配置的文件列表，`FakeCard` 本身不带样本，文件内容由各测试传入（`FakeCard(files:)`）。同步测试（`Tests/SyncEngineTests/`）读 `app/ReviveKit/Tests/CardProtocolTests/Fixtures/` 的 `encrypted.bin`，并与同目录的 `expected_ogg.bin` 比对；其余用例在测试代码里现场构造字节；播放器测试用 `CardTestSupport` 的 `SyntheticOpus` 现场编码 Opus 包。样本由 `app/ReviveKit/scripts/make_fixtures.py` 生成，它同时把三个音频样本写进 `ios-prototype/Tests/Fixtures/`（原型工程用的副本）。
- **行为**：录音中 `0x90` 返回空列表；未配对时 `0x51` 回 `{"name":"NULL"}`，`0x90`、`0x70`、`0x91` 照常执行（#38）；`0xA0`、`0xA2`、`0x91` 回 `0x01`；按键录音的主动推送序列。
- **回放**：能按 `evidence/` 下的真机日志（如 `v1-live/*/notify.jsonl`）原样回放通知。
- **故障注入**：在第 N 个分片后断开；某条命令不响应；分片返回 `0x40` 或 `0xF0`；分片长度不足；通知乱序到达；`0x70` 只回 1 字节 `0x40`（拒绝传输）；`0xA2` 回 `0x00`。

模拟卡与真卡的行为不一致时，以真卡为准，修模拟卡并补一条回归用例。

实现（#37）：`app/ReviveKit/Tests/CardTestSupport/`，独立 target，不在产品里，不会打进 App。

- `FakeCard`：实现 `CardLink` 协议，回包在 `send` 内同步入队，测试结果确定。故障注入见 `FakeCard.Fault`；`advertise()` 模拟卡重新广播，完成挂起连接。
- `EvidenceLog`：读取 `evidence/` 下两种 jsonl 格式（`event` 或 `kind` 为 `notify` 的行），按原顺序回放，不保留时间间隔。
- 第 2 道检查（§3.5）：`FakeCard.wroteOnlyWhitelistedCommands`，模拟卡集成用例结束时断言。
- 故障注入另有 `ignoreBondWrites`：`0xA0` 回 `0x01` 但不改变绑定，用于 T-M1-13。
- #38 真机联调核对了原先的假设（`evidence/v38-card-link/README.md`）：`0xA2` 回 1 字节 `0x01`，与假设一致；以下与假设不一致，模拟卡已按真卡修正并补了回归用例：未配对时 `0x51` 回 JSON `{"name":"NULL"}`（不是 ASCII `NULL`）；未配对时 `0x90`、`0x70`、`0x91` 照常执行；`0x91` 回 `0x01`；`0x90` 结束帧带 `"name":"","size":0`；分片状态字节首片 `0x00`、之后 `0x1N`、末片 `0x2N`。`0xA3` 的回包仍是假设。

## 3. M1 与 M1.5 用例

§3.1～§3.5 是 M1，§3.6 是 M1.5。

### 3.1 协议层（单元）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M1-01 | 白名单之外的命令字（含 `0x93`、`0x94`、`0xB0`、`0xB1`、`0x89`）无法构造帧 | 编译期不存在对应常量；遍历 0x00～0xFF 只有白名单内的能构造 |
| T-M1-02 | 帧编解码：长度边界 0、255；PID 错误；长度字段大于实际 | 与 `client/dnote_protocol.py` 输出逐字节一致；非法帧返回空 |
| T-M1-03 | 解密：加密样本解出与期望一致；篡改 1 字节后校验失败 | 解出 `plain.bin`；篡改后报 `decryptFailed` |
| T-M1-04 | OGG 封装：输出与 `expected_ogg.bin` 一致，且能被系统播放器解码 | 逐字节一致；`AVAudioPlayer` 能读出时长。系统不能直接打开 OGG 时，改走解码回退（`OggOpusDecoder` 解成 PCM CAF）：时长与直接播放的误差 < 2 ms，不是静音。播放器与导出见 `Tests/PlayerTests/`，ffprobe 检查见 `evidence/v40-player/`（#40） |
| T-M1-05 | 广播解析：公司 ID 不符的被忽略；固件版本、电量解析正确 | 与原型单元测试一致 |
| T-M1-06 | 固件版本：`1.50` 无警告；其他版本发出 `firmwareUnverified` 且不阻断 | — |
| T-M1-07 | 设置命令：每项 M1 设置生成的帧与 `PROTOCOL.md` §4.1 一致；增益和降噪档位超出 1～9 时拒绝 | — |

### 3.2 配对（模拟卡）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M1-10 | 新卡配对：命令顺序为 `0x80 → 0xA1 → 0x87 → 0xA2 → 0xA0 → 0xA1`（`prd.md` §3） | 顺序一致；bondId 写入 Keychain |
| T-M1-11 | 已配对的卡再次配对 | 只发 `0x80`、`0xA1`，不发任何写命令 |
| T-M1-12 | 卡已被其他 bondId 绑定 | 先提示；确认后先 `0xA0 [0]` 再绑定；不确认则不发任何写命令 |
| T-M1-13 | `0xA1` 返回的 bondId 不一致 | 报 `pairVerifyFailed`，本地不保存 |
| T-M1-14 | 配对全程不出现 `0x94` | 记录到的所有写帧中没有 `0x94` |
| T-M1-15 | 解绑 | 发 `0xA0 [0]` 后 `0xA1` 为未绑定；Keychain 中的 bondId 删除；本地录音保留 |

实现（#38）：`app/ReviveKit/Tests/CardServiceTests/` 的 `PairingTests`；同一文件的 `CardServiceTests` 覆盖 `prd.md` §2.3 的业务操作、主动推送事件和下载故障。

### 3.3 同步（模拟卡，故障注入）

对应 `prd.md` §4，也是 #11 验收里「不重复、不丢失」的主要证据。

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M1-20 | 正常同步 3 个文件 | 3 条 Recording；每个 OGG 可解码；SyncItem 全部 `stored` |
| T-M1-21 | 下载到一半断开，重连后重试 | 从断点续传（请求的 offset 等于已收字节数）；最终 1 条 Recording，OGG 与不中断时一致；无残留临时文件 |
| T-M1-22 | 解密失败 | 状态 `failed`；卡上文件未删；原始字节存入诊断目录 |
| T-M1-22b | 解密失败后换 App 构建号重启（#59） | 同一构建重启不重新下载；换构建后重新下载一次，仍失败则记下新构建号、不再下载；能解密时存入且只有 1 条 Recording；全程不向卡发 `0x91`；无构建号的旧行（迁移 `v2` 前）也会重试 |
| T-M1-23 | 写库前 App 被杀（在写 OGG 和提交事务之间注入崩溃） | 重启后该文件重新下载；最终只有 1 条 Recording |
| T-M1-24 | 已存入的文件再次出现在列表里 | 不重复下载 |
| T-M1-25 | 文件名相同、大小不同 | 当作两个文件，各存一条 |
| T-M1-26 | 开启「同步后删除」：`0x91` 只在 `stored` 之后发出 | 记录到的写帧里，每个 `0x91` 之前，该文件对应的事务已提交 |
| T-M1-27 | `0x91` 发出后断开 | 下次列表不在则记为已删除；还在则重新删除；不出现重复 Recording |
| T-M1-28 | 关闭「同步后删除」（默认） | 全程没有 `0x91` |
| T-M1-29 | 同步中开始录音 | 当前文件完成后暂停；收到 `recordingStopped` 后继续；空列表不导致任何删除或标记 |
| T-M1-30 | 手机空间不足 | `phoneStorageFull`；卡上文件不动 |
| T-M1-31 | 分片返回 `0xF0` 文件不存在 | `fileNotFound`；重新列表 |
| T-M1-32 | 在 App 里删除一条本地录音 | OGG 文件与数据库记录都删除；不向卡发送任何命令；SyncItem 保留为 `stored`，不会被重新下载 |
| T-M1-33 | 下载失败的文件随后从卡上消失（#79） | 自动重试只针对本轮列表里还在、名字和大小都相同的失败项：文件消失后不再反复列表（不出现空重试循环）；同名文件再出现时能同步；同名不同大小时旧的失败项不再重试；新一轮检查成功拿到列表后才替换旧的重试计时器，检查失败时原计时器保留；计时器醒来时卡已断开或换了卡就不触发 |
| T-M1-34 | 录音状态的三路来源乱序到达（#47、#53，`prd.md` §2.5） | 命令回包丢失、`0x56` 无回答或迟到、按键推送与 `0x80` 交错时，界面状态都以更新的来源为准；读 `0x56` 期间到达的 `0x80`（包括与界面一致的）使该回答不改状态；被超过的回答与界面状态相同时仍补上卡的已录时长；全程不重发录音命令 |
| T-M1-35 | 同步只通过与设备无关的接口（ADR-010，`prd.md` §2.6） | 静态：`SyncEngine`、`DeviceSource` 不 import CardProtocol、CardLink、CardService（`check-m1-rules.sh`），`Package.swift` 里 SyncEngine 只依赖 DeviceSource 和 Library。D·NOTE：T-M1-20～33 的用例和断言不变，经 `CardSyncSource` 全部通过；每个卡错误都换成保留原失败码的 `SourceError`；只有「连上」和「录音停止」两个事件触发同步；转换结果与 `expected_ogg.bin` 逐字节一致。另一种设备（内存里的假设备，没有帧和解密）：每个文件只存一条、存入后才删、断点续传不重复 |

实现（#39）：`app/ReviveKit/Tests/SyncEngineTests/`，每个用例结束时断言写帧里没有 `0x93`/`0x94`/`0xB0`/`0xB1`（§3.5 第 2 道检查）。

- T-M1-23 的「被杀」：在提交前的钩子里挂起，永不返回；随后在同一个数据库和目录上新建 SyncEngine，相当于重启。
- T-M1-27 分两种：`FakeCard.Fault.disconnectAfter(.deleteFile)` 表示删除已生效后断开，`disconnectInsteadOf(.deleteFile)` 表示断开时删除未生效。
- 另有失败自动重试，以及录音中不同步两个用例。
- T-M1-33（#79，PR #80）：`absentFailedFileDoesNotCauseEmptyRetryLoop`、`removedFailedFileReturningCanBeSynced`、`replacedSizeDoesNotKeepOldFailureRetrying`、`manualPassCancelsObsoleteRetryTimer`、`failedManualListDoesNotLoseScheduledRetry`；同时加了脱敏的同步诊断（`syncDiagnosticsExposeReasonAndCounts`：请求来源、是否排队、列表数、候选数、可重试数）。真机观察记录在 `evidence/v79-sync-retry/`，计时器边界修复之后的版本尚未真机复验。

- T-M1-34（#47 的 13 个用例，#53 issue 里记为 12 个，实际 13 个都保留；#53 另补 3 组）：`HomeModelTests` 的 `unansweredStartThatDidNothingAsksToRetry`、`lostPauseReplyFollowsTheCard`、`lostStartReplyFollowsTheCard`、`unansweredStatusKeepsToastUntilTheNextDeviceInfo`、`deviceInfoStateIsUsedWhenStatusStaysSilent`、`unknownStatusCodeKeepsTheCommandUnconfirmed`、`newerStateBeatsTheDeviceInfoFallback`、`newerStateBeatsALateStatusAnswer`、`buttonPressBeatsALateReconcileAnswer`、`newerDeviceInfoBeatsAnOlderFallback`、`stopAfterARecoveredStartIsReported`、`stopFoundWithoutItsPushStillSyncs`、`deviceInfoSendsNothingWhileDebugScreenIsOpen`；#53 新增 `agreeingDeviceInfoBeatsALateStatusAnswer`（PR #51 留下的一处）、`DeviceStatusTests` 的 `overtakenStatusAnswerStillRestoresTimer`，以及规则本身的 `RecordingStateOrderTests`。

- T-M1-35：`CardServiceTests` 的 `CardSyncSourceTests`（`cardErrorsMapToSourceErrors`、`onlyConnectAndStopStartASync`、`converterDecryptsAndWrapsInOgg`、`startDateComesFromTheFileName`、`handsOverTheCardsFilesAndState`、`missingFileIsASourceError`），`SyncEngineTests` 的 `OtherDeviceTests`（`storesEachFileOnceThenDeletesIt`、`cutOffDownloadResumesWithoutDuplicates`）。

用变异检查确认过用例有效：分别让已存入的文件重新下载、去掉启动恢复、在提交前发 `0x91`，T-M1-24、23、26 都会失败。

### 3.4 真机（M1 验收前）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M1-50 | §7.1 第 1 条：新装 App，开飞行模式（蓝牙开），不注册，完成配对 → App 控制录音 → 按键录音 → 同步 → 播放 → 导出 OGG | 全部成功；全程抓包无网络请求 |
| T-M1-51 | 后台与锁屏：按键录音停止后自动同步 | 前台、后台、锁屏各 3 次，均在 10 s 内开始同步 |
| T-M1-52 | 断线恢复：同步中把卡带离到断开，再带回 | 自动重连并完成同步；不重复、不丢失 |
| T-M1-53 | 长录音：≥ 30 分钟的录音蓝牙同步 | 完成；吞吐与基线（约 24 KB/s）偏差 ≤ 20% |
| T-M1-54 | 暂停与继续 | 可用则验证录音连续；不可用则确认界面已隐藏 |
| T-M1-55 | 多卡回归（#8）：至少 3 张卡跑 T-M1-50 | 每张卡记录 sn 哈希与固件版本；有差异逐项列出 |
| T-M1-56 | 从上一个 TestFlight 构建升级 | 录音、设备、配对保留；数据库迁移成功 |
| T-M1-57 | 设置项真机生效：逐项切换后用 `0x81` 读回 | 读回值与设置一致（同时验证 `0x81` 字段，`prd.md` §9） |

### 3.5 不做不可逆变更（§7.1 第 6 条）

三道检查，任一不过即不能发版：

1. **静态**：T-M1-01；CI 里搜索源码中 `0x93`、`0x94`、`0xB0`、`0xB1` 的字面量，出现即失败（测试代码中的白名单断言除外）。
2. **运行时**：模拟卡记录所有写帧，所有集成用例结束时断言其中没有这四个命令字。M1.5 新增的同步用例（T-M15-06～08）同样断言。
3. **真机**：T-M1-50 全程开启协议日志，检查写帧。

### 3.6 M1.5 用例（#70）

范围是 `features.md` 的 D1b、E1b、X6～X10，加界面改版第一步（#74）。页面和文案以 `product-spec.md` 1.2 为准。**以下真机用例都还没有执行**；自动用例在 CI 上跑。`evidence/v79-sync-retry/` 的真机记录里顺带点过一次「留着」、打开过一条已有文字稿的录音，那是 #79 的观察，不算这里任何一条用例的结论。

#### 3.6.1 自动用例（单元与模拟卡集成）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M15-01 | D1b 最近删除（库）：移入、恢复、到期清除 | 移入后行和音频都在，启动恢复不把音频当孤儿删掉，仍算本机副本；恢复后 `trashed_at` 为空；截止时间早于删除时间时清除 0 条，等于删除时间时清除 1 条；清除后行和音频都没有；SyncItem 仍是 `stored`、不再关联录音，不会重新下载 |
| T-M15-02 | D1b 首页删除与撤销 | 列表里消失；Toast「已移到最近删除」带「撤销」；没有新的 `0x91`，卡上文件还在；音频在最近删除里；撤销后回到列表，Toast「已恢复」，最近删除为空 |
| T-M15-03 | D1b 详情页删除 | 页面标记为已删除并关闭；播放器停止；录音的 `trashed_at` 非空（仍在库里） |
| T-M15-04 | X6 重命名 | 去掉首尾空白（「  周会  」→「周会」），算改过名；200 字截成 80 字；全空白恢复为默认标题，不算改过名；不存在的 id 返回空；详情页显示新标题，`editableTitle` 在默认标题时为空 |
| T-M15-05 | X7 重点按卡上文件记 | 录音入库前就能记；2 s 内的第二个被丢弃；按位置排序；入库后只返回不超过录音时长的；删除一个后少一个；没有卡上来源的录音没有重点 |
| T-M15-06 | X10 同步前选了「不要」 | 两个文件都入库，「不要」的那条 `trashed_at` 非空、音频在；只有这一个文件被删，且它的下载请求在删除请求之前；它的 SyncItem 为 `deletedOnCard`、请求已清除；另一个仍是 `stored`；「同步后删除」关着；没有禁发命令 |
| T-M15-07 | X10 已入库后「不要」，再撤销 | 请求后录音进最近删除、SyncItem 为 `deletePending`；撤销后回到列表、SyncItem 回到 `stored`，下一轮同步不发 `0x91`；再请求一次不撤销，下一轮删除卡上文件，手机上那份在最近删除里；卡上删完后撤销返回 false |
| T-M15-08 | X10 手机上没有这份时不删卡（硬规则 2） | 请求后把录音彻底删除，再同步：不发 `0x91`，卡上文件还在 |
| T-M15-09 | E1b 导出 M4A | 文件名「2026-11-01 09.00.m4a」；系统能读出时长，与 2 s 相差 < 0.2 s；导出目录里只剩这个文件；音频丢失时报 `audioMissing`。文件名规则（冒号换点、非法字符换 `_`、全空白用 `recording`）另有参数化用例 |
| T-M15-10 | X9 本机转写的页面状态（假识别器） | 开关关时不能转写；转写后存入，重新打开页面能读到；时间显示「00:00:01」；失败时 Toast「这部手机不支持离线识别这种语言」，之前的文字稿保留；删除录音时文字稿一并删除 |
| T-M15-11 | X9 分句 | 句末标点断句；停顿超过 1.2 s 断句；没有标点时满 60 字断句；拉丁词之间才加空格；空输入没有句子 |
| T-M15-12 | #66 Opus 帧头（TOC）解析 | 各字段解析正确，32 种配置都能解；只接受「一包一帧、20 ms、单声道」；60 ms、立体声、一包多帧都拒绝；随机字节不通过；系统编码器按卡的参数产生的包通过。与 `client/tests/test_opus_toc.py` 同一组用例 |
| T-M15-13 | X9 不联网（静态） | `scripts/check-m1-rules.sh` 的不联网检查覆盖 `Transcription` 模块；CI 通过 |
| T-M15-14 | 迁移 `v3`～`v5` | 新建数据库时所有迁移都已应用，外键开启 |
| T-M15-15 | 界面颜色只来自 `Theme`（#74） | `scripts/check-theme.sh` 在 `app/Revive/` 下（`Common/Theme.swift` 和 `Debug/` 除外）找不到具体颜色值、被 `Theme` 取代的系统背景和填充、黑色阴影和彩色淡底；系统警告色 `.red`、`.orange` 允许；CI 通过 |
| T-M15-16 | X21 星标（库与页面状态） | 标星记下时间，再标一次不改时间；取消后为空；不存在的 id 返回空；移入最近删除再恢复后星标还在；详情页「标星」「取消星标」的 Toast 分别是「已标星」「已取消星标」；首页右滑标星后「星标」筛选只列这一条，取消后为空 |
| T-M15-17 | 迁移 `v7` | `v6` 的库升级后 `recording` 多出 `starred_at`，原有录音都未标星，纪要和待办保留；从 `v1` 一路升到最新时所有迁移都已应用 |
| T-M15-18 | #89 跨录音的待办与纪要 | 只列未勾的待办，录音新的在前、同一条按纪要顺序；最近删除里的不列；「最近整理好的」按纪要生成时间倒序、`limit` 生效、没有纪要的录音不列；没转文字的条数不含最近删除，存入文字稿后减一；「有待办」筛选在待办勾完后不再列这条 |
| T-M15-19 | #89 总览页状态 | 待办超过 5 条时只列前 5 条，并显示「还有 N 件，在各条录音的纪要里」；勾掉一条后 Toast「已完成」，列表和「还有」随之更新，纪要里对应待办已勾；「还有 N 条没转成文字」在存入文字稿后消失 |
| T-M15-21 | #85 标重点、留着 / 不要（页面状态） | 没在录音时标重点 Toast「现在还不能标重点」；录音中 2 s 内点两次只记一个，入库后列表行计 1；「不要」先存入、再进最近删除并删卡上文件，Toast「这条不会保留」带「撤销」，撤销后回到列表；10 s 不理当作留着，最近删除为空、卡上文件还在 |
| T-M15-22 | #85 断开期间结束的录音 | 录音中断开，卡上停止（推送丢失）后重连：补问「留着 / 不要」，时长未知；重连时仍在录：重连当时不问，停止后问一次且带时长 |
| T-M15-23 | #85 通知文案、转写开关、导出文件名 | 只计这一轮新存的卡上录音（不含最近删除、导入）；只有一条时带它的 id，多条时不带；转写开关在打开的 P06 上立即生效；导出文件名按页面显示的标题（「11月7日 14.02.ogg」，改名后用新名字） |
| T-M15-20 | #89 列表按天分组的合计、正在播放的句子、外观 | 组标题「今天」「昨天」「3月2日」「2025年11月7日」；合计「2 条 · 1 小时 6 分钟」；正在播放的句子是起点不晚于当前位置的最后一句，第一句之前和没有句子时为空；详情页开始播放某句后，当前句就是这一句；外观默认跟随系统，选择后重新读取仍是所选 |
| T-M15-24 | 先不连卡（P01，2026-11-20） | 选择存进偏好，重开仍在，可清掉；`NoCardLink` 状态是 `idle`，不连接、不写；在它上面的 `HomeModel` 没有当前卡、状态是 `noDevice`（不是 `bluetoothUnavailable`），导入的文字文件照常进列表；什么时候创建蓝牙：没配对、没有蓝牙、iOS 没问过时，启动和标签栏都不创建（不弹权限框）；有卡、系统为卡重新启动、已允许时启动就创建；标签栏在已有蓝牙、有卡或 iOS 已经回答过（允许或拒绝）时用真实蓝牙；有卡或选过「先不连卡」时显示标签栏 |

实现：

| 编号 | 测试 |
|---|---|
| T-M15-01 | `Tests/LibraryTests/AppDatabaseTests.swift` `trashRestoreAndPurge` |
| T-M15-02 | `Tests/AppModelTests/HomeModelTests.swift` `deleteRemovesRowWithoutTouchingTheCard` |
| T-M15-03 | `Tests/AppModelTests/RecordingDetailModelTests.swift` `playSkipPauseThenDelete`（后半段） |
| T-M15-04 | `AppDatabaseTests` `renameRecording`；`RecordingDetailModelTests` `playSkipPauseThenDelete`（中段） |
| T-M15-05 | `AppDatabaseTests` `marksFollowTheCardFile` |
| T-M15-06 | `Tests/SyncEngineTests/SyncEngineTests.swift` `discardedFileIsStoredThenTrashedThenDeletedFromCard` |
| T-M15-07 | `SyncEngineTests` `discardAfterStoreAndUndo` |
| T-M15-08 | `SyncEngineTests` `discardNeverDeletesWithoutALocalCopy` |
| T-M15-09 | `Tests/PlayerTests/PlayerTests.swift` `exportsM4A`、`exportM4AReportsMissingAudio`、`fileNames` |
| T-M15-10 | `RecordingDetailModelTests` `transcribesStoresAndReportsFailures` |
| T-M15-11 | `Tests/TranscriptionTests/TranscriptGrouperTests.swift`（5 个） |
| T-M15-12 | `Tests/CardProtocolTests/OpusTOCTests.swift`（7 个） |
| T-M15-13 | `scripts/check-m1-rules.sh`（CI 第一步） |
| T-M15-14 | `AppDatabaseTests` `inMemoryDatabaseOpensAndMigrates` |
| T-M15-15 | `scripts/check-theme.sh` |
| T-M15-16 | `AppDatabaseTests` `starRecording`；`RecordingDetailModelTests` `playSkipPauseThenDelete`（标星段）；`HomeModelTests` `filtersByMarksAndTranscripts`（星标段） |
| T-M15-17 | `AppDatabaseTests` `v6LibraryUpgradesToV7`、`v1LibraryUpgradesToTheLatest` |
| T-M15-18 | `AppDatabaseTests` `openTodosAndRecentSummaries`；`HomeModelTests` `filtersByMarksAndTranscripts`（有待办段） |
| T-M15-19 | `Tests/AppModelTests/OverviewTests.swift` `OverviewModelTests` |
| T-M15-21 | `HomeModelTests` `marksFollowTheRunningRecording`、`discardStoresThenTrashesAndDeletesFromCard`、`unansweredOfferKeepsTheRecording` |
| T-M15-22 | `HomeModelTests` `recordingThatEndedWhileAwayIsOfferedOnReconnect`、`recordingStillGoingAfterReconnectIsOfferedWhenItStops` |
| T-M15-23 | `SyncNoticeTests`；`RecordingDetailModelTests` `transcriptionSwitchAppliesToAnOpenPage`、`exportsUnderTitle` |
| T-M15-20 | `OverviewTests` `RecordingDayTests`、`TranscriptPositionTests`、`AppearanceTests`；`RecordingDetailModelTests` `transcribesStoresAndReportsFailures`（当前句段） |
| T-M15-24 | `Tests/AppModelTests/CardlessTests.swift`（2 个）、`Tests/CardLinkTests/NoCardLinkTests.swift`、`Tests/AppModelTests/BluetoothStartTests.swift`（4 个） |

**没有自动用例覆盖的部分**（代码已合并，靠 §3.6.2 和界面走查）：

- 本地通知的投递和点按跳转（`SyncNotifier`、`NotificationRouter` 在 App 目标里；文案和带哪条录音由 T-M15-23 覆盖）
- `TrashModel` 的剩余天数文字（「还剩 N 天」「今天到期」）、清空
- 真实的系统语音识别 `OnDeviceTranscriber`（T-M15-10 用的是假识别器）
- 从 `v2` 的旧库升级到 `v5` 的迁移（现有升级用例只到 `v2`）；真机上随 T-M1-56 一起验
- 录音页 P13 的自动打开和关闭
- #89 的界面层：底部标签栏和录音键的三种状态、各标签各自的导航栈、P06 三栏和「⋯」、文字稿跟随滚动与「减弱动态效果」、标签与人物的换行排布、P07 作为标签根页面、外观对整个 App 生效。靠 `product-spec.md` §9 的 1.3 检查项和 T-M15-59

#### 3.6.2 真机用例

每条按 §4 留证据，目录 `evidence/v70-<用例序号>/`（如 `evidence/v70-52/`）。测试前先按 §4 末尾用 `client/dnote.py pull` 备份卡上录音。通过线是二值的：全部满足才算通过。

| 编号 | 用例 | 步骤 | 通过线 |
|---|---|---|---|
| T-M15-50 | 卡上那份已删后，从最近删除恢复 | ① P07 打开「同步后删除」，录一条 ≥ 30 s 的录音并等它同步；② `python dnote.py list` 确认卡上已没有这个文件；③ 在 P05 删除这条，再到 P14 恢复；④ 播放、导出 OGG；⑤ 再删除一次，在 P14「彻底删除」后下拉刷新 | ③ 后这条回到列表，标题、时长不变；④ 能完整播放，导出的 OGG 的 sha256 与删除前导出的一致；⑤ 后列表里没有它，下拉刷新后也没有重新出现，协议日志里没有新的 `0x70` 下载 |
| T-M15-51 | M4A 在微信和「文件」里能打开 | ① 选一条 ≥ 5 分钟的真实录音，分享 →「M4A（微信等大多数 App 可播放）」；② 发到微信「文件传输助手」，在另一台手机（iOS 和安卓各一台，有就测）的微信里点开；③ 存到「文件」App 后点开；④ 在电脑上 `ffprobe` 读时长 | ② ③ 都能直接播放、有声音、能拖动进度；④ 时长与 App 显示的时长相差 ≤ 1 s；记录导出耗时和文件大小 |
| T-M15-52 | 重点落在说话的那一刻（含暂停） | ① App 里开始录音；② 在第 10 s、第 60 s 各说一句「标记一」「标记二」并同时点「标重点」；③ 暂停 ≥ 20 s 再继续；④ 继续后约 30 s 说「标记三」并点「标重点」；⑤ 停止、同步，在 P06 逐个点重点播放；另做一遍用卡上按键开始录音 | 每个重点开始播放的位置与对应那句话的开头相差在 ±2 s 内（在电脑上看波形或听，记下每个的差值）；暂停之后的「标记三」同样在 ±2 s 内；两种开始方式都满足 |
| T-M15-53 | 录音中报的文件名等于同步后的文件名（X7、X10 的前提） | ① App 里开始录音，记下录音中卡报的文件名（卡上按键开始时诊断日志有 `recording started <名>`；App 开始时取 `0x51` 回包，用 DEBUG 构建的协议日志看）；② 停止；③ `python dnote.py list` 和 App 同步后的 `card_file_name` 对照；④ 用卡上按键再做一遍；⑤ 录音中断开连接再重连，再做一遍（重连后的文件名来自 `0x56`） | 三种情况下，录音中拿到的文件名与卡上列表、同步后的记录逐字一致；不一致时 X7 的重点和 X10 的「不要」都会对不上，X7、X10 不能验收 |
| T-M15-54 | 「不要」只在手机有这份之后删卡（硬规则 2） | ① 「同步后删除」保持关；② 录一条，停止后点「不要」；③ 同步完成前、完成后各跑一次 `python dnote.py list`；④ 在 P14 找到这条并播放；⑤ 另录一条，点「不要」后在 5 s 内点「撤销」，同步后再 `list`；⑥ 再录一条，点「不要」后立即把卡带离到断开，等 1 分钟再带回 | ③ 同步完成前卡上还有这个文件，完成后没有；协议日志里这个文件的 `0x70` 下载在 `0x91` 之前；④ 能完整播放；⑤ 卡上文件还在，列表里有这条；⑥ 断开期间卡上文件还在，重连同步后才删；全程没有其他文件被删 |
| T-M15-55 | 后台同步后的通知 | ① P09 打开「同步完成时通知」并允许；② App 退到后台、锁屏，各按卡上按键录一条 ≥ 30 s 的再停止；③ 再做一遍但 App 在前台；④ 在系统设置里关掉闻笺的通知，再做一遍后台 | ② 后台、锁屏各 3 次，每次在同步完成后出现「录音已同步」/「1 条新录音已存入手机」，记下从停止到通知的时间；③ 前台时不出现通知；④ 不出现通知，App 不崩溃 |
| T-M15-56 | 本机转写：5 分钟和 30 分钟真实录音，飞行模式 | ① 开飞行模式（蓝牙可开）；② P09 打开「本机转写（试验）」；③ 对一条约 5 分钟、一条 ≥ 30 分钟的多人中文录音点「转成文字」，计时；④ 转写期间锁屏一次再解锁 | 记录：每条耗时、是否完成、手机型号和 iOS 版本、识别出的字数。通过线：两条都完成（出现文字稿或明确的失败 Toast，不卡死、不崩溃），文字稿每句的时间点击后跳到的位置与那句话相差 ≤ 3 s（抽查 5 句）；全程抓包无网络请求。字错率不在本用例判定，交给 #67 |
| T-M15-57 | 浅色、深色模式的界面走查 | 按 `product-spec.md` §9 的「M1.5 和改版第一步」逐项，在浅色、深色两种模式下各走一遍，对照 `design-spec.md` §2、§3 截图 | 每项都有截图；颜色与 `design-spec.md` §2.1 的变量一致；正文对比度 ≥ 4.5:1（用取色工具量 `ink`/`inkMuted` 与 `paper`/`surface`）；P13 在浅色模式下也是深色底；`product-spec.md` §7.5 第 7 条列的未实现部分不算失败，但要在截图里标出 |
| T-M15-58 | Opus 帧头真机统计（#66） | 按 `evidence/v66-opus-toc/README.md`：用 `pull` 留下的 `.raw` 跑 `python dnote.py toc`，输出存为 `toc-v1.50.txt`；样本至少 3 个文件（1 分钟以内、30 分钟以上、按键发起各一条；至少一条有人说话、一条基本安静）；#8 的其他卡各取一条 | 每个文件都是 `matches 20 ms mono: yes` 才算通过；有 `NO` 时按该 README 的判据表分情况处理，结论写进 README。注意 `backend-design.md` §7.2 H2 记录实时流里见过 TOC `0x4b`，它的帧数码是 3；现行检查（Swift `OpusTOC.framesMatchCardFormat` 和 Python `opus_frames_match_card_format`）接受帧数码 0，以及帧数码 3 且第二字节帧数为 1 的包，所以文件里出现 `0x4b` 本身不算不符 |

| T-M15-59 | #89 界面走查与截图 | ① 在 Mac 上跑 `scripts/shots.sh`（模拟器，示例数据，不连卡）；② 真机上连卡，按 `product-spec.md` §9「界面改版第二步」逐项走一遍，浅色、深色各一遍；③ 走查时打开「减弱动态效果」和最大号动态字体各一次 | ① 浅色、深色各 7 张截图都生成，放进 `evidence/v89-ui-step-two/` 并与改版稿并排；② 每项都有截图或录屏；③ 文字稿播放时不滚动但仍高亮，标签和人物换行、没有单字竖排；全程没有 App 崩溃 |

| T-M15-60 | 先不连卡（P01，2026-11-20） | 删掉 App 重装，不配对卡，按 `product-spec.md` §9「先不连卡」逐项：P01 点「先不连卡，直接用」后**不弹**蓝牙权限框；手机录音、导入、本机转写可用；「添加录音卡」回到 P01，点「继续」后才弹权限框，配对后录音都在；重启后直接进入标签栏；拒绝蓝牙时也能进入。通过线：蓝牙权限框只在点「继续」之后出现（录屏为证） |

T-M15-50、54 会删除卡上文件，只用测试录音，不用有价值的录音。T-M15-56 的录音音频不入库，只记 sha256（硬规则 4）。

#### 3.6.3 M2 先做的部分（用户自配服务）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M2-01 | G1、X6 AI 标题（库） | 空标题不改；AI 标题替换默认标题和上一个 AI 标题；改名后标为用户的，AI 标题不替换，除非明确要求；改名留空回到时间标题、来源为空；`v9` 前改过名的行仍算用户的；`v8` 升到 `v9` 后原有行来源为空 |
| T-M2-02 | G1、G2a 页面状态 | 生成纪要后默认标题换成纪要标题；用户改过名时保留用户的；按指定场景重新生成后场景是所选的；「让 AI 重新起标题」替换用户标题并 Toast「已换成「…」」；新标题的回复解析（JSON 的 `title`、单行文字、去引号、最多 30 字、空标题报错） |

| T-M2-03 | G1 大纲、金句、思维导图 | 回复里的大纲按顺序读出，最多 8 个话题、每个 6 条，空标题的话题丢掉；金句最多 5 句、去掉引号；没有这两项的回复照常解析；存取往返不变，搜索能搜到大纲和金句里的词；`v9` 的纪要升到 `v10` 后两项为空、其余不变；Markdown 导出有「大纲」「金句」两节 |

| T-M2-04 | 纠错词库（#75） | 「汇款率…」改成「回款率…」记下「汇款→回款」；单字差异向后补字成「张经→章经」，句末向前补成「老王→老汪」；单字整句、纯插入、纯删除、整句改写不记；替换时长词优先；越界、空文字不改；之后新转写的文字稿已改正；删除后不再替换；`v10` 升到 `v11` 后有 `correction` 表。**X23 实现后，「之后新转写的文字稿已改正」一条由 T-M2-53 取代**：新学到的词不再强制替换（ADR-015 第 4 条），迁移前已有的词照旧替换 |

| T-M2-05 | 转写剩余时间（#75） | 没测过时按本机 0.5、服务 0.15（秒工作 / 秒音频）估计；成功的一次按 0.6 旧值 + 0.4 实测更新，本机和服务分开；失败的不更新；剩余时间不小于 0；文案「预计还要 N 分钟」（向上取整）、「预计还要不到 1 分钟」、「快好了」；同一条不能同时开两次 |

| T-M2-06 | 逐句润色（#75） | 每批 40 句、请求带 `json_object`；回复句数对上时逐句替换，回显的「3. 」序号去掉（原句本身以序号开头时保留）；某一批对不上时那一批保持原文、Toast 说明有几句没能润色；全部对不上报「润色后的句数对不上」；没有句子不发请求、没设置服务不发；库：时间不变、空的一句保留原文、再次润色保留第一次的原文、恢复原文后与转写结果一致；`v11` 升到 `v12` 后原有文字稿 `original_segments` 为空；页面：没设置服务时不能润色，润色后 Toast「已润色，可以随时恢复原文」，恢复后 Toast「已恢复原文」 |

| T-M2-07 | G1 职业设定 | 空白职业时提示词不变；有职业时加一句「用户的职业是「…」」，写明职业只影响顺序和说法、每条都要在文字稿里找得到原话、不写「没有异议」这类推断（v105 真机发现模型补了「没有提出异议」），最多 40 字；生成纪要的请求带上它；设置页保存成一行、截到 40 字，重开还在，清除服务不清职业 |

| T-M2-08 | #85 密钥只留在本机 | 钥匙串项的可访问性是 `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；旧版本存下的项在读取时改成这个属性（真机：升级后打开 AI 服务页，密钥仍在；用加密备份恢复到另一台手机后，密钥为空） |
| T-M2-09 | X22 录完自动整理 | 默认关，新录音不转写；打开后新存入的录音依次转写、生成纪要、换上纪要标题，打开前已有的不动；没有服务时只转写；文字录音只整理不转写；失败的同一次运行里不再试；关掉再打开从新的时间算起。实现：`AutoProcessorTests`（真机：开着开关录一条，同步后不点任何按钮，详情页出现文字稿和纪要） |

| T-M2-10 | X11 没有网络或关了「无线数据」 | `notConnectedToInternet`、`dataNotAllowed`、`internationalRoamingOff` 报 `offline`，其余网络错误（连不上主机、超时、找不到主机、TLS）仍是 `unreachable`；整段和流式请求都一样；用自配服务转文字时同样报 `offline`，不报「转写失败，请重试」；设置页「测试」和各处 Toast 显示「这部手机连不上网，请检查网络或「设置 › 闻笺 › 无线数据」」（真机：系统设置里把闻笺的「无线数据」设为关闭，录音卡、录音、同步、播放、导出照常；生成纪要、转成文字时出现这句提示；打开后再试能用。iOS 在这种情况下报的是不是 `-1009` 只能真机确认） |

实现：T-M2-10 是 `ChatClientTests` `noConnectionIsOffline`、`onlyConnectionErrorsCountAsOffline`，`CloudTranscriberTests` `noConnectionIsOffline`，`AssistantSettingsModelTests` `errorsReadAsAdvice`，`RecordingDetailModelTests` `transcribesStoresAndReportsFailures`；「无线数据」关闭时 iOS 报哪个错误只能在真机上验证。T-M4-10 另有 `PolishAndLoopTests` `regeneratedSummaryKeepsADeletedTagOut`；T-M4-11 另有 `StreamTests` `streamWithoutAnEndIsCutOff`、`streamThatStopsEarlyThrows`。T-M2-08 是 `KeyStoreTests` `keychainKeyStaysOnThisDevice`（属性值）；读取时改属性、备份恢复后为空只能在真机上验证。T-M2-07 是 `SummarizerTests` `promptMentionsTheProfession`、`shortTranscriptIsOneRequest`，`AssistantSettingsModelTests` `professionIsSavedWithTheService`。T-M2-06 是 `PolisherTests`（4 个）、`AppDatabaseTests` `polishingKeepsTimesAndTheOriginal`、`v11LibraryUpgradesToV12`，`PolishAndLoopTests` `polishesAndRestores`。T-M2-05 是 `TranscriptionJobsTests`。T-M2-04 是 `AppDatabaseTests` `correctionsAreShortWordSwaps`、`editingALineLearnsTheCorrection`、`v10LibraryUpgradesToV11`，`RecordingDetailModelTests` `correctedWordsFixLaterTranscripts`。T-M2-03 是 `SummarizerTests` `readsOutlineAndQuotes`、`AppDatabaseTests` `summaryIsStoredAndFollowsTheRecording`、`v9LibraryUpgradesToV10`、`MarkdownExportTests`。T-M2-01 是 `AppDatabaseTests` `aiTitlesNeverReplaceTheUsersTitle`、`v8LibraryUpgradesToV9`；T-M2-02 是 `RecordingDetailModelTests` `summarizesWithTheUsersServiceAndTicksTodos`、`aiTitleKeepsTheUsersTitleUnlessAsked`，`SummarizerTests` `readsANewTitle`。

#### 3.6.4 M4 先做的部分

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M4-01 | D1c 文件夹（库） | 空名字不建；名字去首尾空白；按名字排序；移入、移出、改名（空名字不改）；删除文件夹后录音还在、不在任何文件夹里；`v7` 的库升级到 `v8` 后有 `folder` 表，原有录音不在文件夹里、星标保留 |
| T-M4-02 | D1c 文件夹（页面状态） | 列表的文件夹筛选叠加在筛选项之上；删除文件夹后 Toast「已删除文件夹，里面的录音还在」、筛选取消、录音都回到列表；详情页「移到文件夹」可新建并移入、换文件夹、移出，Toast 分别是「已移到「名字」」「已移出文件夹」 |

| T-M4-03 | G3 全局对话 | 回答里的 [n] 只取存在的编号、按首次出现排序（支持「[1，3]」）；资料按编号排列，超出上限的不发、第一条总会发（截断）；只发纪要，问题在末尾；没有纪要报错；没设置服务时不发请求；页面状态：和问题共有词语的较早纪要排在 [1]，回答引用 [1] 时列出它；空问题不发；清除后回答为空。挑选（`QuestionSourcesTests`）：中文按两字切分、去掉「什么」「时候」等问法用词，英文和数字按词、不分大小写；命中多的在前，同样多时新的在前，余下用最新的补足，总数不超过上限；没有可匹配的词或都不命中时就是最新的几条 |

| T-M4-04 | X15、#75 回复的 Markdown | 「** 重点 **」整理成「**重点**」；标题行变粗体；不成对的 `**` 去掉；空粗体去掉；渲染后看不到星号，粗体范围正确 |

| T-M4-05 | D1c 按来源筛选 | 只有一种来源时没有来源筛选项；有卡录音和手机录音时依次给出「录音卡」「手机录音」；选来源后只列这一来源，叠加星标等筛选；非卡录音的副标题末尾是「· 手机录音」或「· 导入」 |

| T-M4-06 | X20 单句循环 | 一句的范围是从它的开头到下一句开头，最后一句到录音结束，越界或长度为 0 不循环；播到范围末尾（含 1.5 秒内的超出）或播完时回到这句开头；位置远离这句时停止；页面：循环第一句时播过下一句开头后回到开头；再点同一句、点另一句播放、拖动进度或快进快退都停止循环；暂停不停止循环 |

| T-M4-07 | E1c 导出 WAV | 文件名是显示的标题加 `.wav`；文件头是 `RIFF…WAVE`，16 位线性 PCM，时长与录音相差不到 0.2 秒；导出目录里只剩这个文件；手机录音（M4A）同样能导出 WAV |

| T-M4-08 | J1 导出 PDF | 页面是 A4；能从 PDF 里读出标题、日期时间、场景、人物、摘要、栏目、待办、大纲、金句、文字稿和它的时间；文档标题是纪要标题；300 句的文字稿分成多页，第一句和最后一句都在；详情页导出的文件名是显示的标题加 `.pdf`，内容以 `%PDF-` 开头 |

| T-M4-09 | P08 上次同步 | 同步完整跑完后这张卡的 `last_synced_at` 有值且不早于 `last_seen_at`，P08 副标题是「已连接 · 上次同步 …」；未知的卡不写；`v12` 升到 `v13` 后原有的卡 `last_synced_at` 为空 |

| T-M4-10 | D1c 标签管理 | 详情页重新生成纪要后显示的标签已按规则处理（v105 真机发现删掉的标签重新出现在页面上）；条数不含最近删除，按条数从多到少、同条数按名字；按标签列录音新的在前；改名去掉空白和 `#`，空名字、同名不改；改成已有的名字时合并为一个；改名接力（A→B→C 后再来的 A 变成 C）；删除后之后的纪要也不带它；改回被改掉的名字后，那个名字的规则作废；`v13` 升到 `v14` 后有 `tag_rule` 表；页面：Toast「已改名为「…」」「已并入「…」」「已删除标签「…」，录音还在」，删除后录音还在 |

| T-M4-11 | G3 流式回复 | 读 `data:` 事件的 `delta.content`，跳过注释行、空行、只有角色的事件，`[DONE]` 后不再读；没有 `[DONE]` 也没有 `finish_reason` 就结束的流算中断并报错（v105 真机断网后显示「完成」）；流式请求静默 60 秒即超时；事件里带错误时报出服务的错误；服务不支持流式、整段返回 JSON 时一次给出全文，看不懂的内容报错；`<think>` 部分不显示，没结束的思考截掉；请求带 `stream: true` 和 `Accept: text/event-stream`；401 等错误码照常报；没设置服务时不发请求；页面：改写后 Sheet 立刻打开（空、接收中），收完后显示正文、不是接收中，关掉后清空；知识库提问后立刻有回答（空、接收中），收完后列出引用的录音，`answerStream` 发的消息与整段请求相同 |

| T-M4-12 | J1 思维导图 | OPML 2.0，录音标题是根，话题和要点按顺序嵌套，没有要点的话题是单个节点；`&`、`<`、`>`、`"` 转义；XML 解析器能读完；优先按当前版纪要的三级标题和正文导出，无章节时回退到旧大纲或摘要，三者都为空才隐藏入口；文件名按页面标题，扩展名 `.opml` |

| T-M4-13 | X20 难句解析 | 只发这一句和前后各一句（没有就不写），系统提示是解释用的；页面：越界不发请求，Sheet 标题「解释这一句」，收完显示回复 |

| T-M4-14 | J1 导出 Word | ZIP 的 CRC-32 与标准校验值一致；包里只有内容类型、包关系、`word/document.xml` 三项，都不压缩，每项 CRC 正确，结束记录指向中央目录；正文有标题、日期时间 · 时长 · 场景、人物、摘要（换行变 `<w:br/>`）、栏目、待办、大纲、金句、文字稿和时间，`&` `<` `>` 转义，控制字符去掉；A4 页面；三个 XML 都能解析；详情页导出的文件名是标题加 `.docx`，以 `PK\3\4` 开头 |

| T-M4-15 | X20 单词分级 | 等级宽松读取（「 b2 」「C1 高级」），读不出的丢掉；空词、行号越界的丢掉，行号可以是字符串；只发含拉丁字母的句子并在批内编号，词放回文字稿的原句，同一个词只留一次，按出现先后；全是中文时不发请求；读不懂的回复报错；外语判断（拉丁字母多于其他且至少 20 个）；库：存取、替换、随录音删除，`v14` 升到 `v15` 后有 `word_list`；页面：没设置服务时不提供，列出后 Toast「找到 N 个生词」、按等级从高到低分组、按最低等级筛选、重开页面还在，点词从那句播放 |

| T-M4-16 | E2 文字文件 | 段落成为文字稿（CRLF、空行、首尾空白去掉），长段落在句末断开、没有句末时每 200 字断开，时间都是 0；UTF-8（含 BOM）、UTF-16、GB 18030 都能读；空文字不建录音；建出的录音没有音频、时长 0、来源「导入」，能被搜索；`removeAudio` 对空路径、`audio/`、含 `..` 的路径什么都不删，删除文字录音不影响其他音频；播放、导出原始文件、M4A、WAV、解码都报 `audioMissing`；详情页：没有音频、不算找不到音频、不能转写，时长「文字」，播放和循环都不动，导出原始文件为空但 Markdown 照常；列表副标题以「文字 · 导入」结尾；从「文件」导入一个 .txt 和一个空 .md，Toast「已导入 1 个，1 个无法识别」 |
| T-M4-17 | X18 手机录音被打断 | 录音中收到打断：状态变成已暂停，带上原因；不在录音时、已经暂停时不变；自己点暂停不带原因（真机：来电接听再挂断，页面是「已暂停」和打断说明，「继续」后接着录，来电前后的话都在） |
| T-M4-18 | X18 录音中 App 被关掉 | 文件名带开始时间（毫秒），读得回来，别的名字读不出；数据块大小未知（`-1`）、最后一个样本只写了一半的 CAF 能存成 M4A 录音，开始时间按文件名、时长约 1 s、来源是手机，CAF 删掉，Toast「找回了 1 条…」，再跑一次不重复；读不了的改名 `.unreadable` 保留、不进列表、不提示；没有声音的删掉（真机：录音中从后台划掉闻笺，再打开时找回，能播放；30 分钟以上的录音停止后能存好） |
| T-M4-19 | X7 手机录音的重点 | 没在录音时不能标，Toast「现在还不能标重点」；2 秒内的第二次不算；标记写在 CAF 旁边，App 被关掉后找回的录音带着标记，旁边的文件随后删掉；库：和录音在同一事务里存入，去重、按时间排、超过时长的不显示，不算卡的标记；「有重点」筛选算它；删除录音后标记随之删除；`v15` 升到 `v16` 后有 `phone_mark` 表（真机：录音中标两处，存入后在详情页能点着播放） |
| T-M4-20 | X18 手机录音的存储空间 | 不到 100 MB 时不开始、不请求麦克风权限，Toast 说明，`phone/` 里不留文件；录音中或暂停时不到 30 MB 算空间不足，正好 30 MB 和不在录音时不算（真机：空间快满时自动停止并保存，页面关闭，录音能播放到结尾） |
| T-M4-21 | X18 手机录音意外中断 | 不在录音时收到录音器失败（包括我们自己停止后的回调）不改变任何状态、不提示、不存录音（真机：录音中在开发者设置里重置媒体服务，录到的部分被保存，页面关闭，Toast 说明） |
| T-M4-22 | G1、J1 会议详情 | 一次整理后离线打开导图，展开分支、点同名小节并返回，核对编号与正文。切换版本及重开后检查内容，旧会议回退到大纲或摘要。HTML 无脚本、无外部请求，标题能往返。Word 目录和正文书签一一对应，无章节时不加目录页。核对文字稿、改写的原有导出，导图 PNG 保留全部分支。 |
| T-M4-23 | X31 交换记录与合并（`CloudLibraryTests`） | 记录名、内容键往返且拒绝这版不会写的名字；卡的内容键只收 SHA-256（给原始序列号时报错，硬规则 4）；两端改不同字段都保留，同一字段时间戳大的胜，被覆盖的非空旧值报给冲突记录；清空字段（取消星标、移出文件夹）也同步；合并与顺序无关、重复合并不变；新版本的未知字段原样保留；文字稿、纪要、章节整份胜出，从不拼两份；同一内容键的两条录音并到 UUID 小的那条，两边的改动都在。录音库这一侧（`LibraryCloudSyncTests`，两个模拟设备互发记录）：新录音先到、等音频，音频按 sha256 校验后才放进库；没改动不上传；两端改名和标星都保留；文字稿、纪要、章节过去后章节仍算最新，对方勾掉的待办过来不换纪要编号；最近删除和永久删除都同步，迟到的旧记录不会让删掉的录音回来；笔记随录音过去；两端各自导入同一段音频最后只剩一条，各自留着自己那行，手改的名字和星标都在；先收到对方的、后来自己也存了同一段时，并成自己存的那条。Mac（`CloudMirrorTests`，在 BeanPodTests 里跑）：beanpod 的录音连名称、星标、项目、标记、润色前后的文字稿、发言人和纪要进同步库，再对一次什么都不动；同步库里另一台设备改的名称、星标、纪要回到 beanpod，Mac 上勾掉待办再送回去；另一台设备的录音（AAC）解码成 WAV 加进来，带名称、标记和文字稿；一次要删大半时先不动，只删一条时照删；另一台设备移到最近删除或永久删除时，Mac 上只移到最近删除。真机（两台设备、同一 iCloud 账户）：见 #238 的验收，证据进 `evidence/X31/` |
| T-M4-24 | X36 Spotlight 条目（`SpotlightContentTests`、`SpotlightFeedTests`，Mac `SpotlightEntryTests`） | 一条录音一项：名称、纪要摘要和其余要点、标签与人名去重，不含文字稿；文字稿按约 240 字分段（不拆句、空句跳过），每段标题是「名称 · 时间」，点开定位到段首；标识符往返，拒绝别的格式；名称、文字稿或标签一改摘要就变，没变不重写；最近删除里的不进索引。真机：iPhone 与 Mac 上搜一个文字稿里的词，点结果打开到那一句；关掉开关后搜不到 |
| T-M4-25 | X37 面容 ID 锁（`AppLockTests`、`SpotlightFeedTests` `lockedLibraryGivesSpotlightNamesOnly`） | 打开时冷启动上锁，关着时不上锁；离开不到所选时间回来不锁，满了就锁，「立即」任何一次回来都锁；连续离开从第一次算；系统时间被往回拨按离开足够久处理；关掉后立刻解锁且再也不锁；没离开过的回到前台不锁；锁打开时 Spotlight 只有名称和日期。真机：iPhone 面容 ID 失败可用密码；切到后台多任务里看不到内容；锁着时卡同步、录音、实时活动照常；Mac 触控 ID 与登录密码 |
| T-M4-27 | X32 全库问答（`PassageSearchTests`、`LibraryAskerTests` `passageMaterialSaysWhereEachPassageIsFrom`、`LibraryQuestionModelTests`；Mac `AskPassagesTests`） | 只找共有词语的片段，带句子时间，最近删除里的不找；长文字稿按约 160 字成段、不拆句；一条录音最多 6 段，其他录音还能进来；一个词都对不上时用最新的纪要；空库什么都不找。发出的材料每段标「原话」带时间或「纪要」。发送前出卡片且什么都没发，显示几条录音几段；取消后不发；「以后直接发送」之后不再出卡片；回答的 [n] 对到片段，对不上的编号丢掉。真机：问一个只在文字稿里说过的事，回答引用到那句话，点引用打开文字稿并从那一句播放 |
| T-M4-28 | X34 每周回顾（`WeeklyReviewTests`；Mac `WeeklyDigestTests`） | 一周从周一 0 点到下周一 0 点；只收这周的录音，最近删除和别的周的不收，新的在前；摘要去掉标记；标题含「结论」等的栏目算决定，其余栏目不算；勾掉的待办不列；周的文字「12月7日–12月13日」和「这周录了 2 条，共 1 小时 0 分钟」；Markdown 带回顾段落、链回录音的链接和未完成待办；提醒事项草稿链回录音；空周写「这周还没有录音」。真机：总览进入本周回顾，翻到上一周再回来；写一段回顾后离开再进还在；导出 Markdown、PDF，待办加到提醒事项后点提醒打开录音 |
| T-M4-29 | X33 边录边总结与暂定发言人（Mac `LivePointsTests`、`LiveMixTests`、`LivePromptTests`） | 一路来源原样输出；两路按麦克风的长度相加，电脑声音超前的部分留到下一次、落后的补静音，超前超过 1 秒的丢掉，相加后截到 ±1；暂定发言人只在一边能量是另一边 4 倍以上时给出，差不多、全静音、只有一路时不给，标签都含「暂定」。到了间隔且新说了至少 120 字才更新，间隔内或新字不够不更新；材料只带最新约 8000 字和上一次的要点；只取「- 」等开头的行，最多 6 条，「还没有要点」不算。录完的纪要不读要点：同一条录音，开着边录边总结且舞台上有实时字幕和要点时，与关掉时经正式路径（`BeanStore.summaryInput` 加 `Analyzer.finalPrompt`，`process` 与 `Analyzer.analyze` 走的同一入口）拼出的系统提示词和用户消息逐字节一致，里面有录音自己的文字稿和标记句，没有舞台文字、要点和要点提示词；标记句只从录音自己的文字稿取。真机：Mac 用麦克风录 10 分钟，舞台上一句一句出字、时间与录音对得上（暂停一段再继续也对得上）；Mac 只录电脑声音放 10 分钟视频、用麦克风加电脑声音开 10 分钟线上会议，同样一句一句出字、时间对得上，戴耳机时自己说的标「我（暂定）」、对方的标「对方（暂定）」，外放时可以不标但不能大面积标反；Mac 连录音卡实时出字录 10 分钟，舞台上的要点每 3 分钟左右更新；断网时录音照常、要点停在上一次；录完的纪要与关掉开关时一样 |
| T-M4-26 | X35 小组件快照（`WidgetFeedTests`、`WidgetFeedPlanTests`） | 只留最新 3 条且不含最近删除；锁打开时快照里没有录音名称，小组件显示时间；卡连着时记电量和读到的时间，同一读数不改快照（不白刷新），卡离开时记离开的时间并留住电量，第二天显示「昨天读到」；换了一张卡不沿用上一张的电量；快照往返，内容没变不重写，别的格式读成没有；`wenjian://record`、`wenjian://recording/<id>`、`wenjian://todos` 三种链接。静态检查：`WidgetFeed` 只引用 Foundation。真机：主屏小号、中号和两个锁屏小组件能添加；连卡、断卡、录完一条、勾掉待办后小组件跟着变；点录音打开那条、点待办数打开总览、点录音键开始录音；打开面容 ID 锁后小组件不显示名称 |

实现：T-M4-21 是 `PhoneRecorderTests` `failureWhenNotRecordingChangesNothing`；录音中失败的那一半要麦克风，只能真机验证。T-M4-20 是 `PhoneRecorderTests` `startNeedsRoom`、`lowSpaceOnlyMattersWhileRecording`；每 10 秒的检查和自动保存只能真机验证。T-M4-19 是 `PhoneRecorderTests` `marksAreKeptThroughRecovery`，`AppDatabaseTests` `phoneMarksStayWithTheRecording`、`v15LibraryUpgradesToV16`。T-M4-17 是 `PhoneRecorderTests` `interruptionPausesAndSaysWhy`、`pausingByHandIsNotAnInterruption`，通话打断只能真机验证。T-M4-18 是 `PhoneRecorderTests` `fileNameCarriesTheStartTime`、`cutOffRecordingIsStoredNextTime`、`unreadableLeftoverIsKeptAndNotRetried`、`emptyLeftoverIsRemoved`；`AVAudioRecorder` 被杀掉时留下的 CAF 是否真的可读，只能真机验证。T-M4-16 是 `TextImportTests`（4 个）、`PlayerTests` `textRecordingHasNoAudioToPlayOrExport`、`PolishAndLoopTests` `textOnlyRecordingHasNoAudio`、`HomeModelTests` `importsTextFilesAsRecordingsWithoutAudio`。T-M4-15 是 `WordGraderTests`（4 个）、`AppDatabaseTests` `wordListFollowsTheRecording`、`v14LibraryUpgradesToV15`，`PolishAndLoopTests` `listsWordsByLevel`。T-M4-14 是 `DOCXExportTests`（2 个）、`RecordingDetailModelTests` `exportsUnderTitle`。T-M4-13 是 `RewriterTests` `rewriteAndAnswerSendTheRightPrompts`、`PolishAndLoopTests` `explainsALine`。T-M4-11 是 `StreamTests`（6 个）、`RewriterTests` `rewriteAndAnswerSendTheRightPrompts`、`LibraryAskerTests` `answersWithItsCitationsAndSendsOnlySummaries`、`LibraryQuestionModelTests`、`PolishAndLoopTests` `rewriteOpensTheSheetAndFillsIt`。T-M4-12 是 `MindMapExportTests`、`PolishAndLoopTests` `exportsTheMindMap`。T-M4-10 是 `AppDatabaseTests` `tagsRenameMergeAndDeleteAcrossSummaries`、`v13LibraryUpgradesToV14`，`TagsModelTests`。T-M4-09 是 `HomeModelTests` `lastSeenFollowsEachPass`、`AppDatabaseTests` `markSyncedStampsTheCard`、`v12LibraryUpgradesToV13`。T-M4-08 是 `PDFExportTests`（2 个，只在 macOS 上跑）、`RecordingDetailModelTests` `exportsUnderTitle`。T-M4-06 是 `PolishAndLoopTests` `loopRangeAndSteps`、`loopsALine`（「暂停不停止循环」只在代码里，没有测试）。T-M4-07 是 `PlayerTests` `exportsWAV`。T-M4-05 是 `HomeModelTests` `sourceChipNarrowsTheList`、`subtitleNamesTheSourceOfNonCardRecordings`。T-M4-04 是 `RichTextTests`（2 个，只在 macOS 上跑：Linux 的 Foundation 没有 Markdown 解析）。T-M4-03 是 `LibraryAskerTests`（3 个）、`LibraryQuestionModelTests`。T-M4-01 是 `AppDatabaseTests` `foldersHoldRecordings`、`v7LibraryUpgradesToV8`；T-M4-02 是 `HomeModelTests` `folderChipNarrowsTheList`、`RecordingDetailModelTests` `movesBetweenFolders`。

#### 3.6.5 M5 先做的部分（Mac 版，ADR-011）

| 编号 | 用例 | 通过线 |
|---|---|---|
| T-M5-01 | Mac 窗口的录音列表与导入 | 开始时为空；导入一个 .md 和一个不是音频的 .mp3，提示「已导入 1 个，1 个无法识别」，列表出现一条，标题是文件名，副标题以「文字 · 导入」结尾；搜索词在文字稿里时只列出它，搜不到时为空，空白搜索回到全部；导入提示四种文案；iPhone 和 Mac 用同一套文字扩展名。实现：`LibraryBrowserModelTests`（2 个）。Mac 目标能编译由 CI 的「Build Mac app」一步保证；窗口本身（选中、播放、拖放导入）要在 Mac 上手动走一遍 |
| T-M5-02 | Mac 和 iPhone 选用转写方式的规则 | 什么都没设置时没有转写；有 AI 服务但没填转写模型时也没有（不上传音频）；填了转写模型（去掉首尾空白）时用这个服务，地址和密钥与纪要用的相同，会联网；打开本机转写时优先用本机，不联网。实现：`TranscriberChoiceTests`。转文字、生成纪要的按钮状态沿用 iPhone 详情页的模型和测试（`RecordingDetailModelTests`）；Mac 上的语音识别权限和实际转写要在 Mac 上手动试 |
| T-M5-03 | Mac 上「从链接导入」 | 和 iPhone 用同一个 `LinkImportModel`，判据同 T-M5-14（自动用例 `LinkImportModelTests` 覆盖）；Mac 上手动走一遍：小宇宙单集链接直接导入，导入后窗口关掉、选中新的一条、底部提示「已导入「标题」」，能播放、能转写；一个 RSS 地址列出单集，点一期下载；下载中点「取消」或按 Esc 先问「停止下载？」，选「停止下载」后录音库不多东西、从节目选的一期回到节目列表；粘贴视频网站链接提示暂不支持 |
| T-M5-04 | Mac「试转一句」的判定（#272） | 设置 › 模型 › 转写卡下方的「试转一句」：用系统语音合成固定的中文短句，交给单独的 `QwenASR()` 实例（不碰 `QwenASR.shared`）识别，去掉标点、符号和空白后与原句逐字相同才算通过；空结果、文字不符、没有 llama-server、填的位置是文件夹（macOS 把文件夹也算可执行，预检单独拦下并引导填程序本身）、没有模型、模型起不来或返回错误、合成失败、超时、取消都报失败并给出下一步；正在转写、录音、语音输入、下载模型或安装 llama.cpp 时不开始；试转中改了 llama-server 位置、开始下载或安装、开始录音或转写时，这次试转取消且不留结果；运行中再点不会多跑一次；取消和超时都会停掉自己的服务、删掉临时音频；不改引擎和任何设置，不写录音库；路径变了、离开再回到这一页后旧结论清掉，窗口回到前台时程序或模型文件变了也清掉。实现：`QwenSelfTestTests`（17 个，合成和识别都是替身，**通过不代表真实模型能用**）。真实一跑：`liveRunPasses`、`liveCancelStopsItsServer`、`liveSampleIsRecognized`，通过和取消两种情况都检查这次自己起的 llama-server 已经退出，默认关闭，CI 不跑；在装了 llama.cpp 和模型的 Mac 上用 `TEST_RUNNER_REVIVE_QWEN_SELF_TEST=1`（可加 `TEST_RUNNER_REVIVE_QWEN_SERVER`、`TEST_RUNNER_REVIVE_QWEN_SELF_TEST_AUDIO`、`TEST_RUNNER_REVIVE_QWEN_SELF_TEST_EXPECT`）跑 `xcodebuild test` 打开 |
| T-M5-05 | Mac 上手动试「试转一句」 | 在 Mac 上分别记录：有程序和模型时点一次，显示原句、识别结果、用时并报通过；中文和英文界面各看一遍；把 llama-server 位置填错、把模型文件挪走各试一次，立即报缺什么且不转圈；识别中点「取消」，按钮回到「再试一次」，`ps` 里没有多出的 llama-server（通过后也查一次），临时目录里没有 `revive-qwen-self-test-*`；一条录音正在转写时点，提示等做完再试，那条转写不受影响；试完后转写引擎选项不变。结果写明是真机实测，不和上一行的替身结果混在一起 |

### 3.7 M5 链接导入（X12，iPhone 部分，#72）

自动用例都不联网：页面、RSS 和 Apple 查询的回复是测试里手写的，下载用 `URLProtocol` 桩。编号 10～49 是自动用例，60 起是要真手机、真网络的检查（01～09 留给 Mac 版）。

| 编号 | 对象 | 判据 |
|---|---|---|
| T-M5-10 | 从分享文字里找链接 | 播客 App 分享的整段文字（含中文标点、尾随的句号括号）里取出第一个 http(s) 链接；没有链接、`ftp:` 不算；视频网站（B 站、YouTube、抖音等，含子域名）认出来，不发任何请求，提示「暂时不能导入视频网站的链接」 |
| T-M5-11 | 读 RSS、Atom、单集网页、Apple 播客 | RSS：节目名、每期标题（含 CDATA）、`<enclosure>` 的地址（相对地址补全）、大小、`itunes:duration` 三种写法、`pubDate`；图片附件和没有音频的条目丢掉；按日期从新到旧。Atom 读 `rel="enclosure"`。网页：`og:audio` 优先（`&amp;` 解码，空的 `<audio src="">` 不算），其次 `<audio>`、带音频类型的 `<source>`，视频的 `<source>` 不算；没有音频时跟着 `<link rel="alternate">` 去读 RSS。Apple 播客：链接里取节目编号、`i=` 单集编号和国家代码，查询只带这几个值；单集在查询结果里就直接导入，不在就退回节目的 RSS 让用户挑，节目链接列出查询结果 |
| T-M5-12 | 打不开、不让下载时的提示 | 401/402/403 是「要登录或付费」，404/410 是「页面不存在了」，其他状态带错误码；没联网和关了「无线数据」（`-1009`、`dataNotAllowed`）提示去哪里打开；页面里没有音频时说明能粘贴哪几种链接；音频地址就是文件时解析阶段不发请求；`http://` 的链接改用 `https://` 访问（App 不开 ATS 例外） |
| T-M5-13 | 下载 | 边收边写进文件，扩展名先看地址、再看 `Content-Type`；进度按 `Content-Length` 报、只增不减；收到网页（`text/*`）、401/403 时不存；超过上限立即停止并提示「超过 1 GB」；`Content-Length` 显示放不下（留 200 MB 余量）时不下载；取消后不留文件 |
| T-M5-14 | 「从链接导入」页 | 一期节目直接下载并存成来源为「导入」的录音，标题是这一期的标题，时间是导入时间，临时文件清掉；节目列出最多 100 期，选一期才下载；解析失败、下载的不是音频时显示原因，录音库里不多出任何东西；下载中取消回到空闲，不存录音；取消后马上换一个链接，取消的那次晚到的结果不改新的状态；列表里连点两期只下载第一期 |
| T-M5-60 | 真手机、真网络 | 小宇宙、Apple 播客的单集链接各导入一次（从这两个 App 里「分享 › 拷贝链接」再粘贴）；一个节目的 RSS 地址列出单集，选一期导入；导入的录音能播放到结尾、能本机转写；30 分钟以上的一期导入后时长正确 |
| T-M5-61 | 关掉「无线数据」 | 「设置 › 闻笺 › 无线数据」关掉后粘贴链接，提示去哪里打开，没有转圈不停；打开后同一个链接能导入 |
| T-M5-62 | 下载中离开 | 下载中点「取消」、下拉关闭不了（下载中不能拖动关闭）；切到后台再回来，下载继续或给出失败原因，不留下半截录音 |

实现：T-M5-10 是 `LinkTextTests`（6 个）和 `LinkResolverTests` `failuresReadAsAdvice` 里的视频网站一项。T-M5-11 是 `FeedParserTests`（4 个）、`PageScannerTests`（5 个）、`ApplePodcastsTests`（3 个）、`LinkResolverTests` 的前 9 个。T-M5-12 是 `LinkResolverTests` `failuresReadAsAdvice`、`everyErrorHasText`。T-M5-13 是 `EpisodeDownloaderTests`（6 个）。以上 35 个在 `LinkImportTests`，只用 Foundation，Linux 上也能跑。T-M5-14 是 `LinkImportModelTests`（6 个，要 `AudioImporter`，只在 macOS 上跑）。2026-11-21 另用同一个模块对真实的小宇宙单集页、Apple 播客的节目和单集链接、一个 RSS 地址各解析了一次，结果都对（不是自动用例，没有入库）。

### 3.7b M5 Mac 连卡：只复制，不绑卡（X13，#165）

Mac 不绑卡、不删卡上的文件、不遥控录音，只把录音复制过来（`SyncEngine.Options.downloadsOnly`、`CardCopyModel`）。连卡入口目前只在 DEBUG 构建里（#167 做完授权前）。真卡的做法见 `device-todo.md`「Mac 连卡」。

| 编号 | 对象 | 判据 |
|---|---|---|
| T-M5-50 📜 | 不绑定也能复制 | 卡绑在 iPhone 上，Mac 断开所有网络后复制：协议日志里没有 `0xA0`、`0xA2`、`0x91` 和禁发命令字；Mac 上的录音能播放、导出，和 iPhone 上同一条的校验和一致；之后 iPhone 不用重新配对 |
| T-M5-51 | 同时只连一台？ | iPhone 连着卡时：没记住这张卡的 Mac 能否扫描到、点「连接」能否连上；记住了的 Mac 在 iPhone 断开后是否自动连上。结论写进 `PROTOCOL.md` |
| T-M5-52 📜 | Mac 上的同步速度 | 按 T-M1-53 的判据算速度，和 iPhone 的结果对照（#42） |
| T-M5-53 | 从没设过密钥的卡 | Mac 直接连、同步；能列出和下载就在 `PROTOCOL.md` §8 补记这一半，删除仍待验证 |

自动用例：`SyncEngineTests` `downloadsOnlyCopiesACardBondedElsewhereAndNeverDeletes`、`creatingAnEngineLeavesAnImportInProgressAlone`；`CardCopyTests`（4 个：复制绑在别处的卡且不改绑定、复制没配对过的卡、取消连接不复制、记住的卡再次出现即连）；`AppDatabaseTests` `importedAudioIsNewToLaunchRecovery`、`macRecoveryKeepsOrphans`。

### 3.8 M5 接入 AI 助手（X19，#72）

自动用例在临时文件夹里的录音库上跑，不启动任何助手。编号接着 §3.7：20～49 自动，70 起要真的 Mac 和助手。

| 编号 | 对象 | 判据 |
|---|---|---|
| T-M5-20 | 读 | 搜索按标题、文字稿、纪要找，所有词都要出现，最新的在前，「最近删除」里的不出现；取一条按 8 位或完整编号，未知、太短、重复、已删除的编号给出原因；Markdown 里有时间、时长、来源、标签、人物、摘要、要点、待办（打勾的是 `[x]`）、大纲、金句、带时间的文字稿（文字录音不带时间），可以不要文字稿；待办只列没打勾的，按录音分组；概况的条数不含「最近删除」 |
| T-M5-21 | 写 | 存入文字成为没有音频的一条，空文字拒绝；存入音频按「文件」导入转换，来源「导入」、标题默认用文件名、时间是存入时间，文件不存在或转换不了给出原因；只读时两项都拒绝，库里不多东西 |
| T-M5-22 | 打开录音库 | 文件夹里没有录音库时不新建、给出提示；能打开另一个进程建的库；库被更新的版本迁移过时能读、标为只读 |
| T-M5-23 | MCP 协议 | 每条回复一行；`initialize` 回应客户端要的版本（认识的），不认识时给最新的；通知不回；`ping`；`tools/list` 按能否写入、有没有音频转换列出工具，每个有 `inputSchema`；`tools/call` 返回文字，工具出错时 `isError` 为真而不是协议错误；解析错误 -32700、未知方法 -32601、参数错误或未知工具 -32602、不是请求 -32600 |
| T-M5-70 | 真实助手 | 一台装了闻笺 Mac 版的 Mac 上，Claude 桌面版按 `assistant-tools.md` §3 配好后：问「有哪些没完成的待办」列出的和闻笺「总览」一致；按关键词找到一条并总结；让它存一段文字，重开闻笺后能看到；`--read-only` 时它说不能存 |

实现：T-M5-20 是 `LibraryToolsTests` 的 `searchSkipsTheTrashAndShowsShortIds`、`getRendersSummaryTodosAndTimedTranscript`、`idsMustBeKnownUniqueAndNotTrashed`、`todosAreOpenOnesByRecording`、`overviewCountsWhatTheListShows`、`formatting`。T-M5-21 是 `addingTextAndAudio`、`readOnlyRefusesWrites`。T-M5-22 是 `ExistingLibraryTests`（2 个）。T-M5-23 是 `MCPServerTests`（4 个）。共 14 个，只依赖 Library，Linux 上也跑（`scripts/linux-test.sh`）。2026-11-22 另在 Linux 上对编译出的 `revive` 做过一次端到端：找不到录音库时退出码 1；`add-text`（文件和标准输入）、`overview`、`search`；`mcp` 用管道走完 `initialize`、`tools/list`、`tools/call`。

### 3.9 M2 术语与人名纠错（X23，ADR-015，计划中）

样本里的人名一律编造；真实录音和真实词库的评测按 `asr-evaluation.md` §8，不入库。

| 编号 | 对象 | 判据 |
|---|---|---|
| T-M2-53 | 词库与迁移（`Glossary`、`Library`） | 升级后 `correction` 的每一行都成为一个 `glossary_alias`：`source = legacy`、`force_replace = true`，挂在 `canonical = right` 的词条下，错写和标准写法按原样保存（大小写、全半角、长度都不变）；**同一组旧数据、同一组输入文字，迁移前用 `Correction.apply`、迁移后用新词库，替换结果逐字相同**（含一个错写包含另一个错写、一样长的情况）；mac-beanpod 的 `vocabulary` 同样逐字相同，顺序照列表原来的顺序；旧文字稿不变。新改一句学到的错写 `force_replace = false`，挂到已有的旧词条下时，旧错写照旧强制替换、新错写不替换，只进热词和候选；同一个错写只属于一个词条；只差大小写的标准写法不自动合并；一条开着强制替换的旧错写（例：「汇款→回款」），因为用户改一句改指了另一个标准写法（「汇款→会款」）后，它的 `force_replace` 是关着的、`source = learned`，下一次转写不把「汇款」自动替换成任何写法；同一条旧错写在设置里显式改指另一个标准写法时，`force_replace` 保持开着；撤销同一个错写的自动改动 2 次后它的 `force_replace` 关掉；mac-beanpod 迁移后 UserDefaults 的 `vocabulary` 键还在，清空新词库后重启不会把旧词迁回来（文件读不了被挪走、没写出新文件时也不会），`glossary.json` 读写往返不丢字段（含前导 `\u0000`、预组与组合附加符的错写），读不了时原文件改名留着，写盘失败或文件不可写时改动被拒绝、记词结果报失败，设置里改指已有错写时表单的「自动替换」不覆盖它原来的开关，「应该是」为空时不记进词库（`mac-beanpod/AppTests/GlossaryFileTests.swift`） |
| T-M2-54 | 离线召回（Swift 与 Python 同一组样本） | §8.1 合成集上：同音、模糊音、英文近音和错写的候选都能召回，每一条识别错了的用例都有候选；反例在**没有强制错写**的词库下不被改（旧词库的强制错写照旧替换，由 T-M2-53 管，不算进这一条）。离线召回只出候选、不改字，反例可以出候选：「供电局」里的「供电」、「cloud computing」里的「cloud」和真名「李斌」只看字面分不出来，交给 AI 裁决或人核对（ADR-015 第 3、8 条）；Swift 和 Python 的候选列表逐字一致；`Glossary` 模块不联网、不 import `Assistant` 和 `Account`（`check-m1-rules.sh`） |
| T-M2-55 | 转写期热词 | 本机识别的请求带 `contextualStrings`；OpenAI 兼容接口的请求带 `prompt`，长度按上限截断，服务回 4xx 拒收时去掉 `prompt` 重试一次；MiMo 不带；只取 `asr_hint = true` 的词条；没有词库时请求与现在完全一样 |
| T-M2-56 | AI 裁决（`TermCorrector`） | 只发命中候选的句子和上下文，不发整篇、不发音频；只有未核对人名、没有任何候选时不发请求，那些名字直接成为 `unverified_name`；补丁的 `start` 位置上的文字不是 `original` 的丢掉；同一句里有两处同样的词（例：「李斌说要找李斌对一下」，只有第一处是听错）时，只改 `start` 指的那一处，另一处不变；只有高置信、且建议的是已确认词条的才自动改，其余进 `review_flag`；从旧纠错词库迁来、没确认过的词条只出建议；同一位置的两个建议在 Swift 里相等（`Kilo` 与开尔文符号的 `Kilo`）但按原样不同时两条都丢掉、不崩溃；同一份回复两端读出同样的补丁（`start: 0.0` 不算整数，有重复键的回复整个不读，`term-correct-cases.json` 的 `parse` 样本）；未入库的名字不被改写；回复解析不了时不改任何字；设置里关掉自动跑后只有手动「检查术语」会发请求；提示词与后端逐字一致。实现：`AssistantTests` 的 `TermCorrectorTests`（含逐条跑后端写的 `Fixtures/prompts/term-correct-cases.json`）和 `PromptFixtureTests.termCorrectionMatches`、`GlossaryTests` 的 `ConfirmedTermTests`，Linux 上也跑；后端 `tests/test_term_correction.py`。`unverified_name`、`review_flag`、设置开关和手动入口留给接 `review_flag` 的那一步，到时补测 |
| T-M2-57 | 标黄与外发软关卡 | 纪要 `people` 里不在词库的名字成为 `unverified_name`，并标出它在文字稿里的位置；有 `open` 项时，分享、导出（Markdown、PDF、Word、导图、图片）、拷贝文字稿前弹出待核清单，「直接导出」照常导出，导出内容不带高亮标记；没有 `open` 项时不弹；每条的「听原声」从这处前 3 秒播到后 3 秒，录音开头和结尾处截到边界；没有音频的录音（`Recording.hasAudio` 为假），以及 `audio_ms` 为空的项（只出现在纪要里、文字稿里找不到的名字），不显示「听原声」，清单照常可用 |
| T-M2-59 | 术语评测工具（`client/term_eval.py`） | 判对错时保留符号和大小写（「C++」≠「C」，「Token」≠「token」）；错改对、对改错、错改错分别判对、错、错；改了一半的词算错；强制替换和 AI 自动改分开算，正确的强制替换冲淡不了 AI 的错改；任何一类改动不到 50 处，或参考里的私有名称不到 30 处，判「样本不足」；一处改动按它碰到的整个英文词和整个词库术语或名称判（「C」写给「C++」、「供应」写给「供应链」算错），不属于这个词的邻字本来就错时不连累它，标点改错和误删算错；编造的三种情况都计数，同一处只算一次，前面每一档都已经这样错的不算，改对后又改回去的算，后面的档改成词库术语的只算误替换，`raw` 把人名识别成术语算识别错；`score` 只把参考里标成 `[[名字]]` 的算名称；英文名字不在更长的英文词里命中，后跟句号仍命中；纪要 `people`（按导出的引号规则读，只反转义双引号）里没在这份参考标注过的名字、正文字段里文字稿没有的名字（按出现次数计，人工标成 `{{词}}` 的普通词不算，命中在 `--json --examples` 的 `summary_hits` 里列出）算编造，一份参考标过的名字在整批输出和纪要里都要找，并让最后一档不通过，JSON 不读 `tags`，Markdown 纪要不读「## 文字稿」，缺纪要报错；`score --gate` 要求四档齐全，最后一档没有门槛时以 1 退出；词包 JSON 和 CSV（带引号、逗号、竖线，一行一个错写）都能读，形状不对、列数和表头不符都报错，出错时报物理行号；合成集至少 50 条正例、50 条反例；旧纠错词库在合成集上不通过，理想输出通过 |
| T-M2-60 | 我的模板（X26，`SummaryTemplateTests`、`SummaryTemplatesTests`）；Mac `SummaryTemplatesMacTests` | 清理与上限（名称 16、适用场合 60、栏目 8 个各 20、补充要求 300、最多 50 个）；没有名称或栏目不能保存；同 id 替换；删除默认模板回到内置场景；文件读写一致，`format` 不对或 `version` 更新时拒绝；读不出来的文件不被覆盖；导出不带默认；导入按 id 合并、新的才替换、不能用的跳过；选了模板时提示词在原场景提示词后追加栏目和补充要求；自动判断时写了适用场合的模板以 t1、t2… 附上（最多 10 个），回复里的编号对应到模板的场景和 id；没有模板或已固定场景时提示词逐字不变；有默认模板时自动整理用它，没有时把候选交给模型。Mac：选模板的先后与 iPhone 相同（刚选的模板 > 手动定的场景 > 默认模板 > 候选），刚选的模板只用一次；提示词在 Mac 场景提示词后追加 iPhone 同一段模板规则或候选列表，没有模板或已定场景时逐字不变；回复的 t1 对应模板的场景和 id，未知编号算「其他」；10 个场景的代号和栏目与 iPhone 一致；模板文件存盘读回、导出不带默认、重复导入不重复、读不出来的文件不被覆盖。界面走查（Mac）：设置「模板」新建「周报」并设为默认，录一条后纪要按它的栏目分段；场景菜单「用「周报」重新整理」后栏目照模板；从 iPhone 导出的模板文件能导入 |
| T-M2-61 | 章节速览（X27，`ChapterMakerTests`、`ChapterRulesTests`、`AppDatabaseTests.chapterListFollowsTheRecording`、`MarkdownExportTests.chaptersBeforeTranscript`）；Mac `ChaptersMacTests` | 发出的只有编号的句子；长文字稿合并后编号仍对应原句；越界编号丢掉，乱序和重复整理好，超过 20 章截断，标题和摘要截断，第一章从第 0 句开始；没有章节或回复不是 JSON 时报错；`chapter_list` 读写一致、录音删除时跟着删；文字稿版本变了旧章节不算当前；Markdown 与 Word 导出在文字稿前带「章节」。Mac：章节落在各自那句的开始时间；文字稿的字改了旧章节不算当前、只润色不算改；存盘再读回不变；只有 10 分钟以上的录音自动分章；纪要导出正文带「章节」一节。界面走查（Mac）：一条 15 分钟的录音整理完自动出现「章节」卡片，点一章从那里播放；重新转写后卡片提示重新分章 |
| T-M2-65 | 录音笔记（I1，`RecordingNotesTests`、`SummarizerNotesTests`） | 手机录音中记的笔记在录音存好后出现在这条录音里，超过时长的不显示，按位置排序；空文字且没有照片不保存，文字去掉首尾空白；卡录音的笔记按卡文件找；删除后不显示，撤销后回来，30 天后连同照片彻底删除，之后撤销无效；录音彻底删除时笔记和照片一起删；纪要请求在文字稿后附「[时:分:秒] 内容」，没有笔记时与后端逐字相同。界面走查：卡录音和手机录音时拍照、从相册选、打字各记一条；回放时点笔记跳到对应位置；拒绝相机权限后仍能从相册选 |
| T-M2-66 | 片段分享与字幕（X29，`SubtitlesTests`、`PlayerTests.exportsAClip`；Mac `ClipShareTests`、`SubtitleExportTests`） | 片段从第一句开始到最后一句的下一句开始，最后一句到录音结尾，越界、倒序、没有时长时不给；片段文字每句「[时:分:秒] 文字」，有发言人时带「发言人 N：」；SRT 与期望逐字相同（序号、逗号毫秒、空句跳过），WebVTT 有 `WEBVTT` 头、点号毫秒、`<v 发言人 N>`，转义 `&` `<` `>`；字幕最长 10 秒、最短 0.8 秒；导出 500～1500 毫秒得到约 1 秒的 M4A。界面走查：长按一句分享这一段，选到后面几句，音频在微信里能播且只有这一段；图片和拷贝在有待核项时先出清单；SRT 导入剪映时间对得上。Mac 另测：文字按润色版或原文、用改过的发言人名，超过 60 句不给，导出的 M4A 只含选中的那一段，音频文件不在时报错；界面走查：右键一句，三个按钮各走一遍，页面关上后才出保存面板 |
| T-M2-64 | 实时活动与灵动岛（X25，`ActivityPlanTests`、`ShortcutPlanTests.controlCenterLinkStartsRecording`） | 录音中显示从开始算起的计时和「标重点」，暂停时显示已录秒数、不给标重点；录音优先于同步，同步优先于纪要，纪要优先于转文字；同步显示「第 n/m 条」，进度按 5% 一档；没事做时没有活动；结束后的最后一句按刚结束的事说，2 分钟内消失；`wenjian://record` 开始录音。界面走查：锁屏和灵动岛点「标重点」后录音里多一个重点；系统设置里关掉实时活动后 App 照常；飞行模式下照常更新；控制中心（iOS 18）加「开始录音」按钮能打开闻笺开始录音 |
| T-M2-63 | 快捷指令与 Siri（X24，`ShortcutPlanTests`） | 开始录音：卡已连接且空闲时卡录，未连接、连接中、蓝牙不可用时手机录，没有手机录音时说不能录；卡或手机已在录时只打开录音页，不重复开始；停止录音和标重点作用于正在录的那一个，没在录时提示；开始录音的提示说明用的是卡还是手机。界面走查：断网时开始、停止、标重点照常；「整理最新一条」打开最新一条，没有文字稿时先转写再生成纪要，需要确认时停在确认面板；「问我的录音」打开知识库并提问，没配 AI 服务时提示去设置；操作按钮能选「开始录音」 |
| T-M2-62 | 待办加到提醒事项和日历（X28，`TodoHandoffTests`）；Mac `TodoHandoffMacTests` | 日期按录音那天推算：「下周三下午三点」「这周一」「下下周日」「明晚」「今晚八点半」「明天中午1点」「后天 9点一刻」、带年和不带年的月日（已过一个月以上的算明年）、中文数字；只有时间没有日子、只有「几号」、不存在的日期都不算；待办的事项做标题，责任方与说明加来源进备注，带回到录音的链接；日程按待办、摘要、栏目的顺序，同一时间同一标题只留一个，有时间的默认一小时、没时间的为全天；`wenjian://recording/<id>` 只认这一种。界面走查：拒绝提醒事项权限后提示去设置；加入后在「提醒事项」里看到、点链接回到这条录音；日历编辑页取消不保存。Mac：一行写了几个日期时各出一条；日历文件里有时间的写 UTC、默认一小时，全天的结束日是最后一天的后一天；改过的标题和时间写进文件，挪开始时间时长不变，空标题或结束不晚于开始不能继续；逗号、分号、反斜杠、换行转义，每行不超过 75 字节；超过一小时的旧文件清掉；`check-m1-rules.sh` 拦住直接写日历。界面走查（Mac，只有一个日历和有多个日历各一遍）：编辑窗点「取消」，「日历」不打开；点「到「日历」里确认…」后在「日历」里取消，没有新日程；确认后日程的标题、时间、备注与编辑窗一致；全程不弹日历权限；拒绝提醒事项权限后提示去系统设置 |
| T-M2-67 | 发言人区分（X30，`SpeakerAlignerTests`、`AppDatabaseTests.speakersGoOnTheLinesOfTheSameVersion`、`SpeakerDiarizerTests`、`SpeakerLabelsTests`、`client/tests/test_diar_eval.py`） | 每句取时间重叠最多的声音，相等时取先出现的声音；没有重叠时取 1 秒内最近的一段，否则不标；编号按在文字稿里第一次说话的顺序，从 0 开始，没分到句子的声音不编号；原有的标签整体替换；有效语音不到 30 秒的标为待确认；发言占比取整后合计 100；没有发言人的句子存的 JSON 与以前逐字相同，旧数据照常读。评测工具：标签换名不影响得分；输出的分句和识别文字与参考不同时仍按字对齐；短句单独计；两人都落到同一标签算错并，多分一人只算人数误差；2～4 人的文件句级归属不到 90%、有错并或人数误差超过 1 时 `--gate` 以 1 退出；缺文件不通过。存储：发言人写到每句上，文字和版本号不变，恢复原文后发言人仍在；版本号对不上或句数不同时不写。本机分离：FluidAudio 的秒数换成毫秒，空的和颠倒的段丢掉；没有模型时报「模型缺失」且不下载任何东西（macOS 14 报不支持）。详情页：句上的发言人编号显示为「发言人 N」，发言占比按句子起点到下一句起点计、合计 100，不到 30 秒的发言人为待确认；没有发言人时三者都为空。界面走查：设置里下载模型（两个来源各一次）、删除模型；开着开关转写一条两人对话，文字稿换人处出现发言人和发言占比；关掉开关后手动点「区分发言人」。改名「其他录音里同一个人也改」（#223，`VoiceprintsTests.renameScopeNeedsAConfirmedIdentity`、`VoiceprintsTests.renameTypedNameOnlyWhereTicked`、`RecordingDetailModelTests` 的发言人用例）：已确认的说话人给出人名与另外已确认、自动认出的录音数，改名即改人名；自动认出、建议、没有名字的发言人只改这条；手动名字只列其他录音里完全同名、没有声纹、不在最近删除的发言人，不按编号；只改勾上的，写入时已改成别的名字的不动，这一个发言人已变时报「已变」且什么都不写，名字为空报「先填名字」；不再是那个人时改人名不生效。界面走查：两条录音都手动改成「客户」，在一条里改名，表单列出另一条且默认不勾，勾上后两条都改；确认过的说话人打开开关改名，另一条录音和说话人管理里一起改；没确认的发言人只出现输入框；断网时全部可用。合并发言人（#223，`VoiceprintsTests.mergeMovesLinesAndKeepsEverythingElse`、`VoiceprintsTests.mergeRefusesTwoPeople`、`VoiceprintsTests.mergeWritesNothingOnceChanged`、`VoiceprintNamesTests.mergeSpeakers`）：只把这条录音里那个发言人的句子（含恢复原文用的句子）改成另一个编号，文字、时间、`generation` 不变；名字按确认过的说话人 > 手动名字 > 自动认出 > 建议取，同名的手动名字并入确认过的说话人；两个不同的声纹（确认或自动认出）或两个不同的人工名字报「不同的人」，建议不算；声纹、样本、其他录音不变；算好后两人的名字或文字稿的发言人变了（含同版本重新区分）时报「已变」且什么都不写，同一份计划不能用两次；合并掉的编号不进发言占比。界面走查：三人的录音把「发言人 2」合并到「发言人 1」，确认框写明句数和合并后的名字，取消不变，合并后文字稿和发言占比只剩两人；两人分别手动改成「客户」「王总」后合并被拒；断网时可用。闻笺账号路径（#223，`AIPathTests` 的账号用例、`VoiceprintsTests.newTranscriptDropsTheOldSpeakerNames`）：服务器每句的 `speaker` 标签不论叫什么，按时间上第一次出现编号为 0、1…，空白和空标签算没有，没有标签的句子不标；服务器上的名字不带回；存入新文字稿后旧的发言人名字清空，第一次存时不动。Mac（`SpeakerRelabelTests`）：开关关、系统不支持、没有模型、不到两句时不跑；已标过发言人或有名字时不跑；只写每句的编号和「说话人 N」，原文、润色版和文字稿不变；分离期间句子起点变了、被标记或改名时不写；只听出一个人或没有时不写。Mac 走查：开关开、模型在本机时录一条两人对话，纪要整理好后文字稿出现说话人；没有模型时录音、转写、纪要照常，日志有「区分发言人跳过」 | 单元 |
| T-M2-68 | 声纹认人（X38，`VoiceprintsTests`、`VoiceprintMatcherTests`、`SpeakerDiarizerTests.spansOfOneSpeaker`、`SpeakerAlignerTests`、`VoiceprintNamesTests`、`VoiceReadingTests`、`SpeakerDiarizerTests.scoreLinesForTheEvaluation`、`client/tests/test_voiceprint_eval.py`） | 评测日志行只有短编号、时长和相似度；Python 的判定与 App 相同（最接近的一对先定、一人一个发言人、领先不够或不到 30 秒只给建议），同一录音再跑一次替换旧行，扫阈值给出门槛内最低的自动阈值，`--gate` 超过认错率时以 1 退出。朗读录入没有模型时提示下载且不录音。详情页：自动认出的显示名字，建议不显示名字，「不是」「认错了」回到「发言人 N」，「是 X」后显示名字，改名后不再算声纹匹配，选人后为已确认，发言占比用名字；说话人管理：没同意不能加他人，「我」只能一个，改名为空报「先填名字」，单删、全删。他人声纹不勾同意不能建，名字为空不能建，「我」只能有一个且排第一；样本的向量、时间段、来源存取不变，每人每模型最多 5 份，超出时删同来源最旧的；改人名时各录音里对上他的发言人一起改；删人时建议删掉、已认出的保留名字改为手填、样本全删；「全部删除」后两张声纹表为空；确认把建议变为已确认，「不是」去掉自动认出和建议、不动已确认；手填名字、选人、清空名字。匹配：三档（≥ 0.70 自动、≥ 0.50 建议、更低不标），一人只对一个发言人且最接近的一对先定，两人太接近只给建议，取每人最接近的样本，不到 30 秒或「只问不自动标」时最多建议，不同长度的向量不比较。「保存为说话人」取该发言人的全部句子并把相连的句子合并。界面走查（第二片）：朗读 30 秒建「我」；在一条录音里把发言人存为新的人，另一条录音里自动认出；中等把握出现「可能是 X？」；删除后旧文字稿里名字还在；断网时全部可用 | 单元 |
| T-M2-58 | 核对与写回 | 选定的写法只替换这一项 `location` 指向的那一处；同一条录音里同样文字的其他位置逐个列出，默认只勾同样在待核对的那几处，没勾的不变（例：文字稿第 3 句的「李斌」是被标出的听错，第 9 句的「李斌」是真名，只改第 3 句）；那处文字已经变了时这一项作废、不改任何字；重新转写、润色或恢复原文之后（`generation` 变了），即使同一位置碰巧是同样的字，这一项也作废、不改；不重新生成纪要；「原词无误」把项标为 `kept`，以后同一处不再标；默认写进个人词库（人名为 `person`）；词包导入导出 JSON 和 CSV 往返不丢字段，导入是合并、不覆盖本机开关；CSV 含逗号、引号、`|` 的标准词和错写往返不变，同一标准词的多行合并成一个词条；迁移来的超过 40 字的旧错写，导出后导入到一个空词库能原样还原；导入的错写在本机已指向别的标准写法时，本机的不变（开关也不变），导入后列出这条冲突；格式不对的词包给出第几行出错 |

## 4. 真机测试方法与证据

每次真机测试在 `evidence/<编号>/` 下留一份 README，写明：

| 项 | 内容 |
|---|---|
| 环境 | 手机型号、iOS 版本、App 构建号或提交号、卡的固件版本、电量与是否在充电 |
| 设备 | `sn` 只写 SHA-256 前 8 位；`btaddr` 只留后两段；不写 bondId（ADR-006） |
| 命令或步骤 | 能让别人照着复现 |
| 原始结果 | 日志、校验值；录音音频不入库，只记 sha256 |
| 判据 | 预先写好的通过线 |
| 结论 | 通过 / 不通过 / 部分通过，并写明适用范围（例如「仅 v1.50」） |

真机测试会改变卡的状态（配对、删除文件）。测试前先用 `client/dnote.py pull` 把卡上录音备份到本地。

## 5. 多卡样本

- 目前只有 1 张卡（固件 v1.50）。#8 要求在 **TestFlight 外部测试前**补齐至少 3 张卡（#8 决定；2026-11-11 改为外部测试前，内部测试构建已先上传，#58）。
- 卡的来源：向首批 TestFlight 用户征集，或另行购买。
- 每张卡跑 T-M1-55；固件版本不同时，额外跑 T-M1-10 和 T-M1-20 的真机版本。
- 发版后的补充：App 记录连接过的固件版本（只记版本号，不记 sn），意见反馈时附带，用来发现未验证的版本。

## 6. M2～M4 方法

| 里程碑 | 主要验证 | 方法 |
|---|---|---|
| M2 | §7.1 第 2 条：5 分钟多人对话自动出现带说话人的转写和总结 | 端到端，用真卡录音 |
| M2 | §7.1 第 5 条：关停后端后，离线功能不受影响；恢复后排队任务自动补做 | 端到端，在测试环境停掉后端 |
| M2 | 账号：注册、登录、找回、注销；注销后数据全部删除 | 后端集成测试（`pytest` + 真实 PostgreSQL）+ 端到端 |
| M2 | 后端第一片的自动用例（2026-11-22，`backend/tests/`，30 个，CI 为 `backend-ci`） | 见下表 |
| M2 | 转写与总结质量 | #12 前置任务：≥ 30 分钟、≥ 3 人的测试集，人工校对参考文本；字错率和说话人区分先测基线，再在门禁定门槛；总结按统一评分表打分 |
| M2 | 接口契约 | 由 FastAPI 生成 OpenAPI 文档，App 侧用它做契约测试 |
| M2 | X11 用户自配服务（ADR-009）：同一段录音走自配服务和走后端，结果的结构一致；填错地址或密钥时提示清楚；不配置也不登录时，设备功能和本机转写照常 | App 侧对 OpenAI 兼容接口的模拟服务做集成测试（不联网）；端到端用一家真实服务商；提示词两条路径共用一份，用同一组样本比对输出结构 |
| M3 | §7.1 第 3 条：实时录音 1 分钟，App 上持续出现文字 | 端到端；首字延迟和文字滞后先测基线（#13 前置任务） |
| M3 | WiFi 快传 | 真机：sha256 与蓝牙下载一致；吞吐 ≥ 蓝牙基线 2 倍；首次加入热点的引导 |
| M4 | §7.1 第 4 条：另一台 iPhone 登录同一账号，录音、转写、总结、笔记、设备全部恢复 | 端到端，两台手机 |
| M4 | 同步冲突 | 后端集成测试：两端同时修改同一记录，以较新的为准，冲突日志有记录 |
| M4 | §7.1 六条全部回归 | 按本文件全部真机与端到端用例 |

### 6.1 M2 后端第一片：账号、设备登记、意见反馈

测试连真实 PostgreSQL（CI 用服务容器），时钟可拨，验证码发到内存里。

| 编号 | 对象 | 判据 |
|---|---|---|
| T-M2-20 | 手机号验证码登录 | 号码按「+86」规范化，只收大陆手机号；第一次登录建号，再登录是同一个账号；验证码只能用一次、10 分钟过期 |
| T-M2-21 | 验证码防滥用 | 同一目标 60 秒内不重发（`429 code_too_frequent`，可重试），24 小时最多 10 条；连错 5 次后连对的也不收（错的次数在请求失败时也记下）；短信发送失败时不留下验证码（`502 code_send_failed`） |
| T-M2-22 | 邮箱注册与密码登录 | 邮箱不分大小写；没验证前重新注册会换密码、再发验证码；没验证时密码对也不能登录（`403 email_not_verified`）；邮箱不存在和密码错回一样的结果；已验证的邮箱不能再注册（`409`）；密码少于 8 位、邮箱格式不对返回 `422 invalid_request` |
| T-M2-23 | 找回密码 | 邮箱有没有注册都回同样的 `202`，只给注册过的发邮件；重置后旧的登录全部失效，新密码能登录、旧密码不能 |
| T-M2-24 | 刷新令牌 | 每次刷新换新；作废的令牌再出现，整条登录链吊销（`401 refresh_reused`），别的登录不受影响；带同一个 `Idempotency-Key` 重试拿到同一对令牌、不算盗用；30 天过期；退出后不能再刷新 |
| T-M2-25 | access token | 15 分钟过期（`401 token_expired`，可重试），刷新后可用；没带、伪造的令牌分别是 `unauthorized`、`invalid_token` |
| T-M2-26 | 修改密码 | 当前密码不对 `401`；改完后其他登录全部失效，返回的新令牌可用；手机号账号没有密码可改（`password_not_set`） |
| T-M2-27 | 注销 | `DELETE /me` 后这个账号的设备、反馈、令牌全部删除，别的账号不受影响；旧 access token 失效 |
| T-M2-30 | 设备登记 | 上传后取回的 `sn_hash`、`bond_id` 和上传的一致；数据库里既没有 `sn_hash` 也没有绑定码的明文，查找用的键也不等于 `sn_hash`；同一张卡在两个账号下各存各的；格式不对返回 `422`，删不存在的返回 `404 device_not_found`；密文换到别的账号下打不开 |
| T-M2-31 | 意见反馈 | 登录后能提交；空内容 `422`；没登录 `401` |
| T-M2-32 | 通用约定 | 错误都是 `{"error": {"code", "message", "retryable"}}`；`Idempotency-Key` 重复时返回第一次的结果并带 `Idempotent-Replayed`，换了内容 `422`，按用户区分（换了 access token 仍算同一个人），24 小时后失效，键过长 `400`；保存的响应是加密的；生产环境没有真实短信和邮件发送、没有真实对象存储时拒绝启动；密钥太短拒绝启动；迁移与模型一致，能降级再升级 |
| T-M2-33 | 录音上传（§7.2） | 按 8 MiB（测试里 1 KiB）分片，每片一个预签名地址，传完后合并，下载回来的字节和 SHA-256 一致，文件名用标题加扩展名；只传了一部分时完成返回 `409 upload_incomplete`，续传接口标出已传的分片和 ETag，补传后能完成；ETag 不对 `409 upload_mismatch`；分片大小不对不合并；完成两次不报错；存储忘了这次上传时 `409 upload_expired`，再取地址从头开始；没有音频的录音不上传（`409 no_audio`、`409 audio_not_uploaded`）；音频过大 `413`，来源、时间没有时区、时长为负、哈希格式、类型不是 `audio/*` 返回 `422` |
| T-M2-34 | 去重与归属 | 同一账号同一 `audio_sha256` 只建一条：传完前再提交返回同一条和同一次上传，传完后返回不带上传地址的同一条，元数据不被覆盖；另一个账号同样的音频各建各的；别人的录音读不到、删不了（`404 recording_not_found`）；登记过的卡在录音上显示 `device_sn_hash`，没登记的为空，卡删掉后变空；列表按开始时间从新到旧分页，游标不对 `422`；带 `Idempotency-Key` 重复建没有音频的录音只建一条 |
| T-M2-35 | 删除与清理 | 删除后读不到、存储里的音频没了、留下墓碑（`deleted_at`、版本加 1），同样的音频能再传成新的一条；传到一半删除，已传的分片删掉，之后再传分片 `404`；注销后这个账号的音频和未完成的分片全部删掉，别的账号的不动；存储不可用时删除仍成功，待删记录留下（次数、错误），恢复后 `drain_deletions` 删掉；存储不可用时开始上传 `502 storage_unavailable`（可重试）且不留下录音；7 天没传完的上传作废，再取地址换新键从头传；`/dev-storage` 的地址改了分片号、改了路径、过期都是 `403`，分片超过大小 `413` |
| T-M2-36 | 转写任务（F1） | 音频传完才能转写（`409 audio_not_uploaded`）；新建返回 `202 queued`，已有排队或进行中的返回同一个（200），完成后再转写是新任务；工作进程执行后 `succeeded`、尝试 1 次；引擎拿到的地址能下载到这条录音的音频，语言和说话人参数照传；文字稿的分句、说话人、引擎名正确；记一条 `asr_seconds`（按秒向上取整）；别人的录音、任务、文字稿都是 `404`；语言格式不对 `422`；替身引擎的文字稿写明是替身；生产环境没有真引擎拒绝启动 |
| T-M2-37 | 任务队列（§7.4，ADR-013） | 可重试的失败回到 `queued` 并带上错误，分别等 30、60、120 秒才再执行，第 4 次仍失败就 `failed`；中间一次成功则错误清空；不可重试的失败直接 `failed`；意外异常按 `internal` 可重试处理；拿了任务的进程消失，15 分钟后别的进程接手，迟到的那个写不进结果（`LostLease`）；连续 4 次都消失则 `failed worker_lost`；删除录音时排队的和进行中的任务都是 `failed recording_deleted`，进行中的结果不写入；工作进程循环能跑完排队的任务并在收到停止后退出 |
| T-M2-38 | 说话人命名与注销 | 只能给文字稿里出现的标签起名（`422 unknown_speaker`），名字去掉首尾空白，最多 32 字（`422 speaker_name_too_long`），空名删除；重新转写后名字清空；注销后任务、文字稿删除，用量记录保留但不再指向用户 |
| T-M2-39 | 一份提示词（ADR-009） | App 的 `Summarizer` 和后端的 `summaries.py` 生成的提示词与 `Fixtures/prompts` 的 8 个样本逐字一致：自动判断场景、指定会议、带职业的系统提示词，第 2 段的分段提示词，分段笔记的拼法，65 分钟录音的用户消息，换角度起标题的提示词和用户消息；样本目录里没有多余的文件；改动样本里一个字，后端测试失败 |
| T-M2-40 | 后端读纪要回复 | 与 App 的 `SummaryParsingTests` 同样的用例：正常回复、包在说明文字和 `<think>` 里的 JSON、大纲最多 8 个话题各 6 条、金句最多 5 句去引号、没有摘要或不是 JSON 报错、场景按代号或中文名读、未知的算 other、用户选的场景优先、标题 30 字、标签 6 个去 #、人名 12 个；分段与 App 一致；时长读法一致 |
| T-M2-41 | 生成纪要任务 | 有文字稿才能生成（`409 no_transcript`），未知模板 `422 unknown_template`；请求的系统提示词是所选场景加职业的那一份，用户消息是录音时长加文字稿；超过 9000 字时先按 6000 字分段压缩，再用分段笔记生成；结果的栏目、标签和模型名正确；再生成保留旧的，新的在前；`llm_tokens` 按所有请求合计；回复读不出来时重试，模型拒绝（不可重试）时直接失败；排队中再提交返回同一个任务；别人的录音 `404`；`GET /templates` 是 10 种场景且要登录；替身模型能跑通整条流程；注销后纪要删除、用量保留；生产环境没有真模型拒绝启动 |
| T-M2-42 | 用量（X2） | 自然月从北京时间 0 点开始（UTC 前一天 16:00）；`GET /me/usage` 没有用量时都是 0、额度为空；排队的转写计入预占，完成后转为已用（按秒向上取整），纪要记 token；下个月从 0 开始；没登录 `401`；生产环境没设两项额度拒绝启动 |
| T-M2-43 | 额度与限流 | 已用 + 预占 + 这一条超过转写额度时 `429 quota_exceeded`（不可重试，提示下个月 1 日恢复），已在排队的再提交不重复计算，别的账号不受影响，下个月恢复；失败的转写把预占退回；纪要 token 用完后 `429 quota_exceeded`；同时排队和进行中的任务到上限时 `429 too_many_tasks`（可重试），完成一个后可以再提交；额度只够一条时两个并发请求只有一个成功（去掉用户行锁后这个测试失败） |
| T-M2-44 | 换角度重起标题（G1） | 标题解析与 App 的 `readsANewTitle` 一致（JSON 的 title、单行文字、去引号和空白、最多 30 字、空标题报错），坏 JSON 取第一行；内容超过 9000 字截断；没有纪要时用文字稿，有纪要时用最新一份的标题和摘要；不给当前标题时用录音存的标题；结果在任务的 `result` 里，录音标题不变；没有文字稿和纪要 `409 no_content`；排队中再提交返回同一个；别人的录音 `404`；读不出标题重试，模型拒绝直接失败；计入 `llm_tokens`，用完后 `429 quota_exceeded`；删除录音后排队的任务 `failed recording_deleted` |
| T-M2-45 | App 的账号客户端（K1） | 每个接口的方法、路径、请求体、`Authorization`、`Idempotency-Key` 与后端一致；服务器的错误结构原样转成提示，没网（含关了「无线数据」）用 §7.3a 那一句，其他连接错误「连不上闻笺的服务器」，回答格式不对报错；登录后钥匙串只存刷新令牌和账号，不存访问令牌；重启后先换新访问令牌再调用；访问令牌到期前 60 秒内先换新；服务器说 `token_expired` 时换新一次再重试；同时的多个请求只换新一次；换新的回答丢了，下次用同一个 `Idempotency-Key` 重发；`refresh_reused`、`refresh_invalid`、`invalid_token` 时忘掉登录；没网也能退出（本机忘掉）；改密码后存新令牌，注销后本机忘掉 |
| T-M2-46 | 账号页（P17） | 手机号可带 +86、空格、横线，只收 1[3-9] 开头的 11 位；邮箱两边的空格忽略、中间不能有空格；发出验证码后按服务器给的秒数倒数，倒数完才能重发；验证码必须是发给当前号码的；手机号登录成功后表单清空、Toast「已登录」；验证码不对时提示原文、表单保留；邮箱注册 → 验证 → 登录；没验证的邮箱登录时自动重发验证码并进入验证；忘记密码 → 重设 → 回到登录；打开页面时先显示存着的账号，没网时保持、令牌被吊销时显示未登录、没登录过不发请求；退出、注销后显示未登录并清空本机登录；改密码少于 8 位不发请求、当前密码不对提示原文 |
| T-M2-48 | 意见反馈（P19）与可重试错误的幂等 | App：空白或超过 5000 字不发请求；请求体是内容（去掉两边空白）和版本号，带访问令牌和 `Idempotency-Key`；没收到回答时文字保留，再发同一段文字用同一个键；收到任何回答或改了内容后换新键；成功后清空并 Toast；访问令牌过期时换新后用同一个键重发。后端：可重试的错误（`401 token_expired` 等）不按键保存，换新令牌后同一个键的请求真正执行、只存一条；不可重试的错误（如 `422`）照旧按键重放 |
| T-M2-49 | 用闻笺账号转写的客户端（`Account`，替身服务器） | 建录音的请求体（来源、带时区的开始时间、时长、标题、音频的 SHA-256、大小、类型）和 `Idempotency-Key`；服务器已有的分片不再上传，其余分片 PUT 到签名地址、不带令牌，完成时按序号列出全部分片和 ETag；服务器已有同一段音频时只发一个请求；上传失效（`upload_expired` 等）时重新取地址补传一次；音频大小和声明的不符时不发请求；转写请求带语言和区分说话人；轮询间隔 2 s、3 s、4.5 s……最长 30 s；任务失败报服务器给的原因；`quota_exceeded` 原样提示；文字稿的时间和说话人原样读出；纪要请求带场景（不指定时不带这个字段）和职业，纪要的各栏目、待办、标签、人物、大纲、金句原样读出；重起标题带当前标题，新标题从完成的任务的 `result.title` 读出；模板列表和本月用量（无上限时为空）原样读出 |
| T-M2-50 | App 上传自己的文字稿（`PUT /recordings/{id}/transcript`） | 没有音频的录音也能放文字稿；按时间排序存下，`asr_provider` 为 `app:<engine>`，说话人名称清空；再放一次就替换；不记转写用量；结束早于开始 `422 invalid_segment`，空的、`engine` 格式不对 `422`；别人的录音 `404`；服务器转写排队或进行中时 `409 transcription_running`，完成后可以放；放了文字稿的录音（没有音频）能生成纪要，模型收到的是这份文字 |
| T-M2-51 | 用闻笺账号转写和生成纪要，接上本机录音（`Account`，替身服务器） | 转写：上传（服务器已有同一段音频时只一个请求）、记下有音频的服务器 id（替换只有文字的那条）、转写、等任务、读文字稿；生成纪要只发文字：没有对应时建一条不带 `audio` 的录音，`Idempotency-Key` 为 `text-<本机录音 id>`，记下没有音频的 id，`PUT` 文字稿（`engine`、`language`、每句的开始和结束，结束取下一句的开始、最后一句取录音时长，说话人只在有时带上），再生成纪要、等任务、读最新的纪要；有对应时不再建录音；服务器回答 `recording_not_found` 时忘掉对应，用另一个键重建一次；其他错误（如 `transcription_running`）原样抛出、不重建；没登录时不发请求；`cloud` 报为 `own-service`，服务器不收的引擎名报为 `app`，语言不是 `zh`、`zh-CN` 这种形式的（如导入文字的 `und`）报为 `auto`；退出登录、注销账号后告诉 App 是哪个账号离开（`onLeave`），已经退出时不再告诉。本机：`remote_recording` 按账号分开存、同一账号同一条录音只一行、可以只忘一条或忘掉整个账号、随录音删除，`v1` 的库升级后有这张表 |
| T-M2-52 | 转写和纪要走哪条路（`AIRoute`、`AccountAI`） | 第一次转写用本机；本机不支持时列出所有方式并说明原因；第一次生成纪要让用户选，只列你的 AI 服务和闻笺账号（构建里没有服务器时不列账号）；设过默认就用默认，单条录音临时选的方式优先；默认用不了（没网、没登录、转写模型删了）时说明原因并列出方式；选闻笺账号但没登录时先登录，选没设置的你的 AI 服务时去设置；本机失败后列出其他方式；闻笺账号第一次上传录音确认一次，只同意过发送文字稿时仍要确认；已有文字稿时生成纪要只确认发送文字稿，同意过上传录音的不再问；你的 AI 服务不另外确认；录完自动整理不弹确认，没有默认纪要方式时不做纪要，用闻笺账号要先同意过自动整理，打开开关时只在会用到账号且没同意过时确认；旧版手机升级时按原来的用法定一次默认方式，新手机不设；设置里两个默认方式和三种确认分开存，纪要的默认方式不能是本机，忘掉确认不影响默认方式；退出登录清掉三种确认，注销账号另删掉这个账号的服务器 id；按设置和当下情况列出每条路及其问题；服务器的纪要、文字稿按本机的格式存（文字稿按开始时间排序，说话人不存），上传时的内容类型按扩展名、SHA-256 按发出的字节算 |


实现：T-M2-20～27 在 `tests/test_auth.py`（15 个）和 `test_account_data.py` 的前 3 个；T-M2-30、31 在 `test_account_data.py`；T-M2-32 分散在 `test_account_data.py`、`test_config.py`、`test_migrations.py`。T-M2-33～35 在 `tests/test_recordings.py`（17 个）；T-M2-36～38 在 `tests/test_transcripts.py`（12 个）和 `test_config.py` 的 1 个；T-M2-39～41 在 `tests/test_summaries.py`（17 个）、`test_config.py` 的 1 个，App 端是 `PromptFixtureTests`（2 个，只在 macOS 上跑）；T-M2-42、43 在 `tests/test_usage.py`（7 个）和 `test_config.py` 的 1 个；T-M2-44 在 `tests/test_retitle.py`（5 个），App 端 `PromptFixtureTests` 多比对一个样本。T-M2-45、46 在 `app/ReviveKit/Tests/AccountTests`（`AccountClientTests` 4 个、`AccountSessionTests` 8 个、`AccountModelTests` 10 个），只用 Foundation，Linux 上也跑；2026-11-23 另把 `Account` 模块在 Linux 上编译，对本机起的真实后端走了一遍手机号登录、`/v1/me`、20 分钟后自动换新令牌（服务器记下了 `Idempotency-Key`）、退出、邮箱注册验证、改密码（旧密码不能再登录）、注销（之后不能登录）。T-M2-50 在后端 `test_transcripts.py` 的 `test_the_app_can_put_its_own_transcript`、`test_the_app_transcript_waits_for_a_server_transcription` 和 `test_summaries.py` 的 `test_a_summary_from_the_apps_own_transcript`。T-M2-49 是 `AccountCloudTests`（8 个）和 `AccountSummaryTests`（4 个）。T-M2-51 是 `AccountWorkTests`（7 个）、`AccountModelTests` 的 `signingOutAndDeletingTheAccount` 和 `LibraryTests` 的 `serverIdsAreKeptPerAccount`，都在 Linux 上跑。T-M2-52 是 `AIRouteTests`（12 个，Linux 上也跑）、`AppModelTests` 的 `AIPathPageTests`（5 个，录音页按规则走、确认、本机失败后列出其他方式）、`AutoProcessorTests` 的 `summarizesOnlyTheWayChosenForSummaries`、`summarizesWithTheAccountWhenThatIsTheWay` 和 `AIPathTests`（6 个，app-ci 在 macOS 上跑；2026-11-27 另在 Linux 上把 `AccountAI.swift`、`Preferences.swift` 和真的 Library、Account、AIRoute 一起编译，这 6 个也跑过）。T-M2-48 是 `AccountModelTests` 的 `sendingFeedback`、`AccountSessionTests` 的 `feedbackKeepsItsKeyAcrossARefresh`，以及后端 `test_account_data.py` 的 `test_a_retryable_error_is_not_kept_for_the_key`。SwiftUI 页面只有 app-ci 编译，真机检查见 `device-todo.md` §6b；同一天起真实的 API 和工作进程走了一遍：上传、转写、轮询到 `succeeded`、读到文字稿，工作进程收到 SIGTERM 后退出，对象存储用 `LocalStore` 放在临时目录里，分片真的经由 `/dev-storage` 地址上传。2026-11-22 另用 uvicorn 起了真实服务，curl 走完健康检查、发验证码、登录、`/v1/me`；同一天第二到四片也对真实服务用 httpx 脚本走了一遍（第四片：转写后生成纪要，读到替身模型写的纪要，`GET /templates` 返回 10 种）：20 MB 音频分 3 片上传、完成、下载回来哈希一致、删除后存储目录为空，`python -m revive_api.maintenance` 能跑。腾讯云 COS 的实现要等账号，到时用同一组用例加一次真 COS 的手动检查。

## 7. 持续集成

- GitHub Actions（`.github/workflows/app-ci.yml`）：macOS 运行器先跑 §3.5 第 1 道检查（`scripts/check-m1-rules.sh`），再跑 `swift test --disable-xctest`（单元 + 模拟卡集成），最后用 `xcodebuild build` 编译 App。只在 `app/`、检查脚本或工作流文件有改动时触发。
- M2 起增加后端：`pytest`，数据库用 PostgreSQL 服务容器。
- M1.5 起 `scripts/check-m1-rules.sh` 的不联网检查也覆盖 `Transcription` 模块（T-M15-13）。
- #74 起 CI 在 `swift test` 之前还跑 `scripts/check-theme.sh`（T-M15-15）。
- 2026-11-21 起 `scripts/check-m1-rules.sh` 还检查 `SyncEngine`、`DeviceSource` 不引用 D·NOTE 的模块（T-M1-35，ADR-010），不联网检查也覆盖 `DeviceSource`。
- 计时（2026-11-19）：`swift test` 并行跑所有套件，主线程隔离的测试共用一个主线程，CI 上开头约 5 s 都很忙。所以「等一个应该到的回包或状态」一律用宽松上限：模拟卡请求超时 30 s、`waitUntil` 30 s，条件一满足就返回，测试不会变慢。只有专门测超时的用例（注入 `noResponse`、`dropReply`）在连上卡之后才把要测的那个超时缩短（`Harness.shortenRequestTimeouts()`、`service.timing`），连接本身不受影响。此前 100 ms、200 ms、2 s、3 s 的上限都在 CI 上超时过（`e962290`、PR #90）。
- 真机与端到端不进 CI；结果以证据目录和 PR 记录为准。
