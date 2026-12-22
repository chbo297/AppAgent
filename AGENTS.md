# AppAgent SDK 开发入口

**将 AppAgent 接入其他 App** 时，先读[接入指南](docs/Integration.md)，在宿主工程中实施。默认只做基础接入并验证。用户明确要求业务扩展时，再读[深度接入指南](docs/DeepIntegration.md)。以下规则用于维护 SDK 本身。

AppAgent（app agent）是独立的通用智能体 SDK。先判断需求换到其他宿主后是否仍成立。按任务查下方专题的相关章节，保留最小必要的上下文。

## 职责与扩展

- **联动规则由模板定义，共享状态只存一份。** 控件提交用户意图，所有相关视图从同一份有效状态渲染。模板或宿主明确缓存键与业务有效性，SDK 负责隔离、匹配和一致更新。切换版本先解析有效输入，未命中时清空对应结果。
- **意图优先，默认可用，按需定制。** 模型和宿主只需提供完成任务所需的信息。SDK 统一处理通用行为、交互和外观，额外参数只覆盖明确指定的部分。

- SDK 负责智能体执行、会话、模型、上下文、权限、工具调度、UI 和 Workspace。Core 无第三方依赖。具体业务服务、领域工具、产品控件、业务编排和专属提示由宿主实现，SDK 不引用具体宿主。
- 通用内置工具由 SDK 经 `ToolCentral.register(_:)` 注册。宿主业务工具实现 `ToolProtocol`，以 `HostToolSet` 调用 `registerHost(_:)`。本地短名经命名空间变成模型可见名称，策略核对 `origin` 和 `localName`。非法或冲突的注册整组失败。仅新增宿主业务工具时无需改 SDK。
- `Core/HostCapability/` 只提供通用协议、默认实现和装配。宿主可注册 Provider、决策响应者、技能及资源。端点构造保持独立于宿主配置。界面操作优先用公开动作，避免反射模拟。
- Workspace 是 AppAgent 内置的会话工作区。纯 H5 自由画布可独立运行。宿主通过 `ui.workspace.configure(host:)` 提供原生插槽、控件和允许的页面动作。SDK 负责容器、布局、绑定和消息传输，宿主解释业务数据。VC 和窗口属于内部实现。
- 尊重用户指定的呈现方式。适合可视化时优先使用可用视图，单项结果也适用。个案先写回归，只有跨宿主普适的规则才进入通用机制。开发文档不直接写入运行时提示、工具声明或技能正文。

## 必须保持的行为

- 每轮以 `AIAgentTurnRecord` 为唯一状态来源，终止只从 `TurnJournal` 发出，恰好一次 `.completed` 或 `.error`。决策路径必须完成 continuation。
- 会话创建、启动准备和默认选中归 Core。宿主使用 `AIAgent.default`，在首个会话前配置。多 Agent 注册由 SDK 内部管理。`ui.session` 只读，`setSession` 只接收同一 Agent 的精确 active 顶层实例。
- 数据写入所属 Session，不依赖前后台或显隐。共享 UI 只绑定目标会话。前台门禁只用于实际界面操作，Bridge 不另存业务状态。对话面板和工作区同时绑定、各自收展，收球可保留画布。
- 绑定、显隐、展开及 App 活动状态由 `AppAgentViewController` 统一写入 `AISession.uiBinding`。`hide` 不停止任务、不删数据；隐藏时改显示状态不唤起 UI。工作区开关只管 UI。
- `AIAgentMessage` 与 `ChatMessage` 分开，按 Core 的 `turnID` 归属，统一经 `ChatMessageAssembler.assemble(...)` 组装。行高、展开和阅读位置绑定 `ChatRowIdentity` 等稳定身份，不依赖重建的消息 ID。
- 授权按操作检查，缺参数不降为 safe。只读策略禁止的写操作直接失败，不弹授权。按需加载只改变工具可见性，不能提升执行权限。

## 实现与交付

- 支持 iOS 和 Mac Catalyst 15+、原生 macOS 12+ Core，新系统 API 加可用性检查。严格遵守 Sendable 和 actor 隔离。Provider 与存储依赖协议，可替换。保留默认配置启动路径。
- 项目自定义命名避开 `Presentation` 及其大小写与复合形式，系统 API、协议签名与外部字段例外。纯扩展优先用 `类型名+职责.swift`。操作按实际行为用 `present/show/open/dismiss`，`Launcher` 只负责启动，`Coordinator` 用于多对象或流程协调。
- 私有实现可重构。变更公共 API 前核对现有宿主、调用点、默认行为与历史数据。破坏性调整须说明迁移、验证及回退，按版本规则递增次版本并同步调用方。更新 `CHANGELOG.md`，测试和专题文档只保留核心规则与能发现回归的用例。
- 在 GitHub 主库 `main` 开发、测试并提交，再将该提交的共享源码、测试和文档同步到发布镜像，保留渠道清单和依赖配置。镜像发现的通用修复先回主库。修改 BODragScroll 或 BOUIKit 先发布依赖，再升级本仓。主库禁止提交本地 path 依赖。
- SwiftPM 发布与二进制发布分开。二进制只走发布镜像流水线，本机只开发验证。发布前核对流水线及宿主的 Xcode、iOS SDK，发布后核对产物、提交和实际 SDK，并验证宿主流水线归档。
- 汇报先写用户影响、结果和待决事项，再列证据。区分编译、测试和实际运行，标明未验证项。

## 构建 & 测试

```bash
swift build
swift test        # 原生 macOS Core（数量随开发变化，以实际输出为准）
xcodebuild -project Examples/iOS/AppAgentDemo.xcodeproj -scheme AppAgentDemo -configuration Debug -destination 'generic/platform=macOS,variant=Mac Catalyst' CODE_SIGNING_ALLOWED=NO build
xcodebuild -scheme AppAgent -configuration Debug -destination 'platform=macOS,variant=Mac Catalyst,name=My Mac' test  # Core + UIKit 全量
Scripts/simulator-selfcheck.sh   # iOS 模拟器上把全部工具跑一遍（见 docs/Diagnostics.md）
```

Demo App 在 `Examples/iOS/AppAgentDemo.xcodeproj`，支持 iOS 和 Mac Catalyst；需要先复制 `Resources/config.json.example` 为 `Resources/config.json` 并填入配置。

## 按任务查阅

修改对应模块前先读相关章节。找入口看 [FileMap](docs/FileMap.md)，跨模块设计看 [Architecture](docs/Architecture.md)。

| 任务 | 文档 |
|---|---|
| 轮次、LLMExecutor、终止和交互决策 | [生命周期](docs/TurnLifecycle.md)、[决策](docs/Decisions.md) |
| 工具注册、授权、输出预算 | [工具](docs/Tools.md#registering-tools)、[安全边界](docs/ToolSafety.md) |
| Profile、事实上下文、模型请求与宿主协议 | [上下文](docs/Context.md)、[Provider](docs/Providers.md)、[宿主上下文](docs/HostContext.md) |
| UI、会话历史、工作区与插槽 | [UI](docs/UILayer.md)、[定制](docs/UICustomization.md)、[历史](docs/SessionHistory.md)、[Workspace](docs/Workspace.md#谁负责什么) |
| 诊断、宿主检查、依赖升级和发布 | [诊断](docs/Diagnostics.md)、[宿主检查](docs/HostInspectionExamples.md)、[依赖](docs/Dependencies.md) |
