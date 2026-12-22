# Workspace（会话工作区）

Workspace 是 AppAgent 内置的会话工作区。它提供一块可交互的自由画布，支持纯 H5、宿主原生控件，以及叠在原生控件上的 H5。纯 H5 无需宿主扩展。

每个 Session 有一个 WorkspaceStore。AgentUI 只维护一个页面，切换时绑定选中的 WorkspaceItem 和版本。内置 aa_h5 和宿主插槽都可以独立占用一层，也可以放进原生 Sheet。宿主注册类型，模板决定实际挂载的实例。

**意图优先，默认可用，按需定制。** SDK 提供通用布局、交互和生命周期管理，宿主负责真实业务数据、有效性及可执行动作。

宿主可在页面动作内读取 `session.workspaceActionDocument`，用弱引用关联本次文档的临时状态。异步恢复后应再次核对对象身份。换文档、取消或失效后旧调用不能复用原身份。

## 界面层级

工作区和对话面板一样属于会话内容，放在 `AgentUI` 内部控制器的会话容器里，不进宿主的界面层级。
下面是内部布局，不是公开的 VC/window 接入 API：

```
AgentUI → AppAgentWindow（internal，.normal + 1）
└─ AppAgentViewController.view
   ├─ AppAgentSessionContainerView（会话容器，铺满，在 inputBar 之下）
   │  ├─ AppAgentWorkspaceContainerVC.view（工作区容器，子控制器）→ AppAgentWorkspacePageVC → H5 + 插槽视图
   │  └─ AppAgentChatPanelContainerView（对话面板容器）→ BODragScroll（三档）→ AppAgentChatPanelView
   ├─ inputBar（收起态就是小球）
   ├─ 会话侧栏
   └─ 语音输入浮层
宿主窗口（.normal）
```

- **输入栏与工作区**。输入栏收成小球时，对话面板随之退场，已经显示的 Workspace 保持可操作。点小球恢复原对话档位。
  有可展示的内容时，工作区使用同一枚收放按钮。工作区打开时按钮停在页面上，圆形磨砂背景在停靠位置淡入。收起时图标回到对话面板顶栏，圆底在原位淡出。对话面板降到最小档时，按钮移到输入栏语音按钮左侧。只有小球且工作区收起时，先点小球展开输入栏即可找到按钮。
- 点按钮收放时，圆形裁剪以按钮为圆心同步移动。展开裁剪实时画布，收起裁剪退场快照，页面内容保持原位置和尺寸。 宿主底部预留变化时，起点取当前显示位置，落点取避让后的布局。输入栏、对话面板、图标和圆形裁剪使用同一缓入缓出节奏。
- 面板跟随输入栏宽度、随键盘上移只作用在对话面板容器上；工作区全屏，不随键盘移动。
- 浮动收起按钮可拖至系统安全区内最近的一边。停靠边和沿边比例保存在本会话的 `workspace.togglePosition`，随页面快照复制，旧页面默认在左上角。
- 没有页面时工作区容器隐藏，触摸穿透到宿主窗口。功能关闭时容器从会话容器移除。
- 归属按窗口判定（`HostInspectionUIKit.isAppAgentOwned`），工作区页面和插槽视图都算 AppAgent 的界面，
  `app_ui` 等内省工具不会把它们当成宿主页面。插槽内容由宿主自己注册的工具操作。
- 宿主可让网页按钮、原生插槽和对话操作共用 `ui.workspace.withHostPageOpening(for:open:)`。宿主确认目标页面打开后返回 true，SDK 根据发起时的前台会话绑定收起工作区、键盘和对话面板，保留会话内容和输入栏。网页动作实现 `workspacePageActionUsesHostOpening` 后，开页期限由宿主负责，网页换文档只影响 JS 回执。已有宿主仍可通过 `workspacePageActionHidesWorkspace` 和 `workspacePageActionShouldRevealHostInterface` 使用桥接回执收起。

## 会话与界面的状态

会话绑定在对话界面上时，它的对话面板和工作区**同时绑定**在这套界面上，但各自展开 / 收起。下面几个状态彼此独立，
代码里各自如实记录，前台与否由它们推出来，不另存：

| 状态 | 含义 | 记在哪 |
|------|------|--------|
| 会话是否绑定在界面上 | 是这套界面的当前会话。界面暂时隐藏时仍然绑定着 | `AISession.uiBinding != nil` |
| 界面是否显示 | 整套对话界面（含小球）在不在屏幕上；`AgentUI.show/hide` | `uiBinding.isUIVisible`、`AppAgentUIState.isWindowVisible` |
| 输入栏展开 / 收球 | `AgentUI.setDisplayState`；普通浏览保留输入栏与拖拽条，全屏浏览保留小球 | `uiBinding.isChatPanelExpanded`、`AppAgentUIState.isInputBarCollapsed` |
| 工作区展开 / 收起 | 会话要显示工作区、有可显示内容、工作区功能开着；工作区收放按钮或 `workspace show_layer/hide_layer` 改它 | `uiBinding.isWorkspaceExpanded`、`AppAgentUIState.isWorkspaceExpanded` |
| App 是否 active | 系统 active / 非 active | `uiBinding.isApplicationActive` |
| 窗口场景是否 active | 这套 AgentUI 所属的 UIWindowScene 是否为 foregroundActive | `uiBinding.isSceneActive` |

推出来的结论（`SessionUIBinding`）：

- App 暂时失活或切到后台时，已展开的页面、网页和插槽保持挂载，暂停交互并保留玻璃背景、底部占位、进度和插槽选中状态。恢复 active 时按当前会话数据刷新，新布局到达前不启用旧的玻璃按钮热区。后台内存告警可以释放页面资源。
- 界面可提交操作 = 界面显示 ∧ App active ∧ 所属场景 active。收成小球也可以提交。
- 对话面板可见 = 界面可提交操作 ∧ 对话面板展开。
- 工作区可见 = 界面可提交操作 ∧ 会话工作区展开。收球时保留已挂载的工作区，全屏浏览请求可在小球状态下首次挂载。
- `isForeground` 表示对话面板或工作区可见，供依赖可见内容的操作使用。

与数据的关系：

- 这些都是界面状态，只在内存里，不落盘；会话数据（对话、H5、插槽内容）随时照常更新，不看这些状态。
- 对话面板的**档位**（collapsed / half / full，`AISession.chatPanel`）是会话数据，指展开时停在哪一档，和「展开 / 收起」不是一回事。
  工作区「要不要显示」（`SessionWorkspace.isShown`）也是会话数据，工作区展开状态由它和内容、功能开关推出。
- 写入方唯一：`AppAgentViewController.uiBinding` 按实况计算状态，绑定、切会话、显隐、收起展开、工作区变化、
  App 或目标场景的活动状态变化时写进当前会话；切走或界面卸载时清掉。工作区 UI 不另存副本，门禁直接读这一份。
  别的界面已绑定该会话时，只有前台界面能接管。

## 安全区

H5 铺满视口，CSS `env(safe-area-inset-*)` 和布局快照的 `insets` 表示系统边缘。页面可按 `layout.overlays` 避让输入栏、小球和工作区浮动开关实际占用的矩形。原生插槽的 `safeAreaDidChange(_:)` 在插槽自身坐标内报告系统边缘和被裁掉的部分，面板位置也换算到插槽坐标。

## 原生插槽的尺寸和位置

插槽默认全幅。宿主在 `AppAgentWorkspaceSlot` 中声明 `supportsDOMAnchor: true` 后，模型可用 `write(target=canvas, files=…)` 选中插槽，在主文档的任意位置放一个透明矩形，例如 `<div data-appagent-slot="canvas" style="height:40vh"></div>`。尺寸和位置由 CSS 决定。保持该区域及祖先透明，周边内容单独设置背景，网页按钮仍能接收触摸。

SDK 按视口和祖先的溢出边界裁剪，滚动时保留原生视图的完整尺寸。锚点的原生绘制面宽高向上取整到 pt，网页可见边界保留小数。触摸穿透和截图限于可见区域。仅支持普通矩形，避免旋转、圆角蒙版和覆盖交互区域的滚动容器。锚点不可见、空尺寸、重复、名称不匹配或宽高超过画布对应边长两倍时隐藏插槽。移除锚点或隐藏 H5 后恢复全幅。可用 `workspace read` 的 `live.touch.slotLayout` 查看模式、完整 `frame` 与可见 `clip`，均为画布中的 [x, y, 宽, 高]，单位 pt。

## 结果呈现

尊重用户指定的形式。文字足够时直接在聊天中回答。视图或交互能帮助用户理解和选择时使用 Workspace。按用户的优先级组织内容，让推荐依据和取舍在页面内可见。补充需求时保留仍然有效的选择，更新受影响的结果。

宿主通过 `AppAgentWorkspaceSlot.summary` 说明插槽适合呈现的内容和对应工具。SDK 把摘要随可用的 `workspace` 工具发给模型。宿主工具能直接展示结果时优先调用它，无需先打开空插槽。布局建议放在 `designGuide`，与绑定说明一同按需读取。仅为后续步骤取数时不单独展示中间结果。

需要自定义选择、比较或编辑时，从业务接口取数，按任务生成 H5。后续按用户要求修改页面，在 state 保留相关选择和草稿，刷新后对照最新数据核对。只在需要状态、文件或手册时调用 `workspace read`，可与无依赖的查询同轮发出。

用户要求先看预览且已有足够内容时，先展示预览再补细节。其他快速结果一次交付。耗时较长时，如果提前展示有价值且没有明显拖慢整体交付，先让用户看到关键结构和已核实的内容，优先呈现结论、概览或关键发现。待完成部分明确标记，细节在当前界面成批补充。根据任务决定首屏出现的时机和更新粒度，核心结果完成后再结束回合。

根据内容采用分步视图、对比或可展开清单，按需补充搜索和筛选。交付后聊天保留一两句摘要并指向本轮展示入口。工作区不可用或交付失败时，按优先级在聊天中给出完整结果。

用户希望整理个人数据，但尚未指定具体对象或去留时，先提供可浏览全部分组和条目的只读视图，展示建议及影响，允许逐项选择、修改或放弃。删除项默认不勾选，仅在用户确认具体变更后执行。没有工作区时，在聊天里列出建议等待选择。工具可用或用户允许模拟点击，都不能代替业务确认。

呈现规则由 SDK 的 `AIAgentProfile` 提供。宿主接入只为依赖自身数据语义、原生能力或业务流程的部分补充约束，具体工具操作见下文。

## 新结果与追问

- 同一件事默认延续，另一个任务用 create。list 列出版本，open 定位版本，duplicate 从选定内容另起一个 Item。纯聊天无需创建。
- 改固有内容、能力、文件或布局时追加完整模板。输入、计算、查询、选择、面板档位变更只更新当前 Item。旧消息引用同一模板时，看到的是该 Item 的当前兼容状态。
- 每次 Run 在内存中暂存多步修改。关键工具先用 setWorkspaceRequirement 登记未完成，输出有效后解除。成功收轮且必需结果齐全才提交。异常、取消或中断丢弃草稿，保留用户独立的有效输入和已选择的窗口。一次事务不撤销外部副作用。用户已改选同一 Item 的其他版本时，提交保留该选择，按选中版本重新读取共享状态和数据。
- 浏览别的页面时，执行中的草稿与显示分离。异步写入要校验所属会话、绑定和业务输入，避免旧回调写进新页面。

## 浏览和返回

- 原生入口 `ui.switchView(to: .workspace, for: session)` 默认保留输入栏，临时将对话面板降到只显示拖拽条的最小档。全屏浏览时调用 `ui.switchView(to: .workspace, for: session, fullscreen: true)`，输入栏收成小球，工作区仍可操作。两种方式都保留原对话档位。点小球或切换到 `.chatPanel` 后恢复该档位。
- 用户要求全屏或底部操作会被输入栏挡住时，在带 `trigger: now` 或 `trigger: preview` 的 `write`、`show_layer` 或目标为 `workspace` 的 `switch_view` 上加 `fullscreen: true`。只在首次展示时切换，后续刷新沿用用户选择。全屏状态只在当前界面生效，换会话或关闭工作区后失效。
- 每个会话共用一个工作窗口。成功回答若生成了展示，SDK 按该轮保存交付时的文件、页面状态、插槽内容和状态，并默认填充最新结果。纯文字回答沿用当前窗口。点击回复正文左下角的实心矩形可把该轮填充到工作区，保留窗口的收放和浮动按钮位置。蓝色标出已填充的结果，未选中的结果用灰色。
- 模型可用 `workspace(op: switch_view, target: workspace, trigger: button)` 把已有内容作为本轮答案交付。目标为 `workspace` 时省略 `trigger` 只附加查看按钮，保留聊天面板与工作区的显隐状态。空值、未知值仍被拒绝。切回 `chatPanel` 必须显式指定 `trigger: now`。`trigger: now` 可切换到 Workspace 或聊天，`trigger: preview` 用于 Workspace。两者都要求原会话仍绑定且界面未隐藏，收成小球仍可切换，原场景暂时失活时等待恢复。后台提交的数据照常保存，回到该会话时读取最新内容。没有逐轮展示数据的旧会话仍可用收放按钮打开保存的当前工作区。
- H5 用 `await appAgent.workspace.switchView("workspace" | "chatPanel")` 切换。全屏时调用 `await appAgent.workspace.switchView("workspace", options)`，将 `options.fullscreen` 设为 `true`。布局事件中的 `inputMode` 为 `ball`，按小球实际矩形避让。读取返回值的 ok；失败时 code 为 not_foreground、no_content、unavailable 或 invalid_target。后台会话可以准备内容和回复按钮，不能切换前台屏幕。

模型用 `write` 或 `show_layer` 交付时，`trigger: now` 展开已就绪的结果并让出对话面板，即使还在组织最后的回复也没有进度条。耗时任务用 `trigger: preview` 提前展示有用的首屏，再原地成批更新内容。已有内容可用 `switch_view` 加同样的参数。单独使用普通 `show_layer` 保留聊天面板。回执的 `onScreen` 表示已在屏幕上，`focused` 表示对话面板已让出，`previewError` 说明切换失败的原因。首屏依赖状态时，在同一次 `write` 同时提交页面文件与 `state`。

用户让出对话面板查看本轮未完成的工作区时，右上角显示实际运行阶段、尚未返回的工具或当前请求的新正文。聊天面板完全收起时，工作区直接读取会话进度，消息列表在重新展开时按会话版本刷新。H5 未就绪或纯原生插槽时由 UIKit 显示。展开聊天、转到历史展示、交付就绪结果或本轮结束时，进度条消失。失败、取消或进程中断时丢弃本轮草稿。

## H5 控件与宿主边界

自定义页面先用 `workspace read guide=h5` 查看手册。需要联动原生插槽时读 `guide=<插槽名>`。多个已知主题可用 `{"op":"read","guides":["h5","map","h5.sheet"]}` 一次获取（需已注册 map）。每批 1–8 项，按首次出现的顺序去重，合计最多 24 KiB。单读和批读互斥。已读过的说明直接复用。

通用组件遵循「默认可用、按需定制、自由实现」。只传完成任务所需的内容或动作即可使用。外观、交互与布局可分别覆盖，组合中的单项也能独立使用。超出组件能力时可保留部分原子能力或完全自绘。

- 常用组件包括 Bottom Sheet、悬浮按钮、输入栏、玻璃、图标和图文。首层提供核心能力和最小用法，默认使用无需再查。
- 其他组件只列名称和索引。底栏读 `h5.tabbar`，选中背景读 `h5.selection`，短提示、加载、空状态、骨架屏和异步按钮共用 `h5.feedback`。例如 `workspace read guide=h5.tabbar` 一次返回底栏用法、切换事件和定制选项。
- 首次构建时可在普通写入回执中看到可选组件建议 `componentHints`，显式验证步骤不重复返回建议。插槽锚点或祖先的不透明底色、拖动后脱离面板等布局问题放在 `layoutWarnings`。两者都不自动替换页面实现。 离屏验证按当前视口的安全区解析已加载样式中的 CSS 安全区变量。浮动工具随面板完全裁掉时视为不可见，仍有一部分露出时保留遮挡提示。显式步骤的通过状态只描述断言，布局提醒独立返回。失败步骤附操作、实际观察的选择器和属性，布尔或数值断言还返回预期值。数组不匹配时，错误说明列出预期与实际数量，等长时指出首个差异的下标（从 0 开始），不回显预期文本。

`AppAgentWorkspaceTool+Guides.swift` 的条目同时生成索引和可读键。首读先说明文件与视图、布局与触摸、状态、原生动作、验证和演示，再列组件。长度仅作评审参考，重点检查默认用法能否直接使用、提交与验证边界是否清楚、定制参数是否留在详情。宿主通用补充 `hostGuide` 随 H5 首层返回，业务细节通过 `hostTopics` 按需读取 `guide=h5.host.<key>`。宿主手册不创建图层、不注册页面动作。插槽用 `AppAgentWorkspaceSlot.Topic` 按主题提供详细命令、事件和用法，读取 `guide=<插槽名>.<主题名>` 时展开。详情键不参与图层选择，主题里的命令和事件仍注册到原插槽。

仅当宿主有同时声明命令与事件的插槽时，工具手册会补充双向联动原则。当列表和宿主视图呈现同一批可选择的对象时，两边按稳定标识关联。宿主负责可用操作和当前选择，页面通过回执或状态更新显示结果，切换后让选中项保持可见。选中、修改对象和打开详情应有各自的触发区，操作某一控件不能连带触发另一控件。已有宿主控件能处理的切换无需模型再次参与。

验收要覆盖双向点按、重复点击、切换结果、会话重开、操作失败和过期回执。通用桥只负责当前页面与插槽之间的传递。具体对象标识、选择行为和界面样式由宿主声明，页面只使用宿主已提供的动作。

Workspace 通用手册要求首屏层级清晰、对齐和间距一致，配色适合场景且文字清晰可读。列表中把同一项的操作放在紧凑的区域，次要动作尽量同行。窄屏或放大文字时允许内容换行，保留足够的点按范围。宿主的设计说明只补充其业务信息、控件和交互约定。分阶段结果由页面订阅同一份状态，页面按任务选择信息结构，并在原界面补齐后续数据。

按钮用 `<button>`，点按展开用 `<details>`，静态分栏用 CSS Grid 或 Flex。页面负责内容、主题和本地交互。多个页面反复需要同一种交互、浏览器原生行为覆盖不足、且能脱离具体业务验证时，才将它收为 Workspace 的可选 H5 组件。

常用组合开箱可用，参数只覆盖需要改变的部分。独立动作可单用，局部内容可替换，特殊需求用 HTML、CSS 和 JS 自定义。沿用控件内建的无障碍支持，未明确要求时不增加朗读配置、模型步骤或专项验收。

未展示原生插槽时，工作区使用可滚动的全屏 H5。宿主通过插槽的 `designGuide` 说明如何安排内容，并提供可调用的产品动作。H5 组件操作 DOM，工作区桥传递会话状态和原生布局，产品动作经 `hostApp` 执行。

从设计图或需求文档新建、修改页面时，可以从 Workspace 手册或技能目录按需加载 `design-to-page`。普通请求的自动索引不包含它。宿主通过插槽的 `designGuide` 补充业务约束。

先划分页面层级、组件归属与滚动边界，搭好框架再填充内容。跨页面导航独立于面板，面板内切换仅作用于本面板。优先直接使用上传的设计图，需要重看历史附件时用 `session read_image`。设计链接由宿主工具提供指定画板图片，文件封面或登录页不能用于还原画板。没有画板且缺少参考图时，请用户补充截图。页面控件可独立操作，应对照截图并在副本中验证关键交互。保存会话预览不会改变宿主原页。用户明确要求长期替换时，使用宿主提供的保存与启用能力，核对目标页效果并告知关闭入口。

### Button（通用按钮）

在按钮容器上用 `data-aa-actions` 排一行等宽胶囊，用 `data-aa-grid` 排上图下文网格（默认 4 列，`--aa-columns` 可调）。直接子元素用 `button[data-aa-button]`，可保留原有点击事件和自定义图标容器。默认共享布局，不为每项创建玻璃。显式指定按钮材质或悬浮按钮时保留其独立样式。

容器或祖先的 `data-aa-density="compact|regular|roomy"` 对应单行胶囊可见高度 32、38、44 px，点击高度至少 44 px，网格图标 36、40、48 px，间距 6、10、14 px。默认 regular。可覆盖 `--aa-face-height`、`--aa-fill`、`--aa-stroke`、`--aa-icon-size` 和 `--aa-gap`。长文本可以换行撑高。

在标准按钮上加 `data-aa-button`，直接放文字、`aa-icon` 或 `aa-label`。点击沿用原事件。按钮最小 44 × 44 px，单图标为圆形，文字和图文为胶囊。单图标默认 22 px，图文按钮的图标随字号在 16–20 px 间变化，图文间距 6 px。显式 `aa-icon` 优先，其次为 `icon` 属性，再使用宿主动作提供的默认图标。`icon=""` 可关闭自动配图。按需设置 `--aa-button-size`、`--aa-radius` 和 `--aa-gap`。旧按钮保持原有样式。

```html
<button data-aa-button>完成</button>
<button data-aa-button icon="star">收藏</button>
<button data-aa-button aria-label="账户"><aa-icon name="host:member"></aa-icon></button>
<button data-aa-button data-aa-floating data-aa-above aria-label="定位"><aa-icon name="location.fill"></aa-icon></button>
```

宿主在定义组件后调用 `customElements.get('aa-icon').registerAvatar('host:member')` 声明头像资源。直接放在通用按钮中的头像默认居中、等比满铺并裁圆。其他图片默认等比完整显示。单张满铺图片四周留 3 px，默认得到 38 px 的展示框。可设 `--aa-image-inset:0px` 贴边。图片可用 `size`、`fit="contain|cover"`、`shape="circle|square|rounded"`、`--aa-icon-radius` 和 `--aa-image-position` 覆盖大小、缩放、形状、圆角和焦点。

在透明插槽上，悬浮按钮默认使用 Regular，玻璃面板内的独立按钮使用 Clear。输入栏和工具组内的操作共享外层材质。面板、输入栏和组优先分配原生层，同屏最多八层。超出预算或被不透明容器遮挡的独立按钮使用 CSS 模糊，不支持时回退到纯色。纯色按钮可设置 `--aa-fill` 和 `--aa-shadow`。详见 `workspace read guide=h5.button`。

### 悬浮和分组

悬浮按钮用 `<button data-aa-floating>…</button>`。多个按钮共用一块背景时只标记外层 `<div data-aa-floating>`。默认纵排、按钮最小 44 px，无额外描边和分隔线。插槽工具在主面板下，面板上滑同步裁切图标、材质和点击区域。页面级操作可在外层加 `data-aa-layer="page"`，放在面板上方。在面板外加 `data-aa-above` 跟随主面板，也能指定面板 ID。组件从面板的实际高度和底距计算跟随位置。默认间距 12 px，可用 `--aa-gap` 调整。多档面板超过可用高度的 50% 时，标记了 `data-aa-floating data-aa-above` 的工具和材质开始同步淡出，达到 62% 或上方空间不足时隐藏并释放触摸。收回时反向恢复。固定工具、页面级操作和普通跟随内容不参与渐隐。

用 CSS 调整位置、尺寸、圆角、排列和前景色。`--aa-tint` 设置玻璃颜色，`data-aa-press="none"` 关闭原生按压反馈，保留普通点击。`data-aa-floating="plain"` 可自绘材质。完整选项见 `workspace read guide=h5.floating`。

原生插槽上的常规主滑动面板、浮钮、输入栏和悬浮导航默认使用浅色系统玻璃。可用 `--aa-tint` 指定颜色，页面负责前景对比度。当前台插槽均允许 `allowsLiveGlassCapture` 时，工作区截图在未裁切的原生材质区域尝试采集画布实况，其他区域仍用插槽快照。未授权、离屏或缺少实况时使用近似底色。自绘材质用 `data-appagent-sheet-material="plain"`。其他面板或单个 `button` 可加 `data-appagent-glass`。紧凑按钮组共用一个背景，在外层标记 `data-appagent-glass="interactive"`，内部使用普通 `button` 和原有点击事件。系统玻璃管理底色、模糊、描边和阴影，页面设置位置、尺寸、圆角和内容。支持级联层的 WebKit 通过独立样式层隔离主题覆盖。隔离检查会提示仍遮挡材质的高不透明度背景、重复模糊或描边。自绘时使用 plain 或移除显式玻璃标记。

iOS 26 起使用系统液态玻璃，旧系统使用 `UIBlurEffect(.systemMaterial)`。开启「降低透明度」时使用系统纯色。悬浮底栏覆盖网页正文时，WebKit 按胶囊轮廓完整露出原生材质。悬浮底栏和渐变头部的输入框默认使用浅色 Regular，优先保留原生层。仅液态玻璃接受显式 `--aa-tint`。短边不超过 100 pt 的交互式液态玻璃支持原生按压反馈，面板保留网页手势。

### Field（输入区域）

`data-aa-field` 包裹真实 `input` 或启动搜索的按钮，尾部操作作为并列按钮放在同一块材质中。默认字号 17 px，最小高度 52 px，圆角 12 px。前置图标默认内缩 16 px，独立图标按钮保留 44 px 点击区。独立顶栏、半嵌入的渐变头部和悬浮面板头部默认使用胶囊。渐变头部的输入栏默认用常规玻璃，完全包在玻璃面板内的输入栏默认用超透明玻璃。可改 `--aa-height`、`--aa-radius`、`--aa-gap`、`--aa-icon-size`，内层操作可单独覆盖。保留 `data-aa-field="plain"` 自绘用法。

### Bottom Sheet（底部滑动面板）

默认在安全区内通栏，顶部圆角。直接把输入栏、文本输入框或玻璃标题放入 `summary` 时，背景沿头部高度渐隐，面板上方两角归零，控件圆角不变。明确写在元素行内的 `!important` 仍可覆盖主题和组件。普通标题、独立顶栏和正文表单不触发渐隐。自绘头部用 `data-appagent-sheet="fade"` 指定渐隐，`"rounded"` 把头部放在通栏圆角面板内。

```html
<details data-appagent-sheet>
  <summary><div data-aa-field><input placeholder="搜索"><button>查找</button></div></summary>
  <div>…</div>
</details>
```

悬浮面板只需指定 `"floating"`。四角圆角，左右和底部各留 8 px，底距计入安全区避让。头部内收 16 px，输入栏默认是 44 px 的胶囊。输入栏后可直接放一个按钮，自动并排。任意复杂头部用自己的容器布局。

```html
<details data-appagent-sheet="floating">
  <summary>
    <div data-aa-field><input placeholder="搜索"></div>
    <button data-aa-button aria-label="账户"><aa-icon name="person"></aa-icon></button>
  </summary>
  <div>…</div>
</details>
```

输入栏默认在独立悬浮和渐隐头部使用 Regular，在系统玻璃或毛玻璃面板上使用 Clear，在纯色面板上使用柔和填充。`rounded` 或 `solid` 会将输入框包在面板里。实心面板会遮挡底下的原生材质，仅给输入框指定 `glass` 无法启用半嵌入布局。用 `data-appagent-sheet-material` 指定面板材质（`glass`、`blur`、`solid`、`plain`）。输入栏和通用按钮可用 `data-aa-material` 覆盖默认值，支持 `glass`（Regular）、`clear`、`blur`、`solid` 和 `inset`（填充可用 `--aa-fill`）、`outline`（线色可用 `--aa-stroke`）及 `plain`（自绘）。

按需修改 `--aa-sheet-inset`（左右外距）、`--aa-sheet-bottom`（底距）、`--aa-header-inset`（头部内距）和 `--aa-header-gap`（相邻控件间距），均可设为 0。通栏默认外距为 0，头部内距和相邻间距为 8 px。圆角用 CSS `border-radius`，渐隐长度和底色用 `--aa-fade`、`--aa-sheet-color`。展开时头部自动避让 Workspace 切换按钮。

`summary` 随面板移动并在收起时保留，可放搜索栏或按钮。固定在屏幕边缘的独立控件留在面板外。第二个子元素包裹滚动正文，可为空。视口布局可追加第三个子元素作为面板自己的常驻操作栏。通栏面板背景默认延伸至底边，内容为同级的全页导航预留空间。自动布局时按安全区、底栏和展开输入栏的最大占位避让。无面板页脚或展开输入栏时，正文可滚过安全区并延伸至全页悬浮玻璃底栏背后，末行保留滚出遮挡区的空间。用 `--aa-footer-inset` 调整两侧缩进。

有底栏时收起仅折叠正文，保留底栏与头部。此时 HTML 的 `details.open` 保持为真，逻辑状态见 `summary[aria-expanded]` 或面板换档事件。高度、布局和交互选项见 `workspace read guide=h5.sheet`。

```html
<details data-appagent-sheet>
  <summary>…</summary>
  <div>…</div>
</details>
```

纯 H5 和偏好视口布局的插槽，首个标准面板默认有底部、半屏、全屏三档，初始半屏。面板全屏取最高档，底层内容全屏取最低档。点按收起区空白处循环切档，方向键逐档切换，松手后按位置和速度吸附。全屏时面板上沿到达顶部安全区下边缘，底部为安全区和输入栏留空。

多档面板上滑先展开到最高档，剩余位移滚动内容。下滑先让内容回到顶部，再收起面板。同一次拖动可连续换向，松手的惯性可跨过交界，再次触摸可打断。嵌套的独立滚动区、表单控件和横向滑动保留自身交互。固定高度和自定义布局保留原有滚动行为。

- 可选 `data-appagent-snaps="collapsed 35% 70% 100%"`。写一个 `180px` 即固定高度。扣除顶部安全区与底部占用后计算可用内容高度，至少露出收起区。无效项忽略，按实际高度排序去重，全部无效时恢复三档。
- 单独写 `data-appagent-initial="40%"` 或 `"300px"` 即可替换中档，保留收起和全屏。指定 `data-appagent-snaps` 时以列表为准，初始值应匹配其中一档。省略时默认第二档，只有一档时使用该档。显式指定的 `data-appagent-sheet-size` 和 `open` 仍生效。尺寸变化时优先保留原档。
- `appAgent.workspace.setSheetSnap(sheet, "70%")` 切换已有档位，无效时返回 false。`appagent:sheetchange` 的 detail 包含 snap、index、detent、height、top、collapsedTop 和 changedByUser。原生插槽通过 `AppAgentWorkspaceSheetSlot` 接收稳定位置，非标准高度使用 custom 和实际 top。
- 指定 `data-appagent-sheet-layout="viewport"` 选择主面板，或用 `data-appagent-sheet-layout="custom"` 保留原有 CSS 高度、open 与 medium/large 行为。宿主可用 `prefersViewportSheet` 选择首个标准面板。自定义 details 也可单独调用 `appAgent.workspace.enableSheetSwipe(element)`。

### 图标、图文与底栏

这些元素可单用，普通 HTML、SVG 和自定义点击仍可用。预览、隔离验证和宿主保存页共用 `AppAgentWorkspaceControls` 的样式与脚本。渲染器同时注册 `AppAgentWorkspaceImageSchemeHandler`。系统符号本地取图并跟随文字颜色，宿主图片沿用宿主白名单和原色。隔离验证不请求宿主图片。

| 用途 | 最小示例 | 可选定制 |
| --- | --- | --- |
| 图标 | `<aa-icon name="house"></aa-icon>` | 系统符号，默认 1em。可设 size、color，或用 src 指向本地图片、用 name="host:logo" 指向宿主资源。 |
| 图文 | `<aa-label icon="briefcase">工作</aa-label>` | 默认横排，vertical 改为上下排列。图文放入 button 即可独立响应操作。 |
| 选中背景 | `<aa-selection>全部</aa-selection>` | 只负责外观，可包任意内容或单独定位。 |
| 底栏 | `<aa-tabbar><aa-tab icon="house" selected>首页</aa-tab><aa-tab icon="person">我的</aa-tab></aa-tabbar>` | 默认单行等宽、整项居中。仅切换选中态，页面负责业务。 |

文案直接放入标签，图文和底栏项都可用 `slot="icon"` 插入自定义图形。用 CSS 设置布局和尺寸，`--aa-icon-size`、`--aa-gap`、`--aa-radius`、`--aa-active`、`--aa-selection` 分别控制图标大小、图文间距、圆角、选中色和选中背景。可在外层统一设置，也可单项覆盖。

先按归属放置 `aa-tabbar`，需要改变外观时才传 `variant`。全页导航与面板并列，面板不管理其选中状态。面板内的切换只影响面板内容。

| 位置 | 默认外观 | 定制 |
|---|---|---|
| `body` 直属 | `floating` 悬浮胶囊，安全区留在背景之外 | `full` 通体栏铺到底边，上角默认 16 px（`--aa-radius` 可设为 0），下角保持直角。两者的按钮都避开安全区。 |
| 正文或面板内 | `inline` 平直切换栏，选中项有下划线 | 可用 `floating` 或 `full` 改外观，仍由父容器布局。 |

页面底栏保持固定。输入栏自动避让安全区以上的占位并留 4 pt 间距。`body` 可用 `data-aa-input-lift="72"` 指定总抬升量（安全区以上的 CSS px，含间距，上限为视口高度的一半）。设为 0 关闭，移除恢复自动。键盘或附件面板仍优先。页面隐藏时释放占位。

直接在 `body` 下使用 `variant="inline"` 可取消固定。用 `--aa-height` 改行高，`--aa-dock-inset` 改悬浮栏左右间距，`--aa-indicator` 设置选中项阴影或下划线。自绘页面底栏可在 `body` 直属元素上设置 `data-aa-dock` 复用悬浮定位和面板避让。

`aa-tabbar` 内直接放 `aa-tab`。用 selected 声明当前项，disabled 禁用单项。切换后触发 change，event.detail.tab 指向新选中项。在单项 click 中 preventDefault() 可取消本次切换。整栏加 manual 时由页面自己管理 selected。悬浮样式默认高 56 px，iOS 26 起使用常规液态玻璃并支持原生按压反馈，旧系统使用系统模糊材质。用 `--aa-tint` 调整颜色。用 `data-aa-press="none"` 关闭反馈，`material="clear|blur|plain"` 切换透明玻璃、模糊或自绘背景。通体或行内栏需要玻璃时才显式设置 `data-appagent-glass="interactive"`。

### 可选反馈

| 调用 | 默认与定制 |
|---|---|
| `appAgent.ui.toast(text)` | 本页短提示，默认 2000 毫秒。第二个参数可指定 type 为 success 或 error、duration 为毫秒数。相同提示去重，新提示替换旧提示。 |
| `await appAgent.workspace.runAction(button, task)` | 同一按钮执行中防重，300 毫秒后展示等待，结束恢复 disabled 和 aria-busy。返回任务结果，异常交给调用方。 |
| `<aa-loading></aa-loading>` | 可选 label 和 size（像素），由页面选择放置区域。 |
| `<aa-empty title="暂无内容"></aa-empty>` | 可选 description，图标放 slot="icon"，操作按钮作为子元素。 |
| `<aa-skeleton rows="3"></aa-skeleton>` | 默认为单行，支持 shape="circle" 和 CSS 长度 width、height、radius。 |

等待时保留可用信息，可重试的失败在操作附近说明。控件不自动发起请求或重试。

### 插槽和避让

预览和已保存页面的渲染器复用 `AppAgentWorkspaceSheet` 的样式和脚本，在原生布局更新时调用 `updateSheetLayout(layout)`。非视口模式的面板默认避让底部安全区和输入栏。`data-appagent-sheet="attached"` 使面板背景贴底，安全间距留在面板内。用 `--appagent-sheet-max-height` 指定展开高度上限，如 `40vh`，超出部分在正文内滚动。`data-appagent-top` 将独立浮动标签放在顶部安全区下方。首屏若和开关默认的左上角区域重叠，标签优先右移，宽度不够时放在该区域下方。卡片内要避让的单个标题或内容行用 `data-appagent-avoid-toggle`，例如 `<h1 data-appagent-avoid-toggle>活动安排</h1>`。卡片间距和背景放在外层，SDK 仅为首屏实际重叠的行在左侧留空。每个 H5 文档只处理首屏一次，滚动、拖动开关和后续内容更新期间保持该布局。

宿主可通过 `workspacePNG(named:)` 提供命名的运行时图片，在插槽或宿主说明里声明可用名称。页面在 `img` 上使用 `app-host-image://asset/<name>`，加载失败时显示页面的占位图。预览和已保存页面按当前账号解析，图片读取独立于页面按钮的调用通道。

## 截图

`screenshot target=workspace` 默认截调用会话当前选中的工作区。可用 `session_id` 指定同一智能体下另一个正在前台显示的会话。目标不在前台时返回错误，不切页、不替换目标。

默认等页面绑定、H5 显示更新和原生插槽就绪。合成顺序遵循实际画布层级，包含原生插槽、Sheet 中的内容和悬浮控件。取图期间插槽重新进入绘制时，所有可见层一起重取，共用 2.5 秒等待预算。排查过渡画面用 `wait=false`，可能看到旧帧或未完成的图层。两种方式都检查前台归属，取图中换页、换绑或缺图会丢弃结果。

H5 快照与原生取图在同一轮主线程调用中发起。普通插槽默认就绪，合成时绘制视图。异步引擎实现 `isSnapshotReady` 和 `snapshotImage()`，取图失败时抛错。滚动和动画可能在取图时继续。

`target=screen` 合成整屏。它和工作区截图均内联返回。`target=app`（默认）合成所选场景与 scope 内的可见窗口，包含弹出页面。传 `path:"W<n>:root"` 截指定窗口，传子路径截局部视图。截图均无需 SDK 授权。

## 数据

- WorkspaceReference 由 workspaceID 和从 0 开始的 revision 组成。WorkspaceStore 保存 items 和 selection。每个 Item 只有 versions、state 和 data。SessionWorkspace 是用于编辑和渲染的当前窗口。
- WorkspaceTemplate 保存插槽、布局和状态规则。版本独立读取，归档时复用大段相同文本。aa_h5 是保留实例。原生实例通过 slots 字典映射到注册类型。
- WorkspaceState.shared 存共享输入，local 按稳定组件 ID 存私有状态。stateSchema 声明 fallback 和 options。受限版本使用有效的默认值，切回时未覆盖的选择仍可恢复。结果引用指向 DataStore。缓存按使用时间淘汰，当前引用受保护，业务有效期由提供方决定。
- 快照格式 4。旧开发快照保留聊天只读，不做就地迁移。回退时使用原版本及其备份的快照。
- Slot 使用 bind(_ context: WorkspaceSlotContext) 获取按绑定隔离的 shared、local、content 和 data，updateState 写回，emit 发送瞬时事件。解绑时失效。页面用 workspace.shared、setShared 或 data-aa-state 字段，data-aa-bind 以文本展示数据。模型事件走 HostStateReporter，业务通知由宿主决定。

### 组件联动与缓存

联动是模板的固定逻辑。控件只在用户操作时写共享输入，所有相关区域根据同一份有效状态刷新。渲染时避免把选中事件再发送给其他控件。多项联动可以用一次 `workspace.setShared({choice, filter})` 或原生 `context.updateState(shared:)` 提交。H5 首次加载及收到 `appagent:state` 时读取 `appAgent.workspace.shared` 和 `.data`，原生在 `bind` 时读取 context。控件自己的滚动位置等仍放在局部状态。

模板按需声明 `cacheKeys: {"detail":["choice","filter"]}`。SDK 用当前 Item、结果名、声明的字段名及有效值匹配数据。状态变更或切换版本时先应用 stateSchema，再同步替换 detail。缺输入或未命中时移除当前显示值。其他字段变化不影响命中。未声明的结果仍按普通 data 读写。同一轮预览可以来回切换并复用本轮结果。提交后才写入 Item，取消时丢弃本轮临时缓存。容量不足可淘汰未引用的数据。

业务方决定哪些参数影响结果、是否仍然有效、何时重算。语义或格式不同的结果使用不同的名字或显式的版本字段。H5 在请求前保存 `const inputs = appAgent.workspace.shared`，完成后调用 `appAgent.workspace.setCachedData("detail", text, inputs)`。原生使用 `context.setCachedData(text, for: "detail", matching: inputs)`。SDK 校验绑定和声明的输入，过时的结果不能覆盖另一组选择。传入 null 或 nil 清除当前组合。相同输入的并发请求次序及业务有效期由提供方管理。一次更新同时指定输入与结果时，使用 `session.updateWorkspace(writing: ["detail"])` 标明本次提供的结果。

### 原生布局

write 可传 slots、layout、stateSchema、bindings 和 shared。布局元素按 layer 从低到高排列，同层遵循声明顺序。fill 占满、stack 均分、overlay 定位、anchor 关联另一视图。原生 sheet 包裹一个 slot，内容不要再声明网页拖拽面板。

以宿主已注册 chart 插槽和 zoomIn 命令为例，layout 可以写成

```json
[
  {"type":"fill","slot":"chart"},
  {"type":"sheet","id":"panel","slot":"aa_h5"},
  {"type":"floating","id":"tools","anchor":"panel","buttons":[{"icon":"plus","action":"chart.zoomIn"}]}
]
```

- sheet 默认三档，detents 是高度比例，空数组自由拖动，单值固定，多值吸附。scrollMode 默认为 coordinated，展开到底再滚动。independent 独立滚动，boundary 在边缘交接。
- Sheet 可以覆盖底层插槽的部分或全部区域。底层插槽保留自己的布局尺寸。原生 Sheet 在松手确定目标档位时通过 `AppAgentWorkspaceSheetSlot` 发送目标位置，使用接收视图的局部坐标。拖动中悬浮控件可以逐帧跟随。松手记下用户选择的目标档位，实际停靠位置与预期不一致时校正。多面板取实际在该插槽上方且遮挡最多的面板。
- 原生 Sheet 设置 `"follow":false` 或网页面板设置 `data-aa-sheet-follow="false"` 可以关闭内容跟随。插槽仍然收到几何变化，并按 `allowsFollowing`、`changedByUser` 和自己的交互策略决定是否移动内容。此选项与悬浮控件的 follow 分开。
- floating 可指定 position、layer、follow、limits。以目标面板上沿为锚点，limits 在屏幕高度比例范围内限制跟随。按钮组默认纵向，支持 axis、separator、spacing、shape、cornerRadius 和 material。动作指向已声明的实例命令。
- 原生控件按系统能力和辅助功能设置选择玻璃、模糊或纯色。数据绑定按实例限制可见键。开发与验收均需检查解绑、未完成的异步回调和恢复操作。

## 谁负责什么

AppAgent 提供 `workspace` 工具。`AgentWorkspaceUI` 管理画布、H5 加载与安全、触摸分配和收放按钮。SDK 在切换会话、面板显隐、退后台或内存告警时管理视图生命周期。

宿主通过 [AppAgentWorkspaceHost](../Sources/UI/Workspace/AppAgentWorkspaceHost.swift) 按需扩展工作区。

| 宿主要做什么 | 接口 |
|---|---|
| 添加原生控件 | 用 `workspaceSlots` 声明插槽，在 `makeWorkspaceSlotView(named:)` 创建 `AppAgentWorkspaceSlotView`。控件自行绘制和处理交互 |
| 允许页面调用宿主功能 | `workspaceCanPerformPageAction(_:)` 检查动作名，`workspacePerformPageAction(_:params:session:)` 处理请求并返回结果 |
| 操作前台控件 | 用 `ui.workspace.slotView(named:forSession:)` 取指定会话的视图 |
| 读写业务数据 | 调用所属 `AISession` 的 `slotContent(slot:)` 和 `updateSlotContent(_:slot:)` |
| 读写交互状态 | 调用所属 `AISession` 的 `slotState(slot:)` 和 `updateSlotState(_:slot:)` |

宿主自行注册业务工具。读写数据无需创建视图。两份字典分别合并更新，传 `nil` 删除对应键，SDK 统一校验和保存。

宿主通过 `AppAgentUIDelegate` 协调界面遮挡和避让。工作区导航由 SDK 管理，`ui.navigationAccessory` 和 `ui.onNavigationAccessoryTapped` 留给宿主自己的页面。

## 接入

```swift
let ui = try await AgentUI.start(in: windowScene) // 返回隐藏 UI
ui.workspace.configure(host: myHost) // 可选；调用方保留 myHost
ui.show()

// 宿主业务工具写数据，SDK 不认识 items / camera 的业务含义。
try session.updateSlotContent(["items": "..."], slot: "canvas")
try session.updateSlotState(["camera": "..."], slot: "canvas")
```

- `ui.workspace.configure(host: AppAgentWorkspaceHost?)` 只配置扩展；nil 移除扩展，H5 仍可用。可重复调用以刷新插槽描述或扩展开关。
  同一 agent、宿主、扩展开关和有效插槽描述再次配置时，仍刷新界面，跳过已有会话的工具重装。
  注册只存描述。创建、复用和释放时机见[原生插槽生命周期](#原生插槽生命周期)。
- `ui.workspace.isEnabled` 默认 true，是整个工作区的 **UI 开关**：false 释放展示资源，true 按当前会话恢复；不删除或阻止 Session 数据读写。
  宿主的 `workspaceIsEnabled()` 默认 true，只控制插槽和页面动作扩展，false 不关闭 SDK 的纯 H5。
- 会话切换、面板状态、UI 隐藏由内部控制器直接送到 `AgentWorkspaceUI`，宿主不转发。
  `ui.hide()` 隐藏整套 UI（含小球），不改 `session.workspace`；隐藏时改会话或 DisplayState 不会自动唤起界面。
- UIKit 下 Core 默认注册纯 H5 `workspace` 工具；配置宿主后 SDK 按 agent 更新不可变插槽描述，不把宿主配置写入共享 `ToolCentral.default`。
  `slots` 为空时只有 H5 层，显式工具禁用与策略过滤仍生效。

## 原生插槽生命周期

每个 `AgentUI` 按需创建一个工作区容器和一个页面控制器，按注册类型和实例 ID 缓存原生视图。Session 保存工作区数据，不持有这套 UI。新建空会话不会创建视图，切换会话也不会复制缓存。不同 `AgentUI` 有各自的缓存。

1. **准备**。前台宿主可在业务操作开始时，或通过 `AIAgentDelegate.aiAgent(_:session:didStartUserTurn:)` 在首轮模型请求前异步准备常用插槽。回调只针对已接受的顶层用户提问，每轮一次。切到主线程后复核当前会话和轮次，再调用 `prepareSlotView(named:forSession:)`。命中缓存时直接返回，不改变现有绑定、挂载位置或显隐状态。
2. **创建**。首次准备或实际展示时，`sharedSlotView(named:)` 在缓存为空时调用宿主工厂。提前准备默认只创建视图。声明 `preloadsInWindow` 的插槽若初始隐藏、尚无父视图且聊天窗口可用，SDK 可在首次准备时将其挂在窗口底层预绘，不打开工作区或绑定数据。
3. **展示和切换**。渲染器为每个实例调用 `bind(_ context: WorkspaceSlotContext)`。异步回调使用本次绑定的 context，解绑后旧 context 自动失效。换会话或切换到其他轮次结果时，旧插槽先解绑，随后按目标结果需要重新挂载。原生视图可复用，H5 文档单独管理。仅更新当前插槽的内容或状态时，仍使用原视图。
4. **暂时离开**。App 暂时失活且原会话仍展开时保留挂载、暂停交互，可用 `saveInteractionState()` 回存现场。页面撤下或换插槽时调用 `unbind()` 并移出画布。缓存没有按轮次或时长淘汰的策略。
5. **释放和重建**。移除插槽名时释放对应视图。更换或移除宿主、重新配置检测到扩展关闭、关闭工作区 UI 或永久卸载 UI 时释放缓存。收到内存告警且容器没有挂载页面，或收到告警时 App 已在后台，也会释放缓存。前台页面仍挂载时保留缓存。释放时调用 `dispose()`，保留会话数据，下次准备或展示再按需创建。

实现见 [AgentWorkspaceUI](../Sources/UI/Workspace/AgentWorkspaceUI.swift) 和 [AppAgentWorkspacePageVC](../Sources/UI/Workspace/AppAgentWorkspacePageVC.swift)。[AgentWorkspaceUITests](../Tests/UI/AgentWorkspaceUITests.swift) 覆盖跨会话复用、失活恢复、重配、内存告警和释放。

## 只读指标试点

宿主可在一个原生插槽中使用 `AppAgentWorkspaceMetricSlot`。一个插槽名对应一个稳定的宿主数据源和指标。宿主确认工具结果已提交后，用 `prepare(in:slot:sourceMessageID:toolCallID:)` 绑定来源并选中插槽。用户在工作区点击「固定此结果」，可查看原工具回执、固定最多 30 个副本，或撤销最后一次增删。

宿主实现 `AppAgentWorkspaceMetricSource`，按收到的会话授权并回放最新样本。挂载页面激活时，首个副本开启一路订阅。移除最后一个、离开页面或失活时释放。恢复时从源读最新样本。插槽按采样时间丢弃乱序读数，过期时保留末值并标记。在约 33 ms 窗口内取最后一条有效读数，只更新视口里的现有标签，屏外副本滚入时应用最新读数。会话只保存来源 ID 和副本 ID。

iOS Demo 用 `-show-workspace-live-metric` 打开合成数据试点，无需模型配置。用 `-verify-workspace-live-metric` 在模拟器或真机运行功能检查和 1、10、30 个副本的性能测量，报告保存在应用 Documents 下的 `workspace-live-metric-report.json`。真机使用 Release 构建，每档 40 批、每批 8 条样本，相邻批次至少相隔 55 ms。

压测分别记录 AppAgent 刷新耗时、样本到标签更新的延迟和 60 Hz 显示回调间隔。附加 `-workspace-metric-compare-layout` 在 30 个副本时单独复现旧脚本的强制同步布局。需要核对实际呈现时用 Instruments 的 Animation Hitches，附加 `-workspace-metric-wait-for-trace` 留出附加进程的时间，按 `MetricIdle`、`MetricReplay` 和 `MetricForcedLayout` 区间对照。

## 工具 `workspace`

只改执行它的会话自己的数据，后台会话也能改；界面只跟随当前会话，后台改动在切到该会话时才显示。

- `read`（`path` 直接读取文件，长文本用返回的 `nextOffset` 作为 `offset` 续读）/ `write`（`files`、`title`、`replace_all`，可选 `state` 按键合并，值为字符串或 null）/ `edit`（单处传 `path`、`old`、`new`。多处传 `edits`，可共用外层 `path` 或逐项指定，省略时编辑 `index.html`。最多 32 处，按序精确匹配，任一项缺失或不唯一则整批不提交）
  / `delete_files`（`paths`）/ `set_state`（`state 中的值为 string 或 null`）/ `clear_h5`。
- `show_layer` / `hide_layer` 配 `target`：不传是整个工作区（各层设置保留），也可显式传 `workspace`（若宿主注册了同名插槽，则优先指向插槽）；`h5` 是 H5 层；插槽名是该插槽，显式布局支持同时显示多个插槽。
  H5 层隐藏且没有显示中的插槽时视为没有内容：页面不挂出来，顶栏也不出开关。
- 首次展示可用 `write` 同时指定 `target` 为已注册插槽、`trigger=preview` 以及可选的 `steps`，一次写入、挂载并检查。只选插槽不抢前台，未知插槽整批拒绝。
- `write`、`edit` 返回精简文件概览。可附 `steps` 验证已提交的页面，`saved` 和 `verification` 分开返回。验证失败时保留已写入的内容。需要完整状态时再读 `read`。
- 离屏验证复用组件的布局与吸附计算，在微任务中完成排版，按合成触摸的时间间隔计算滑动速度，直接检查吸附终点。原生回执、真实惯性和触感需另行验收。
- `type` 只触发输入，`input` 随后还提交更改。对多个元素使用 `observe` 和按 DOM 顺序的 `equals` 数组，操作目标仍须唯一。输入值改变但观察结果保持时，`changed` 为 false。验证实际变化使用 `change`，静态检查使用 `assert`。操作后紧跟的断言可作为该操作的检查，合并结果保留两步编号。
- 只读测量用 `op=verify` 和 `steps=[{"action":"measure","target":"选择器"}]`。每次最多 8 项，不能混入交互步骤或写入。按请求顺序返回前台页面视口、首个命中框 [x,y,w,h]（CSS px）和实际原生材质或网页回退方式。多项命中补数量与末项框。按需附带面板头部样式、按钮可见高度和宿主浮层相交情况。中心未命中自身或后代时标记 centerCovered，不能单凭它判定整个控件不可用。页面或布局切换时丢弃过期结果。
- 其他 `verify` 在一次性 WebKit 副本中使用当前文件、初始状态、布局和宿主页面脚本。支持点按、输入、上下拖动及 `scroll`。先用 `scroll` 检查屏外目标变为 `visible`，再执行后续操作。可用 `valid` 检查控件有效性。
- 可见页面写入或编辑时尽力检查当前布局，显式验证还检查操作后的布局。`layoutWarnings` 提示图标、裁切、选中偏移与重叠等问题。发生冲突时附上验证副本中测得的相关尺寸（CSS px），例如内容与可用宽高、外框交叠宽×高、面板与控件各自的位移。相同警告保留最近一次检测到冲突时的数值，最多返回 6 条。需要前台实测时再用 `measure`。偏好视口面板的插槽仅在疑似固定的底部滚动区或紧贴面板的外部栏出现时，在同一离屏副本中试拖一次。顶部独立搜索和已声明的单档面板不要求跟随。同行同尺寸按钮即使外框对齐，内部图标容器也可能因文字行数不同而错位。对可见的同类图标容器提示超过 3 CSS px 的顶部偏差，跳过显式变换、独立定位和上下留白不同的布局。提示不改变步骤结果。没有问题时不增加模型回执。自绘实现可以保留。可用 aria-current 或 aria-selected 断言当前项。unsupportedActions 列出副本实际尝试调用且宿主未注册的页面动作。
- 验证副本不转发宿主动作。操作中触发的原生调用记录在 `requiresDevice`，整体验证标记为未通过，保留各步 DOM 结果。`domPassed` 在涉及原生调用或不支持的动作时单独说明网页断言的结果。用 `top` 验证控件位置，用 `open` 验证面板的逻辑展开状态。加载时跳过的调用列在 `skippedNativeDuringLoad`。原生手势、插槽反馈需在设备验证。
- 独立的 `input[type=number]` 仅在提交更改时按显式 `min`、`max` 收敛越界数值，并重新触发 `input` 让关联内容更新。表单内控件和自定义错误沿用页面校验。
- 文件和状态变更提交到会话后立即返回概览。前台的 `show_layer`、`hide_layer` 和不带路径的 `read` 可返回 `live`（触摸、加载失败、脚本错误）。页面重新加载期间的实况可能尚未就绪。

## 页面 JS 约定（v6）

交互插槽由宿主通过 `AppAgentWorkspaceSlot.commands/events` 声明名字和数据格式。视图实现
`AppAgentWorkspaceInteractiveSlot`；SDK 在 bind 成功后调用 `connect(_:)`，同一绑定更新内容时继续使用原通道。
宿主在主线程用 `channel.emit(_:payload:modelEvent:)` 发布事件，通过 `handleCommand(_:arguments:)` 返回 JSON 或抛出错误。
解绑会使通道失效，原生可用 `AISession.workspaceSlotEventNotification` 按会话实例观察临时事件。
仅显式传入的 `HostEvent` 会进入该会话下一次模型请求。事件不写入 Workspace 快照。

页面用 `const slot = appAgent.workspace.slot(name)` 获取接口。`slot.on(event, callback)` 可在首个布局前订阅，
返回取消函数，监听随文档销毁。`slot.capabilities` 在有效布局到达后返回 commands/events 字典；
此时 `await slot.invoke(command, args)` 返回 `{ok,result}` 或 `{ok:false,error}`。
命令参数默认最多 16 KiB。宿主可在 `AppAgentWorkspaceSlot.bulkCommands` 中指定已声明的批量命令，每次最多 2 MiB（按序列化后的 JSON 字节数计）。该配置不增加命令权限。事件和宿主动作参数仍最多 16 KiB。插槽命令与宿主 invoke、requestChanges 默认共用一个在途请求，忙时返回 code=busy。独立读取可用 `hostApp.invoke(name,args,{allowSlotCommands:true})`，允许同时进行一个插槽命令。宿主动作之间、插槽命令之间仍各自串行。不要对导航和提交操作使用此选项。合并连续刷新，只提交最新状态，不在逐帧、布局或回调中无限重试。页面首次展示或重载时，可调用宿主声明的读取命令获取当前值。

原生分发使用 `__appAgentSlotEvent(documentID,binding,slot,name,payload)`，
接收命令使用 `slotCommand`（slot、binding、command、args、callID）。SDK 验证当前文档、会话、绑定和能力声明；
宿主独立展示保存页时可以复用 `AppAgentWorkspaceSlotBridge.script`。
带原生插槽时，`AppAgentWorkspaceTouchBridge.script` 提供同一套穿透调度。滚动或拖动页内面板时，网页暂时接住新触摸，停稳后恢复自动穿透。 自动模式将 SDK 面板及把手视为完整交互区域，吸附动画结束或取消后再按最终几何恢复穿透。

预览与保存页共用 `AppAgentWorkspaceGlassWebView` 和触摸脚本。渲染器传入 `hasSlot` 生成样式，核对文档和激活状态后将 `glass` 消息交给 `updateGlass(_:epoch:)`，触摸布局失效时调用 `invalidateGlassInteraction()`，等新布局替换旧热区和材质。页面撤下、重新导航或 WebKit 进程终止时调用 `resetGlass()`。每页最多处理前 8 个标记，每组最多 8 个可见按钮。松手时重新验证布局版本与命中元素，再触发原按钮的点击。

首屏读取宿主数据或执行插槽命令前先检查 `appAgent.workspace.layout?.active`，尚未就绪就用 `window.addEventListener("appagent:layout", init, {once:true})` 等待首次有效布局。DOM 加载完成不能保证原生绑定已就绪。后续布局变化不应重放用户操作。

布局分别提供系统安全区与实际遮挡。读取 `window.appAgent.workspace.layout` 或监听 `appagent:layout`。
首个布局前为 null。快照包含 version、active、hasSlot、epoch、width、height、insets、inputMode 和 overlays。
会话工作区的 inputMode 为 expanded 或 ball；宿主单独展示已保存的页面时，也可以用 hidden 表示 Agent UI 已隐藏。每个 overlay 有 kind 和 rect（x/y/width/height，H5 视口左上角起算的 CSS 像素）。
旋转、显隐及键盘变化会发布布局。对话及附件面板停稳后发布最终遮挡，输入栏及小球在松手确定目标时发布一次。网页滚动及 DOM 更新由浏览器自身事件通知。`workspaceToggle` 是会话工作区浮动开关的点击矩形，通常为 44 × 44 CSS 像素。原生布局同步时附带开关位置。H5 避让使用默认左上角，在首屏排版时一次完成。SDK 统一使用 viewport-fit=cover 和单位缩放。

模型写的页面只依赖下面这些接口。宿主若要在 AppAgent 之外运行保存下来的页面，
照这份约定实现同样的命名空间、原生回调和隔离规则；约定改动时升版本号并在 CHANGELOG 里写明，两边一起改。

文档开始时注入：

- `window.appAgent.workspace`：`layout`、`switchView(target, options?)`、`state`、`setState(key, value|null)`、`setTouchRegions(regions)`、`useAutoTouchRegions()`；
  事件 `appagent:layout`（原生布局或手动触摸区域的视口坐标系变化）、`appagent:state`（模型改了 state）。
- `window.hostApp` 调宿主登记的页面动作（名单由 `workspaceCanPerformPageAction` 决定，不要求用户点击）：
  - `invoke(action, args)`：等宿主返回，Promise 给 `{ok, result|error}`。用于取信息，或要确认宿主真的执行了的动作。
    同一时间一个。默认 12 秒超时。使用统一开页入口的动作遵循宿主开页期限。
  - `send(action, args)`：单向发出，不等结果，返回是否已发出；宿主执行失败页面不知道。
  - 宿主用 `workspacePageActionHidesWorkspace` 指定需要让出界面的动作（默认为 true，取信息类返回 false）。会话工作区等宿主受理后才收起工作区、键盘和对话面板，保留输入栏。拒绝或等待超时时保留原页，打开页面的按钮应使用 `invoke` 显示失败原因。
- v6 增加 `window.hostApp.requestChanges(name, args)`。用户提交草稿时调用，与 `invoke` 共用请求通道，等原生确认和业务回执。取消时保留草稿，部分成功时刷新核对，避免重复执行。
  宿主按需实现 `AppAgentWorkspaceChangeHost`，只读解析白名单操作，根据真实数据生成清单。原生确认后仅执行该清单，每次写前核对 `isCurrent()` 和业务条件。普通页面动作不接收变更。未接入、只读或无会话的页面拒绝提交。
- 页面不在前台时，`invoke` 和 `requestChanges` 返回失败，`send` 直接丢弃。
- `setState` 是纯数据写入，不依赖 active layout：非空 key 最多 256 UTF-8 字节，value 为 string/null；校验后立即发送，
  原生写文档绑定的 Session，不积攒隐藏期间的 pendingState。原生先提交 Session，再同步替换页面 state 并发 `appagent:state`，
  通知不自动回写原生；加载完成同步最新 Session state。已发出的消息不能撤回。
- 原生到页面的回调：`window.__appAgentWorkspaceLayout(layout)`（version、epoch、active、hasSlot、width、height、insets、inputMode、overlays）、
  `window.__appAgentWorkspaceState(state)`、`window.__appAgentInvokeResult(callID, result)`。
- 页面到原生的消息（`webkit.messageHandlers`，带 documentID）：`ready`、`setState`、`setTouchRegions`
  （epoch、revision、viewport、mode、rects、polygons、blocks）、`switchView`（target、可选 fullscreen、callID）、`slotCommand`、`invoke`、`send`、`requestChanges`、`error`。
- 隔离：每份文档独立的内存 scheme origin、CSP（只允许本 origin 和 inline 脚本样式），非持久化数据存储，
  宿主可用 `workspaceAllowsRemoteImages` 在展示与校验中统一允许 HTTP(S) 图片，默认为 false。保存页可复用 `AppAgentWorkspacePolicy.contentSecurityPolicy`。开启后会产生外部图片请求，脚本和 connect-src 权限保持原样。
  不加载远程页面和本地文件，不注入宿主的通用 JS 桥。实现见 `AppAgentWorkspaceBridgeScript`、
  `AppAgentWorkspaceSchemeHandler`、`AppAgentWorkspaceUIPolicy`。

## 有限空间中的短文本

卡片或结果行可用 `<div data-aa-text-stack>` 包含独立文本块。每个直接子项默认最多两行，单项可用 `data-aa-lines="1"` 或 `"3"`，也可在独立文本块上使用。空节点不参与布局，只有空白的字段应在渲染前 trim 并跳过。优先用内容撑开卡片。容器高度受限时，每个非空字段尽量保留一行，连一行都放不下时容器可滚动。完整长文案应能从展开区或详情访问。图片和按钮放在文本组外，避免裁掉操作。原生页面、外部网页、正文和未标记的旧模板保持原样。

## 规则

- **界面只跟当前会话**：渲染器只观察当前会话的数据变化；后台会话的数据变化不碰界面。
- **宿主预检**用 `ui.workspace.hasHostUIBinding(sessionId:)` 判断会话是否仍绑定显示中的 AgentUI。小球和暂时失活的场景均可通过这项检查。宿主同步提交界面时可在同一 MainActor 执行段内使用 `canAffectHostUI(sessionId:)` 检查即时就绪状态。两者均为瞬时判断，跨异步准备的工具用 [SessionUIBoundTool](ToolSafety.md) 保留初始绑定并复核授权。
- **工作区实际可见性**用于页面命令、读取、截图和原生插槽，操作要求当前页面已挂载并处于前台。`workspace` 的数据操作随时写入所属会话。
- **只显示会话的工作区**：不属于任何会话的页面（例如宿主保存的需求页）由宿主自己的页面展示，SDK 不提供借用容器的接口。
- 原生插槽按[生命周期](#原生插槽生命周期)复用。回调和解绑只向原绑定 Session 回写，避免切换时写入新的前台会话。`saveInteractionState()` 返回当前已应用的完整 state。
- 当前插槽的 content / state 变化也会 bind；字典没变或只改 H5 时不重新绑定。宿主按差异应用，避免重置未变的用户交互。
- 同一会话、同一轮工作区内，只改标题、插槽数据或 H5 state 时复用页面，保留滚动位置和焦点。文件变化、插槽背景在透明与不透明之间切换或切换工作区实例时重新加载。
- 文档替换即失效旧 invoke 占用和回调，新文档不等待旧文档超时；已经发给宿主的动作不会因此取消。

## TODO（预览版后）

- [ ] 用多组不同布局的参考图重复生成，对比指南调整前后按钮组和网格的复用情况。分别记录是否读到组件说明、是否保留自定义图标和交互、首屏可见内容、耗时及工具调用次数。
- [ ] 若自绘仍频繁造成遮挡或点击区域过小，评估按需给出等效组件建议。先验证误报率和修复收益，保留自定义实现，暂缓自动替换和强制复用。
- [ ] 仅当现有尺寸警告仍无法解释反复修改时，再评估跨组件布局推断。对照前台测量与验证副本，覆盖安全区、面板不同档位及底栏叠放，避免对正常布局增加回执。

## 测试

```sh
swift test --filter SessionWorkspaceTests   # 落盘、回收站恢复、整次拒绝、chat_panel
python3 Scripts/workspace-h5-tests.py       # H5 内容、触摸策略、scheme、桥脚本（真实 WKWebView）
```

会话容器由 `AppAgentChatPanelGeometryTests` 覆盖；加载中/隐藏状态、实例隔离、交错更新与 invoke 生命周期由 UIKit + 真实 WebKit 的
`WorkspaceSessionBindingTests` 覆盖，过程重绑由 `SessionActivityBindingTests` 覆盖。原生插槽的手势穿透和视觉效果仍需真机联调。
