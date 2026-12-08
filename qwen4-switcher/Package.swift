// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Qwen4Switcher",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "QwenSwitcher"),
        .testTarget(name: "QwenSwitcherTests", dependencies: ["QwenSwitcher"]),
    ]
)
