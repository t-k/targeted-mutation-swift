import Foundation
import PackagePlugin

@main
struct TMTPlugin: CommandPlugin {
    func performCommand(context: PluginContext, arguments: [String]) async throws {
        let tool = try context.tool(named: "targeted-mutation-swift")
        let process = Process()
        process.executableURL = tool.url
        process.currentDirectoryURL = context.package.directoryURL
        process.arguments = arguments.isEmpty ? ["analyze", context.package.directoryURL.path] : arguments
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw PluginExitError(code: process.terminationStatus)
        }
    }
}

private struct PluginExitError: Error, CustomStringConvertible {
    let code: Int32
    var description: String { "targeted-mutation-swift exited with status \(code)" }
}
