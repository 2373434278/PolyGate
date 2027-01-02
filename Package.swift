// swift-tools-version: 6.1
import PackageDescription

// SwiftUI 的异步显示链路（DisplayLink/AsyncRender）会在后台线程求值视图闭包。
// Swift 6 对这些闭包插入的动态 actor 隔离检查会触发 dispatch_assert_queue 崩溃
// （已知 SwiftUI 问题，见 Apple Developer Forums thread 802729）；关闭该运行时检查，
// 保留 Swift 6 的静态并发诊断。
let noDynamicActorIsolation: [SwiftSetting] = [
    .unsafeFlags(["-Xfrontend", "-disable-dynamic-actor-isolation"])
]

let package = Package(
    name: "PolyGate",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PolyGate", targets: ["PolyGate"])
    ],
    dependencies: [
        .package(url: "https://github.com/modelcontextprotocol/swift-sdk.git", exact: "0.12.0"),
        .package(url: "https://github.com/hummingbird-project/hummingbird.git", exact: "2.30.0"),
        .package(url: "https://github.com/apple/swift-collections.git", from: "1.0.0")
    ],
    targets: [
        .target(
            name: "ACPModel",
            dependencies: [
                .product(name: "Collections", package: "swift-collections")
            ],
            path: "Vendor/ACPModel/Sources"
        ),
        .target(
            name: "PolyGateDomain",
            swiftSettings: noDynamicActorIsolation
        ),
        .target(
            name: "PolyGateCore",
            dependencies: ["PolyGateDomain"],
            resources: [
                .copy("Resources/Plugins")
            ],
            swiftSettings: noDynamicActorIsolation
        ),
        .target(
            name: "PolyGateAdapters",
            dependencies: [
                "PolyGateDomain",
                "PolyGateCore",
                "ACPModel",
                .product(name: "MCP", package: "swift-sdk"),
                .product(name: "Hummingbird", package: "hummingbird")
            ],
            swiftSettings: noDynamicActorIsolation
        ),
        .target(
            name: "PolyGateUI",
            dependencies: [
                "PolyGateDomain",
                "PolyGateCore"
            ],
            resources: [
                .copy("Resources/AgentIcons"),
                .copy("Resources/i18n")
            ],
            swiftSettings: noDynamicActorIsolation
        ),
        .executableTarget(
            name: "PolyGate",
            dependencies: [
                "PolyGateDomain",
                "PolyGateCore",
                "PolyGateAdapters",
                "PolyGateUI"
            ],
            path: "Sources/PolyGateApp",
            swiftSettings: noDynamicActorIsolation
        ),
        .target(
            name: "PolyGateTestSupport",
            dependencies: ["PolyGateDomain", "PolyGateCore"],
            path: "Tests/PolyGateTestSupport",
            swiftSettings: noDynamicActorIsolation
        ),
        .testTarget(
            name: "PolyGateDomainTests",
            dependencies: ["PolyGateDomain"],
            swiftSettings: noDynamicActorIsolation
        ),
        .testTarget(
            name: "PolyGateCoreTests",
            dependencies: ["PolyGateDomain", "PolyGateCore", "PolyGateTestSupport"],
            swiftSettings: noDynamicActorIsolation
        ),
        .testTarget(
            name: "PolyGateAdaptersTests",
            dependencies: ["PolyGateDomain", "PolyGateCore", "PolyGateAdapters", "PolyGateTestSupport", "ACPModel"],
            swiftSettings: noDynamicActorIsolation
        ),
        .testTarget(
            name: "PolyGateUITests",
            dependencies: ["PolyGateDomain", "PolyGateCore", "PolyGateAdapters", "PolyGateUI", "PolyGateTestSupport"],
            swiftSettings: noDynamicActorIsolation
        ),
        .testTarget(
            name: "PolyGateE2ETests",
            dependencies: [
                "PolyGateDomain",
                "PolyGateCore",
                "PolyGateAdapters",
                "PolyGateTestSupport",
                .product(name: "MCP", package: "swift-sdk")
            ],
            swiftSettings: noDynamicActorIsolation
        )
    ]
)
