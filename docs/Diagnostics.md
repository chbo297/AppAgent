# 真机排查：落盘日志 / 诊断包 / 模拟器自检

> **什么时候读这份**：真机上排查问题、改日志与诊断导出、加工具后补自检项时。


真机上 `print` 看不到，所以 `Logger` 的输出另有一条落盘通道：

- `AppAgentRunLog.shared.install()` 打开 `Logger` 并把格式化后的每一行追加到 `Documents/AppAgent/logs/appagent-<时间>.log`，按 2MB 滚动、只留最近 3 个文件。**`AgentUI` 初始化时自动调用**，宿主零代码；install 幂等，且**不吞掉已有 handler**（宿主原来接了自己的日志系统照旧生效）。未配置宿主 handler 时，控制台只显示警告和错误，DEBUG 和 INFO 仍写入运行日志。
- **模型请求诊断**。按 `request` 关联每次尝试的 `requestMetrics` 和调试级别的 `transferMetrics`。仅记录标识、计数和时长，缺失值不填零。
  - `prepareMs` 为本次迭代开始至调用模型，`providerMs` 为调用模型至流结束，`toolBatchMs` 为整批工具等待。首字 `firstTextMs` 和首次参数片段 `firstArgumentsMs` 均从调用模型起算，已包含在模型耗时内。
  - `requestBytes` 为请求正文字节数。按网络事务查看 `sentBytes`、`receivedBytes` 和连接复用标志 `reused`。`connectMs`、`uploadMs`、`waitMs` 分别为建立连接、请求开始至发送完成、发送完成至开始接收响应的毫秒数。最后一项包含网络和服务端处理时间。
  - `streamMetrics` 按 Responses 的 SSE 事件类型统计次数和 data 的 UTF-8 字节。只保留固定分类，未声明或未识别的事件归入 other。terminal 包含完成、未完成和失败事件。该值不含 SSE 分隔符与协议头，不能与网络事务字节累加。仅凭事件大小不能判断模型推理用时。
- **用量与估算**。以服务商返回的明细为准。OpenAI Responses 的 `inputTokens` 包含缓存读取 `cachedTokens` 和缓存写入 `cacheWriteTokens`，其中长时写入 `cacheWrite12hTokens` 是写入的子集。估算时从总输入扣除读写量，再按实际模型和缓存期限分别计价。`reasoningTokens` 已包含在 `outputTokens` 中。未返回的明细不视为零，日志不代表账单。
- **发送起点**。输入栏点击发送时记录 `[InputBar] sendMetrics`。同一设备单调时钟下，`eventMs` 为触控事件时间（0 表示事件不可用），`uptimeMs` 为进入发送回调后的采样时间。按同一次发送与首轮 `iterationStartMs` 对齐。自动化开始查找按钮、触控、页面 DOM 就绪、界面可见是不同时间点，不可互换。
- 导出在调试面板（会话侧栏的「调试」入口）：面板顶部有显眼的「导出全部数据」按钮，导航栏分享菜单里也有同一项。走 `AppAgentDiagnostics.export`，打出一个 zip：`summary.txt`（环境 + 各项计数 + 包内清单）、`debug-log.txt/.json`（模型调用记录）、`run-logs/`、`sessions/`（会话快照，含每轮工具往返）、`memory/`。
- 诊断包同时带上 `host/<name>/`（宿主用 `AppAgentDiagnostics.registerHostDirectory(name:url:maxBytes:)` 登记的排查目录，例如宿主自己的网络请求记录；各自限额，新的优先，单个文件超限也至少拷最新一个）。宿主还可以用 `AppAgentDiagnostics.registerHostContributor(name:contribute:)` 在导出时机往自己的 `host/<name>/` 写入当时的关键信息（例如开关和计数），补充失败只记在清单里。`summary.txt` 的清单里写明每个目录拷了几个、共有几个。
- zip 不引三方库：`NSFileCoordinator` 的 `.forUploading` 读意图会给出目录的临时 zip 副本，拷出来即可。**这一步阻塞**，所以 `export` 在后台队列跑、回调切主线程，UI 期间显示「正在打包…」。
- 导出前必须 `runLog.flush()`：写入是异步排队的，不 flush 最后几行还在队列里——恰恰是卡住之前那几行。
- **模型报文完整记录（需 Logger 启用、minimumLevel 为 DEBUG，且 `Logger.logsProviderPayloads = true`，默认关闭）**：
  关闭时只记 `phase=request_size`（请求字节数、消息数、工具数），HTTP 状态、错误正文与结束路径照常记录。
  默认关闭的原因：请求体带全部历史与 base64 截图，真机实测单次 1.1 MB，每次整段脱敏、分 534 块写盘，
  响应按 token 每行记两条，叠加起来明显拖慢对话。只在排查协议问题时打开。
  对话列表滚动诊断 `ChatScrollTrace` 同理，由 `Logger.logsChatScroll` 单独开启，默认关闭。
  打开后：内置 provider 的三种协议统一记录实际发送的 JSON body、HTTP 状态与请求标识，以及解析前收到的每条响应文本。`phase=request/response_line/http_error_body` 保留完整正文，末帧、未知格式和解码失败不会因解析分支而漏记；`sse_flush/eof/stream_error` 标明结束路径。记录的是应用层文本，不是 HTTP 抓包：不包含认证头、Cookie、URL query，也不保留网络换行字节的差异。
- 每次请求都有 `request=<UUID>`，可从 `debug-log` 的 `requestId` 对应到原始报文；长正文按 `part=i/N` 分块，`payload=` 后是 JSON 字符串，逐块 JSON 解码后按序拼接即可还原脱敏后的全文。响应另按 `seq` 区分各文本行；`bytes` 是分块前原文的 UTF-8 字节数。**没有 800 字裁剪，但磁盘仍只保留最近 2MB × 3 个文件**，旧请求可能被轮转淘汰。
- 报文日志强制遮盖 API Key、配置中的自定义请求头值及常见凭据字段，即使关闭普通日志脱敏也不放行凭据。其余业务正文会进入诊断包。协议终止缺失或 `unknown` 记为 failure，不再先记 SUCCESS；错误恢复策略不由日志层改变。
- **OpenAI 兼容端点的三个坑**（都是排查的产物）：① 有的端点在流式分片里用 `message` 而不是 `delta`，`OpenAIChoice.delta` 必须是 Optional 并 `delta ?? message` 兜住——非 Optional 时这类分片整块解码失败被静默丢掉，工具调用就这么没了；② 老式 `function_call` 也要收，并到 0 号槽走同一套收尾。`finish_reason=tool_calls` 却 flush 出 0 个调用时会打 warning 并带上原始 chunk；③ **续传分片里 `id` / `name` 是空字符串而不是缺键**（GLM 系 OpenAI 兼容网关实测如此：首片给全名，后续每片都带 `"id":"","name":""`）。`if let` 挡不住空串，覆盖上去就把首片的工具名擦掉，`flushToolCalls` 再按「名字为空」整条丢掉 —— 现象正是 ② 那句 warning + 界面 loading 转一圈没结果。所以 `OpenAIChatCompletionsMapper` 合并分片一律走 `nonEmpty(_:)`：**空值只补不覆盖**；`OpenAIResponsesMapper` 的 `call_id` / `id` 同理。`Tests/Core/AppAgentCoreTests.swift` 用真实分片序列锁住这条。
- **「切后台回来就不动了」在日志里长这样**：`phase=response_line` 在某个时刻停止，随后出现 `streamStalled: iteration=N, idle=…s` 与一条 reason=`transport`、文案「模型响应中断：Ns 没有新内容，按可重试错误处理」的 debug-log failure，紧跟着 `retry`。这说明空闲看门狗判死后重试，机制见 `docs/TurnLifecycle.md` → 打断与恢复；具体网络原因仍需结合原文和传输错误判断。
- `Tests/Core/AppAgentDebugLogTests.swift` 验证长正文还原、强制脱敏、快速轮转及导出；`LLMStreamFailureTests.swift` 验证解析前记录、EOF 尾帧和失败摘要的请求关联。

## 模拟器能力自检（工具回归的主力手段）

`Examples/iOS/Sources/CapabilitySelfCheck.swift` 在真机/模拟器运行时里**直连每个工具的 `execute`**（不经过 LLM），逐项判定通过与否。单元测试拿不到 UIKit 运行时，这里能，所以验证工具改动优先走它。

```bash
Scripts/simulator-selfcheck.sh                 # 自动挑一个已启动的 iPhone 模拟器
Scripts/simulator-selfcheck.sh <device-udid>
SKIP_BUILD=1 Scripts/simulator-selfcheck.sh    # 复用上次构建
```

- 脚本每一步都套了 `gtimeout`（需 `brew install coreutils`）：卡住会直接失败并打印最近日志，不会挂住终端。app 内部每个检查项另有 8s 预算，超时记为失败后继续跑完剩余项。
- 产物：`Documents/AppAgent/diagnostics/selfcheck-report.txt`（含授权 SDK 预览，逐项 ✓/✗ + `total=/ok=/fail=` 汇总，脚本拷到 `/tmp/selfcheck-report.txt`）、`Documents/selfcheck-ui-hierarchy.txt`（未截断的宿主 `ui_hierarchy` + `view_tree`）。授权 SDK/all 的层级另存 `Documents/AppAgent/diagnostics/selfcheck-sdk-hierarchy.txt`，不混入宿主产物。脚本以 `fail=0` 决定退出码。
- 自检在 overlay 挂载**之后**才跑；默认 host 摘要和 full 都必须排除 SDK 窗口，显式授权 `appagent/all` 才包含 SDK。`-run-selfcheck` 同时抑制「尚未配置 API Key」弹窗，避免污染 dump。
- **自检必须把当前 scene 绑到 session 上**（`run(session:)` 开头设 `inspectionSceneIdentifier`）。显示中的 `AgentUI` 由内部 `bindUIState()` 绑定 scene，自检以前不绑，于是 `HostInspectionUIKit.includes` 在 `context.sceneIdentifier == nil` 处就短路返回，**整条场景过滤路径从未被执行过**。懒加载 tab 被误判成「不在本场景」（3 个 tab 报成 1 个）就藏在这个盲区里，活了 4 天没被发现。改这里之前先想清楚：不绑 = 自检跑在一个生产上不存在的配置下。
- 首页「能力自检」按钮在 app 内弹出同一份报告。
- 加新工具时**一并在 `CapabilitySelfCheck` 加一条检查**，用三种期望之一：`.ok`（必须成功）、`.errorContains(...)`（必须以某个错误拒绝）、`.completes`（只要求不挂死，用于依赖真实模型或宿主 UI 的项）。
- **自检必须跑完不留痕**：变更类内省（`view_set` / `view_invoke` / JS `uiSet`）只打在 `installScratchView()` 挂上去的一次性隐藏视图上，绝不改真实 UIKit 视图；`view_activate` 的成功检查必须使用独立、可见、可交互的临时按钮，另用隐藏 scratch 验证拒绝，结束后一起移除；改了全局观感的（深浅色、当前 tab）要复位；剪贴板只清掉自己写的内容；`session` 工具建的一次性会话跑完要删掉（旧版 create → rename → archive → restore 每跑一次就在会话列表里多留一条）。报告里有「临时视图已移除 / 深浅色已复位 / tab 已复位 / 剪贴板已清理」几条守着这个约定。
- **别在 `withBudget` 之外写可能阻塞的调用**。踩过：直接 `UIPasteboard.general.string` 读别的来源写入的剪贴板会触发系统粘贴授权，无人确认时整轮自检卡死（脚本 60s 超时才发现）。所以不去「读旧值再还原」剪贴板，且所有清理动作也一律包在 `withBudget` 里。

## 真机测试待办

放**只能靠手点确认、单测和自检脚本都覆盖不到**的验收项：视觉外观、系统级行为（后台挂起、麦克风、popover 关闭）、以及需要构造特殊运行态才能触发的交互。每条写清「怎么造条件 / 期望看到什么」，**验过就从这里删掉**，否则这份清单会变成没人信的许愿池。

- **撞并行上限的弹窗真的会弹**。把 `RunGovernor(limit: 9)`（`Sources/Core/Session/AISessionManager.swift:28`）临时改成 1，demo 里在会话 A 发一条**不等回复**，切到会话 B 再发。期望：B 这条被拦下，弹出「暂时无法执行更多 / 已经有 1 个会话在运行」，**输入栏里的草稿不丢**，对话里不出现用户气泡。验完把 limit 改回 9。
  用例只锁了弹窗文案（`AppAgentUITests.testConcurrencyLimitAlertNamesRunningCount`）与准入口径（`SessionManageTests.testConcurrencyAdmissionAtLimitNine`），**「撞线 → 真的 present」这条接线没有用例覆盖**，只能手点。
- **发送 / 停止按钮按下不变暗**。图标改成了按钮的 image view 子视图（不再用 Catalyst 15 已废弃的 `adjustsImageWhenHighlighted`）。输入草稿并按下发送键时，蓝色实心圆和白色箭头保持原亮度，图标居中，点按范围为整格 40pt。松开后草稿发送一次。
- **demo 首页两个胶囊按钮的外观**（Haptic / 能力自检）。已从 `contentEdgeInsets` / `imageEdgeInsets` 迁到 `UIButton.Configuration`，算出来的差异只有「宽度 +4pt、左内距 12→16」。期望：背景色、圆角、描边、图标字号与标题间距肉眼无变化。
- **切后台再回来能把一轮跑完**。`BackgroundActivity` 的后台执行断言改成了「异步在主线程申请 token + 四态状态盒」。期望：发一条会跑较久的消息，切出去看一眼消息再回来，这一轮继续跑完而不是从头重试；日志里不应出现后台额度被占住不放的迹象。仓库里没有覆盖这条的用例。
- **语音波形跟着音量起伏**。音量事件的 12Hz 节流计数改成了 tap 闭包私有的 `Locked` 盒子。期望：按住说话时波形随声音大小变化、不卡顿；松手再按（重装 tap）第一帧不迟到。
- **iPad 上点 popover 外面关掉废纸篓的操作菜单**。已删掉废弃的 `popoverPresentationControllerDidDismissPopover`，只留 `presentationControllerDidDismiss(_:)`。期望：菜单关掉后表格和右上角按钮立刻恢复可交互（不是一直锁着）。
