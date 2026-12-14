# ADR-017：iPhone 与 Mac 共用一个录音库——iCloud 私有库，平台无关的交换记录

**日期**　2026-12-12
**状态**　Accepted（用户 2026-12-12 接受：走 iCloud，Windows 以后再接）
**来源**　#238（features.md X31）、路线图 U9（`docs/ux-roadmap.md`）；上游 `backend-design.md` §1.3、`prd.md` §7.5（N1）、ADR-007、ADR-014

## 背景

用户要 iPhone 和 Mac 看到同一个录音库（路线图 U9，2026-12-09 批准，写明「iCloud 私有库，不经我们的后端」）。2026-12-12 用户又说优先级是 iPhone、Mac、Windows 都能用，并且把 Mac 版当质量标杆。

现状（2026-12-12 核实）：

- **两端是两种库**：
  - iPhone 用 `ReviveKit` 的 `Library`：GRDB 数据库（迁移到 `v22`），录音 `id` 是 UUID，文字稿、纪要、章节、笔记、文件夹、重点各一张表，音频在 `audio/<id>.ogg|.m4a`。
  - Mac 用 beanpod 的 `BeanStore`（ADR-014）：整库一个 `library.json`，录音 `id` 是 `UInt32`（录音豆的文件号，本机录的也按这个编），文字稿、纪要、改写都是 `Recording` 的字段，音频是 WAV（卡录音另存一份 Ogg）。D·NOTE 卡录音先进 Mac 上的一个 `ReviveKit` 库，再转进 beanpod 库，`Recording.cardRecording` 记着前者的 UUID。
- **原计划 N1** 是经我们后端同步（`prd.md` §7.5：`GET/POST /sync`、`version`、墓碑、最后修改者胜），排在 M4，要账号，后端还没部署。
- **两端字段已经对得上一大半**：纪要的栏目（title、summary、sections、todos、tags、people、outline、quotes）iPhone、beanpod、后端三处一致；文字稿都是「开始时间 + 文字 + 可选发言人」。
- **约束**：
  - 硬规则 2：卡上的文件只在本机存好后才删。同步不能成为删卡的条件。
  - 硬规则 3：配对、录音、卡同步、播放、导出不依赖登录和网络。
  - 硬规则 4：`sn` 不出现在证据里；bondId 不离开钥匙串。
  - 最低系统 iOS 17、macOS 14（ReviveKit），mac-beanpod 要 macOS 26。
  - Windows 是用户说的优先平台之一，但还没有 Windows 版。

## 依据（2026-12-12 查证）

- `CKSyncEngine` 从 iOS 17、macOS 14 起提供，负责调度、推送订阅、批量上传、重试和账号变化，App 只管「本地有哪些改动」「收到的记录怎么落库」（[CKSyncEngine](https://developer.apple.com/documentation/cloudkit/cksyncengine-5sie5)，WWDC23「Sync to iCloud with CKSyncEngine」）。
- 私有库的数据记在用户自己的 iCloud 容量里，开发者看不到；`encryptedValues` 里的字段端到端加密（密钥在用户的 iCloud 钥匙串），音频这类 `CKAsset` 在用户开了「高级数据保护」时才端到端加密（[Encrypting user data](https://developer.apple.com/documentation/cloudkit/encrypting-user-data)）。
- 单条记录（不含资源）上限约 1 MB；`CKAsset` 单个大文件的上限 Apple 没有给出明确数字，论坛里的答复是「按用户容量算，大文件要考虑上传时间」（[论坛](https://developer.apple.com/forums/thread/827897)）。卡录音 Opus 约 0.1 MB/分钟，3 小时约 18 MB。
- 中国大陆的 Apple 账户，iCloud 由云上贵州（GCBD）运营，数据存在国内（[Apple 说明](https://support.apple.com/HT208352)）。隐私说明要照实写。
- Windows 上没有 CloudKit 框架；CloudKit Web Services（REST、CloudKit JS）可以在任何平台用用户的 Apple 账户读写私有库，但 `encryptedValues` 在 Web 端读不了明文（[论坛](https://developer.apple.com/forums/thread/839408)）。

## 候选方案

**A. CloudKit 私有库 + `CKSyncEngine`，两端各自把本地库映射成一套平台无关的「交换记录」（采纳）**
- 优点：用户不用注册、不经过我们的服务器，没有服务器成本；Apple 已经处理推送、重试、账号切换；两端的库都不用改结构，只多一层映射；交换记录是普通 JSON，以后 N1（我们的后端）或 Windows 也能用同一套记录。
- 缺点：只覆盖 Apple 设备；`CKSyncEngine` 的行为只能在真机、真账号上验证，Linux 容器里只能测映射和合并；要用户在开发者账号里建 iCloud 容器。

**B. iCloud Drive 文件夹：每条录音一个目录（JSON + 音频），各端读写文件**
- 优点：和 beanpod 的 JSON 文件库最像；Windows 上的 iCloud 也能看到 iCloud Drive。
- 缺点：没有字段级合并，冲突只能整文件二选一（`NSFileVersion`）；文件可能只是占位、要先下载；改动通知粗；App 容器在 Windows 上是否可见要额外处理。改名和生成纪要在两端同时发生时会丢一边。

**C. Core Data / SwiftData + `NSPersistentCloudKitContainer`**
- 缺点：两端都要换存储（iPhone 刚在 GRDB 上做到 `v22`，Mac 是 beanpod 的 JSON），与 ADR-007、ADR-014 冲突，代价最大。

**D. 按原计划 N1 走我们的后端**
- 优点：Windows、网页都能接；换手机恢复不依赖 Apple。
- 缺点：要账号和已部署的后端（M2 还没上线）；用户录音要存在我们的服务器上，隐私和成本都由我们承担；U9 当初就是为了「不经我们的后端」才排进第二波。

## 决定

采纳 A。具体：

1. **传输**：CloudKit 私有库，自定义区域 `Library`，用 `CKSyncEngine`。容器 `iCloud.com.huiw86.revive`，iPhone 版（`com.huiw86.revive`）和 Mac 试验版（`com.huiw86.revive.macpod`）都加入这个容器。
2. **交换记录**（新模块 `CloudLibrary`，只用 Foundation，iPhone 和 mac-beanpod 共用，Linux 上能测）：

   | 记录类型 | 内容 | 记录名 |
   |---|---|---|
   | `Recording` | 来源、开始时间、时长、标题和来源、星标、文件夹、进最近删除的时间、内容键、音频引用 | `rec-<库 UUID>` |
   | `Audio` | 音频（`CKAsset`）、格式、大小、`sha256` | `audio-<sha256>`，同一段音频只传一次 |
   | `Transcript` | 句子（开始、结束、文字、发言人）、发言人名、引擎、编辑时间、第几版 | `tx-<库 UUID>` |
   | `Summary` | 和后端 `summaries.content` 同样的栏目、场景、模型 | `sum-<库 UUID>` |
   | `Chapters` | 章节，记着对应第几版文字稿 | `ch-<库 UUID>` |
   | `Note` | 时间、文字、照片（`CKAsset`） | `note-<笔记 UUID>` |
   | `Folder` | 名称 | `folder-<UUID>` |
   | `Tombstone` | 永久删除的记录名和时间 | `tomb-<记录名>` |

   每条记录带 `schema` 版本号；读到更高版本里不认识的字段原样保留，不丢。文字内容（标题、文字稿、纪要、笔记）放 `encryptedValues`。
3. **身份与去重**：
   - 每条录音有一个库 UUID。iPhone 用现有 `Recording.id`；beanpod 的 `Recording` 加一个可选的 `libraryID`，第一次同步时生成。
   - 另有「内容键」判断是不是同一段录音：卡录音是 `card:<SHA-256(sn) 全长>:<卡上文件名>`（两端从同一张卡复制时一致），其余是 `sha256:<音频 sha256>`。两个库 UUID 的内容键相同时，按字典序小的 UUID 为准，另一条合并进来后写墓碑，墓碑记着它被并进了哪条。
   - bondId、`sync_item`（卡同步进度）、设备连接信息都不同步。
4. **冲突**：按字段合并，不按整条记录。每个字段带「混合逻辑时钟」时间戳（物理时间 + 计数 + 设备号），同一字段两端都改过时取时间戳大的；没冲突的字段两边的改动都保留。文字稿、纪要、章节是单独的记录，所以「iPhone 改名、Mac 同时生成纪要」两边都留下。文字稿两端都改过时，后改的为准，被覆盖的那一版存进本机的冲突记录，界面可以找回（同 `prd.md` §7.5 的冲突日志）。
5. **删除**：进最近删除是 `Recording` 的一个字段，两端同步，7 天规则各自执行；永久删除写墓碑，墓碑保留 30 天。另一端收到墓碑时只删本机库里的这条，**从不因此去动卡**。
6. **音频**：
   - 默认只在 Wi‑Fi 下上传，可改；只同步文字、不传音频也是一个选项。
   - 另一端先拿到文字和元数据，播放时再下载音频。
   - Mac 本机录的 WAV 上传前转成 M4A（AAC），卡录音传 Ogg 原样，iPhone 手机录音本来就是 M4A。
7. **规则**：
   - 同步默认关。打开时说明会把录音和文字放进自己的 iCloud（中国大陆账户由云上贵州运营），关掉后本机库照常可用，可以选「同时删掉 iCloud 里的副本」。
   - `CloudLibrary` 和 CloudKit 接入层只能被 App 层和设置引用；`check-m1-rules.sh` 加检查：`CardProtocol`、`CardLink`、`CardService`、`DeviceSource`、`SyncEngine`、`Player`、`Library` 不引用它，也不引用 `CloudKit`。
   - 卡上文件只在本机存好后才删（硬规则 2），与 iCloud 里有没有无关。
8. **与 N1 的关系**：N1 拆成两半。Apple 设备之间的同步由本 ADR 做（features X31）；我们的后端同步（Windows、网页、不用 Apple 账户的换机恢复）留在 M4，到时直接用同一套交换记录作为 `/sync` 的载荷，不另设计格式。Windows 版需要 iCloud 时，再评估 CloudKit Web Services（`encryptedValues` 在 Web 端读不到明文，届时要另定哪些字段加密）。

### 分步

1. 本 ADR + `CloudLibrary` 核心：交换记录、字段时钟、合并、内容键、墓碑（Linux 上测）
2. iPhone：`Library` 的改动记账（迁移 `v23`：每条交换记录的本地时钟和待上传队列）与双向映射
3. CloudKit 接入（`CKSyncEngine`，只在 Apple 平台编译，macOS CI 构建）与设置页开关
4. Mac：beanpod 库的映射，同一套 `CloudLibrary`
5. 真机验收：两台设备，按 #238 的验收逐条取证（`evidence/X31/`）

## 后果

- 正面：
  - 不用账号、不花服务器钱，就能让 iPhone 和 Mac 是一个库
  - 两端的存储都不用换；合并规则只写一份，iPhone 和 Mac 共用
  - 交换记录日后也是 N1 的格式，后端同步不用重新设计
- 负面：
  - 只覆盖 Apple 设备；Windows 要等 N1 或 CloudKit Web Services
  - 真正的同步行为只能在真机和真账号上验证；容器要用户在开发者账号里建（Xcode 的 Signing & Capabilities 加 iCloud → CloudKit，勾选同一个容器），开发环境与生产环境的结构要在 CloudKit 控制台部署
  - 每个字段多存一个时间戳；beanpod 的 `Recording` 多一个字段
  - 用户的 iCloud 容量会被录音占用，界面要显示用了多少
- 反悔成本：中。关掉同步后两端各自是完整的本机库，不丢数据；`CloudLibrary` 的交换记录可以原样改走我们的后端（方案 D），只换传输层。

---

规则：已接受的 ADR 不改原文；改主意时新开一份，把旧的状态改为 `Superseded by ADR-NNN`。
