# Mac 纪要原文核对 #277

基线 1ac2bf6。仅虚构数据，独立 HOME、缓存、存储与 DerivedData，关闭签名。首次拉取中断后，临时副本以本地路径引用锁文件对应提交的 GRDB 7.12.0 和 FluidAudio 0.18.6。Swift 6.2 版本化清单经 SwiftPM 解析 NemoTextProcessing，另行下载的副本 SHA-256 与清单一致。未变更仓库依赖。

- 正式源码经 XcodeGen 生成工程，BeanPod Debug 的 xcodebuild build-for-testing 通过。
- 仅在隔离副本中将应用入口替换为空 SwiftUI 宿主，避免初始化实际服务。xcodebuild test 选取 BeanPodTests/NoteSourcesTests 和 BeanPodTests/SummaryHierarchyTests，共 10 项通过。
- 断言覆盖同名不同句、局部相似、重复行、文本更正、旧格式、纯文字、章节失效、三级纪要与导图同源。无持久化引用，按当前唯一整行重新核验，不为改写推断来源。
- M1 静态规则、品牌、证据脱敏和补丁检查通过。仅记录结论，不含原始日志。

尚待人工验证实际滚动、高亮可见性、按钮和 Esc 返回位置，步骤见 mac-beanpod/WENJIAN.md。未做设备、模型、发布或完整应用运行验收。
