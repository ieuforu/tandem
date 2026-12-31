<p align="center">
  <img src="Assets/Tandem.svg" width="96" height="96" alt="">
</p>

<h1 align="center">Tandem</h1>

<p align="center">
  <strong>A native macOS workspace for Codex</strong><br>
  Switch projects without losing your draft or your place. Try GenUI cards right in the reply.
</p>

<p align="center">
  English · <a href="README.zh-CN.md">简体中文</a> ·
  <a href="#quick-start">Quick start</a> ·
  <a href="#try-genui-in-a-reply">Try GenUI</a> ·
  <a href="docs/guide.md">User guide (中文)</a> ·
  <a href="docs/development.md">Development (中文)</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/tandem-dark.png">
  <img src="docs/images/tandem-light.png" width="100%" alt="Tandem with conversations grouped by project alongside a comparison of podcast sleep timer designs">
</picture>

Tandem is built with SwiftUI and AppKit and connects to your local `codex app-server`. Halfway through writing a code review, switch to another project to check a test run. When you come back, your draft is still there and the conversation is right where you left it.

**The app UI and detailed guides are in Simplified Chinese.** Screenshots and animations use simulated data.

## Quick start

- **Run:** macOS 14+ and a signed-in Codex CLI.
- **Build from source:** Xcode 26+, macOS SDK 26+, Swift 6.

Quit any other instance of Tandem. The Swift-only build needs neither Rust nor Node.js. From the repository root:

```sh
TANDEM_RUST=0 ./build.sh build
open build/Tandem.app
```

Press **⇧⌘N** and choose a project folder to start a conversation. New folders default to read-only. Drafts and attachments are [stored unencrypted on your Mac](#permissions-and-privacy).

Alternatively, the default `./build.sh build` statically links the Rust decoder if Cargo is available (the first build downloads dependencies). Otherwise it uses Swift. Both builds are ad hoc signed locally and are not notarized by Apple.

[Shortcuts](docs/guide.md#快捷键) · [Slash commands](docs/guide.md#斜杠命令) · [Build and hot reload](docs/development.md#从源码构建) · [Tests](docs/development.md#测试)

## Inside a conversation

Follow a podcast sleep timer from design to code review. Click any screenshot for a closer look, or [jump to the GenUI demo](#try-genui-in-a-reply).

<table>
<tr>
<td width="50%" valign="top">
<a href="docs/images/genui.png"><img src="docs/images/genui.png" alt="Sleep timer preview with 30 minutes selected and an end-of-chapter option"></a><br>
<strong>GenUI previews</strong><br>
Try an <a href="docs/guide.md#交互预览">offline component</a> in a reply. Switch from 30 minutes to the end of the chapter and watch the countdown change.
</td>
<td width="50%" valign="top">
<a href="docs/images/context-details.png"><img src="docs/images/context.png" alt="Context at 68% with a dashed line marking the 75% compaction threshold"></a><br>
<strong>Context</strong><br>
Open the <a href="docs/guide.md#上下文与压缩">context meter</a> to see the compaction threshold and a breakdown by tool. Codex reports the total; Tandem estimates each share locally.
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/usage.png"><img src="docs/images/usage.png" alt="21% of the weekly quota used, 79% left, and seven days of local token usage"></a><br>
<strong>Weekly usage</strong><br>
Check your <a href="docs/guide.md#账号额度与用量">remaining quota</a> and reset time. Switch between seven days of local usage and 30 days of account usage.
</td>
<td valign="top">
<a href="docs/images/agents.png"><img src="docs/images/agents.png" alt="Subagent tree with three of eight tasks complete and playback controls and sleep timer in progress"></a><br>
<strong>Subagents</strong><br>
Press ⌥⌘1 to open Activity and expand the <a href="docs/guide.md#子代理与工具">subagent tree</a>. Here the fade-out is still in progress and regression tests are waiting.
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/review.png"><img src="docs/images/review.png" alt="Inline review note asking what happens if the listener interrupts playback during a fade-out"></a><br>
<strong>Git review</strong><br>
Press ⌥⌘3 to inspect the <a href="docs/guide.md#差异与批注">diff</a>. Write inline comments across files and add them to your draft together.
</td>
<td valign="top">
<a href="docs/images/file.png"><img src="docs/images/file.png" alt="Line eight selected in SleepTimer.swift with a button to quote the selection"></a><br>
<strong>File previews and quotes</strong><br>
Follow a <a href="docs/guide.md#文件与图片">source link</a> to the exact line. Select code and press ⌘↩ to add the filename, line numbers and snippet to your draft.
</td>
</tr>
<tr>
<td valign="top">
<a href="docs/images/commands.png"><img src="docs/images/commands.png" alt="Slash menu listing fast, compact and model"></a><br>
<strong>Slash commands</strong><br>
Type <code>/</code>, select a <a href="docs/guide.md#斜杠命令">command</a> with the arrow keys and press Return to toggle Fast, compact context or open the model picker.
</td>
<td valign="top">
<a href="docs/images/models.png"><img src="docs/images/models.png" alt="Sample model picker with Fast enabled and reasoning effort set to high"></a><br>
<strong>Models and reasoning effort</strong><br>
Filter <a href="docs/guide.md#模型与推理强度">models</a> with <code>/model</code>. Click <code>high</code> to adjust reasoning effort. The lightning bolt means Fast is on.
</td>
</tr>
</table>

## Try GenUI in a reply

Start a conversation in the Tandem repository and send this to Codex:

> Use `$tandem-genui` to make a bedtime podcast card. Compare listening time over the last 7 and 30 days using mock data. Add a slider so I can see how much I could listen to in a week with a 30-minute timer each night.

The card expands when the reply finishes. In the example below, switch to the 30-day trend and move along the line to see daily values. Drag the timer from 20 to 30 minutes and the weekly limit goes from 140 to 210 minutes.

<p align="center">
  <picture>
    <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/podcast.png">
    <img src="docs/images/podcast.gif" width="480" alt="Podcast card switching from a seven-day bar chart to a 30-day line chart and recalculating the weekly limit as the slider moves">
  </picture>
</p>

*This automated demo uses [sample data](GenUI/examples/podcast.json) in an offscreen WebKit window. The recorder advances paused CSS animations by the elapsed time. [View the still image](docs/images/podcast.png).*

SwiftUI and AppKit draw the conversation. An isolated WKWebView renders JSON from the [GenUI skill](.agents/skills/tandem-genui/SKILL.md) using bundled React, Base UI and Tailwind CSS. The card works offline, and your selections and inputs stay in the local preview. [Supported interactions](docs/guide.md#genui-交互卡片) · [Building and maintaining GenUI](docs/development.md#维护-genui)

## Working across projects

Hold ⌘ to reveal conversation numbers in the sidebar, then press 1–9 to switch. While you hold the key, each number stays with its conversation even if the list refreshes.

<p align="center">
  <img src="docs/images/sidebars.png" width="595" alt="Command held to show numbered conversations in the docked project sidebar and the floating recent activity sidebar">
</p>

- **Two sidebar layouts.** Right-click the gear to switch between a docked sidebar grouped by project and a floating one sorted by recent activity. On macOS 26+, choose Liquid Glass or a frosted finish.
- **Follow up mid-task.** Add a screenshot while a supported model is responding, or [queue a text message](docs/guide.md#补充当前任务或排队发送) for the next turn.
- **Read at your own pace.** Scroll up without being pulled back down as replies stream in. After a handoff, jump to the first new message or press ⌥⌘↓ to go to the end.
- **Copy a reply.** Hover to see the copy button and completion time. Copying a whole turn preserves Markdown and skips tool logs.
- **Compact long conversations.** The default threshold is 75%. Tandem attempts compaction only when a local task succeeds and the conversation is idle. It skips conversations with drafts or an active phone takeover.

## Experimental iPhone handoff

**Off by default. Requires Codex Remote to be enabled and paired.** Use a stable Codex CLI version 0.180.0 or later. In Settings → General (设置 → 通用), enable “与 iPhone 共用 Codex 后台服务”. Wait for running tasks to finish, then quit and reopen Tandem. [Setup and troubleshooting](docs/guide.md#iphone-接力)

Keep the Mac awake and online. In ChatGPT on iPhone, use the same account, select that Mac and open the same conversation to add “Stop at the end of this chapter.” Quitting Tandem does not stop the shared service. Unsent drafts stay on each device.

<picture>
  <source media="(prefers-reduced-motion: reduce)" srcset="docs/images/handoff.png">
  <img src="docs/images/handoff.gif" width="100%" alt="Simulated replay: a second client follows up in the same conversation and the Mac reopens both turns">
</picture>

*This is a Mac-side simulation, not a recording of an iPhone handoff. Two test clients share one local Codex app-server and a mock model. [View the still image](docs/images/handoff.png).*

## Permissions and privacy

New working directories default to read-only. When you send a task, Codex CLI handles the content according to its configuration. Tandem stores drafts and image attachments unencrypted in `~/Library/Application Support/Tandem/workspace.plist`. Recovery backups also contain the originals. Edits from multiple instances do not merge automatically. [Permissions and local storage](docs/guide.md#使用边界)

By default, [automatic conversation titles](docs/guide.md#命名与管理会话) use one extra model request after the first successful turn in a new Codex conversation. Right-click the new conversation button in the sidebar to turn this off.

## License and third-party notices

Tandem is an independent, unofficial client. It is not affiliated with or endorsed by OpenAI. Licensed under the [MIT License](LICENSE).

The [OpenAI Blossom](https://openai.com/brand/) mark belongs to OpenAI. GenUI uses colors, spacing and some icons from [Apps SDK UI](https://github.com/openai/apps-sdk-ui) 0.2.2. See the [third-party license](GenUI/LICENSE-OpenAI).
