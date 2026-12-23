# 真机排查：落盘日志 / 诊断包 / 模拟器自检

> **什么时候读这份**：真机上排查问题、改日志与诊断导出、加工具后补自检项时。


真机上 `print` 看不到，所以 `Logger` 的输出另有一条落盘通道：

- `AppAgentRunLog.shared.install()` 打开 `Logger` 并把格式化后的每一行追加到 `Documents/AppAgent/logs/appagent-<时间>.log`，按 2MB 滚动、只留最近 3 个文件。**`AgentUI` 初始化时自动调用**，宿主零代码；install 幂等，且**不吞掉已有 handler**（宿主原来接了自己的日志系统照旧生效）。未配置宿主 handler 时，控制台只显示警告和错误，DEBUG 和 INFO 仍写入运行日志。
- 导出在调试面板（会话侧栏的「调试」入口）：面板顶部有显眼的「导出全部数据」按钮，导航栏分享菜单里也有同一项。走 `AppAgentDiagnostics.export`，打出一个 zip：`summary.txt`（环境 + 各项计数 + 包内清单）、`debug-log.txt/.json`（模型调用记录）、`run-logs/`、`sessions/`（会话快照，含每轮工具往返）、`memory/`。
- 新记录的模型回复（含工具调用）通过 `originatingModelRef` 和 `originatingRequestID` 对应实际模型和请求。切模后按消息归属排查。旧消息缺失这两个可选字段时，结合请求日志判断，不能用本轮最终模型倒推全部操作。
- 模型请求失败、工具失败和结果截断分别统计。回放按运行 ID 和调用 ID 补齐缺失的回执状态，保留实录顺序。旧快照的截断依据执行器预算提示识别。
- 离线打开 `tool-replay.html` 查看发起、回执及终止原因。实录来自当前进程，按实际事件先后展示。快照来自导出包内的会话文件，按 turnID 和消息批次还原，标记失败回执，批内顺序不代表实际并发完成顺序。回放不会执行工具。
- 相同 runID 优先用实录，剩余名额补最近的历史轮次。合计最多 64 轮，每轮最多 256 个事件，超限整轮跳过。单个快照损坏不阻塞导出。回放只携带结构化事件及调用 ID，不携带会话 ID、运行 ID、工具名、参数、正文或返回内容。异常格式调用 ID 使用进程内稳定别名。
- 诊断包同时带上 `host/<name>/`（宿主用 `AppAgentDiagnostics.registerHostDirectory(name:url:maxBytes:)` 登记的排查目录，例如宿主自己的网络请求记录；各自限额，新的优先，单个文件超限也至少拷最新一个）。宿主还可以用 `AppAgentDiagnostics.registerHostContributor(name:contribute:)` 在导出时机往自己的 `host/<name>/` 写入当时的关键信息（例如开关和计数），补充失败只记在清单里。`summary.txt` 的清单里写明每个目录拷了几个、共有几个。
- zip 不引三方库：`NSFileCoordinator` 的 `.forUploading` 读意图会给出目录的临时 zip 副本，拷出来即可。**这一步阻塞**，所以 `export` 在后台队列跑、回调切主线程，UI 期间显示「正在打包…」。
- 导出前必须 `runLog.flush()`：写入是异步排队的，不 flush 最后几行还在队列里——恰恰是卡住之前那几行。
- **发送起点**。输入栏点击发送时记录 `[InputBar] sendMetrics`。同一设备单调时钟下，`eventMs` 为触控事件时间（0 表示事件不可用），`uptimeMs` 为进入发送回调后的采样时间。按同一次发送与首轮 `iterationStartMs` 对齐。自动化开始查找按钮、触控、页面 DOM 就绪、界面可见是不同时间点，不可互换。
- **用量与估算**。以服务商返回的明细为准。OpenAI Responses 的 `inputTokens` 包含缓存读取 `cachedTokens` 和缓存写入 `cacheWriteTokens`，其中长时写入 `cacheWrite12hTokens` 是写入的子集。估算时从总输入扣除读写量，再按实际模型和缓存期限分别计价。`reasoningTokens` 已包含在 `outputTokens` 中。未返回的明细不视为零，日志不代表账单。
- **请求性能**。在运行日志搜索 `[LLMExecutor] requestMetrics`。按 `request` ID 关联本次模型尝试与 HTTP 日志，`iteration` 统计请求尝试，`round` 是界面展示轮次，重试沿用原轮次。使用单调时钟，单位为毫秒。只记数字与请求 ID，缺失指标省略，显式上报的 0 保留。
  - `uploadedMs` 记录已知请求体长度时的上传完成时间，相对网络开始计算。`firstEventMs` 是本次尝试启动至首个解析事件的耗时。结合 `firstArgumentsMs` 判断首个有效进展，取两者中更早的非空值，避免把等待完整工具参数的时间误算成静默。
  - `prepareMs` 从本次迭代开始到调用 provider。`providerMs` 从调用 provider 到流结束。`toolBatchMs` 是整批工具的实际等待时间，包括可能的用户确认。并行工具耗时不可相加。重试等待、历史提交和 UI 渲染另计。
  - `providerWaitMs` 从调用 provider 到开始构造请求，含调度和并发排队。`buildMs` 从构造请求到发起网络请求。`headersMs` 从发起网络请求到收到响应头。`firstTextMs` 与 `firstArgumentsMs` 均从调用 provider 起算，分别到首次非空文本或参数片段。这些时间都在 `providerMs` 内，不能叠加。
  - `requestBytes` 是请求体字节数。`inputTokens`、`outputTokens`、`cachedTokens` 与 `reasoningTokens` 读取协议上报的用量，后两项来自 OpenAI 兼容协议的明细。工具参数对象及请求体按键名稳定编码，数组顺序保留。缓存效果需用返回的明细验证。
  - `iterationStartMs` 是迭代开始时系统单调时钟的毫秒读数，供同一设备内关联界面阶段。不要与墙钟时间相减。
  - 调试级别下按请求 ID 关联 `transferMetrics`。URLSession 对每个有正文的网络事务报告收发字节、事务序号及连接复用标记。统计依赖系统回调，缺失时不填零。重定向或重试可能产生多条记录。
  - `connectMs`、`uploadMs`、`waitMs` 分别记录建立连接、请求开始至发送完成、发送完成至开始接收响应的毫秒数。最后一项包含网络和服务端处理时间。
  - `firstBodyByteMs` 与 `firstSSEMs` 和 `headersMs` 共用网络请求起点，分别记录客户端流读取器首次拿到正文的字节、首次组出带 data 的 SSE 事件。注释心跳可以有首字节而无事件，创建和排队事件可以早于首段文本或工具参数。两者都不会重置内容超时。缺失只表示客户端未观察到对应阶段，不能单独归因于服务或网络。
  - `firstContentBudgetSec` 是本次请求的常规首内容等待秒数。实际超时上限见出错时的 `deadline`。`heartbeatCount` 统计 SSE 注释和 ping、heartbeat 事件，`progressCount` 统计排队、处理中及非空推理摘要增量。两类信号都不能代替有效输出，收到有效内容后也不会延长输出空闲上限。`queuedCount` 统计显式命名的排队事件，无此项不能推断服务端没有排队。
  - `streamMetrics` 按 Responses 的 SSE 事件类型统计次数和 data 的 UTF-8 字节。只保留固定分类，未声明或未识别的事件归入 other。terminal 包含完成、未完成和失败事件。该值不含 SSE 分隔符与协议头，不能与网络事务字节累加。仅凭事件大小不能判断模型推理用时。
  - `pageMetrics` 用相同单调时钟记录 Workspace 页开始加载、DOM 就绪信号及导航完成。界面可交互时间需独立验证。
- **模型报文完整记录（需 Logger 启用、minimumLevel 为 DEBUG，且 `Logger.logsProviderPayloads = true`，默认关闭）**：
  关闭时只记 `phase=request_size`（请求字节数、消息数、工具数），HTTP 状态、错误正文与结束路径照常记录。
  默认关闭的原因：请求体带全部历史与 base64 截图，真机实测单次 1.1 MB，每次整段脱敏、分 534 块写盘，
  响应按 token 每行记两条，叠加起来明显拖慢对话。只在排查协议问题时打开。
  对话列表滚动诊断 `ChatScrollTrace` 同理，由 `Logger.logsChatScroll` 单独开启，默认关闭。
  打开后：内置 provider 的三种协议统一记录实际发送的 JSON body、HTTP 状态与请求标识，以及解析前收到的每条响应文本。`phase=request/response_line/http_error_body` 保留完整正文，末帧、未知格式和解码失败不会因解析分支而漏记；`sse_flush/eof/stream_error` 标明结束路径。记录的是应用层文本，不是 HTTP 抓包：不包含认证头、Cookie、URL query，也不保留网络换行字节的差异。
- 每次请求都有 `request=<UUID>`，可从 `debug-log` 的 `requestId` 对应到原始报文；长正文按 `part=i/N` 分块，`payload=` 后是 JSON 字符串，逐块 JSON 解码后按序拼接即可还原脱敏后的全文。响应另按 `seq` 区分各文本行；`bytes` 是分块前原文的 UTF-8 字节数。**没有 800 字裁剪，但磁盘仍只保留最近 2MB × 3 个文件**，旧请求可能被轮转淘汰。
- 报文日志强制遮盖 API Key、配置中的自定义请求头值及常见凭据字段，即使关闭普通日志脱敏也不放行凭据。其余业务正文会进入诊断包。协议终止缺失或 `unknown` 记为 failure，不再先记 SUCCESS；错误恢复策略不由日志层改变。
- **OpenAI 兼容端点的三个坑**（都是排查的产物）：① 有的端点在流式分片里用 `message` 而不是 `delta`，`OpenAIChoice.delta` 必须是 Optional 并 `delta ?? message` 兜住——非 Optional 时这类分片整块解码失败被静默丢掉，工具调用就这么没了；② 老式 `function_call` 也要收，并到 0 号槽走同一套收尾。`finish_reason=tool_calls` 却 flush 出 0 个调用时会打 warning 并带上原始 chunk；③ **续传分片里 `id` / `name` 是空字符串而不是缺键**（GLM 系 OpenAI 兼容网关实测如此：首片给全名，后续每片都带 `"id":"","name":""`）。`if let` 挡不住空串，覆盖上去就把首片的工具名擦掉，`flushToolCalls` 再按「名字为空」整条丢掉 —— 现象正是 ② 那句 warning + 界面 loading 转一圈没结果。所以 `OpenAIChatCompletionsMapper` 合并分片一律走 `nonEmpty(_:)`：**空值只补不覆盖**；`OpenAIResponsesMapper` 的 `call_id` / `id` 同理。`Tests/Core/AppAgentCoreTests.swift` 用真实分片序列锁住这条。
- **模型长时间没有进展时**，按请求 ID 对照 `streamError` 和 `requestMetrics`。每次超时只记录一条失败。用 `phase=connecting` 区分等待建立连接，`phase=firstContent` 表示尚无有效内容，`phase=streaming` 表示已有内容后又停顿。检查 `deadline`、`lines`、`lastEvent` 和 `lastArguments`。有 SSE 行也可能没有可用内容。只有随后的 `retry` 事件才表示安排了重试。仅凭超时不能确定服务、网关或网络中的具体原因。
- `Tests/Core/AppAgentDebugLogTests.swift` 验证长正文还原、强制脱敏、快速轮转及导出；`LLMStreamFailureTests.swift` 验证解析前记录、EOF 尾帧和失败摘要的请求关联。

## iOS 模拟器权限回归

在 iPhone 模拟器上运行独立的 `AppAgentPermissions` scheme。测试使用本地脚本模型、内存会话和临时合成文件，无需模型配置或 API Key。每次测试使用新的本机权限偏好，重启步骤复用本次测试的偏好。

```bash
xcodebuild -project Examples/iOS/AppAgentDemo.xcodeproj \
  -scheme AppAgentPermissions \
  -destination 'platform=iOS Simulator,id=<模拟器 UDID>' \
  -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO \
  EXCLUDED_SOURCE_FILE_NAMES=config.json test
```

用例从输入栏和设置页执行真实点击，覆盖普通待办免确认、首次删除选择「始终允许」、终止并重启后沿用授权、改回「每次询问」后重新弹卡。删除回执会检查测试文件是否实际被删除或保留，关键界面截图保存在测试结果中。该 scheme 以非调试方式启动测试 App，运行时无需附加调试器。

## 真机长对话流式回放

Release 模拟器构建也可运行。用 `-long-chat-table-tail` 保留普通末行，与默认尾部视图对照。
`-long-chat-small-history` 选 1,000 条历史，默认 10,000 条。完成计时后另测上翻锚点、贴底、长正文末行和终局入历史。

用现有 Demo 的 Release 构建，增加 `APPAGENT_LONG_CHAT_BENCHMARK` 到 `SWIFT_ACTIVE_COMPILATION_CONDITIONS`。
可用独立签名 Bundle ID 安装，构建时以 `EXCLUDED_SOURCE_FILE_NAMES=config.json` 排除本地接口配置。
启动参数 `-long-chat-benchmark` 使用独立内存会话，通过正式发送链路回放 10,000 条合成历史和 90 片/秒的固定正文；
默认用 SDK 的刷新间隔。附加 `-long-chat-33ms`、`-long-chat-frames` 或 `-long-chat-immediate` 可对比分别按 33 ms、按帧或逐通知刷新。
附加 `-long-chat-no-shared-markdown` 可单独对比富文本复用。默认回放短段落，附加 `-long-chat-mixed` 或 `-long-chat-code` 可回放混合 Markdown 或单个长代码块。
附加 `-long-chat-small-history` 把历史缩到 1,000 行，分片和刷新间隔保持相同，可对比列表随历史规模增长的代价。
每次先预热一轮，再交替测空闲和流式各三轮，
每轮校验结束后的正文和行数。控制台 `LONGCHAT` 行也写到该测试 App 的 `Library/Caches/AppAgentLongChatBenchmark.txt`。

回放请求 60 Hz，分别统计 `CADisplayLink` 回调间隔和主线程正文刷新耗时，三元组依次为中位数、p95、最大值。
`parse_count` 只统计采样窗口内正文刷新调用中的实际解析次数。`first_refresh_ms` 和 `terminal_ms` 分别从首片和结束信号算到聊天列表应用内容，不含屏幕呈现时间。
`LONGCHAT detail` 逐次记录同步刷新耗时。`markdown_ms` 包含规整、解析和样式转换，`height_ms` 是行高缓存未命中时用模板测量的耗时。
`table_ms` 包含表格更新及其触发的缓存查询，`scroll_ms` 包含贴底定位及其触发的布局，`cell_ms` 单列可见行配置。
各项已扣除嵌套阶段，剩余时间归 `other_ms`。`height_requests` 是 UIKit 向列表查询行高的次数，含命中缓存的查询。
缺失回调由同一窗口的应有回调数减观察值估计，并受窗口边缘与系统刷新调度影响。需要确认屏幕实际呈现时，
在 Instruments 的 Animation Hitches 中对照 `Replay` 和 `Idle` 区间。

## 工具引据回归

在仓库根目录运行以下命令。离线回放用同一结论分别引用正确记录、相同值的错记录或未返回的编号，并检查证据不足时的回答。在线基线读取 Demo 配置的主模型，每个用例使用独立会话和合成记录。配置只从本机读取，测试输出记录编号和判定。

Debug Demo 在从未保存接口设置时也使用这份本地配置。已保存的设置和显式清除都以应用内的选择为准。

```sh
swift test --filter ToolEvidenceRegressionTests/testReplay
APPAGENT_EVIDENCE_EVAL_CONFIG="$PWD/Examples/iOS/Resources/config.json" \
  swift test --filter ToolEvidenceRegressionTests/testLiveBaseline
```

在线运行输出六条 `EVIDENCE_BASELINE case=`。每组先保留正确记录与干扰记录，再只保留干扰记录。无正确记录时预期模型报告无法核实。有正确记录时，结论和引用都必须匹配。用 `APPAGENT_EVIDENCE_EVAL_CASE=object-distractor-only` 等用例编号只重跑一条。也可用 `APPAGENT_EVIDENCE_EVAL_MODEL` 指定同一端点的另一个模型，结果按模型分别记录。连接或协议失败看 `runFailure`，格式失败看 `invalidReply`，两者均不能判定模型存在错引。

## 历史截图试点对照

用以下命令对比现行策略和试点。两组使用相同的合成图、提示和工具配置，按轮交换先后顺序。

```sh
APPAGENT_SCREENSHOT_BENCHMARK=offline swift test --filter SessionScreenshotPerformanceTests/testPairedBenchmark
APPAGENT_SCREENSHOT_BENCHMARK="$PWD/Examples/iOS/Resources/config.json" \
  swift test --filter SessionScreenshotPerformanceTests/testPairedBenchmark
```

离线端点走正式请求编码，模拟 20 Mbit/s 上行和每次请求 150 ms 固定开销，按预设答案验证链路。
在线模式需要配置支持图片输入的主模型，只发送合成内容。用 `APPAGENT_SCREENSHOT_SAMPLES` 设置每组样本数。
输出 `SCREENSHOT_BENCH` 的成功率按完整答案判定，首次可用答案从发送起算到正确代码完整出现。
请求体积分别记录首个请求和整轮总计。答错的样本计入成功率分母，其延迟不进入 P95。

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
- **自检必须跑完不留痕**：变更类内省（`set_view_property` / `invoke_view_method` / JS `uiSet`）只打在 `installScratchView()` 挂上去的一次性隐藏视图上，绝不改真实 UIKit 视图；`view_activate` 的成功检查必须使用独立、可见、可交互的临时按钮，另用隐藏 scratch 验证拒绝，结束后一起移除；改了全局观感的（深浅色、当前 tab）要复位；剪贴板只清掉自己写的内容；`session` 工具建的一次性会话跑完要删掉（旧版 create → rename → archive → restore 每跑一次就在会话列表里多留一条）。报告里有「临时视图已移除 / 深浅色已复位 / tab 已复位 / 剪贴板已清理」几条守着这个约定。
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
