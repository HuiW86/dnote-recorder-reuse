# #194 会议详情与导出验收

## 一次生成与真实文本

使用财政部发布的[国新办 2025 年 1 月 10 日发布会文字实录](https://www.mof.gov.cn/zhengwuxinxi/caizhengxinwen/202501/t20250110_3951525.htm)，从「今天我们继续」开始取一段连续文字，在完整句子处结束。输入为 4,855 个字符。通过 ReviveKit 的 Summarizer.summarize 调用已配置的 deepseek-v4.1-flash，一次请求返回 191 字纪要和 8 个议题，共 44 条要点。直接用返回的节点导出一张 1848 × 7674 的 PNG。抽查包含政策金额及收支规模的分支，1,500 亿元、3.9 万亿元和 28 万亿元均能在输入中定位。此项使用公开材料验证模型与渲染器；界面验收另用可重复的隔离样本。

## 文件与阅读效果

- [导图 PNG 样例](mind-map.png)为合成会议的完整导出图。[iPhone 截图](iphone-simulator.png)来自 iPhone 17 模拟器的详情页。
- 含 110 段文字的中文稿导出为 3 页 A4 PDF 和 3 张 1190 × 1684 PNG。用本机 Microsoft Word 打开 DOCX，读回正文末段。测试文件未包含个人录音。
- 旧记录分别覆盖无大纲但有栏目、只有摘要，以及重新生成后存在结构化节点的情况。

## 复验入口

在 app/ReviveKit 运行 `swift test --disable-xctest`。MeetingImageExportTests 覆盖跨页正文和屏幕外导图分支。Mac 使用 mac-beanpod/project.yml 生成的 BeanPod scheme 运行 MeetingExportTests。iPhone 使用 app/project.yml 生成的 Revive scheme，在 iOS 模拟器运行 ReviveUITests/MeetingExportUITests。

## iPhone 导出矩阵

在 iPhone 17 模拟器上，分别从纪要、文字稿、改写结果选择 PDF、DOCX、PNG，并从第四栏选择导图 PNG。10 个组合均进入系统分享面板。改写使用本机回环服务提供固定邮件正文。将分享的临时文件读回，核对文字稿中的 4 个时间戳和末句、纪要的栏目与待办，以及导出文件中选定的改写内容。
