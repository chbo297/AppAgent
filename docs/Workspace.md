# Workspace（会话工作区）

工作区是 AppAgent 自带的一张可复用页面：模型写 H5 文件，AppAgent 负责展示；需要时宿主在 H5 下面垫一块自己的原生视图（插槽视图），
比如地图 App 放一张可拖动的子图区。数据属于会话，一个会话一份；每个 `AgentUI` 持有一个只读的 `ui.workspace: AgentWorkspaceUI`，
按需创建一个容器、一个页面，每个插槽名一个视图，切会话换数据。纯 H5 默认可用，不需要宿主或安装步骤。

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

- **各自显隐**：输入栏收成小球时只有对话面板按收起进度淡出（并退出命中和无障碍树），会话容器本身不动；
  工作区不随小球收起，按会话数据继续显示，直到用户点它左上角的收起按钮（或顶栏开关、`workspace hide`）。
  对话面板走自己的三档，工作区按会话数据显示或隐藏，互不影响。状态的完整定义见下一节。
- 面板跟随输入栏宽度、随键盘上移只作用在对话面板容器上；工作区全屏，不随键盘移动。
- 没有页面时工作区容器隐藏，触摸穿透到宿主窗口。功能关闭时容器从会话容器移除。
- 归属按窗口判定（`HostInspectionUIKit.isAppAgentOwned`），工作区页面和插槽视图都算 AppAgent 的界面，
  `app_ui` 等内省工具不会把它们当成宿主页面。插槽内容由宿主自己注册的工具操作。
- 宿主动作需要露出原生页面时，工作区收到受理回执后收起，并将对话界面收成小球（`workspacePageActionHidesWorkspace`）。

## 会话与界面的状态

会话绑定在对话界面上时，它的对话面板和工作区**同时绑定**在这套界面上，但各自展开 / 收起。下面几个状态彼此独立，
代码里各自如实记录，前台与否由它们推出来，不另存：

| 状态 | 含义 | 记在哪 |
|------|------|--------|
| 会话是否绑定在界面上 | 是这套界面的当前会话。界面暂时隐藏时仍然绑定着 | `AISession.uiBinding != nil` |
| 界面是否显示 | 整套对话界面（含小球）在不在屏幕上；`AgentUI.show/hide` | `uiBinding.isUIVisible`、`AppAgentUIState.isWindowVisible` |
| 对话面板展开 / 收起 | 收起 = 输入栏收成小球；`AgentUI.setShowMode` | `uiBinding.isChatPanelExpanded`、`AppAgentUIState.isInputBarCollapsed` |
| 工作区展开 / 收起 | 会话要显示工作区、有可显示内容、工作区功能开着；收起按钮 / 顶栏开关 / `workspace hide` 改它 | `uiBinding.isWorkspaceExpanded`、`AppAgentUIState.isWorkspaceExpanded` |
| App 是否 active | 系统 active / 非 active | `uiBinding.isApplicationActive` |

推出来的结论（`SessionUIBinding`）：

- 对话面板可见 = 界面显示 ∧ App active ∧ 对话面板展开。
- 工作区可见 = 界面显示 ∧ App active ∧ 工作区展开。**对话面板收成小球不影响工作区。**
- 会话在前台 = 对话面板可见 ∨ 工作区可见。只剩工作区展开、对话面板收成小球也算前台，可以操作当前界面；
  两者都收起、界面隐藏或 App 不 active 都不算。

与数据的关系：

- 这些都是界面状态，只在内存里，不落盘；会话数据（对话、H5、插槽内容）随时照常更新，不看这些状态。
- 对话面板的**档位**（collapsed / half / full，`AISession.chatPanel`）是会话数据，指展开时停在哪一档，和「展开 / 收起」不是一回事。
  工作区「要不要显示」（`SessionWorkspace.isShown`）也是会话数据，工作区展开状态由它和内容、功能开关推出。
- 写入方唯一：`AppAgentViewController.uiBinding` 按实况现算四个状态，绑定、切会话、显隐、收起展开、工作区变化、
  App active 变化时写进当前会话；切走或界面卸载时清掉。工作区 UI 不另存副本，门禁直接读这一份。
  别的界面已绑定该会话时，只有前台界面能接管。

## 安全区

H5 和原生插槽铺满视口。CSS `env(safe-area-inset-*)`、布局快照的 `insets` 和插槽的
`safeAreaDidChange(_:)` 都表示系统边缘。输入栏和小球可移动，页面按需避让它们实际占用的矩形。

## 浏览和返回

- 原生入口 `ui.switchView(to:for:animated:)` 操作当前 UI 绑定的会话，输入栏在小球状态也能调用。目标 `.workspace` 展示当前工作区、将输入栏收成小球；`.chatPanel` 展开输入栏。原来的仅输入栏、半屏或全屏档位保存在 Session。
- 模型用 `workspace(op: switch_view, target: workspace, trigger: button)` 给本轮的成功回复附原生「浏览」按钮。动作随轮次保存，指向该会话当前的内容，内容清空后按钮禁用。`trigger: now` 立即切换到 workspace 或 chatPanel。
- H5 用 `await appAgent.workspace.switchView("workspace" | "chatPanel")` 切换，读取返回值的 ok；失败时 code 为 not_foreground、no_content、unavailable 或 invalid_target。后台会话可以准备内容和回复按钮，不能切换前台屏幕。

## 截图

`screenshot target=workspace` 截当前会话正在前台的工作区：插槽在下、H5（WKWebView 快照）在上、再画收起按钮。
插槽默认按普通视图渲染；内容由 OpenGL / Metal 引擎绘制时，宿主实现 `AppAgentWorkspaceSlotView.snapshotImage()`
返回引擎截图（百度地图子图区返回 `BMMapViewAPI.snapshot`）。`target=screen` 按窗口层级合成整屏。两者都是用户眼前的画面，
不走宿主检查边界、不需要授权、不落盘。`target=app`（默认）截图时若工作区正在前台，结果说明会提示换 target。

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
  注册只存描述，不创建容器、页面、WKWebView 或插槽；真正展示时才调用 `makeWorkspaceSlotView(named:)`。
  换提供方先解绑并释放旧资源，不复用旧提供方的插槽视图。
- `ui.workspace.isEnabled` 默认 true，是整个工作区的 **UI 开关**：false 释放展示资源，true 按当前会话恢复；不删除或阻止 Session 数据读写。
  宿主的 `workspaceIsEnabled()` 默认 true，只控制插槽和页面动作扩展，false 不关闭 SDK 的纯 H5。
- 会话切换、面板状态、UI 隐藏由内部控制器直接送到 `AgentWorkspaceUI`，宿主不转发。
  `ui.hide()` 隐藏整套 UI（含小球），不改 `session.workspace`；隐藏时改会话或 ShowMode 不会自动唤起界面。
- UIKit 下 Core 默认注册纯 H5 `workspace` 工具；配置宿主后 SDK 按 agent 更新不可变插槽描述，不把宿主配置写入共享 `ToolCentral.default`。
  `slots` 为空时只有 H5 层，显式工具禁用与策略过滤仍生效。

## 工具 `workspace`

只改执行它的会话自己的数据，后台会话也能改；界面只跟随当前会话，后台改动在切到该会话时才显示。

- `read`（可带 `path` 读全文）/ `write`（`files`、`title`、`replace_all`）/ `edit`（`path`、`old`、`new`，old 必须恰好出现一次）
  / `delete`（`paths`）/ `set_state`（`state: {key: string|null}`）/ `clear`。
- `show` / `hide` 配 `target`：不传是整个工作区（各层设置保留）；`h5` 是 H5 层；插槽名是该插槽，显示一个插槽会隐藏其他插槽。
  H5 层隐藏且没有显示中的插槽时视为没有内容：页面不挂出来，顶栏也不出开关。
- 返回概览和 `live`（触摸模式、加载失败、页面脚本错误），模型据此修页面。

## 页面 JS 约定（v3）

v3 将系统安全区与实际遮挡分开。读取 `window.appAgent.workspace.layout` 或监听 `appagent:layout`。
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
  - 宿主用 `workspacePageActionHidesWorkspace` 指定需要让出界面的动作（默认为 true，取信息类返回 false）。会话工作区等宿主受理后才收起页面并将输入栏收成小球。拒绝或等待超时时保留原页，打开页面的按钮应使用 `invoke` 显示失败原因。
- 页面不在前台时：`invoke` 直接返回失败，`send` 直接丢弃。
- `setState` 是纯数据写入，不依赖 active layout：非空 key 最多 256 UTF-8 字节，value 为 string/null；校验后立即发送，
  原生写文档绑定的 Session，不积攒隐藏期间的 pendingState。原生先提交 Session，再同步替换页面 state 并发 `appagent:state`，
  通知不自动回写原生；加载完成同步最新 Session state。已发出的消息不能撤回。
- 原生到页面的回调：`window.__appAgentWorkspaceLayout(layout)`（version、epoch、active、hasSlot、width、height、insets、inputMode、overlays）、
  `window.__appAgentWorkspaceState(state)`、`window.__appAgentInvokeResult(callID, result)`。
- 页面到原生的消息（`webkit.messageHandlers`，带 documentID）：`ready`、`setState`、`setTouchRegions`
  （epoch、revision、viewport、mode、rects、polygons、blocks）、`switchView`（target、callID）、`invoke`、`send`、`error`。
- 隔离：每份文档独立的内存 scheme origin、CSP（只允许本 origin 和 inline 脚本样式），非持久化数据存储，
  不加载远程页面和本地文件，不注入宿主的通用 JS 桥。实现见 `AppAgentWorkspaceBridgeScript`、
  `AppAgentWorkspaceSchemeHandler`、`AppAgentWorkspaceUIPolicy`。

## 规则

- **界面只跟当前会话**：渲染器只观察当前会话的数据变化；后台会话的数据变化不碰界面。
- **门禁**：`ui.workspace.canAffectHostUI(sessionId:)`——所属 `AgentUI` 是显示中的前台 UI，该会话是它的当前会话，
  且会话在前台（见「会话与界面的状态」：对话面板可见，或工作区可见且页面已挂上）。
  插槽视图写操作和宿主改界面的工具都用这条；`workspace` 的数据操作只写所属会话，视图切换由 SDK 直接作用于绑定的界面。
- **只显示会话的工作区**：不属于任何会话的页面（例如宿主保存的需求页）由宿主自己的页面展示，SDK 不提供借用容器的接口。
- **每个 AgentUI 的每个插槽名一个视图**：第一次显示该插槽时向宿主要一次，哪个会话到前台就 `bind(session:content:state:)`
  给哪个，离开前台或换成别的插槽时 `unbind()`，功能关闭或内存告警且没人在用时 `dispose()`。
  原生插槽保留绑定的 Session，回调/解绑写回它，不写回当前前台会话。
- 当前插槽的 content / state 变化也会 bind；字典没变或只改 H5 时不重新绑定。宿主按差异应用，避免重置未变的用户交互。
- 只改插槽字典或 H5 state 不重载页面，改文件才重载 WebView。
- 文档替换即失效旧 invoke 占用和回调，新文档不等待旧文档超时；已经发给宿主的动作不会因此取消。

## 测试

```sh
swift test --filter SessionWorkspaceTests   # 落盘、回收站恢复、整次拒绝、chat_panel
python3 Scripts/workspace-h5-tests.py       # H5 内容、触摸策略、scheme、桥脚本（真实 WKWebView）
```

会话容器由 `AppAgentChatPanelGeometryTests` 覆盖；加载中/隐藏状态、实例隔离、交错更新与 invoke 生命周期由 UIKit + 真实 WebKit 的
`WorkspaceSessionBindingTests` 覆盖，过程重绑由 `SessionActivityBindingTests` 覆盖。地图引擎的手势穿透和视觉效果仍需真机联调。
