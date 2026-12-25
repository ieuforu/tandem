## Codex 消息从管道到屏幕

1. `RPC.startReading` 在后台读取 JSONL，半行留到下一次读取。完整行立即处理，首条增量无需等待凑批。
2. 启用 Rust 时，`CodexWire` 通过 [C 接口](../RustCore/include/tandem_wire.h) 批量解析 Codex 正文、命令输出、计划三类增量。缓冲区由 Swift 持有，Rust 在调用返回前写完。一次最多 64 KiB 或 512 行，任一容量不足或返回值校验失败时整批交给 Foundation，成功校验前不会分发任何事件。
3. 连续增量每组最多 64 条，一次切到主线程，按原顺序逐条交给 Chat。遇到请求 ID、审批、完成、额外字段或其他格式时，先处理前面的增量，再交给原解析器处理该行。历史分页仍在后台展开。Antigravity 全程沿用原解析器。
4. 会话、轮次校验、最终内容覆盖和显示时机由 Swift 管理。Rust 静态库不读写会话或文件。开发版只在 TandemCore 链接一次，换核心需要重启。可用 `TANDEM_RUST=0 build/Tandem.app/Contents/MacOS/Tandem` 让含 Rust 的程序在本次启动走原路径。

`Tests/wire.sh` 用同一优化构建交替跑两条路径。每组计时从写入测试管道到 Chat 收到批尾标记并提交文本，包含解析、调度和合批，不含模型、布局和屏幕合成。`Tests/performance.sh` 另用隔离的 app-server 验证历史和重连，再向原生窗口写入合成事件，检查上翻阅读与中文组字。

## 流式回复和时间线

- `Chat` 按事件顺序更新模型。可见对话通过 `NSView.displayLink` 合批，目标 60 Hz，空闲暂停。没有显示源时约 16 ms 提交一次，已绑定但收不到刷新时约 40 ms 兜底。收到最终内容、断线和结束前会先提交待处理文本。
- `FeedScroll` 把滚动、内容变化、行高、视口和预排版放进同一主线程队列。布局时收到的新请求合并到下一次处理。队列合并显示请求，模型仍接收每个事件。已测量范围内的行复用现有视图。行高回调按挂载行的索引和 ID 核对。
- 连续追加只更新回复末段。上翻时，若整个可变分片位于视口下方 80 pt 以外，保留最后一次渲染版本。滚回距分片 160 pt 以内或跳到底部时补齐。服务端修正、插入历史和阶段变化会立即核对。连续工具输出只重分组当前轮尾部工具。遇到跨轮、生成图片和非尾部修改时重新核对完整列表。
- 按滚动方向预取最多五段已完成的回复，单段最多 16 KiB。用一个后台任务预解析 Markdown，结果进入有上限的内存缓存。取消过期任务，缓存未命中时直接解析，字体、视图和行高仍由主线程处理。
- 输入框发出问题后，临时预览只保留到本地消息入列。交错的命令输出从末尾查找目标，长代码块从上次扫描完的行继续检查围栏，服务端改写时重置。
- 分页时，若原页以用户问题开头、新旧回合互不重叠且视图只差这一版，空闲时间线只为新增页构造行，复用已显示的内容。遇到重复 ID、跨页回合、运行中或并发修改时完整重建。去重和重算纵向偏移仍会遍历历史。`Tests/prepend.sh` 在计时外逐行对照全量结果并检查阅读锚点。
- `Sources/CodexWire.swift`、`Streaming.swift`、`ReplyMarkdown.swift` 和 `TimelinePolicy.swift` 不依赖 AppKit，可单独用 iOS SDK 检查。显示时钟与视图由 macOS 端提供。iOS 类型检查不含 Rust 目标链接或真机验证。

调度设计参考 [Lody 的滚动处理](https://github.com/LodyAI/lody-ios/blob/610e1353b71c87dd1501155adcad26f1ef90485c/packages/LodyKit/Sources/LodyKit/Chat/LodyChatView%2BScroll.swift) 和 [Telegram 的列表事务队列](https://github.com/TelegramMessenger/Telegram-iOS/blob/4334a025cfdfcbf10ed5d98d5f07914797e7c19f/submodules/Display/Source/ListViewTransactionQueue.swift)。

`Tests/stream.sh` 和 `Tests/tool-stream.sh` 计时从注入事件到同步更新 FeedScroll，不含网络、等待合批和屏幕合成。`Tests/frame-clock.sh` 在显示器休眠时会明确标记为 SYNTHETIC，不能据此判断物理帧率。

### 本机回放记录 · 2026-12-25

Apple Silicon，Swift 6.4，基于 `31e2fb9` 的本地改动。管道测试在同一可执行文件中切换解码和分发方式。输入框测试把同一个模拟服务接到改动前后的界面。分页测试在同一构建内交替插入历史，每次从 1,000 条消息开始，连续插入 5 页，每页 20 条。

| 测试 | 对照 | 本次结果 |
| --- | --- | --- |
| 管道到 Chat，单条 P95，各 400 批 | Swift 0.085 ms | Rust 解析和合批 0.053 ms |
| 管道到 Chat，32 条 P95，各 400 批 | Swift 0.465 ms | Rust 解析和合批 0.079 ms |
| 输入框发送后，可见追加、离屏延迟、工具组更新命中次数 | 每组 0/50 | 每组 50/50 |
| 历史前插同步耗时，15 页中位数 / 最大值 | 全量 10.05 / 23.19 ms | 局部 8.71 / 18.54 ms |

分页回放的阅读锚点最大偏差为 0 pt。用 `-O -whole-module-optimization` 链接 Rust 重跑 `RecentBench` 和 `ScrollTest`，100 次热切的同步 P95 为 7.07 ms。两组各 480 步滚动，图文代码布局 P95 / P99 为 3.44 / 5.59 ms，短消息和工具为 2.84 / 5.87 ms，单步最高 17.79 ms。显示器休眠，未测真实上屏帧率。上述项目计时范围不同，不能相加。

## 版本记录

0.13.0 通过单独的只读 app-server 连接维护 Codex 最近会话索引。缓存位置为 ~/Library/Application Support/Tandem/Recent，按用户和工作区的组合哈希隔离。登录文件的元数据用于快速定位上次验证过的缓存。登录标识不可用时只用服务器结果。索引含标题、路径、时间和置顶 ID。已有的 workspace.plist 仍是设备级的本地草稿。搜索只覆盖已载入的页。

首批 50 条，悬停 150 ms 后最多预读一个最近页。切换时先显示已知内容，停留 65 ms 后连接冷会话。保留三个页面，回收空闲的旧连接，保留 Chat 数据和阅读状态。运行中、审批中或读取历史中的连接不参与回收。窗口激活、唤醒、索引文件变化和真实事件触发校准。账号切换与请求版本分开校验。

Tests/recents.sh 使用独立的临时目录。同步用时含强制布局和显示调用。Tests/sessions.sh 在隔离的 CODEX_HOME 验证跨进程操作和分页。两个测试均不向模型发送消息。

0.12.4 移除消息底部的操作栏及其占位。回复成功只在标题栏显示 1.8 秒，打开历史会话不会重复提示。Tests/activity.sh 检查完成时没有额外的状态行，提示消失时正文高度不变。

0.12.3 修复工具进度与图片重叠。原来同一轮布局中先收到 17 点、再收到 107 点时，后者等于当前高度而被跳过，前者却留在队列里。现在 FeedScroll 只收集需要复测的行 ID，在主队列下一次执行时读取当前视图高度，并在高度确有变化时重新排版。切换窗口、宽度变化或行复用后也不应用旧测量值。

已完成的 imageView 可以读取工作目录内的本地图片和当前用户临时目录内本人拥有的图片。保留原有格式和 32 MB 大小限制。预览按工作目录、工具事件和文件路径区分，复用 ThumbnailStore 的内存缓存，不写入会话。Finder 文件粘贴优先读取图片 URL。Tests/activity.sh 会在独立剪贴板和透明测试窗口中回放延迟的高度通知、临时文件消失、重试、点开预览和多文件粘贴。

0.12.2 优化长对话滚动。FeedScroll 保留一段连续、已测量的消息。在这段范围内移动时只更新滚动位置和滑块。进入尚未测量的上方消息时，按原有可见行和视口的距离校准位置。滚动中优先准备前方，停止后补齐两侧，每侧最多额外保留 32 行，并受视口高度限制。较窄的表格和代码块直接参与排版，超宽才使用横向滚动。

运行 `bash Tests/scroll.sh` 可回放富文本和短进度消息两种对话，每组有 480 次移动。测试在透明窗口中检查可见行、位置偏移、反向滚动、跳转及阅读历史时的追加消息。输出单位为毫秒。`move` 覆盖 NSClipView 移动，`layout` 在此基础上含同步布局与显示调用，`cadence` 还包括等待时间和调度延迟。它们都不能直接换算成屏幕帧率。

0.12.1 修复同一轮中聊天区停在第一条进度的问题。Timeline 直接观察 Chat，FeedScroll 通过 revision 和页面状态过滤无关刷新。Tests/activity.sh 在首条进度绘制后再注入工具、图片和后续消息，逐步验证可见内容。0.12.0 的开发窗口支持热加载这次修复。Codex 单独发送的界面操作结束标记会渲染为状态行，原始消息保留不变。

0.12.0 在 Activity.swift 中保留 Codex 的 commandActions、imageView、fileChange 和 ACP 工具状态。Chat.swift 对实时通知和历史分页共用一套映射。ActivityRows.swift 负责按消息顺序展示操作摘要，展开后保留原始命令和输出。正在执行的操作只计入进度，命令和图片不通过额外的 API 请求推断。旧版进程可以热加载摘要界面，但缺少结构化分类和图片路径，需要在任务结束后退出并从 Dock 重开一次。

运行 `bash Tests/activity.sh` 和 `bash Tests/activity.sh --dark` 可在临时目录用模拟事件验证重复消息、读文件去重、图片展开收起、失败状态、增删行、ACP 更新和窄窗口布局。首行输出测试截图目录，不发送模型请求。

0.11.0 调整了会话视图。Timeline.swift 按浮动输入框的实际高度为底部留白，Selection.swift 使用 NSTextView 处理单段文字和代码选区，Comment 只向当前草稿追加引用。代码在流式生成时或达到 60,000 字节时使用纯文本。Desk.swift 分别记住首页和对话的侧栏状态。Files 面板内切换 Diff。用量栏从共享 Meter 读取服务端返回的 5h 和 7d 剩余额度，不单独发请求。

0.10.0 把 CLI 连接和任务结果分开。Runtime.swift 定义事件和历史合并规则。Chat.swift 负责断线重连、回读、去重和手动重试。返回已打开的空闲 Codex 会话或应用回到前台时，距离上次核对至少 45 秒才重新读取。电脑唤醒时直接核对当前空闲会话。运行中不覆盖流式结果。agy 断线仍需手动重新打开。参见[断线恢复实验](../docs/01-agent-recovery.md)。

开发版新增 runtime 标记。旧核心可加载兼容界面，连接提示和自动恢复要在重启后生效。日常更新建议用 `./dev.sh --defer`。本版本独立构建可用 `./build.sh build`。

0.8 更新会话切换和长对话渲染。Timeline.swift 用 AppKit 管理滚动与可见区域，SwiftUI 绘制消息。最近三页保持挂载，其他页记录消息块和偏移，阅读位置只在当前进程保留。长回复按段落或代码围栏拆分，图片缩略图、Markdown 与代码高亮采用有上限的内存缓存。新版本启动后用只读连接预读至多两个已恢复的 Codex 标签，聊天正文不额外落盘。

Codex 首次读取最近 8 轮，靠近顶部每次取 16 轮，保留加载更早消息的手动入口。Activity 和 Diff 中的会话记录只覆盖已加载的历史。agy 仍使用 ACP 的 session/load。切换 0.7 到 0.8 时，运行中的窗口可热加载新界面，分页、后台解码与流式批量更新需重启进程。

在项目根目录运行 `bash Tests/performance.sh`。用临时 CODEX_HOME 的合成历史验证分页、空快照保护和增量消息，再用透明测试窗口检查滚动、回到底部、工具展开、切换、缩放和缓存淘汰。日志首行标出截图目录。切换计时为本机同步布局与显示调用，前两次构建单列，余下十次取中位数，不含显示器呈现时间。不会发起模型请求。

0.7 增加 Codex 完全访问。选择后会为该工作目录的所有 Codex 会话记住设置，执行范围可以超出项目。旧版自动模式保持项目内可写。切回只读或自动会在下一轮发送时重新提交对应权限，不会取消已启动的命令。系统授权、组织策略和工具自身的确认仍有效。

在 Tandem 项目根目录运行 `bash Dev/check.sh` 可检查脚本、普通版和热更新版 Swift 语法及核心模块类型。缓存写在项目内，不启动窗口或发送消息。完整 SwiftUI 编译和界面交互需另行验证。

Workspace.swift 包含 Activity、Files、Diff 和图片预览。旧版运行中的监听器还不认识这个文件，同时保存 Transcript.swift 即可刷新。Diff 展示当前目录的 Git 改动，和引擎报告的文件事件分开。项目内图片支持独立成行的 Markdown 语法，HTTPS 图片点击后才请求。

日常只从 Dock 的 ~/Applications/Tandem.app 打开。界面源码保存时自动编译并在原窗口更新。开发菜单显示结果。只在受信任的工作区中使用。不要清理 .live，当前安装依赖其中的模块。

改动核心代码后运行 ./build.sh 或 ./dev.sh。构建签名通过才会正常退出旧版并原位交换，旧版移入新构建的 .live/run.*/Tandem.app。若有草稿或正在运行的任务，可取消退出。./build.sh 指定输出目录则只生成独立包，不更新 Dock。

热更新范围包括 Sources/Desk.swift、Transcript.swift、Composer.swift 和 Dev/Factory.swift。滚动位置和选区可能重置。./dev.sh --check 仅供临时副本的模拟测试。

在 Tandem 自身执行核心升级时使用 ./dev.sh --defer，保留当前进程，下次重新打开生效。新增的 Panels.swift 也支持热更新。草稿和会话索引保存在 ~/Library/Application Support/Tandem/workspace.plist，图片与文本均为本地明文，文件权限 0600。关闭会话会清除对应记录。Codex 权限模式按工作目录记忆，首次默认为只读。切回只读会撤销该目录后续回合的自动模式。

会话管理在 Sources/Sessions.swift，侧栏和历史列表右键可重命名或归档，从引擎首页「已归档」恢复。Codex 使用 App Server，agy 的别名和归档索引保存在本机 UserDefaults。运行 bash Tests/sessions.sh 可在临时 CODEX_HOME 下验证改名、归档保护、恢复按钮和重新读取，使用合成会话，无需发送消息。

0.9 的 Weekly Usage 在 Model.start() 启动后台同步。Meter 先读取一次账号快照，之后接收各 Codex 连接的 account/rateLimits/updated，按额度窗口合并。周额度约 15 分钟没有新数据、到达重置时间或请求失败时会补查，账号变化时清空旧额度。FSEvents 监听当前 CODEX_HOME 下的 sessions 和 archived_sessions，WeekIndex 只在内存中记住已读偏移和用量记录。两个弹窗都只展示共享状态，右上角刷新按钮可手动校准。运行 bash Tests/usage.sh 可用模拟推送、真实临时文件和隔离测试窗口验证，不发送模型请求。运行中的旧版需要重启一次才能使用新核心。
