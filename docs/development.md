# Tandem 安装与开发

[中文首页](../README.zh-CN.md) · [使用手册](guide.md)

以下命令均在仓库根目录运行。使用现成安装包时，请先核对来源和签名。

[在本机运行](#在本机运行) · [从源码构建](#从源码构建) · [自动更新](#自动更新) · [在亮屏 Mac 检查滚动](#在亮屏-mac-检查滚动) · [测试](#测试) · [GitHub Actions 与成本控制](#github-actions-与成本控制)

## 在本机运行

在 GitHub Actions 的成功运行中下载 `Tandem-macOS`，解压外层归档和其中的应用压缩包。构建适用于 Apple Silicon，使用本机临时签名，没有 Apple 开发者签名或公证。macOS 可能阻止首次打开。仅在确认来源和内容后，通过「系统设置 → 隐私与安全性」核对系统提示。也可按下方步骤从代码构建。

先等待任务结束，再退出运行中的旧版。首次试用可把新应用放在独立目录，保留原来的开发版。两版使用同一份工作区和草稿，避免同时运行。

### 查找 Codex CLI

Tandem 使用本机已登录的 Codex CLI。从访达或 Dock 启动时，先查 `~/.local/bin`、`/opt/homebrew/bin`、`/usr/local/bin` 和系统目录，再查 Volta、pnpm、`~/.npm-global/bin` 和 nvm 的常用安装目录。nvm 优先使用 `current` 链接，其次按版本从高到低查找同时装有 `codex` 和 `node` 的目录。要固定版本，可以在 `~/.local/bin/codex` 创建指向目标启动器的符号链接。Tandem 不会执行 shell 启动脚本。

## 从源码构建

应用的最低运行版本是 macOS 14。**从源码构建需要 Xcode 26 或更新版本，包含 macOS 26+ SDK 和 Swift 6。** 如果编译器找不到 `GlassEffectContainer`，请用 `xcrun --sdk macosx --show-sdk-version` 检查当前选用的 SDK。

首次试用推荐纯 Swift 构建，不需要 Cargo，也不会下载 Rust 依赖。在仓库根目录运行：

```sh
TANDEM_RUST=0 ./build.sh build
```

生成的 `build/Tandem.app` 是独立的本机临时签名版本，未经 Apple 公证。先退出已打开的 Tandem，再启动这个版本。构建不会更新 Dock。

默认命令 `./build.sh build` 在找不到 Cargo 时使用 Swift；检测到 Cargo 时会编译并静态链接 Rust 解码器，首次可能需要下载锁定的依赖。如果 Cargo 构建失败，脚本会停止，可改用上面的纯 Swift 命令。`TANDEM_RUST=1` 则要求编入 Rust。直接用 SwiftPM 构建时走纯 Swift 路径。

### 维护 GenUI

常规 Swift 构建直接使用预编译的 `Sources/GenUIBundle.swift`，无需 Node 或网络。组件采用 React 19、Base UI 和 Tailwind CSS 4，配色、间距与部分图标来自 [Apps SDK UI](https://github.com/openai/apps-sdk-ui) 0.2.2，许可见 [LICENSE-OpenAI](../GenUI/LICENSE-OpenAI)。修改组件或 Skill 中共享的 `scripts/spec.ts` 后，在 Node 22.18+ 环境执行以下命令。

```sh
(cd GenUI && npm ci && npm test && npm run build && node build.mjs --check)
mkdir -p outputs
node .agents/skills/tandem-genui/scripts/emit.mjs GenUI/examples/usage.json outputs/usage.html
```

脚本只新建文件，输出一行供 Tandem 使用的标记。也可用 [滑块估算器](../GenUI/examples/estimate.json) 试验下拉菜单与联动计算。文件首行是 `<!--tandem-genui:v1-->`，后续是最多 128 KiB 的 JSON。专用格式由 Tandem 解析，在 WebKit 隔离框架内渲染。新版本或非法格式只会显示错误提示。宿主仅接收就绪信号、尺寸与滚动状态。通过 `bash Tests/task-flow.sh` 检查实际 WebKit 交互。

### 版本号

`build.sh` 和 `dev.sh` 共用 `Dev/Version.swift`，按上海时区写入 `yyyy.MM.dd`。本地完整构建从 23、仓库的 `.live/build-number` 和已安装版本中取最大值再加一。并行构建分配不同编号，构建失败可能跳号。`--stage` 和 `--check` 不消耗正式编号。GitHub Actions 独立包使用 23 加工作流运行序号，同一次运行重试沿用原编号。

热更新只替换界面。宿主保留启动时的版本信息，每个界面动态库内嵌编译时的 Git 提交号。无 Git 元数据时仍可构建。运行 `bash Tests/version.sh` 在临时仓库验证编号与热更新的显示，全程不打开窗口。

### 开发版与热更新

日常开发用 `./dev.sh --defer`。它会构建并原位更新 `~/Applications/Tandem.app`，保留正在运行的进程。等任务结束后按 ⌘Q，从 Dock 重新打开。界面代码可在原窗口热更新，核心模块需要重启。安装后的开发版依赖当前源码目录和 `.live/`，请保留它们。

## 自动更新

独立安装版的「关于与更新」可以检查更新。默认关闭自动检查和自动安装。更新包来自 GitHub Actions。开启前请安装 GitHub CLI（`gh`），登录 github.com，并将应用放在本机可写的目录，如 `~/Applications`。可用 `gh auth status` 确认登录状态。开发热更新版沿用源码工作流。

更新只接受 ieuforu/tandem 在 main 分支手动执行且成功的 macos.yml 回归。按运行 ID 和提交匹配未过期的 Tandem-macOS 归档，跳过无包的重复请求或压测。应用比较 SHA-256、标识、处理器架构和递增的构建号，校验本机临时签名。信任来源是 GitHub 仓库及其构建流程，没有独立的开发者身份认证。分支预览包需要手动安装。

可只检查并下载，也可允许在正常退出且无运行任务时安装。替换时保留原应用，下一次启动后可在「关于与更新」显示上一版。需回退时先退出 Tandem，再用上一版替换当前应用。请保留自己的工作区备份。

## 在亮屏 Mac 检查滚动

打开一段长会话，进入「设置 → 性能 → 开始 20 秒采样」。设置窗口暂时隐藏，采样结束后可复制报告。报告分别统计显示回调间隔和内容位置变化间隔，列出进程 CPU 时间、中断唤醒次数、采样起止的内存占用和启动以来的峰值 RSS。不记录消息正文。进程指标无法换算成整机耗电量。

下载同一次运行中的 `DisplayCheck-macOS`，逐层解压后打开 `Tandem Display Check.app`。它使用独立的合成会话，未编入连接 Codex 的进程代码，无需登录。也可以用 `bash Tests/display-check.sh` 构建。与主应用一样，安装前请核对来源和签名。

将窗口置于目标屏幕，开始 20 秒采样。用触控板在消息区连续向上翻，快速滑动后松手，等惯性停止，再反向滑动。采样期间保持窗口在前台。结果可复制，包含惯性事件和滚动中显示回调的间隔。切换屏幕、休眠或焦点丢失会使结果失效。若 120 Hz 样本不足，可检查显示器设置和低电量模式。显示回调间隔无法证明帧已实际呈现。

## 测试

从 [第一篇开发笔记](01-agent-recovery.md) 了解一次断线为什么值得单独建模。[开发说明](../Dev/README.md) 包含各版本变更和调试细节。

### 基础检查与打包

| 命令 | 检查内容 |
| --- | --- |
| `bash Dev/quick.sh` | Linux 或 Mac 上检查语法、草稿与工作区保护、导航、搜索、流式分片、进程通信和 Rust 接口 |
| `bash Dev/check.sh` | 脚本、Swift 语法和核心类型 |
| `bash Tests/live-sources.sh` | 在临时目录验证开发版空闲时停止扫描、合并连续保存、拒绝过期界面以及文件删除后重新监听 |
| `bash Tests/daily.sh` | 在 Mac 上一次检查进程通信、文件与 Git、窗口、收发、用量、刷新和滚动，使用合成会话，无需登录 Codex |
| `bash Dev/package.sh` | 打包 build/Tandem.app，解压后再验签。GitHub 托管的 macOS 环境还会离线启动并检查主窗口 |

### 会话与通信

| 命令 | 检查内容 |
| --- | --- |
| `bash Tests/history.sh --offline` | 在 Linux 或 Mac 上用合成数据检查历史合并、草稿与图片恢复、动态面板连续输出筛选，无需 Codex CLI |
| `bash Tests/history.sh --cli` | 用已安装的 Codex CLI 和隔离的临时目录，检查断线恢复、分页和迟到事件，不发送模型请求 |
| `bash Tests/pipe.sh` | Mac 和 Linux 均可运行。用离线子进程检查空闲连接、断线、图片编码和请求超时。加 `TANDEM_RUST=1` 同时覆盖两种解码路径 |
| `bash Tests/wire.sh` | Rust 单测、混合事件顺序和从管道到 Chat 的两条路径对照，需要 Cargo |
| `bash Tests/shared-server.sh` | 用两个 Swift 聊天客户端、真实 Codex CLI 和本地模拟模型验证接力、断线、草稿、中断与审批。需要 Python 3 和 Codex CLI 0.180.0，可用 `CODEX_BIN` 指定路径。使用临时目录和 Unix 套接字，不连接真实账号或修改配对 |
| `bash Tests/recents.sh --search` | 在 Linux 或 Mac 的临时目录用 Codex CLI 检查分页、归档标题和已加载正文的搜索、重试和账号隔离，不发送模型请求 |
| `bash Tests/recents.sh` | 跨页搜索和恢复、索引超时重连、账号切换、未读提醒、空闲连接回收和草稿重连 |
| `bash Tests/performance.sh` | 隔离的真实 Codex 进程、合成历史、断线恢复、后台切换与滚动 |
| `bash Tests/sessions.sh` | 临时会话的改名、归档和恢复 |

### 输入与窗口

| 命令 | 检查内容 |
| --- | --- |
| `bash Tests/preview.sh --sidebar` | 在 216 pt 窄侧栏检查按项目分组、折叠、长列表跳转与手动滚动，在 macOS 26 及以上检查输入中文时切换样式和材质 |
| `bash Tests/preview.sh --catch-up` | 通过原生窗口点击会话回顾、回底和下一条待回应，检查跨轮隔离、循环定位及草稿和审批保留 |
| `bash Tests/preview.sh --composer` | 在原生窗口粘贴长草稿，检查六行高度上限、调整窗口宽度后的文本与光标、清空后的高度恢复 |
| `bash Tests/image-preview.sh` | 原生窗口验证双击与捏合的焦点、拖动、切图、旋转和实际像素尺寸 |
| `bash Tests/preview.sh --projects` | 检查项目顺序、分页、折叠偏好隔离以及窄侧栏重排后的选中项和草稿 |
| `bash Tests/preview.sh` | 用合成会话检查 ⌘F、⌘K、面板快捷键、选中代码查找、组字关窗、后台收消息、Dock 恢复、按目录新建对话及待发草稿存盘，界面预览保存在 build/previews |
| `bash Tests/task-flow.sh` | Mac 离屏检查交互预览、上下文用量、手动压缩、任务通知、差异批注、子代理状态和连续搜索，使用模拟连接，不打开前台窗口 |
| `bash Tests/send-path.sh` | 用原生输入框发送到模拟服务，检查慢速重连、停止、审批、发送失败恢复、误重发保护和离屏更新 |
| `bash Tests/send-path.sh --headless` | 在 Mac 上用进程内模拟服务检查发送、队列、权限、断线恢复、后台合批和共享消息定位。离屏检查侧栏编号、通知返回与选区恢复 |
| `bash Tests/project-mode.sh` | 在临时目录中检查访问权限确认、草稿转为会话、换号、过期操作和跨进程恢复，不打开应用窗口 |
| `bash Tests/interaction.sh` | 8 个会话同时接收合成回复，离屏回放通知返回、持续输入、上翻和回底。可加 `--paragraph` 测超长单段草稿 |

### 预览与排版

| 命令 | 检查内容 |
| --- | --- |
| `bash Tests/prepend.sh` | 分页前插与全量构建对照，检查阅读位置、重复消息和服务端修正 |
| `bash Tests/activity.sh` | 进度行高度、图片预览与重试、多图粘贴、工具展开与收起，可加 `--dark` |
| `bash Tests/project-reader.sh` | 在 Linux 或 Mac 的临时 Git 仓库检查路径、变更筛选、预览切换、取消、链接、二进制文件和大差异 |
| `bash Tests/markdown.sh` | 后台预排与同步排版的逐行对照、取消、正文和表格选区与复制、稀疏数据及第 500 行的实际绘制 |
| `bash Tests/markdown.sh --headless` | 离屏检查链接点击、静态 HTML 与内嵌图片、Markdown 解析和选区复制，不打开测试窗口 |
| `bash Tests/fence.sh` | 原生窗口中连续追加长中文段落和代码，检查表情、分批闭合、选区、中文组字、横滚和阅读位置 |

### 流式输出与性能

运行 `bash Tests/lab.sh` 可在独立的临时目录里回放长对话和 GenUI。脚本使用合成消息、离线卡片和不可见窗口，结束后清理测试目录。无需打开 Tandem 或登录 Codex。

- `bash Tests/lab.sh --timeline` 在 10 万条消息中回放远跳、反向滚动、历史分页和回底。连续收窄再放大窗口时继续追加消息，检查文字是否换行并恢复、阅读位置偏移及额外全表扫描次数。原来的 `bash Tests/history-stress.sh` 保留仅历史基准的入口。
- `bash Tests/lab.sh --blocks` 在 1 万行代码和 2,000 行表格中直接跳到底部，再反复跳转。分别记录格式化、挂载、首次绘制和后续绘制耗时，检查视口内有文字。表格仍需扫描内容以确定列宽。
- `bash Tests/lab.sh --genui` 分别回放首次加载、流式预热和同进程未预热的两张卡片。预热时间单独计量，比较回复完成至首次量高及展开稳定的耗时。每组往返三次，核对 WebView 身份、卡片高度和底部位置。
- `bash Tests/interaction.sh --profile` 用 Instruments Time Profiler 采集独立测试进程。记录路径见命令输出。另用 Points of Interest 录制时，按 `local.tandem.viewer` 筛选时间线提交、消息投影、行布局、行挂载和滚轮输入。区间不包含会话标识、路径或正文。

后台预排版沿滚动方向最多取 5 条已完成的纯文字段落，每条 768 B 至 32 KiB，候选原文合计最多 48 KiB。宽度、阅读样式或内容变化时丢弃旧结果。主线程只取已经准备好的排版。

Core Text 字形重绘实验默认关闭。可给独立测试进程传入启动参数 `-Tandem.coreTextProse YES`。首次绘制由 TextKit 记录字形位置，仅在符合条件的短正文重绘时复用。选区、临时高亮、彩色字形和 VoiceOver 走原生路径。`bash Tests/markdown.sh --headless` 包含中英文 2× 位图对照。

时间线数据反映同步处理和布局耗时。GenUI 从请求到两张卡片布局稳定的耗时还包含异步等待，不适合与单帧预算直接比较。实际显示效果需通过亮屏采样确认。

| 命令 | 检查内容 |
| --- | --- |
| `bash Tests/edge-bench.sh` | 长历史里的并行命令输出，以及未闭合长代码块的切片耗时 |
| `bash Tests/streaming-core.sh --bench` | Linux 和 Mac 均可运行。检查流式与历史分片、恢复阈值和可选 Rust 解码，测量增量分片耗时 |
| `bash Tests/stream.sh` | 3,001 条消息下的增量刷新、阅读锚点、Markdown 分片、历史插入和服务端修正 |
| `bash Tests/frame-clock.sh --headless` | 用模拟刷新验证同一窗口共用时钟、跨窗口隔离、可见内容先于预取、取消及超时回退。全程不显示窗口 |
| `bash Tests/frame-clock.sh` | 区分屏幕回调、模拟和超时提交，检查纯文字通知范围和切换窗口 |
| `bash Tests/tool-stream.sh` | 并行命令输出、展开状态、全量分组对照、跨轮和生成图片。加 `--headless` 可全程离屏运行 |
| `bash Tests/scroll.sh --headless` | 在不显示窗口的情况下检查缩放、资源回收、帧预算、短距离搜索滚动及滚轮中断、书签和阅读位置 |
| `bash Tests/scroll.sh` | 长对话、反向快速滚动、触控板回弹、隐藏时改宽、阅读位置、长代码和宽表格内定位 |
| `bash Tests/motion.sh --pixel-wheel` | 离屏向原生滚动视图发送 168 个独立像素增量，检查阅读锚点、回底后的惯性和下一次输入。连续手势另用 `--wheel`，仅检查输入框切换可用 `--actions` |
| `bash Tests/soak.sh` | 在隔离目录回放 8 路合成会话，核对流式输出、切换、挂起和关闭后的对象释放。加 `8h` 按系统唤醒时间运行 8 小时，每分钟左右输出一次进程 CPU、唤醒和内存数据。不会保持系统唤醒，不打开窗口或连接账号 |
| `bash Tests/motion.sh --returns` | 编译一次，滚动回底和点击按钮各运行三轮。分别记录同步返回、Core Animation 提交和返回后 200 ms 的主队列等待 |
| `bash Tests/motion.sh --burst --split --flush --memory --backing-trace` | 记录回底前后的常驻内存与位图尺寸，再往返滚动 192 步，检查可见文字和重绘次数。日志里的提交耗时不代表屏幕帧率 |
| `bash Tests/motion.sh --ca-study natural` | 在测试窗口比较首次和后续回底。可选 natural、visible 或 plain，分别检查系统自动提交、主动提交、无表情文本。在 Actions 显式选择发版压测可同时获取三组独立环境的数据 |
| `bash Tests/display-check.sh --self-test` | 检查离线采样工具的窗口、事件统计和解压验签。自动自测不计入真机结果 |
| `bash Tests/motion.sh` | 对比空闲、单条、每批 8 条增量时的主队列等待和滚动耗时。检查反向滚动、连续上翻、正文复用、中文组字、点击回底后的末尾字形、继续输出和视图释放。亮屏时可加 `TANDEM_LIVE_MOTION=1` 采样显示回调 |

### 额度与用量

| 命令 | 检查内容 |
| --- | --- |
| `bash Tests/usage.sh --logs` | Linux 和 Mac 均可离线验证跨日、夏令时、未写完的大记录、文件重写和归档用量 |
| `bash Tests/usage.sh --headless` | 在 Mac 上用临时目录验证额度、月度用量和换号，全程不打开弹窗 |
| `bash Tests/usage.sh` | 在 Mac 上额外检查额度推送、文件监听、反复打开弹窗、暂停刷新和切换账号 |

以上检查无需向模型发消息。其他测试中，`Tests/Smoke.swift` 会发起真实请求，请单独评估后运行。

## GitHub Actions 与成本控制

| 场景 | 实际执行 |
| --- | --- |
| 推送代码到任意分支 | [Quick checks](../.github/workflows/quick.yml) 在 Linux 上检查语法、Swift 共享逻辑、Rust 与两者的接口。纯 Markdown 变更跳过 |
| 向 main 提交 PR | 同仓 PR 复用分支推送的检查。来自 fork 的 PR 只在 Linux 检查合并结果 |
| 手动选择 `regression`（默认） | 1 台 Mac 进行功能检查、原生截图、签名校验与打包，成功后可下载 `Tandem-macOS` |
| 发版前手动选择 `performance` | 只跑压测。1 台 Mac 测会话切换、分片、滚动、回底与长代码，3 台独立 Mac 比较冷启动时的 Core Animation 提交。无应用安装包 |

在 Actions → [macOS regression](../.github/workflows/macos.yml) → Run workflow 选择分支和套件。所有推送和 PR 都不会启动 Mac，提交信息中的 `[ca-study]` 也不会改变调度。旧运行点 Re-run 会沿用旧提交的配置。虚拟机回放不能验证真实 120 Hz 上屏或触控板手感。

相同提交 SHA、相同套件的请求串行处理。Linux 先查 Actions 保留的成功记录，实际跑过的套件直接复用。失败、取消和仅执行去重检查的记录不算通过。没有可用安装包，或同一提交从开发分支快进到 main 需要可信来源的包时，只补构建与包校验。去重检查本身仍会占用少量 Linux 时间。新的合并提交会有新 SHA。

本地执行 `bash Dev/quick.sh` 可完成同一套轻量检查，不消耗 Actions 额度。本地脚本不设置 `TANDEM_CI_SUITE` 时沿用原有完整测试规模。
