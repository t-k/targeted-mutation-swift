import Foundation
import Testing
@testable import TMTCore

private final class BundleMarker {}

/// Finds the CLI built together with the running tests. No other build directory is searched, because a stale CLI there
/// could pass the tests without containing the change.
func builtCLI() throws -> URL {
    try commandLineTool(in: testProductDirectories())
}

/// The build directory of the running tests. The CLI sits next to the test bundle, or next to the test executable on Linux.
func testProductDirectories() -> [URL] {
    #if os(macOS)
    [Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()]
    #else
    [URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()]
    #endif
}

func commandLineTool(in directories: [URL]) throws -> URL {
    let candidates = directories.map { $0.appendingPathComponent("targeted-mutation-swift") }
    guard let tool = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
        throw TMTError("The CLI built with these tests was not found; build it with the same options. Searched: "
            + candidates.map(\.path).joined(separator: ", "))
    }
    return tool
}
