# AppAgent SDK

iOS/macOS AIAgent SDK，为应用提供嵌入式 AI AIAgent 能力。Core 零第三方依赖；完整 UIKit UI 支持 iOS 15+ / Mac Catalyst 15+，原生 macOS 12+ 提供 Core；iOS/Catalyst ChatPanel 使用 BODragScroll。

> **命名约定（长期生效）**：本工程 **AppAgent 即「app agent」**。任何文档/对话/代码注释中提到「app agent」都指本工程。
> **边界（长期生效）**：AppAgent 只做**通用机制与协议**。任何业务/领域能力（某个 App 的后台服务客户端、
> 地图能力、业务面板等）都由**宿主**实现并经 `ToolCentral.register(_:)` / `ModelProviderCentral.register`
> / `DecisionResponderCentral` / Skills 注册进来；AppAgent 不感知、不引用、不依赖具体宿主。
> `Sources/Core/HostCapability/` 放的是宿主能力的**协议 + 默认实现 + 装配**（运行时内省 / 热修复 / 网页内省），
> 通用；`Sources/Core/Model/EndpointProviderFactory.swift` 按端点参数造 Provider，也不绑定任何宿主配置类型。

- 项目自定义文件名、类型、方法、属性和变量名避免使用 `Presentation`（含小写及复合命名），以免和 UIKit 转场、Core Animation 等系统接口混淆。按职责选用 `DisplayState`、`Layout`、`Menu`、`Content`、`Snapshot` 等具体名称。系统 API、协议要求的签名和已有外部数据字段保持原名。
- Swift 文件仅扩展已有类型时，优先用 `类型名+职责.swift`。界面操作按实际行为用 `present`、`show`、`open` 或 `dismiss`。仅在确实负责启动时使用 `Launcher`，仅在独立协调多个对象或流程时使用 `Coordinator`。

## 通用设计与宿主扩展

跨宿主适用的行为由 SDK 定义。尊重用户指定的格式。只要可用视图能更直观地表达结果，即使是单项结果也优先可视化，具体契约见 `docs/Workspace.md`。
评审新增规则时，先判断换一个宿主是否仍然成立。只有依赖该宿主的数据语义、原生能力或产品流程，且影响结果正确性或可用性时，才由宿主补充，范围限定在该依赖上。
个案优先用于回归验收；可复用的失败模式归纳为通用规则。

## 开发与同步

日常开发和修复直接在 GitHub 主库完成，再将同一提交的源码、测试和文档同步到发布镜像。镜像中发现的改进先合入主库。校验同步结果时，单独保留发布渠道所需的打包清单和依赖配置。

二进制组件只通过发布镜像的构建流水线打包和发布。本机用于开发和验证，禁止从本机直接发包。发布前核对流水线与宿主归档使用的 Xcode 和 iOS SDK 版本，发布后检查产物对应的提交和实际 SDK，并用宿主流水线归档验证。

## 构建 & 测试

```bash
swift build
swift test        # 原生 macOS Core（数量随开发变化，以实际输出为准）
xcodebuild -project Examples/iOS/AppAgentDemo.xcodeproj -scheme AppAgentDemo -configuration Debug -destination 'generic/platform=macOS,variant=Mac Catalyst' CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme AppAgent -configuration Debug -destination 'platform=macOS,variant=Mac Catalyst,name=My Mac' test  # Core + UIKit 全量
Scripts/simulator-selfcheck.sh   # iOS 模拟器上把全部工具跑一遍（见 docs/Diagnostics.md）
```

Demo App 在 `Examples/iOS/AppAgentDemo.xcodeproj`，支持 iOS 和 Mac Catalyst；需要先复制 `Resources/config.json.example` 为 `Resources/config.json` 并填入配置。

## 架构概览

```
AIAgent.default  每进程一个 Agent，固定名称为 main；宿主在准备首个会话前配置它，读取引用不触发配置
AIAgentCentral   SDK 内部保留多 Agent 注册、创建、查找、删除能力；宿主当前只使用 AIAgent.default

AIAgent (facade)
  ├── AIAgentProfile         promptBuilders(核心)、identity、memory 配置、工具开关
  ├── modelPolicy: ModelPolicy?  "providerName/modelId" 格式，primary + fallbacks
  ├── toolCentral          ToolCentral (.default 或注入)
  ├── providerCentral      ModelProviderCentral (.default 或注入)
  ├── hostProfile          HostAppProfile（固定 App 定义）
  ├── context              AIAgentContext（共享运行时输入，不是进程单例）
  ├── memoryStore          MemoryStore (长期 + 热记忆)
  ├── sessionManager       AISessionManager → [AISession]；恢复 / 有效实例校验
  ├── prepareInitialSession()  最后选中有效 → 最近有效 → 首会话（Core 准备）
  └── skillsManager        SkillsManager (技能发现与生命周期)

AISession (单次对话)
  ├── provider: ModelProvider?  创建时 resolve 的 provider 实例
  ├── modelId: String?         创建时 resolve 的 model id
  ├── agentMask: AIAgentMask?  配置快照 + 弱引用来源 AIAgent（agentMask.agent）
  ├── messages: [AIAgentMessage]
  ├── context              AISessionContext（会话补充、独立汇报器与默认 Context 引用）
  ├── installedTools       从 toolCentral 创建的 per-session 工具实例
  ├── uiState              SessionUIState (流式文本、错误状态，UI 层通过 onChange 观察)
  ├── workspace            SessionWorkspace（持久数据，不依赖 UI）
  └── sendMessage(text) → AsyncStream<AIAgentEvent>
        └── LLMExecutor (provider ↔ tool 循环)
              ├── 组装 system prompt + tools
              ├── provider.streamCompletion(modelId:)
              ├── 工具执行 (检查 safetyLevel + delegate 授权)
              └── 循环直到 endTurn 或 maxIterations

AgentUI (@MainActor，UIKit 公开入口，start 返回隐藏)
  ├── agent / session      只读绑定；try setSession 校验同 Agent 的精确 active 顶层实例
  ├── show / hide          整套 UI 含小球；setDisplayState 不自动唤起隐藏 UI
  └── workspace            AgentWorkspaceUI（只读；默认 H5，可选 configure(host:)）
```

## Agent 与两个资源 Central — `.default` 模式

类似 `NotificationCenter.default`，允许创建新实例但一般使用默认实例。

- **`AIAgentCentral`** — SDK 内部的 Agent 注册与生命周期管理。默认 registry 只绑定 `AIAgent.default`
  （名称为 `main`），多 Agent 创建入口暂时关闭于宿主模块。
- **`ToolCentral`** — 工具注册中心。存储共享工具实例 + ToolFactory（按 session 创建实例）。
- **`ModelProviderCentral`** — Provider 注册中心。通过 `"providerName/modelId"` 复合引用解析 provider+model。

AIAgent.init 接收两个资源 Central 作为参数（默认 `.default`），宿主入口使用 `AIAgent.default`。
AISession 通过 `agentMask?.toolCentral` 访问工具注册中心。Session 直接持有 `provider` 和 `modelId`，创建时由 AIAgent resolve。

## 核心类型速查

| 类型 | 文件 | 说明 |
|------|------|------|
| `ModelProvider` (protocol) | `Core/Model/ModelProvider.swift` | LLM provider 抽象，唯一实现: `AnthropicProvider`。提供 `modelSpec(for:)` 查询 |
| `ModelSpec` | `Core/Model/ModelProvider.swift` | 模型配置 (id, reasoning, inputModalities, contextWindow, maxTokens) |
| `ModelPolicy` | `Core/Model/ModelProviderCentral.swift` | 模型选择策略 (primary + fallbacks，"providerName/modelId" 格式) |
| `ToolProtocol` (protocol) | `Core/Tool/ToolTypes.swift` | 工具协议 (name, description, parameters, execute) |
| `Tool` (enum namespace) | `Core/Tool/ToolTypes.swift` | 命名空间，包含 Schema、SafetyLevel、Output |
| `Tool.Schema` | `Core/Tool/ToolTypes.swift` | 工具输入参数 schema (properties + required) |
| `Tool.SafetyLevel` | `Core/Tool/ToolTypes.swift` | 安全级别 (safe/moderate/sensitive/dangerous) |
| `Tool.Output` | `Core/Tool/ToolTypes.swift` | 工具执行结果 (text/json/error/image) |
| `JSONSchema` (indirect enum) | `Core/Foundation/JSONSchema.swift` | 通用 JSON Schema 描述（递归，按类型分 case） |
| `ToolCentral.ToolFactory` | `Core/Tool/ToolCentral.swift` | 按 session 创建工具实例的工厂 |
| `ToolCentral.ClosureToolFactory` | `Core/Tool/ToolCentral.swift` | 闭包方式创建工具的便捷工厂 |
| `AIAgentMessage` | `Core/Message/AIAgentMessage.swift` | 消息 (role, content: text/toolUse/toolResult) |
| `AIAgentEvent` | `Core/Message/AIAgentEvent.swift` | 流式事件 (streamingContent, toolCall*, completed, error) |
| `AIAgentError` / `ModelError` | `Core/Message/AIAgentError.swift` | 错误类型 |
| `SystemPrompt` | `Core/Model/SystemPrompt.swift` | 按用途标记可复用规则、本轮规则和记忆参考，协议映射见 `docs/Context.md` |
| `ContentOrCacheControl<T>` | `Core/Model/ModelProvider.swift` | .content(T) \| .cacheControl 缓存标记 |
| `JSONValue` | `Core/Foundation/JSONValue.swift` | 类型安全 JSON (string/number/bool/null/array/object) |

## System Prompt 组装顺序

`LLMExecutor.assembleSystemPrompt(session:offer:)`：固定 Agent/Host 定义 → 工具用法 → `.cacheControl` → Memory/动态规则 → Session Context promptParts。
事实 Context 单独进入请求消息；首帧全量，后续变化，完整响应后才保留基线与隐藏历史帧。完整契约见 `docs/Context.md`。

## 内置工具

**自动注册（`AIAgent.registerBuiltInTools()`）**：clarify, memory, todo, file, skill,
text_to_speech, delegate_task, session, clipboard, haptic, web_fetch, app_user_defaults,
device_info, host_info, load_tools, app_ui, app_runtime_inspect, screenshot, workspace
（最后四个仅在 `canImport(UIKit)` 时注册）。

**默认宿主桥接**：app_action 由宿主注入 `AppActionProvider` 后自动注册；host file resources
通过 `FileResourceRegistry` 注入。其他业务 Provider 仍由宿主自行注册。

**宿主能力工具（`Core/HostCapability/HostToolset.swift` 按可用 provider 装配）**：
`app_ui`（看：ui_hierarchy / view_tree / view_find / view_info；模拟用户操作：view_activate / page_navigate / page_scroll，常驻）、
`app_runtime_inspect`（内存对象读取、类/方法反射、set_view_property / invoke_method，debug 组）、`app_hotfix`、`app_web_inspect`。
两个运行时工具共用一个 `RuntimeInspectProvider`。界面读取统一用 `app_ui`，默认展示产品信息。加载 debug 后用 `includeClasses=true` 获取类名和页面说明（`HostInspectionContext.perspective`）。页面名和用途由宿主经 `HostPageCatalog.describer` 提供。
其余 op 只属于一边，调错工具直接报错。协议与默认实现都在 `Core/HostCapability/`。
H5 / 桥消息采集不在 SDK：由宿主自己实现并作为宿主工具注册。

**宿主业务工具与命名**：SDK 内置工具用 `ToolCentral.register(_:)`，名字原样给模型；宿主业务工具打包成
`HostToolSet`，经 `ToolCentral.registerHost(_:)` 注册：宿主只写本地短名，模型看到 `<namespace>_<name>`
（如 `demo_search`），重名、非法名或占用内置名前缀的 namespace 整组失败。宿主的权限与边界策略按
`tool.localName` 判断，来源看 `tool.origin`。见 `Core/Tool/HostTools.swift`。

**按需加载组**：工具 `deferredGroup` 非空时平时不发给模型，系统提示词里每组只占一行；模型调
`load_tools(group:)` 后本会话才带上完整定义（会话历史里调过就算已加载）。SDK 预置 `debug` 组
（`ToolGroups.debug`），宿主调试工具可直接加入。

「让界面动起来」优先用 `page_navigate` / `view_activate`，不要用反射硬凑：真机上一次
「切到 profile 页」因为没有这两个 op，模型绕着 `invoke_view_method` 试了 9 轮、烧掉 231 秒。

通过 `AIAgentProfile.disabledBuiltInTools` 禁用指定工具；工具按 `group` 归类
（core / session / host-storage / host-runtime），可用 `ToolPolicy` 的 allowedGroups / excludedGroups
整组开关。安全模型与输出预算见 `docs/ToolSafety.md`。

## 子系统

### Memory
- `MemoryStore` actor: 协调 `MemoryStorage`(长期) + `HotMemory`(热，键值对)
- 长期记忆: `MemoryEntry` (content, tags, source)，搜索为 case-insensitive substring 匹配
- 存储: `FileMemoryStorage` (JSON 文件) / `InMemoryMemoryStorage`

### Skills
- `SkillsManager` actor: 先扫描 metadata，再按需加载 markdown 和 linked resources
- 内置输入栏直接发送草稿，由模型按需选择技能。普通请求携带有预算的技能摘要，模型按名称 `load`，更多条目可用 `catalog/list` 查询。宿主自定义界面可用 `session.sendMessage(_:attachments:skillName:)` 把指定技能的正文带入本轮首个请求。

### Provider
- `AnthropicProvider`: 内置实现，支持 Anthropic Messages、OpenAI Chat Completions 与 Responses。SSE 流式统一走 `URLSession.bytes`（最低 iOS 15 / macOS 12）。
- `AnthropicMapper`: 双向映射 (AIAgentMessage ↔ Anthropic wire format)
- `SSEParser`: 逐行 SSE 解析
- `ConcurrencyLimiter`: actor FIFO 并发控制 (默认 limit=5)

### UI
- `AgentUI` / `AgentWorkspaceUI` (UIKit)：公开 UI 门面，定制直接经 quickActions / delegate / navigationAccessory；VC/window 是内部实现，不作为宿主 API
- `ChatMessage` / `ChatMessageCell`: 气泡样式消息

## 怎么汇报

- **先讲人话，再讲细节。** 任何清单、排查结论、方案选项，开头先用「没碰过这块代码的人也能看懂」的话
  说清**是什么问题、影响什么、需要谁做什么决定**；类名、行号、参数、时序一律往后放。
- 自检标准：把开头那段单独拿给一个没读过这段代码的人看，他应该能判断「这事要不要做、该谁做」。
  凡是必须翻代码才能看懂的内容，都不属于开头。
- 每条结论要能追到证据（日志行、实测数字、`文件:行号`）。**没验证过的明确写「未验证」**，
  不要和已验证的结论混在一起说 —— 「编译过了」不等于「跑通了」。

## 代码规范

- **初期开发，不背历史包袱。** 随时可以为「效果最好、结构最合理、长期最易维护」做重构和结构调整；
  停在 **0.0.x：API 未稳定**，不必为兼容旧 API 保守——重构能提升结构清晰度 / 命名一致性 / 可维护性，
  就直接改 public/internal API 并同步调用点，破坏性改动递增次版本号（`0.0.x` → `0.1.0`），不留废弃期。
  改完同步 `CHANGELOG.md`；**只支持 SwiftPM**（CocoaPods 已移除，原因见 `docs/Dependencies.md`）。发版顺序见 `docs/Dependencies.md`。
- **单测与文档只保留核心，不堆冗余。** 效率优先：单测只写**能抓真回归、体现核心思路与结构**的那几条，
  不为覆盖率堆重复 / 低价值用例拖慢迭代；文档只记**核心思路、结构、进行中的进度与待办**，不铺陈细枝末节。
  结构一变就顺手删掉过时的测试与文档，别让它们变成新的历史包袱。
- 最低支持 iOS 15，不使用 iOS 16+ only API（除非有 `#available` 守卫）。升到 15 是为了 agent 回复的 markdown 渲染直接用系统 `AttributedString(markdown:)`，不必自研解析器或引入第三方依赖。
- Sendable 严格，actor 隔离所有并发状态
- 所有 provider/storage 通过协议抽象，可替换
- AIAgent.init 所有参数有默认值，宿主 app 零配置可启动

## 按需加载的模块文档

AGENTS.md 只留**跨模块、违反就出事**的约定和导航。下面每份文档都是「改到对应模块时才读」，
平时不进上下文；动这些模块之前**必须先读对应那份**，里面每条都来自真机踩过的坑。

- `docs/UILayer.md` — 对话列表两层消息 / 过程区 / 行高与身份缓存 / 输入栏动作槽 / 面板几何与键盘联动。
  改 `Sources/UI/` 就读它。
- `docs/TurnLifecycle.md` — `AIAgentTurnRecord`、阶段推进、「每轮恰好一个终止事件」契约。
  改 `LLMExecutor` / 排查「一直转圈」就读它。
- `docs/ToolSafety.md` — 工具输出预算、op 级授权、范围判定、运行时内省 / 热修复 / `web_fetch`。
  加改工具就读它。
- `docs/Decisions.md` — `requestDecision` 责任链与决策卡片，continuation 不许漏。
- `docs/Diagnostics.md` — 落盘日志、诊断包、模拟器能力自检（工具回归的主力手段）。
- `docs/Dependencies.md` — BODragScroll / BOUIKit 两个兄弟仓的联合开发与发版顺序。
- `docs/Context.md` — 固定定义、两级动态输入、三种请求角色与缓存边界。改 Profile/Context/请求组装先读。
- `docs/FileMap.md` — 「我要做 X 就去看 Y」+ 完整文件清单。
- `docs/Workspace.md` — 会话工作区：数据归会话、SDK 与宿主各管什么、宿主协议、工具与页面 JS、门禁。改 `Sources/UI/Workspace/` 就读它。
- `docs/SessionHistory.md` / `docs/Providers.md` / `docs/Tools.md` / `docs/Architecture.md` /
  `docs/GettingStarted.md` / `docs/UICustomization.md` / `docs/HostInspectionExamples.md` — 既有专题文档。

## 不读文档也不许破的几条

违反这几条会直接变成用户可见的故障，细节各见上面对应文档：

- **每轮恰好一个终止事件**（`.completed` / `.error`）。漏发 = 界面一直转圈，重复发 = 一轮被收两次。
  终止只走 `TurnJournal` 这一个出口，别自己 yield。→ `docs/TurnLifecycle.md`
- **一轮的状态只有一个真相来源：`AIAgentTurnRecord`**。不许再从 `uiState` 另读一份拼状态。
  → `docs/TurnLifecycle.md`
- **Session 是数据，UI 是 UI**：数据随时写入所属 Session，不受前后台或显隐影响；共享 UI 只绑定展示，
  Bridge 不维护第二份业务真源，前台门禁只保护实际 UI 操作。→ `docs/Workspace.md`
- **对话面板和工作区各自展开 / 收起**：会话绑定在界面上时两者同时绑定，但收成小球只收对话面板，工作区可单独留在前台。
  绑定 / 界面显示 / 面板展开 / 工作区展开 / App active 只记在 `AISession.uiBinding`（由 `AppAgentViewController` 唯一写入），
  别处不另存副本。→ `docs/Workspace.md`「会话与界面的状态」
- **会话创建归 Core**：启动准备与默认选中归 Core，UI 不提供 newSession；`ui.session` 只读，`setSession` 必须是同 Agent 的精确 active 顶层实例。
  `hide` 不停 run / 删数据，隐藏时改 DisplayState 不唤起；工作区开关只管 UI。→ `docs/UICustomization.md`
- **wire 层（`AIAgentMessage`）≠ 展示层（`ChatMessage`）**，归属只认 Core 打的 `turnID`，不靠位置猜；
  组装入口只有 `ChatMessageAssembler.assemble(...)` 一个。→ `docs/UILayer.md`
- **跨重建的 UI 状态（行高、展开态、过程阅读位置）只能挂在稳定身份上**（`turnID` + role，
  见 `ChatRowIdentity`），不能用每次组装都新生成的 `ChatMessage.id`。→ `docs/UILayer.md`
- **AppAgent 不感知具体宿主**：业务能力一律由宿主注册进来（见文件头「边界」）。
- **授权是 op 级的，缺参数不降级为 safe**；`toolMutationPolicy = .readOnly` 时直接失败而不是问人。
  → `docs/ToolSafety.md`
- **改 BODragScroll / BOUIKit 必须先发版再升 AppAgent**，提交里不许出现本地 path 依赖。
  → `docs/Dependencies.md`
