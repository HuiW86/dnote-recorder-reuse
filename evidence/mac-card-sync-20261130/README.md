# Mac 连卡实测证据（T-M5-50 / T-M5-51，2026-11-30）

## 环境

- **设备**：D·NOTE 录音卡（固件 `1.50`，序列号哈希 `sha256:7036aa3b`，蓝牙地址尾段 `…162f`，保持绑定在 iPhone 16 的 `com.huiw86.revive` 上）
- **Mac 客户端**：`ReviveMac`（`Wenjian.app` DEBUG 构建，分支 `fix/download-stall-timeout`）
- **手机端**：iPhone 16（iOS 27.0，用于对照 `T-M5-51` 并发连接及核对 `audio_sha256`）

## 结论汇总

| 用例 | 结论 | 实测现象与证据 |
|---|---|---|
| **T-M5-51** 同时只连一台？ | **通过（确认单连接）** | iPhone 16 保持连接录音卡时，Mac 端「连接录音卡…」无法发现设备；iPhone 端点击断开后，Mac 立即发现并连上 `录音卡··2FDC`。印证 `docs/PROTOCOL.md` §2.2「设备被连接期间不广播」，保留现有提示。 |
| **T-M5-50** 不绑定也能复制（核心项） | **通过（只读协议 + 校验和一致 + 大文件连续下载）** | 1. **只读协议**：见本目录 `mac-card-sync-20261130-card-debug.log`，仅发出 `56×4, 70×3, 80×1, 87×1, 90×1`，零 `0xA0` / `0xA2` / `0x91` 及禁发命令字。<br>2. **校验和一致**：首轮全量复制完成后，Mac 库中 42 条已完结录音的 `audio_sha256` 与 iPhone 库 42/42 逐字节一致；复测大文件 `20261119103206.opus`（2,200,060 B）后 `audio_sha256` 为 `5757cbfd32681d7ada9dd0b27286c02d840371334ebf834e49c1cd3087ac67ce`，完全一致。<br>3. **大文件超时修复验证**：修复前 Mac BLE 速率约 10–11 KB/s，固定按 15 KB/s 计算总时长会在 ~156 s 误判超时并导致后续 `0x70` 错位；改为每分片重置的 `downloadStall = 15 s` 后，2.2 MB `20261119103206.opus`（211.8 s @ 10.1 KB/s）、1.01 MB `20261120150928.opus`（92.1 s @ 10.7 KB/s）与 `20261120170532.opus`（0.5 s）连续从 0 字节一次传完，`client/check_log.py` 返回 `result: pass`。 |

> **注**：`T-M5-50` 剩余两项附加确认（关掉 Mac Wi‑Fi 再同步一条新录音、以及回到 iPhone 确认免重配对）后续可在断网时顺手补录。

## 日志校验输出

```text
$ python3 client/check_log.py evidence/mac-card-sync-20261130/mac-card-sync-20261130-card-debug.log
## mac-card-sync-20261130-card-debug.log
- commands sent: 56×4, 70×3, 80×1, 87×1, 90×1
- download 20261119103206.opus from 0: 2200060 B, eof, 211.8 s, 10.1 KB/s [fg→bg] (-58% vs 24 KB/s)
- download 20261120150928.opus from 0: 1010060 B, eof, 92.1 s, 10.7 KB/s [bg] (-55% vs 24 KB/s)
- download 20261120170532.opus from 0: 4060 B, eof, 0.5 s, 7.9 KB/s [bg]
- NOTE 20261119103206.opus: 10.1 KB/s is more than 20% from the 24 KB/s baseline
- NOTE 20261120150928.opus: 10.7 KB/s is more than 20% from the 24 KB/s baseline
- result: pass
```
