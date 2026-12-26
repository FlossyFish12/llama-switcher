// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "LlamaSwitcher",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "LlamaSwitcherCore", targets: ["LlamaSwitcherCore"])
    ],
    targets: [
        .target(
            name: "LlamaSwitcherCore",
            path: "Sources/LlamaSwitcherCore"
        ),
        .executableTarget(
            name: "LlamaSwitcherTestRunner",
            dependencies: ["LlamaSwitcherCore"],
            path: "Tests/LlamaSwitcherTestRunner"
        )
    ],
    swiftLanguageModes: [.v6]
)
