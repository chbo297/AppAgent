# 一轮的执行阶段 + turnRecord 落盘 + 「必须有终止事件」契约

> **什么时候读这份**：改 `LLMExecutor` 执行循环、终止事件、turnRecord、阶段推进，或排查「界面一直转圈 / 没有反馈 / 切后台回来就不动了」时。


一轮的**全部状态只有一个真相来源：`AIAgentTurnRecord`**（`Core/Message/AIAgentTurnRecord.swift`），随会话快照落盘（`AISession.turnRecords` → `SessionSnapshot.turnRecords`），UI 只读它渲染：

```
turnID / startedAt / endedAt / stage / outcome / modelRef / roundCount
outcome = .answered | .empty | .failed(stage:message:) | .cancelled | .interrupted     // nil = 还在跑
```

流水线位置由 `AIAgentRunStage` 表示，UI 渲染成过程区顶部的小指示条：

`.preparing`（组装 prompt/工具清单）→ `.requesting`（请求已发，等首个内容）→ `.streaming`（收到首个 delta / 工具调用）→ `.tooling`（执行工具，可能在等用户拍板）→ `.finished`。

- **写入方只有 executor**：`LLMExecutor` 在 `addUserMessage` 之后 `openTurnRecord`，每次阶段变化 `advanceTurnStage`，终局 `closeTurnRecord`（**首次写入为准**，重复调用是 no-op）。记录带 `runID` 归属：clearHistory 归零编号后新 run 复用同号，旧 run 的迟到写入因 runID 对不上被丢弃，不能篡改新 run 的记录（消息面另有消息 ID 锚定，两层各防各的）。`persistTurnState` 1s 去抖、终局强制落盘。`SessionUIState.runStage` 仍在，但只作为「该刷新了」的通知源，**不再是数据源**。
- **run 绑定自己分配的 turnID**：`addUserMessage` 返回锁内分配的编号，执行循环、消息归属与兜底收尾均显式传递它，不能在旧任务结束时重读已被新任务推进的 `currentTurnID`。`roundCount` 从 0 开始、进入循环后只增不减，终局后冻结。
- **历史与发送视图分离**：压缩只能修改 `RunLoopState.providerMessages`；`currentMessages` 保留完整用户输入、工具往返和最终回答，用于 UI 与持久化。重试/换模型不能重新把压缩视图覆盖回历史。`CoreConcurrencyAuditTests` 同时覆盖成功、失败与工具续行。
- **临时过程内容同样归 Session**：`TurnJournal` 在发事件前写 reasoning/工具内容到 `SessionUIState.runActivities`，按 runID/turnID 拦旧来源；UI 只读并组装。新 run 保留旧轮内容，重试只删当前尝试；notice 已在 turnRecord 保存，不再额外复制。临时内容不替代阶段/终局、不跨进程持久化。
- **事件流只用于观察，取消订阅后 Session 继续执行**。显式停止和同会话的新请求由执行器处理：取消和异步准备之后都核对 runID；准备前被替换也明确返回取消，不能交给无结果兜底误报内部失败。并发上限的检查与同步启动由 `AISessionManager.startRunIfAdmitted` 在同一临界区完成。
- **不许再开第二条状态通路**。UI 侧曾经另从 `uiState.isStreaming / lastError / runStage` 读一份，这套双源正是三个真机 bug 的共同成因：loading 与过程区显示到**上一条**回复上面、指示条走到「完成」而下面的「思考中…」一直转圈、失败了界面上完全没有反馈。现在 `ChatMessageAssembler.assemble(_:turnRecords:streamingText:expandedTurnIDs:collapsedTurnIDs:)` 只吃记录；`streamingText` 是唯一例外（它是还没落盘的**内容**，不是状态）。
- **每个终局都要有可见的说法**：`ChatMessageAssembler.placeholder(for:hasActivity:)` 把 `.empty` 渲染成「（本轮没有返回任何内容）」、`.cancelled` 成「（已停止）」、`.interrupted` 成「（上次运行被中断…）」；`.failed` 保留已有正文，由 Core 归类失败原因，UI 显示本地化提示和可用操作。原始诊断保留在轮次记录中。最终流错误由 executor 保存当前尝试已收到的正文，不能把重试/模型回退期间的失败尝试正文或未执行的工具调用塞进下一次请求。
- **重启不自动重放**：`AISessionManager` 恢复后调 `session.markUnfinishedTurnsAsInterrupted()`，把上次没跑完的轮次标成 `.interrupted`，由用户决定要不要重问。在飞的 SSE 不可续、工具也不幂等，自动接着跑比中断更危险。
- **记录 → 时间线的映射只写一遍**：`ChatMessageAssembler.apply(_:to:)`。重建（`assemble`）和流式中（VC 的 `applyActivity`）都调它，两条路径因此不可能各说各话。它也负责「有终局但 stage 没到 `.finished`（失败/取消/中断）时照样 `finish()`」——不然折叠行会一直转圈。重建必须先应用失败记录再收尾，不能提前 `finish()` 把最远阶段点亮到完成；后续请求失败仍根据已有工具结果保留走过的工具阶段。
- **没有记录的轮次按「已结束、无阶段信息」渲染**：样例对话可能没有轮次记录。
- **损坏的轮次只读恢复**。若个别记录无法解码，保留其余轮次并以只读方式浏览历史，原文件留待支持该格式的版本读取。
- **阶段同步与列表刷新**。组装消息会生成新 UUID。同轮回复仍占用列表尾部，且历史行身份、顺序和展示内容都未变时，列表只重绘尾回复，保留历史选区并同步可见按钮状态。点击历史行时按行身份取最新消息。切换会话、历史变化或释放终局留白时仍按完整列表更新。
- **阶段不是单调的**：一轮里多次工具往返会在 `.streaming` ↔ `.tooling` 之间来回，所以 UI 侧 `AppAgentActivityTimeline` 另记一个 `furthestStage`（只增不减）来点亮「已走过」的格子，否则指示条会来回闪。
- **失败停在出错那一步**：`outcome = .failed(stage:)` 不推进到 `.finished`，UI 只把对应阶段格标成红色警告，不再追加尾部警告。有过程明细时可点失败阶段格展开。失败原因只在最终结果区显示。「卡住时停在哪一步」是排查里最有用的一条信息，日志与诊断包也带上它。
- **单步错误只留在展开明细中**。执行期间和 `.answered` 终局，工具错误不会让折叠标题或阶段栏显示失败。已回答时仍按用户设置决定是否保留过程入口。步骤状态和原始回执不变，普通视图展示安全摘要，诊断模式可查详情。取消、中断、空回合和缺少终局记录的旧消息沿用原有提示。
- **本地报错演示**：👻 响应区域调试面板的「报错演示」自动播放 10 轮，覆盖准备与请求失败、输出中断、工具失败、工具协议异常，以及并发工具逆序返回和收到部分结果后自动取消。后两个场景都先发起 A 再发起 B，等 B 的真实回执进入过程区才允许 A 继续或停止本轮。逆序轮按 A、B 提交历史，取消轮保留 B 的实时回执且不提交未齐的工具批次。演示复用真实执行器与聊天界面，通过隔离的假模型、假工具和内存会话运行，支持停止、重播和关闭。
- **每轮恰好一个终止事件**（`.completed` 或 `.error`），这是硬契约：漏发就是真机上「回复一直是 …」（UI 靠终止事件收尾），重复发会让一轮被收两次。所以所有终止出口都收敛到 `TurnJournal` 的三个方法（`answered` / `failed` / `finalizeIfNeeded`），由它内部的 `claimTerminal()` 去重；`run` 的 `defer` 里调 `finalizeIfNeeded()` 兜最后一道底——补 `AIAgentError.runEndedWithoutResult`、清 streaming、**关掉 turnRecord**、记一条 `AppAgentDebugLog` failure。**别绕过 journal 自己 yield 终止事件。**
- 每个 assistant 回复都保留过程时间线数据，用于状态合并与历史重建；入口显隐统一由 `AppAgentActivityTimeline.shouldDisplayActivity` 决定。已结束、无 item 且无失败信息的纯结果回复隐藏过程区；运行中或有思考/工具/失败信息时保留。请求尚未发出便失败的轮次仍保留入口和失败阶段，不能只按 items 是否为空判断，也不能为了隐藏入口丢弃时间线数据。
- **「转圈」只有一个真相来源：`finishedAt`**。`ChatMessageAssembler.timeline(for:)` **不许**给「没有思考文本也没有工具往返」的轮次提前 return —— 那样返回的时间线没收尾（`isRunning == true`），折叠行会永远显示转圈的「思考中…」，而指示条早已走到「完成」。问一句「几点了」就是这种形状，实测踩过。配套地，`setStage(.finished)` 自己也会 `finish()`，让两个字段不可能各说各话。
- **组装器不许丢掉「正在跑的那一轮」**：空轮过滤条件必须放行「记录存在且没有 outcome」的轮次。丢了它，`applyActivity` 的「最后一条 assistant 气泡」就落到**上一轮**的回复上——loading / 过程区显示到上一条答案的上面（实测踩过，`handleUIStateChange(runStageKey)` 在 `.preparing` 就会触发一次重建，那时本轮的 assistant 消息还没进 wire 记录）。
- **`stop=tool_use` + 0 个工具调用 = 协议级异常，不是空回复**（OpenAI 兼容端点的 `tool_calls` 格式没被解析上就长这样）。**带正文也算异常**：那点正文通常是「我来看看当前页面…」这种过场话（实测收到过光秃秃一条 `...`），当成答案收下就会写进历史，下一轮模型拿它当自己的上一句、认为问题已经答过。处置顺序是「先换模型、再报错」：`LLMExecutor` 记一条 debug-log failure，然后按 `modelPolicy` 换下一个没试过的模型/协议重跑这一轮（同一个端点重试还是同样的解析结果，重试没意义）；fallback 用尽才 `finishWithError`。放它过去的话，界面就是「loading 转一圈然后什么都没有」——真机踩过。
- **没有产出的失败 / 被中断轮次不进 wire**：这类轮次只剩用户那句话（没有任何 assistant 消息）。它必须留在 `session.messages` 里给界面显示，但发给模型前由 `LLMExecutor.strippingOrphanTurns(_:keeping:)` 按 `turnID` 剔掉——正在跑的那一轮永远保留，没有编号的消息一律保留。实测不剔的后果：同一句提问在历史里堆了 4 条，wire 上出现连续多条 `user`（Anthropic 侧对交替严格），模型在思考里写「用户问了好几次」，还白烧 token。
- 用例：`Tests/Core/AppAgentCoreTests.swift` 锁「成功轮写 `.answered` + `.finished` + modelRef」「失败轮写 `.failed(stage:)` 且不推进到 `.finished`」「连 provider 都没有的轮次也有终局」「turnRecords 快照往返」「恢复时未完成轮标 `.interrupted` 且不改写已有终局」「失败轮恰好一个终止事件且 `failedStage == .requesting`」「成功轮停在 `.finished`」；`Tests/UI/ChatMessageAssemblerTests.swift` 锁四种终局的可见文案与「正在跑的一轮不被丢掉」；`Tests/UI/AppAgentActivityTimelineTests.swift` 锁 `furthestStage` 只增不减、`markFailed` 后 `finish()` 不把 stage 冲成 `.finished`。

## 打断与恢复（切后台 / 连接被撕掉）

> 症状：正在流式输出，把 App 切到后台再回来，界面就停在那里不动了。

iOS 把 App 切到后台几秒后挂起进程，协作线程池整体停摆，SSE 连接多半在挂起期间已被系统或对端撕掉。
回到前台后 `URLSession.bytes` 的失败模式**不是抛错，而是静默**：不再吐字节、也不报错，执行循环就停在
`for try await` 上，一直干等到 CFNetwork 的空闲超时（`provider.requestTimeout`，默认 300s）。
这是「界面一直转圈」的**第二个**来源，与上面那条漏发终止事件不同：事件没漏，是上游根本不再产生事件。

- **每条 provider 流都要先过 `StreamIdleGuard.wrap(_:idleLimit:onStall:)` 再交给循环消费**
  （`Core/Foundation/StreamIdleGuard.swift`）。它给相邻两个事件之间加时间上界，超限就以
  `ModelError.streamStalled(idleSeconds:)` 结束下游、并顺着 `onTermination` 取消上游（不留白烧 token 的连接）。
  **新增 provider 调用点时别忘了套**，漏套的症状就是本节开头那句。
- **空闲判据用墙钟（`Date`）而不是单调时钟，这是刻意的**：进程被冻结那段时间必须算进「没有进展」。
  墙钟天然把挂起时长计入，于是回到前台的第一个 tick 就判死重试 —— 也正因如此，**不需要再挂一个
  `willEnterForeground` 观察者**去催。轮询间隔由上界推出（`idleLimit/4`，夹在 50ms~1s），
  正常调度时，超出当前阶段时限后的检测延迟约为一个轮询间隔。
- **看门狗在执行循环这一侧包，不在 provider 里**：「多久没进展算卡死」是执行策略，provider 只负责搬字节。
  输出阶段的基础间隔取自 `AIAgentExecutionPolicy.streamIdleTimeout`（默认 25s，`<= 0` 关闭整个看门狗）。
- **判死时只 `finish(throwing:)`，不先 cancel**。反过来的话，中继任务被取消后抛的 `CancellationError`
  会和 `streamStalled` 抢着结束下游，消费方看到的错误类型就变成不确定的了。取消统一交给 `onTermination`。
- 宿主通过 `AIAgentProfile.modelRequestTimeouts` 按实际端点返回 `ModelRequestTimeouts`。切换模型和重试时重新取值。内置网络流在首次上传或收到响应头前默认等 15 秒。首内容从本次请求开始计算，每次默认 45 秒。
- SSE 注释、ping、heartbeat、排队、处理中和非空推理摘要增量可以延长首内容等待。取常规时限和“最近信号时间加半个等待周期”中较晚者，默认最多等到第 90 秒。响应头、创建事件和空行不会延长等待。有效事件或工具参数到来后切换到输出空闲计时，心跳不能续期。
- 普通可重试错误默认最多补试 6 次。退避依次约为 3、6、12、15、15、15 秒，随机浮动 10%，本地间隔不超过 15 秒。服务端指定的退避优先，超过 60 秒停止自动重试。建连阶段传输失败或首内容静默时，同一连续重试计数最多允许补试 1 次。收到输出后的流中断沿用普通上限。
- 聊天和 Workspace 沿用原有请求图标。连接、发送、等待响应、等待模型内容、生成工具参数和重试文案来自当前请求的实际回调。短暂状态只在内存保留，迟到的旧请求不能覆盖新状态。聊天等待秒数沿用现有计时器。
- 传输失败不会切换模型。离线或取消时直接结束。每次传输重试都计入请求预算，沿用当前展示轮次并通过 `journal.notice` 告知用户。日志里的 `iteration` 表示请求序号，`round` 表示展示轮次。
- **重试前必须 `journal.attemptDiscarded()`**。`assistantText` 是每次迭代的局部变量、重来时从空开始，
  但 `uiState.streamingText` 不会自己清 —— 漏掉这一句，界面上就是「半截回答」后面紧跟一遍完整回答。
  这条以前只有模型回退分支调、重试分支没调；看门狗上线后重试成了最常走的路径，它也从偶发变成必现。
- **后台运行按系统给的机会推进**。UIKit 默认按轮申请短时后台任务。申请失败或收到到期通知时撤销本次执行机会，到期回调立即归还系统凭证。执行器在新一轮、模型请求、流消费和工具调用的检查点暂停后台推进。等待场景或决策卡时主动释放，按原持久化策略请求保存，恢复后重新申请。等待支持取消，进程终止遵守上面的中断策略。
- 有自管后台任务的宿主可在启动时用 `BackgroundActivity.installExpiring` 接管申请，在拒绝或到期时立刻通知并归还系统资源。旧 `install` 接口无法传递到期信号。剩余秒数没有保证，SDK 不据此排程。耗时工具可在独立步骤之间调用 `try await BackgroundActivity.checkpoint()` 等待执行机会并检查取消。已进入宿主的工作仍需要宿主配合安全收尾。
- **恢复是重发整个请求，不是续传**。SSE 不可续，代价是这一轮从头再来（上一次尝试的正文按上一条丢掉）。
  这也正是要先争取后台时间的理由：能跑完就不用恢复。进程真被杀掉之后的行为见上面「重启不自动重放」。
- 用例：`Tests/Core/StreamInterruptionTests.swift` 覆盖首内容连续超时后恢复、重试耗尽、每次失败只记一条、静默流变成 `streamStalled` 且上游被取消、
  持续有进展的流不被误杀、上界 `<= 0` 时整层旁路、以及「卡死 → 重试 → 只留最终正文」的端到端
  （判据是「每次尝试开始时 `uiState.streamingText` 必须为空」）。反向验证把 `idleLimit` 改成 0 时这一轮
  永不终止（正是线上现象），用例靠 `withDeadline` 把它转成失败而不是挂住。

空闲判定也计算正在拼接的非空工具参数分片。超时记录包含同一次请求最后收到 SSE 行、有效参数分片、可消费事件的时间；保活行仅作诊断。

## 一轮内的自动恢复提示（notice）

- 自动压缩、输出上限续写这类「agent 自己做了件事、用户该知道」的情况，走 `journal.notice(_:)`：
  发 `AIAgentEvent.notice`，同时追加到 `AIAgentTurnRecord.notices` 落盘，过程区按条显示。
  **notice 不是终止事件**，一轮仍然只有一个 `.completed` / `.error`。
- 输出上限续写插进历史的那句指令是 `AIAgentMessage.agentNote`（role user、source agent、hidden）。
  它**不开新轮**（`isGenuineUserInput == false`）、不挂消息上下文、不被压缩器当成「最新用户请求」固定，
  展示层直接跳过，只用来标记「下一段正文接着上一段写，不另起段落」。
- 用例：`LLMStreamFailureTests` 的 `testOutputLimitAutoContinuesWithHiddenNoteAndJoinsText`、
  `testContextOverflowCompactsOnceInsteadOfBlindRetry`。

## App 代发的请求

- `AISession.sendAppRequest(_:trigger:)` 让宿主自己开一轮：请求落成 `AIAgentMessage.appRequest`（role user、source app、hidden）。
  它和用户发言一样**开新一轮**（`opensTurn == true`）、作为这一轮的请求被包上消息上下文、压缩时被固定；
  区别只有两点：面板不显示用户气泡（`ChatMessageAssembler.group` 开一个 `userText == nil` 的轮次），不给会话起标题。
- 别拿它和 `agentNote` 混：`agentNote` 是一轮内部的续写指令，不开新轮。
- 用例：`LLMStreamFailureTests.testAppRequestOpensHiddenTurnWithoutTitlingSession`、
  `ChatMessageAssemblerTests.testAppRequestTurnShowsOnlyAgentReply`。
