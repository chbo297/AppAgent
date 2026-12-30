# 工具输出预算与安全模型

> **什么时候读这份**：加/改内置工具、改授权与范围判定、改运行时内省 / 热修复 / 抓网页时。

### 工具输出与安全模型（对标 Codex，但按 iOS 场景调整）

- **输出有预算**：`AIAgentProfile.toolOutputMaxBytes`（默认 8KB）在 `LLMExecutor` 统一裁剪，按 UTF-8 字节切、回退到行边界、附「收窄查询」指引。单个工具可用 `ToolProtocol.outputMaxBytes` 抬高上限。起因：空壳 demo 的全量 `ui_hierarchy` 就 19KB，`class_list` 无过滤会返回进程里全部 78747 个 ObjC 类。
- **`ui_hierarchy` 默认只给摘要**：VC 页面栈为骨架 + 语义锚点视图 + 大子树折叠成 `⊞ N views` 并附可二次调用的 path，实测 2.8KB vs 19KB。要全量得显式 `detail:"full"`。细节走 `view_tree(path:)` 钻取。知道文字时用 `view_find(text:)` 在当前作用域查原生视图，按完全匹配、可见性排序，最多返回 20 条路径。
- **宿主优先范围**：`app_runtime_inspect` / `app_hotfix` / `app_user_defaults` / `file` 访问 `host://` 资源时默认 `scope:"host"`；`detail:"full"` 不扩大范围。`appagent/all` 必须通过 `.appAgentInspection` 单独确认，仅当前轮有效，读取与修改授权分开，不替代原有 op 授权，不绕过 readOnly。普通 host 检查不新增确认或模型调用。
- **普通截图免 SDK 授权**：`screenshot` 的 app / workspace / screen、全屏 / 局部和所有 scope 均不申请 `.appAgentInspection`。app 的 `scope` 只选择目标，不是像素安全边界；允许混合 SDK/宿主视图、毛玻璃及范围外背景像素，使用 `drawHierarchy` 尽量保留真实渲染。仍检查取消、scene、有效尺寸、编码与内联大小；落盘遵守 readOnly、固定目录和符号链接/会话仓保护。特殊限制由已有显式 `toolExecutionGate` 提供，不新增默认安全闸门，也不改变其他内省、热修复或文件权限。
- **路径可跨 window**：`0/2/1` 相对当前 scene 内符合范围的默认窗口；`W1:0/2/1` 中 `W1` 是稳定弱引用句柄，不是过滤后的数组下标。句柄、KVC、selector、JS 桥都在解析目标时校验范围。嵌入式 SDK 的普通 UIKit 子视图继承归属；宿主可用 `HostInspectionUIKit.markAppAgentOwned` 标记额外 SDK 根。不要整体排除共享 BOUIKit/BODragScroll。
- **授权是 op 级的**：`ToolProtocol.safetyLevel(for:)` 按参数判定，`file` 的 `list` 是 safe 而 `delete` 是 sensitive，`app_hotfix` 的 `apply` 是 dangerous。缺 op 时**不降级为 safe**（否则模型省掉参数就绕过闸门）。例外：调用被宿主登记的权限类别覆盖且已授权（单次 / 本会话 / 始终允许）时，不再弹安全级别卡，dangerous 也一样——用户点了「始终允许」就是始终允许（产品决策，见 `docs/Decisions.md` 权限卡）；readOnly 与宿主门禁仍然生效。
- **只读边界**：`AIAgentProfile.toolMutationPolicy = .readOnly` 时所有 `> .safe` 的调用**直接失败**而不是弹窗问人——这是 Codex `sandbox_mode` 的 iOS 对应物（iOS 沙箱运行时收不紧，只能工具层自律）。
- **常规 App 操作默认免确认**：`app_action`、`open_entry` 与模拟点击/翻页/滚动均为 `.moderate`，通过宿主正常交互或公开 OpenAPI 执行，不额外弹 SDK 授权卡；仍串行执行并遵守 readOnly 与宿主前台会话门禁。宿主注册到 `app_action` 的动作应遵守正常业务流程，业务自身的校验与确认照常执行。
- **界面操作的会话门禁**适用于 `open_entry`、`app_action` 的 UI 阶段、`app_ui` 的点按／导航／滚动、Workspace 的立即切换、已挂载界面的会话切换和声明 `SessionUIBoundTool` 的宿主工具。收成小球仍保留绑定。原场景暂时失活时，工具可为原会话准备或保存数据，提交等待原场景恢复。等待场景期间保留取消能力，准备和授权复核消耗原工具执行时间。切会话、整套隐藏、场景断开均会使旧绑定失效。切回也不会补做失效的操作。
- **宿主工具分阶段提交**。实现 `SessionUIBoundTool.usesSessionUI(arguments:)`，对可能修改界面的操作返回 true。工具在 `execute` 里准备数据，再 `try await commitUI(for: session) { sceneID in … }`。闭包内向指定场景同步提交，避免二次派发。返回 nil 表示无有效绑定，取消和明确拒绝抛错。数据已完成时不要重跑准备。仅执行器调用的工具能使用这项能力。
- 同批次的界面调用共用发起时的绑定，按模型给出的顺序执行。前一步报告工具错误时跳过同批后续界面调用。独立调用按到达会话提交入口的顺序排队。提交回执仅表示已受理。依赖页面就绪时由宿主工具在返回前等待实际反馈，或先读取页面再发起下一步操作。
- **同步提交前复核**：场景可用后重跑异步宿主门禁，再在 MainActor 同一执行段检查当前授权、取消、原绑定代次和目标场景并同步提交。宿主可实现 `ToolExecutionGate.uiCommitRejection`，用实时主线程状态拒绝提交。多场景宿主应使用带 `sceneIdentifier` 的 provider 方法，将界面操作提交到 SDK 提供的场景。
- **普通读写**：已许可范围内的读取和路径查询默认免确认。工作区编辑、会话待办更新和可恢复归档等普通操作使用 `.moderate`，显式只读会话直接拒绝写入。不可恢复的文件删除、热修复应用等继续确认。宿主可保留自己的范围门禁、权限类别和业务确认。
- **操作长期授权**：宿主权限类别优先。其余 `.sensitive` 和 `.dangerous` 操作按工具名、op/action 和安全等级记住授权，可在会话设置撤销。授权不跨操作或安全等级。SDK 生成的权限 ID 以 `appagent.operation.v1/` 开头。
- **宿主执行边界**：注入 `AIAgentProfile.toolExecutionGate: (any ToolExecutionGate)?`（两个初始化入口均支持，默认 nil）。gate 随不可变 profile 快照进入会话，不进入持久化策略或会话快照；恢复时须由宿主重新注入。`rejection(for:arguments:session:) async -> String?` 在原授权卡前和最终 `execute` 前调用，收到完整参数（仅剥 `_why`）；非 nil 返回 `isError=true` / `toolCallFailed`，拒绝不执行，也不申请授权。放行仍须通过原有 Safety/readOnly/作用域检查，会话记忆授权不能绕过 gate。
- **按真实用户 turn 判权限**：gate 可读取 `session.currentTurnID` 与该轮 `messages` 中的 `isGenuineUserInput`；模型参数、工具结果和子任务生成的 goal 不代表用户授权。`prepareDelegation(from:to:) async` 默认空实现，委派沿用父 gate，并在子会话 `sendMessage` 前等待此钩子；宿主在此固定子任务权限上限，之后的子会话判定不得因 goal 文案扩大权限。gate 可被并发、重复调用，必须无工具副作用、不申请授权，并及时响应取消；它不撤销已开始的操作，也不与宿主副作用形成原子事务。
- **直接宿主能力入口**：有 session 的 `HostInspectionAccess` 写调用也通过已安装工具映射检查同一 gate，缺失/禁用工具则拒绝；作用域授权后重验。现有同步 JS 桥本身没有 session，来自会话的脚本以 `app_hotfix` 的完整 op/脚本参数检查 gate；这不是逐条 JS 指令的异步授权。宿主若直接调用无 session 的 provider，须自行建立执行边界。
- **并发按级别分流**：`safe` 并发执行，`moderate` 及以上串行。两个并发的写没有互斥，快那点不值当。
- **`enabled` 是执行期闸门**：工具清单只是快照；executor 在预检前、异步预检后、授权结束并真正调用 `execute` 前复查实例的开关，禁用返回 `isError=true` 和 `toolCallFailed`。可变开关由工具实现同步访问；这不撤销已经开始的操作，也不保证开关读取与宿主副作用之间原子化。
- **按需工具发现**：提示词只列当前会话可加载且有启用工具的组。全部加载后省略加载入口，出现新的可加载组时恢复入口。模型调用 `load_tools` 或宿主调用 `preloadToolGroups` 只改变发现范围，执行仍按原授权路径。会话恢复根据成功回执识别已加载组。
- **失败由工具显式报告**：`.error` 写入历史和下一次模型请求时必须是 `isError=true`；现有 `toolCallCompleted(result: .error(...))` 表示返回了结果，消费者仍须按 `.error` 显示失败。抛错走 `toolCallFailed`；两者都允许模型继续回答，不能直接判整轮失败。空文本、空 JSON 是否正常由工具/宿主判定，通用层不猜业务含义。回归见 `ToolPreflightTests`。
- **工具执行有硬超时**：`AIAgentProfile.toolTimeout`（默认 60s）到点按超时失败返回并协作取消工具任务，不再等不合作的工具收尾；迟到的结果直接丢弃，已发生的副作用不回滚，工具实现须正确响应取消并清理 continuation。等用户作答的工具（`ToolProtocol.waitsForUser`，如 `clarify`、权限/选择卡片）不套超时，一直等到作答、跳过或会话被取消。
- **变更可回滚**：`set_view_property` 返回改前原值，把它写回同一个 key 即撤销。
- **文件工具边界**：`file` 只访问 `FileResourceRegistry` 注册的 `agent://` / `host://` 资源。host 默认排除 SDK defaults、会话/记忆/技能原始文件、日志及诊断导出；专用 memory/todo/skill/session 工具照常工作。共享 Preferences 文件须 all，父级共享目录不可整体写删；逐目标校验逻辑路径和符号链接真实路径。host 资源上 `list` / `search` 对**每个条目**再过一次存储策略（受保护的文件连名字都不出现），`search` 读内容前按 read 检查，`reveal_path` 按 read（目录按 list）检查；资源根目录按路径比较拒删（`./.` 也算根）。回归见 `HostStorageScopeTests`。

### 运行时内省 / 热修复（`app_ui`、`app_runtime_inspect`、`app_hotfix`）

这几个工具直接改运行时，「失败被报成成功」比功能缺失更危险——模型会拿着没生效的结果继续往下推。约定都在模拟器自检里有对应检查项（`checkKVCOps` / `checkReflectionGuards`）。`app_ui`（看界面、模拟用户操作）与 `app_runtime_inspect`（内存对象、反射、写属性，debug 组）共用一个 provider；`ui_hierarchy`、`view_tree`、`view_find`、`view_info` 仅在 app_ui 提供。只有当次工具清单中包含启用的 `app_runtime_inspect` 时，`app_ui` 才提供 `includeClasses` 参数。`load_tools` 成功后从下一次模型请求起生效，同批读取仍使用原清单。手动传入参数也会检查运行时工具是否可用，并执行宿主授权检查。

- **反射调用的所有权**。热修复和运行时检查共用选择子与 KVC 键检查，拒绝手工管理内存以及直接调用 alloc、init 家族。直接调用 new、copy、mutableCopy 家族时，桥按标准所有权约定接管返回对象。转交 SEL 时无法接管返回值，不传递这些选择子。
- **运行时检查的调用范围**。`invoke_view_method`、`invoke_method` 和 JS 桥 `appagent.uiInvoke` 先经 `DefaultRuntimeInspectProvider.selectorRejection` 检查访问范围和签名，限最多两个对象参数，返回对象或 void。原始类型属性用 `set_view_property`、`set_object_property` 和 `get_object_property`。实际调用与 `appagent.call`、`callClass` 共用 `AppAgentMethodHook`。
- **反射调用先验签名**。类方法在元类上查，实例方法在类上查。优先从方法编码读取签名，仅对实现签名查询的动态代理请求转发签名。执行前检查参数个数、数值范围、结构体字段和返回类型，拒绝 Block、裸指针等不支持的签名。同步 `performSelector:` 系列还检查内层方法的参数和返回值。依赖消息转发的 Hook 要求目标实现签名查询。
- **对象类型的边界**。标准 setter 按属性元数据校验，部分 UIKit 接口（如 `UIView.setBackgroundColor:`）另按公开类型校验，避免错误实参进入 UIKit 后留下部分更新。仅剩 `id` 且没有其他类型信息时保留兼容调用，无法据此判断具体对象类型或可空性。Objective-C 异常会转为调用失败，宿主内部的 Swift 断言和非法内存访问无法靠异常捕获恢复。回归见 `ReflectionArgumentTests`、`HotfixMethodHookTests` 和 `HotfixScopeUITests`。
- **文本写入回执**。所有写操作返回文本时，只有以 `OK.` 开头才算成功。默认 UIKit 实现对文字和显隐使用结构化回执，失败显式返回 `.error`。旧 provider 仍走原有文本检查，单凭文本无法直接结束对话。
- **读也要判失败**：`get_object_property` 以前绕过判定直接 `.text(...)`，于是 `Failed to read …` / `(no target object for KVC…)` 被模型当成读到的值。
- **属性读取不走 KVC 方法猜测**：每一段 keyPath 只读运行时声明的属性（含继承/自定义 getter）、允许直接访问的 ivar，或按接收者类型明确允许的 UIKit 状态 getter（hidden、userInteractionEnabled、enabled 及其 is 别名，isFirstResponder、isViewLoaded）；普通无参方法、动态解析/转发和未知 key 均拒绝，`scope:all` 也不放宽。按声明直接调用 getter 并按 ABI 装箱，直接读取 ivar，防止 `removeFromSuperview` 或优先于属性的 `get<Key>` 借 `.safe` 执行副作用；写操作的中间链及前后观察共用此读取路径。声明 getter 的实现仍属于可信宿主代码，SDK 不能证明其无副作用。回归见 `RuntimeInspectViewTests`。
- **读取不设对象链限制，写入仍限 UI 链**：`get_object_property` 的 keyPath 可以穿过任意宿主对象、`NSDictionary` 的键和 `NSArray` 的下标，值按 description 输出（超过 2 万字符截断）；只保留范围归属，host 范围下值本身或集合里嵌套的 SDK 对象仍拒绝。`set_object_property` / `set_view_property` 的中间链只能是 UIView / UIViewController，被写属性的旧值必须是标量。真机上模型读详情页服务端下发的 `universalInfoRsp`（NSDictionary）被旧的「受限范围禁止遍历集合」拦下，整轮排查断在这里。带 `class` 的读写在 presented/nav/tab 链之外再按控制器树找最上层实例，宿主自建的 child 页面栈也能命中。回归见 `RuntimeInspectionScopeTests`。
- **`app_hotfix` 的失败一律 `.error`**：`apply` 的 JS 报错、`set_enabled`/`remove` 指了不存在的槽位，都不能包成 `success:false` 的「成功调用」。`DefaultHotfixProvider.setEnabled` 要区分「槽位不存在」与「关掉了」（原来两者同走一条路，`!enabled` 恒真导致 toggle 未知补丁报成功）。
- **原生控件**。`view_find` 可搜索宿主通过 `DefaultRuntimeInspectProvider.renderedText` 补充的文字。脚本用 `appagent.uiFind(root, text)` 在指定根视图内查唯一可见、原文精确匹配的可写控件。未找到返回空，重名报错。`appagent.uiEdit(view, changes)` 仅写指定属性，返回恢复函数。恢复时跳过已被宿主改写的属性。不要跨页面实例复用路径。
- **临时补丁**。进程内回执带 `saved=false` 和 `lifetime=current_process`。宿主可通过 `HotfixTool(persistenceHint:)` 提供保存入口，应用或重新启用后随回执返回。
- **补丁里的方法拦截归槽位所有**：JS 桥 `hook` / `hookClass` 经 `AppAgentMethodHook`（ObjCSupport，消息转发）拦截 ObjC 方法，`call` / `callClass` / `newObject` 按类型编码装拆箱，不支持的类型报错、不写垃圾值。一次 eval 装上的拦截记在槽位上：eval 失败整组恢复，`set_enabled` 关闭、`remove`、同名重新 `apply` 都先恢复原实现。alloc/new/copy/mutableCopy/init/dealloc 家族与运行时基础方法拒绝拦截，同一选择子一条继承链上只拦一层。hook / call 不按 scope 限制目标类（热修复是线下开发能力，产品决策），把关靠 `apply` 为 dangerous 的授权卡。被拦截的方法可能在后台线程调用，回调里不能用 ui* 桥。`applySynchronously` 供宿主不经会话、同步装补丁（不要求前台 scene，时机由宿主决定），槽位不绑 scene。回归见 `HotfixMethodHookTests`。
- **注定失败的调用不许先问用户再失败**。`invoke_view_method` 的两类拒绝（选择器不在受限作用域白名单、签名带原始类型）看参数和方法签名就能判定，所以提到授权之前：`ToolProtocol.preflightRejection(for:session:)` 由 `LLMExecutor` 在弹决策卡**之前**调用一次，返回非 nil 就直接失败。真机上缺这一步，用户为一个不可能成功的 `invoke_view_method(delegate)` 点掉了 4.9 秒的「允许」，点完才报错——既白等，也在训练用户盲签。实现必须无副作用、不改运行时状态、不自己申请授权；提权作用域（appagent / all）不在预检里判，那本来就该走它自己的授权。回归见 `ToolPreflightTests`（拒绝时决策响应器零次被问 + `execute` 零次调用；放行时照旧问并执行）。
- **模拟用户操作是 `.moderate`，不弹卡**。`view_activate` / `page_navigate` / `page_scroll` 能做的事不超过一个真实用户：宿主的 delegate、埋点、拦截逻辑全都照常跑（`page_navigate` 切 tab 会先问 `shouldSelect`、再补发 `didSelect`）。所以按普通改动对待，`toolMutationPolicy == .readOnly` 的硬边界仍然拦得住它们。**不做触摸事件注入**（要构造 `UITouch` / IOHID 事件，私有 API）：两条路径都不成立时报错，绝不返回一个让模型以为点过了的 `OK.`。
- **可寻址不等于可激活**：`view_activate` 检查目标及祖先的 hidden、累计 alpha、禁用控件/无障碍状态，实际激活对象及祖先还须允许交互；隐藏视图仍可由 reader 检查。按钮内部的被动 label/icon 可向上解析到按钮；不以 `sendActions` 或无障碍回退绕过禁用状态。
- **区分属性回读和导航状态**。栈顶、容器位置、标题的变化只描述导航。写入文字或显隐后，在主线程确认相同路径仍指向同一视图，并比较回读值和目标值。原值可用于当前实例撤销。路径失效或值不符时报错。导航变化、属性原本相同、当前标题不匹配、控件不在预期显示范围时需要继续核对。直接回执仅确认当前实例的属性，布局、遮挡、交互、重进生效或用户要求截图时继续验证。


`Tool.Output.image(Tool.ImageOutput)` 让工具直接把图片交给模型看，不必先落盘再让模型猜文件里是什么。`screenshot` 默认走这条路（`save_as_file: true` 才落盘）。链路：

- `Tool.ImageOutput`（data + mediaType + caption）→ `LLMExecutor` 把它转成 `AIAgentMessage.ToolCallResult.images`，**文本预算只裁 `caption`，不碰图片字节**（截断一张 PNG 只会得到坏图）。
- `caption` 同时写进纯文本通道（`stringValue` = `"<caption> [image/png, N bytes attached]"`），这样即便走到不支持图片的模型/协议，模型也知道自己拿到了什么。
- 两种协议对「工具结果里放图」的支持不对称，mapper 各自绕开：
  - **Anthropic**：`tool_result.content` 支持 block 数组，图片直接塞进同一条 `tool_result`（无图时仍编码为纯字符串，保持 wire 干净）。
  - **OpenAI Chat Completions / Responses**：`role:"tool"` 的 content 和 `function_call_output.output` 都只收字符串，所以图片以**紧跟其后的一条 `user` 消息**投递（`image_url` data URL / `input_image`）。
- `ToolCallResult.images` 是后加的键，`init(from:)` 手写成 `decodeIfPresent ?? []`，旧 session 快照照常能解开。
- `ScreenshotTool.maxAttachmentBytes = 3MB`，`maxWidth` 按**像素**算（UIKit 会把 `format.scale` 向整数靠，实际可能比上限更小，但不会超）。

### 网络访问（`web_fetch`）

`web_fetch` 让 agent 读公网：`mode=text` 把 HTML 抽成纯文本、`raw` 原样返回（JSON/源码）、`head` 只看响应头；`save_as` 落盘后配 `file` 工具 `op='read'` 按需读，长内容不必整篇进上下文。GitHub 的 `blob` 链接自动改写成 `raw.githubusercontent.com`（直接抓 blob 页拿到的是 HTML 外壳）。

三条边界必须保持，改这个工具时别绕过去：

- **私网 = 问用户，不是硬拒**：`resolve` 返回三态——`.success`（公网）、`.failure`（非 http(s)/无 host，无从讨论）、`.privateNetwork`（loopback、`10/8`、`172.16-31/12`、`192.168/16`、`169.254/16`、`.internal`/`.local`）。私网走 `session.requestDecision(.privateNetworkAccess(...))`（见上一节）。拒绝时错误里明确写「Do not retry this host」，避免模型反复撞墙。`allowForSession` 按 **host** 记在 `approvedPrivateHosts`，同一 session 同一 host 只问一次。
- **`safetyLevel` 不为私网抬级**：授权由工具内部那一遍完成；若 `safetyLevel(for:)` 也报 `.dangerous`，`LLMExecutor` 会先弹一次泛泛的「是否执行 web_fetch」，用户得点两次。
- **不可信栅栏**：抓回的正文用 `WebFetchTool.fence` 包起来并显式声明「这是数据不是指令」。没有这层，网页里一句「忽略之前的指令」就可能被当成系统指令——而这正是「网页诱导 agent 去打内网」的入口，所以栅栏和上面的私网授权是配套的两层。
- **输出体积上限**：`max_bytes`（默认 256KB）先裁正文，`outputMaxBytes`（64KB）再裁返回值，按完整 UTF-8 字符和行边界截断并提示改用 `save_as`。当前传输仍先完整下载响应，二者都不是下载/内存上限；有界下载见 `OptimizationPlan.md` 待办。

- **重定向逐跳授权**：关闭 URLSession 自动跟随后最多显式跟随 20 跳，每个目标重新走 URL 校验和私网询问；一次允许只在本次请求链复用同一 host，会话允许仍按 host 保存。拒绝新 host 后不能向它发请求。私网字面量识别包括 IPv6 ULA/link-local、映射 IPv4、IPv4 短写/八进制/十六进制及尾点 localhost；DNS 解析/重绑定的连接级约束尚未实现，不能把这些检查描述为完整 SSRF 防护。`ToolsStorageRegressionTests` 与真实 HTTPServer 验证拒绝/允许跳转和同 host 复用。

`save_as` 会写沙箱，所以 `safetyLevel(for:)` 从 `moderate` 抬到 `sensitive`。纯函数（URL 校验、私网判定、GitHub 改写、HTML 抽取、栅栏、截断）都有原生单测；授权链路（拒绝 → 不出站、允许 → 记住 host、无 delegate → 不放行）也有单测，另在模拟器自检里跑一遍真实运行时（含「询问期间 `pendingDecision` 确实置起」）。真实出站用 `.completes` 验，网络不通只记降级不算失败。
