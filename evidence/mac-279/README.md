# Mac 商务与技术速览 #279

从 1ac2bf6 独立实现，复用 #275 的 MeetingTree 和 SummaryMarkup。只读展示，未引入 #278 的来源定位代码。日历交接允许推算相对时间，速览要求完整日期，因此仅在速览内筛选显式年月日。

## 隔离验证

- 构建前检查无并行重构建。隔离副本、HOME、临时目录、缓存和 DerivedData，关闭签名。临时清单使用 Package.resolved 对应提交的 GRDB、FluidAudio 和本地 NemoTextProcessing 构件，仓库清单不变。
- XcodeGen 生成工程，BeanPod Debug 正式入口执行 xcodebuild build-for-testing 通过。
- 仅在测试副本将入口替换为空 SwiftUI 宿主，执行 xcodebuild test，限定 BeanPodTests/NotesBriefTests 和 BeanPodTests/SummaryHierarchyTests，11 项通过。全部使用虚构数据。
- 同名三级路径互不覆盖，两种速览与导图逐项一致。对比样本中甲有延迟、乙未测，输出保留原句。旧版平铺和空内容安全。无日期、相对日期、无效日期不生成时间轴，完整日期按先后排序。建议和待确认内容未进入明确承诺组。

## 待人工验收

使用虚构三级纪要切换商务和技术，核对焦点、分组展开、长句换行和导图编号。检查无日期时隐藏时间轴及仅摘要时正常阅读。未验证真实应用交互、设备或模型，CI 结果另记在原单。
