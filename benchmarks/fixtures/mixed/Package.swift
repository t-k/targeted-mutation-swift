// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Rules", targets: [
    .target(name: "Rules"),
    .testTarget(name: "RulesTests", dependencies: ["Rules"])
])
