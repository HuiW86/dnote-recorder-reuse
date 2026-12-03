# 闻笺 Mac（试验）

beanpod（andyhuo520/beanpod，MIT，commit `0e883bb`）的 Mac App，加上 D·NOTE 录音卡。为什么这样做、和原版有哪些不同，见 `../docs/adr/014-mac-app-from-beanpod.md`。原版说明在本目录的 `README.md`。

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

## 和原版豆仓分开的地方

可以和原版豆仓装在同一台 Mac 上：录音在 `~/Library/Application Support/RevivePod/`，日志在 `~/Library/Logs/RevivePod.log`，命令行工具是 `~/.local/bin/revivepod`，MCP 服务名 `revivepod`、端口 8792。只有本机模型（`Application Support/BeanPod/Models`）两边共用。
