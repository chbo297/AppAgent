# UI 层细节约定（ChatPanel / 对话列表 / 输入栏 / 几何）

> **什么时候读这份**：改 `Sources/UI/` 下的对话列表、过程区、行高、输入栏、面板几何或键盘联动时。
> 下面每一条都来自真机踩过的坑，改对应文件前先读；平时不必常驻上下文。

### 挂载形态只有一种：独占一个穿透 window

宿主接 UI 的唯一入口是 `@MainActor AgentUI`：`try await AgentUI.start(in:displayState:)` 返回隐藏的 UI，
默认 Agent 与初始 Session 由 Core 准备；`show/hide` 控制包括小球在内的整套 UI，`setDisplayState` 在隐藏时只记下次模式。
公开绑定与定制契约见 `UICustomization.md`。内部建一个 `AppAgentWindow`（`windowLevel = .normal + 1`、
命中自己返回 nil 所以空白处穿透），并把 `AppAgentViewController` 装成这个 window 的 rootViewController。
窗内没有独立的「悬浮球」视图——那颗球就是**收起态的输入栏**（`AppAgentInputBar.isCollapsed`，宽度收到
`AppAgentInputBarMetrics.collapsedMinWidth` = 56 时圆角变成整圆，靠 `.collapsedMove` 手势拖动）；拉开后依次是
输入栏、对话面板、会话切换列表。

**长按小球的快捷操作（Quick actions）**：收起态整颗球、展开态左侧按钮从 `touchesBegan` 开始按满
`AppAgentInputBar.defaultQuickActionsPressDuration`（默认 0.7 秒，宿主 App 经 `ui.quickActionsPressDuration` 修改），先触觉反馈，再当帧显示背景与文字，只有 0.16 秒轻微回弹。
UIKit 长按与 `inputBarPan` 互斥：先拖动则长按失败，长按成立则 pan 失败，松手不再重复点按。
`AppAgentQuickActionsPressGestureRecognizer` 在触摸开始和结束时更新按钮的按压反馈。
第 0 项与原按钮融合为一行，箭头摆在原按钮朝向屏幕中间的一侧。展开箭头指向屏幕中间，收起箭头指向小球落点所在的一侧。
首次收起默认在右下方。用户拖动后记住新位置，展开态长按时也按这个收起落点决定箭头方向。
所有菜单行固定56pt（沿用 `AppAgentInputBarMetrics.menuButtonSide`），无额外入口时两行面板含上下留白共124pt。
原圆形按钮两种状态的真实边界均56×56pt、贴底，圆环图形保持24pt，中心位置不变；其他按钮仍40pt。
普通展开时按钮右边界与输入区左边界相接；收窄过渡通过BOUIKit只裁减新增右侧留白的重叠命中，避免抢加号/语音。
原按钮不移动、不替换；面板插在输入栏内原按钮下方，收起态白色球底暂时让位给统一材质，结束即恢复。
面板临时绘制在附件层之上、原按钮之下；仅调整 zPosition，不改正在跟踪触摸的按钮挂载。
`ui.quickActions` 接收 App 注入的 `AppAgentQuickAction(title:imageProvider:handler:)` 有序数组，
完整快照按近到远为「原按钮行 → App入口1、2、… → AppAgent设置」，靠顶部改朝下也不改变顺序。
宿主设 `ui.includesSettingsQuickAction = false` 时不加设置行，可在别处调 `ui.presentSettings()` 在 AppAgent 窗口内打开设置。
注册与测量不调图片工厂；每行首次可见才同步加载图标，当次展示缓存，关闭释放。菜单打开后改配置仅影响下次。
先记录松手时间、关闭面板和恢复按钮状态，再调用选中项 handler；滑远或取消不执行。接口示例见 `UICustomization.md`。
长列表只限制操作视口，不缩行高或丢入口；原按钮行固定，手指在操作区边缘停留通过CADisplayLink自动滚动，
仅滚动期间启用，退出边缘/关闭立即停止。图片可见行与命中共用同一滚动偏移，不选中被裁切的行。
菜单显示期间锚点 frame 改变会取消当前手势并收起面板，防止显示位置与命中位置分离。
几何与命中在 `AppAgentQuickActionsLayout`（纯函数，独立文件），视图只负责材质、可见行与高亮，控制器只接线。
按下圆形图标放大 25%；菜单出现后只在原按钮行被选中时保持放大，选中其他行或移出菜单即缩回原尺寸，松手恢复。
原按钮行的箭头同步缩放：选中 1.1 倍、未选中 0.9 倍。松手时面板与压暗层一起 0.14 秒淡出（先挪到屏幕层，不随输入栏 frame 变化移动）；
系统打断、布局取消和隐藏 UI 仍立即移除。
输入栏不画边框，轮廓只靠外阴影；菜单显示期间圆环去掉底色只留描边。只缩放图标图层，不改变按钮 frame/命中区。遵循系统减少动态效果设置。

顶栏右侧的对话收起按钮共用快捷菜单的长按参数、面板和触觉反馈，菜单包含收起对话和会话设置。快捷菜单的锚点主操作可选，普通按钮可只提供一组选项。
Workspace 收放按钮在顶栏占固定位置。工作区收起时，按钮在面板接近最小档的阶段按真实展示高度交接到输入栏，反向拖动时按相同几何回到顶栏。

对话面板和会话工作区都放在会话容器 `AppAgentSessionContainerView` 里（铺满，在输入栏之下，工作区在面板之下）。
输入栏收成小球时，对话面板淡出，已显示的工作区保持原位并可交互。工作区有独立的收起入口。
面板跟随输入栏宽度、透明度和键盘位移只作用在 `AppAgentChatPanelContainerView` 上。见 `docs/Workspace.md`「界面层级」。
面板宽度 = 输入栏静止展开宽度 + 两侧 12pt（最多到窗口宽）：宽屏输入栏有最大宽度时面板随之封顶，peek 紧凑框与输入栏等宽；
只跟静止展开宽度走，拖窄 / 收起手势不改面板尺寸（否则逐帧重测列表行高），旋转、分屏时才变。

**不支持宿主把 `AppAgentViewController` 塞进自己的 VC 层级**（push/present/`addChild`/SwiftUI 包一层都不行），
控制器和 window 都是 internal，宿主不经 `ui.viewController` / `ui.window` 访问，也不留子类 override 钩子。
原因是下面整份文档的几何推导都建立在「独占一个全屏穿透 window」上：
面板 frame 直接按 window bounds 算、键盘高度按 window 坐标系换算、决策卡片贴 `viewportView.bounds` 底边。
嵌进宿主容器后这些前提全不成立，只会得到一堆位置错乱。宿主想要长在自己页面里的聊天 UI，就对着
`AISession` / `AIAgentEvent` 自己写。

仓库内部的 `AppAgentFailureDemoViewController`（报错演示页）确实把聊天 VC 当子 VC 嵌了一层——那是
AppAgent 自己的调试页，跑在 AppAgent 自己的窗口里，不是宿主集成路径；它必须
`registersDecisionCardController = false`，否则两块面板会同时 attach 到 `AppAgentDecisionCardController.shared`，抢着展示同一个请求。

### 展示状态上报：宿主怎么知道自己被挡住了

宿主实现 `AppAgentUIDelegate.appAgentUIStateDidChange(_:)` 拿
`AppAgentUIState`（经 `ui.delegate` 接入，也可以随时读 `ui.state` 主动查）：
输入栏展开/收起与位置、**对话面板可见区的位置和高度**、键盘避让高度，以及 `areas`
—— 当前盖住宿主的所有矩形（输入栏 / 面板 / 侧栏 / 语音浮层 / 决策卡片），宿主 window 坐标。

四条容易写错的地方：

- **面板的可见区是 `viewportView`**（`clipsToBounds = true`）。别改成容器 frame（容器按设计
  「不参与裁切」，高度是满屏）也别用 `messageListFrame`（列表按完整 contentArea 布局，底边在
  可见区外面——决策卡片踩过）。用例 `testUIStateReportsInputBarAndChatPanelAreas`
  就锁这一条，换成容器立刻失败。
- **发射点有四个，少一个就漏报**：`applyInputBarFrame`（输入栏 / 面板容器 / 键盘）、
  `BODragScroll.didBecomeIdleAtDisplayHeight`（面板竖向移动停稳后报告最终遮挡，Workspace 只同步网页布局）、
  侧栏 / 语音浮层 / 决策卡片的显隐、`AgentUI.show()/hide()`。
- **去重只比几何与显隐**，`reason` / `animation` 不参与：同一份画面不许报两次。
- **`opacity` 必须逐级乘祖先 alpha**：面板淡出写在**容器**上，只看 viewport 自己的 alpha 会
  报出「已经透明了却还说在挡」的假遮挡。
- 动画参数来自 `AppAgentInputBarFrameAnimation.uiAnimation` 这一份（`makeAnimator` 也用它），
  键盘那条路则来自 `ambientKeyboardAnimation`——宿主要跟着同速动，拿到的必须是我们真正用的曲线。

### 对话列表：两层消息，别混为一谈

**wire 层 ≠ 展示层**，这是这个 UI 最容易踩错的地方：

- **wire 层**（`AIAgentMessage`）：一次提问会展开成多轮 assistant ↔ tool 往返，而且工具结果在协议上必须是 `user` 角色（两家协议都这么要求）。这是给模型看的。
- **展示层**（`ChatMessage`）：一次提问 = 一个用户气泡 + 一个 agent 回复。agent 回复无背景、横向铺满，正文与过程区左右统一留 14pt；用户保持原气泡样式。内部多轮往返收进**过程区**。运行中展示进度，开始输出最终结果后默认隐藏过程入口。失败或中断仍可查看过程。宿主可用 `AppAgentSettingsStore.alwaysShowThinkingProcess = true` 为有明细的成功回答保留入口。此偏好只影响显示，不改变模型行为。

归属关系由 Core 打好的 `AIAgentMessage.turnID` 决定，**不靠位置猜**：`AISession.addUserMessage` 递增 `currentTurnID`，executor 产出的 assistant / 工具结果消息都打上同一个号。上下文压缩改写过消息列表也不会错挂。

- **只有 `isGenuineUserInput` 才配当用户气泡**：`role == .user` 且不含 `toolResult`。曾经直接把 wire role 当气泡归属，于是「Result: Error: Tool 'web_fetch' not found」这种工具错误以蓝色用户气泡的身份出现在对话里。
- **组装入口只有一个**：`ChatMessageAssembler.assemble(_:turnRecords:streamingText:expandedTurnIDs:collapsedTurnIDs:)`。`AppAgentViewController.reloadFromSession` 调它，别在别处再写一套 role → 气泡的映射。
- **失败 / 空回复也必须有气泡**：这类信息不在 wire 记录里，靠 `turnRecords` 带进来（见「一轮的执行阶段 + turnRecord 落盘」一节）。踩过：executor 先 `setStreaming(false)` 触发 `reloadFromSession`，而组装器会丢掉「既无正文又无过程」的空轮，于是「尚未配置 API Key / No provider configured」这类失败在界面上**完全没有反馈**。`handleUIStateChange` 的 `lastError` / `runStage` 分支只负责再 reload 一遍，本身不再携带状态。
- 只对最后一次真实用户请求提供手动重试，须在首轮请求阶段因网络问题失败，且尚无回复或工具活动。只读历史不提供重试，重发保留当前草稿。
- **过程区归属「当前 turn 的 assistant 气泡」，不是最后一行**：本轮还没吐正文时列表末尾是刚插入的用户气泡，写上去过程区就挂到蓝色气泡上了。`applyActivity` 同时匹配 `.assistant` 与当前 `turnRecord.turnID`，终局已记录时拒绝迟到的实时事件；列表侧是按 id 定位的 `updateActivity(_:expanded:messageID:)`，`ChatMessageCell.configure` 也要判 `role == .assistant` 才显示过程区。**流式正文也更新 assistant 气泡**（`handleUIStateChange("streamingText")` + `updateMessage(text:status:messageID:)`），两条路径别再一个按行一个按角色。
- **展开态记在 turnID 上**：`ChatMessage.id` 每次组装都是新 UUID，所以「用户点开了哪一轮」存在 VC 的 `expandedActivityTurnIDs`，再通过 `assemble(expandedTurnIDs:)` 生效；列表点击用 `listView.onActivityToggled` 回传。换会话时清空。
- **每轮结束的重建不许把人拽回底部**：`listView.setMessages(_:forceScrollToBottom:)` 默认只在「本来就贴着底」时滚；只有换会话 / 首次装载 / 灌样例对话传 `true`。
- **失活时合并会话刷新**。Session 继续写入消息、过程和面板档位，VC 暂停运行通知、延时过程刷新和流收尾引起的展示更新。恢复时从当前会话快照刷新一次，保留阅读位置。决策请求仍归原会话。
- **流消费 Task 必须认会话**：`sendMessage` 先 `currentStreamTask?.cancel()`，Task 内每个事件前 `guard !Task.isCancelled, currentSessionId == boundSessionId`，流断掉后的补收尾也过同一道闸——否则切走再切回来时旧 Task 会把上一个会话的时间线写到新列表上。
- **工具失败只看 `ToolCallResult.isError`**，不嗅 `Error:` 前缀：那串文案是给模型看的，工具正常返回的正文（比如读出来的日志）也可能这么开头。
- **过程区从记录推导**，不是运行时快照：所以切换会话、重启 App 之后历史里的工具往返与中间发言仍可查看（旧的 `lastTurnActivity` 快照机制已删除；仅实时 reasoning delta 尚未持久化）。时间线起止优先取 `turnRecord.startedAt/endedAt`，旧历史才回退消息时间戳。`roundCount` 仍记录执行循环次数（含重试/回退），不是工具调用数；旧记录未带此键时以 assistant 消息数回退，运行中标题显示模型轮数与当前动作。等待模型时用本次请求的起始时间按秒更新，已结束的标题不显示耗时和轮数。
- **过程区刷新只走一条路径**：`runActivityKey` 通知经 `scheduleRunActivityRefresh` 合并，首个立即刷新、其后至多每 100 ms 一次；
  事件流只为 `.notice`（不发 runActivity 通知）催刷新。不要在事件流里对思考 / 工具事件再刷一遍：每次刷新都会重建时间线并重测行高。
- **过程内容属于 Session，不属于 UI 消费者**：Core 在 `SessionUIState.runActivities` 按 turnID 保存临时 reasoning/工具内容；新 run 不清旧轮，重试只丢当前尝试，清历史时清空。`reloadFromSession` 按 turnID + startedAt 合并，切会话/重绑从所属 Session 重建，不用 VC 缓存补数据。wire 最终结果和 turnRecord 仍决定阶段/终局；reasoning 不跨重启持久化。
- 消息没有 `turnID` 时，按用户发言划分轮次。
- **整体替换消息列表也要带上编号**：`AISession.updateMessages` 把 `currentTurnID` 抬到新列表里的最大号（只往前走）。否则恢复快照 / 压缩回写 / 灌样例对话之后，下一条提问会复用旧号并被并进历史里的某一轮。

### 过程区的 Codex 风格输出

- 对照源码：`openai/codex` 的 `codex-rs/tui/src/exec_cell/compact.rs`、`history_cell/activity_preview.rs` 与 `chatwidget/activity_presentation.rs`（本次参考 revision `a69d757cd8ef8310001186865911b69e4b4175e5`）。采用 `• 动作` 主行 + `└` 缩进明细，折叠只留标题行，展开读取保留的全文。
- **折叠就只剩标题行**：标题本身已经在说「思考中…」/「执行 X…」/「处理过程」，下面不许再挂一条「最新动作预览」。踩过：运行中点收起，`previewLabel` 恰好满足「运行中 + 已收起 + 有明细」而显形，同一条 thinking 被标题和预览各渲染一遍，看起来像收起之后又冒出一个新的「思考」块。`AppAgentActivityTranscript.detail` 因此不再有预览分支，展开即全文。
- `AppAgentActivityTranscript` 只负责展示格式；不要在 `ChatMessageAssembler` 中提前截断工具错误和输出。工具预算仍由 Core 管，展示层不做二次裁剪。
- 取消后，展开的过程区将缺少回执的工具标为「未收到结果」。判定来自轮次终局和条目的 `hasToolResult`，空文本回执仍算已收到。
- `AppAgentActivityView` 保留运行中阶段图标；无失败的完成轮隐藏阶段条。终局失败只在阶段条标记位置，有明细时点错误图标可展开。失败原因和操作由 `ChatFailure` 在结果区展示。工具条目自身的失败结果仍属于真实过程明细，可以在展开后查看。
- 运行中默认展开，结束默认收起；显式选择由 `expandedActivityTurnIDs` / `collapsedActivityTurnIDs` 保存，阶段重建和终止事件均尊重用户选择。切换会话时清空。
- 当次运行的最新 assistant 回复按「半屏有效列表区域 + 用户消息尾部仍可见」决定初始留白，内容顶对齐、空白留在下方；外层几何未就绪时先用 fallback，首次真实几何到达后接管。内容增长沿既有阶梯策略单调增加，当前连续阅读期间不因几何变化、成功、失败或折叠缩高。同会话收起时保留绑定，重新展开先检查消息、轮次和实时输出版本；内容相同就保留现有行与滚动位置。切回会话、内容变化后重新浏览或显式刷新时，已结束的尾回复恢复实际内容高度，仍在运行的回复保留已分配高度。`reloadFromSession` 默认代表重新浏览；运行通知 / 终局事件调用时必须显式传 `preservingReplyHeight: true`。用户消息始终按实际高度。
- **跨重建的行状态一律挂在稳定身份上，身份由有意义的字段生成**：`ChatRowIdentity` =
  `turn(turnID:role:)`。`turnID` 由 Core 分配并随快照落盘，一轮里「用户气泡 / agent 回复」用 `role`
  区分，所以这两项就唯一确定一行。**不能用 `ChatMessage.id`**（每次组装都是新 UUID）。
  还没拿到编号的乐观占位退化成 `transient(UUID)`，只在本次列表内有效，下一次重建被权威行取代。
  不用「创建时间 + 同秒编号」那一路：`ChatMessage.timestamp` 是 assemble 时的 `Date()`，不是消息真正
  的创建时刻，做不了稳定 key；真正稳定的时间戳是 `turnRecord.startedAt`，而它与 `turnID` 一一对应，
  再拼进身份只是冗余。`startedAt` 只用在 `isSameLatestReply` 判断「新旧快照是不是同一轮」。
- 实际内容高度由 `ChatMessageHeightCache` 测量并缓存：**身份 → 宽度桶 → (测量输入, 高度)**，
  同时保留几个宽度（旋转 / 分屏 / 拖窗回来都能命中，桶数有上限 + LRU 淘汰，否则连续改宽会变成内存泄漏）。
  高度不挂在 `ChatMessage` 上：它是值类型，每次重建都是新实例，挂上去的高度会跟着实例一起消失。
  失效用**计算式判等**（`Input` 的 `Equatable`，含 `suppressResolvedActivity` / `isActivityExpanded`），
  不设 dirty flag —— 命令式标记漏一处就是行高偏小 + `clipsToBounds` 把正文裁掉。展开态不预存两份高度，
  而是作为判等输入之一，变了才重测。
- 当前回复的**已分配高度**由列表独立持有（不是内容高度，是占位留白）：乐观占位转权威记录时保留，
  换会话显式重置；宽度变化只重测内容，不降低当前轮已分配高度。增长是一条显式命令
  （`reserveLatestReplyHeight()`），`rowHeight(at:)` / `heightForRowAt` **纯读不写** —— 把增长藏在
  getter 里会让「读一次高度」等于「消耗一次增长」，刷新前后两次取值相等就把该提交的 batch 短路掉了。
- 思考和工具明细共用一个带高度上限的内部 `UIScrollView`（具体上限见 `AppAgentActivityView`），超出内部滚动，全文不裁剪；短明细按实际高度。高度上限必须在模板 cell 首次 Auto Layout 测量时生效，不能依赖布局后再回写高度。展开后的过程行使用不可编辑但可选择复制的 `UITextView`，自身不滚动，复用已有文本视图而不逐字拆建整棵 stack。
- 过程明细的**阅读位置同样归列表**（`AppAgentChatMessageListView.activityDetailPositions`，
  按 `ChatRowIdentity` 索引），`AppAgentActivityView` 只负责「应用」和「上报」：存在视图里就等于存在
  「谁碰巧复用了这一格」上，行滚出屏幕再回来会归零或串到别的行。
  位置是 `AppAgentActivityDetailPosition`（offset + **是否贴底**两项：只记 offset 的话，明细追加后
  offset 没变但已经不在底部，「运行中跟随最新一行」就断了）。只在**用户拖动**时上报
  （程序化恢复也会走 `scrollViewDidScroll`，那时布局可能还没完成、最大 offset 是 0，回写会把存好的位置抹成 0）。
  乐观占位转权威记录时按身份迁移；收起不覆盖（过程区隐藏时直接 return，不写 offset）；
  换会话 / 清历史由 `setMessages` 按「还在列表里的身份」过滤后一并清掉。
- 流式尾回复在同一个 `UITableView` 的尾部视图中布局。一次测高同时用于分配和调整尾部高度，历史行继续用原来的精确高度。终局继续保留本次展示期间的高度，释放留白或追加下一问时并回普通历史行。阅读位置和贴底共用原来的滚动坐标。
- 展开态变化经同一条行高刷新链路同步布局。历史行原位配置现有 cell，同高度不更新表格，高度改变才用空 `performBatchUpdates` 重新取高。正文渲染输入不变时保留已有富文本与选区。cell、contentView 与过程区都用 `clipsToBounds` 裁切，避免自动收起时旧文本短暂画到相邻行。没有明细且没有失败信息的完成轮隐藏整个过程区，即使保留了展开偏好。
- Demo 的 `-show-sample-conversation` 可叠加 `-focus-sample-activity`（定位折叠摘要）或 `-expand-sample-activity`（经列表折叠链路展开）；样例工具失败必须显式设置 `isError: true`。这些参数只用于程序化截图，不替代真实触摸验收；灌样例会清空当前 Demo 会话，请使用隔离模拟器。

### agent 回复的 markdown 渲染

`ChatMessageCell` 里 assistant 正文走 `AppAgentMarkdown.attributed(...)`，用户自己的话保持纯文本。三个坑都实测踩过，改这个文件前先读注释：

- **尾回复的测高和显示共用一份富文本**。列表只保留尾回复最近一次解析结果，按正文、字体和颜色判等。宽度变化仍要重测行高，可复用解析结果。
- **`NSAttributedString(AttributedString)` 不认块级结构**：`AttributedString` 把标题/列表/段落记在 `presentationIntent` 里，转成 NSAttributedString 后这些元数据不产生换行，整篇会糊成一段。必须按块边界自己补换行。
- **只有空行分隔的块才算不同块**：`- 甲\n- 乙` 会被并进同一个块，光看 intent 分不开。所以解析前先做一遍块级规整（`normalizeBlocks`）：块之间补空行，列表项/表格行自带字面量前缀。前缀刻意用不成 markdown 标记的形式（无序用「• 」，有序序号后跟不换行空格），否则会被解析器当列表标记吃掉、列表项又并回一块。
- **属性一律用 `NSAttributedString.Key` 写**，不要用 `attributed[range].strikethroughStyle` 这类动态查找：同名属性在 UIKit 与 SwiftUI 两个 attribute scope 里都有，动态查找会挑中 SwiftUI 那个，而本 target 不链接 SwiftUI —— 直接变成链接错误（`Undefined symbols: SwiftUI.Text.LineStyle`）。
- **每个 run 从解析结果转过来**（`NSAttributedString(AttributedString(slice))`），只覆盖字体与正文色：按字符串重建 run 会把解析器给的 `.link` 丢掉，链接就只剩样式、点不动。删除线记在 `inlinePresentationIntent` 里、转换时不落成属性，要额外补 `.strikethroughStyle`。
- **GFM 表格**：系统解析器不认，会退化成普通段落且各列直接拼在一起。`normalizeBlocks` 把表格改写成「表头：值」的条目行。真表格渲染要引入第三方渲染器，暂不做。
- **围栏内保留原文**。闭合围栏要和开头使用同一种符号，长度至少相同，后面只能有空白。只在整块前后补空行，块内的列表符号等交给代码块原样展示。

`Tests/UI/AppAgentMarkdownTests.swift` 断言的就是渲染出来的字符串（块要各占一行、表格不粘连），改渲染逻辑先跑它。

### 网页与新窗口

聊天正文中的网页链接、Workspace 本地文档中用户点击的 HTTP(S) 链接由 `AppAgentWebBrowser` 打开。原有工作区文档继续留在自己的 WebView，脚本自动导航、iframe 和本地锚点仍由原文档策略判断。长按链接的选择、拷贝和预览保留系统行为。

独立页面用 `AppAgentWebBrowser.open(_:from:)`。需要在浏览器内完成选取时，创建实例，配置右上角操作并展示 `container()`。宿主已有网页容器时，可在 `WKUIDelegate` 的新建窗口回调里调用 `openWindow(configuration:from:externalURL:)`，返回得到的 WebView。使用 WebKit 传入的配置保留 opener，并用空的内容控制器隔离宿主脚本。外部链接始终使用显式传入的原始入口，避免交接验证流程里的临时地址。

后退优先返回当前 WebView 历史，无历史的子窗口返回父窗口。页面可以通过 postMessage 向 opener 返回数据，再调用 window.close()。支持网页提示、确认和文本输入。Google 账号登录引导系统浏览器打开原链接，外部登录结果不会自动交回应用。

## 输入栏多行草稿：按行长高，7 行封顶

输入区是 `AppAgentTextView`（`UITextView`），键盘「发送」键产出的 `\n` 被拦下当发送，粘贴的多行文字照常写入。

- **高度只有一个出口**：`AppAgentInputBar.expandedHeight(forWidth:)`。输入区与按钮等高（40pt），上下与 bar
  各距 8pt；文字放得进 40pt（一两行）时 bar 保持 `barHeight`，放不下时 bar = 文字高度 + 16，
  到 `AppAgentTextView.maximumVisibleLineCount`（7 行）封顶，之后框内滚动。
  语音模式恒为单行。测量宽度与布局共用 `inputAreaWidth(forBarWidth:)`，二者不会算出两个宽度。
- **只在真正变化时布局**：测量结果按输入区宽度缓存，草稿变化才作废。草稿变化后先重排一次文字区
  （文字在一两行内换行时 bar 高度不变，但文字区要跟着内容长高），高度与当前 bounds 不同才回调
  `inputBarDidChangeExpandedHeight` 让控制器重排整条 bar。语音按钮显隐切换（有无草稿）时重排一次输入区。
- **文字容器宽度跟随 frame**：`AppAgentTextView.layoutSubviews` 把 `textContainer.size.width` 同步成
  frame 宽度。UITextView 的折行、`sizeThatFits`、`contentSize` 都看容器宽度，不同步就会按旧宽度排版，
  出现「测出来的行数与画出来不一致」。
- **贴底向上长高**：`AppAgentInputBarFramePolicy.Context.expandedBarHeight` 决定展开态高度，frame 底边不动。
  resize 收窄时高度随宽度从多行线性回到单行（`expandedHeight(forWidth:context:)`），与输入区淡出同步，
  收成胶囊时不跳变。
- **面板跟着让位**：`AppAgentChatPanelGeometry.inputBarHeight` 进入 `listBottomInset`、peek 高度和 peek 紧凑框高度，
  长高的输入栏仍能盖住最小态面板，展开时列表底部为输入栏留出空间。
- **文字区没有任何内边距**：`textContainerInset` 为 0、`lineFragmentPadding` 为 0，文字区高度贴合文字并在
  输入区里垂直居中；输入区左右已有按钮间距，不再额外留白。滚动时下一行不会从边距露出半截；点文字区外的
  空白由 `hitTest` 转交给文字区。
- **滚动判定不用 `contentSize`**：它要等下一轮 layout 才更新，frame 刚长高时还是旧值；用内容排版高度判断，
  需要滚动才滚动、不需要就把内容钉回顶部，不会在长高瞬间把首行滚掉。草稿超过可见行数（`isContentScrollable`）时，输入区里的竖向拖动交给文字区滚动，不触发上滑弹键盘 / 下滑收键盘。

## 输入栏右侧动作槽：加号 / 发送 / 停止

对照另一个 agent app（ChatGPT iOS）的输入栏：右下角那一格是**一个槽三种形态**，不是三个按钮堆在一起。
`AppAgentInputBar.trailingAction` 由两个输入派生，优先级固定：

- **有草稿 → `.send`**：蓝色实心圆 + 白色 `arrow.up`，**语音按钮一起隐藏**，界面上只剩「把这段话发出去」；
- **无草稿 + loop 运行中 → `.stop`**：同一个蓝圆 + 白色 `stop.fill`（配上圆底就是「外圆内方」），语音按钮照常可用；
- **其余 → `.plus`**：原来的加号。

- 点发送直接提交当前文字和附件，技能由模型按需加载。空输入框未获得焦点时可长按说话，获得焦点后显示「发消息...」，长按使用系统文本编辑手势。
- **形态只由派生决定**：点击统一走 `trailingActionTapped` 按当前形态分发，外面不要再判一遍草稿。
  `hasDraftText` 会 trim 空白（纯空格不给发送按钮，否则是个点了没反应的死按钮）；语音长按的
  `canBeginVoiceInput` 仍按「空白也算已输入」判，两者刻意不同。
- 输入栏绑定当前会话执行器的 `activeRunID`。切回会话先绑定观察者并立即读取快照，活动结束时 Core 在终局写入、任务释放后通知 UI。
- 停止只取消按钮所代表的 run。执行器同步清除该 run 的身份，迟到的停止操作不能取消后续任务。气泡从对应的 turnRecord 显示终局。
- 在同一会话发送新消息会打断上一轮并复用并发额度。在另一个会话发送消息时，各自的执行器独立运行。
- **撞并行上限要弹窗，不许静默 return**：上限 9（`RunGovernor(limit: 9)`，只算 `delegationDepth == 0`
  的顶层会话；`delegate_task` 派出去的子会话完全豁免）。撞线时 `sendMessage` 在任何乐观 UI 之前就阻断，
  弹 `makeConcurrencyLimitAlert(runningCount:)` 告诉用户「已经有几个在运行」，**草稿留在输入栏**
  （`finishInputBarAfterSend()` 排在这道闸之后）。曾经这里只写一行日志就 `return`，用户的感受是
  「点了发送没反应」。Core 侧 `AISession.sendMessage` 仍是权威闸门，并通过
  `AIAgentDelegate.aiAgent(_:session:didRejectRun:)` 把 `AIAgentError.concurrencyLimitReached` 交给宿主，
  宿主自己那套 UI 要不要提示由它决定。上限是产品策略可调，但「撞线必须可见」这条不许退回去。
- **圆比加号里的圆再大一圈，但不铺满整格**：`trailingActionCircleSide = 24 + 8`（`plus.circle` 的符号尺寸
  再加半径 4pt——实心圆得压得住这一格），居中摆在加号那 40pt 的格子里；图标按这个圆的比例给
  （`arrow.up` 16pt、`stop.fill` 12pt，均 semibold）。圆比整格小但点按范围不许缩：`bo_hitAreaOutsets`
  外扩 4pt 补回整格（约定：命中区用 BOUIKit，不手写 `hitTest`）。
  `applyTrailingActionGeometry` 同时让 frame 和淡出 alpha 跟着 `plusButton` 走，bar 收窄 / 收起时一起淡出。
  `Tests/UI/AppAgentUITests.swift` 锁住三态、圆的尺寸与居中，以及「格子角上仍算命中」。

## 加号面板与附件条

点加号进入**附件输入态**：键盘收起，屏幕底部升起一块面板托着输入栏。面板是一张 4 列正方形格子的网格
（`UICollectionView`，格间距 8pt、圆角 12pt）。第一行是「拍照」「图片」「文件」，第四格留空。App **已有**相册读取权限（含有限访问）时，
后面接最近的照片，使用 aspect fill、无底色和 1 像素浅色描边。SDK 从不申请相册权限。

- **面板和输入栏同级，不是 `inputView`**：`AppAgentAttachmentPanelCoordinator.containerView`（纵向铺满、自身不挡点击）
  直接挂在 `AppAgentViewController.view` 下、排在输入栏之上，里面是一个 `BODragScrollView`，面板是它的 `panelView`。
  面板与展开的对话面板左右对齐，四列格子按面板实际宽度等分。拖动只改变**展示高度**，收起时展示高度为 0。
  有相册读取权限时，默认档是顶部留白 + 3 行格子 + 2 个行间距 + 底部安全区 − 8pt，最多占可用高度的一半。全屏档顶边到顶部安全区下沿。
  无相册读取权限时，默认档和最高档都是固定行加底部安全区，上滑保持原高度，下拉仍可收起。
  `AppAgentAttachmentPanelGeometry` 统一计算两种状态的高度，格子边长按像素向下取整。
  最近照片读整个相册，不设张数上限（`PHFetchResult` 按需取对象，缩略图只在格子显示时请求）。
- **输入栏只避让到默认高度**：`inputBarBottomAvoidanceHeight` 在附件输入态取 `min(展示高度, 默认高度) + 空隙`，
  空隙 `inputBarGap` = 8pt，让面板顶边和输入栏底边之间留一条缝。有照片列表时，从面板默认高度里扣除这 8pt。
  空隙跟面板内容一起在收起档上方 60pt 内淡到 0。输入栏往下最多退到底部安全区（它的原位），面板再往下收到 0 时不跟着掉进安全区，
  移除面板时也不跳。从键盘切过来时面板起点也减掉空隙，输入栏原地不动。
  走输入栏原有的键盘避让参数（`Context.keyboardHeight`）。面板往上拉到全屏时输入栏不动、被面板盖住；往下拉时
  输入栏跟着往下。展示高度每次变化都经 `onDisplayHeightChanged` → `layoutInputBar(reason: .attachmentPanel)` 重排，
  遮挡区多一块 `.attachmentPanel`。附件输入态期间键盘高度不参与避让，收键盘的过渡不会让输入栏跳一下。
- **展开 / 收起只有一条路**：都是面板滚到目标档位（`scroll(toDisplayHeight:)` + `.systemScroll`，逐帧发布展示高度），
  输入栏和面板内容透明度都跟着展示高度走，离收起档 60pt 以内内容透明度线性降到 0。面板本身（`AppAgentAttachmentPanelView`）
  是不透明底色的容器，透明度只改它里面的 `contentView`，收起途中不会露出面板后面的对话或宿主页面。展开从收起档滚到默认高度；点叉滚到收起档；
  用户下拉到收起档也一样。停稳（`didBecomeIdleAtDisplayHeight`）在收起档才移除面板并回调 `onCollapsed`，
  控制器再调 `inputBar.hideAttachmentPanel(showKeyboard:)` 退出附件输入态：叉变回加号是因为状态变了，不直接改按钮。
  收起途中面板不接受触摸；再点加号直接滚回默认高度。进入附件输入态与开始文字输入共用对话面板的档位规则。
  发送、收成小球、切到语音都会退出附件输入态。
- **下拉收起在松手那一刻生效**：BODragScroll 在松手时经 `willMoveToDisplayHeight(reason: .dragRelease)` 给出最终落点，
  落点是收起档就退出附件输入态（加号复原、控制器收尾），不等 `didBecomeIdle`——减速 / 回弹还要滑一段，等停稳再切会慢一拍。
  面板留在屏幕上把剩下一段滑完、输入栏继续逐帧跟随，停稳后才移除；期间禁止手指再拖回。只认 `.dragRelease`：展开时
  从收起档起步的那次滚动也以收起档为目标，不能当成收起。提交推到下一轮主线程，避免在回调里改状态打断刚开始的减速；
  执行前按最近一次落点（`latestMoveTarget`）再确认。回归见 `testCollapseCommitsWhenReleaseTargetsCollapsedHeight`。
- **下滑收起与键盘共用一个手势**：附件面板也是输入态。输入栏原有的「下滑收键盘 / 上滑弹键盘」统一按
  `isInInputState`（键盘弹着或面板展开）判断，下滑走 `endInputState()`：面板展开就收起面板，键盘弹着就收键盘。
  面板展开时上滑不会再去唤起键盘。回归见 `testSwipeDownOnInputBarEndsAttachmentInputState`。
- **点输入框切回键盘**：输入栏跟随键盘上移。附件面板保持原位置和不透明，收到系统 `keyboardDidShow` 后用 0.2 秒淡出，结束后隐藏、复位并释放相册缓存。
  外接键盘没有软键盘展开事件时走同样时长的淡出。交接中重新打开附件会取消这次收起。
  Mac Catalyst 没有软键盘，加号改成系统菜单。
- **选了一格先收面板再弹选择器**：`inputBar(_:didSelectAttachmentSource:)` 之前 inputBar 已经收起面板并让出焦点。
  图片用 PHPicker（`selectionLimit` = 剩余张数，无需相册权限），文件用 `UIDocumentPickerViewController(asCopy:)`，
  都在 `AppAgentAttachmentPicker` 里，选完 `addAttachments(_:)` 放回输入栏。
- **固定行和照片列表在同一个面板里**：拖拽容器的嵌入视图 `AppAgentAttachmentPanelView` 从上到下是固定行
  （拍照 / 图片 / 文件，第四格空）和相册照片列表，展开、收起、下拉都是这一整块一起动，不存在两层动效对不齐的问题。
  有照片列表时，默认档按三行内容计算，短窗口按半高封顶，为上拉和固定行淡出留出行程。固定行不随照片列表单独滚动。曾经把固定行放在拖拽容器外、靠逐帧对齐几何去拼，展开收起时两层节奏不一致，已改掉。
  拍照要宿主 Info.plist 有 `NSCameraUsageDescription`，没有就提示不可用；Mac 菜单里不放拍照。
- **高于默认高度时面板内部换布局**（`setHeaderReveal`，进度到默认与全屏正中间为 1）：层级从下到上是固定行、标题栏、列表。
  默认时标题栏顶边与列表顶边对齐、藏在列表下面；进度增加时列表顶边从固定行底边移到标题栏底边，标题栏从列表顶边移到面板顶部
  （比列表多走一个标题栏高度，于是逐渐露出）。标题栏不改透明度，默认时只是被不透明的列表盖住；
  固定行位置不变，透明度 1→0，开始淡出就不接收点击。默认高度及以下布局不变。
- **点格子不收面板**：拍照 / 图片 / 文件只让出输入焦点再弹系统选择器，选完回来面板还在。照片是勾选：未选中什么都不画，
  点一下右上角出现主题色编号圈（第几张），再点取消。`inputBar(_:didToggleRecentPhoto:selected:)` 传 `PHAsset.localIdentifier`；
  控制器在 `recentPhotoSelections` 里记「照片 → 附件 id」，先打勾再读图，读完 `addAttachments(_:)`，取消勾选移除对应附件。
  附件被点叉移除或发送清空时经 `inputBarDidChangeAttachments` 同步去掉勾。勾选数（含还在读图的）不超过图片上限。
  格子里的缩略图不联网，只在读原图时允许从 iCloud 下载。
- **标题栏**：左上角叉，点了回到默认高度；没完全露出时不接收点击。
  中间是相册下拉（标题 + 箭头，默认「所有照片」）：点开在标题栏下面铺一层相册列表盖住照片（封面、名字、张数，当前相册打勾），
  顺序是所有照片、系统相册（个人收藏、最近添加、截屏、自拍、人像、实况、全景、连拍）、用户相册，空相册不列。
  选一个就换照片列表并回到顶部，已勾选的照片不受影响。没有相册权限点了不展开。
  相册列表从上往下展开、从下往上收回（0.2 秒，帘子式裁切，列表本身不挤压）。展开不等数据：读相册要逐个相册查张数，
  相册多时几百毫秒，所以放后台读（`AppAgentRecentPhotos.loadAlbums`），先展开空白底，读完再填。读到的名字、张数、封面
  缓存在面板上（`cachedAlbums`），收起相册列表不清、再展开直接用；面板关闭时清掉（`discardAlbumCache`），晚到的读取结果按代号丢弃。
  只缓存相册摘要，不缓存照片。标题栏开始收回（往下拉）就收起相册列表；每次重新展开面板回到「所有照片」。
  数据在 `AppAgentRecentPhotos.fetchAlbums()` / `fetchPhotos(in:)`。
- **附件条在 bar 最上面一行**：`expandedHeight(forWidth:)` 在原高度上加一行缩略图（含叉的外伸），单行草稿也因此长高；
  输入区与按钮排在它下面，按钮仍贴底。附件条左边与最左侧圆形按钮对齐、横跨整条 bar。resize 收窄时附件区和多行一样线性让出。缩略图 72pt；
  图片不满 4 张时最后一张右边有个加号格，点它直接弹相册，选满后隐藏。
- **附件也算草稿**：有附件就给发送按钮，文字可以为空；`dispatchOutgoingMessage` 从 `inputBar.attachments` 取附件，
  打字发送和语音转文字都会带上，`finishInputBarAfterSend()` 一并清空。
- **文件附件的暂存文件谁来删**：选文件时就拷进 `agent://workspace/attachments/<id>/`。发送前点 × 或再选一个文件替换旧的，
  inputBar 回调 `inputBar(_:didDiscardAttachments:)`，控制器调 `AttachmentFileStaging.discard` 删掉那个目录。
  发送后的 `removeAllAttachments()` 不回调，文件要留给后续轮次用 `file` 工具读。漏删的（进程中途被杀、会话被永久删除）
  由 `AIAgent.restoreAll()` 之后的启动清扫兜底：没有任何会话（内存 + 存储里的活跃与废纸篓）引用、且放了超过 24 小时的目录才删。
- **气泡里的缩略图按附件 id 缓存**（`AppAgentAttachmentImageCache`）：消息里存的是压缩图片的 base64（透明 PNG 保留透明通道，照片用 JPEG），滚动时不能每次整张解码。
  附件 id 也进 `ChatMessageHeightCache.Input` 和 `hasEquivalentContent`，否则行高不会因附件重测。

## 语音输入：底部面板与松手判定

录音面板的上弧两端对齐输入栏顶边，取消和编辑跟随上弧。面板内松手发送，上滑按左右分区取消或编辑。
输入栏底边距窗口底边不超过 120pt（含底部安全区）时，面板和发送热区铺到窗口底边，保留上沿 8pt 的手势容差。
超过 120pt 时，面板和发送热区的下沿用直线对齐输入栏底边，切换选区时面板保持原位，滑出下沿松手取消。

## 语音输入：太快松手算误触

`AppAgentVoiceInputCoordinator` 从 `begin`（= 面板亮起）开始计时，松手时不足
`timings.minimumValidPress`（生产 0.3s）就按**误触**处理：直接 `requestStopRecording(reason: .cancelled)`
关面板，**不走** send/edit 那条「多录 `trailingCapture` 尾音 + 等最终结果」的收尾，也不发送、不进编辑态、
不再补一次震动（按下那一下已经震过）。

- 判定不看松手落在哪个区（send / edit / cancel 一律作废）：这次交互当没发生过。
- 时间钩子是注入的（`init(now:)`），单测用假时钟推进；`.phase1` 把 `minimumValidPress` 设成 0，
  所以同步 `begin → end` 的老用例照旧验收尾逻辑。
- 键盘模式还叠着长按自身的 0.2s，所以那条路径实际要按住约 0.5s 才算一次有效语音输入。
- 用例：`Tests/UI/AppAgentVoiceInputCoordinatorTests.swift` 锁「0.2s 松手作废且无尾音请求」与
  「0.31s 照常进收尾」。

## 语音输入：识别引擎可切换

- 协调器不持有固定识别器：每次开始识别时向 `AppAgentVoiceRecognitionCentral.default.activeRecognizer`
  要一个，之后的停止 / 收尾请求都发给开始时那个（`activeRecognizer`），中途切换引擎不会串线。
  预热判断按**当前选择**问 `canPrewarmNow`，不问上一次会话的引擎。
- 选中的引擎没注册（这次打包没带）或 `isConfigured()` 为假时回退系统识别，语音输入永远可用。
  用例：`Tests/UI/AppAgentVoiceRecognitionCentralTests.swift`。
- 引擎实现要和系统识别守同一套时序：`requestFinishRecording` 先补录 `trailingCapture`，再等最终结果，
  超时用当前最好文本发 `.ended`；收尾期出错也按 `.userStopped` 结束，不丢已识别内容。
- 第三方引擎放独立 product（不进 `Sources/`），只依赖 public API；网络引擎可把等最终结果的下限调高。

## 面板几何与写入判等

### 几何常量归 nonisolated 的 metrics 命名空间

输入栏与面板的几何常量都住在 `Sources/UI/AppAgentGeometry.swift` 的
`AppAgentInputBarMetrics`（`barHeight` / `innerPadding` / `buttonSize` / `minimumInputAreaWidth` /
`collapsedMinWidth` / `minimumExpandedWidth` / `expandedCornerRadius`）和
`AppAgentChatPanelMetrics`（`navigationBarHeight`）里，**不要再挂回视图类的 static 上**。
`AppAgentInputBar` / `AppAgentChatPanelNavigationBar` 是 UIView，Swift 6 下整类都是 `@MainActor`
隔离的，挂在它们身上的 static 也随之被视为主 actor 隔离；而 `AppAgentInputBarFramePolicy` /
`AppAgentChatPanelGeometry` 是刻意不带隔离的纯函数几何层（好让布局推导能在单测里直接调），
于是每个 nonisolated 读点都会被 Swift 6 点名一次
（`main actor-isolated static property 'X' can not be referenced from a nonisolated context`，
实测 40 处）。这些数没有主线程语义，一份真相放在 nonisolated 的命名空间里，两边都读得到。

### 写之前先判等（`bo_setFrame` / `bo_isScrolledToBottom`）

BOUIKit 0.2.0 起还提供几何层：`bo_setFrame` / `bo_setBounds` / `bo_setCenter`（不变就不写，返回是否真的写了）、`bo_isApproximatelyEqual`（容差默认 0.5pt）、`bo_maximumContentOffsetX/Y`、`bo_isScrolledToTop/Bottom`、`bo_isContentBottomVisible`、`bo_setContentOffset`。`Sources/UI/AppAgentGeometry.swift` 里的 `isApproximatelyEqual` 只是转发到 `bo_` 版本，别再写第二套容差。

**「贴底」有两个口径，别混用**：消息列表用 `bo_isScrolledToBottom` 判断包含 `adjustedContentInset` 的真实底部，以 `bo_maximumContentOffsetY` 为滚动目标。普通单次更新使用按当前屏幕 scale 换算的 **1px** 容差；BODragScroll 连续改变展示高度的跟手路径使用 **0.001pt**，避免逐帧判定和写入产生阶梯抖动。在更新消息、高度或 inset **之前**记录是否贴底，更新后才对齐新目标；首次分配视口仍强制到底。`bo_isContentBottomVisible` 只用于诊断，不能作为跟底条件，否则会提前跳过 inputBar 和间距占用的 bottom inset。

**最新回复占位空白的唯一例外**：初始留白基于半屏有效列表区域，并为用户消息尾部保留可见空间。列表滚到真实底部时，短回复的多余留白留在回复下方，用户消息尾部仍可见；跟随判定与写入共用原容差，用户上翻后不强拉，历史行和用户尾行仍按真实底部。

判等真正值钱的是三类写入，这几处必须走 `bo_`：

- **每帧驱动**：`AppAgentRegionDebugViewController.refreshOutlines` 的 `outline` 由 CADisplayLink 刷新，绝大多数帧几何没变。
- **写入有副作用**：给 scrollView 写 frame 会顺带重算并夹取 `contentOffset`（`AppAgentChatPanelCoordinator.updateLayout` 的 `dragScrollView`）；已经贴底还调 `scrollToRow` 会打断在飞的减速动画（`AppAgentChatMessageListView.scrollToBottom`）。
- **frame 承载动画**：重复写同一个 frame 会打断在飞的 `UIViewPropertyAnimator`。

其余 frame 写入点**不必**逐个包：它们多数已在更粗粒度上短路（`AppAgentChatPanelView.applyLayout` 的 `guard layout != appliedLayout`、容器与 `AppAgentInputBar.setInputBarFrame` 的 `isApproximatelyEqual`、`applyTableViewFrame` 的自带判等），剩下的只在 `layoutSubviews` 里跑一次，包一层只是噪音。

### 对话面板从输入栏向上展开

输入栏先根据宿主预留高度、键盘或附件面板确定底边。对话面板以同一底边为锚点。最小态的裁切区域与输入栏重合，内容和阴影隐藏，输入栏上方的拖拽提示保持可见。半屏态将内容顶边移到输入栏顶边与顶部安全区下沿的中点；全屏态对齐顶部安全区下沿。键盘与附件输入期间也可切换这三个档位。拖动期间内容和手柄保持不透明。输入栏停在默认底部时，半屏和全屏的消息列表随面板铺至窗口底边，消息可从输入栏后方滚入底部安全区。输入栏抬高或贴键盘时，面板底边与输入栏对齐。

宿主在 `AppAgentUIDelegate.appAgentHostReservedBottomHeight()` 中返回系统安全区之外的额外预留高度，页面切换后调用 `invalidateHostReservedBottomHeight()` 刷新。宿主配套页面或 SDK 工作区展开期间预留高度归零。输入栏的位置独立于对话面板档位。

`AppAgentChatPanelContainerView` 把固定尺寸的滚动画布平移到输入栏底边，协调器使用画布坐标中的顶部安全区计算三个档位。停靠时在新几何中保留业务档位，拖动途中沿用实时展示高度。键盘动画使用系统通知给出的时长与曲线，输入栏、画布和面板内容在同一动画上下文中更新。

**派生写入一律直接提交、继承调用方的动画上下文**。三条硬约定（都是实测踩出来的，别再回头加 trick）：

- **不剥动画**。面板内部几何曾经走 `UIView.performWithoutAnimation`，于是裁切窗口瞬跳到终态、内容再慢慢滑上来，看起来就是「先落后键盘、再跳一下」。
- **裁切与圆角用 `clipsToBounds` + `layer.cornerRadius`，不用 `layer.mask`**。`layer.mask` 拿不到 UIKit 动画块的隐式动画（实测 `animationKeys()` 恒空，`CATransaction.setDisableActions(false)` 也救不了），而它又是唯一的裁切者；手工给 mask 补 `CABasicAnimation` 能治全屏那次跳动，但 `path` 那条会在半屏高度制造「内容重绘半截闪白」。面板背景同理改成 `layer.backgroundColor` + `cornerRadius`、**不设 `shadowPath`**（让 UIKit 从 layer 形状自己推，形状变化才跟着 frame 一起动）。面板四角始终同半径，只用一个 `cornerRadius`，`AppAgentChatPanelShapePath` 因此整个删掉了。
- **列表不做「高度冻结 + 按锚点平移」的中间态**。`updateVisibleArea` 直接写 tableView 高度，然后在「原来贴底」时 `scrollToBottom(animated: false)`；顺序不能反——视口变矮会把贴底的 offset 极限推高，落点必须在高度写入之后才算得对。曾经为此加过裁切容器 + 冻结高度 + 位移 + 收尾复位的一整套，结果它和 viewport 的裁切各走一条时间线，反而更跳。

`Tests/UI/AppAgentChatPanelGeometryTests.swift` 锁住三条：三个档位相对输入栏和顶部安全区的位置、键盘出现与收起后的停靠位置，以及 viewport 的裁切与圆角。
