import Foundation

struct DirectSwiftTests {
    private struct Invocation {
        let executable: String
        let arguments: [String]
    }

    private let invocations: [Invocation]
    private let lane: Lane
    private let timeout: Double
    private let killGrace: Double
    private let escalations: EscalationCounter
    private let abnormalExitHook: AbnormalExitHookRunner?

    static func validated(backend: Backend, lane: Lane, expected: [String]) throws -> DirectSwiftTests? {
        guard backend.filter == nil,
              !expected.isEmpty, expected.count == Set(expected).count else { return nil }
        let manager = FileManager.default
        let directories = ["out/Products/Debug", "debug"]
        let products = directories.lazy.map { lane.build.appendingPathComponent($0) }
            .compactMap { try? manager.contentsOfDirectory(at: $0, includingPropertiesForKeys: nil) }
            .first { $0.contains(where: { $0.pathExtension == "xctest" }) } ?? []
        let bundles = products.filter { $0.pathExtension == "xctest" }.sorted { $0.path < $1.path }
        guard !bundles.isEmpty else { return nil }
        let commands: [Invocation]
        #if os(macOS)
        let tool = try backend.runner.run("/usr/bin/xcrun", ["--find", "xctest"], at: lane.project, timeout: 15)
        let path = tool.output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tool.success, manager.isExecutableFile(atPath: path) else { return nil }
        commands = bundles.map { Invocation(executable: path, arguments: [$0.path]) }
        #else
        commands = bundles.flatMap { bundle -> [Invocation] in
            var runs: [Invocation] = []
            if expected.contains(where: { $0.hasPrefix("xctest:") }) {
                runs.append(Invocation(executable: bundle.path, arguments: []))
            }
            if expected.contains(where: { $0.hasPrefix("swift-testing:") }) {
                runs.append(Invocation(executable: bundle.path, arguments: ["--testing-library", "swift-testing"]))
            }
            return runs
        }
        #endif
        let direct = DirectSwiftTests(invocations: commands, lane: lane, timeout: backend.testTimeout,
                                      killGrace: backend.killGrace, escalations: backend.escalations,
                                      abnormalExitHook: backend.abnormalExitHook)
        let control = try direct.test(environment: [:])
        return control.state == .passed && control.inventory == expected ? direct : nil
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
        for command in invocations {
            let elapsed = clock.duration(to: .now).components
            let remaining = timeout - Double(elapsed.seconds) - Double(elapsed.attoseconds) / 1e18
            if remaining <= 0 {
                return TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "Replay deadline exceeded")
            }
            let result = try ProcessRunner().run(command.executable, command.arguments, at: targetLane.project,
                                                 timeout: remaining, killGrace: killGrace, escalations: escalations,
                                                 environment: environment)
            let decoded = TestResult.parse(result)
            abnormalExitHook?.runIfAbnormal(command: result, parsed: decoded, at: targetLane.project)
            // A separate invocation for an unused framework or bundle can legitimately run zero tests.
            if decoded.state == .unconfirmed && result.success && decoded.inventory.isEmpty,
               result.output.contains("Executed 0 tests") || result.output.contains("Test run with 0 tests") { continue }
            if decoded.state == .unconfirmed || decoded.state == .timedOut || decoded.state == .crashed { return decoded }
            statuses.append(decoded)
        }
        let failed = statuses.flatMap(\.failedTests).sorted()
        let state: TestState = statuses.isEmpty ? .unconfirmed : failed.isEmpty ? .passed : .failed
        return TestResult(state: state, inventory: statuses.flatMap(\.inventory).sorted(), failedTests: failed,
                          detail: statuses.map(\.detail).joined(separator: "\n"))
    }
}
