// swift-tools-version:5.9
// 运镜小程序：录屏或截图 → 3D 运镜视频。非丨剪的运镜页和 Agent 都调它。
import PackageDescription

let package = Package(
    name: "yunjing",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(name: "yunjing", path: "Sources/yunjing")
    ]
)
