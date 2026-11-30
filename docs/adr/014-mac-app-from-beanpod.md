# ADR-014：Mac 端改用 beanpod 的 Mac App，接上 D·NOTE 录音卡（试验）

**日期**　2026-11-30
**状态**　Accepted（试验：对比结束后再定去留）
**来源**　#180；用户 2026-11-30 决定

## 背景

ADR-011 定了 Mac 版用原生 macOS 目标 `app/ReviveMac`，和 iPhone 共用 `ReviveKit`，界面自己写。到 2026-11-30 它约 860 行：两栏窗口、导入、搜索、播放、转写和纪要；连录音卡只在调试版里有（#166）。

同一天 iPhone 界面照 beanpod 改版（#176、#178）后，用户决定：Mac 端不再自己写界面，直接用 beanpod（andyhuo520/beanpod，MIT，Mac 优先、约 1.37 万行）的 Mac App，在里面接 D·NOTE。iPhone 继续用闻笺自己的界面。两端在实际使用中对比，再决定往哪一端投入。

约束：

- 硬规则 1～4、7 在 Mac 上一样要守，而 beanpod 不知道这些规则，它的总对象 `BeanStore` 用 JSON 文件存录音，测试只覆盖协议库
- beanpod 要求 macOS 26；用户的 Mac 是 macOS 27
- Mac 上连卡的授权问题（任何设备都能读卡，#166）还没解决

## 候选方案

**A. beanpod 放进本仓库的新目录 `mac-beanpod/`，D·NOTE 经 `CardCopyModel` 接入，录音存好后转进 beanpod 的录音库（采纳）**
- 优点：卡这一侧全是 iPhone 在用、有测试的代码（只读复制、断点续传、崩溃恢复、固件提示）；beanpod 只多一个桥接目录和十几处改名；旧 Mac 版不动，随时能退回
- 缺点：Mac 上每条卡录音多存一份 Opus（约 0.1 MB/分钟）；beanpod 的 JSON 录音库和闻笺的 GRDB 库不互通，`revive` 命令行读不到 beanpod 里的录音

**B. 在 beanpod 里照它接「得到录音卡」的做法，新写一套 D·NOTE 下载、续传、解密、转换（Gemini 的方案）**
- 优点：录音只存一份
- 缺点：同步流程要在没有测试的代码里重写一遍，硬规则 2（存好才删）和断点续传的边界要重新证明

**C. 删掉 `app/ReviveMac`，把 beanpod 合进 `app/project.yml`**
- 缺点：没有退路；beanpod 的颜色和动画写法过不了 `check-theme.sh`、`check-motion.sh`，部署版本和并发设置也和 iPhone 工程冲突

**D. 单独 fork 一个仓库**
- 缺点：改 `ReviveKit` 时 Mac 端在同一个 PR 里得不到验证

## 决定

采纳 A。

- **代码**：`mac-beanpod/` 是 beanpod `0e883bb` 的 Mac 部分，原样导入为单独一个提交；之后的改动都在它后面的提交里，方便对照上游
- **和原版豆仓分开**：Bundle ID `com.huiw86.revive.macpod`，App 包名 `RevivePod.app`，显示名「闻笺 Mac（试验）」；数据目录、钥匙串、日志、命令行工具（`~/.local/bin/revivepod`）、MCP 名（`revivepod`）和端口（8792）都换掉，原版豆仓可以装在同一台 Mac 上。本机模型目录（`BeanPod/Models`）不换，两边共用下载好的模型
- **D·NOTE**：`mac-beanpod/App/DNote/` 用 `CardCopyModel` 把卡上的录音只读复制进 Mac 上的一个 `ReviveKit` 库（不绑卡、不遥控录音、不删卡），录音提交入库、音频完整后再转进 beanpod 的录音库。转进去的录音只复制、从不自动转写整理（任何构建都一样，`mayProcessWithoutAsking`）：第一次连卡会带来卡上原有的全部录音，beanpod 默认开着的「自动转写并整理」会把它们一次发给云端服务；用户在那条录音上点「转写并整理」才处理。曾经有过的单独开关已去掉：开关在任务进行中关掉时，要在转写、整理、润色、翻译的每一次请求前都拦住，牵涉太广（#181 审查）（来源 `闻笺录音卡`，界面显示「录音卡」；beanpod 原来的「录音卡」改名「得到录音卡」）。只在调试版里有，和旧 Mac 版一样（#166）
- **守规则**：`scripts/check-m1-rules.sh` 检查 `mac-beanpod` 里只有 `App/DNote` 能用闻笺的卡模块，而且那里不能出现删卡、配对、遥控录音、危险命令字和联网。卡号、蓝牙地址、bondId 不写进 beanpod 的日志
- **验证**：`mac-pod-ci` 跑 beanpod 自己的测试、「beanpod 能解码闻笺存的 Ogg」的测试、上面的检查和 Debug 构建；beanpod 的两个测试音频不入库（硬规则 4），CI 按上面那个提交从上游下载
- **范围**：只给用户自己用，用 Xcode 跑调试版；不换吉祥物，不分发。beanpod 原有的功能（录音豆、得到录音卡、飞书、语音输入、做视频、链接下载等）原样保留

ADR-011 不作废：`app/ReviveMac` 照常构建，对比结束后再决定留哪一个；那时如果去掉 `app/ReviveMac`，ADR-011 的界面层部分改为由本文取代。

## 后果

- 正面：
  - Mac 端立刻有了完整的 beanpod 体验，开发量是十几处改名加一个约 300 行的桥接目录
  - 卡的同步、只读复制和固件提示全部沿用 iPhone 有测试的代码
  - iPhone（闻笺自己的界面）和 Mac（beanpod 的界面）可以直接对比
- 负面：
  - Mac 上两个录音库：闻笺的同步库只存卡录音和同步状态，beanpod 的库是用户看到的那个；`revive` 命令行和 MCP 默认读旧 Mac 版的库，要读前者用 `--library` 或 `REVIVE_LIBRARY` 指到 `RevivePod/DNote`，beanpod 自带的 `revivepod` 读后者
  - beanpod 的存储层没有测试；它的 AI、转写、纪要和闻笺是两套，两端结果会不同（这也正是要对比的）
  - 想对外发布时，要先去掉豆仓的品牌（吉祥物、文案）、解决读卡授权（#166）、做签名公证
- 反悔成本：删掉 `mac-beanpod/`、`mac-pod-ci.yml` 和 `check-m1-rules.sh` 里对应的一段即可；`app/ReviveMac` 和 `ReviveKit` 都没改。Mac 上 beanpod 库里的录音要导出才能带走

## 实施记录

- 2026-11-30：第一步合入（#180）：导入、改名、D·NOTE 桥接、检查、CI。真机验证（同一张卡，Mac 复制、播放、转写，iPhone 绑定不受影响）由用户在 Mac 上做，证据进 `evidence/`
