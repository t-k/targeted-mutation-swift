import CTMTProcess
import Foundation

public enum Interruptions {
    public static func install() { tmt_install_interrupt_handlers() }
    public static var requested: Bool { tmt_interrupted() != 0 }
}

struct CommandResult: Sendable {
    let code: Int32
    let signal: Int32
    let timedOut: Bool
    let output: String
    var success: Bool { code == 0 && signal == 0 && !timedOut }
    var brief: String { String(output.suffix(4000)).trimmingCharacters(in: .whitespacesAndNewlines) }
}

struct ProcessRunner: Sendable {
    func run(_ executable: String, _ arguments: [String], at root: URL, timeout: Double,
             environment extra: [String: String] = [:]) throws -> CommandResult {
        var environment = ProcessInfo.processInfo.environment
        environment = environment.filter { !$0.key.hasPrefix("TMT_SWIFT_RUN_") }
        for (key, value) in extra { environment[key] = value }
        environment["NO_COLOR"] = "1"
        environment["TERM"] = "dumb"
        let args = ([executable] + arguments).map { strdup($0) }
        let vars = environment.map { strdup("\($0.key)=\($0.value)") }
        defer { (args + vars).forEach { free($0) } }
        guard !args.contains(nil), !vars.contains(nil) else { throw TMTError("Could not allocate process arguments") }
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: log) }
        let result = tmt_run_process(executable, args + [nil], vars + [nil], root.path, log.path,
            UInt64((min(max(timeout, 0.001), 86_400) * 1000).rounded(.up)))
        if result.error != 0 {
            throw TMTError("Could not run \(executable): \(String(cString: strerror(result.error)))")
        }
        let handle = try FileHandle(forReadingFrom: log)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        if length > 64 * 1024 * 1024 {
            throw TMTError("Command produced more than 64 MiB of output")
        }
        try handle.seek(toOffset: 0)
        let bytes = try handle.readToEnd() ?? Data()
        return CommandResult(code: result.code, signal: result.signal, timedOut: result.timed_out != 0,
                             output: String(decoding: bytes, as: UTF8.self))
    }
}

enum TestState: Sendable {
    case passed, failed, timedOut, unconfirmed
}

struct TestResult: Sendable {
    let state: TestState
    let inventory: [String]
    let failedTests: [String]
    let detail: String

    static func parse(_ result: CommandResult) -> TestResult {
        var inventory: [String] = []
        var failures: [String] = []
        var completedFramework = false
        for line in result.output.split(whereSeparator: \.isNewline) {
            if line.contains("Executed ") && line.contains(" test") && line.contains(" with ") && line.contains(" failure") {
                completedFramework = true
            }
            if line.contains(" Test run with ") { completedFramework = true }
            if line.hasPrefix("Test Case '"), let closing = line.dropFirst(11).firstIndex(of: "'") {
                let key = "xctest:" + line[line.index(line.startIndex, offsetBy: 11)..<closing]
                let end = line[line.index(after: closing)...]
                if end.hasPrefix(" passed") || end.hasPrefix(" failed") || end.hasPrefix(" skipped") {
                    inventory.append(key + (end.hasPrefix(" skipped") ? ":skipped" : ""))
                    if end.hasPrefix(" failed") { failures.append(key) }
                }
            }
            if line.hasPrefix("✔ Test ") || line.hasPrefix("✘ Test ") || line.hasPrefix("↷ Test ") {
                let body = line.dropFirst(7)
                for marker in [" passed after ", " failed after ", " skipped"] {
                    guard let at = body.range(of: marker), !body[..<at.lowerBound].hasSuffix("argument") else { continue }
                    let name = String(body[..<at.lowerBound])
                    guard !name.isEmpty, !name.hasPrefix("run with ") else { continue }
                    let key = "swift-testing:" + name
                    inventory.append(key + (marker == " skipped" ? ":skipped" : ""))
                    if marker == " failed after " { failures.append(key) }
                    break
                }
            }
        }
        let state: TestState
        if result.timedOut { state = .timedOut }
        else if !result.success, !failures.isEmpty, result.signal == 0 { state = .failed }
        else if result.success, !inventory.isEmpty, inventory.contains(where: { !$0.hasSuffix(":skipped") }),
                failures.isEmpty, completedFramework { state = .passed }
        else { state = .unconfirmed }
        return TestResult(state: state, inventory: inventory.sorted(), failedTests: failures.sorted(), detail: result.brief)
    }
}

public struct XcodeConfiguration: Sendable {
    public let container: String
    public let scheme: String
    public let destination: String

    public init(container: String, scheme: String, destination: String) {
        self.container = container
        self.scheme = scheme
        self.destination = destination
    }
}

struct Backend: Sendable {
    let swift: String
    let xcode: XcodeConfiguration?
    let filter: String?
    let buildTimeout: Double
    let testTimeout: Double
    let buildJobs: Int
    let swiftBuildSystem: String?
    let runner = ProcessRunner()

    private func swiftArgs(_ subcommand: String, lane: Lane) -> [String] {
        var arguments = [subcommand, "--package-path", lane.project.path, "--scratch-path", lane.build.path, "--jobs", String(buildJobs)]
        if let swiftBuildSystem { arguments += ["--build-system", swiftBuildSystem] }
        return arguments
    }

    func build(_ lane: Lane) throws -> CommandResult {
        try runner.run(swift, swiftArgs("build", lane: lane) + ["--build-tests"], at: lane.project, timeout: buildTimeout)
    }

    func test(_ lane: Lane, environment: [String: String] = [:]) throws -> TestResult {
        if let xcode { return try xcodeTest(xcode, lane: lane) }
        var args = swiftArgs("test", lane: lane) + ["--skip-build"]
        if let filter { args += ["--filter", filter] }
        return TestResult.parse(try runner.run(swift, args, at: lane.project,
            timeout: testTimeout, environment: environment))
    }

    private func xcodeTest(_ config: XcodeConfiguration, lane: Lane) throws -> TestResult {
        let bundle = lane.root.appendingPathComponent("result-\(UUID().uuidString).xcresult")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let container = config.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
        var args = ["xcodebuild", "test", container, config.container, "-scheme", config.scheme,
                    "-destination", config.destination, "-derivedDataPath", lane.build.path,
                    "-resultBundlePath", bundle.path, "-parallel-testing-enabled", "NO", "-jobs", String(buildJobs)]
        if let filter { args.append("-only-testing:\(filter)") }
        let results = try runner.run("/usr/bin/xcrun", args, at: lane.project, timeout: buildTimeout + testTimeout)
        if results.timedOut { return TestResult(state: .timedOut, inventory: [], failedTests: [], detail: results.brief) }
        let summary = try runner.run("/usr/bin/xcrun", ["xcresulttool", "get", "test-results", "summary", "--path", bundle.path],
                                     at: lane.project, timeout: 30)
        guard summary.success, let metrics = try? JSONDecoder().decode(XcodeSummary.self, from: Data(summary.output.utf8)) else {
            return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: results.brief)
        }
        let inventoryRun = try runner.run("/usr/bin/xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", bundle.path],
                                          at: lane.project, timeout: 30)
        guard inventoryRun.success,
              let testTree = try? JSONDecoder().decode(XcodeTestTree.self, from: Data(inventoryRun.output.utf8))
        else { return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: results.brief) }
        let cases = testTree.testNodes.flatMap(\.testCases)
        let inventory = cases.compactMap { node -> String? in
            guard let id = node.nodeIdentifier else { return nil }
            return "xcode:" + id + (node.result == "Skipped" ? ":skipped" : "")
        }.sorted()
        let failures = metrics.testFailures.map { "xcode:" + $0.testIdentifierString }
        let tested = metrics.passedTests + metrics.failedTests
        let state: TestState = tested == 0 || inventory.isEmpty ? .unconfirmed :
            results.success && metrics.failedTests == 0 ? .passed :
            !results.success && !failures.isEmpty ? .failed : .unconfirmed
        return TestResult(state: state, inventory: inventory, failedTests: failures.sorted(), detail: results.brief)
    }
}

private struct XcodeSummary: Decodable {
    let passedTests: Int
    let failedTests: Int
    let skippedTests: Int
    let testFailures: [Failure]

    struct Failure: Decodable { let testIdentifierString: String }
}

private struct XcodeTestTree: Decodable {
    let testNodes: [Node]

    struct Node: Decodable {
        let nodeType: String
        let nodeIdentifier: String?
        let result: String?
        let children: [Node]?

        var testCases: [Node] {
            if nodeType == "Test Case" { return [self] }
            return children?.flatMap(\.testCases) ?? []
        }
    }
}

enum BuildClassifier {
    static func verdict(_ result: CommandResult, file: String) -> Verdict {
        if result.timedOut { return .timeout }
        guard result.signal == 0, !result.success else { return .buildError }
        let filename = (file as NSString).lastPathComponent
        if result.output.split(whereSeparator: \.isNewline).contains(where: {
            $0.contains("/\(filename):") && $0.contains(": error:")
        }) { return .nonViable }
        return .buildError
    }
}
