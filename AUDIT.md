# 工程健康审计（2026-12-08）

范围：`backend/revive_api/`（含 `routers/`）、`client/*.py`、`scripts/`，以及 `app/ReviveKit/Sources/` 的静态扫描（`try!`、`fatalError`、`as!`、空 `catch`、`try?`）。`mac-beanpod/`、`ios-prototype/` 只做了命令字静态检查（`scripts/check-m1-rules.sh`），没有逐文件读。

结论：**没有高危或中危问题**，本轮不改业务代码。后端每条按 id 的查询都带了归属条件（`_owned`、`Recording.user_id == user.id`）；任务队列用 `SKIP LOCKED` 加租约；幂等中间件在冲突、进行中、换请求体三种情况都有明确返回；本地存储对 key 做了越界检查。客户端 `pull --delete` 先把卡上原始字节和 `.ogg` 都 fsync 到盘、再 fsync 目录，确认 `0x01` 才算删除成功，符合硬规则 2。

## 基线（改动前）

| 检查 | 命令 | 结果 |
|---|---|---|
| 后端测试 | `TEST_DATABASE_URL=… .venv/bin/pytest` | 132 passed |
| 后端 lint | `ruff check . && ruff format --check .` | 通过 |
| 客户端测试 | `cd client && pytest` | 256 passed |
| 禁发命令字 / M1 不联网 | `scripts/check-m1-rules.sh` | OK |
| 证据脱敏 | `python3 scripts/check_evidence.py` | OK |
| ReviveKit（Linux 部分） | `app/ReviveKit/scripts/linux-test.sh --install` | 529 tests / 61 suites passed |
| 界面静态检查 | `check-theme.sh`、`check-motion.sh`、`check-test-clocks.sh`、`check-brand.sh` | 全部 OK |
| 后端首跑 | 按 `backend/README.md`：`alembic upgrade head`、`uvicorn`、`python -m revive_api.worker` | 迁移到 0006，`/docs` 返回 200，worker 启动 |

## 高危

无。

## 中危

无。

## 低危（记录，不在本轮修）

| 编号 | 位置 | 问题 | 触发条件 |
|---|---|---|---|
| L1 | `client/dnote.py:150` `Session.request` | `self.write()` 抛异常（BLE 写失败）时，登记在 `_waiters` 里的 future 不会被移除；同一命令字的两个请求并发时，后一个会覆盖前一个，前一个只能等到超时 | 写特征值失败，或两个协程同时等同一个命令字。命令行工具里都是串行调用，目前不会发生 |
| L2 | `client/dnote_protocol.py:293` `_chacha20` | `except Exception` 包住整段 `cryptography` 调用，任何错误（不只是没装库）都会静默换成纯 Python 实现，慢约两个数量级，也掩盖了参数错误 | 传入长度不对的 key / nonce，或 `cryptography` 版本不兼容 |
| L3 | `client/probe_m1.py:70`、`client/probe_live.py:133` | 日志文件 `open()` 后没有显式关闭（`probe_m1` 整个进程不关，`analyze()` 里逐行读的文件不关） | 只影响一次性真机探测脚本，进程退出即释放 |
| L4 | `client/check_log.py:116` `downloads()` | 日志里 `tx 70` 的 JSON 若 `offset` 为 `null` 或非数字，`int()` 直接抛 `TypeError` / `ValueError`，以 traceback 退出，而不是报告“日志格式不对” | 手改过或截断的 `card-debug.log`。复现：`downloads(parse('2026-01-01 00:00:00.000 [ready] tx 70 len=20 {"name":"a.opus","offset":null}'))`。退出码非 0，不会误判为通过 |
| L5 | `backend/revive_api/storage.py:161` `LocalStore.finish_upload` | 校验分片和拼接是两步；中间若有人中止了同一个上传，`join()` 读不到分片而抛错，留下 `<key>.partial` | 只在开发用的 `LocalStore` 上；生产环境拒绝用它启动 |
| L6 | `app/ReviveKit/Sources/Glossary/GlossaryPack.swift:104` | `try! encoder.encode(file)` | 结构里只有字符串和字符串数组，`JSONEncoder` 不会失败；记录在此，日后加浮点字段时要改成 `throws` |

## 代码减负

- `vulture --min-confidence 80` 只报出 `backend/revive_api/asr.py:45,51,68,74` 的 `audio_url`、`hotwords` 未使用：它们是 `Transcriber` 协议的参数，替身实现不用但真实实现要用，**保留**。
- 后端依赖逐个核对都有引用（`psycopg` 由 SQLAlchemy 连接串加载，`email-validator` 由 pydantic 的邮箱类型使用）；客户端 `bleak`、`cryptography` 都在用。
- 没有找到可以确认删除的死代码或废弃开关，本轮不删。

## 待人工确认

- `ios-prototype/` 已标“不再开发”，只为复现 `evidence/v7-ios/` 保留（硬规则 6），不动。
- `scripts/check_evidence.py` 报告 21 个 ADR-006 之前的旧证据文件留待公开前清理，这是已知事项，本轮不动证据。

## 未验证

- macOS 上的 `swift test`、`xcodebuild`、`mac-beanpod` 构建：容器里没有 macOS，只跑了 Linux 能跑的那部分（529 个），需要 AVFoundation、CoreBluetooth、SwiftUI 的测试仍以 app-ci / mac-pod-ci 为准。
- 任何真机行为（配对、同步、删除）：没有录音卡。
