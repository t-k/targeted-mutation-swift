// swift-tools-version: 6.0
import Foundation
import PackageDescription

let host = ProcessInfo.processInfo.environment["TMT_SWIFT_HOST_LIB"]
let syntax: [Target.Dependency] = host == nil ? [
    .product(name: "SwiftSyntax", package: "swift-syntax"),
    .product(name: "SwiftParser", package: "swift-syntax"),
    .product(name: "SwiftOperators", package: "swift-syntax")
] : []
let swiftFlags: [SwiftSetting]? = host.map { [.unsafeFlags(["-I", $0])] }
let linkFlags: [LinkerSetting]? = host.map {
    [.unsafeFlags(["-L", $0, "-Xlinker", "-rpath", "-Xlinker", $0])]
}

let package = Package(
    name: "targeted-mutation-swift",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "targeted-mutation-swift", targets: ["TMTCLI"])],
    dependencies: host == nil ? [
        .package(url: "https://github.com/swiftlang/swift-syntax.git", exact: "602.0.0")
    ] : [],
    targets: [
        .target(name: "CTMTProcess"),
        .target(name: "TMTCore", dependencies: ["CTMTProcess"] + syntax,
                swiftSettings: swiftFlags, linkerSettings: linkFlags),
        .executableTarget(name: "TMTCLI", dependencies: ["TMTCore"],
                          swiftSettings: swiftFlags, linkerSettings: linkFlags),
        .testTarget(name: "TMTCoreTests", dependencies: ["TMTCore"],
                    swiftSettings: swiftFlags, linkerSettings: linkFlags)
    ]
)
