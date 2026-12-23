import Foundation

struct DirectSwiftTests {
    struct Invocation {
        let executable: String
        let arguments: [String]
        /// Swift Testing prints only short names, which differ from those of `swift test` and can repeat across suites.
        var writesEventStream = false
    }

    let invocations: [Invocation]
    let lane: Lane
    let timeout: Double
    let killGrace: Double
    let escalations: EscalationCounter
    let abnormalExitHook: AbnormalExitHookRunner?
    let failedTrialHook: FailedTrialHookRunner?

    static func validated(backend: Backend, lane: Lane, expected: [String]) throws -> DirectSwiftTests? {
        guard backend.filters.isEmpty, backend.skipFilters.isEmpty,
              !expected.isEmpty, expected.count == Set(expected).count else { return nil }
        let bundles = testBundles(in: lane.build)
        guard !bundles.isEmpty else { return nil }
        let commands: [Invocation]
        #if os(macOS)
        let tool = try backend.runner.run("/usr/bin/xcrun", ["--find", "xctest"], at: lane.project, timeout: 15)
        let path = tool.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tool.success, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        commands = bundles.map { Invocation(executable: path, arguments: [$0.path]) }
        #else
        commands = executableBundleInvocations(bundles, expected: expected)
        #endif
        let direct = DirectSwiftTests(invocations: commands, lane: lane, timeout: backend.testTimeout,
                                      killGrace: backend.killGrace, escalations: backend.escalations,
                                      abnormalExitHook: backend.abnormalExitHook,
                                      failedTrialHook: backend.failedTrialHook)
        let control = try direct.test(environment: [:])
        return control.state == .passed && control.inventory == expected ? direct : nil
    }

    /// On Linux a test bundle is an executable that runs one framework per launch.
    static func executableBundleInvocations(_ bundles: [URL], expected: [String]) -> [Invocation] {
        bundles.flatMap { bundle -> [Invocation] in
            var runs: [Invocation] = []
            if expected.contains(where: { $0.hasPrefix("xctest:") }) {
                runs.append(Invocation(executable: bundle.path, arguments: []))
            }
            if expected.contains(where: { $0.hasPrefix("swift-testing:") }) {
                runs.append(Invocation(executable: bundle.path, arguments: ["--testing-library", "swift-testing"],
                                       writesEventStream: true))
            }
            return runs
        }
    }

    /// SwiftPM exposes `debug` as a symlink to `<triple>/debug`, and Foundation on Linux does not list through a symlink.
    static func testBundles(in build: URL) -> [URL] {
        let directories = ["out/Products/Debug", "debug"]
        let products = directories.lazy.map { build.appendingPathComponent($0).resolvingSymlinksInPath() }
            .compactMap { try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .first { $0.contains(where: { $0.pathExtension == "xctest" }) } ?? []
        return products.filter { $0.pathExtension == "xctest" }.sorted { $0.path < $1.path }
    }

    func test(environment: [String: String]) throws -> TestResult {
        try test(in: lane, environment: environment)
    }

    func test(in targetLane: Lane, environment: [String: String]) throws -> TestResult {
        try targetLane.withRestoredCheckout { try run(in: targetLane, environment: environment) }
    }

    private func run(in targetLane: Lane, environment: [String: String]) throws -> TestResult {
        let clock = ContinuousClock.now
        var statuses: [TestResult] = []
        var abnormalReason: String? = nil
        var lastFailedCommand: CommandResult? = nil
        var launchedAny = false
        var hooksDispatched = false
        defer {
            if launchedAny, !hooksDispatched {
                if let abnormalReason {
                    abnormalExitHook?.run(reason: abnormalReason, at: targetLane.project)
                }
                let fallback = TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: "")
                let cmd = lastFailedCommand ?? CommandResult(code: 1, signal: 0, timedOut: false, output: "")
                failedTrialHook?.runIfFailed(command: cmd, parsed: fallback, at: targetLane.project)
            }
        }
        func finalize(_ finalResult: TestResult) -> TestResult {
            let totalDuration = clock.duration(to: .now).components
            let totalElapsed = Double(totalDuration.seconds) + Double(totalDuration.attoseconds) / 1e18
            let timed = finalResult.elapsedSeconds == nil ? finalResult.withElapsedSeconds(totalElapsed) : finalResult
            hooksDispatched = true
            if let abnormalReason {
                abnormalExitHook?.run(reason: abnormalReason, at: targetLane.project)
            }
            if timed.state != .passed {
                let cmd = lastFailedCommand ?? CommandResult(code: 1, signal: 0, timedOut: timed.state == .timedOut, output: timed.detail)
                failedTrialHook?.runIfFailed(command: cmd, parsed: timed, at: targetLane.project)
            }
            return timed
        }
        for command in invocations {
            let elapsed = clock.duration(to: .now).components
            let remaining = timeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18
            if remaining <= 0 {
                if abnormalReason == nil { abnormalReason = "timeout" }
                return finalize(TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "Replay deadline exceeded"))
            }
            launchedAny = true
            let eventLog = targetLane.root.appendingPathComponent("events-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: eventLog) }
            let arguments = command.arguments + (command.writesEventStream ? EventStream.arguments(eventLog) : [])
            let result = try ProcessRunner().run(command.executable, arguments, at: targetLane.project,
                                                 timeout: remaining, killGrace: killGrace, escalations: escalations,
                                                 environment: TestEnvironment.withDefaults(environment))
            let eventStream: Data?
            let eventStreamReadFailed: Bool
            if command.writesEventStream {
                do {
                    eventStream = try EventStream.read(eventLog)
                    eventStreamReadFailed = false
                } catch {
                    eventStream = nil
                    eventStreamReadFailed = true
                }
            } else {
                eventStream = nil
                eventStreamReadFailed = false
            }
            let parsed = TestResult.parse(result, eventStream: eventStream)
            let decoded: TestResult
            if eventStreamReadFailed && parsed.state != .timedOut && parsed.state != .crashed {
                decoded = TestResult(state: .unconfirmed, inventory: [], failedTests: [], detail: parsed.detail)
            } else {
                decoded = parsed
            }
            if abnormalReason == nil {
                abnormalReason = AbnormalExitHookRunner.reason(command: result, parsed: decoded)
            }
            // A separate invocation for an unused framework or bundle can legitimately run zero tests.
            if decoded.state == .unconfirmed && result.success && decoded.inventory.isEmpty,
               result.output.contains("Executed 0 tests") || result.output.contains("Test run with 0 tests") { continue }
            if decoded.state != .passed {
                lastFailedCommand = result
            }
            if decoded.state == .unconfirmed || decoded.state == .timedOut || decoded.state == .crashed {
                return finalize(decoded)
            }
            statuses.append(decoded)
        }
        let failed = statuses.flatMap(\.failedTests).sorted()
        let state: TestState = statuses.isEmpty ? .unconfirmed : failed.isEmpty ? .passed : .failed
        return finalize(TestResult(state: state, inventory: statuses.flatMap(\.inventory).sorted(), failedTests: failed,
                                   detail: statuses.map(\.detail).joined(separator: "\n")))
    }
}
