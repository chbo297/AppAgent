# 固定定义、运行时 Context 与模型请求

固定定义回答“Agent 是谁、App 是什么”；Context 接入“当前有什么事实、本会话有什么补充”。Context 不复制 messages、Workspace、Memory 或权限。

## 归属

- `AIAgentProfile`：固定身份、规则、默认执行策略。`HostAppProfile`：App 名称、说明与固定业务约定，由 App 填写。两份值随 `AIAgentMask` 捕获，宿主定义只组装一次。
  Agent 的默认 HostProfile 通过 `HostAppProfile.fromBundle()` 解析 App 名称；显式 `HostAppProfile()` 可保持空定义。App 名称不再由 Agent Profile 重复定义。
- `AIAgent.context`：一个 Agent 实例共享的动态规则 builders、message context providers、默认 hostStateProvider。不是进程单例。
- `AISession.context`：本会话 promptParts、message providers、独立 HostStateReporter；defaultContext 保留 Agent Context 引用，不复制共享输入。会话 override 优先，remove 回默认来源。

状态由提供方维护，Context 只接入来源；来源 Provider 不随每次状态更新替换。工具实际清单与授权仍由注册表/权限机制决定，文本描述不授予能力。

## 请求布局与角色

App Agent 按用途标记 `SystemPrompt.Kind`。宿主只提供定义、规则和事实来源，字段和消息角色由协议映射器选择。缓存标记只指定断点，不决定内容的用途。

- `sharedRules` 是可复用规则。依次包含 Agent 定义、宿主定义、当前可用工具的决策规则与来源说明。工具清单变化时重新组装。
- `turnRules` 是当前请求适用的规则。包含 Profile 首个动态构造器及其后续内容、Agent Context 和会话附加规则。`SystemPrompt(text)` 默认属于这一类。会话规则由原来源管理有效期，每次请求重新读取。
- `memory` 是带 `<memory-context>` 边界的参考资料。沿用原有包装和权限，仅供参考。宿主实时事实、用户原话、工具结果仍各走自己的消息通道。

| 内容 | Anthropic Messages | OpenAI Chat Completions | OpenAI Responses |
|---|---|---|---|
| 可复用规则 | 顶层 `system` 文本块 | 首条 `system` 消息 | 首条 `developer` 消息 |
| 记忆参考、本轮规则 | 依次追加 `system` 块 | 接在同一条 `system` 后段 | 依次写入顶层 `instructions` |
| 动态事实 | `messages` 中标明来源的 `user` 文本块 | 独立 `user` 上下文消息 | 独立 `user/input_text` |
| 工具返回 | 紧随调用的 `user/tool_result` | `tool` 消息 | `function_call_output` |

标准 Responses 每次请求只发送一份各类内容，空字段省略。开启显式缓存扩展的网关保持原有顺序，所有段落放入同一条 `developer` 消息，断点附在前一块，省略 `instructions`。两种方式都无须探测请求。

动态不等于 user 权限。事实消息不能变成高优先级系统指令；更新应用规则也不能降成用户事实。Anthropic 已有 mid-conversation system 扩展，但通用 SDK 基线不自动启用这类模型/端点限定能力。

消息上下文使用 `context_state/context_change` 的 JSON 区域，agent/session/runtime 分域；同标签不同来源不相互覆盖。变化域替换该域旧列表，空域明确删除旧事实。不改写用户原消息。首帧在新用户/app 请求前，工具续行更新在完整工具结果之后。

## 成功提交、历史与缓存

每次模型请求读取动态 providers，变化时附独立上下文消息；完整合法响应后才推进基线并保留 provider-only 消息前缀。失败不提交；新 run、换模型与压缩后发全量。HostStateReporter 沿用字段 changed/removed 及 prepare/commit/discard 协议。

先采集动态事实，再准备当前 HostState 来源；每个等待返回后、启动模型请求前核对取消与所属 run，防止事实采集期间的来源替换导致旧宿主帧被发送。已停止或被替换的 run 不启动模型请求，已预备的宿主帧会被丢弃。

当前 HostState 来源移除且会话已有宿主状态历史时（含无来源恢复），下一请求须在新用户/app 请求前发送空状态帧清除旧事实；失败不入历史，成功重试后才保留为隐藏历史。

完整响应后，成功发送的 Context/HostState 帧作为隐藏消息留在 `AISession.messages`，供后续请求携带历史与变化；它是当时观察事实的记录，不是当前状态的第二真源。失败不加入历史，不把压缩后的 providerMessages 覆盖完整会话。恢复会话使用当前 Agent 的固定定义并重新连接 Context 来源，执行策略仍沿用会话保存值；读取当前事实并发全量，不靠服务端缓存恢复事实，缓存不承担会话存储。

成功观察在等待工具或续写前增量写入所属轮次的历史，停止/替换不撤销已提交记录；迟到提交只补充仍有原消息身份锚点的轮次，不覆盖新轮或复活已清空历史。普通 Context 的成功帧独立提交；HostState 帧仍要求来源提交成功，来源变化拒绝旧宿主帧时不连带丢弃普通事实，下一请求重发新来源全量。

Anthropic 显式缓存覆盖 tools → system → messages 的前缀，SDK 为固定 system、tools 与增长消息保留断点，总数最多四个。任一前段变化会影响其后缓存；工具按需加载可能改变 tools，这时允许缓存失效，不为缓存删能力。缓存存在最低长度、TTL与模型限制，标记存在不等于实际命中。

OpenAI 兼容端点默认不发送新模型专属字段。每模型端点配置 `AppAgentModelRef.supportsExplicitPromptCaching` 默认为 false，标准装配和 EndpointProviderFactory 将显式配置透传到 ModelSpec；只有明确开启时，Responses 才使用 developer 内容块的 prompt_cache_breakpoint 与 prompt_cache_options。未声明能力的模型保留隐式缓存行为；不按模型名猜能力。

缓存命中应看实际 usage：OpenAI cached_tokens；Anthropic cache_read_input_tokens/cache_creation_input_tokens。请求仍须自包含，缓存失效只影响成本与延迟，不影响正确性。

参考：

- [Anthropic prompt caching](https://platform.claude.com/docs/en/build-with-claude/prompt-caching)
- [Anthropic mid-conversation system](https://platform.claude.com/docs/en/build-with-claude/mid-conversation-system-messages)
- [OpenAI prompt engineering](https://developers.openai.com/api/docs/guides/prompt-engineering/)
- [OpenAI prompt caching](https://developers.openai.com/api/docs/guides/prompt-caching)
- [OpenAI prompt engineering](https://developers.openai.com/api/docs/guides/prompt-engineering)
