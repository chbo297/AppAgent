#if canImport(UIKit)
import UIKit

/// App 的快捷入口。注册仅保存描述和闭包，图标在菜单中对应行首次可见时才创建。
/// 菜单关闭后再在主线程调用 handler；selectedAt 是松手确认选中的时间。
/// 如果 App 同时持有 overlay，请在闭包里使用弱引用避免循环持有。
@MainActor
public struct AppAgentQuickAction {
    public let title: String
    public let imageProvider: @MainActor () -> UIImage?
    public let handler: @MainActor (_ selectedAt: Date) -> Void

    public init(
        title: String,
        imageProvider: @escaping @MainActor () -> UIImage?,
        handler: @escaping @MainActor (_ selectedAt: Date) -> Void
    ) {
        self.title = title
        self.imageProvider = imageProvider
        self.handler = handler
    }
}
#endif
