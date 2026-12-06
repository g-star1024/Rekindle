// swift-tools-version:5.9
// Rekindle（拾光）macOS 原生壳 · W7 骨架
// 形态决策：SPM executable（无 .xcodeproj，命令行可构建；W14 打包时再引入 bundle 化脚本）
import PackageDescription

let package = Package(
    name: "Rekindle",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "Rekindle",
            path: "Sources/Rekindle",
            exclude: ["Resources"]
        ),
        .testTarget(
            name: "RekindleTests",
            dependencies: ["Rekindle"],
            path: "Tests/RekindleTests"
        )
    ]
)
