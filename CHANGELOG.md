# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.2.4] - 2026-12-30

- Clear session UI and tool discovery state when history is cleared. Resume paused timeouts when a queued UI operation is cancelled.
- Handle OpenAI Responses stream completion and limit buffered HTTP error bodies to 64 KiB.
- Fix a crash when hotfix scripts call Objective-C methods on Swift root classes. Validate native signatures, argument values and known UIKit object types before dispatch in hotfix and runtime inspection calls.
- Handle streamed Anthropic server tool inputs in native web search and suggestions without dispatching client tools.

## [0.2.3] - 2026-12-23

- Share native and WebView visibility checks, reveal web controls in nested native scrollers and include host-rendered text in hierarchy summaries. Hosts can opt in to compact, foreground-only web layout hints.

- Show and filter image input support in model settings. Verify image and tool use during speed tests and route image requests through enabled models without changing the text default.
- Add authorized WKWebView scrolling and single-use DOM clicks with target checks. Distinguish dispatch from completion, expire temporary highlights and preserve JavaScript expression results.
- Keep model input capabilities and per-reply request attribution. Recover from explicit image rejection without replaying tools, and flag repeated reads that return identical evidence.

## [0.2.2] - 2026-12-23

- Clarify how to match panel boundaries and preserve system materials when recreating a reference design.

- Document minimal app integration and optional host tool customization with copyable prompts and verification steps.

- Clarify how to page through web results and resume a truncated field. Explain when a workspace measurement needs a separate call or fewer parameters.

## [0.2.1] - 2026-12-23

- Include relevant geometry in workspace layout warnings and clarify how to combine custom artwork and actions with button groups.

- Add optional action rows and icon grids with adjustable density and separate tap and face heights. Support live layout and material checks in workspace verify, plus opt-in foreground glass capture for native slots.

- Let sheet content scroll behind floating glass tabs while keeping the last row reachable. Keep regular native glass visible on floating tabs and capsule fields in fading headers. Avoid false glass warnings in offscreen verification.

- Allow hosts to opt declared bulk slot commands into a 2 MiB JSON budget while retaining 16 KiB for ordinary commands.

- Let independent Workspace reads opt into concurrent slot updates while keeping host actions serialized.

- Reuse measured chat row heights and completed step summaries when reopening activity details. Keep the existing row animations and clear diagnostic text on collapse.

- Keep transparent padding clear on Workspace buttons and tabs and soften pressed-state dimming on native controls.

- Update the current reply in place when a session snapshot leaves the chat history unchanged. This avoids reloading the table and preserves text selection and actions on earlier replies.

- Keep individual tool failures in expanded activity details while a turn runs and after it answers. Preserve failure indicators for unsuccessful turns.

- Allow skills to skip the automatic request index while remaining discoverable on demand. Hosts can defer previous turns’ skill references without changing saved history.

- Align file cards 8 pt below the reply text or Workspace icon row.

- Add optional bounded text rows with empty-field collapse and a scroll fallback in Workspace.

- Add scoped batch reads for selected DOM fields with UTF-8 budgets, local HTML continuation and stale node checks.
- Share the Workspace image policy between live pages and verification. Hosts can opt in to HTTP(S) images.

- Keep floating tools aligned with inset sheets during viewport resizing. Fade following tools and their native material together above half height.
- Use Clear for independent controls on glass sheets and Regular for standalone controls. Keep field actions on one surface. Remove extra fills, strokes and shadows from glass and blur, with solid fallbacks for reduced transparency.

- Surface representative repeated content and its host in scoped WebKit summaries, with paths for further inspection.
- Keep nested button artwork at its authored size and clarify native view selection in the slot guide.
- Identify the first differing index or count in failed Workspace list checks without disclosing expected text.

- Defer sheet header and footer size writes outside ResizeObserver delivery. Workspace verification uses the captured safe area and excludes clipped parts of floating controls.
- Read up to eight workspace guides in one request.
- Support inline and host-provided button symbols with size defaults for labels and icon-only controls.
- Show the failed Workspace observation in verification receipts and use neutral symbol guidance for placeholder icons.
- Add opt-in workspace buttons with adaptive material, configurable image clipping and host-declared avatars.
- Default workspace web controls to light glass and keep native backdrops out of the captured document layer.
- Simplify design and skill guidance. Workspace layout warnings now flag uneven icon alignment in repeated controls without blocking edits.

- Expose the current document identity to workspace host actions for isolating transient state.

## [0.2.0] - 2026-12-22

### 宿主升级

- 自定义工作区工具改为实现 `WorkspaceContentTool.writesWorkspace(for:)`。用 `create` 新建任务，`open` 切换已有版本，后续写入默认沿用当前任务。
- 快照格式升级到 4。旧开发会话只读，升级前请保留旧数据备份。需要回退时请同时恢复旧版 SDK、配套宿主及升级前的数据。

### Workspace

- 首次展示前，后台任务可以保存隐藏插槽的数据和状态。取消任务时丢弃修改，成功时不产生空白页面。
- 宿主可用 `hostTopics` 按需提供 H5 操作说明。精简通用指引，允许按任务组合组件或自定义页面。
- 保留用户在后台提交期间改选的版本及最新数据。清空页面同步移除依附布局，截图按层级合成多插槽和 Sheet。验证副本支持共享字段和输入缓存。
- 原生 Sheet 在释放手势时向下层插槽报告目标档位，新增可选的内容跟随开关，实际档位仍在停稳后保存。
- 模板可用 `cacheKeys` 按共享输入复用 Item 内的结果。切换选择和版本时统一匹配，未命中清空。H5 和原生插槽支持批量更新共享字段和校验请求输入后写回。
- 统一 Item、V0 起的不可变模板和跨版本运行数据。新快照格式 4，旧开发会话只读。运行时事务校验必需结果。
- 支持多个原生插槽、共享状态、原生 Sheet 和悬浮按钮。宿主可用 WorkspaceSlotContext 绑定。更新业务结果时用 replacesResult 表达并发冲突，版本随模板变化自动生成。

### 新增

- 公开 `AISession.isEditingDisplayedWorkspace`，允许宿主在提交定向编辑时检查用户是否切换了历史结果。
- 对话运行时默认展开精简步骤，手动收起只显示标题。宿主可通过 `AgentUI.toolActivitySummaries` 提供本地化步骤。原始执行日志移到调试开关下，最新回复的预留高度策略保持不变。

### 调整

- 根据用户需求选择直接回答或工作区展示，追问时延续相关目标和选择。
- 将明确请求、纯咨询和关键歧义的处理统一到 SDK 共享工具指令。可用时通过 `clarify` 提供实际候选，保留宿主授权和业务确认。

## [0.1.2] - 2026-12-21

### 新增

- 宿主可按需启用 `app_state(scope: "page", field: "visibleContent")`，分开返回当前页屏内与已加载的屏外文字，保留明确的选择状态。自动摘要不变。
- Workspace 组件索引直接说明悬浮按钮组如何跟随面板及默认材质。
- 主动建议可从调试日志查看接口返回的输入、输出 Token 数，不记录用户行为明细。
- `AISession.decideSuggestion` 通过一次 Responses 或 Claude Messages 请求选择已有候选、按需联网并附引用，或放弃推荐。
- 主动建议可显式携带宿主上下文，单个候选也能放弃。宿主可用 `AISession.searchWeb` 在不创建对话的情况下通过会话授权检查搜索公开信息。
- 内置 `web_search` 通过当前模型协议检索公开信息，支持 Responses、Claude Messages 和支持搜索的 Chat Completions。保留宿主搜索实现，缺少可核实引用时返回错误。

### 修复

- 模型设置页测速时实时显示进度和耗时，状态保持单行，暂停和继续测速时保留提示区高度，避免挤动下方模型。整轮完成后展开完整状态，按首个文本响应耗时排列未选模型。已选模型始终按用户指定的优先级置顶。
- 原生页面查询说明优先按字段文字查找，避免长视图树被截断后漏读页面内容。
- 对话面板与工作区按实际回执显示待返回的工具数量，最后一项单独显示。对话面板在工具阶段沿用本次回答的计时。
- Workspace 页面指南补充原生布局就绪条件，避免首屏在文档解析时过早调用宿主或插槽。明确连续输入时合并请求、复用结果与停止空闲任务。插槽和宿主调用共用通道，忙时回传 busy，参数超长时说明 16 KiB 上限。

## [0.1.1] - 2026-12-21

### 新增

- 宿主可以按 WebView 实例读取可见页面快照。DOM 摘要复用现有脚本，并在导航、超时或取消后丢弃过期结果。
- 工具可以通过 `Tool.localValueReference(_:)` 返回本轮引用。SDK 在端上将完整值填入流式回复或后续工具参数，模型历史保留简短模板。

### 优化

- 网页清单与 DOM 摘要缩短地址中的长 JSON 参数，保留页面原始 URL 供宿主读取。

## [0.1.0] - 2026-12-21

### Added

- 独立管理原生插槽布局状态，网页上报的触摸区域格式错误或超限时停用本次触摸穿透。

- 模型设置支持授权导入和跨页面测速。切换服务时隔离只读授权和可编辑草稿，保留已选模型及顺序。

- 聊天气泡按失败原因显示操作入口。首轮网络失败且尚无回复或工具活动时，可以手动重试并保留草稿。

- 会话恢复时复用模型仍能看到的工具与操作指南。指南更新或历史回执移除后重新下发。

- Workspace 原生插槽可通过 `supportsDOMAnchor` 允许网页用 CSS 设置位置和尺寸。触摸和截图只覆盖可见部分，未声明锚点的页面继续全幅显示。
- 相册图片附件保留透明 PNG 的透明通道，普通照片继续使用 JPEG。
- Workspace 的 H5 手册先说明页面规则，再列常用组件。面板外观、悬浮按钮跟随和调色选项按需读取。页面验证会提示可能遮住原生插槽的不透明底色。

- 结果呈现按可视化效果选择。单项结果也优先使用合适的宿主工具、原生插槽或 Workspace 组件，多项推荐默认使用 Workspace。

- 工具回放区分调用失败和结果截断，保留截断标记。

- 回复里的主要操作短链接紧邻工作区状态图标，图标、文字和箭头垂直居中对齐，两处保留独立点击区域。带摘要或缩略图的卡片仍单独展示。（Codex）

- 宿主可用 `ChatActionContent(isPrimary: true)` 为本轮保留主要结果入口。同级取最后一次成功操作，后续普通操作不覆盖主要入口。（Codex）

- 宿主可用 `AppAgentSettingsStore.removeEndpoint(_:)` 移除单个已保存的接口。移除当前接口后暂停模型请求，保留其他服务的配置。（Codex）

- 宿主可用 `AgentUI.sendUserRequest(_:for:)` 发送用户明确点选的操作。沿用当前会话、草稿和附件检查，普通建议继续用 `prepareDraft`。（Codex）

- 设置直接打开模型配置，自定义接口可在「连接信息」中切换或新增。成功回答默认隐藏处理过程，宿主可通过 `AppAgentSettingsStore.alwaysShowThinkingProcess` 开启。（Codex）
- 模型优先级支持按名称和协议即时筛选。清空搜索后按勾选顺序置顶，拖动可调整优先级。可单独测试已选项或匹配项，测试中显示进度并支持停止。（Codex）

- 模型配置按接口地址分别保存，切换 OpenAI、Claude 和自定义接口可恢复各自的密钥、请求头和模型顺序。宿主可独立打开设置页。显示偏好改名为「回答后保留处理过程」。（Codex）

- `view_find` 可读取宿主补充的渲染文字。脚本用 `uiFind` 定位控件。宿主预览和脚本 `uiEdit` 共用 `NativeViewEdit` 校验、应用和撤销属性修改。（Codex）

- `app_ui` 和 `app_runtime_inspect` 支持用 `view_find` 按文字定位原生控件。临时补丁可随回执提示宿主的保存入口。（IDEV、Codex）

- 工具可通过 `Tool.confirmValues` 按 `_reply` 声明的格式返回已核实的值。字段不完整或格式不受支持时交还模型。设备信息支持只取系统名和版本号。

- 热修复安装回执列出已注册事件，事件派发可通过 `onFailure` 接收回调异常，只有显式返回 `false` 才请求重试。调用标准属性 setter 前校验运行时可识别的对象类型。

- Model discovery accepts more catalog formats and distinguishes malformed responses from empty lists.
- Hosts can select the fastest tool-capable model with bounded text probes followed by tool checks in latency order. Failed selections can report a safe failure category.
- The design-to-page skill can reuse earlier uploads and host-provided frame images. It distinguishes Workspace previews from lasting host changes.
- Allow hosts to check reminder notification ownership on the delivery thread before dispatching UI work.
- Support preparing reusable native slots at the start of a user turn and checking when a single tool action can provide a verified reply.
- Explain app behavior in plain language by default and expand technical details on request.
- Responses diagnostics count events and UTF-8 payload bytes by category. Requests and tool argument objects use stable key ordering.
- Model request diagnostics report provider and tool timings, network transaction sizes and durations, and token usage including reported cache reads, writes and reasoning.
- Multi-operation tools can send a guide with the first result of each operation, keeping follow-up details out of initial tool definitions.
- Consecutive safe reads can run together without crossing mutations or UI actions. Tool guidance distinguishes flexible task lists from required sequencing and supports visual checks when receipts are inconclusive.
- Hosts can forward local reminder notifications to AppReminderNotificationHandler. Deferred taps resolve the current reminder when the host can present it, including after a cold launch.
- Saved reminders appear in chat as soon as they are attached. Tap to edit the activity, notes, date, alert time, notification settings and host choices, including place lookup when available.
- Tool confirmation survives automatic retries with no reply or tool calls. Built-in guidance prefers host receipts to routine screenshots.
- Hosts can optionally defer the hotfix tool to a named tool group.
- Tools can verify single actions and two-step results locally before replying, with explicit model opt-in and automatic fallback.
- Workspace 桥 v6 增加 `hostApp.requestChanges`。宿主可接入用户确认后执行的变更，页面可保留草稿。
- Workspace 支持原子批量编辑、长文件续读和随写入验证，可检查提交前输入与多行结果。
- Workspace 支持滚动到验证目标、检查输入有效性和报告待真机验证的原生动作。独立数字输入在提交时遵循页面声明的上下限。
- Workspace 手册仅在存在同时提供命令与事件的插槽时提示双向选择，具体的对象绑定由宿主提供。
- 宿主网页、原生插槽和对话操作可共用开页入口，确认目标页打开后按前台会话绑定收起工作区和对话面板。
- 新增无需配置模型的 iOS 权限界面回归，覆盖免确认、始终允许、重启保留和撤销后重新确认。
- 诊断包加入可离线逐步查看的工具事件摘要，记录轮次、调用 ID、发起与返回顺序及终止原因。
- 可选的历史截图试点。普通跨轮请求只发送会话引用。当轮截图和明确指定的旧图可直传，旧图可用 `session.read_image` 按需读取。
- 宿主可在诊断会话的首条消息前用 `AISession.preloadToolGroups(_:)` 预加载指定工具组，省去一次模型加载请求。
- Workspace 首屏只为默认左上角的浮动开关避让一次。卡片内重叠的标题或内容行局部缩进，滚动和拖动开关期间保持排版。
- 会话工作区增加可选的只读指标插槽。固定副本可追溯工具原消息并撤销增删，同一来源共享订阅，过期和实时读数只更新内存中的展示。
- 本地报错演示加入并发工具逆序返回和收到部分结果后自动停止两个场景。
- 宿主可把已解析的列表引用随用户消息提交。引用随会话保存，仅随所属轮次发送给模型和宿主工具。Demo 的 Browse 页可离线验证同名项重排、旧版本回复和失效拦截。
- 增加模型工具引据回归，覆盖结论正确但引用错对象、错日期或错条件的情况，支持离线回放和按配置运行真实模型基线。
- 后台任务到期后在执行检查点暂停，等待界面或决策时释放后台任务。宿主可用 `BackgroundActivity.installExpiring` 提供执行机会和到期信号。
- 宿主工具可通过 `SessionUIBoundTool` 分开数据准备和界面提交。等待原场景不消耗工具超时，同会话按提交顺序执行。界面失活期间合并对话刷新。
- 工具可根据实际回执保存手动重开的参数，例如锁定已经选中的对象，并跳过待选择的结果。
- 宿主工具可为成功调用提供原生操作行或摘要卡。用户可在原回复中再次执行，操作随会话保存并遵守当前权限。
- 前台 Workspace 网页可调用 `appAgent.ui.setDisplayState("expanded" | "collapsed")` 并读取执行回执。宿主可按已安装的补丁槽投递生命周期事件。
- 宿主通过 `setDisplayState` 整体收放 app agent。展开恢复会话面板档位及 Workspace 开关，浏览 Workspace 可单独让出对话面板。
- Workspace 网页调用 `switchView` 时会校验前台页面与会话绑定。已暂停的页面会收到失败回执。
- 聊天从发送时起显示阶段图标与模型轮数，等待响应时显示本次请求已等的秒数，执行工具时显示工具名。
- SDK 提供可编辑的提醒确认卡和本地通知排程。宿主可在用户确认后保存提醒，支持提前提醒及到点再提醒一次。
- 模型配置页提供 OpenAI、Claude 与自定义接口三种入口，可直接探测和测速，模型列表标明默认与备选。
- 宿主可通过 AppAgentUIDelegate 限制浮层的屏幕方向。长按语音面板从出现到关闭始终保持打开时的界面方向。
- Workspace 支持在临时 WebKit 页面中检查交互前后的状态。通用滑动面板支持正文拖动、嵌套滚动和自适应收起高度。
- Workspace 默认浏览保留输入栏和对话拖拽条。全屏浏览可用 `fullscreen: true` 将输入栏收成小球，工作区保持可操作，点小球恢复原对话档位。绘制期间，H5 右上角同步显示本轮聊天摘要和实时输出，生成时标题显示「正在生成」和循环的三个点，结束后自动消失。
- 助手回复可交付文件和 ZIP。图片在会话中展示缩略图，点开可分享原图。用户发送的照片和助手交付的图片共用黑底全屏预览，支持双指缩放、轻点图片或点左上角 × 关闭。iOS 18 起可从缩略图展开并收回，开启「减弱动态效果」时使用淡入淡出。宿主工具可直接交付内存数据或临时文件。

### Changed

- 模型设置分离服务草稿、连接表单、列表展示和页面探测。关闭草稿页时取消临时测速，已交给 Agent 的测速继续运行。

- 离线工具回放用已导出的会话补充跨进程历史，区分实录与快照，按批次标记失败回执，相同运行只显示一次。（Codex）

- 输入栏底边距屏幕底部不超过 120pt 时，语音面板和发送热区延伸到屏幕底部。超过 120pt 时保留上弧，下沿横线与输入栏底边对齐，滑出下沿松手取消。（Codex）

- 兼容的会话字段扩展沿用原格式版本。快照版本缺失或无效时为 nil，AISession 初始化时用 recoveryState 代替 isHistoryReadOnly，原只读查询仍可用。（Codex）

- 会话归档、清单增量更新和工作区清理改为显式操作。界面读取统一由 `app_ui` 提供，调试时可用 `includeClasses` 查看类名。补丁开关要求明确目标状态。（Codex）

- Use `AgentUI.canShowSuggestion` and `showSuggestion(_:symbol:action:onOpen:onClose:)` for suggestion bubbles. The notification callback is now `receive(_:opened:showReminder:)`.

- 精简 `app_user_defaults` 和 `web_fetch` 的工具说明，下载大文件的处理提示只在响应截断时提供。（Codex）

- 宿主使用播放类音频会话时跳过语音预热，长按仍可录音。结束时仅恢复仍由录音占用的配置。（IDEV、Codex）

- 热修复和运行时检查统一校验内存管理调用，支持直接调用 `new`、`copy`、`mutableCopy` 并接管返回对象。（IDEV、Codex）

- 精简文件、会话、截图、原生界面和工作区参数说明。会话读取统一展示 offset 和 limit，保留旧调用的分页语义。

- 精简工具定义。设备与宿主信息、朗读与振动、网页读取与任务委派、网页检查按组加载。工作区支持按需读取 H5 和单个原生插槽的协议。
- Saving and applying endpoint settings each normalize the input once. Provider registration and model selection share the same ordered configuration.
- Session snapshots use format 2 with `workspaceSnapshot`, `chatAction.content` and explicit tool result flags. Other versions are read-only.
- Session reads use `offset` and `limit` only. Session ownership uses the saved owner ID.
- Removed the one-time model migration hook and text-based tool error inference.
- Reminder reads reuse sorted plans while the file is unchanged. Repeating the same Workspace configuration skips tool installation across existing sessions.
- 工作区仅更新标题或状态时保留网页和滚动位置。浏览工作区时实时显示会话进度，隐藏的消息列表在重新展开时刷新。
- `SystemPrompt.Kind` 区分可复用规则、本轮规则和记忆参考。标准 OpenAI Responses 将可复用规则放入首条 `developer`，其余按需写入 `instructions`。显式缓存网关、Anthropic Messages 和 Chat Completions 延续原有布局。
- 决策请求通过 `allowsCustomInput` 明确声明是否提供「自定义输入」。模型的 `clarify` 工具继续接收自由文本。
- Workspace 收放使用圆形裁剪。圆心随按钮移动，页面内容保持原位置和尺寸。输入栏和对话面板随宿主底部预留同步移动，按钮落在更新后的停靠位置。
- 对话面板顶栏长按收起按钮进入会话设置。快捷菜单也可只提供选项，锚点主操作可选。Workspace 使用固定顶栏槽，并随对话面板实际高度在顶栏和输入栏之间连续交接。 输入栏内收紧 Workspace 图标与语音按钮的视觉间距。
- Workspace 在页面、对话面板顶栏与输入栏之间复用同一枚收放图标。圆形磨砂背景只在 Workspace 停靠位置淡入淡出。回复下方的蓝色或灰色实心块用于选择工作区内容，保留会话的工作区显隐和按钮停靠位置。
- Workspace 区分就绪结果和提前预览。就绪后切换不再显示进行中提示，预览仅显示当前步骤，工具返回后即时更新。
- Workspace 页面桥升至 v5。输入栏、小球及附件面板的拖动只发布最终遮挡。带原生插槽的 H5 在滚动和拖动页内面板停稳后刷新自动触摸穿透，网页内容更新独立于原生布局事件。
- 复杂规划、多项建议和分组对比默认通过会话 Workspace 交付，包含只请求查看或建议的任务。快速结果一次交付，耗时结果可先展示已核实的首屏再分批补充，聊天保留简短摘要。
- 悬浮球首次默认停在右下方，拖动后记住用户选定的位置。长按菜单的展开箭头指向屏幕中间，收起箭头指向小球落点所在的一侧。
- 流式回复独立调整尾部高度，回复变长时保留历史阅读位置和贴底跟随，避免逐条查询历史行高。
- 模型请求只列尚待加载的工具组。没有可加载的组时，省略加载入口和相关说明。
- 精简 Workspace 的常驻工具说明，保留首帧、更新、显示和交接规则。
- 组装模型请求时优先复用会话已安装的工具实例，减少重复构造。
- Workspace 系统提示在首次生成页面前就要求图例或卡片保持正常边距，给受遮挡的文本行声明局部横向避让。
- Debug Demo 首次启动时使用本地 `config.json` 指定的模型。已保存的接口设置和显式清除优先。
- 长对话从列表尾部按消息 ID 定位当前回复。首段正文即时显示，后续至少间隔 0.4 秒再在显示帧应用最新正文，完成、失败和停止立即按会话记录收尾。
- 最新一条助手回复用同一份 Markdown 富文本测高和显示，正文或样式变化才重新解析。
- 小球态可提交已授权的宿主和会话界面操作。目标窗口场景暂时失活时，已准备的界面操作等原场景恢复后再复核并提交。取消、切换会话或隐藏整套界面会丢弃待提交操作。多场景宿主可从 provider 接口接收目标场景标识。
- 宿主开页受理后收起对话面板、工作区和键盘，保留输入栏。回复中的操作链接和摘要卡沿用工作区入口的正文间距。
- 会话回复下的纯标题操作使用蓝色文字和箭头。有副标题或缩略图的操作显示摘要卡，历史回复会使用宿主当前提供的操作标题。
- SDK 的 SwiftPM 与 EasyBox 接入均使用 Swift 6 语言模式，iOS 最低版本保持 15。宿主命令通知仍同步返回，后台线程提交会得到原有的错误回执。
- 上下拖动对话面板时，宿主和工作区网页在停稳后收到最终遮挡。重新展开同一会话时复用已有消息行，后台内容变化后再刷新。
- 输入框获得焦点时显示「发消息...」，空输入框在键盘收起时可长按说话。发送按钮直接提交文字和附件，模型按需调用技能。
- 普通截图的全屏、局部及所有 scope 均免 SDK 内省授权。scope 仅选择目标，允许混合 SDK/宿主视图与毛玻璃背景像素，统一使用 UIKit 层级渲染；保留 scene、取消、图像与落盘边界，其他工具权限不变。
- App 暂时失活或切到后台时，Workspace 保留已展开的页面和原生插槽，恢复后继续使用原页面。宿主插槽可在失活时保存交互状态。
- 切换或关闭会话面板后原任务继续执行。切回后可查看实时进度，停止按钮只控制当前会话。
- Workspace 开关展开时，实心色块在边框内居中，四边等距。
- 简答留在对话，多维比较、图解和交互结果优先用会话 Workspace，可使用宿主插槽、H5 或两者组合。成功交付展示的回答在正文左下角显示无圆底的工作区图标，可切回该回答的内容。
- 启用运行日志后，默认控制台只显示警告和错误，各级日志照常落盘。移除语音手势和快捷操作长按的临时控制台输出。
- Workspace H5 桥 v4 支持具名插槽命令、能力查询和原生事件订阅。宿主可将选定事件交给所属会话的下一次模型请求。
- 工作区浮动按钮可拖至系统安全区四边。停靠边和沿边位置随会话及页面快照保存。
- Workspace 内容写入后立即返回会话回执。前台诊断由查看操作返回，页面动作超时会取消尚在等待的宿主任务。面板遮挡变化继续通知网页，保留有效的触摸区域。
- Workspace 的 H5 底部面板独立于消息桥实现。预览和已保存页面复用声明式面板及拖动手势，保留自定义页面的手动绑定入口。
- 宿主开页回执使用布尔字段 `revealHostInterface`，控制台标签为 `HostUIHandoff`。检查结果的产品或实现视角由 `HostInspectionPerspective` 指定，决策卡片入口统一为 `AppAgentDecisionCardController` 和 `showDecisionCard`。
- 宿主开页工具可通过当前会话的受理回执收起工作区和聊天面板，保留会话内容。
- 对话提问默认展开「自定义输入」，点整行即可开始输入。切换到预设选项后，本题草稿保留，切回即可续写。修复键盘布局刷新导致编辑焦点和草稿丢失的问题。
- Workspace v3 支持回复中的「浏览」、模型立即切换和网页 switchView。输入栏收球时保留原对话档位；页面通过 layout 快照获取系统安全区和实时遮挡矩形。
- 用户上传的图片随会话保存。后续轮次和切换模型后可按附件 ID 重读。
- 工作区网页打开宿主页面时等宿主受理再收起工作区和输入栏；宿主拒绝时保留当前页面。
- 对话面板顶栏的会话设置按钮改用横向三点图标。
- 对话面板旋转时同步更新嵌入面板尺寸、消息列表视口和当前档位的展示高度。三个档位统一从输入栏底边向上展开。键盘或附件改变输入栏位置时，最小态仍由输入栏完全盖住，半屏展开可用距离的一半，全屏到顶部安全区。面板竖向收起时保持不透明，到达最小态后仍显示拖拽提示条。输入栏默认贴底时，半屏和全屏的消息列表与背景一起铺至窗口底边。附件切到文字输入后保持可见，待键盘完全展开再用 0.2 秒淡出并收起。附件面板默认最多占可用高度的一半，横屏上拉时功能行渐隐并露出相册标题栏。
- 附件选择面板与对话面板共用宽屏限宽布局，旋转和分屏时照片网格随面板宽度重排。
- 输入栏收成小球时只有对话面板淡出，工作区不再跟着淡出消失：它按会话数据继续显示，用户点工作区左上角的收起按钮才收起。
  对话面板收起、只剩工作区展开时会话仍在前台，`canAffectHostUI` 随之成立。
- 新增 `SessionUIBinding` / `AISession.uiBinding`：会话是否绑定在界面上（nil = 未绑定）、界面是否显示、对话面板展开、
  工作区展开、App 是否 active 各自记录，`isChatPanelVisible` / `isWorkspaceVisible` / `isForeground` 由它们推出。
  只在内存里，由界面层唯一写入，不影响数据写入。`AppAgentUIState` 新增 `isWorkspaceExpanded`（构造参数新增，破坏性），
  `AppAgentUIChangeReason` 新增 `.workspace`。App active 改由对话界面统一观察，工作区 UI 不再自存显隐和前后台副本。
- 工作区插槽新增 `AppAgentWorkspaceSlot.designGuide`：宿主说明该插槽显示时上层 H5 该怎么设计（布局、交互、与插槽配合），
  以 `H5 OVER SLOT <name>` 小节拼进 workspace 使用手册，位于通用说明之后、宿主补充说明之前。
- 发给模型的历史只保留最近 1 个带图工具结果（原为 2），更早的截图换成占位文字并提示「已保留更新的截图，屏幕没变就不必重截」。
- `screenshot` 新增 `target`：`app`（默认，原行为）、`workspace`（当前会话前台工作区，插槽 + H5 合成）、`screen`（整屏所有窗口）。
  后两者不需要授权、不支持落盘。插槽协议新增 `AppAgentWorkspaceSlotView.snapshotImage()`（默认 nil = 按普通视图渲染），
  引擎绘制的插槽返回自己的截图。`target=app` 时若工作区在前台，结果说明提示改用 `target=workspace`。
  工具描述、Profile 截图规则和 workspace 手册同步写明三层关系与「看一次就回复」。
- 加号面板改成 4 列正方形格子网格，格子之间有间距、都有圆角。「图片」「文件」两个功能格是整格浅灰底，图标和文字都在格子里。
  App 已有相册权限时，后面接最近的照片（aspect fill，1 像素浅色描边），点一下直接加入附件，面板不收起；
  SDK 不申请相册权限。
- 加号面板不再作为输入框的 `inputView` 顶替键盘，改为和输入栏同级、盖在输入栏之上的 `BODragScrollView` 面板：
  默认最多展示 3 行格子，按可用高度的一半封顶，可上拉到全屏、下拉收起（三档：收起 / 默认 / 全屏；收起档高度为 0，不露出底部安全区那一截）。输入栏只避让到默认高度，
  面板拉高时不再上移，下拉时跟着下移。展开、点叉、下拉收起都是面板滚到目标档位，输入栏逐帧同步；
  接近收起档的最后 60pt 面板里的内容渐隐（面板底色不透明，不露出后面），停在收起档才移除并退出附件输入态。最近照片不再限 120 张，可以翻完整个相册。
  面板从上到下是固定行（拍照 / 图片 / 文件；新增 `AppAgentInputBarAttachmentSource.camera`，需宿主配置
  `NSCameraUsageDescription`）和只放相册照片的列表，整块一起拖动；上拉时列表与标题栏上移、固定行原地淡出。点照片是勾选 / 取消勾选（只在选中时显示右上角编号），
  点固定行也不收面板；上拉时露出带叉的标题栏，点叉回到默认高度。标题栏中间是相册下拉，可切换「所有照片」、系统相册与用户相册；
  相册列表后台读取、点开立即展开（0.2 秒从上往下），本次面板展示期间缓存相册摘要。
  面板顶边和输入栏底边之间留 8pt 空隙（默认高度减掉这 8pt，输入栏位置不变）。输入栏去掉 1pt 边框，只保留外阴影。
  点输入框切回键盘时，输入栏随键盘移动，附件面板在键盘展开后淡出。
  `AppAgentInputBarDelegate` 新增 `inputBar(_:didToggleRecentPhoto:selected:)`、`inputBarDidChangeAttachments(_:)`、
  `inputBar(_:didChangeAttachmentPanelVisibility:)`（均有默认空实现）；
  `AppAgentOccludingArea.Kind` 新增 `.attachmentPanel`、`AppAgentUIChangeReason` 新增 `.attachmentPanel`；
  `AppAgentUIState.keyboardHeight` 在附件输入态下报面板的避让高度。
- 对话面板宽度跟随输入栏：等于输入栏静止展开宽度加两侧 12pt，最多到窗口宽。横屏 / 宽屏输入栏有最大宽度时，
  面板收到最窄与输入栏等宽、展开时只多出两侧间距，不再从输入栏两侧露出内容；旋转、分屏后重新对齐。
- 工作区安全区（页面 JS 约定升 v2）：工作区页面铺满整屏（此前顶部按安全区留白、底部没有），H5 背景与插槽都画到边缘；
  底部输入栏（含 peek 拖拽条与宿主预留）计入页面安全区。H5 用 `env(safe-area-inset-*)`（WebView 不再设
  `contentInsetAdjustmentBehavior = .never`），`appagent:layout` 增加 `insets`；插槽新增
  `AppAgentWorkspaceSlotView.safeAreaDidChange(_:)`（默认空实现）。旋转、分屏、横屏左右安全区都会重新下发。
  workspace 工具的布局说明同步：可交互内容留在安全区内、宽窄屏用流式布局。
- 性能：模型请求体与逐行响应的完整日志改由 `Logger.logsProviderPayloads` 开启（默认关闭，关闭时只记请求大小与状态）；
  对话列表滚动诊断 `ChatScrollTrace` 改由 `Logger.logsChatScroll` 开启（默认关闭）。
  过程区刷新只走 `runActivity` 通知一条路径，并按 100 ms 合并，思考 token 不再逐个重建整行、重测行高。
- **Breaking**：宿主入口统一使用名为 `main` 的 `AIAgent.default`。`AIAgentCentral` 保留在 SDK 内部管理未来的多 Agent 注册、创建、查找和删除，当前不向宿主模块开放多 Agent 创建。宿主在首个会话前配置默认实例；Agent 定义和宿主定义共同生效，会话仍可独立创建。
- Skills 支持首轮摘要。宿主自定义界面可通过 Core 接口指定本轮技能。`session.userInvocableSkills()` 列出可选项，`sendMessage(_:attachments:skillName:)` 提交选中的技能。技能工具按所属 Agent 解析技能目录，正文和单个参考文件分别读取。
- **Breaking（0.1.0，未发布）**：原生公开 UI 从 `AppAgentOverlay` / `AppAgentViewController` / `AppAgentWorkspace`
  收口为 `@MainActor AgentUI` / `AgentWorkspaceUI`，不留旧别名；VC/window 为内部实现。`try await AgentUI.start(in:displayState:)`
  返回隐藏 UI，默认 Agent / 初始有效 Session 由 Core 复用与准备；会话只读绑定经 `try ui.setSession(session)`
  校验同 Agent 的精确 active 顶层实例，UI 无 newSession。整套 show/hide 含小球、不停 run / 删数据；隐藏时 setDisplayState 不自动显示。
  quickActions / delegate / navigationAccessory / onNavigationAccessoryTapped / invalidateHostReservedBottomHeight 直接经 ui；
  ui.workspace 默认纯 H5、可选 configure(host:)，isEnabled 只控制 UI，数据仍归 SessionWorkspace；工作区导航独立于宿主导航。
  仅记录破坏性变更，未打 tag 或发布；完整契约见 `docs/UICustomization.md`。
- 固定定义与运行时输入分层：新增 HostAppProfile、AIAgentContext、AISessionContext；宿主状态与消息 Provider 移出 Profile，Session 保留独立上下文基线。
  App 名称与 Bundle 默认解析仅归 HostAppProfile，移除 Profile 的 hostAppName 入口；接入示例与会话来源生命周期已对齐。
  固定定义先于 Memory/动态规则建立缓存边界；变化事实以独立、分来源的 context 消息发送，不改写用户请求。
  Anthropic 缓存断点预算含增长消息，且与 Responses 同一开关：两侧都只在模型声明
  `supportsExplicitPromptCaching` 时下发自动断点（Anthropic 侧此前无条件下发，不识字段的兼容网关会被打挂）；
  Responses 的 `prompt_cache_options` / `prompt_cache_breakpoint` 为显式缓存扩展字段，仅对实现该扩展的网关生效。
- Core/UI 边界收口：`AppAgentWorkspaceTool`（含 `AppAgentWorkspaceSlot`）移入 `Sources/Core/Tools/`，
  UI 类型的 `AppAgentRuntimeOwned` 标记移到 `Sources/UI/AppAgentUIRuntimeConformances.swift`；
  Core 不再引用任何 UI 类型，workspace 前台实况经 `AppAgentWorkspaceTool.liveReporter` 单点回接。
  标准每模型端点配置透传显式缓存能力；动态 Context 采集后的取消/旧 run 不再启动模型请求。
  默认 Agent 配置完成后才发布；会话准备取消不再继续发布首会话或改写选择，测试依赖按实例隔离。
  成功观察按所属轮次增量提交到完整历史，停止/替换不丢已收到的事实；普通 Context 成功提交与宿主来源校验分离。
  恢复中途取消仍通知已发布会话；首次准备与显式恢复共用附件清扫调度，保留引用及年龄保护。
- Session 数据与共享 UI 解耦：H5/插槽数据 API 移到 `AISession`，页面与插槽绑定 Session 实例；
  隐藏 H5 可写所属会话，删除 inactive pendingState，加载完成同步最新状态，文档替换释放旧 invoke 占用。
  Core 按轮保存临时过程、UI 重绑定从 Session 重建；恢复校验与保存失败有限重试沿用现有数据链。
  工作区工具覆盖保留宿主补充手册与插槽元数据，不回写共享工具注册中心。
- Quick actions 支持 App 经 `ui.quickActions` 注入有序的 `AppAgentQuickAction`（标题、
  懒加载 imageProvider、带选中时间的 handler），最近优先、AppAgent设置在最远端；松手关闭菜单后回调，取消不执行。
  图标仅在对应行首次可见时创建，当次菜单缓存/关闭释放；列表超高时原按钮行固定，边缘停留滚动操作区。
  `ui.includesSettingsQuickAction`（默认 true）控制是否固定加入设置行；`ui.presentSettings()` 在 AppAgent 窗口内打开设置页。
- `AIAgent.context.hostStateProvider`（默认 nil）作为所有会话的默认状态来源；会话 install 覆盖、remove 回默认。
  支持值类型的赋值绑定身份，保留每会话基线 / 事件，切换清旧缓存并全量重发，迟到读取与提交不可污染新来源。
- 工作区插槽拆成 `content`（业务展示数据）与 `state`（交互配置），各 2 MiB；H5 仍为 files + state。
  插槽绑定改为 `bind(session:content:state:)`，新增 `AISession.updateSlotContent` / `slotContent`；落盘与概览同步，无旧格式迁移。
- 长按小球从 touchesBegan 起算 0.7 秒呼出 Quick actions：原按钮与无尾箭头融合为底部一行，箭头靠行另一端，
  其余操作紧挨着排在上方，松手展开/收起或打开原设置页，滑远/取消不执行。触发当帧可见，仅保留短回弹；
  所有菜单行统一56pt，原圆形按钮真实边界统一56×56pt，圆环位置和大小不变；收窄时新增留白不抢其他按钮命中。
  按下圆形图标放大 25%，结束恢复。
  `AppAgentInputBarDelegate` 新增 `inputBar(_:didReceiveQuickActionsGesture:)`，默认时长
  `AppAgentInputBar.defaultQuickActionsPressDuration`，仅宿主 App 可经 `ui.quickActionsPressDuration` 修改。
  Demo 用 `-show-quick-actions` 截图验观感。
- 热修复 JS 桥新增方法拦截与反射调用：`appagent.hook / hookClass(className, selector, 'before'|'after'|'instead', fn)`、
  `call / callClass / newObject`，ObjC 侧引擎是 `AppAgentMethodHook`（ObjCSupport，消息转发实现，按类型编码装拆箱
  数字 / BOOL / SEL / CGRect 等结构体）。拦截归槽位所有：eval 失败、`setEnabled(false)`、`remove`、同名重新 `apply`
  都恢复原实现。新增 `DefaultHotfixProvider.applySynchronously(name:javascript:applyMode:summary:)`（`@MainActor`，同步），
  不经过会话、不要求前台 scene，返回时已生效，调用时机由宿主决定；槽位不绑 scene，之后照常列举、开关、移除。
- 新增 App 代发的请求：`AISession.sendAppRequest(_:trigger:)` 由宿主自己发起一轮（如启动时把用户近况交给模型），
  请求是 `AIAgentMessage.appRequest`（role user、source app、hidden），发给模型、开新一轮，但面板不显示用户气泡、
  不给会话起标题；并发上限、终止事件、turnRecord 与 `sendMessage` 一致。`isAppRequest` / `opensTurn` 供判断。
  会话自动起标题改为只看用户真正说过的话。
- 新增会话工作区（`Sources/UI/Workspace/`，见 `docs/Workspace.md`）：数据归会话（`AISession.workspace`，随会话落盘、
  归档、恢复），每个 AgentUI 懒建一个容器、一个页面，每个插槽名一个视图，界面只跟当前会话。宿主可选按名字声明插槽
  （`AppAgentWorkspaceSlot`），插槽铺满 H5 下方、同一时间显示一个；H5 与各插槽各自显隐，state 都是 String→String。
  `workspace` 工具 op：read / write / edit / delete / set_state / clear / show / hide（`target` 不传 = 整体，h5，或插槽名）。
  页面 JS 为 `window.appAgent.workspace` 与 `window.hostApp.invoke`（`docs/Workspace.md`「页面 JS 约定 v1」）。
  工作区和对话面板同属会话内容，放在对话界面的会话容器 `AppAgentSessionContainerView` 里（工作区在面板之下），
  输入栏收成小球时一起收起，不进宿主界面层级。纯 H5 不需安装；宿主可选实现 `AppAgentWorkspaceHost`（扩展开关、插槽、页面动作），
  插槽视图 `bind(session:content:state:)`。不提供借用工作区显示非会话页面的接口。页面动作两种：`hostApp.invoke` 等宿主返回（同一时间一个，12 秒超时），
  `hostApp.send` 单向发出不等结果；都不要求用户点击；动作前是否收起工作区由宿主按动作决定
  （`workspacePageActionHidesWorkspace`，默认收起）。
- 对话面板档位归会话：`AISession.chatPanel`（collapsed / half / full），切会话恢复各自档位；`session` 工具 op='chat_panel'
  （原 op='ui'）。输入栏小球/展开归 AgentUI，不属于会话。
- 展示状态相关 API 统一用 UI 命名：`AppAgentUIDelegate`、`AppAgentUIState`、`ui.delegate` / `ui.state`
  （原 `presentationDelegate` / `presentationState`）。
- 宿主业务工具与 SDK 内置工具分开注册。宿主把工具打包成 `HostToolSet`（namespace、显示名、一句话用途、工具），
  经 `ToolCentral.registerHost(_:)` 注册：工具写本地短名，模型看到 `<namespace>_<name>`；重名、非法名、
  namespace 与内置工具名前缀冲突时整组失败（`ToolRegistrationError`），不静默覆盖。`tool.origin` / `tool.localName`
  供宿主的权限与边界策略使用。系统提示词只多一行来源说明。
- 新增按需加载组：`ToolProtocol.deferredGroup` 非空的工具平时不发给模型，提示词每组一行；模型调新增的
  `load_tools(group:)` 后本会话才带上完整定义。SDK 预置 `debug` 组（`ToolGroups.debug`），
  `app_runtime_inspect`、`app_web_inspect`、`app_user_defaults` 已加入。
- `app_runtime_inspect` 拆成两个工具：`app_ui`（ui_hierarchy / view_tree / view_info / view_activate /
  page_navigate / page_scroll，常驻）与 `app_runtime_inspect`（内存对象读取、反射、写属性，debug 组），
  共用一个 provider。看界面的 `ui_hierarchy` / `view_tree` / `view_info` 两边都有：`app_ui` 用产品语言（页面名、
  用途、控件类别与文字，宿主没说明的页面才退回标题或类名），`app_runtime_inspect` 给类名并附页面说明。
  新增 `HostInspectionContext.perspective`（`.product` / `.implementation`，默认 `.implementation`）和
  `HostPageCatalog.describer`（宿主登记页面名与用途，返回 `HostPageDescription`）。
- 删除 `app_hook_capture`、`HookCaptureStore` 及诊断包里的 `msg-capture/`：桥消息采集口径属于宿主，由宿主自己实现。
- 决策卡片去掉倒计时，也去掉到时自动跳过：用户不选就一直等，会话保持「等用户选择」挂起。
  删除 `DecisionRequest.countdown` / `clarificationCountdown`。等待改挂在进程级
  `AppAgentDecisionCardController.shared` 上，面板只 `attach(_:showCard:dismiss:)` 负责展示（原
  `init(present:dismiss:)` 删除）。面板被释放或换绑 agent 时请求不再被结清成拒绝，下一个面板 attach
  或切回该会话时重新贴出卡片。
- 切会话、换绑 agent、释放对话面板不再停掉正在跑的那一轮。之前它们会取消流消费者，取消顺着
  `onTermination` 停掉 run，等用户的卡片被结清成拒绝。现在只解除消费者（`detachStreamConsumer()`），
  停止只走停止按钮。
- 宿主状态协议重做：状态改成一组「key → 文本」，宿主不再维护版本号，也不再推送增量流。
  - `HostStateProvider` 只剩 `currentState() async throws -> [String: String]`，外加可选的 `fieldDescriptions()`。
    删除 `snapshot()`、`updates()`、`StateCursor`、`HostStateSnapshot`、`HostStateDelta`、`HostStateUpdate`、
    `HostPageDefinition`、`HostWorkspaceState`、`registerPageDefinition`，以及 `AIAgentMessage.stateCursor`。
  - `HostStateMirror` 改名 `HostStateReporter`（会话属性 `session.hostStateReporter`，错误类型 `HostStateReporterError`）：
    它不再同步一份宿主状态副本，职责是把宿主状态汇报给模型。
  - 新增 `HostStateStore`（OC 可用，任意线程读写）：宿主状态变了就 `setField(_:forKey:)`，事件用 `postEvent`，
    字段说明用 `setDescription`；`stableText(from:)` 把字典 / 数组转成固定格式文本。
  - SDK 每次请求模型前都读一次（之前只在每轮开始读），和模型已看到的字段逐个比对：每轮第一帧发全量
    （`HostState`），之后只发变了的字段（`HostStateChange`），没变就不发。单字段超过 4096 字符截断并注明。
  - 读取超时 3 秒（`setStateReadTimeout(_:)`），超时沿用上一份，记 `host_state_timeout` 失败日志；超过 0.5 秒打警告。
  - `app_state` 工具改读同一个来源（`AppStateTool()`，不再要参数），删除 `AppStateProvider`。
  - 消息类型 `host_state_snapshot` / `host_state_delta` 改为 `host_state` / `host_state_change`；旧版本落盘的
    宿主上下文解成空状态，不影响会话解码。
  - 本轮的提问和过程区在读宿主状态之前就上屏。
- 文件附件的暂存文件会被清理了，之前只拷进 `agent://workspace/attachments/`、从不删除。发送前移除（点 ×、或选新文件
  替换旧的）立即删除，inputBar 新增代理回调 `inputBar(_:didDiscardAttachments:)`。`AIAgent.restoreAll()` 之后在后台清扫
  一次：只看 `stage` 建的 UUID 目录，没有任何会话引用、且超过 24 小时的删掉；attachments 下别人放的目录不碰
  （`AttachmentFileStaging.sweep`、
  `AISessionManager.sweepStagedAttachments(workspaceRoot:)`），永久删除的会话的附件也由这里收走。存储读失败时整次跳过。
- 上下文压缩目标从窗口的 60% 降到 40%（触发阈值仍是 85%），压缩后留出更多余量，不会一两次工具往返又顶到阈值。
  模型报「上下文超长」（`ErrorClassifier.shouldCompress`）时，之前会原样重发同一个超长请求直到重试用完；
  现在压缩一次再发，同一轮再超就直接报错。两种压缩都会在过程区给用户一条提示
  （新增 `AIAgentEvent.notice`，持久化在 `AIAgentTurnRecord.notices`）。
- 单次回复撞到输出上限（`max_tokens`）不再直接当成答案结束：已完整收到的工具调用照常执行；
  没有工具调用时保留已输出的部分，插一条不展示的续写指令（`AIAgentMessage.agentNote`，措辞参照 Claude Code），
  每轮最多续写 3 次，正文直接拼接。Anthropic 半截工具参数在 `max_tokens` 时丢弃并续写（之前报
  `malformedToolCall` 被当成可重试错误，同一个请求重发 3 次）；Responses 的 `max_output_tokens`
  带工具调用时同样丢弃并续写（之前直接报错）。
- 续写细节（在真实模型上调出来的）：
  - 新增 `ProviderStreamEvent.discardedToolCall(name:)`，三种协议在撞上限时报出被丢弃的调用名，续写指令点名
    「这个调用没执行，拆小重发」。DeepSeek-V4-Flash 据此把一次 800 字的调用拆成 12 次小调用。
  - 连续两次撞上限都没有正文也没有被截断的调用（GLM-5.3、MiniMax-M3、Kimi K3 会把 300 tokens 全花在思考上）
    就停止续写，提示用户调高单次输出上限，不再白烧剩下的续写次数。
  - 拼接续写时去掉接缝处重复的 2～40 个字（DeepSeek 常把断点前几个字再写一遍）。
- 修 `SimpleContextCompressor` 丢掉最近几轮的问题：之前开头两条无条件保留，最新请求之前的内容全部丢弃。
  开头那条很大时（真实测试里是一段长材料），压缩后只剩「第一轮 + 最新问题」，问「最后一段的暗号」
  gpt-5.6-sol 答成了第一段的。现在开头只在不超过目标 1/4 时保留，其余预算从最新往回留，可以越过最新请求。
- 工具说明分两层：`ToolProtocol.usageGuide`（默认 nil）放详细用法，同一会话第一次调用该工具时由
  `LLMExecutor` 附在结果末尾（成功或报错都附），之后不再重复；上下文压缩后重新附一次。工具定义里的
  `description` 只留「做什么、什么时候用、什么时候别用」，每轮请求不再带整本手册，也不打乱 prompt 缓存。
  `app_runtime_inspect` 说明从约 3.9K 字符减到约 0.8K，`app_web_inspect` 从约 2.5K 减到约 0.5K，原内容移入手册。
- `app_runtime_inspect` 反射参数改为 typed 数组 `arguments`（如 `["Hi", 0]`），旧的 `argumentsJSON`
  字符串和把数组写成字符串的写法仍接受；`value` 写成数字或布尔也按同义文本处理。各参数说明写明归属的 op 与格式。
- 默认工具提示新增 `screenshot` 一条：报告画面变化前先截图确认，地图 / GPU 图层用宿主自己的截图能力。
- 发给模型的历史只保留最近 2 个带图工具结果的原图（`SimpleContextCompressor.retainingRecentImages`），
  更早的截图换成占位文字，提示需要时重新截。之前截图要等到上下文压缩阈值才会丢：真机一轮「看图画马」
  留了 7 张截图，请求体 4.7MB，单轮耗时从约 15 秒涨到约 75 秒。

- 模型探查与重测完成后，已选模型保留优先级并置前，未选模型按首 token 耗时升序排列；
  耗时相同保持原顺序，失败或耗时未知置后，无选择时不再自动勾选接口返回的第一项。
- 模型网络故障沿用有界重试，耗尽后显示请求 Host、脱敏后的系统错误及错误码，
  提示“网络错误，请稍后重试”；取消不误判为网络故障。
- `session(op: models)` 返回当前配置的脱敏接口地址与请求 URL，复用实际请求的 URL 构造规则，
  不暴露 API Key、认证头、URL 用户信息、查询参数或片段。
- 模型设置页新增确认清除，保存/清除检查持久化结果，失败保留草稿并提示；
  清除取消探查并通过 `onSave` 透传空配置。运行时清除取消会话执行、撤销模型选择与回退世代，
  新会话不再隐式采用宿主 Provider；保留聊天历史，配置注册与发布在同一 actor 操作内完成。
- 内置工具入口收敛为 `file`、`skill`、`session`、`device_info` 和 `host_info`，
  `app_action` 在注入 Provider 后自动装配；宿主开发能力继续由独立部署开关控制。
- 修复上下文压缩覆盖聊天历史、并发追加丢消息、并发准入超额、旧流取消污染新轮 UI、
  早期抢占误报内部失败及消息上下文注入丢元数据；循环检测改为 JSON 内容等值并修正乒乓误报。
- `web_fetch` 逐跳校验并授权重定向，补 IPv6/另类 IPv4 私网识别和 UTF-8 安全裁剪；
  工具整数参数统一检查有限值、溢出、小数与区间，修复文件分页溢出和文件名通配符。
- 修复记忆缓存迟到覆盖、瞬态读取失败被缓存为空、禁用记忆谎报成功和负数限额；
  技能 frontmatter 仅按独立分隔行结束，支持引号元数据并保留 CRLF 正文。
- Anthropic/Chat Completions 拒绝损坏工具参数，Chat 不再从 DONE 或非工具终止释放待执行调用；
  三种协议共用 Schema 编码，SSE 兼容冒号后无空格字段；端点/探测校验非正 token 上限和非法超时。
- 宿主状态上报（`HostStateReporter`）、聊天流消费者在静默等待时可释放；agent 换绑结清旧授权与观察，
  决策按 agent 归属路由，语音重启隔离迟到事件，清历史后不复用旧轮展开态，换展示代理补首通知。
- 设置页编辑端点/密钥或关闭后取消探查并按运行标识丢弃迟到模型、错误和可用性结果，
  防止旧端点结果污染新配置。
- 朗读工具等待支持取消与单次恢复，合成器在主线程启停，取消不再等系统回调或误报成功；
  模拟器自检同步受限属性拒绝断言、可见激活夹具与隐藏目标拒绝回归。
- 文档统一 Swift 6 / iOS、Catalyst 15 的要求和当前 Demo/API 路径，精简已完成及过时重构计划；
  当前审计证据、验证结果与后续方案集中到 `docs/OptimizationPlan.md`。
- `app_action` 的常规宿主动作改为 `.moderate`，与模拟用户操作、公开 OpenAPI 导航一致，默认无需 SDK 授权确认；保留只读限制与宿主执行门禁。
- Responses 流失败保留上游 type/code/message，接入既有有界重试与模型回退；未知流错误不默认重试。
  失败、不完整响应及 `[DONE]` 不再输出待执行工具调用，完整响应也拒绝损坏的工具参数。
- 清理 Host Capability、WebInspect、HostContext 与示例中的具体宿主命名，通用 SDK 不再依赖某个
  App 的桥框架、页面容器或后台服务。
- WebInspect 容器使用 selector associated-object UUID；所有 Provider 方法新增 `HostInspectionContext`，
  接入 scene/scope/readOnly/gate，无可见页不回退隐藏页；任意 `eval` 提升为 sensitive。
- WebInspect 参数预检拒绝空目标、错误类型、非法枚举与数值溢出，预算使用精确整数转换；
  原生标注共享持有 isolated world，补充无 scene 的真实 WebKit 测试入口、迟到结果及释放回归。
- 模型诊断日志按请求 ID 关联完整请求体与解析前响应文本，长报文分块保存并强制脱敏；
  补齐 EOF 尾帧、HTTP 错误正文和未知格式记录，修复同秒轮转复用文件及协议异常误记 SUCCESS。
- 会话内直接调用宿主能力的写操作也检查 gate，缺少已安装工具时拒绝；作用域授权后重新检查。
- UI 语义激活拒绝隐藏、透明、禁用的目标及祖先；检查视图的读取路径仍可访问这些目标。
- `app_runtime_inspect` 读取不再限制对象链：`property_value` 可穿过任意宿主对象、字典键与数组下标，
  集合与任意对象按 description 输出（2 万字符截断）；host 范围仍拒绝值里嵌套的 SDK 对象，写入仍限 UI 链与标量值。
  带 `class` 的读写会在控制器树里找最上层实例；未声明 key 报「not a declared property/ivar」，不再误报集合遍历受限。
- 属性观察改为按运行时声明直接读取 getter/ivar，保留明确允许的 UIKit 只读 getter；
  所有 scope 拒绝把普通方法或 KVC 的 `get<Key>` 猜测当成属性，堵住 `.safe` 读取的副作用入口。
- `AppEntryOpeningProvider.openEntry` 保留 Void API，正常返回仅承诺入口请求已受理/提交；
  `open_entry` 返回 `submitted: true`、`completion: "unconfirmed"` 与明确的提交文案，
  `success` 仅表示提交成功，不再声称页面已呈现。提交后不得仅因呈现未确认而抛错，避免诱导重复请求。
- Endpoint Settings 默认地址、密钥、请求头和模型列表均为空，移除内置的默认端点、
  地址与请求头；宿主须显式提供自己的接入配置。
- 设置页保存、模型探查与 Provider 构造统一校验 HTTP(S) 根地址、非空 API Key 和模型 id，
  请求与模型引用使用去除首尾空白后的值；任一启用模型 id 为空即拒绝整份配置。
- 无效配置不生成 Provider / ModelPolicy；应用或注册设置会清理旧的 Settings Provider，
  保留宿主自行注册的其他 Provider。

### Added
- 新 product `AppAgentLifeTools`：系统日历与提醒事项工具 `calendar` / `reminders`（EventKit），可读可写。
  日历支持查日程、找空闲时间、新建 / 修改 / 删除（含重复日程的「只这一次 / 这一次及以后」）；提醒事项支持
  查询、新建、修改、勾选完成、删除，可带到期时间、优先级、重复规则和到达 / 离开某地提醒。
  `LifeTools.register(in:domains:)` 只注册 Info.plist 有权限说明的领域；两个工具在按需加载组 `life`；
  第一次用到才申请系统完全访问。读操作经 `LifeToolsPermissionPolicy` 弹一次权限卡，新建 / 修改为 moderate，
  删除为 sensitive。单独成 product，不用这些工具的宿主不链接 EventKit。
- 诊断包新增宿主补充时机 `AppAgentDiagnostics.registerHostContributor(name:contribute:)`：导出时在后台队列调用，
  宿主把导出时刻的关键信息（开关、计数、状态摘要）写进自己的 `host/<name>/`，返回值作为清单说明；
  补充方抛错只在清单记失败，不中断导出。可与同名的 `registerHostDirectory` 共用目录。
- 输入栏加号面板：点加号后面板顶替键盘出现在输入栏下方，内含「图片」「文件」两个方格；面板展开时加号变成叉，
  点叉收起。图片走系统 PHPicker
  （一次最多 4 张，无需相册权限），长边缩到 1568px 并转 JPEG；文件走系统文件选择器（一次 1 个，上限 20MB），
  拷进 `agent://workspace/attachments/`，64KB 以内的 UTF-8 文本直接内联给模型。选好的附件以缩略图排在
  输入栏最上面一行（右上角的叉可移除，图片不满 4 张时末尾有加号格可继续添加），与文字一起发送；用户气泡上方同样显示缩略图。
  Core 新增 `AIAgentMessage.Content.attachment`、`AIAgentMessage.Attachment` 和
  `AISession.sendMessage(_:attachments:)`，三种 wire 格式都把用户图片映射成多模态块。
- 诊断包新增 `host/<name>/`：宿主可用
  `AppAgentDiagnostics.registerHostDirectory(name:url:maxBytes:)` 登记自己的排查目录，导出时按修改时间从新到旧拷贝到限额为止。
- 语音识别引擎可切换：新增 `AppAgentVoiceRecognitionCentral`（内置「系统识别」，可注册其他引擎），
  `AppAgentVoiceRecognitionProviding` 与识别事件上下文的构造器改为 public。设置页新增「语音识别」入口
  （注册了不止一个引擎才出现），用户选择持久化，下一次语音输入起生效；选中的引擎没打包进来或没配凭据时回退系统识别。
- `ui.navigationAccessory` / `ui.onNavigationAccessoryTapped`：宿主可在对话面板顶栏
  （会话设置按钮左侧）挂一个配套页面开关；读屏读出「已展开 / 已收起」。nil 隐藏，状态由宿主维护。
  `AppAgentNavigationAccessory` 只剩 `isActive` 与 `accessibilityName`，图形不再由宿主传 SF Symbol。
- 新增公开控件 `AppAgentPageToggleButton`（`.bar` / `.floating` 两种底）：一个小窗口图形，展开时上格占大半并着强调色，
  收起时折成顶端一条强调色细线，切换带弹簧动画（减弱动态效果时直接切换），视觉 36pt、点按区域 44pt。
  顶栏开关用它，宿主页面里的收起按钮也用它，两处长得一样。
- 宿主经 `ui.delegate.appAgentHostReservedBottomHeight()` 提供底部控件占用、要求让出的高度（叠加在系统安全区之上，
  不属于安全区）。对话面板收在 peek 时输入栏据此抬高；向半屏展开的过程中输入栏随面板底部延伸同步回到安全区位置，
  半屏及以上面板铺到屏幕底部。键盘弹起时仍贴键盘，收起态胶囊不受影响。
  对话面板四角在任何展示高度都保持圆角，展开到半屏以上不再变成直角。
  输入框获得焦点时，收起（peek）的对话面板自动弹到半屏。
- 输入栏支持多行草稿：`AppAgentInputBar.textField`（`UITextField`）换成 `textView`（`AppAgentTextView`，
  `UITextView` 子类，取代 `AppAgentTextField`）。草稿按行长高，最多 7 行（`AppAgentTextView.maximumVisibleLineCount`），超出后框内滚动；
  两侧按钮贴底。新增 `expandedHeight(forWidth:)` 与代理回调 `inputBarDidChangeExpandedHeight(_:)`，
  只在行数等真正改变高度时触发重排。有草稿时语音按钮让出的那一格并入输入区，不再留白。
- 修复多行输入的三个问题：文字区宽度与排版宽度不一致（输入源按钮显隐改变输入区宽度后按旧宽度折行）、
  换行瞬间文字区没有跟着长高（首行以下被裁掉）、长高瞬间用未更新的 `contentSize` 判断滚动把首行滚掉。
  现在文字容器宽度跟随 frame，草稿变化先重排文字区再通知宿主，滚动判定改用内容排版高度。
- 输入栏最多展开高度从 3 行放宽到 7 行（`AppAgentTextView.maximumVisibleLineCount`），超出后框内滚动。
- 宿主底部预留高度改为「宿主提供、SDK 拉取」：值来自
  `AppAgentUIDelegate.appAgentHostReservedBottomHeight()`（默认 0）。设置 `ui.delegate` 时取一次，
  宿主页面切换后调用 `ui.invalidateHostReservedBottomHeight()` 重新取，值变了才重排。
  宿主 navigationAccessory 或独立工作区开关 active 期间输入栏不让出预留高度，收起后恢复，宿主不必再为工作区自己归零。
  生效值变化时输入栏与停在 peek 的面板一起用 0.2 秒过渡；修复面板停在 peek 时预留高度变小，面板仍停在旧高度、
  比输入栏高出一截。
- 修复：首次布局前请求收起曾被默认展开态
  覆盖掉这次收起，导致悬浮球启动时是展开的。现在首次布局前的请求一律记到 `startsInputBarCollapsed`，由首帧按它落位。
- 统一 `file` 资源工具和 `FileResourceRegistry`：通过 `agent://` / `host://` 逻辑 URI
  发现、读取、写入、搜索、删除和按需解析真实地址；宿主可以注册源码、文档、日志等资源。
- 统一 `session` 工具，合并历史搜索与会话生命周期；Skill Runtime 先返回 metadata，
  正文和 linked resources 只在明确 `load` 时读取。
- `app_web_inspect` 正式 `highlight` / `clear_highlight`：原生透传红框、滚动/布局跟随与导航/离屏清理，
  支持同源 iframe / open shadow 路径、节点 attributes 和坐标说明；补充真实 WKWebView 回归测试。
- 通用 `ToolExecutionGate` 与 `AIAgentProfile.toolExecutionGate`（默认 nil，运行时依赖、不持久化）：
  授权前和执行前检查完整工具参数；拒绝作为工具错误，不申请授权、不执行。
  子任务继承父 gate，发送任务前调用 `prepareDelegation`，供宿主固定子任务权限上限。
- 按类别的权限授权：宿主经 `AIAgentProfile.toolPermissionPolicy`（`ToolPermissionPolicy`）登记权限类别
  （`AppAgentPermission`）和每次调用需要的权限；未授权时弹 `DecisionRequest.permission` 卡，
  选项为允许单次 / 在本会话中允许 / 始终允许 / 拒绝（新增 `DecisionOutcome.allowAlways`）。
  本会话授权记在 `AISession.permissionGrants` 并随 `SessionSnapshot.permissionGrants` 落盘，
  始终允许记在设备级 `AppAgentPermissionStore`；委派任务继承父会话授权但不能申请新权限。
  对话页顶部栏新增「会话设置」按钮，列出当前会话的权限状态并可修改或撤销。
- 决策卡片改为「先选中、再点确定/提交」；长选项默认两行并可展开/收起。提问卡（`clarify`）最后一项固定为
  「其他（自己输入）」（`DecisionOption.customAnswerID`），可跳过；授权卡只给有效选项。两种卡都一直等用户。新增
  `ToolProtocol.waitsForUser`：为 true 的工具（`clarify`）不再被通用 `toolTimeout` 掐断。

### Removed
- 内置工具旧名不再存在（模型提示词、宿主 `disabledBuiltInTools` 需改用新名）：`file_read` / `file_write` / `file_search` /
  `app_sandbox_file` 合并为 `file`，`session_manage` / `session_search` 合并为 `session`，`app_device_info` 改名 `device_info`，
  `app_hook_capture` 删除。
- 类型与字段：`AppStateProvider`（由 `HostStateStore` / `HostStateProvider.currentState()` 取代）、`HostStateMirror`
  （改名 `HostStateReporter`）、`HostStateSnapshot` / `HostStateDelta` / `StateCursor` 与消息上的 `stateCursor`、
  `DecisionRequest.countdown` / `clarificationCountdown`、`AppAgentTextField`（输入框改为 `AppAgentTextView`）。

### Fixed

- `switch_view` 指向工作区且省略 `trigger` 时，仅在当前回复附加已有内容的查看按钮。保留用户的视图选择，非法参数仍报错。

- Workspace 暂时失活和恢复时保留玻璃背景、输入栏位置与进度。触摸区域更新不再移除背景。

- `file search` 在长行中围绕命中位置返回片段，保留原始大小写和行号。网页检查缩短过长的页面地址，主文档节点不再重复输出地址，`dom_query` 补充按渲染顺序排列的嵌套文本预览。（Codex）

- 删除过时的隐藏插槽与面板指南测试。历史工作区恢复测试使用当前快照格式版本，保留损坏插槽、正常画布和只读访问的校验。（Codex）

- 兼容网关把完整工具调用标为普通结束的情况。Chat Completions 和 Anthropic 分别处理结束原因，参数残缺或调用身份冲突时整轮报错，保留原有重试机制。（Codex）

- 反射调用先检查整批 KVC 键，拦截绕过键名检查的选择子转发。Hook 修改参数时沿用相同限制。（Codex）

- 运行时属性读取失败时，指出对象类型和失败字段，区分中间值为空与数组越界。真机对话中，错误信息准确指出了误读属性的宿主容器。（Codex）

- 工具调用因循环检测终止或任务取消时保留本批结果。继续会话时，为历史中缺失的工具结果补充错误说明，避免后续请求被拒绝。

- 默认热修复工具只执行进程内临时补丁，拒绝不支持的重启模式，应用和切换回执明确未持久化。

- 热修复首次安装、替换或重新启用失败时保留脚本供重试，列表统一显示为停用。

- Endpoint settings preserve the first entry and its capabilities when a model and protocol pair appears more than once.
- The model settings page now lists each newly discovered model and protocol pair once, preserving existing selections and priority.
- Workspace screenshots wait for web and slot updates and recapture both layers if drawing resumes. They support explicit foreground sessions and immediate diagnostics, and preserve transparent top insets on iOS 26.
- Workspace 截图在发起网页截图时同步获取宿主位图，页面切换、隐藏或尺寸变化时丢弃失效截图。
- Hostless UI tests now pass the correct arguments to control actions, including a nil event for the send button. This fixes a crash when testing drafts with attachments.
- 长按语音时，底部弧形面板和松手发送区域跟随输入栏高度，适配宿主底栏预留。
- 同名工具分属不同组时，模型调用和历史操作会遵守当前会话的分组策略。
- Windows 换行的助手回复正确保留代码行间距，并识别 Markdown 表格。
- 缺少相册读取权限时，输入栏加号面板只展开拍照、图片、文件这一行和底部安全区，上滑保持原高度。
- `app_action` 的界面改动、`app_ui` 的点按／导航／滚动和 Workspace 切换在提交前校验原会话绑定。小球态仍可操作，后台数据继续写回原会话。`AppActionProvider` 改用 `prepareAction` 区分数据和 UI，运行时 UI 操作改为主线程同步接口。
- 取消一轮后，处理过程对缺少回执的工具显示「未收到结果」，原有成功和失败回执照常显示。
- 输入栏收成小球时保留已显示的 Workspace 页面及其交互。工作区按钮和显式隐藏命令仍可单独收起页面。
- 悬浮球的默认位置避开宿主的底部预留区域。用户可以拖入预留区域，手动落点会保留。
- `open_entry` 在主线程提交宿主导航前检查会话绑定和取消，收成小球时仍可跳转。切走后结果留在原会话，切回不补跳。宿主改用 `AppEntryOpeningProvider.prepareEntry` 异步准备并返回同步导航闭包。
- 会话可读出部分损坏的消息和有效轮次。使用新版格式或部分无法解码的历史以只读打开并保留原文件；已提交的永久删除会在重开后继续清理独立交付文件。
- 会话可恢复归档、待办更新和授权范围内的路径查询免默认确认。仍需确认的工具操作支持本机「始终允许」，可在会话设置撤销。
- 模型流只接收首个结束信号，保留尾部用量。断流时先交付已解码的尾帧正文，再报告流错误。
- 纯文本模型的正式请求和回退探测均省略会话图片，保留历史原图和工具回执。
- 助手回复中紧跟在竖线文本后的普通行会保留原文，只有分隔线格式正确且列数匹配的内容才会转成表格条目。
- 保留助手回复中围栏代码的原文。代码里的不同围栏符号、较短标记或带正文的标记不会提前结束代码块。
- 按需工具组只通告和回传当前会话允许且启用的工具。恢复历史时，失败或没有回执的调用不会把组标为已加载。
- 旧会话插槽缺少 `content` 时按空内容恢复，保留工作区网页、页面状态和插槽状态。已提交的永久删除若被中断，重新读取会话列表时会清空标记文件内的剩余会话内容，并保留标记以阻止旧保存写回。
- 会话文件记录格式版本，当前 SDK 拒绝覆盖更高版本或只恢复了部分数据的文件。损坏的工作区插槽单独跳过，其余插槽和网页可继续浏览。
- 从废纸篓恢复或永久删除单条会话时按 ID 读取目标文件，在同一存储事务内校验归属并提交。
- 会话快照中的执行策略损坏时按只读恢复聊天，避免恢复成允许写入的会话。缺少策略字段的旧会话沿用宿主配置。
- 同一次模型响应含重复的工具调用 ID 时，执行前拒绝整批并进入格式错误重试，防止重复执行和工具结果串配。
- 工作区在同一次调用中启动网页取图和原生取图，网页按输出宽度限制取图。两层就绪后合成，等待期间换页或换绑会丢弃截图。
- 修复 SSE 字段值以 Unicode 组合符开头时丢失数据或多留分隔空格的问题，保留上游纯文本错误正文。
- 修复部分 iPad 上 AppAgent 透明浮层拦截宿主触摸的问题。助手的可交互区域和弹窗继续由浮层处理。
- OpenAI Responses 保留工具的可选参数，避免模型补填无关字段并使业务写入失败。
- 截取刚显示的视图时，若 UIKit 首次未能绘制，会在屏幕更新后对同一视图再试一次，支持带毛玻璃的页面。
- 修正真机回归用例对沙盒路径、资源目录、聊天面板、页面安全区域和回放失败状态的预期。网页和毛玻璃截图用例等待首次布局或显示提交完成。
- 修复 GPT-5 系列通过 Chat Completions 发送首条消息时的输出参数错误。上游报告不支持的参数时直接按请求错误处理。
- 对话面板不再显示运行时事实帧（`--- CONTEXT BEGIN/END ---`）：它排在本轮用户消息之前，
  组装时曾落进上一轮（尤其是被打断、没有回复的那一轮）被当成 agent 正文。现按 `messageType == .context` 跳过。
- 设置页探查 / 实测结果回来刷新模型列表时，若用户正在拖拽排序，先结束这次拖拽再刷新，
  不再因同一行同时处于拖拽动画和刷新插入而崩溃（`Cannot animate inserted cell because it already has an animation`）。
- 轮次记录加 `runID` 归属：运行中 clearHistory 归零编号后，旧 run 迟到的阶段推进/说明/终局
  与复用同号的新记录 runID 对不上即丢弃，不再把新一轮错误盖成「已停止/失败」并冻结阶段条
  （消息面此前已用消息 ID 锚定，记录面补齐同一防护）。回归见 `Tests/Core/TurnRecordOwnershipTests.swift`。
- 工具超时改为硬超时：到点按超时失败返回并协作取消工具任务，不再等不合作的工具收尾
  （旧实现把超时塞进任务组，组退出时等所有子任务，卡死的工具会让超时永远发不出来、整轮挂死）。
  等用户作答的工具（`waitsForUser`，如 `clarify`、权限/选择卡片）不套超时；迟到的工具结果被丢弃。
  回归见 `Tests/Core/ToolTimeoutTests.swift`。
- Anthropic Messages 协议补解析 `message_start` 的 `input_tokens`：此前 `.usage` 要求同帧双非空，
  token 统计一次也发不出去；现在 `message_start` 存输入、`message_delta` 凑齐后发一次完整 usage。
- Anthropic 新版 stop_reason（`pause_turn` / `refusal`）显式建模，不再落入 `.unknown` 按协议错误终止整轮：
  已产出正文（含拒答说明）照常交付。
- `FileMemoryStorage`：`memory.json` 解码失败时先把原文件隔离为 `memory.corrupted.json` 再返回空，
  不再让下一次 append 拿空数组覆盖掉全部历史记忆。
- `DefaultHotfixProvider.setEnabled`：重新开启的 eval 失败（含被取消）时把槽位回滚为未启用，
  不再留「`list` 显示已启用、实际 hook 没装上」的假状态。
- 无参工具调用（如 `screenshot`）经 Chat Completions / Responses 网关回传 `"arguments":""` 时按 `{}` 处理，
  不再判为坏 JSON 终止整轮。其余残缺工具调用改抛 `ModelError.malformedToolCall`，归类为可重试，
  重发同一请求而不是直接失败。
- `SimpleContextCompressor`：图片按每张约 1.6k tokens 估算，不再按 base64 长度（1MB 截图曾被估成 ~345k tokens
  误触发压缩）；压缩时必保用户最新一条请求，旧截图先于文字被替换为占位；摘要不再要求「只回答最新用户消息」。
  压缩事件写入 `AppAgentDebugLog`，诊断包可见。
- 紧挨当前轮之前、被中断且无回复的那一轮，发给模型时保留用户原话并补一条中断说明，
  用户的补充或纠正不再失去指代；更早的孤儿轮仍然丢弃。
- `screenshot` 内联图片改用 JPEG（落盘仍为 PNG），减小请求体积。
- `file` 访问 `host://` 资源时补回存储过滤：`list` / `search` 逐条过 `HostStoragePolicy`，SDK 的会话、记忆、
  日志、诊断导出等受保护文件连名字都不会列出或被搜出内容；`search` / `reveal_path` 也做目标检查；
  `search` 满额即停；`agent://workspace/./.` 等价根路径不再能删掉整个资源根。
- 上下文压缩在保住最新用户请求的同时，也必保最新一个单元（通常是刚拿到的工具结果），
  不再因结果超预算被丢、导致模型反复调用同一工具。
- 只发附件不带文字时，当前时间与宿主上下文包在这条消息上，不再落到上一轮的文字消息。
- `session` 默认提示补回「delete 只归档、工具不能永久删除」；`skill` 的 `uncategorized` 分类可展开；
  附件拷贝后按实际大小复核 20MB 上限；`registerHostDirectory` 拒绝 `.` / `..`。
- 换备用模型、宿主上下文提交失败两条路径不再把发给模型的历史重置成原始版本：换模型时重新整理
  （剔孤儿轮、中断说明、上下文包装），提交失败只丢这次的宿主上下文。
- 用户附图只在当前轮发给模型，更早轮次换成占位文字（会话里的原图与界面显示不变），不再每轮整批重发。
- 选图片 / 文件后、读完之前切换了会话，附件不再被塞进新会话的输入框，拷进工作区的文件随之删除。

## [0.0.2] - 2026-09-30

### Added
- Overlay 可作为「常驻悬浮入口」：`AppAgentOverlay.start(startCollapsed:)` 让首帧以收起态胶囊落位，
  `AppAgentViewController.setInputBarCollapsed(_:animated:)` 供宿主运行时收 / 展输入栏（默认展开，行为不变）。

### Removed
- 移除残留的 CocoaPods 支持，只保留 SwiftPM（原因见 `docs/Dependencies.md`）。

## [0.0.1] - 2026-09-29

首个打包发布的版本。此前仓库只在本地开发，从未打过 tag；`0.1.0` 那条旧条目描述的是一套
已经被整体替换掉的 API（`LLMProvider` / `AIAgentLoop` / `ToolRegistry` / `ChatViewController`），
因为从未发布，直接由本条目取代。

### Added
- `AIAgent` 门面 + `AISession` / `AISessionManager` 多会话管理，`FileSessionStorage` 持久化
- `ModelProvider` 协议与 Anthropic 实现（SSE 流式走 `URLSession.bytes`），
  `ModelProviderCentral` 按 `"providerName/modelId"` 解析，`ModelPolicy` 支持 primary + fallbacks
- `LLMExecutor`：provider ↔ tool 循环，每轮恰好一个终止事件，状态唯一真相是 `AIAgentTurnRecord`
- `ToolProtocol` + `ToolCentral`（共享实例 / per-session 工厂），21 个内置工具；
  `Tool.SafetyLevel` op 级授权、输出预算、`preflightRejection` 授权前置校验
- 宿主能力工具：运行时内省（含 `view_activate` / `page_navigate` / `page_scroll`）、
  热修复、消息捕获、WebView 内省，协议 + 默认实现都可替换
- Memory（长期 + 热记忆）与 Skills（markdown + YAML frontmatter）
- UIKit overlay UI：`AppAgentOverlay` 穿透窗口 + `AppAgentViewController` 对话面板，
  决策卡片在面板内呈现，`AppAgentPresentationDelegate` 向宿主上报展示位置与遮挡区域
- 诊断：落盘日志、诊断包导出、模拟器能力自检脚本
- Swift 6 语言模式；Swift Package Manager 接入（不提供 CocoaPods：依赖的 BOUIKit / BODragScroll 2.2.1 未上 CocoaPods trunk）
