# CLAUDE.md

替代 D·NOTE 官方 App 的 iOS App（代号 Revive，显示名「闻笺」，ADR-008）加后端，让失去官方后台的这一批录音卡重新可用。设备功能离线优先：配对、录音、同步、播放不依赖登录和网络。

**定位（2026-11-16 扩大）**：起点是 D·NOTE 录音卡的用户；目标是录音和声音内容的工作台，面向三类人：手里有录音卡（D·NOTE，以后还有其他品牌）的人、想把录音变成文字和纪要的人、用声音做内容的人。AI 能力不只依赖我们的后端（ADR-009）。

**当前推进顺序**（总清单见 #75）：① M1 验收与外部测试（#42，含 #66）→ ② 界面改版第一步（#74）→ ③ M1.5 离线体验补强（#70）→ ④ M2 里不依赖后端的一半：文字稿与纪要界面加用户自配 AI 服务（#12）→ ⑤ 其余（M2 后端、M3、M4、M5 Mac 版 #72、M6 多设备 #73）到时再排。

## 硬规则

每条后面是它存在的原因。违反任何一条前，先停下来问人。

1. **对真机不发 `0x93` 恢复出厂、`0x94` 格式化、`0xB0`/`0xB1` 固件升级**，代码里也不留发送这些命令的路径。
   原因：会清空录音或可能变砖，不可逆（`backend-design.md` §7.1 第 6 条；`features.md` A5b、A6）。
2. **卡上的文件，确认已存入手机本地后才能用 `0x91` 删除。**
   原因：卡是录音的唯一副本；同步中断重试时不能丢，也不能重复（#11）。
3. **设备功能不能依赖登录和网络。** 配对、录音控制、蓝牙同步、播放、导出 OGG 的代码路径里不能出现后端调用。
   原因：官方 App 正是因为配对放在登录之后，登录一断整张卡就不能用了（`backend-design.md` §1.3）。
4. **新证据要脱敏**：`sn` 只记 SHA-256 前 8 位十六进制，`btaddr` 只留后两段，`bondId` 不记录。录音音频不入库（`.gitignore` 已覆盖 `*.ogg`、`*.raw`、`live.bin`）。
   原因：仓库里有 `DEVICE_KEY_SECRET`，加上 `sn` 就能算出这张卡的音频密钥（ADR-006）。
5. **App 名称、图标、Bundle ID 不使用 D·NOTE、追觅、Dreame。** 描述里只能写「适用于 D·NOTE 录音卡」。
   原因：对方商标（ADR-005）。
6. **结论要有真机证据。** 涉及设备行为的结论，要把命令、原始日志、校验值、判据写进 `evidence/<验证编号>/`，能复现。
   原因：阶段 0 有多个文档里的假设被真机推翻（`backend-design.md` §3.2）。
7. **固件版本只验证过 v1.50。** 遇到其他版本时，在界面上提示并写日志，不要默认行为一致。
   原因：只有 1 张卡做过验证；多卡样本 #8 要在 TestFlight 外部测试前补齐至少 3 张卡（2026-11-11 决定，#58）。

## 工作方式

- 推进：milestone → issue → PR。每个 issue 写目标、二值验收标准、依赖、通用完成定义；PR 正文写 `Closes #N`。
- 提交信息用英文，遵循 Conventional Commits；代码注释用英文；文档用中文。
- 选型或不可逆的决定写 ADR（`docs/adr/`，模板 `000-template.md`）。已接受的 ADR 不改原文，改主意就新开一份。
- 范围以 `docs/features.md` 为准；改范围时同步修改 #11～#14 的「范围」和 `features.md` 的变更日志。
- 上游文档（`backend-design.md`、`features.md`）改了，要检查下游（ADR、`prd.md`、`test-spec.md`）是否需要跟着改。

## 常用命令

```bash
# Python 命令行客户端（真机验证）
cd client && python3 -m venv .venv && source .venv/bin/activate && pip install -r requirements.txt
python dnote.py scan | info | record --seconds 20 | list | pull --out ./recordings

# iOS 原型
cd ios-prototype && xcodegen generate
xcodebuild test -project DNoteProbe.xcodeproj -scheme DNoteProbe -destination 'platform=iOS Simulator,name=iPhone 17 Pro'

# 正式 App（app/）：模块在本地 Swift Package ReviveKit，App 目标只是壳
cd app/ReviveKit && swift test --disable-xctest   # 单元 + 模拟卡集成测试，在 macOS 上跑，不需要模拟器
app/ReviveKit/scripts/linux-test.sh [--install]    # 没有 macOS 时（云端容器）：只用 Foundation 的那部分测试，约 560 个（含 Assistant 的纪要与提示词测试）；不能代替 macOS 的 CI
cd app && xcodegen generate && xcodebuild build -project Revive.xcodeproj -scheme Revive -destination 'generic/platform=iOS Simulator' CODE_SIGNING_ALLOWED=NO
# Mac 试验版（mac-beanpod/，beanpod 的 Mac App 加 D·NOTE，ADR-014）：要 macOS 26+；测试音频先按 .github/workflows/mac-pod-ci.yml 下载
cd mac-beanpod && swift test --disable-xctest && xcodegen generate && open RevivePod.xcodeproj   # 在 Xcode 里选 BeanPod 方案跑调试版
scripts/check-m1-rules.sh                         # 禁发命令字（app、client、ios-prototype）与 M1 模块不联网的静态检查（CI 同样会跑）
python3 scripts/check_evidence.py                 # evidence/ 里没有原始 sn、完整 btaddr、bondId（硬规则 4；ADR-006 的旧文件单列，CI 同样会跑）
python3 app/ReviveKit/scripts/make_fixtures.py    # 用 Python 客户端重新生成协议测试样本（Swift 输出须与之逐字节一致）
python3 app/ReviveKit/scripts/make_pinyin.py      # 重新生成 Glossary 的拼音表（要先 pip install pypinyin==0.55.0；加 --check 只检查）
python3 client/glossary_recall.py fixtures        # 重新生成离线召回的共享样本（Swift 的候选须与之逐字一致）

# 后端（backend/，M2）：要 PostgreSQL 16，测试会清空 TEST_DATABASE_URL 指向的库；详见 backend/README.md
cd backend && python3 -m venv .venv && .venv/bin/pip install -e ".[dev]"
TEST_DATABASE_URL=postgresql+psycopg://postgres@127.0.0.1:5432/revive_test .venv/bin/pytest
.venv/bin/ruff check . && .venv/bin/ruff format --check .
```

`swift test` 必须带 `--disable-xctest`：测试只用 Swift Testing，不带这个参数时 XCTest 运行器找不到测试包，命令会以失败退出。`Revive.xcodeproj` 和 `Revive/Info.plist` 由 XcodeGen 生成，不入库；`Info.plist` 的键只改 `app/project.yml` 的 `info.properties`。

## 文档地图

| 想知道 | 看 |
|---|---|
| 为什么做、总体架构、验收标准、假设结论 | `docs/backend-design.md` |
| 哪个功能在哪个里程碑 | `docs/features.md` |
| 竞品对照、体验提升的四波路线图 | `docs/ux-roadmap.md` |
| 颜色、字号、组件样式、页面结构 | `docs/design-spec.md` |
| 从 beanpod 借鉴了什么、为什么 | `docs/beanpod-evaluation.md` |
| Mac 端为什么是 beanpod、D·NOTE 怎么接进去 | `docs/adr/014-mac-app-from-beanpod.md` |
| 要不要做多语言界面、怎么做 | `docs/i18n-evaluation.md` |
| 转写引擎怎么比、比的结果 | `docs/asr-evaluation.md` |
| 纪要提示词和模型怎么比、比的结果 | `docs/summary-evaluation.md` |
| 为什么选这个技术或方案 | `docs/adr/` |
| 蓝牙协议、命令字、帧格式 | `docs/PROTOCOL.md` |
| 官方 App 有哪些功能和接口 | `docs/official-app-analysis.md` |
| 设备背景、逆向方法 | `docs/HANDOFF.md` |
| 数据模型、接口契约、状态机 | `docs/prd.md` |
| 测试策略、用例、真机证据格式 | `docs/test-spec.md` |
| 还有哪些只差真机的检查、按什么顺序做 | `docs/device-todo.md` |
| 让 AI 助手用录音库（`revive` 命令行与 MCP 服务） | `docs/assistant-tools.md` |
| 页面清单、流程、界面状态与错误提示 | `docs/product-spec.md` |
| 官方 App 的页面长什么样 | `docs/official-ui-walkthrough.md` |
| TestFlight 要填的内容、公开隐私政策、发布检查清单 | `docs/release/` |
| 当前进度 | GitHub milestone 与 issue |
