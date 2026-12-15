# 会议纪要与导图验证记录

2026-12-14，本地基线 `665fd93`，覆盖 G1、J1 的 T-M4-12 与 T-M4-22。设计取舍见 [ADR-019](../../docs/adr/019-meeting-navigation.md)。仓库测试仅使用虚构文本。

| 检查 | 结果 |
|---|---|
| ReviveKit | `swift test --disable-xctest --disable-index-store -Xswiftc -gnone --jobs 4` 通过 1,007 项。包含重名小节、旧大纲、空纪要、HTML 转义、OPML、Word 内链和 PNG 回归。 |
| 提示词 | 后端导出的 14 份样本与 Swift 测试样本逐字一致。 |
| iOS | Revive 在 arm64 模拟器目标编译通过，未运行真机。 |
| macOS | BeanPod 原入口和测试目标通过 build-for-testing。原宿主启动会读取钥匙串，停止该次运行。验证副本仅将测试宿主入口换成空窗口，SummaryHierarchyTests 通过 7 项。 |
| 本地导出抽查 | 同一份三级样本共 11 个标题。禁用脚本后，Chromium 在 390 和 1300 像素宽度下均能折叠、跳转到全部章节并返回，无页面横向溢出或外部请求。OPML 解析后逐项匹配标题和要点。Word 的 11 个链接与正文书签一一对应，渲染共 3 页，目录位于第 1 页。 |

构建在隔离副本中进行。SwiftPM 使用相同版本的本地 FluidAudio 和 GRDB 源码，仓库的依赖声明未改动。没有测试真实模型生成质量、原生界面手势、第三方导图软件导入或各版本 Word 客户端的点击行为。导出抽查通过本地 Swift 调用共享导出函数完成，未把实际会议内容放入仓库。
