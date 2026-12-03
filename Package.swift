// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "ProxyRouter",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "ProxyRouterShared",
            path: "Sources/ProxyRouterShared"
        ),
        .executableTarget(
            name: "ProxyRouter",
            dependencies: ["ProxyRouterShared"],
            path: "Sources/ProxyRouter"
        ),
        .executableTarget(
            name: "ProxyRouterHelper",
            dependencies: ["ProxyRouterShared"],
            path: "Sources/ProxyRouterHelper"
        ),
        .testTarget(
            name: "ProxyRouterTests",
            dependencies: ["ProxyRouter", "ProxyRouterShared"],
            path: "Tests/ProxyRouterTests"
        ),
    ]
)
