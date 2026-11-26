import CTMTProcess
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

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
        environment = environment.filter { !$0.key.hasPrefix("TMT_SWIFT_RUN_") && !$0.key.hasPrefix("TEST_RUNNER_TMT_SWIFT_RUN_") }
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
        if result.output_exceeded != 0 {
            throw TMTError("Command produced more than 64 MiB of output")
        }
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
    case passed, failed, crashed, timedOut, nonViable, unconfirmed
}

struct TestResult: Sendable {
    let state: TestState
    let inventory: [String]
    let failedTests: [String]
    let detail: String

    private struct SwiftTestingRecord: Decodable {
        struct Message: Decodable {
            let symbol: String?
            let text: String?
        }
        struct Payload: Decodable {
            let id: String?
            let kind: String?
            let testID: String?
            let messages: [Message]?
        }
        let kind: String
        let payload: Payload
    }

    static func parse(_ result: CommandResult, eventStream: Data? = nil) -> TestResult {
        var inventory: [String] = []
        var failures: [String] = []
        var swiftCount: Int?
        var xctestCount: Int?
        var xctestRootEnded = false
        var swiftFailed = false
        var xcFailed = false
        var usedEventStream = false
        var swiftEventCompleted = false

        if let eventStream, !eventStream.isEmpty {
            let decoder = JSONDecoder()
            var functionIDs: Set<String> = []
            var eventInventory: [String] = []
            var eventFailures: [String] = []
            var sawRunEnded = false
            var streamFailed = false
            var parseOK = true
            for rawLine in eventStream.split(separator: 10) where !rawLine.isEmpty {
                guard let record = try? decoder.decode(SwiftTestingRecord.self, from: Data(rawLine)) else {
                    parseOK = false
                    break
                }
                if record.kind == "test", record.payload.kind == "function", let id = record.payload.id {
                    functionIDs.insert(id)
                } else if record.kind == "event" {
                    switch record.payload.kind {
                    case "testEnded":
                        if let testID = record.payload.testID, functionIDs.contains(testID) {
                            let symbols = Set((record.payload.messages ?? []).compactMap(\.symbol))
                            let key = "swift-testing:" + testID
                            if symbols.contains("skip") {
                                eventInventory.append(key + ":skipped")
                            } else {
                                eventInventory.append(key)
                                if symbols.contains("fail") { eventFailures.append(key) }
                            }
                        }
                    case "testSkipped":
                        if let testID = record.payload.testID, functionIDs.contains(testID) {
                            eventInventory.append("swift-testing:" + testID + ":skipped")
                        }
                    case "runEnded":
                        sawRunEnded = true
                        let symbols = Set((record.payload.messages ?? []).compactMap(\.symbol))
                        if symbols.contains("fail") { streamFailed = true }
                    default:
                        break
                    }
                }
            }
            if parseOK, sawRunEnded, !functionIDs.isEmpty || !eventInventory.isEmpty {
                usedEventStream = true
                swiftEventCompleted = true
                inventory += eventInventory
                failures += eventFailures
                swiftCount = functionIDs.count
                swiftFailed = streamFailed || !eventFailures.isEmpty
            }
        }

        for line in result.output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Test Suite 'All tests' ") || text.hasPrefix("Test Suite 'Selected tests' ") {
                xctestRootEnded = text.contains("' passed at ") || text.contains("' failed at ")
                if xctestRootEnded { xcFailed = text.contains("' failed at ") }
            }
            if xctestRootEnded, text.hasPrefix("Executed "), let count = text.split(separator: " ").dropFirst().first {
                xctestCount = Int(count)
                xctestRootEnded = false
            }
            if !usedEventStream, text.hasPrefix("✔ Test run with ") || text.hasPrefix("✘ Test run with ") {
                swiftCount = text.split(separator: " ").dropFirst(4).first.flatMap { Int($0) }
                swiftFailed = text.hasPrefix("✘")
            }
            if line.hasPrefix("Test Case '"), let closing = line.dropFirst(11).firstIndex(of: "'") {
                let key = "xctest:" + line[line.index(line.startIndex, offsetBy: 11)..<closing]
                let end = line[line.index(after: closing)...]
                if end.hasPrefix(" passed") || end.hasPrefix(" failed") || end.hasPrefix(" skipped") {
                    inventory.append(key + (end.hasPrefix(" skipped") ? ":skipped" : ""))
                    if end.hasPrefix(" failed") { failures.append(key) }
                }
            }
            if !usedEventStream, line.hasPrefix("✔ Test ") || line.hasPrefix("✘ Test ") || line.hasPrefix("↷ Test ") {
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
        let names = Dictionary(grouping: inventory) { $0.hasPrefix("xctest:") }
        let xcNamed = names[true]?.count ?? 0
        let swiftNamed = names[false]?.count ?? 0
        let completed = (xctestCount != nil || swiftCount != nil || swiftEventCompleted) &&
            xcNamed == (xctestCount ?? 0) && swiftNamed == (swiftCount ?? 0) &&
            Set(inventory).count == inventory.count
        let state: TestState
        let trapSignals: Set<Int32> = [SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGSEGV]
        let suiteStarted = result.output.contains("◇ Test run started.") ||
            result.output.contains("Test Suite 'All tests' started") ||
            result.output.contains("Test Suite 'Selected tests' started") ||
            result.output.contains("Test Case '") ||
            result.output.contains("◇ Test ")
        let traceWriteFailed = result.output.contains("Could not write targeted-mutation-swift trace")
        let runtimeTrap = !completed && suiteStarted && !result.success && !traceWriteFailed && (
            trapSignals.contains(result.signal) ||
            result.output.contains("Fatal error:") ||
            result.output.contains("Swift runtime failure:")
        )
        if result.timedOut { state = .timedOut }
        else if completed, !result.success, !failures.isEmpty, result.signal == 0,
                failures.allSatisfy({ $0.hasPrefix("xctest:") ? xcFailed : swiftFailed }) { state = .failed }
        else if completed, result.success, inventory.contains(where: { !$0.hasSuffix(":skipped") }),
                failures.isEmpty, !xcFailed, !swiftFailed { state = .passed }
        else if runtimeTrap {
            state = .crashed
            if failures.isEmpty { failures.append("runtime-trap") }
        }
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
        if let xcode {
            return try lane.withRestoredCheckout {
                let container = xcode.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
                let args = ["xcodebuild", "build-for-testing", container, xcode.container, "-scheme", xcode.scheme,
                            "-destination", xcode.destination, "-derivedDataPath", lane.build.path, "-jobs", String(buildJobs)]
                return try runner.run("/usr/bin/xcrun", args, at: lane.project, timeout: buildTimeout)
            }
        }
        return try runner.run(swift, swiftArgs("build", lane: lane) + ["--build-tests"], at: lane.project, timeout: buildTimeout)
    }

    func test(_ lane: Lane, environment: [String: String] = [:], editedFile: String? = nil) throws -> TestResult {
        try lane.withRestoredCheckout {
            if let xcode { return try xcodeTest(xcode, lane: lane, environment: environment, editedFile: editedFile) }
            let eventLog = lane.root.appendingPathComponent("events-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: eventLog) }
            var args = swiftArgs("test", lane: lane) + ["--skip-build", "--event-stream-output-path", eventLog.path]
            if let filter { args += ["--filter", filter] }
            let cmd = try runner.run(swift, args, at: lane.project, timeout: testTimeout, environment: environment)
            let streamData: Data?
            if let handle = try? FileHandle(forReadingFrom: eventLog) {
                defer { try? handle.close() }
                let length = (try? handle.seekToEnd()) ?? 0
                if length > 64 * 1024 * 1024 {
                    throw TMTError("Swift Testing event stream exceeded 64 MiB")
                }
                try? handle.seek(toOffset: 0)
                streamData = try? handle.readToEnd()
            } else {
                streamData = nil
            }
            return TestResult.parse(cmd, eventStream: streamData)
        }
    }

    func compiledXcodeFiles(_ lane: Lane) -> Set<String> {
        let build = lane.build.appendingPathComponent("Build/Intermediates.noindex")
        guard let entries = FileManager.default.enumerator(at: build, includingPropertiesForKeys: nil) else { return [] }
        var paths: Set<String> = []
        for case let file as URL in entries where file.pathExtension == "SwiftFileList" {
            guard let contents = try? String(contentsOf: file, encoding: .utf8) else { continue }
            for entry in contents.split(whereSeparator: \.isNewline) {
                var filename = String(entry)
                if filename.first == "\"", filename.last == "\"" { filename = String(filename.dropFirst().dropLast()) }
                let decoded = filename.replacingOccurrences(of: "\\ ", with: " ")
                if let relative = Workspace.relative(Workspace.canonical(URL(fileURLWithPath: decoded)), to: lane.project) {
                    paths.insert(relative)
                }
            }
        }
        return paths
    }

    private func xcodeTest(_ config: XcodeConfiguration, lane: Lane, environment: [String: String], editedFile: String?) throws -> TestResult {
        let bundle = lane.root.appendingPathComponent("result-\(UUID().uuidString).xcresult")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let container = config.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
        var args = ["xcodebuild", "test-without-building", container, config.container, "-scheme", config.scheme,
                    "-destination", config.destination, "-derivedDataPath", lane.build.path,
                    "-resultBundlePath", bundle.path, "-parallel-testing-enabled", "NO"]
        if let filter { args.append("-only-testing:\(filter)") }
        var forwarded: [String: String] = [:]
        for (key, value) in environment {
            forwarded[key] = value
            if key.hasPrefix("TMT_SWIFT_RUN_") { forwarded["TEST_RUNNER_\(key)"] = value }
        }
        let results = try runner.run("/usr/bin/xcrun", args, at: lane.project, timeout: testTimeout, environment: forwarded)
        if results.timedOut { return TestResult(state: .timedOut, inventory: [], failedTests: [], detail: results.brief) }
        let trapSignals: Set<Int32> = [SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGSEGV]
        let traceWriteFailed = results.output.contains("Could not write targeted-mutation-swift trace")
        let suiteStarted = results.output.contains("Test Suite '") || results.output.contains("Test Case '") ||
            results.output.contains("◇ Test run started.")
        let xcodeTrap = !results.success && !traceWriteFailed && suiteStarted && (
            trapSignals.contains(results.signal) ||
            results.output.contains("Fatal error:") ||
            results.output.contains("Swift runtime failure:")
        )
        func classifyUnconfirmed() -> TestResult {
            if let editedFile, BuildClassifier.verdict(results, file: editedFile, projectRoot: lane.project) == .nonViable {
                return TestResult(state: .nonViable, inventory: [], failedTests: [], detail: results.brief)
            }
            if xcodeTrap {
                return TestResult(state: .crashed, inventory: [], failedTests: ["runtime-trap"], detail: results.brief)
            }
            return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: results.brief)
        }
        guard results.signal == 0 else {
            return classifyUnconfirmed()
        }
        let summary = try runner.run("/usr/bin/xcrun", ["xcresulttool", "get", "test-results", "summary", "--path", bundle.path],
                                     at: lane.project, timeout: 30)
        guard summary.success, let metrics = try? JSONDecoder().decode(XcodeSummary.self, from: Data(summary.output.utf8)) else {
            return classifyUnconfirmed()
        }
        let inventoryRun = try runner.run("/usr/bin/xcrun", ["xcresulttool", "get", "test-results", "tests", "--path", bundle.path],
                                          at: lane.project, timeout: 30)
        guard inventoryRun.success,
              let testTree = try? JSONDecoder().decode(XcodeTestTree.self, from: Data(inventoryRun.output.utf8))
        else { return classifyUnconfirmed() }
        let cases = testTree.testNodes.flatMap(\.testCases)
        let inventory = cases.compactMap { node -> String? in
            guard let id = node.nodeIdentifier else { return nil }
            return "xcode:" + id + (node.result == "Skipped" ? ":skipped" : "")
        }.sorted()
        let failures = metrics.testFailures.map { "xcode:" + $0.testIdentifierString }
        let tested = metrics.passedTests + metrics.failedTests
        let totalReported = tested + metrics.skippedTests
        if tested == 0 || inventory.isEmpty || inventory.count != totalReported || Set(inventory).count != inventory.count {
            return classifyUnconfirmed()
        }
        let state: TestState = results.success && metrics.failedTests == 0 ? .passed :
            !results.success && !failures.isEmpty ? .failed :
            xcodeTrap ? .crashed : .unconfirmed
        let outFailures = state == .crashed && failures.isEmpty ? ["runtime-trap"] : failures.sorted()
        return TestResult(state: state, inventory: inventory, failedTests: outFailures, detail: results.brief)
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
    private static func pathPrefixes(for projectRoot: URL) -> [String] {
        var set: Set<String> = []
        for url in [projectRoot, Workspace.canonical(projectRoot)] {
            let p = url.path.hasSuffix("/") ? url.path : url.path + "/"
            set.insert(p)
            if p.hasPrefix("/private/") { set.insert(String(p.dropFirst("/private".count))) }
        }
        return Array(set)
    }

    static func verdict(_ result: CommandResult, file: String, projectRoot: URL? = nil) -> Verdict {
        if result.timedOut { return .timeout }
        guard result.signal == 0, !result.success else { return .buildError }
        let normalizedFile = file.hasPrefix("/") ? String(file.dropFirst()) : file
        let prefixes = projectRoot.map(pathPrefixes) ?? []
        for line in result.output.split(whereSeparator: \.isNewline) where line.contains(": error:") {
            if !prefixes.isEmpty {
                if prefixes.contains(where: { line.contains($0) }) && line.contains(".swift:") {
                    return .nonViable
                }
            } else {
                let filename = (normalizedFile as NSString).lastPathComponent
                if line.contains("/\(normalizedFile):") || (!normalizedFile.contains("/") && line.contains("/\(filename):")) {
                    return .nonViable
                }
            }
        }
        return .buildError
    }

    static func failedFiles(in output: String, projectRoot: URL, candidates: Set<String>) -> Set<String> {
        let prefixes = pathPrefixes(for: projectRoot)
        var matched: Set<String> = []
        for line in output.split(whereSeparator: \.isNewline) where line.contains(": error:") {
            for file in candidates where prefixes.contains(where: { line.contains($0 + file + ":") }) {
                matched.insert(file)
            }
        }
        return matched
    }
}
