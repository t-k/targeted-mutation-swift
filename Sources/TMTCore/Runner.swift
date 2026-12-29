import CTMTProcess
import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

private final class InterruptionTestState: @unchecked Sendable {
    static let shared = InterruptionTestState()
    private let lock = NSLock()
    private var overrideValue: Bool?
    func get() -> Bool? {
        lock.lock()
        defer { lock.unlock() }
        return overrideValue
    }
    func set(_ value: Bool?) {
        lock.lock()
        overrideValue = value
        lock.unlock()
    }
}

public enum Interruptions {
    public static func install() { tmt_install_interrupt_handlers() }
    public static var requested: Bool {
        if let overrideValue = InterruptionTestState.shared.get() { return overrideValue }
        return tmt_interrupted() != 0
    }
    public static var signal: Int32 {
        if InterruptionTestState.shared.get() != nil { return 0 }
        return tmt_interrupt_signal()
    }
    public static func exitCode(forSignal sig: Int32) -> Int32 {
        sig > 0 ? 128 + sig : 130
    }
    public static func signalName(forSignal sig: Int32) -> String? {
        switch sig {
        case 0: return nil
        case SIGINT: return "SIGINT"
        case SIGTERM: return "SIGTERM"
        default: return "signal \(sig)"
        }
    }
    public static var exitCode: Int32 {
        exitCode(forSignal: signal)
    }
    public static var signalName: String? {
        signalName(forSignal: signal)
    }
    static func setTestingOverride(_ value: Bool?) {
        InterruptionTestState.shared.set(value)
    }
}

final class EscalationCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var escalatedTotal = 0
    private var exitedTotal = 0
    func record(exitedDuringGrace: Bool = false, escalated: Bool = false) {
        guard exitedDuringGrace || escalated else { return }
        lock.lock()
        if exitedDuringGrace { exitedTotal += 1 }
        if escalated { escalatedTotal += 1 }
        lock.unlock()
    }
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return escalatedTotal
    }
    var exitedCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return exitedTotal
    }
}

final class AbnormalExitHookRunner: @unchecked Sendable {
    let command: String
    let timeout: Double
    private let lock = NSLock()
    private var totalRuns = 0
    private var recordedWarnings: [String] = []

    init(command: String, timeout: Double = 30.0) {
        self.command = command
        self.timeout = min(60.0, max(5.0, timeout))
    }

    static func reason(command result: CommandResult, parsed: TestResult? = nil) -> String? {
        if result.timedOut || parsed?.state == .timedOut { return "timeout" }
        if result.signal != 0 { return "signal-\(result.signal)" }
        if parsed?.state == .crashed { return "crash" }
        return nil
    }

    func runIfAbnormal(command result: CommandResult, parsed: TestResult, at root: URL) {
        guard !Interruptions.requested, let reason = Self.reason(command: result, parsed: parsed) else { return }
        run(reason: reason, at: root)
    }

    func run(reason: String, at root: URL) {
        guard !Interruptions.requested else { return }
        lock.lock()
        totalRuns += 1
        lock.unlock()
        do {
            let hookResult = try ProcessRunner().run(
                "/bin/sh", ["-c", command], at: root, timeout: timeout,
                environment: ["TMT_ABNORMAL_EXIT_REASON": reason]
            )
            if !hookResult.success {
                let detail = hookResult.brief.isEmpty ? "exit=\(hookResult.code) signal=\(hookResult.signal) timedOut=\(hookResult.timedOut)" : hookResult.brief
                recordWarning("after_abnormal_exit hook failed (\(reason)): \(Reporting.safe(String(detail.prefix(200))))")
            }
        } catch {
            if !Interruptions.requested {
                recordWarning("after_abnormal_exit hook failed (\(reason)): \(Reporting.safe(String(describing: error)))")
            }
        }
    }

    private func recordWarning(_ message: String) {
        lock.lock()
        if !recordedWarnings.contains(message) {
            recordedWarnings.append(message)
        }
        lock.unlock()
    }

    var runs: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalRuns
    }

    var warnings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedWarnings
    }
}

final class FailedTrialHookRunner: @unchecked Sendable {
    let command: String
    let timeout: Double
    private let lock = NSLock()
    private var totalRuns = 0
    private var recordedWarnings: [String] = []

    init(command: String, timeout: Double = 30.0) {
        self.command = command
        self.timeout = min(60.0, max(5.0, timeout))
    }

    static func outcome(command result: CommandResult, parsed: TestResult) -> String? {
        if parsed.state == .passed { return nil }
        if result.timedOut || parsed.state == .timedOut { return "timeout" }
        if result.signal != 0 { return "signal-\(result.signal)" }
        switch parsed.state {
        case .failed: return "failed"
        case .crashed: return "crash"
        case .nonViable: return "non-viable"
        case .unconfirmed: return "unconfirmed"
        case .passed, .timedOut: return nil
        }
    }

    func runIfFailed(command result: CommandResult, parsed: TestResult, at root: URL) {
        guard !Interruptions.requested, let outcome = Self.outcome(command: result, parsed: parsed) else { return }
        run(outcome: outcome, at: root)
    }

    func run(outcome: String, at root: URL) {
        guard !Interruptions.requested else { return }
        lock.lock()
        totalRuns += 1
        lock.unlock()
        do {
            let hookResult = try ProcessRunner().run(
                "/bin/sh", ["-c", command], at: root, timeout: timeout,
                environment: ["TMT_TRIAL_OUTCOME": outcome]
            )
            if !hookResult.success {
                let detail = hookResult.brief.isEmpty ? "exit=\(hookResult.code) signal=\(hookResult.signal) timedOut=\(hookResult.timedOut)" : hookResult.brief
                recordWarning("after_failed_trial hook failed (\(outcome)): \(Reporting.safe(String(detail.prefix(200))))")
            }
        } catch {
            if !Interruptions.requested {
                recordWarning("after_failed_trial hook failed (\(outcome)): \(Reporting.safe(String(describing: error)))")
            }
        }
    }

    private func recordWarning(_ message: String) {
        lock.lock()
        if !recordedWarnings.contains(message) {
            recordedWarnings.append(message)
        }
        lock.unlock()
    }

    var runs: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalRuns
    }

    var warnings: [String] {
        lock.lock()
        defer { lock.unlock() }
        return recordedWarnings
    }
}

struct CommandResult: Sendable {
    let code: Int32
    let signal: Int32
    let timedOut: Bool
    let output: String
    let sigkillEscalated: Bool
    let exitedDuringGrace: Bool
    init(code: Int32, signal: Int32, timedOut: Bool, output: String,
         sigkillEscalated: Bool = false, exitedDuringGrace: Bool = false) {
        self.code = code
        self.signal = signal
        self.timedOut = timedOut
        self.output = output
        self.sigkillEscalated = sigkillEscalated
        self.exitedDuringGrace = exitedDuringGrace
    }
    var success: Bool { code == 0 && signal == 0 && !timedOut }
    var brief: String { Self.summarize(output, limit: 4000) }

    static func summarize(_ output: String, limit: Int = 4000) -> String {
        let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count > limit else { return trimmed }
        let tail = String(trimmed.suffix(limit)).trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = trimmed.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        // The reason for a crash outranks earlier assertion failures, and its backtrace can fill the whole tail.
        let crashIndex = RuntimeTrap.mayBeReported(in: trimmed) ? lines.firstIndex { RuntimeTrap.isReportLine($0) } : nil
        guard let errorIndex = crashIndex ?? lines.firstIndex(where: { isToolErrorLine($0) }) else {
            return tail
        }
        let errorLine = String(lines[errorIndex])
        if tail.contains(errorLine) {
            return tail
        }
        let separator = "\n... (truncated) ...\n"
        let headBudget = max(256, min(1800, limit / 2 - separator.count))
        var headLines: [String] = []
        var used = 0
        for idx in errorIndex..<lines.endIndex {
            let line = String(lines[idx])
            let add = (headLines.isEmpty ? 0 : 1) + line.count
            if !headLines.isEmpty && used + add > headBudget { break }
            if headLines.isEmpty && line.count > headBudget {
                headLines.append(String(line.prefix(headBudget)))
                used = headBudget
                break
            }
            headLines.append(line)
            used += add
            if idx >= errorIndex + 6 { break }
        }
        let head = headLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        let tailBudget = max(256, limit - head.count - separator.count)
        let shortTail = String(trimmed.suffix(tailBudget)).trimmingCharacters(in: .whitespacesAndNewlines)
        return head + separator + shortTail
    }

    static func isDiagnosticErrorLine(_ line: Substring) -> Bool {
        RuntimeTrap.isReportLine(line) || isToolErrorLine(line)
    }

    private static func isToolErrorLine(_ line: Substring) -> Bool {
        if line.contains(": error:") || line.contains(": fatal error:") { return true }
        if line.contains(RuntimeTrap.exitSignalPrefix) { return true }
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        return trimmed.hasPrefix("error:") || trimmed.hasPrefix("fatal error:")
    }
}

struct ProcessHeartbeat: Sendable {
    let interval: Double
    let onTick: @Sendable (_ elapsed: Double, _ activity: String?) -> Void
}

final class BuildLogWriter: @unchecked Sendable {
    private let url: URL
    private let handle: FileHandle
    private let lock = NSLock()
    private var isClosed = false

    init(url: URL) throws {
        self.url = url
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw TMTError("Could not open build log: \(url.path)") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            close(descriptor)
            throw TMTError("Build log must be a regular file owned by the current user: \(url.path)")
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else {
            close(descriptor)
            throw TMTError("Build log is already in use: \(url.path)")
        }
        guard ftruncate(descriptor, 0) == 0 else {
            close(descriptor)
            throw TMTError("Could not truncate build log: \(url.path)")
        }
        self.handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    func closeLog() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        _ = flock(handle.fileDescriptor, LOCK_UN)
        try? handle.close()
    }

    deinit { closeLog() }

    func append(phase: String, result: CommandResult) throws {
        let header = "=== [\(phase)] exit=\(result.code) signal=\(result.signal) timedOut=\(result.timedOut) ===\n"
        try appendRaw(header: header, body: result.output)
    }

    func appendFailure(phase: String, reason: String, partialOutput: String) throws {
        let header = "=== [\(phase)] failed: \(reason) ===\n"
        try appendRaw(header: header, body: partialOutput)
    }

    private func appendRaw(header: String, body: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let normalized = body.hasSuffix("\n") || body.isEmpty ? body : body + "\n"
        let data = Data((header + normalized + "\n").utf8)
        do {
            _ = try handle.seekToEnd()
            try handle.write(contentsOf: data)
            try handle.synchronize()
        } catch {
            throw TMTError("Could not write build log \(url.path): \(error)")
        }
    }
}

struct ProcessRunner: Sendable {
    func run(_ executable: String, _ arguments: [String], at root: URL, timeout: Double,
             killGrace: Double = 0,
             escalations: EscalationCounter? = nil,
             environment extra: [String: String] = [:], heartbeat: ProcessHeartbeat? = nil,
             onErrorLog: ((_ reason: String, _ partialOutput: String) throws -> Void)? = nil) throws -> CommandResult {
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
        let started = ContinuousClock.now
        let timerState = HeartbeatGuard()
        var timer: DispatchSourceTimer?
        if let heartbeat, heartbeat.interval > 0 {
            let source = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
            let ms = max(50, Int((heartbeat.interval * 1000).rounded()))
            source.schedule(deadline: .now() + .milliseconds(ms), repeating: .milliseconds(ms), leeway: .milliseconds(min(50, ms / 2)))
            source.setEventHandler {
                timerState.runIfActive {
                    let d = started.duration(to: .now).components
                    let elapsed = Double(d.seconds) + Double(d.attoseconds) / 1e18
                    let activity = Self.readLatestActivity(from: log)
                    heartbeat.onTick(elapsed, activity)
                }
            }
            source.resume()
            timer = source
        }
        defer {
            timerState.finish()
            timer?.cancel()
        }
        let graceMs = killGrace > 0 ? UInt64((min(killGrace, 300) * 1000).rounded(.up)) : 0
        let result = tmt_run_process(executable, args + [nil], vars + [nil], root.path, log.path,
            UInt64((min(max(timeout, 0.001), 86_400) * 1000).rounded(.up)), graceMs)
        escalations?.record(exitedDuringGrace: result.exited_during_grace != 0,
                            escalated: result.sigkill_escalated != 0)
        timerState.finish()
        timer?.cancel()
        if result.output_exceeded != 0 {
            let partial = Self.readBoundedTail(from: log, limit: 64 * 1024)
            try onErrorLog?("Command produced more than 64 MiB of output", partial)
            throw TMTError("Command produced more than 64 MiB of output")
        }
        if result.error != 0 {
            let reason = "Could not run \(executable): \(String(cString: strerror(result.error)))"
            let partial = Self.readBoundedTail(from: log, limit: 64 * 1024)
            try onErrorLog?(reason, partial)
            throw TMTError(reason)
        }
        let handle = try FileHandle(forReadingFrom: log)
        defer { try? handle.close() }
        let length = try handle.seekToEnd()
        if length > 64 * 1024 * 1024 {
            let partial = Self.readBoundedTail(from: log, limit: 64 * 1024)
            try onErrorLog?("Command produced more than 64 MiB of output", partial)
            throw TMTError("Command produced more than 64 MiB of output")
        }
        try handle.seek(toOffset: 0)
        let bytes = try handle.readToEnd() ?? Data()
        return CommandResult(code: result.code, signal: result.signal, timedOut: result.timed_out != 0,
                             output: String(decoding: bytes, as: UTF8.self),
                             sigkillEscalated: result.sigkill_escalated != 0,
                             exitedDuringGrace: result.exited_during_grace != 0)
    }

    private static func readBoundedTail(from log: URL, limit: UInt64) -> String {
        guard let handle = try? FileHandle(forReadingFrom: log) else { return "" }
        defer { try? handle.close() }
        guard let length = try? handle.seekToEnd(), length > 0 else { return "" }
        let offset = length > limit ? length - limit : 0
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.read(upToCount: Int(limit)), !data.isEmpty else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func extractActivity(from text: String) -> String? {
        let lines = text.split(whereSeparator: \.isNewline)
            .map { Reporting.safe(String($0)).trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !lines.isEmpty else { return nil }
        let markers = [
            "Resolve Package Graph", "Fetching from", "Updating from",
            "CompileSwift", "SwiftCompile", "CompileC", "EmitSwiftModule",
            "Linking", "Ld ", "CodeSign", "GenerateDSYMFile",
            "Building for ", "Compiling ", "ProcessInfoPlistFile", "CopySwiftLibs",
            "Build target ", "Analyze", "CreateBuildDirectory"
        ]
        if let matched = lines.last(where: { line in markers.contains(where: { line.contains($0) }) }) {
            return String(matched.prefix(120))
        }
        return lines.last.map { String($0.prefix(120)) }
    }

    private static func readLatestActivity(from log: URL) -> String? {
        let tail = readBoundedTail(from: log, limit: 8192)
        return tail.isEmpty ? nil : extractActivity(from: tail)
    }
}

private final class HeartbeatGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var finished = false
    func runIfActive(_ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        body()
    }
    func finish() {
        lock.lock()
        finished = true
        lock.unlock()
    }
}

/// Evidence that a test process was stopped by a Swift runtime trap.
///
/// `swift test` reports a child that died from a signal as its own exit code 1, so the signal alone is not enough.
enum RuntimeTrap {
    static let signals: Set<Int32> = [SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGSEGV]
    static let exitSignalPrefix = "Exited with unexpected signal code "
    // SIGBUS is 7 on Linux and 10 on Apple platforms. Accept both because the log can come from either.
    private static let reportedSignals: Set<Int> = [4, 5, 6, 7, 10, 11]
    private static let markers = ["Fatal error:", "Swift runtime failure:", "*** Program crashed:",
                                  "Precondition failed:", "Assertion failed:"]
    private static let bareMessages = ["Fatal error", "Precondition failed", "Assertion failed"]

    /// A child may log a trap before the test runner itself is killed by the OS.
    static func wasKilledExternally(_ result: CommandResult, checkOutput: Bool = true) -> Bool {
        if result.signal == SIGKILL || result.code == 128 + SIGKILL { return true }
        guard checkOutput, !result.success else { return false }
        var output = result.output
        let markers = ["unexpected signal code 9", "Killed by signal", "Killed process", "command failed due to signal 9"]
        guard output.withUTF8({ text in markers.contains { contains(text, Array($0.utf8)) } }) else { return false }
        // Match runner and kernel diagnostics, including a compiler child killed before the build finished.
        let pattern = #"(?m)^[ \t]*(?:error: )?(?:(?:Exited with )?unexpected signal code 9|Killed by signal (?:SIGKILL|9)|(?:compile|link) command failed due to signal 9(?: \(use -v to see invocation\))?|(?:\[[ 0-9.]+\] )?(?:Memory cgroup out of memory|Out of memory): Killed process [0-9]+(?: .*?)?)[ \t]*$"#
        return output.range(of: pattern, options: .regularExpression) != nil
    }

    static func isReported(in output: String) -> Bool {
        mayBeReported(in: output) && output.split(whereSeparator: \.isNewline).contains { isReportLine($0) }
    }

    /// Byte search that rules out ordinary logs, so multi-megabyte build output is not matched line by line.
    static func mayBeReported(in output: String) -> Bool {
        var output = output
        return output.withUTF8 { text in (markers + bareMessages).contains { contains(text, Array($0.utf8)) } }
    }

    private static func contains(_ text: UnsafeBufferPointer<UInt8>, _ phrase: [UInt8]) -> Bool {
        guard var cursor = text.baseAddress.map({ UnsafeRawPointer($0) }), let first = phrase.first else { return false }
        let end = cursor + text.count
        while cursor + phrase.count <= end,
              let hit = memchr(cursor, Int32(first), cursor.distance(to: end) - phrase.count + 1) {
            if memcmp(hit, phrase, phrase.count) == 0 { return true }
            cursor = UnsafeRawPointer(hit) + 1
        }
        return false
    }

    /// `precondition(false)` without a message prints "File.swift:3: Precondition failed" with no trailing colon.
    /// That form must end the line and follow the location, so prose containing the words does not match.
    static func isReportLine(_ line: Substring) -> Bool {
        if markers.contains(where: { line.contains($0) }) { return true }
        let text = line.trimmingCharacters(in: .whitespaces)
        return bareMessages.contains { text == $0 || text.hasSuffix(": " + $0) }
    }

    /// SwiftPM can print this line in the middle of a backtrace line, so it is not anchored to the line start.
    static func hasTrapExitSignal(in output: String) -> Bool {
        output.split(whereSeparator: \.isNewline).contains { line in
            guard let prefix = line.range(of: exitSignalPrefix) else { return false }
            return Int(line[prefix.upperBound...].prefix(while: \.isNumber)).map(reportedSignals.contains) ?? false
        }
    }
}

enum TestEnvironment {
    /// Adds the defaults for running tests. On Linux `swift-backtrace` sometimes hangs after a trap, which turns a killed
    /// mutant into a timeout. The runtime still prints the fatal error itself. A value set by the user always wins.
    static func withDefaults(_ environment: [String: String],
                             inherited: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        guard environment["SWIFT_BACKTRACE"] == nil, inherited["SWIFT_BACKTRACE"] == nil else { return environment }
        return environment.merging(["SWIFT_BACKTRACE": "enable=no"]) { current, _ in current }
    }
}

/// The file that Swift Testing writes for `--event-stream-output-path`.
enum EventStream {
    static func arguments(_ file: URL) -> [String] { ["--event-stream-output-path", file.path] }

    /// Returns `nil` when the run did not create the file.
    static func read(_ file: URL) throws -> Data? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        let length = (try? handle.seekToEnd()) ?? 0
        if length > 64 * 1024 * 1024 {
            throw TMTError("Swift Testing event stream exceeded 64 MiB")
        }
        try? handle.seek(toOffset: 0)
        return try? handle.readToEnd()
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
    let elapsedSeconds: Double?

    init(state: TestState, inventory: [String], failedTests: [String], detail: String, elapsedSeconds: Double? = nil) {
        self.state = state
        self.inventory = inventory
        self.failedTests = failedTests
        self.detail = detail
        self.elapsedSeconds = elapsedSeconds
    }

    func withElapsedSeconds(_ elapsed: Double) -> TestResult {
        TestResult(state: state, inventory: inventory, failedTests: failedTests, detail: detail, elapsedSeconds: elapsed)
    }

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

        var lastStartedTest: String?
        var xctestStarted = false
        var swiftTestingStarted = false
        for line in result.output.split(whereSeparator: \.isNewline) {
            let text = line.trimmingCharacters(in: .whitespaces)
            if text.hasPrefix("Test Suite 'All tests' started") || text.hasPrefix("Test Suite 'Selected tests' started") ||
                text.hasPrefix("Test Case '") {
                xctestStarted = true
            } else if text.hasPrefix("◇ Test ") {
                swiftTestingStarted = true
            }
            if let name = startedTestName(in: line) { lastStartedTest = name }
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
        // A framework that started but never printed its summary died midway, even if the other one finished.
        let xctestUnfinished = xctestStarted && xctestCount == nil
        let swiftTestingUnfinished = swiftTestingStarted && swiftCount == nil && !swiftEventCompleted
        let completed = (xctestCount != nil || swiftCount != nil || swiftEventCompleted) &&
            !xctestUnfinished && !swiftTestingUnfinished &&
            xcNamed == (xctestCount ?? 0) && swiftNamed == (swiftCount ?? 0) &&
            Set(inventory).count == inventory.count
        let state: TestState
        let suiteStarted = result.output.contains("◇ Test run started.") ||
            result.output.contains("Test Suite 'All tests' started") ||
            result.output.contains("Test Suite 'Selected tests' started") ||
            result.output.contains("Test Case '") ||
            result.output.contains("◇ Test ")
        let traceWriteFailed = result.output.contains("Could not write targeted-mutation-swift trace")
        let runtimeTrap = !completed && suiteStarted && !result.success && !traceWriteFailed && (
            RuntimeTrap.signals.contains(result.signal) ||
            RuntimeTrap.isReported(in: result.output) ||
            RuntimeTrap.hasTrapExitSignal(in: result.output)
        )
        if result.timedOut { state = .timedOut }
        else if RuntimeTrap.wasKilledExternally(result, checkOutput: !completed && failures.isEmpty) { state = .unconfirmed }
        else if completed, !result.success, !failures.isEmpty, result.signal == 0,
                failures.allSatisfy({ $0.hasPrefix("xctest:") ? xcFailed : swiftFailed }) { state = .failed }
        else if completed, result.success, inventory.contains(where: { !$0.hasSuffix(":skipped") }),
                failures.isEmpty, !xcFailed, !swiftFailed { state = .passed }
        else if runtimeTrap {
            state = .crashed
            if failures.isEmpty { failures.append("runtime-trap") }
        }
        else { state = .unconfirmed }
        var detail = result.brief
        if state == .unconfirmed, completed, result.success, !inventory.isEmpty,
           inventory.allSatisfy({ $0.hasSuffix(":skipped") }) {
            let prefix = "0 runnable tests; \(inventory.count) skipped."
            detail = detail.isEmpty ? prefix : prefix + "\n" + detail
        } else if state == .crashed || state == .timedOut || state == .unconfirmed {
            let diag = Self.processDiagnostic(result, lastStartedTest: lastStartedTest, finishedCount: inventory.count)
            if !diag.isEmpty {
                detail = detail.isEmpty ? diag : diag + "\n" + detail
            }
        }
        return TestResult(state: state, inventory: inventory.sorted(), failedTests: failures.sorted(), detail: detail)
    }

    /// Name of the test announced by a "started" line. XCTest ends the line with "started." on Apple platforms
    /// and with "started at <date>" on Linux.
    private static func startedTestName(in line: Substring) -> String? {
        if line.hasPrefix("Test Case '"), let closing = line.dropFirst(11).firstIndex(of: "'") {
            let afterQuote = line[line.index(after: closing)...]
            guard afterQuote.hasPrefix(" started.") || afterQuote.hasPrefix(" started at ") else { return nil }
            return String(line[line.index(line.startIndex, offsetBy: 11)..<closing])
        }
        guard line.hasPrefix("◇ Test "), let startedRange = line.range(of: " started.") else { return nil }
        let testName = String(line[line.index(line.startIndex, offsetBy: 7)..<startedRange.lowerBound])
        // "◇ Test run started." announces the whole run, not a test named "run".
        guard !testName.isEmpty, testName != "run", !testName.hasPrefix("run ") else { return nil }
        return testName
    }

    static func extractLastStartedTest(from output: String) -> String? {
        var lastStartedTest: String?
        for line in output.split(whereSeparator: \.isNewline) {
            if let name = startedTestName(in: line) { lastStartedTest = name }
        }
        return lastStartedTest
    }

    static func processDiagnostic(_ result: CommandResult, lastStartedTest: String?, finishedCount: Int = 0) -> String {
        var parts: [String] = []
        if result.timedOut {
            parts.append("timedOut=true")
        }
        if result.signal != 0 {
            if let name = signalName(result.signal) {
                parts.append("signal=\(result.signal) (\(name))")
            } else {
                parts.append("signal=\(result.signal)")
            }
        } else if result.code != 0 || !result.timedOut {
            parts.append("exit=\(result.code)")
        }
        if result.exitedDuringGrace {
            parts.append("exitedDuringGrace=true")
        }
        if result.sigkillEscalated {
            parts.append("sigkillEscalated=true")
        }
        if finishedCount > 0 {
            parts.append("finishedTests=\(finishedCount)")
        }
        if let lastStartedTest, !lastStartedTest.isEmpty {
            parts.append("lastTest=\(lastStartedTest)")
        }
        return parts.isEmpty ? "" : "process " + parts.joined(separator: " ")
    }

    private static func signalName(_ sig: Int32) -> String? {
        switch sig {
        case SIGINT: "SIGINT"
        case SIGTERM: "SIGTERM"
        case SIGKILL: "SIGKILL"
        case SIGABRT: "SIGABRT"
        case SIGSEGV: "SIGSEGV"
        case SIGBUS: "SIGBUS"
        case SIGILL: "SIGILL"
        case SIGTRAP: "SIGTRAP"
        case SIGPIPE: "SIGPIPE"
        default: nil
        }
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
    let filters: [String]
    let skipFilters: [String]
    let buildTimeout: Double
    let testTimeout: Double
    let isAdaptiveTimeout: Bool
    var killGrace: Double = 0
    let buildJobs: Int
    let swiftBuildSystem: String?
    var xcrun: String = "/usr/bin/xcrun"
    var buildLog: BuildLogWriter? = nil
    var heartbeatInterval: Double = 15.0
    let runner = ProcessRunner()
    let escalations: EscalationCounter
    let abnormalExitHook: AbnormalExitHookRunner?
    let failedTrialHook: FailedTrialHookRunner?
    private let resolvedXcodeFilterCache = ResolvedXcodeFilterCache()

    private final class ResolvedXcodeFilterCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cached: (resolved: [String], available: [String])?
        func get() -> (resolved: [String], available: [String])? {
            lock.lock()
            defer { lock.unlock() }
            return cached
        }
        func set(resolved: [String], available: [String]) {
            lock.lock()
            cached = (resolved, available)
            lock.unlock()
        }
        func clear() {
            lock.lock()
            cached = nil
            lock.unlock()
        }
    }

    init(swift: String, xcode: XcodeConfiguration?, filters: [String] = [], skipFilters: [String] = [],
         filter: String? = nil, buildTimeout: Double, testTimeout: Double,
         isAdaptiveTimeout: Bool = false,
         killGrace: Double = 0, buildJobs: Int, swiftBuildSystem: String?, xcrun: String = "/usr/bin/xcrun",
         buildLog: BuildLogWriter? = nil, heartbeatInterval: Double = 15.0,
         escalations: EscalationCounter = EscalationCounter(),
         abnormalExitHook: AbnormalExitHookRunner? = nil,
         failedTrialHook: FailedTrialHookRunner? = nil) {
        self.swift = swift
        self.xcode = xcode
        if !filters.isEmpty {
            self.filters = filters
        } else if let filter {
            self.filters = [filter]
        } else {
            self.filters = []
        }
        self.skipFilters = skipFilters
        self.buildTimeout = buildTimeout
        self.testTimeout = testTimeout
        self.isAdaptiveTimeout = isAdaptiveTimeout
        self.killGrace = killGrace
        self.buildJobs = buildJobs
        self.swiftBuildSystem = swiftBuildSystem
        self.xcrun = xcrun
        self.buildLog = buildLog
        self.heartbeatInterval = heartbeatInterval
        self.escalations = escalations
        self.abnormalExitHook = abnormalExitHook
        self.failedTrialHook = failedTrialHook
    }

    private func swiftArgs(_ subcommand: String, lane: Lane) -> [String] {
        var arguments = [subcommand, "--package-path", lane.project.path, "--scratch-path", lane.build.path, "--jobs", String(buildJobs)]
        if let swiftBuildSystem { arguments += ["--build-system", swiftBuildSystem] }
        return arguments
    }

    func build(_ lane: Lane, phase: String = "Building", telemetry: Telemetry? = nil) throws -> CommandResult {
        resolvedXcodeFilterCache.clear()
        let timeout = buildTimeout
        let heartbeat: ProcessHeartbeat? = (telemetry?.hasSink == true && heartbeatInterval > 0) ? ProcessHeartbeat(interval: heartbeatInterval) { elapsed, activity in
            let suffix = activity.map { " — \($0)" } ?? ""
            telemetry?.phase("\(phase) (\(Int(elapsed))s / \(Int(timeout))s)\(suffix)")
        } : nil
        let onErrorLog: ((String, String) throws -> Void)? = buildLog.map { writer in
            { reason, partial in try writer.appendFailure(phase: phase, reason: reason, partialOutput: partial) }
        }
        let result: CommandResult
        if let xcode {
            result = try lane.withRestoredCheckout {
                let container = xcode.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
                let args = ["xcodebuild", "build-for-testing", container, xcode.container, "-scheme", xcode.scheme,
                            "-destination", xcode.destination, "-derivedDataPath", lane.build.path, "-jobs", String(buildJobs)]
                let res = try runner.run(xcrun, args, at: lane.project, timeout: buildTimeout, killGrace: killGrace, escalations: escalations, heartbeat: heartbeat, onErrorLog: onErrorLog)
                try buildLog?.append(phase: phase, result: res)
                return res
            }
        } else {
            result = try runner.run(swift, swiftArgs("build", lane: lane) + ["--build-tests"], at: lane.project, timeout: buildTimeout, killGrace: killGrace, escalations: escalations, heartbeat: heartbeat, onErrorLog: onErrorLog)
            try buildLog?.append(phase: phase, result: result)
        }
        return result
    }

    func test(_ lane: Lane, environment: [String: String] = [:], editedFile: String? = nil,
              onlyTests: [String]? = nil, xcodeFilterMap: [String: String] = [:]) throws -> TestResult {
        try lane.withRestoredCheckout {
            if let xcode {
                return try xcodeTest(xcode, lane: lane, environment: environment, editedFile: editedFile,
                                     onlyTests: onlyTests, xcodeFilterMap: xcodeFilterMap)
            }
            let eventLog = lane.root.appendingPathComponent("events-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: eventLog) }
            var args = swiftArgs("test", lane: lane) + ["--skip-build"] + EventStream.arguments(eventLog)
            if let onlyTests {
                guard let regex = TestFilter.swiftPMRegex(for: onlyTests) else {
                    return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "Could not build SwiftPM test filter")
                }
                args += ["--filter", regex]
            } else {
                for filter in filters {
                    args += ["--filter", filter]
                }
            }
            for skip in skipFilters {
                args += ["--skip", skip]
            }
            var abnormalReason: String? = nil
            var failedOutcome: String? = "unconfirmed"
            var launched = false
            defer {
                if launched {
                    if let abnormalReason {
                        abnormalExitHook?.run(reason: abnormalReason, at: lane.project)
                    }
                    if let failedOutcome {
                        failedTrialHook?.run(outcome: failedOutcome, at: lane.project)
                    }
                }
            }
            launched = true
            let testStart = ContinuousClock.now
            let cmd = try runner.run(swift, args, at: lane.project, timeout: testTimeout, killGrace: killGrace, escalations: escalations, environment: TestEnvironment.withDefaults(environment))
            let testDuration = testStart.duration(to: .now).components
            let testElapsed = Double(testDuration.seconds) + Double(testDuration.attoseconds) / 1e18
            abnormalReason = AbnormalExitHookRunner.reason(command: cmd)
            failedOutcome = abnormalReason ?? "unconfirmed"
            let parsed = TestResult.parse(cmd, eventStream: try EventStream.read(eventLog)).withElapsedSeconds(testElapsed)
            if abnormalReason == nil {
                abnormalReason = AbnormalExitHookRunner.reason(command: cmd, parsed: parsed)
            }
            failedOutcome = FailedTrialHookRunner.outcome(command: cmd, parsed: parsed)
            return parsed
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

    private func xcodeTest(_ config: XcodeConfiguration, lane: Lane, environment: [String: String],
                           editedFile: String?, onlyTests: [String]? = nil,
                           xcodeFilterMap: [String: String] = [:]) throws -> TestResult {
        let bundle = lane.root.appendingPathComponent("result-\(UUID().uuidString).xcresult")
        defer { try? FileManager.default.removeItem(at: bundle) }
        let container = config.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
        var args = ["xcodebuild", "test-without-building", container, config.container, "-scheme", config.scheme,
                    "-destination", config.destination, "-derivedDataPath", lane.build.path,
                    "-resultBundlePath", bundle.path, "-parallel-testing-enabled", "NO"]
        if let onlyTests {
            guard let ids = TestFilter.xcodeIdentifiers(for: onlyTests, filterMap: xcodeFilterMap) else {
                return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "Could not build Xcode test filter")
            }
            for id in ids { args.append("-only-testing:\(id)") }
        } else if !filters.isEmpty && !skipFilters.isEmpty {
            // xcodebuild gives -only-testing precedence over -skip-testing, so resolve
            // the intersection (filters \ skipFilters) against enumerated test identifiers.
            // Fail closed if enumeration fails or returns empty so skipped tests are never run.
            let resolvedEntry: (resolved: [String], available: [String], errorDetail: String?)
            if let cached = resolvedXcodeFilterCache.get() {
                resolvedEntry = (cached.resolved, cached.available, nil)
            } else {
                let enumResult = enumerateXcodeTestsDetailed(config, lane: lane)
                if let errorDetail = enumResult.errorDetail {
                    resolvedEntry = ([], [], errorDetail)
                } else {
                    let resolved = TestFilter.resolveXcodeFilters(filters: filters, skipFilters: skipFilters, enumerated: enumResult.tests)
                    resolvedEntry = (resolved, enumResult.tests, nil)
                    if !enumResult.tests.isEmpty && !resolved.isEmpty {
                        resolvedXcodeFilterCache.set(resolved: resolved, available: enumResult.tests)
                    }
                }
            }
            if let errorDetail = resolvedEntry.errorDetail {
                return TestResult(state: .unconfirmed, inventory: [], failedTests: [],
                                  detail: "Could not enumerate Xcode tests to safely apply --filter with --skip-filter: \(errorDetail)")
            }
            if resolvedEntry.available.isEmpty {
                return TestResult(state: .unconfirmed, inventory: [], failedTests: [],
                                  detail: "Xcode test enumeration returned 0 tests; cannot safely apply --filter with --skip-filter.")
            }
            if resolvedEntry.resolved.isEmpty {
                let guidance = XcodeFilterGuidance.message(filters: filters, skipFilters: skipFilters, availableTests: resolvedEntry.available)
                return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: guidance)
            }
            for id in resolvedEntry.resolved {
                args.append("-only-testing:\(id)")
            }
        } else {
            for filter in filters {
                args.append("-only-testing:\(filter)")
            }
            for skip in skipFilters {
                args.append("-skip-testing:\(skip)")
            }
        }
        var forwarded: [String: String] = [:]
        for (key, value) in environment {
            forwarded[key] = value
            if key.hasPrefix("TMT_SWIFT_RUN_") { forwarded["TEST_RUNNER_\(key)"] = value }
        }
        let xcodeStart = ContinuousClock.now
        let results = try runner.run(xcrun, args, at: lane.project, timeout: testTimeout, killGrace: killGrace, escalations: escalations, environment: forwarded)
        let xcodeDuration = xcodeStart.duration(to: .now).components
        let xcodeElapsed = Double(xcodeDuration.seconds) + Double(xcodeDuration.attoseconds) / 1e18
        var hooksDispatched = false
        defer {
            if !hooksDispatched {
                let fallback = TestResult(state: results.timedOut ? .timedOut : .unconfirmed, inventory: [], failedTests: [], detail: results.brief, elapsedSeconds: xcodeElapsed)
                abnormalExitHook?.runIfAbnormal(command: results, parsed: fallback, at: lane.project)
                failedTrialHook?.runIfFailed(command: results, parsed: fallback, at: lane.project)
            }
        }
        func finalize(_ parsed: TestResult) -> TestResult {
            let timed = parsed.elapsedSeconds == nil ? parsed.withElapsedSeconds(xcodeElapsed) : parsed
            hooksDispatched = true
            abnormalExitHook?.runIfAbnormal(command: results, parsed: timed, at: lane.project)
            failedTrialHook?.runIfFailed(command: results, parsed: timed, at: lane.project)
            return timed
        }
        let diagPrefix = TestResult.processDiagnostic(results, lastStartedTest: TestResult.extractLastStartedTest(from: results.output))
        func withDiag(_ text: String) -> String {
            guard !diagPrefix.isEmpty else { return text }
            return text.isEmpty ? diagPrefix : diagPrefix + "\n" + text
        }
        if results.timedOut { return finalize(TestResult(state: .timedOut, inventory: [], failedTests: [], detail: withDiag(results.brief))) }
        if RuntimeTrap.wasKilledExternally(results, checkOutput: false) {
            return finalize(TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: withDiag(results.brief)))
        }
        let traceWriteFailed = results.output.contains("Could not write targeted-mutation-swift trace")
        let suiteStarted = results.output.contains("Test Suite '") || results.output.contains("Test Case '") ||
            results.output.contains("◇ Test run started.")
        let xcodeTrap = !results.success && results.signal == 0 && !traceWriteFailed && suiteStarted &&
            RuntimeTrap.isReported(in: results.output)
        func classifyUnconfirmed(zeroTests: Bool = false) -> TestResult {
            if RuntimeTrap.wasKilledExternally(results) {
                return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: withDiag(results.brief))
            }
            if let editedFile, BuildClassifier.verdict(results, file: editedFile, projectRoot: lane.project) == .nonViable {
                return TestResult(state: .nonViable, inventory: [], failedTests: [], detail: results.brief)
            }
            if xcodeTrap {
                return TestResult(state: .crashed, inventory: [], failedTests: ["runtime-trap"], detail: withDiag(results.brief))
            }
            var detail = withDiag(results.brief)
            if zeroTests, (!filters.isEmpty || !skipFilters.isEmpty), editedFile == nil {
                let enumerated = enumerateXcodeTests(config, lane: lane)
                let guidance = XcodeFilterGuidance.message(filters: filters, skipFilters: skipFilters, availableTests: enumerated)
                detail = detail.isEmpty ? guidance : guidance + "\n" + detail
            }
            return TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: detail)
        }
        guard results.signal == 0 else {
            return finalize(classifyUnconfirmed())
        }
        let summary = try runner.run(xcrun, ["xcresulttool", "get", "test-results", "summary", "--path", bundle.path],
                                     at: lane.project, timeout: 30)
        guard summary.success, let metrics = try? JSONDecoder().decode(XcodeSummary.self, from: Data(summary.output.utf8)) else {
            return finalize(classifyUnconfirmed(zeroTests: false))
        }
        let tested = metrics.passedTests + metrics.failedTests
        let totalReported = tested + metrics.skippedTests
        if tested == 0 && metrics.skippedTests == 0 {
            return finalize(classifyUnconfirmed(zeroTests: true))
        }
        let inventoryRun = try runner.run(xcrun, ["xcresulttool", "get", "test-results", "tests", "--path", bundle.path],
                                          at: lane.project, timeout: 30)
        guard inventoryRun.success,
              let testTree = try? JSONDecoder().decode(XcodeTestTree.self, from: Data(inventoryRun.output.utf8))
        else { return finalize(classifyUnconfirmed()) }
        let cases = testTree.testNodes.flatMap(\.testCases)
        let inventory = cases.compactMap { node -> String? in
            guard let id = node.nodeIdentifier else { return nil }
            return "xcode:" + id + (node.result == "Skipped" ? ":skipped" : "")
        }.sorted()
        let failures = metrics.testFailures.map { "xcode:" + $0.testIdentifierString }
        if tested == 0 && metrics.skippedTests > 0 && results.success {
            let prefix = "0 runnable tests; \(metrics.skippedTests) skipped."
            let detail = results.brief.isEmpty ? prefix : prefix + "\n" + results.brief
            return finalize(TestResult(state: .unconfirmed, inventory: inventory, failedTests: [], detail: detail))
        }
        if tested == 0 || inventory.isEmpty || inventory.count != totalReported || Set(inventory).count != inventory.count {
            return finalize(classifyUnconfirmed())
        }
        let state: TestState = results.success && metrics.failedTests == 0 ? .passed :
            !results.success && !failures.isEmpty ? .failed :
            xcodeTrap && !RuntimeTrap.wasKilledExternally(results) ? .crashed : .unconfirmed
        let outFailures = state == .crashed && failures.isEmpty ? ["runtime-trap"] : failures.sorted()
        return finalize(TestResult(state: state, inventory: inventory, failedTests: outFailures, detail: results.brief))
    }

    func xcodeFilterMap(for lane: Lane, inventory: [String]) -> [String: String] {
        guard let xcode else { return [:] }
        let enumerated = enumerateXcodeTests(xcode, lane: lane)
        return TestFilter.buildXcodeFilterMap(inventory: inventory, enumerated: enumerated)
    }

    private func enumerateXcodeTests(_ config: XcodeConfiguration, lane: Lane) -> [String] {
        enumerateXcodeTestsDetailed(config, lane: lane).tests
    }

    private func enumerateXcodeTestsDetailed(_ config: XcodeConfiguration, lane: Lane) -> (tests: [String], errorDetail: String?) {
        let container = config.container.hasSuffix(".xcworkspace") ? "-workspace" : "-project"
        let args = ["xcodebuild", "test-without-building", container, config.container, "-scheme", config.scheme,
                    "-destination", config.destination, "-derivedDataPath", lane.build.path,
                    "-enumerate-tests", "-test-enumeration-style", "flat", "-test-enumeration-format", "json"]
        do {
            let result = try runner.run(xcrun, args, at: lane.project, timeout: max(60, testTimeout))
            if result.timedOut {
                return ([], "xcodebuild -enumerate-tests timed out")
            }
            guard result.success else {
                return ([], result.brief.isEmpty ? "xcodebuild -enumerate-tests exited with code \(result.code)" : result.brief)
            }
            guard let start = result.output.firstIndex(of: "{"),
                  let end = result.output.lastIndex(of: "}"),
                  start <= end else {
                return ([], "xcodebuild -enumerate-tests returned non-JSON output")
            }
            return XcodeFilterGuidance.parseEnumeratedTestsDetailed(result.output)
        } catch {
            return ([], String(describing: error))
        }
    }
}

enum TestFilter {
    static func canFilterIndividually(_ tests: [String], xcode: Bool, xcodeFilterMap: [String: String] = [:]) -> Bool {
        guard !tests.isEmpty else { return false }
        if xcode {
            return xcodeIdentifiers(for: tests, filterMap: xcodeFilterMap) != nil
        }
        return tests.allSatisfy { swiftPMRegex(for: [$0]) != nil } && swiftPMRegex(for: tests) != nil
    }

    static func buildXcodeFilterMap(inventory: [String], enumerated: [String]) -> [String: String] {
        guard !enumerated.isEmpty else { return [:] }
        let enumSet = Set(enumerated)
        var map: [String: String] = [:]
        for item in inventory where item.hasPrefix("xcode:") && !item.hasSuffix(":skipped") {
            let raw = String(item.dropFirst("xcode:".count))
            if enumSet.contains(raw) {
                map[item] = raw
                continue
            }
            let stripped = raw.hasSuffix("()") ? String(raw.dropLast(2)) : raw
            if enumSet.contains(stripped) {
                map[item] = stripped
                continue
            }
            let suffixExact = enumerated.filter { $0.hasSuffix("/" + raw) }
            if suffixExact.count == 1 {
                map[item] = suffixExact[0]
                continue
            }
            let suffixStripped = enumerated.filter { $0.hasSuffix("/" + stripped) }
            if suffixStripped.count == 1 {
                map[item] = suffixStripped[0]
                continue
            }
        }
        return map
    }

    static func matchesXcodeIdentifier(_ identifier: String, pattern: String) -> Bool {
        identifier == pattern || identifier.hasPrefix(pattern + "/")
    }

    static func resolveXcodeFilters(filters: [String], skipFilters: [String], enumerated: [String]) -> [String] {
        // Keep only leaf identifiers (exclude any parent suite/target that prefixes another enumerated identifier).
        let leaves = enumerated.filter { candidate in
            let prefix = candidate + "/"
            return !enumerated.contains { $0 != candidate && $0.hasPrefix(prefix) }
        }
        return leaves.filter { id in
            let included = filters.isEmpty || filters.contains { matchesXcodeIdentifier(id, pattern: $0) }
            let excluded = skipFilters.contains { skip in
                matchesXcodeIdentifier(id, pattern: skip) || skip.hasPrefix(id + "/")
            }
            return included && !excluded
        }
    }

    static func xcodeIdentifiers(for tests: [String], filterMap: [String: String] = [:]) -> [String]? {
        guard !tests.isEmpty else { return nil }
        var ids: [String] = []
        ids.reserveCapacity(tests.count)
        for test in tests {
            guard test.hasPrefix("xcode:"), !test.hasSuffix(":skipped") else { return nil }
            let id = filterMap[test] ?? String(test.dropFirst("xcode:".count))
            guard !id.isEmpty, !id.hasPrefix("-") else { return nil }
            ids.append(id)
        }
        return ids
    }

    static func swiftPMRegex(for tests: [String]) -> String? {
        guard !tests.isEmpty else { return nil }
        var patterns: [String] = []
        patterns.reserveCapacity(tests.count)
        for test in tests {
            guard !test.hasSuffix(":skipped") else { return nil }
            if test.hasPrefix("xctest:") {
                let raw = String(test.dropFirst("xctest:".count))
                if raw.hasPrefix("-["), raw.hasSuffix("]") {
                    let inner = String(raw.dropFirst(2).dropLast())
                    let parts = inner.split(separator: " ", maxSplits: 1)
                    guard parts.count == 2 else { return nil }
                    let targetAndClass = NSRegularExpression.escapedPattern(for: String(parts[0]))
                    let method = NSRegularExpression.escapedPattern(for: String(parts[1]))
                    patterns.append("\(targetAndClass)/\(method)")
                } else if let dot = raw.lastIndex(of: ".") {
                    let prefix = NSRegularExpression.escapedPattern(for: String(raw[..<dot]))
                    let method = NSRegularExpression.escapedPattern(for: String(raw[raw.index(after: dot)...]))
                    guard !prefix.isEmpty, !method.isEmpty else { return nil }
                    patterns.append("(?:.*\\.)?\(prefix)[./]\(method)")
                } else {
                    return nil
                }
            } else if test.hasPrefix("swift-testing:") {
                let raw = String(test.dropFirst("swift-testing:".count))
                guard !raw.isEmpty else { return nil }
                patterns.append(NSRegularExpression.escapedPattern(for: raw))
            } else {
                return nil
            }
        }
        if patterns.count == 1 {
            return "^\(patterns[0])$"
        }
        return "^(?:\(patterns.joined(separator: "|")))$"
    }
}

enum XcodeFilterGuidance {
    static func parseEnumeratedTests(_ output: String) -> [String] {
        parseEnumeratedTestsDetailed(output).tests
    }

    static func parseEnumeratedTestsDetailed(_ output: String) -> (tests: [String], errorDetail: String?) {
        guard let start = output.firstIndex(of: "{"),
              let end = output.lastIndex(of: "}"),
              start <= end else {
            return ([], "xcodebuild -enumerate-tests returned non-JSON output")
        }
        guard let object = try? JSONSerialization.jsonObject(with: Data(output[start...end].utf8)) else {
            return ([], "xcodebuild -enumerate-tests returned invalid JSON")
        }
        if let root = object as? [String: Any],
           let errors = root["errors"] as? [Any],
           !errors.isEmpty {
            return ([], "xcodebuild -enumerate-tests reported \(errors.count) enumeration error(s)")
        }
        var found: [String] = []
        var seen: Set<String> = []
        let childContainerKeys = ["values", "enabledTests", "tests", "children", "testPlanConfigurations"]
        func walk(_ node: Any) {
            if let dict = node as? [String: Any] {
                var hasNestedChildren = false
                for key in childContainerKeys {
                    if let arr = dict[key] as? [Any], !arr.isEmpty {
                        hasNestedChildren = true
                    } else if dict[key] is [String: Any] {
                        hasNestedChildren = true
                    }
                }
                if !hasNestedChildren,
                   let id = dict["identifier"] as? String,
                   id.contains("/"),
                   seen.insert(id).inserted {
                    found.append(id)
                }
                for key in childContainerKeys {
                    if let child = dict[key] { walk(child) }
                }
            } else if let array = node as? [Any] {
                for item in array { walk(item) }
            }
        }
        walk(object)
        return (found.sorted(), nil)
    }

    static func message(filter: String, availableTests: [String], limit: Int = 10) -> String {
        message(filters: [filter], skipFilters: [], availableTests: availableTests, limit: limit)
    }

    static func message(filters: [String], skipFilters: [String] = [], availableTests: [String], limit: Int = 10) -> String {
        var lines: [String] = []
        let skipNote = skipFilters.isEmpty ? "" : " (excluding \(skipFilters.map { "'\($0)'" }.joined(separator: ", ")))"
        if filters.isEmpty {
            if !skipFilters.isEmpty {
                lines.append("Skip filter\(skipFilters.count == 1 ? "" : "s") \(skipFilters.map { "'\($0)'" }.joined(separator: ", ")) excluded all tests.")
            } else {
                lines.append("Matched 0 tests.")
            }
        } else if filters.count == 1 {
            lines.append("Filter '\(filters[0])'\(skipNote) matched 0 tests.")
        } else {
            lines.append("Filters \(filters.map { "'\($0)'" }.joined(separator: ", "))\(skipNote) matched 0 tests.")
        }
        if let missingParens = filters.first(where: { filter in
            let segments = filter.split(separator: "/", omittingEmptySubsequences: false)
            return segments.count >= 3 && segments.last.map { !$0.isEmpty && !$0.hasSuffix(")") } == true
        }) {
            lines.append("For Swift Testing methods in xcodebuild -only-testing, include parentheses such as '\(missingParens)()' or '\(missingParens)(_:)' (XCTest methods omit parentheses).")
        }
        if !availableTests.isEmpty {
            let ranked = filters.isEmpty
                ? availableTests.sorted()
                : rankCandidates(filters: filters, available: availableTests)
            let sample = ranked.prefix(limit)
            let suffix = ranked.count > limit ? " (+\(ranked.count - limit) more)" : ""
            lines.append("Available test identifiers: " + sample.joined(separator: ", ") + suffix)
        }
        return lines.joined(separator: " ")
    }

    private static func rankCandidates(filters: [String], available: [String]) -> [String] {
        func score(_ id: String, for filter: String) -> Int {
            let lowerFilter = filter.lowercased()
            let prefix = filter.split(separator: "/").dropLast().joined(separator: "/")
            let target = filter.split(separator: "/").first.map(String.init) ?? ""
            if id.hasPrefix(filter + "(") { return 0 }
            if id.lowercased().hasPrefix(lowerFilter + "(") { return 1 }
            if !prefix.isEmpty && id.hasPrefix(prefix + "/") { return 2 }
            if !target.isEmpty && id.hasPrefix(target + "/") { return 3 }
            if id.lowercased().contains(lowerFilter) { return 4 }
            return 5
        }
        return available.sorted { a, b in
            let sa = filters.map { score(a, for: $0) }.min() ?? 5
            let sb = filters.map { score(b, for: $0) }.min() ?? 5
            return sa != sb ? sa < sb : a < b
        }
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
        guard canDiagnose(result) else { return .buildError }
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

    static func canDiagnose(_ result: CommandResult) -> Bool {
        !result.success && !result.timedOut && result.signal == 0 && !RuntimeTrap.wasKilledExternally(result)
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

    static func failedLines(in output: String, projectRoot: URL, candidates: Set<String>) -> [String: Set<Int>] {
        let prefixes = pathPrefixes(for: projectRoot)
        var matched: [String: Set<Int>] = [:]
        for rawLine in output.split(whereSeparator: \.isNewline) where rawLine.contains(": error:") {
            let line = String(rawLine)
            for file in candidates {
                for prefix in prefixes {
                    let needle = prefix + file + ":"
                    guard let range = line.range(of: needle) else { continue }
                    let rest = line[range.upperBound...]
                    let digits = rest.prefix { $0.isNumber }
                    if let lineNumber = Int(digits), lineNumber > 0 {
                        matched[file, default: []].insert(lineNumber)
                    }
                    break
                }
            }
        }
        return matched
    }

    /// The errors of a failed build that point into one of the given files.
    static func diagnostics(in output: String, projectRoot: URL, candidates: Set<String>) -> [CompilerDiagnostic] {
        let prefixes = pathPrefixes(for: projectRoot)
        var seen: Set<String> = []
        var found: [CompilerDiagnostic] = []
        for rawLine in output.split(whereSeparator: \.isNewline) where rawLine.contains(": error:") {
            let line = String(rawLine)
            for file in candidates {
                guard let start = prefixes.lazy.compactMap({ line.range(of: $0 + file + ":")?.upperBound }).first else { continue }
                let parts = line[start...].split(separator: ":", maxSplits: 3, omittingEmptySubsequences: false)
                guard parts.count == 4, let number = Int(parts[0]), let column = Int(parts[1]), number > 0,
                      parts[2].trimmingCharacters(in: .whitespaces) == "error" else { continue }
                let message = parts[3].trimmingCharacters(in: .whitespaces)
                if seen.insert("\(file):\(number):\(column):\(message)").inserted {
                    found.append(CompilerDiagnostic(file: file, line: number, column: column, message: message))
                }
                break
            }
        }
        return found
    }
}
