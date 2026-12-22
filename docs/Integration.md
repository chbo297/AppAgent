# AppAgent 接入指南

在用户打开的 **App 工程**里完成接入。这里是 SDK 参考仓库，示例工程只供查阅。先读宿主的工程约定，保留已有改动。直接修改宿主代码并验证，除非用户限定为只读。

在 iOS 和 Mac Catalyst 上，最短路径是添加 `AppAgent` 产品，调用 `AgentUI.start(in:)`，持有返回值并调用 `show()`。首次使用时可在内置设置中选择模型。

| 用户的要求 | 执行范围 |
| --- | --- |
| “帮我接入”、只发第一段、只用内置能力 | 完成本页，报告验证结果后结束。无需梳理业务模块、注册宿主工具或定制提示词。 |
| 追加第二段，或明确要求开放某项业务能力 | 复用或补齐基础接入，继续[深度接入](DeepIntegration.md)。第二段可以改写，以用户指定的模块和操作为准。 |
| 只要求分析或方案 | 只读分析，给出接入位置和验证方法。 |

## 1. 找到最小改动点

- 从工程清单、依赖锁文件和启动代码确认 App target、平台、构建命令、现有 AppAgent 依赖与入口。已接入时先验证现状，只补缺项。多个候选无法判定时再问用户。
- Swift 工具链 6.0+。iOS 15+ 或 Mac Catalyst 15+ 走内置界面，原生 macOS 12+ 走 Core。跨端工程只接支持的原生 target。目标不兼容时说明差距，避免擅自提高最低系统版本或改造其他平台。
- 沿用宿主的依赖管理方式。SwiftPM 只给目标 App 添加 [AppAgent](../README.md#swift-package-manager) 产品，用兼容发布版，核对实际解析版本的公开接口。生成工程要改生成源。已有依赖则复用，避免重复链接、无关升级和本机绝对路径。基础接入无需 `AppAgentLifeTools` 或新增日历、提醒事项权限。

## 2. 让用户能打开 AppAgent

### iOS 和 Mac Catalyst

在当前窗口所属的场景里，复用一个现有入口，或加一个符合宿主风格的轻量入口。用默认配置时，`AgentUI.start` 会准备会话和内置工具，无需手动创建会话、配置 Provider 或调用 `configure`。

```swift
import AppAgent
import UIKit

@MainActor
final class AgentEntry {
    private var ui: AgentUI?
    private var starting = false

    func open(in scene: UIWindowScene) async throws {
        guard !starting else { return }
        if let ui {
            ui.setDisplayState(.expanded, animated: false)
            ui.show()
            return
        }
        starting = true
        defer { starting = false }
        let overlay = try await AgentUI.start(in: scene)
        ui = overlay
        overlay.show()
    }
}
```

- 每个场景持有一个 `AgentEntry`，在入口事件中用 `Task { @MainActor in … }` 调用 `try await entry.open(in: scene)`，按宿主方式展示启动错误。`start` 返回时界面仍隐藏，必须强持有并调用 `show()`。场景断开时取消未完成的启动并释放引用。
- UIKit 从触发操作的 `view.window?.windowScene` 或对应的 SceneDelegate 取场景。SwiftUI 复用当前窗口的场景桥接，必要时通过 `UIViewRepresentable` 从已挂载的视图取值。避免随意选 `connectedScenes.first`。Objective-C 工程用薄 Swift 桥接调用异步入口。
- 保留宿主已有的配置和权限控制。若确实需要自定义 `AIAgent.default.configure`，在进程首次访问 Agent 资源、创建会话或启动界面前完成一次。不要在每次打开或每个场景重复配置。

### 原生 macOS 或已有聊天界面

复用宿主输入和消息展示，按[模型注册](GettingStarted.md#register-a-provider)接上现有模型服务，设置对应的 `modelPolicy`。用 `try await AIAgent.default.prepareInitialSession()` 获取会话，消费 [`session.sendMessage` 事件](GettingStarted.md#send-a-message)，处理 `.completed` 和 `.error`。原生 macOS 没有内置 AppKit 浮层，也没有默认 UIKit 运行时工具。

## 3. 验证并交付

1. **构建**。运行宿主的依赖解析、目标构建和相关测试，记录 scheme、目的地和结果。构建 SDK 或 Demo 不能代替构建宿主。
2. **入口**。启动宿主，从刚接入的位置打开、收起、再次打开。确认没有重复浮层，宿主原有导航可用。自有界面验证发送和接收路径。
3. **对话**。已有获准使用的模型时，发送“请只回复 OK”，核对实际回复。内置界面首次无模型时，长按小球，选择“设置”，由用户在应用内配置服务、凭据并选中模型。不要将密钥写入源码、日志或聊天。缺少凭据时继续其余验证。
4. **内置能力**。在无敏感内容的 UIKit 测试页，尝试“请用 app_ui 只读查看当前页面，告诉我一个可见按钮的文字”。核对工具调用结果和屏幕。默认配置还提供 `app_runtime_inspect`，可按授权读写支持的运行时对象。保留[工具权限和作用域](Tools.md#host-inspection-boundary)，验收无需写入业务数据或放宽限制。

交付时说明改动文件、打开方式、模型配置入口，分项列出已通过、失败和未验证项及原因。仅编译通过时明确写出尚未验证的运行步骤。**基础接入到此结束。** 只有用户要求业务扩展时才进入[深度接入](DeepIntegration.md)。凭据暂缺时仍可继续独立的源码分析、实现和本地测试。
