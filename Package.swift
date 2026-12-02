// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AppAgent",
    platforms: [
        .iOS(.v15),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "AppAgent",
            targets: ["AppAgent"]
        ),
        // 生活类系统工具（日历、提醒事项）。单独成 product：链接 EventKit 的宿主必须在 Info.plist
        // 写对应的权限说明，不用这些工具的宿主不该被牵连。
        .library(
            name: "AppAgentLifeTools",
            targets: ["AppAgentLifeTools"]
        ),
    ],
    dependencies: [
        .package(
            url: "https://github.com/chbo297/BODragScroll.git",
            from: "2.2.1"
        ),
        .package(
            url: "https://github.com/chbo297/BOUIKit.git",
            from: "0.3.0"
        )
    ],
    targets: [
        .target(
            name: "AppAgentObjCSupport",
            path: "ObjCSupport"
        ),
        .target(
            name: "AppAgent",
            dependencies: [
                "AppAgentObjCSupport",
                .product(
                    name: "BODragScroll",
                    package: "BODragScroll",
                    condition: .when(platforms: [.iOS, .macCatalyst])
                ),
                // UIKit hit-testing 便利层；在 macOS 上编译为空模块，无需平台条件。
                .product(name: "BOUIKit", package: "BOUIKit")
            ],
            path: "Sources"
        ),
        .target(
            name: "AppAgentLifeTools",
            dependencies: ["AppAgent"],
            path: "LifeTools"
        ),
        .testTarget(
            name: "AppAgentTests",
            dependencies: ["AppAgent", "AppAgentLifeTools"],
            path: "Tests",
            // 独立可执行的工作区 H5 测试，由 Scripts/workspace-h5-tests.py 编译运行。
            exclude: ["WorkspaceH5"]
        ),
    ]
)
