// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "GaddlyUI",
    platforms: [.macOS(.v14)],
    products: [.library(name: "GaddlyUI", targets: ["GaddlyUI"])],
    targets: [.target(name: "GaddlyUI")]
)
