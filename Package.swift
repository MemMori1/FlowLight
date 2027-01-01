// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "FlowLight",
    platforms: [.macOS(.v26)],
    products: [
        .library(name: "FlowLightKit", targets: ["FlowLightKit"]),
        .executable(name: "flowlight-bench", targets: ["FlowLightBench"]),
        .executable(name: "FlowLight", targets: ["FlowLightApp"]),
    ],
    targets: [
        // P0：先用 Swift 5 语言模式降低并发迁移成本；P1 切 Swift 6 严格并发。
        .target(
            name: "FlowLightKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "FlowLightBench",
            dependencies: ["FlowLightKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "FlowLightApp",
            dependencies: ["FlowLightKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "FlowLightTests",
            dependencies: ["FlowLightKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
