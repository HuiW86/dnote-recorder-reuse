# 豆仓 BeanPod

**简体中文** | [English](README.en.md)

[![macOS 26](https://img.shields.io/badge/macOS-26-black)](#开始前要准备的东西) [![MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE) [![Renoise MCP](https://img.shields.io/badge/video-Renoise%20MCP-ff7a1a)](https://renoise.ai/mcp?utm_medium=xcom&utm_source=official)

一个原生 macOS App，用来在电脑上管理 **Anker 录音豆（soundcore，型号 D3200）**。它能把录音拉到本地并转成文字，再整理成纪要和待办，之后可以直接提问。转写在本机完成，录音不上传。

**没有录音豆也能用**：它本身就是一个免费、开源的录音和学习软件。用 Mac 自己录音、导入音频文件、贴播客和视频链接（小宇宙、Apple 播客、喜马拉雅、B 站、YouTube……），在本机转成文字、整理成纪要；听外语播客时点一句就回到那句、单句循环、跟着高亮，还能勾上「英语学习模式」整理出单词分级、短语和难句解析。

> 本项目是个人出于**学习、研究和测试**目的做的开源项目，免费使用，不做任何商业用途。觉得有用的话，欢迎点个 ⭐ **Star** 支持一下，也欢迎提 Issue 和 PR。

[![豆仓宣传片（点开看完整视频）](docs/media/beanpod-promo.gif)](docs/media/beanpod-promo.mp4)

▶ [看完整宣传片（1 分 42 秒，720p）](docs/media/beanpod-promo.mp4)

![总览](docs/screenshots/overview.jpg)

> **特别感谢两位原作者**：录音豆（Anker soundcore 录音豆）的通信协议最早由 **[tacshi](https://github.com/tacshi)** 在 [tacshi/Soundcore](https://github.com/tacshi/Soundcore) 里整理出来；得到 AI 录音卡的协议由 **[Shawn-TKD](https://github.com/Shawn-TKD)** 在 [Shawn-TKD/getseed-ble-protocol](https://github.com/Shawn-TKD/getseed-ble-protocol) 里抓包、分析并验证。没有他们的工作就没有豆仓，详见[致谢](#致谢)。

> 非官方项目，与设备厂商及其合作方没有任何关系，仅用于管理你自己设备上的你自己的录音。产品名和商标归各自的所有者。
>
> 如果本项目的任何内容侵犯了你的权益（代码、协议资料、图片、商标或其它），请在 [Issues](../../issues) 里告诉我们，确认后会第一时间删除或下架。
>
> README 里的截图都是用[示例数据](#示例数据模式)拍的，人名和内容是虚构的。

## 能做什么

**录音豆**
- 搜索并连接录音豆，之后自动回连；查看电量、存储、固件
- 在电脑上开始、暂停、继续、结束录音；在录音豆上按键开始录音，豆仓也能跟上
- 下载录音并自动解密成通用的 `.ogg`。连上就自动同步还没下载的录音，并在窗口顶部说一句（豆仓不在前台时也发系统通知）：有几条新录音在同步、录音都同步过了，或者上次在录音豆里的录音不见了（录音豆同一时间只连一台设备，多半是手机上的录音豆 App 或飞书连过、同步走了）
- 蓝牙下载较慢，长录音可以走 **Wi‑Fi 快传**（约 500 KB/s，过程中电脑会暂时断网约 40 秒）
- 录音时可以打重点标记，回听时能跳到标记的地方

![录音和纪要：左边按天列出所有录音，前面的小标识写着来源；右边是自动整理的纪要和待办](docs/screenshots/notes.jpg)

**得到 AI 录音卡（试验，还没在实机上测过）**
- 也能连得到 AI 录音卡（GetSeed，型号 GSC10）：设备页列出卡里的录音，下载下来进同一个录音库，照常转写、整理、提问
- 连上就自动同步还没下载过的（和录音豆共用「自动下载」开关）；也能从卡上删掉某一条（会先问你，删了不能恢复）
- 不能在电脑上让录音卡开始录音，要在卡上按键录。不做 Wi‑Fi 快传
- 协议来自 [Shawn-TKD/getseed-ble-protocol](https://github.com/Shawn-TKD/getseed-ble-protocol)，见下面的[致谢](#致谢)和 [docs/GETSEED.md](docs/GETSEED.md)

**转写**
- 默认用 [Qwen3‑ASR 0.6B](https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF) 经 llama.cpp 在本机转写，带时间戳，点任意一句就从那里开始听
- 边录边出字：录音舞台里显示实时字幕，可以投屏给现场看
- 没装模型时自动改用系统自带的语音识别；两种都不上传录音
- 也可以用云端转写（兼容 OpenAI `/audio/transcriptions` 的服务，比如硅基流动、OpenAI、Groq）；平时用本机，个别转得不准的录音可以在「⋯」菜单里「交给云端重转」
- 模型在设置里一键下载：固定版本、按 SHA‑256 校验，断了从断点接着下，HuggingFace 慢或连不上时自动换国内镜像（hf-mirror、魔搭社区），可以暂停、取消
- 术语与人名词库（glossary.json）：转写时把词库里的写法提示给识别引擎；更新前的纠错词库迁进来后照旧自动替换，在文字稿里改词学到的只作提示

![文字稿：每句带时间和说话人，打过重点标记的那句标红](docs/screenshots/transcript.jpg)

**整理**
- 自动判断场景：会议、访谈、销售、沟通、电话、自媒体、大会、课程、灵感等，每种场景有自己的纪要栏目
- 生成标题、摘要、分栏要点、待办、人物；可以设定你的职业，整理的侧重点会跟着变
- 改写成口播稿、短视频脚本、社媒长帖、公众号、会后邮件；外语内容可以翻译成双语对照
- 分析模型可以自己选：豆仓自带的本机模型（Qwen3‑4B，约 2.5 GB）、本机的 Ollama / LM Studio，或云端服务。内置了小米 MiMo、DeepSeek、通义千问、Kimi、豆包、智谱 GLM、MiniMax、硅基流动、OpenRouter、Gemini、Claude、OpenAI 的地址，选一家、填你自己的密钥就能用；别的兼容 OpenAI 接口的服务选「自定义」。可以设成「云端优先，连不上时用本机」。用本机模型时，文字稿也不出这台电脑
- 云端服务的密钥存在系统钥匙串里
- 处理进度：总览里每条录音在哪一步（转写、整理、排队）、进度条、还要多久，整批预计几点做完；速度按这台 Mac 实际跑出来的自动学习，越用越准

**找回来**
- 总览：待处理、待办、最近的录音
- 知识库：直接提问，回答会标出依据的录音；也可以按时间、场景、人物筛选
- 项目：把多条录音归到一个项目里
- 标签：整理时自动打标签，也可以自己加、删、改名、合并；侧栏列出所有标签，点一下就看带这个标签的录音和素材。自己改过的标签，重新整理时不会被换掉
- 导出 Markdown（带 frontmatter，可以直接放进 Obsidian）和 M4A / WAV 音频
- 从飞书妙记同步：手机上的录音豆 App 先连上录音豆的话，录音会被同步进飞书妙记、录音豆上就没有了。设备页的「飞书妙记」卡片借飞书官方命令行工具 lark-cli 把它们拉回来（已在豆仓的自动认出来，不重复），开着「自动同步」时每 30 分钟查一次。需要先授权，见下面「使用前要知道」
- 逐句回听（听播客学外语）：文字稿里单击一句就从那里播；正在读的那句整行高亮，读过的字跟着进度变深；「单句循环」一直重复这句并记第几遍，「这句再听」播完这句自己停；⌥↑ ⌥↓ 换句、⌥R 再听、⌥L 循环，倍速最低 0.5x。小宇宙、Apple 播客、喜马拉雅的单集链接都实测能导入、转写
- 英语学习模式：英文为主的录音（播客、访谈、课程）在纪要页勾上「英语学习模式」，就按学英语的需要整理：整体难度（CEFR）和词汇分级占比、语速，20～30 个重点单词（音标、词性、等级、释义、原句），短语搭配，难句的译文、结构拆解和语法要点；每个原句都能「听原句」跳回音频。不勾就是普通纪要
- 来源标识：每条录音前面一个小标识，看得出是录音豆、Mac、iPhone、录音卡录的，还是导入的音频或文字；列表上方「来源」下拉可以只看某一种
- 最近删除：从这台 Mac 删掉的录音先放 7 天，文字稿、纪要、标签都留着，可以原样恢复；删完顶上有「撤销」，到期自动彻底删除。从录音豆、录音卡上删除不经过这里

![设备页里的飞书妙记同步：新的默认勾选，已在豆仓的自动认出来](docs/screenshots/feishu.jpg)

![最近删除：放 7 天，能原样恢复](docs/screenshots/trash.jpg)

**别的来源**
- 没连录音豆时用 Mac 录：麦克风、电脑里的声音，或者两路一起
- 导入音频文件，或贴视频、播客链接（YouTube、B 站、抖音、小红书、视频号、微博、喜马拉雅、Apple 播客等）。只用于你有权使用的公开内容
- 视频素材可以连画面一起留着（最高 720p）：默认 5 分钟以内的留，更长的只留声音，导入时也能单独勾选；素材详情里看画面，画面跟着播放条走。设置里能看到画面占了多少空间、一键清理（只删画面，声音和文字稿都留着），只有声音的素材也能事后补下画面
- 语音输入：按住一个键对着录音豆说话，松开后文字打进当前正在用的软件。说过的话记在侧栏单独的「语音输入」里（像输入法的历史：能回听、拷贝、搜索，记着打进了哪个软件），不混进录音列表、不做 AI 整理，重要的可以「转成录音」。原声默认留 30 天、文字一直留着；知识库默认不搜它们，都能在设置里改

![语音输入：像输入法的历史，记着每句打进了哪个软件](docs/screenshots/dictation.jpg)

**多语言**
- 界面支持简体中文（默认）和英文：默认跟随系统，系统不是中文时显示英文；也可以在「设置 → 通用 → 语言」里固定。纪要、标题、待办这些模型写的内容，语言单独设（「纪要语言」，默认跟随界面）
- 界面文字都在 `App/Localizable.xcstrings`（苹果的 String Catalog）。想加一种语言：编译一次，运行 `python3 scripts/i18n-sync.py --lang ja --missing ja.json` 拿到待翻译清单，翻好后 `--apply` 合进去，再在 `App/Language.swift` 里加一个选项。欢迎提 PR

**接上 AI 助手**
- 豆仓自带 MCP 服务和命令行工具，Claude Code、Codex、Claude 桌面版、OpenClaw 可以一键连接。连上后在助手里就能查录音、纪要和待办，也能让助手把内容存进豆仓。详见下面的[接入 AI 助手](#接入-ai-助手)

## 使用前要知道

- 需要 **macOS 26** 和一颗录音豆。iPhone 版在 `Mobile/`，还在试验阶段。
- 录音豆同一时间只能连一台设备。手机连着时电脑搜不到，先关掉手机蓝牙。
- 手机上的录音豆 App 同步过的录音会从录音豆上消失（转进了飞书妙记）。想让豆仓拿回来，开「飞书妙记」同步，一次性准备：
  1. 装飞书命令行工具：`npm install -g @larksuite/cli`
  2. `lark-cli config init --new`，在浏览器里确认，会给你建一个飞书自建应用
  3. `lark-cli auth login --domain minutes`，在浏览器里授权读取妙记
  4. 想拉回**音频**（不只是文字稿）：到飞书开发者后台给这个应用开通权限 `minutes:minutes.media:export`（导出妙记音视频文件），创建版本并发布，再运行 `lark-cli auth login --scope "minutes:minutes.media:export"`。没开的话只拉飞书的文字稿，豆仓照样整理成纪要，但没有音频
- 只在固件 04.92 上测过。只用已经在官方 App 里开通过的设备测过；全新、从没开通过的设备能不能直接连，还不知道。
- 蓝牙下载：26 秒的录音约 7 秒传完，一小时的录音要十几分钟。长录音用 Wi‑Fi 快传。
- 得到录音卡的支持是按公开的协议文档写的，**还没在实机上测过**。它同样只能连一台设备，手机上的得到 App 连着时先关掉手机蓝牙。注意：得到 App 每次连上都会清掉卡里已经同步过的录音，豆仓不会这样做。

## 需要开的权限

第一次打开豆仓会出现上手引导：连接录音豆、下载转写模型、选整理纪要的模型、检查权限、可选功能，一步一页，每一步都能跳过。以后在菜单栏「帮助 → 上手引导」里能再打开。

![上手引导的权限一步：每项写了用途，实时显示开没开，没开的点一下直接跳到系统设置](docs/screenshots/onboarding.jpg)

| 权限 | 用来做什么 | 不开会怎样 | 在哪开 |
|---|---|---|---|
| 蓝牙 | 连接录音豆和得到录音卡 | 搜不到设备，只能用 Mac 自己录或导入 | 第一次打开时系统会问；之后在 系统设置 → 隐私与安全性 → 蓝牙 |
| 麦克风 | 用 Mac 自己录音、语音输入时用 Mac 的麦克风 | 不能用 Mac 录音；录音豆不受影响 | 第一次用 Mac 录音时系统会问；系统设置 → 隐私与安全性 → 麦克风 |
| 屏幕与系统录音 | 录电脑里的声音（会议软件、视频） | 只能录麦克风 | 系统设置 → 隐私与安全性 → 屏幕与系统录音；系统提示要重开时重开一下豆仓 |
| 辅助功能 | 语音输入时把文字打进别的软件、监听按住的快捷键 | 语音输入用不了，其它照常 | 系统设置 → 隐私与安全性 → 辅助功能 |
| 通知 | 录音整理好了、录音豆连上并开始同步时告诉你（豆仓不在前台时） | 只在豆仓窗口顶上提示 | 系统设置 → 通知 → 豆仓 |

引导里每一项都有「去打开」，会直接跳到系统设置里对应的地方。另外两项不是系统权限、要你自己准备：

- **转写模型**（约 1 GB）在「设置 → 模型」或引导里一键下载；不想下载可以填云端转写服务的地址和你自己的密钥
- **飞书妙记同步**要装飞书命令行工具并授权，见上面「使用前要知道」

## 开始前要准备的东西

按用途分成「必需」和「用到才准备」。直接下载安装包的话，必需的只有 macOS 26 和 Homebrew；从源码编译还要 Xcode 和 Apple ID。其它的用到再说。

**必需**

| 准备什么 | 做什么用 | 怎么准备 |
|---|---|---|
| 一台 Mac，**macOS 26** | 运行豆仓 | 推荐 Apple 芯片（M 系列）：本机转写和本机整理模型在 Apple 芯片上快得多 |
| **Xcode 26**（只在从源码编译时需要） | 从源码编译豆仓 | Mac App Store 免费下载；装好后打开一次，同意许可、装完附加组件 |
| **Homebrew** | 装编译和运行要用的工具 | 按 [brew.sh](https://brew.sh) 首页那一行命令安装 |
| **Apple ID**（免费的就行，只在从源码编译时需要） | 给豆仓签名，蓝牙授权才不会每次编译后失效 | Xcode → Settings → Accounts → 点「+」登录 Apple ID；下面的「团队号」（Team ID，10 位字母数字）在这里能看到 |

有录音豆（D3200，并且已经在官方 App 里开通过）就能用全部设备功能；没有也能用：Mac 自己录、导入音频、贴链接导入，转写整理都一样。

**用到才准备**

| 准备什么 | 什么时候需要 | 怎么准备 |
|---|---|---|
| 整理纪要用的模型 | 想要摘要、待办、知识库问答（只要文字稿可以不配） | 二选一：① 豆仓设置里一键下载本机模型（约 2.5 GB，不联网）；② 注册一家云端服务拿密钥：小米 MiMo、DeepSeek、通义千问、Kimi、豆包、智谱、MiniMax、硅基流动、OpenRouter、Gemini、Claude、OpenAI 都内置了地址，到对应开放平台注册 → 创建 API Key → 粘进「设置 → 模型」。密钥存在系统钥匙串里 |
| 云端转写（可选） | 不想下载 1 GB 的本机转写模型，或个别录音想转得更准 | 兼容 OpenAI `/audio/transcriptions` 的服务（硅基流动、OpenAI、Groq）或小米 MiMo，同样在开放平台拿密钥 |
| **Claude Code** | 想在 Claude 里直接查录音、纪要和待办（MCP） | 按 [Claude Code 官方文档](https://docs.claude.com/en/docs/claude-code/overview) 安装，用 Claude 账号（Pro / Max）或 Anthropic API 登录一次；然后在豆仓「帮助 → 连接 AI 助手」里点 Claude Code 的「连接」 |
| **Claude 桌面版** | 「做成视频」（把口播稿交给 Claude 做成数字人视频）；或者想在桌面版里问豆仓 | 从 [claude.ai/download](https://claude.ai/download) 下载，登录同一个 Claude 账号；「做成视频」会在它的 Code 页里开新会话，所以桌面版要能用 Claude Code |
| **Renoise 账号** | 「做成视频」要用它生成数字人口播、剪辑包装 | 在 **[Renoise](https://renoise.ai/mcp?utm_medium=xcom&utm_source=official)** 注册（浏览器登录，不用粘 API Key），再把 Renoise 接进 Claude，见下面[用 Renoise 把录音做成视频](#用-renoise-把录音做成视频可选)。生成前会先报价，你确认了才花积分 |
| `yt-dlp` | 贴视频、播客链接导入 | `brew install yt-dlp`；小红书、抖音、视频号的下载器第一次用时豆仓会自动装进独立的 Python 环境 |
| Node.js + 飞书命令行工具 | 手机 App 把录音同步进飞书妙记后，想拉回豆仓 | `brew install node`，再按[使用前要知道](#使用前要知道)里的四步授权 |
| Codex / OpenClaw | 想在它们里面查豆仓 | 装好后在「连接 AI 助手」里一键连接；OpenClaw 还能接微信 |

## 安装

### 方式一：下载安装包（推荐）

1. 到 [Releases](https://github.com/andyhuo520/beanpod/releases/latest) 下载最新的 `BeanPod-x.y.z.dmg`（同时支持 Apple 芯片和 Intel，需要 macOS 26）
2. 打开 DMG，把 BeanPod 拖进「应用程序」
3. 第一次打开时 macOS 会提示「无法验证开发者」：本项目没有付费的 Apple 开发者签名和公证，不是病毒。到「系统设置 → 隐私与安全性」拉到底，点「仍要打开」再确认一次就行。也可以在终端运行：

```bash
xattr -dr com.apple.quarantine /Applications/BeanPod.app
```

4. 本机转写要用 llama.cpp：第一次打开后在「设置 → 模型」里点「安装」（需要先装 [Homebrew](https://brew.sh)）。导入链接要 `brew install yt-dlp ffmpeg`

### 方式二：从源码编译

**1. 准备**

```bash
brew install xcodegen llama.cpp ffmpeg
```

还需要 Xcode 26。导入链接要用到 `yt-dlp`（`brew install yt-dlp`），小红书、抖音、视频号的下载器第一次用时会自动装进一个独立的 Python 环境。

**2. 编译**

```bash
xcodegen generate
```

```bash
xcodebuild -project BeanPod.xcodeproj -scheme BeanPod -derivedDataPath build build CODE_SIGN_IDENTITY="Apple Development" CODE_SIGN_STYLE=Automatic DEVELOPMENT_TEAM=<你的团队号>
```

建议用自己的 Apple 开发证书签名（免费的 Apple ID 也可以，团队号在 Xcode → Settings → Accounts 里找）。不签名也能编译，但每次重新编译后系统都会重新要蓝牙授权，授权前搜不到设备。

```bash
cp -R build/Build/Products/Debug/BeanPod.app /Applications/
```

```bash
open /Applications/BeanPod.app
```

请从「应用程序」文件夹或访达打开，不要在终端里直接运行 App 里的可执行文件，否则会因为没有权限而崩溃。

**3. 第一次打开**

- 会出现上手引导：允许蓝牙权限、连接录音豆、下载转写模型、选整理纪要的模型、检查其它权限（见[需要开的权限](#需要开的权限)）
- 没有 llama.cpp 时，在「设置 → 模型」里点「安装」（用 Homebrew）
- 豆仓会把自带的命令行工具装到 `~/.local/bin/beanpod`，「连接 AI 助手」就是用它

核心逻辑的测试：

```bash
swift test
```

### 示例数据模式

想先看看豆仓长什么样，或者给文档截图、做演示，不想露出自己的录音：

```bash
python3 scripts/make-demo-library.py
```

```bash
open -a BeanPod --args -demo
```

脚本会在 `~/Library/Application Support/BeanPod/Demo/Recordings/` 生成一套虚构的录音库（一家咖啡店团队的周会、访谈、电话、语音输入、最近删除等），声音用 macOS 自带的语音合成，需要 `ffmpeg`。带 `-demo` 启动时豆仓只读这套示例库：不连蓝牙、不开 MCP 服务、不同步飞书，你自己的录音库完全不动。退出后正常打开就回到你自己的录音。

## 接入 AI 助手

豆仓把录音库开放给支持 [MCP](https://modelcontextprotocol.io) 的 AI 助手。助手能做的事：

| 工具 | 作用 |
|---|---|
| `search_recordings` | 按关键词、时间、场景、人物、话题搜录音；不给条件时返回最近的录音 |
| `get_recording` | 取一条录音的完整纪要：摘要、要点、待办、人物、话题，可选附带逐字稿 |
| `list_todos` | 列出所有录音里的待办，默认只列没完成的 |
| `list_topics` | 概览：录音总数和时长，各场景、话题、人物出现的次数 |
| `add_note` | 把一段文字（聊天记录、想法、摘录）存进豆仓，豆仓会当成录音一样整理 |
| `add_audio` | 把这台电脑上的一个音频文件交给豆仓转写、整理 |

前四个只读。后两个不直接改录音库：内容先放进收件箱（`~/Library/Application Support/BeanPod/Inbox/`），豆仓开着时会自动导入并整理。

### 一键连接

菜单「帮助 → 连接 AI 助手」，或者在「设置 → 连接」里，每个助手一张卡片，显示装没装、连没连，可以一键连接、断开、试一下。

| 助手 | 豆仓做了什么 |
|---|---|
| Claude Code | 运行 `claude mcp add --scope user beanpod -- ~/.local/bin/beanpod mcp` |
| Codex | 运行 `codex mcp add beanpod -- ~/.local/bin/beanpod mcp` |
| OpenClaw | 运行 `openclaw mcp add beanpod --command ~/.local/bin/beanpod --arg mcp` |
| Claude 桌面版 | 往 `claude_desktop_config.json` 加一项（改之前先备份成 `claude_desktop_config.backup-by-beanpod.json`）；要先退出 Claude 桌面版，否则它会把改动写回去 |
| Grok Bot 等只认网址的 | 拷贝网址 `http://127.0.0.1:8791/mcp` 填进去 |

网址入口只在豆仓开着时存在，而且只监听本机，别的电脑连不上。

### 手动配置

别的支持 MCP 的工具，按它的格式填：

```json
{
  "mcpServers": {
    "beanpod": { "command": "/Users/<你的用户名>/.local/bin/beanpod", "args": ["mcp"] }
  }
}
```

### 命令行

`beanpod` 本身也是个命令行工具，脚本里可以直接用：

```bash
beanpod search 预算 --from 7d --scene 会议
```

```bash
beanpod todos
```

| 命令 | 作用 |
|---|---|
| `beanpod search [关键词] [--from 日期] [--to 日期] [--scene 场景] [--person 人物] [--tag 话题] [--limit N]` | 搜录音 |
| `beanpod show <id> [--transcript]` | 一条录音的纪要 |
| `beanpod todos [--all]` | 待办 |
| `beanpod topics` | 场景、话题、人物一览 |
| `beanpod add-note 标题 < 文本` | 把文字存进豆仓 |
| `beanpod add-audio <文件>` | 把音频交给豆仓转写整理 |
| `beanpod mcp` | 作为 MCP 服务运行（stdio） |
| `beanpod serve [--port 8791]` | 作为 MCP 服务运行（HTTP） |

日期可以写 `2026-11-12`、`today`、`yesterday`、`7d`。

### 在微信里问豆仓

通过 [OpenClaw](https://github.com/openclaw/openclaw) 和它的微信插件，可以在微信里问豆仓里的录音和待办。先在豆仓里把 OpenClaw 连上，再按 OpenClaw 的说明装微信插件、扫码登录，并给它配一个模型。

### 用 Renoise 把录音做成视频（可选）

录音的「改写」页里，口播稿可以一键「做成视频」：豆仓在 Claude 桌面版里新开一个 Claude Code 会话，把任务交给 **[Renoise](https://renoise.ai/mcp?utm_medium=xcom&utm_source=official)**（一个能通过 MCP 被 Claude 调用的 AI 视频平台）生成数字人口播，再剪辑、加字幕花字和包装，成片、封面、口播稿自动回到豆仓那条录音下面。

**一次性准备**

1. 在 **[Renoise](https://renoise.ai/mcp?utm_medium=xcom&utm_source=official)** 注册账号（浏览器登录，不用粘 API Key）
2. 装好并登录 [Claude 桌面版](https://claude.ai/download)
3. 把 Renoise 接进 Claude，按你用的方式选一个：

| 用在哪 | 怎么接 |
|---|---|
| Claude 桌面版 / claude.ai | 设置 → 连接器（Connectors）→ **Add custom connector** → 名称 `Renoise`，地址 `https://renoise.ai/api/public/mcp`，按提示在浏览器里登录 |
| Claude Code | 在 Claude Code 里运行 `/plugin marketplace add ArcoCodes/renoise-plugins-official`，再 `/plugin install renoise@renoise-plugins-official` |
| Codex | `codex mcp add renoise --url https://renoise.ai/api/public/mcp`，再 `codex mcp login renoise` |

装好后在 Claude 里问一句「查一下我的 Renoise 余额」，能查到就连上了。最新的接入方法以 [renoise.ai/plugin](https://renoise.ai/plugin) 为准。

**用的时候**

- 豆仓打开「做成视频」时会先检查 Claude 桌面版和 Renoise 在不在
- 生成前 Claude 会先给出报价（要花多少积分），你在 Claude 里确认了才开始；不确认不花钱
- 一个主播。豆仓内置两位示例主播（AI 生成的虚构人物，「示例 · 职业装」和「示例 · 居家」），第一次用某位示例主播做视频时，会先把它的照片传到你自己的 Renoise 账号（不花积分）。想让「你」来讲，就点「添加主播」，上传一张你自己的正面半身照，或者填一个你 Renoise 账号里已有的人像素材编号；添加时要确认「这是我本人，或者我已获得照片中本人的授权」。Renoise 会在生成时审核人像；如果审核状态是「审核中」或「没通过」，卡片上会标出来，这个主播暂时不能用

主播记录和缩略图存在 `~/Library/Application Support/BeanPod/Hosts/`。从豆仓移除主播不会删除 Renoise 账号里的素材。

连接页底部的「创作工具」卡片可以帮你安装、登录 Renoise 命令行。

助手拿到内容后怎么处理，取决于那个助手和它用的模型服务。

## 隐私

- 录音、文字稿、纪要都保存在这台 Mac 上：`~/Library/Application Support/BeanPod/`
- 转写默认在本机进行。只有你选了云端转写（或对某条录音点了「交给云端重转」）时，录音才会发给你配置的那家服务；只有你配了云端整理模型时，文字稿才会发给那家服务
- 豆仓不收集任何使用数据，也没有自己的服务器

## 代码结构

```
Sources/BeanKit/   协议与音频，不依赖界面，可单独测试
  Frame.swift        帧的编码、校验、重组
  Commands.swift     命令
  Models.swift       设备信息、录音列表的解析
  GetSeed.swift      得到录音卡的帧、命令、列表、下载拼接，以及从 Ogg 文件里取 Opus 包
  Crypto.swift       密钥协商、文件解密、切片解析
  OggOpus.swift      把裸 Opus 帧装进 Ogg 容器
  OpusDecoder.swift  解码成 WAV
Sources/beanpod/   命令行工具与 MCP 服务（随 App 打包在 Contents/Helpers）
Shared/            Mac 和 iPhone 共用：蓝牙、录音库、转写与整理流程、知识库
App/               Mac 界面与 Mac 专属功能（Wi‑Fi 快传、链接导入、刘海面板、连接 AI 助手等）
  SocialDL/          小红书、抖音、视频号等平台的下载器（Python）
Mobile/            iPhone 版界面（试验中）
docs/PROTOCOL.md   录音豆的协议笔记，逐条标注了来源
docs/GETSEED.md    得到录音卡的协议摘录与出处
design/            界面设计稿与「小豆」形象素材
docs/screenshots/  README 截图（示例数据）
docs/media/        宣传片与预览动图
scripts/           示例录音库生成脚本
```

运行日志在 `~/Library/Logs/BeanPod.log`。

## 协议

[docs/PROTOCOL.md](docs/PROTOCOL.md) 记录了豆仓与录音豆通信用到的全部协议：帧格式、命令、录音列表、下载与解密、Wi‑Fi 快传。每一条都标了来源：真机实测、对照官方客户端核对，或者取自前人的笔记、尚未独立核实。

得到录音卡用到的协议摘录在 [docs/GETSEED.md](docs/GETSEED.md)，那份协议是别人整理的，出处见下面的致谢。

这些协议是为了让你能在自己的电脑上使用自己的设备而整理的。本仓库不包含任何厂商的代码、固件或密钥，也不包含反编译得到的代码。

## 致谢

录音豆的协议方面参考了 **[tacshi](https://github.com/tacshi)** 的 [tacshi/Soundcore](https://github.com/tacshi/Soundcore) 协议笔记，它是第一个把这台 Anker soundcore 录音豆的协议整理出来的项目，豆仓的设备连接、下载和解密都是在它的基础上起步的。本项目的代码是用 Swift 独立编写的，没有使用该项目的代码；在真机上核对时发现并修正了其中几处字段含义，详见协议笔记。

得到 AI 录音卡的协议全部来自 **[Shawn-TKD](https://github.com/Shawn-TKD)** 的 [Shawn-TKD/getseed-ble-protocol](https://github.com/Shawn-TKD/getseed-ble-protocol)（MIT 许可，Copyright (c) 2026 Shawn-TKD），原作者用实机抓包和固件分析整理并验证了这份协议。豆仓按那份文档用 Swift 从零实现，没有使用该项目的代码；许可声明见 [NOTICE](NOTICE)。

转写模型是 Qwen3‑ASR（GGUF 版来自 [ggml-org/Qwen3-ASR-0.6B-GGUF](https://huggingface.co/ggml-org/Qwen3-ASR-0.6B-GGUF)），本机推理用 [llama.cpp](https://github.com/ggml-org/llama.cpp)。

## 许可证

[MIT](LICENSE)
