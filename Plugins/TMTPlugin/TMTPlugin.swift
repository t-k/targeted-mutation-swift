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
        process.standardOutput = FileHandle.standardOutput
        process.standardError = FileHandle.standardError
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            throw PluginExitError(code: process.terminationStatus)
        }
    }
}

private struct PluginExitError: Error, CustomStringConvertible {
    let code: Int32
    var description: String {
        switch code {
        case 2: "targeted-mutation-swift exited with status 2 (a gate failed: gaps, unreached edits, or score)"
        case 3: "targeted-mutation-swift exited with status 3 (incomplete campaign, or nothing was judged)"
        default: "targeted-mutation-swift exited with status \(code)"
        }
    }
}
