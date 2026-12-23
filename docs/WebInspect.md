# Web 内省协议（WEB INSPECT PROTOCOL）

> **归属：AppAgent SDK。** 通用的 WebView 内省能力：让 agent 能回答「页面里某元素为何没展示」
> 「为何宽度没铺满」「JS 桥调了为何没反应」，**不绑定任何具体宿主 App**。
>
> 实现现状：`Sources/Core/HostCapability/WebInspectProvider.swift`（协议）、
> `DefaultWebInspectProvider.swift`（WKWebView 通用实现）、`Sources/Core/Tools/WebInspectTool.swift`（工具）。
> 宿主侧容器注册、桥协议和数据保留策略由宿主自己的接入文档定义。

## 1. 目标场景

1. **渲染问题**：「某按钮为何没展示」「某视图宽度为何没铺满」。agent 需要运行时 DOM、computed style、
   盒模型几何与遮挡关系，**而不是原始 HTML 源码**。
2. **桥问题**：「刚调了宿主的 JS 桥，为何没反应」。agent 需要 web 侧输出（console / JS 异常）、
   桥的入出消息，以及**失败原因**，再结合宿主源码推断结论。

3. **网页操作**。按用户目标读取控件、滚动或点击，最后核对页面状态或业务回执。

## 2. 放置原则

能力优先放在 SDK 侧，让第一版**不依赖宿主发版**：

- DOM 查询用**一次性 `evaluateJavaScript`**，跑在独立 `WKContentWorld`；标注期间按需采样几何，
  未调用时不注入探针，不改页面加载路径。
- console / JS 异常采集按需 arming：`console_start` 时才装 `WKUserScript` + message handler，
  进程内环形缓冲，`console_stop` 摘除。
- 默认实现发现当前前台 scene 的 UIKit 树内 WKWebView，不承诺遍历外部 SDK 的脱树预加载池。
  业务容器归属、document-start 级采集仍由宿主补充；SDK 不依赖任何宿主类。

### 原生界面与内嵌网页

宿主注册 `WebInspectTool(provider: DefaultWebInspectProvider.shared, includeScreenContext: true)` 可启用 `screen.web`。默认关闭。SDK 使用本次请求有权加载或已加载的网页工具，在有效的前台会话和绑定场景内按 `targets` 读取规则检查宿主窗口。沿用会话上下文的变化更新机制，旧记录只用于回放。

- 自动摘要只查原生几何。每次最多检查 3000 个视图，最多列出 4 个候选，超出时标记 partial。没有合适候选、权限不足或场景不明时省略。缺省不能证明没有网页。
- 每项包含窗口、位置、裁剪后占窗口面积的比例，或屏外可能的滚动方向。full 和 partial 分别表示容器完整或部分进入视口。遮挡、交互状态和目标身份仍需独立核实。摘要不执行网页脚本，不携带地址、标题或正文。
- `app_ui.ui_hierarchy` 统计挂载的网页容器，遇到 WebView 停止展开内部 UIKit 节点。宿主的自绘文字继续从 `DefaultRuntimeInspectProvider.renderedText` 读取。页面文字查询仍限定在宿主提供的页面根视图。
- 明确查询 `targets` 可查看容器位置、裁剪范围及可用的原生路径。已挂载且被可滚动祖先裁剪的容器，先按实例 ID 读取目标。只读操作不会自动滚动。网页动作先核对节点引用，再按需展示外层容器、滚动网页内容并复核位置。屏外提示不保证滚动能成功，视图复用、页面切换或定位失效时应重新读取。

## 3. `app_web_inspect` 的 op 清单

工具名 `app_web_inspect`，group `host-runtime`。

- `targets`：列当前 scene/scope 内可发现的 WKWebView（UUID、url、title、frame、是否可见、宿主 VC 类名）。
  未传 `webviewId` 时仅选择可见且面积最大的容器，没有可见页面即失败，不回退隐藏页；
  显式 UUID 可只读检查同一前台 scene 内的隐藏页面，不能跨 scope/scene 寻址。
- `dom_summary`：容器、宿主、视口及指定子树的概览。默认用有界扫描识别占据较大可见面积的同类兄弟节点，优先返回一项的图文、链接、角色、节点引用和另一项的文本片段，再给出简短树形目录。路径从文档 body 起算，可按 path 继续下钻。样本不代表全部数据，几何和角色也不能证明点击行为。无明显重复结构时使用原树形摘要。maxNodes 仅控制输出上限。
- `read` 在一个已授权容器内一次执行 1–16 项只读请求。可跳过摘要直接读取。例 `{"op":"read","requests":[{"selector":"article","fields":["path","ref","text"],"limit":3},{"path":"0","fields":["html"]}]}`。按顺序返回各项 total、rows 和局部错误。相同路径和选择器在本批内共用匹配结果，不跨调用缓存。
  - 每项指定 selector 或 path，可组合。fields 支持 text、tag、path、ref、rect、html、attr.NAME 和 style.NAME。只读取指定字段。明确请求属性或源码可能包含敏感内容。
  - 每项默认 10 条，最多 50 条。nextOffset 接 offset，nextRequest 表示尚未执行的请求下标。ref 与路径或选择器共同使用，验证单个命中对象身份。节点替换或导航后重新定位。
  - 长字段单独读取。续读时沿用定位条件与字段，传返回的 offset、ref 和 start=nextStart，内容变化会报告 stale content。整页可用 path=html 配合 fields=["html"]。默认预算 8192 UTF-8 字节，含 JSON 包装。
- `scroll_into_view` 和 `click` 使用同一次 `read` 返回的同一行 `path` 和 `ref`。多页面时沿用 `webviewId`。先根据文字、属性和所属条目匹配对象，重名时缩小读取范围。
  - `scroll_into_view` 滚动至目标可见，成功返回 `{"visible":true}`。可见范围可能被其他视图遮挡。
  - `click` 自动滚动，复核页面、节点、关键属性、禁用状态、几何位置、原生及 DOM 命中。派发前消耗引用。返回 `{"dispatched":true,"outcome":"unverified"}` 后需核对业务结果。若回执丢失，先查状态，避免重复操作。
  - DOM click 无法提供受信任的物理手势。跨源 iframe、封闭的 Shadow DOM、需要真实触摸的控件应使用宿主能力或说明限制。节点变更后重新读取。
- `dom_query`：按 `path` 或 `selector` 定位，返回 attributes、坐标空间说明、盒模型（content/padding/border/margin）、computed 子集、
  `scrollWidth/clientWidth`、祖先链宽度与首个**约束宽度的祖先**——「没铺满」的答案在这里。
- `why_hidden`：一次判完 display / visibility / opacity / 零尺寸 / 祖先裁切 / 视口外 /
  被别的元素盖住（`elementFromPoint` 反查），直接给归因结论。
- `probe`：按屏幕点（view 坐标，自动换算 CSS px）反查节点，把用户说的「这个按钮」对上 path。
- `highlight` / `clear_highlight`：按 `selector` / `path` 在 WKWebView 上方显示或清除原生红框。
  红框完全触摸透传，不插 DOM，不借 `eval` 执行标注。仅用于用户要求的位置指示。每个 WKWebView 同时只有一个选中节点。默认实现 5 秒后移除，执行器切换模型或本轮结束时也会清理本轮标注。
- `page_source`：`document.documentElement.outerHTML`（截断）或 `resources`
  （`performance.getEntriesByType('resource')` + 失败项）。
- `eval` 用于授权诊断。单个表达式直接返回值，语句块需显式 `return`。仅执行一次。无返回值标记为 undefined，Promise 标记为结果未知。
- `console_start` / `console_read` / `console_stop`：`console.log/info/warn/error` + `error` +
  `unhandledrejection`，进程内环形缓冲（默认 500 条），`console_read` 支持 `sinceSeq` / `limit`。

## 4. 关键实现约定（改这块前先读）

- **path 约定**：从 `document.body` 起的子元素下标链（`"0/2/1"`）；`frame` 进入同源 iframe 的 body，
  `shadow` 进入 open shadow root，例如 `1/frame/0`、`2/shadow/0`，可组合嵌套。
  `html` 定位当前文档 documentElement。`dom_summary` 给出边界入口，按 path 钻取；
  `dom_query` / `why_hidden` / `highlight` 同时传 selector/path 时，在 path 指向的根下执行 querySelector，
  仅传 selector 时查顶层 document。跨源或 sandbox opaque-origin iframe、closed/不存在的 shadow root 明确失败；
  平台无法区分 closed 与未创建 shadow root，不伪称已读取。
- **坐标**：节点详情 rect 是所属 document 的 layout viewport CSS px，不是屏幕 pt；
  `probe` 输入是 WKWebView 局部 pt，按 visualViewport 和 content inset 换算。
  iframe 节点红框逐层换算到顶层 visual viewport，再转换为原生 pt；支持轴对齐缩放/平移，
  旋转、斜切、透视 iframe 几何明确拒绝。`why_hidden` 遮挡检查限当前 document/root。
- **独立 world**：`WKContentWorld.world(name: "appagent.inspect")` + `evaluateJavaScript(_:in:in:)`。
  SDK 持有同一 world 实例，使选中节点在后续几何采样间持续有效。
  共享持有 WKContentWorld 实例，保证选中节点在后续几何请求间持续存在；仅复用名称不足以保证全局状态存活。
  页面 JS 看不到探针，探针也不污染页面 `window`；CSP 不拦 WKUserScript / world eval。
- **不改 DOM**：正式结构查询只读；红框使用 WKWebView 的原生 UIView/CAShapeLayer 子视图，
  `isUserInteractionEnabled=false`，不往 DOM 插 overlay。选中的 DOM 引用仅存独立 world，
  不按 selector 反复重选，避免节点替换后悄悄标到另一个节点。
- **标注生命周期**：15Hz、有且仅有一个未完成的几何请求，覆盖滚动、缩放、visualViewport、CSS 布局变化；
  native offset/zoom/layout 已改变的旧采样丢弃，等待新采样，不把旧框贴到新位置。
  WKWebView/window 弱引用；导航、祖先隐藏/透明、离屏、移出窗口、scene/application 失活、
  节点脱离/不可见、清除或取消均移除标注与观察者。回调校验选择 token、几何 revision、窗口与 scope，
  旧请求不能复活已清标注。不替换宿主 navigationDelegate/scrollView delegate，不新建 overlay window。
- **console 代理必须在页面 world**：页面调的是页面 world 的 `console`，所以代理脚本注入 `.pageWorld`，
  保留原函数引用并透传，整体 try/catch；错误采集用 `addEventListener('error'/'unhandledrejection')`，
  **不覆盖 `window.onerror`**（会踩掉页面自己的兜底）。
- **绝不调 `removeAllUserScripts`**：宿主往同一个 `WKUserContentController` 注过自己的脚本（静音、浮层等），
  清掉会破坏宿主行为。只用 `removeScriptMessageHandler(forName:)`。反之宿主清脚本后，
  允许重新 `console_start` 补装。
- 摘要在长卡片中优先保留主图及替代文字、标题、地址和时间标记。识别依据包括标准语义元素、结构化属性、常见类名和明确时刻。线索只影响裁剪顺序，不推断业务含义。
- **输出预算**　`dom_summary` 默认 `maxNodes=120`，实际字节数随路径、标签和文字长度变化。需要细节时按 path 钻取。
  `page_source` 的 HTML 默认限制 65536 UTF-8 字节。
- **op 级安全**：只读 op 为 `.safe`；滚动、标注/清除、console 开关为 `.moderate`；
  `click`、`eval`、未知/缺失 op 为 `.sensitive`（见 §6）。

### 跨组件 identity 与 Provider 签名

WKWebView identity 存 objc associated object：key 必须是全局 selector
`NSSelectorFromString("appagent.webview.identity.v1")` **本身转换的指针**（不是 selector 变量地址），
value 为 `NSUUID().uuidString` 的 NSString。读取到已有值直接复用。主线程访问，registry 仅弱引用，
`targets` 的首字段及工具 `webviewId` 统一使用该 UUID，不再使用 `wN`。其他组件无需依赖 AppAgent，
按同样规则写入/读取即可关联记录；UUID 绑定实例，导航不换 ID。

```swift
@MainActor public static func identity(for webView: WKWebView) -> String

func interact(_ action: WebElementAction, webviewId: String?, path: String, ref: String,
              context: HostInspectionContext) async -> String
func highlight(webviewId: String?, selector: String?, path: String?,
               context: HostInspectionContext) async -> String
func clearHighlight(webviewId: String?, context: HostInspectionContext) async -> String
```

`WebInspectProvider` **所有方法均新增末尾 `context: HostInspectionContext`**（`targets(context:)`）。
现有自定义 provider 未实现 `interact` 时默认拒绝网页操作。宿主使用 op 白名单时需分别配置滚动与点击权限。
自定义 provider 必须迁移签名并落实上下文边界；不提供丢弃 context 的旧协议兜底。
默认 provider 的 context 参数默认 `.init()`，直接无 session 调用仍由宿主承担执行授权责任。

### 宿主读取指定页面

容器清单和 DOM 头部只展示地址预览，长地址省略查询串，较长的 URL 编码 JSON 参数值缩写为 `…`。实际 URL 保留在页面快照中。宿主如需精确展示或传递较长字段，可以使用[本地值引用](Tools.md#local-values-in-tool-results)。

UIKit 宿主可在主线程通过 `DefaultWebInspectProvider.withVisibleTarget(webviewId:context:_:)` 读取指定实例的 `WebInspectTarget` 快照。在同步闭包内读取容器私有标识，跨异步调用只保存快照。找不到目标、页面不可见或超出场景与权限范围时拒绝读取。原始 URL 仅供宿主本机比对，输出前需脱敏。

`domSummary(for:maxNodes:)` 复用隔离环境的 DOM 摘要脚本，读前和读后复核容器、URL、导航历史项和加载状态。宿主若有文档标识，还应比对该标识，防止同一 URL 重新加载后混用证据。读取限时 3 秒，取消或超时后丢弃迟到结果。上次回调结束前，同一 provider 的下一次快照读取返回 `WebInspectError.busy`。

## 5. 桥消息采集

SDK 不再内置抓包工具与存储（原 `app_hook_capture` / `HookCaptureStore` 已删除）。桥入站、出站、
页面 console、导航事件的采集口径、字段、状态码和脱敏规则都属于宿主协议，由宿主自己实现采集与落盘，
再作为宿主工具（建议加入 `debug` 组）交给 agent。`app_web_inspect targets` 返回的 `webviewId`
可作为宿主记录的页面关联键。

一次桥调用的入/出两条记录靠 `callId` 配对，**超时未回包的判定放 agent 侧算**，端上不做定时器。

## 6. 权限与执行边界

工具通过既有 executor 执行 gate、op 授权；内部调用 `HostInspectionAccess.context`，
修改操作再次检查 readOnly/gate。`scope` 默认 host，appagent/all 仍须当前轮的独立读取/修改授权，
`inspectionSceneIdentifier` 约束 scene，缺绑定且多个前台 scene 时拒绝猜测。
任意 `eval` 已提升为 sensitive；只看 DOM、同意原生标注均不等于授权任意 JS 修改。
provider 不负责推断用户意图，宿主 gate 继续按真实用户 turn 决定能力上限。
preflight 与 execute 共用参数校验：错误类型、空 webviewId/selector、非有限数、非整数及溢出直接失败，
不能把非法参数当作省略并落到默认页面。空 path 则明确代表 body。

上线前必须逐条补回（不允许默认继承内部行为）：

1. 任何未来 DOM 写回操作保持 `.sensitive` 或更高，不能复用 safe 读取或 moderate 标注入口。
2. **采集脱敏**：URL query 里的 token/手机号、`input[type=password]`、localStorage 一律不采；
   落盘上限与自动过期沿用宿主抓包框架的过滤/采样。
3. **诊断数据只在显式导出时上传**，不默认外传。
4. **域名与调用者判定由宿主策略提供**（SDK 不内置任何域名规则）：宿主通过自己的 gate
   或 `WebInspectProvider` 实现拒绝非受信页面。

## 7. 验证方式

Core 定向运行 `swift test --filter WebInspectTests`，覆盖分发、数值/类型/目标参数、错误、readOnly、scope 与 gate。
`Tests/UI/WebInspectViewTests.swift` 使用真实 WKWebView 加载内存 HTML，再调用 provider：
UUID 复用/弱引用、DOM attributes/坐标、iframe/shadow 边界、红框尺寸/触摸透传/零 DOM mutation、
滚动/布局、导航、隐藏/离屏和迟到结果隔离。有 scene 时使用 UIWindow；无 scene 的 Catalyst runner
使用 internal 单 UIView 根节点注入，避开 UIApplicationMain 缺失时的窗口构造，不手工初始化 NSApplication。
注入要求明确 binding、弱引用根节点并继续校验归属；生产公开初始化入口仍只使用真实活动 scene。
测试可暂缓交付真实 WebKit 几何结果，固定 clear/cancel/重新选择/归属变更的先后顺序，不伪造几何、不跳过用例。
释放断言与未登记的 WKWebView 对照，允许有限 run-loop 清理时间；另验选中页面移除后的 controller/overlay 释放。
完整 UIKit 构建与测试由主流程统一执行；编译通过不等于运行通过。

操作回归覆盖屏外元素、同源 iframe、开放的 Shadow DOM、遮挡、节点变化与重复使用点击引用。

## 8. AppAgent 侧文件索引

`Sources/Core/HostCapability/WebInspectProvider.swift`、`DefaultWebInspectProvider.swift`、
`Sources/Core/Tools/WebInspectTool.swift`、`Sources/Core/HostCapability/HostToolset.swift`（装配）、
`WebInspectHighlight.swift`（原生标注与生命周期）、`Tests/Core/WebInspectTests.swift`、
`Tests/UI/WebInspectViewTests.swift`。显式工程还需编译 `HostViewGeometry.swift`、`WebInspectHighlight.swift`、`WebElementInteraction.swift`、`WebScript.swift`，测试工程纳入 `WebInspectViewTests.swift`。
