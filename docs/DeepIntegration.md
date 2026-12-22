# 让 AppAgent 调用宿主能力

只有用户要求开放业务能力或定制时才执行。先核对[基础接入](Integration.md)，保留已有入口、模型配置和内置工具。只收到追加要求时也复用现状。除非用户只要分析，否则把选定能力接到真实业务代码并验证。

## 1. 从用户任务追到可复用接口

用户点名了模块或限定“只读”时，按这个范围分析。未指定时，从首页、主导航和已有快捷操作找常用任务，优先选择有稳定接口、可验证、内置工具难以可靠完成的能力。

1. 沿真实调用链查找 UI 事件 → 路由或用例 → 服务、数据源 → 结果。对照调用方和测试，核对依赖注入、账号、权限、线程、取消、错误和副作用。仅凭文件名或方法名无法确认行为。
2. 记录每个候选的**用户说法、源码位置（文件和符号）、输入与结果、权限与风险、接入方式**。已有工具能完成的先复用。找不到可信接口时说明缺口，避免虚构服务、抓取私有状态或复制业务逻辑。
3. 按下表选最少的扩展。用户未限定范围时，先实现一个常用任务所需的能力，再按收益扩展。用户列出多项时逐项落实或说明阻碍。

| 用户需要什么 | 在宿主中接哪里 |
| --- | --- |
| 查看界面、读取可见文本等现有能力 | 复用[内置工具](Tools.md#choosing-operations) |
| 搜索、查询详情、执行业务动作 | 用 [`ToolProtocol`](Tools.md#registering-tools) 封装已有服务。已有公开动作或路由可复用 [`app_action` 或 `open_entry`](Tools.md#opening-a-product-entry) |
| 理解“当前列表”“这本书” | 用 [`hostStateProvider`](HostContext.md) 提供最小动态状态。精确指代可用[带版本的结果引用](GettingStarted.md#attach-an-explicit-result-selection) |
| 理解产品术语、展示业务结果 | 稳定规则放入 [Profile](Context.md)，展示按需选[快捷操作](UICustomization.md)或[工作区](Workspace.md) |

例如用户说“找出我收藏的旅行笔记，打开第二篇”。先追踪收藏页的搜索服务和详情路由。搜索只返回有权限查看的条目 ID 和标题，打开详情只接收已确认的 ID。列表重排时核对原结果和当前权限。两个动作可分别复用，模型负责组合。若用户只要搜索，止于返回列表。

## 2. 实现并注册

工具放在宿主侧。每个工具完成一个可独立验证的动作，参数写清必填项、范围和单位，结果只返回任务需要的字段。优先复用宿主的鉴权、校验、错误和取消机制。

下面以“我收藏了几项”为例。`readCount` 由宿主注入，调用现有服务，按当前登录用户和可见范围统计。没有对应业务时换成实际找到的能力。

```swift
import AppAgent

struct SavedCountTool: ToolProtocol {
    let readCount: @Sendable () async throws -> Int
    let name = "saved_count"
    let description = "返回当前用户可见的收藏总数。"
    let parameters = Tool.Schema()
    let safetyLevel: Tool.SafetyLevel = .safe

    func execute(arguments: [String: JSONValue], session: AISession) async throws -> Tool.Output {
        do {
            let count = try await readCount()
            return .json(.object(["count": .number(Double(count))]))
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .error("无法读取收藏，请检查登录状态和访问权限。")
        }
    }
}

func registerLibraryTools(
    in tools: ToolCentral,
    readCount: @escaping @Sendable () async throws -> Int
) async throws {
    try await tools.registerHost(HostToolSet(
        namespace: "library",
        displayName: "收藏",
        summary: "查询当前用户的收藏",
        tools: [SavedCountTool(readCount: readCount)]
    ))
}
```

在进程共享的启动流程中完成注册，所有场景等待同一次初始化。确保注册先于 `AgentUI.start`、`prepareInitialSession` 或任何会话创建和恢复。工具清单会随会话生成。

- **基础接入使用默认配置**。调用 `try await registerLibraryTools(in: AIAgent.default.toolCentral, readCount: readCount)` 后沿用原启动代码。无需新增 `configure`。
- **宿主已有配置**。向现有 `configure` 使用的同一个 `ToolCentral` 注册。若准备自定义配置，先建注册表再传给 `configure`，提前读取 `AIAgent.default.toolCentral` 会锁定默认配置。不要二次配置。
- 模型看到的名称是 `library_saved_count`。同一命名空间的再次注册会替换整组，新增工具时合并已有工具。检查名称冲突、会话策略和按需加载组，处理注册失败。参见[注册规则](Tools.md#registering-tools)。

**写入和界面操作**要保留宿主确认流程。按实际操作实现 `safetyLevel(for:)`，缺参或未知操作直接拒绝。只读策略下禁止写入。涉及界面提交时使用 `SessionUIBoundTool` 和 `commitUI(for:)`，提交前复核目标、授权和场景。不能用运行时调用绕过登录或业务确认。详见[工具安全](ToolSafety.md)和[决策](Decisions.md)。

## 3. 用真实任务验收

- 构建宿主并重跑基础验收。检查新会话和恢复会话中的工具名及可用性。基础功能和原有工具仍应正常。
- 为每项能力覆盖成功、空结果和适用的失败路径，例如未登录、权限拒绝、过期 ID 或取消。写操作在测试数据上验证拒绝后无副作用，避免真实下单、扣款或发送。
- 有可用模型时，用自然语言发起任务，核对实际调用的工具、参数、返回值和宿主最终状态。没有凭据时用本地测试验证注册、调用和拒绝路径，明确标记模型联调未验证。
- 交付一份简表，每行给出**可直接尝试的话 → 已接入的工具或定制 → 对应源码 → 验证结果**。单列未接入项和原因。
