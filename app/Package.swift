// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Lifeboat",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Lifeboat", targets: ["Lifeboat"]),
    ],
    targets: [
        // Everything that can be tested without a window: environment and
        // scratch guards, the script runner, the Firebase layer and the flow.
        .target(name: "LifeboatCore"),
        // The SwiftUI app.
        .executableTarget(name: "Lifeboat", dependencies: ["LifeboatCore"]),
        .testTarget(name: "LifeboatCoreTests", dependencies: ["LifeboatCore"]),
    ]
)
