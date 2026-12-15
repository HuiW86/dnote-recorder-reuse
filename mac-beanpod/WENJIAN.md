# 闻笺 Mac（试验）

beanpod（andyhuo520/beanpod，MIT，commit `0e883bb`）的 Mac App，加上 D·NOTE 录音卡。为什么这样做、和原版有哪些不同，见 `../docs/adr/014-mac-app-from-beanpod.md`。原版说明在本目录的 `README.md`。

## 纪要速览（#279）

在纪要页展开「纪要速览」，切换「商务」和「技术」。商务优先显示报价、合同、交付等要点，技术优先显示方案、性能、接口等要点。分类根据中文标题和正文关键词，可能漏分。展开「其他要点」可读剩余内容。两种视角都沿用导图的三级编号和标题路径。旧版平铺纪要保留原层级，仅有摘要时继续显示摘要。

技术对比逐条保留纪要原句，缺失的数值和单位留空，不换算、不推断优劣。「建议与讨论」单列，只有句首显式标注“承诺：”且未命中疑问、否定等提示词才归入「原文标注的承诺」。这些标签供查阅，重要信息仍需核实。

「时间轴」按每条要点首次匹配的完整日期排序，支持 2028-02-29 和 2028年2月29日。仅有相对日期、月日或无效日期时不展示时间轴。速览不修改纪要、不调用模型、不创建日历事件。

## 在自己的 Mac 上跑

要 macOS 26 或更新、Xcode 26、XcodeGen（`brew install xcodegen`）。

```bash
cd mac-beanpod
xcodegen generate
open RevivePod.xcodeproj
```

在 Xcode 里选 `BeanPod` 方案、`My Mac`，点运行。**D·NOTE 只在调试版里有**（读卡授权还没解决，#166）。

## 连 D·NOTE 录音卡

1. 从总览或侧栏打开「设备与同步」，在「录音卡」卡片点「连接录音卡…」
2. 如果 iPhone 正连着这张卡，先在 iPhone 的「录音卡」页点「断开连接」
3. 按一下卡上的录音键唤醒它，在列表里点「连接」

连上后卡上的录音自动复制过来（第一次连接时是卡上原有的全部录音），出现在录音列表里，来源是「录音卡」。Mac 只复制：不删卡上的录音，不改卡和 iPhone 的配对，也不能从 Mac 开始或停止录音。

复制过来的录音**只复制，不会自动转写，也不会发给任何服务**（「设置」里的「自动转写并整理」只管录音豆等其他来源）。需要时打开那条录音，点「转写并整理」，按「设置」里的方式处理；用云端服务时会把音频或文字稿发出去。

闻笺的 `revive` 命令行默认读的是旧 Mac 版的库。要让它读这里复制下来的卡录音：`revive --library ~/Library/Application\ Support/RevivePod/DNote list`，或设环境变量 `REVIVE_LIBRARY`。beanpod 自己的 `revivepod` 读的是 beanpod 的库（含转写和纪要）。

## 导入和找回内容

- 从总览选择「从文件导入」。提示会报告实际入库的条数和未导入的文件。原文件留在原位置，重试时只选择未导入的文件。
- 录音和链接素材可分别搜索。忘记来源时，在「知识库」里搜原话。点击带时间的命中会在对应记录中从该句开始播放。已有文字稿时，文件可以在生成纪要或配置分析模型前被找到。

## 和 iPhone 共用录音库（iCloud 同步）

「设置 → 连接 → iCloud 同步」，默认关（features.md X31，ADR-017）。打开后这台 Mac 和登录同一个 Apple 账户的 iPhone 用同一个录音库：录音、名称、星标、项目、重点标记、文字稿和纪要双向同步，存在你自己的 iCloud 里，不经过闻笺的服务器。语音输入、只有文字的笔记和最近删除里的录音不上传。iPhone 上永久删除的录音，在 Mac 上只移到「最近删除」。

iCloud 要求 App 用开发者团队签名：`project.yml` 里已设好团队 `NY89JGE95Q` 和 iCloud 容器 `iCloud.com.huiw86.revive`，在 Xcode 里登录这个团队的 Apple ID 后直接运行即可（第一次会自动注册这台 Mac 和描述文件）。没签上时开关下面会提示，其他功能不受影响。

同步库在 `~/Library/Application Support/RevivePod/Cloud`（一个闻笺格式的录音库加 `cloud.sqlite`、`bridge.json`），Mac 录的音频在这里存一份 AAC。

## 和原版豆仓分开的地方

可以和原版豆仓装在同一台 Mac 上：录音在 `~/Library/Application Support/RevivePod/`，日志在 `~/Library/Logs/RevivePod.log`，命令行工具是 `~/.local/bin/revivepod`，MCP 服务名 `revivepod`、端口 8792。只有本机模型（`Application Support/BeanPod/Models`）两边共用。
