# Workspace（会话工作区）

Workspace 是会话的工作窗口，可单独展示宿主提供的原生插槽、模型生成的 H5，或将 H5 叠在插槽上。比如地图 App 可提供一张可拖动的子图区。每个会话保存自己的展示数据；每个 `AgentUI` 通过 `ui.workspace` 复用一个容器、一个页面及每种插槽的视图，随选中的会话和答案切换内容。纯 H5 无需宿主接入。

Session 是数据，UI 是 UI。对话、运行过程、H5 文件/状态、插槽 content/state 随时更新所属 Session，不受前后台或 UI 显隐影响。
公共 UI 只绑定目标 Session 并从最新数据刷新，Bridge 只负责传输，不另存业务状态真源。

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

- **整体显隐**。收球时面板和会话 Workspace 一起退场。展开时，面板按会话档位恢复，Workspace 按原有开关恢复。
  对话面板走自己的三档，工作区按会话数据显示或隐藏，互不影响。状态的完整定义见下一节。
- 面板跟随输入栏宽度、随键盘上移只作用在对话面板容器上；工作区全屏，不随键盘移动。
- 浮动收起按钮可拖至系统安全区内最近的一边。停靠边和沿边比例保存在本会话的 `workspace.togglePosition`，随页面快照复制，旧页面默认在左上角。
- 没有页面时工作区容器隐藏，触摸穿透到宿主窗口。功能关闭时容器从会话容器移除。
- 归属按窗口判定（`HostInspectionUIKit.isAppAgentOwned`），工作区页面和插槽视图都算 AppAgent 的界面，
  `app_ui` 等内省工具不会把它们当成宿主页面。插槽内容由宿主自己注册的工具操作。
- 宿主动作需要露出原生页面时，工作区收到受理回执后收起，并将对话面板降到最低档。宿主工具收到开页回执后调用 `ui.workspace.revealHostInterface(for: session)`。SDK 校验当前前台会话实例、收起工作区、键盘和对话面板，保留工作区内容和输入栏形态。网页动作先按 `workspacePageActionHidesWorkspace` 跟踪请求，再按 `workspacePageActionShouldRevealHostInterface` 核对回执，同样经此入口收起。受理和页面已展示由宿主分别报告。

## 会话与界面的状态

会话绑定在对话界面上时，它的对话面板和工作区**同时绑定**在这套界面上，但各自展开 / 收起。下面几个状态彼此独立，
代码里各自如实记录，前台与否由它们推出来，不另存：

| 状态 | 含义 | 记在哪 |
|------|------|--------|
| 会话是否绑定在界面上 | 是这套界面的当前会话。界面暂时隐藏时仍然绑定着 | `AISession.uiBinding != nil` |
| 界面是否显示 | 整套对话界面（含小球）在不在屏幕上；`AgentUI.show/hide` | `uiBinding.isUIVisible`、`AppAgentUIState.isWindowVisible` |
| Agent 整体展开 / 收球 | `AgentUI.setDisplayState`；浏览工作区可以单独让出面板 | `uiBinding.isChatPanelExpanded`、`AppAgentUIState.isInputBarCollapsed` |
| 工作区展开 / 收起 | 会话要显示工作区、有可显示内容、工作区功能开着；收起按钮 / 顶栏开关 / `workspace hide` 改它 | `uiBinding.isWorkspaceExpanded`、`AppAgentUIState.isWorkspaceExpanded` |
| App 是否 active | 系统 active / 非 active | `uiBinding.isApplicationActive` |
| 窗口场景是否 active | 这套 AgentUI 所属的 UIWindowScene 是否为 foregroundActive | `uiBinding.isSceneActive` |

推出来的结论（`SessionUIBinding`）：

- App 暂时失活或切到后台时，已展开的页面、网页和插槽保持挂载，前台操作暂停。恢复 active 时按当前会话数据刷新。后台内存告警可以释放页面资源。
- 界面可提交操作 = 界面显示 ∧ App active ∧ 所属场景 active。收成小球也可以提交。
- 对话面板可见 = 界面可提交操作 ∧ 对话面板展开。
- 工作区可见 = 界面可提交操作 ∧ Agent 展开 ∧ 会话工作区展开。
- `isForeground` 表示对话面板或工作区可见，供依赖可见内容的操作使用。

与数据的关系：

- 这些都是界面状态，只在内存里，不落盘；会话数据（对话、H5、插槽内容）随时照常更新，不看这些状态。
- 对话面板的**档位**（collapsed / half / full，`AISession.chatPanel`）是会话数据，指展开时停在哪一档，和「展开 / 收起」不是一回事。
  工作区「要不要显示」（`SessionWorkspace.isShown`）也是会话数据，工作区展开状态由它和内容、功能开关推出。
- 写入方唯一：`AppAgentViewController.uiBinding` 按实况计算状态，绑定、切会话、显隐、收起展开、工作区变化、
  App 或目标场景的活动状态变化时写进当前会话；切走或界面卸载时清掉。工作区 UI 不另存副本，门禁直接读这一份。
  别的界面已绑定该会话时，只有前台界面能接管。

## 安全区

H5 和原生插槽铺满视口。CSS `env(safe-area-inset-*)`、布局快照的 `insets` 和插槽的
`safeAreaDidChange(_:)` 都表示系统边缘。输入栏和小球可移动，页面按需避让它们实际占用的矩形。

## 浏览和返回

- 原生入口 `ui.switchView(to:for:animated:)` 操作当前 UI 绑定的会话，输入栏在小球状态也能调用。目标 `.workspace` 展示当前工作区并临时让出对话面板；`.chatPanel` 恢复会话的收起、半屏或全屏档位。两种目标下 Agent 都保持展开。
- 每个会话共用一个工作窗口。成功回答若生成了展示，SDK 按该轮保存交付时的文件、页面状态、插槽内容和状态，并默认展示最新结果。纯文字回答沿用当前窗口。点击回复正文左下角的窗口图标可切换到该轮，再点可收起；顶栏开关控制当前展示。按钮选中表示该轮正在窗口中展示。
- 模型可用 `workspace(op: switch_view, target: workspace, trigger: button)` 把已有内容作为本轮答案交付。`trigger: now` 在原会话绑定的场景可用时切换到 workspace 或 chatPanel，收成小球仍可切换。暂时失活时等原场景恢复。后台提交的数据照常保存，回到该会话时读取最新内容。没有逐轮展示数据的旧会话仍可从顶栏打开保存的当前工作区。
- H5 用 `await appAgent.workspace.switchView("workspace" | "chatPanel")` 切换，读取返回值的 ok；失败时 code 为 not_foreground、no_content、unavailable 或 invalid_target。后台会话可以准备内容和回复按钮，不能切换前台屏幕。

新建可视化答案时，模型先写包含标题、主要分区和已知内容的首屏，在同一次 `write` 上带 `trigger: now`。原生插槽就绪时也可在 `show` 上带该参数。工具先提交会话数据，再通过已有的前台切换入口展开 Workspace、临时让出对话面板。对于已经画好的框架，可直接调用 `switch_view(target: workspace, trigger: now)` 专注查看。单独调用普通 `show` 会保留聊天面板的当前状态。回执中的 `onScreen` 表示工作区已在屏幕上，`focused` 表示工作区在屏幕上且对话面板已让出。切换未成功时，回执中的 `previewError` 说明原因。首屏依赖页面状态时，在同一次 `write` 传入 `state`，页面文件和状态一起校验并提交。主会话在每批操作后用 `edit` 或 `set_state` 展示已核验的进度，用户可随时回到聊天。执行失败、取消或重启恢复中断轮次时，属于该轮且正在显示的草稿会收起，文件与页面状态仍可查看。

聊天收起且正在浏览本轮生成的 H5 时，右上角默认显示进度条。进度直接读取同一轮的会话状态，隐藏的消息列表在重新展开时按版本刷新。流式正文到达后显示最近的文字。进度条避开系统安全区，触摸穿透到下层。展开聊天、切到历史展示或本轮结束时，进度条消失。它只存在于当前网页的展示层。

## H5 控件与宿主边界

按钮用 `<button>`，点按展开用 `<details>`，静态分栏用 CSS Grid 或 Flex。页面负责内容、主题和本地交互。多个页面反复需要同一种交互、浏览器原生行为覆盖不足、且能脱离具体业务验证时，才将它收为 Workspace 的可选 H5 组件。

未展示原生插槽时，工作区使用可滚动的全屏 H5。宿主通过插槽的 `summary` 和 `designGuide` 说明使用该插槽时如何安排内容，并提供可调用的产品动作。H5 组件操作 DOM，工作区桥传递会话状态和原生布局，产品动作经 `hostApp` 执行。

从设计图或需求文档新建、修改页面时，可以从 Workspace 手册或技能目录按需加载 `design-to-page`。普通请求的自动索引不包含它。宿主通过插槽的 `designGuide` 补充业务约束。

需要跟手拖动的底部面板时，页面可以直接声明下面的元素。

```html
<details data-appagent-sheet>
  <summary>附近地点 · 共 3 处</summary>
  <div>详情内容</div>
</details>
```

标题栏支持点按和键盘切换。默认收起，加 `open` 初始展开。页面可以覆盖主题样式。已有自定义面板也可用 `appAgent.workspace.enableSheetSwipe(detailsElement)` 单独绑定手势，调用只在网页内执行。

有中间档时，使用 `<details data-appagent-sheet="attached" open data-appagent-sheet-size="medium">`，通过 `--appagent-sheet-mid-height` 和 `--appagent-sheet-max-height` 指定中间档和高档的高度。拖动面板正文或标题可逐档切换，标题也支持上下方向键。有纵向溢出的列表独立滚动。收起时 summary 随内容定高，放入需要保留的标题与摘要、搜索框或主操作。页面可用 `[open]` 和 `[open][data-appagent-sheet-size="large"]` 改变各档的内容和外观。

预览和已保存页面的渲染器复用 `AppAgentWorkspaceSheet` 的样式和脚本，在原生布局更新时调用 `updateSheetLayout(layout)`。默认面板悬浮并避让底部安全区和输入栏。`data-appagent-sheet="attached"` 使面板背景贴底，安全间距留在面板内。用 `--appagent-sheet-max-height` 指定展开高度上限，如 `40vh`，超出部分在正文内滚动。`data-appagent-top` 用于避让顶部安全区及浮动按钮默认位置的标签。

宿主可通过 `workspacePNG(named:)` 提供命名的运行时图片，在插槽或宿主说明里声明可用名称。页面在 `img` 上使用 `app-host-image://asset/<name>`，加载失败时显示页面的占位图。预览和已保存页面按当前账号解析，图片读取独立于页面按钮的调用通道。

## 截图

`screenshot target=workspace` 截当前会话正在前台的工作区：插槽在下、H5（WKWebView 快照）在上、再画收起按钮。
等待 H5 快照期间，如果工作区收起、切换会话或答案，或者网页或插槽重新绑定，本次截图作废。
插槽默认按普通视图渲染；内容由 OpenGL / Metal 引擎绘制时，宿主实现 `AppAgentWorkspaceSlotView.snapshotImage()`
返回引擎截图（百度地图子图区返回 `BMMapViewAPI.snapshot`）。`target=screen` 按窗口层级合成整屏。两者都是用户眼前的画面，
不走宿主检查边界、不需要授权、不落盘。`target=app`（默认）合成所选场景与 scope 内的可见窗口，包括其中 present 的页面。显式传 `path:"W<n>:root"` 可只截指定窗口，传子路径可截局部视图。

## 数据

`AISession.workspace: SessionWorkspace`（`Core/Session/SessionWorkspace.swift`），随会话落盘、归档、恢复：

- `isShown` / `title`：整体显隐和标题。
- `h5`：`isShown`、`files`（相对路径 → 文本，入口 `index.html`）、`state`（String → String）。
- `slots`：插槽名 → `isShown`、`content`（业务展示数据）、`state`（交互 / 视图配置），两份字典都是 String → String，
  各最多 2 MiB（键和值的 UTF-8 字节合计）；SDK 不解释其含义。插槽铺满整个页面（H5 之下），同一时间最多显示一个。
  H5 仍用 `files` + `state`，不另加 `content`。未上线，不提供旧插槽存档迁移或编码别名。
- 上限见 `SessionWorkspaceLimits`；`AISession.updateWorkspace(_:)` 先整体校验，任一项超限整次拒绝，成功才提交并发
  `AISession.workspaceDidChangeNotification`，随后延迟保存；保存失败有限重试并记录最终错误。恢复同样校验当前格式的工作区。

对话面板档位 `AISession.chatPanel`（collapsed / half / full）同样属于会话；对话面板展开 / 收起（小球）、工作区展开 / 收起
是界面状态，见「会话与界面的状态」。

## 谁负责什么

- **AppAgent（`AgentWorkspaceUI`，`Sources/UI/Workspace/`）**：容器、页面 VC、H5 加载与安全边界、触摸分配、显隐时机
  （切会话、面板显隐、退后台、内存告警）、对话面板顶栏的工作区开关、给模型的 `workspace` 工具。
- **宿主（可选）**：实现 `AppAgentWorkspaceHost`，只回答这几件事：扩展开没开、
  有哪些插槽（`workspaceSlots`，名字 + 一句说明）及按名创建插槽视图（`AppAgentWorkspaceSlotView`，每个 `AgentUI` 的每个名字一个）、
  页面按钮能调哪些宿主动作。宿主不提供界面层级。操作插槽内容的工具由宿主自己注册，经 `ui.workspace.slotView(named:forSession:)`
  拿到前台视图。纯数据直接经所属 `AISession.updateSlotContent(_:slot:)` / `slotContent(slot:)` 读写业务内容，
  经 `updateSlotState(_:slot:)` / `slotState(slot:)` 读写交互配置，不查当前 UI，也不依赖是否存在工作区 UI。
  更新是合并字典，value 为 nil 删除键；两份字典互不改动，统一校验和落盘。

这和 `AppAgentUIDelegate` 是两套通道：`AppAgentUIDelegate` 说的是 AppAgent 整体挡住了宿主什么、宿主要它让出什么；
这里说的是工作区页面和宿主插槽视图之间的事。工作区导航开关由 SDK 独立维护，不占用或覆盖
`ui.navigationAccessory` / `ui.onNavigationAccessoryTapped`（宿主自己的配套页面开关）。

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
  注册只存描述，不创建容器、页面、WKWebView 或插槽；真正展示时才调用 `makeWorkspaceSlotView(named:)`。
  换提供方先解绑并释放旧资源，不复用旧提供方的插槽视图。
- `ui.workspace.isEnabled` 默认 true，是整个工作区的 **UI 开关**：false 释放展示资源，true 按当前会话恢复；不删除或阻止 Session 数据读写。
  宿主的 `workspaceIsEnabled()` 默认 true，只控制插槽和页面动作扩展，false 不关闭 SDK 的纯 H5。
- 会话切换、面板状态、UI 隐藏由内部控制器直接送到 `AgentWorkspaceUI`，宿主不转发。
  `ui.hide()` 隐藏整套 UI（含小球），不改 `session.workspace`；隐藏时改会话或 DisplayState 不会自动唤起界面。
- UIKit 下 Core 默认注册纯 H5 `workspace` 工具；配置宿主后 SDK 按 agent 更新不可变插槽描述，不把宿主配置写入共享 `ToolCentral.default`。
  `slots` 为空时只有 H5 层，显式工具禁用与策略过滤仍生效。

## 工具 `workspace`

只改执行它的会话自己的数据，后台会话也能改；界面只跟随当前会话，后台改动在切到该会话时才显示。

- `read`（可带 `path` 读全文）/ `write`（`files`、`title`、`replace_all`，可选 `state` 按键合并，值为字符串或 null）/ `edit`（`path`、`old`、`new`，old 必须恰好出现一次）
  / `delete`（`paths`）/ `set_state`（`state: {key: string|null}`）/ `clear`。
- `show` / `hide` 配 `target`：不传是整个工作区（各层设置保留）；`h5` 是 H5 层；插槽名是该插槽，显示一个插槽会隐藏其他插槽。
  H5 层隐藏且没有显示中的插槽时视为没有内容：页面不挂出来，顶栏也不出开关。
- `verify` 在前台 H5 页的临时 WebKit 副本里按顺序执行页面操作，对比指定元素的前后值。支持点按、输入、上下拖动的 DOM 事件。副本沿用会话文件、初始状态和当前布局，页面写入随副本销毁。原生滚动仲裁与宿主动作需在设备上验证。
- 文件和状态变更提交到会话后立即返回概览。前台的 `show`、`hide` 和不带路径的 `read` 可返回 `live`（触摸、加载失败、脚本错误）。页面重新加载期间的实况可能尚未就绪。

## 页面 JS 约定（v4）

交互插槽由宿主通过 `AppAgentWorkspaceSlot.commands/events` 声明名字和数据格式。视图实现
`AppAgentWorkspaceInteractiveSlot`；SDK 在 bind 成功后调用 `connect(_:)`，同一绑定更新内容时继续使用原通道。
宿主在主线程用 `channel.emit(_:payload:modelEvent:)` 发布事件，通过 `handleCommand(_:arguments:)` 返回 JSON 或抛出错误。
解绑会使通道失效，原生可用 `AISession.workspaceSlotEventNotification` 按会话实例观察临时事件。
仅显式传入的 `HostEvent` 会进入该会话下一次模型请求。事件不写入 Workspace 快照。

页面用 `const slot = appAgent.workspace.slot(name)` 获取接口。`slot.on(event, callback)` 可在首个布局前订阅，
返回取消函数，监听随文档销毁。`slot.capabilities` 在有效布局到达后返回 commands/events 字典；
此时 `await slot.invoke(command, args)` 返回 `{ok,result}` 或 `{ok:false,error}`。
命令参数及事件载荷最多 16 KiB。页面首次展示或重载时，可调用宿主声明的读取命令获取当前值。

原生分发使用 `__appAgentSlotEvent(documentID,binding,slot,name,payload)`，
接收命令使用 `slotCommand`（slot、binding、command、args、callID）。SDK 验证当前文档、会话、绑定和能力声明；
宿主独立展示保存页时可以复用 `AppAgentWorkspaceSlotBridge.script`。

布局分别提供系统安全区与实际遮挡。读取 `window.appAgent.workspace.layout` 或监听 `appagent:layout`。
首个布局前为 null。快照包含 version、active、hasSlot、epoch、width、height、insets、inputMode 和 overlays。
会话工作区的 inputMode 为 expanded 或 ball；宿主单独展示已保存的页面时，也可以用 hidden 表示 Agent UI 已隐藏。每个 overlay 有 kind 和 rect（x/y/width/height，H5 视口左上角起算的 CSS 像素）。
旋转、移动或折叠时跟随原生更新；小球只占自己的矩形。SDK 统一使用 viewport-fit=cover 和单位缩放。

模型写的页面只依赖下面这些接口。宿主若要在 AppAgent 之外运行保存下来的页面（例如百度地图的需求体验页），
照这份约定实现同样的命名空间、原生回调和隔离规则；约定改动时升版本号并在 CHANGELOG 里写明，两边一起改。

文档开始时注入：

- `window.appAgent.workspace`：`layout`、`switchView(target)`、`state`、`setState(key, value|null)`、`setTouchRegions(regions)`、`useAutoTouchRegions()`；
  事件 `appagent:layout`（布局变化）、`appagent:state`（模型改了 state）。
- `window.hostApp` 调宿主登记的页面动作（名单由 `workspaceCanPerformPageAction` 决定，不要求用户点击）：
  - `invoke(action, args)`：等宿主返回，Promise 给 `{ok, result|error}`。用于取信息，或要确认宿主真的执行了的动作。
    同一时间一个，12 秒没返回按超时失败（宿主那边可能仍在执行）。
  - `send(action, args)`：单向发出，不等结果，返回是否已发出；宿主执行失败页面不知道。
  - 宿主用 `workspacePageActionHidesWorkspace` 指定需要让出界面的动作（默认为 true，取信息类返回 false）。会话工作区等宿主受理后才收起工作区、键盘和对话面板，保留输入栏。拒绝或等待超时时保留原页，打开页面的按钮应使用 `invoke` 显示失败原因。
- 页面不在前台时：`invoke` 直接返回失败，`send` 直接丢弃。
- `setState` 是纯数据写入，不依赖 active layout：非空 key 最多 256 UTF-8 字节，value 为 string/null；校验后立即发送，
  原生写文档绑定的 Session，不积攒隐藏期间的 pendingState。原生先提交 Session，再同步替换页面 state 并发 `appagent:state`，
  通知不自动回写原生；加载完成同步最新 Session state。已发出的消息不能撤回。
- 原生到页面的回调：`window.__appAgentWorkspaceLayout(layout)`（version、epoch、active、hasSlot、width、height、insets、inputMode、overlays）、
  `window.__appAgentWorkspaceState(state)`、`window.__appAgentInvokeResult(callID, result)`。
- 页面到原生的消息（`webkit.messageHandlers`，带 documentID）：`ready`、`setState`、`setTouchRegions`
  （epoch、revision、viewport、mode、rects、polygons、blocks）、`switchView`（target、callID）、`slotCommand`、`invoke`、`send`、`error`。
- 隔离：每份文档独立的内存 scheme origin、CSP（只允许本 origin 和 inline 脚本样式），非持久化数据存储，
  不加载远程页面和本地文件，不注入宿主的通用 JS 桥。实现见 `AppAgentWorkspaceBridgeScript`、
  `AppAgentWorkspaceSchemeHandler`、`AppAgentWorkspaceUIPolicy`。

## 规则

- **界面只跟当前会话**：渲染器只观察当前会话的数据变化；后台会话的数据变化不碰界面。
- **宿主预检**用 `ui.workspace.hasHostUIBinding(sessionId:)` 判断会话是否仍绑定显示中的 AgentUI。小球和暂时失活的场景均可通过这项检查。宿主同步提交界面时可在同一 MainActor 执行段内使用 `canAffectHostUI(sessionId:)` 检查即时就绪状态。两者均为瞬时判断，跨异步准备的工具用 [SessionUIBoundTool](ToolSafety.md) 保留初始绑定并复核授权。
- **工作区实际可见性**用于页面命令、读取、截图和原生插槽，操作要求当前页面已挂载并处于前台。`workspace` 的数据操作随时写入所属会话。
- **只显示会话的工作区**：不属于任何会话的页面（例如宿主保存的需求页）由宿主自己的页面展示，SDK 不提供借用容器的接口。
- **每个 AgentUI 的每个插槽名一个视图**：第一次显示该插槽时向宿主要一次，哪个会话到前台就 `bind(session:content:state:)`
  给哪个。App 失活时可用 `saveInteractionState()` 回存现场，返回当前已应用的完整 state；页面撤下或换插槽时 `unbind()`，功能关闭或内存告警且没人在用时 `dispose()`。
  原生插槽保留绑定的 Session，回调/解绑写回它，不写回当前前台会话。
- 当前插槽的 content / state 变化也会 bind；字典没变或只改 H5 时不重新绑定。宿主按差异应用，避免重置未变的用户交互。
- 同一会话、同一轮工作区内，只改标题、插槽数据或 H5 state 时复用页面。文件或插槽透明背景变化、切换工作区实例时重新加载。
- 文档替换即失效旧 invoke 占用和回调，新文档不等待旧文档超时；已经发给宿主的动作不会因此取消。

## 测试

```sh
swift test --filter SessionWorkspaceTests   # 落盘、回收站恢复、整次拒绝、chat_panel
python3 Scripts/workspace-h5-tests.py       # H5 内容、触摸策略、scheme、桥脚本（真实 WKWebView）
```

会话容器由 `AppAgentChatPanelGeometryTests` 覆盖；加载中/隐藏状态、实例隔离、交错更新与 invoke 生命周期由 UIKit + 真实 WebKit 的
`WorkspaceSessionBindingTests` 覆盖，过程重绑由 `SessionActivityBindingTests` 覆盖。地图引擎的手势穿透和视觉效果仍需真机联调。
