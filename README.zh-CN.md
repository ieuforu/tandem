<p align="center">
  <img src="Assets/Tandem.svg" width="96" height="96" alt="">
</p>

<h1 align="center">Tandem</h1>

<p align="center">
  <strong>为 Codex 打造的原生 macOS 工作区</strong><br>
  切换项目时保留草稿和阅读位置，在回复里直接操作 GenUI 卡片。
</p>

<p align="center">
  <a href="README.md">English</a> · 简体中文 ·
  <a href="#快速开始">快速开始</a> ·
  <a href="#在回复里试用-genui">试用 GenUI</a> ·
  <a href="docs/guide.md">使用手册</a> ·
  <a href="docs/development.md">安装与开发</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/tandem-dark.png">
  <img src="docs/images/tandem-light.png" width="100%" alt="Tandem 主窗口示例，左侧按项目整理会话，右侧是播客睡眠定时器的设计讨论和选项对照表">
</picture>

Tandem 用 SwiftUI 和 AppKit 构建，通过本机的 `codex app-server` 连接 Codex。代码审查意见写到一半，可以先切去另一个项目看测试结果。切回来时，草稿还在，对话也停在刚才读到的地方。

应用界面和详细手册均为中文。下方的截图和动图使用模拟数据。

## 快速开始

- **运行：** macOS 14+，已安装并登录 Codex CLI。
- **从源码构建：** Xcode 26+、macOS SDK 26+、Swift 6。

先退出其他 Tandem 实例。纯 Swift 构建无需 Rust 或 Node.js。在仓库根目录运行：

```sh
TANDEM_RUST=0 ./build.sh build
open build/Tandem.app
```

按 **⇧⌘N** 选择项目文件夹，开始对话。新目录默认只读。草稿和附件在本机[未加密保存](#权限与隐私)。

也可以改用默认命令 `./build.sh build`：检测到 Cargo 时静态链接 Rust 解码器（首次构建需下载依赖），否则使用 Swift。两种方式生成的应用都只做本机临时签名，未经 Apple 公证。

[全部快捷键](docs/guide.md#快捷键) · [斜杠命令](docs/guide.md#斜杠命令) · [构建与热更新](docs/development.md#从源码构建) · [运行测试](docs/development.md#测试)

## 在对话里工作

以播客的睡眠定时器为例。点击截图可放大，也可以直接看[GenUI 演示](#在回复里试用-genui)。

<table>
<tr>
<td width="50%" valign="top">
<a href="docs/images/genui.png"><img src="docs/images/genui.png" alt="睡眠定时器的交互预览，已选 30 分钟，也可以选本章结束"></a><br>
<strong>GenUI · 交互预览</strong><br>
在回复里试用<a href="docs/guide.md#交互预览">离线组件</a>。把 30 分钟切到「本章结束」，倒计时随之更新。
</td>
<td width="50%" valign="top">
<a href="docs/images/context-details.png"><img src="docs/images/context.png" alt="上下文已用 68%，虚线标出 75% 压缩阈值。点开查看完整工具排行"></a><br>
<strong>Context · 上下文</strong><br>
点<a href="docs/guide.md#上下文与压缩">上下文</a>看压缩线和工具排行。总量由 Codex 上报，各项占比由本机估算。
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/usage.png"><img src="docs/images/usage.png" alt="账号周额度已用 21%，还剩 79%，下方为本机近七天的每日 token 用量"></a><br>
<strong>Weekly Usage · 周用量</strong><br>
点<a href="docs/guide.md#账号额度与用量">本周已用</a>看剩余额度和重置时间。柱状图可切换本机 7 天和账号 30 天用量。
</td>
<td valign="top">
<a href="docs/images/agents.png"><img src="docs/images/agents.png" alt="子代理树显示八项任务已完成三项，播放控制和睡眠定时器仍在运行"></a><br>
<strong>Subagents · 子代理</strong><br>
按 ⌥⌘1 展开动态里的<a href="docs/guide.md#子代理与工具">子代理树</a>。音量淡出还在做，回归测试正在等。
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/review.png"><img src="docs/images/review.png" alt="在音量淡出代码下写批注，提醒处理用户打断播放的情况"></a><br>
<strong>Git Review · 批注</strong><br>
按 ⌥⌘3 看<a href="docs/guide.md#差异与批注">代码差异</a>。在改动旁写批注，跨文件的意见可以一起加入草稿。
</td>
<td valign="top">
<a href="docs/images/file.png"><img src="docs/images/file.png" alt="在 SleepTimer.swift 中选中第八行，工具栏提供引用选区按钮"></a><br>
<strong>文件预览与引用</strong><br>
点回复中的<a href="docs/guide.md#文件与图片">源码链接</a>跳到对应行。选中代码按 ⌘↩，文件名、行号和原文一起进入草稿。
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/commands.png"><img src="docs/images/commands.png" alt="输入斜杠后显示 fast、compact 和 model 三个命令"></a><br>
<strong>斜杠命令</strong><br>
输入 <code>/</code>，用方向键选择<a href="docs/guide.md#斜杠命令">命令</a>。按回车切换 Fast、压缩上下文或打开模型列表。
</td>
<td valign="top">
<a href="docs/images/models.png"><img src="docs/images/models.png" alt="模型列表选中 6.3 Astra，闪电表示 Fast 已开启，推理强度为 high"></a><br>
<strong>模型与推理强度</strong><br>
用 <code>/model</code> 筛选<a href="docs/guide.md#模型与推理强度">模型</a>，点 <code>high</code> 调整推理强度。闪电表示 Fast 已开启。
</td>
</tr>
</table>

## 在回复里试用 GenUI

在 Tandem 仓库里开一个会话，把下面这段话发给 Codex。

> 用 `$tandem-genui` 做一张睡前播客卡片。用模拟数据对比近 7 天和近 30 天的收听时长，再加一个滑块，让我看看每晚定时 30 分钟，一周最多能听多久。

回复完成后，卡片会自动展开。切到「近 30 天」看趋势，沿折线移动查看每天的读数。把定时从 20 分钟调到 30 分钟，每周上限就从 140 分钟变成 210 分钟。

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/podcast.png">
    <img src="docs/images/podcast.gif" width="480" alt="睡前播客卡片在 7 天柱状图与 30 天折线图之间切换，调节定时滑块后每周收听上限随之变化">
  </picture>
</p>

*演示使用[示例数据](GenUI/examples/podcast.json)，由离屏 WebKit 窗口自动操作。录制时按实际经过的时间推进隐藏窗口暂停的 CSS 动画。也可以[查看静态图](docs/images/podcast.png)。*

聊天列表由 SwiftUI 和 AppKit 绘制，卡片在隔离的 WKWebView 中运行。Tandem 用内置的 React、Base UI 和 Tailwind CSS 组件渲染 [Skill](.agents/skills/tandem-genui/SKILL.md) 生成的 JSON。卡片可以离线操作，选择和输入只保留在本地预览中。[支持的交互](docs/guide.md#genui-交互卡片) · [组件构建与维护](docs/development.md#维护-genui)

## 用久了会发现

按住 ⌘，侧栏会显示会话编号。再按 1 到 9 就能切换。按住期间，即使列表刷新，编号也跟着原会话。

<p align="center">
  <img src="docs/images/sidebars.png" width="595" alt="按住 Command 显示会话编号。左侧为按项目分组的贴边侧栏，右侧为按最近活跃排列的悬浮侧栏">
</p>

- **两种侧栏。** 贴边时按项目分组，悬浮时按最近活跃排列。右键点齿轮就能换。macOS 26 起也可以在 Liquid Glass 和磨砂之间切换。
- **回复还没写完，也能补图。** 支持图片的模型可以直接追加截图。想等这轮结束再说，可以先把文字[排进队列](docs/guide.md#补充当前任务或排队发送)。
- **上翻时，消息留在原处。** 新内容继续接收。接力回来可以「从新消息读起」，按 ⌥⌘↓ 直接到末尾。
- **鼠标移开，按钮就收起。** 悬停在回复上才显示复制和完成时间。复制整轮回复会保留 Markdown，跳过工具记录。
- **长对话按需压缩。** 默认阈值是 75%。本机任务成功结束、会话空闲时才会尝试压缩。有草稿或手机已接手时会跳过。

## iPhone 接力（实验性）

**默认关闭，需先开通并配对 Codex Remote。** 使用 Codex CLI 0.180.0 或更新的正式版，在「设置 → 通用」开启「与 iPhone 共用 Codex 后台服务」。等任务完成后退出并重开 Tandem。[接力设置与故障排查](docs/guide.md#iphone-接力)

保持 Mac 唤醒、联网，在 iPhone 的 ChatGPT 中用同一账号选择这台 Mac，打开原会话，接着说「听完这章就停」。退出 Tandem 不会停止共享后台服务。未发送的草稿留在各自设备上。

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/handoff.png">
  <img src="docs/images/handoff.gif" width="100%" alt="接力回放。Mac 提出需求，另一端在同一会话追问，Mac 重开后读到两轮完整对话">
</picture>

*接力回放使用同一个本地 Codex app-server、两个测试客户端和模拟模型。画面是 Mac 端模拟示例，并非真机接力录像。[查看静态图](docs/images/handoff.png)*

## 权限与隐私

首次打开的工作目录默认只读。发送任务后，Codex CLI 按自身配置处理内容。草稿和图片附件以未加密形式保存在本机 `~/Library/Application Support/Tandem/workspace.plist`，恢复备份也包含原始内容。多个实例不会自动合并编辑。[权限与本地存储](docs/guide.md#使用边界)

默认开启[会话自动命名](docs/guide.md#命名与管理会话)。新建 Codex 对话的首轮成功后，命名会额外请求一次模型，消耗模型额度。右键点侧栏的「新对话」按钮即可关闭。

## 许可与第三方声明

Tandem 是独立开发的非官方客户端，与 OpenAI 无隶属关系，也未获其背书。项目采用 [MIT 许可证](LICENSE)。

[OpenAI Blossom](https://openai.com/brand/) 标识归 OpenAI 所有。GenUI 的配色、间距和部分图标来自 [Apps SDK UI](https://github.com/openai/apps-sdk-ui) 0.2.2，见[第三方许可](GenUI/LICENSE-OpenAI)。
