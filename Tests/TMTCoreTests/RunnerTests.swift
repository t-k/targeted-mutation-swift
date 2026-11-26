import Foundation
import Testing
@testable import TMTCore

@Test func processTimeoutAndExitAreDistinct() throws {
    let root = FileManager.default.temporaryDirectory
    let engine = ProcessRunner()
    let result = try engine.run("/bin/sh", ["-c", "sleep 5"], at: root, timeout: 0.10)
    #expect(result.timedOut)
    #expect(result.signal != 0)
    let failed = try engine.run("/bin/sh", ["-c", "printf message; exit 9"], at: root, timeout: 5)
    #expect(failed.code == 9)
    #expect(failed.output == "message")
}

@Test func parsesBothTestingFrameworksAndRequiresEvidence() {
    let mixed = """
    Test Case '-[RulesTests.RuleTests testEdges]' passed (0.004 seconds).
    Test Suite 'All tests' passed at 2026-01-01.
    Executed 1 test, with 0 failures (0 unexpected) in 0.004 (0.004) seconds
    ✔ Test testOther() passed after 0.001 seconds.
    ✔ Test run with 1 test in 0 suites passed after 0.001 seconds.
    """
    let passed = TestResult.parse(CommandResult(code: 0, signal: 0, timedOut: false, output: mixed))
    #expect(passed.state == .passed)
    #expect(passed.inventory == ["swift-testing:testOther()", "xctest:-[RulesTests.RuleTests testEdges]"])
    let failed = TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false,
        output: mixed.replacingOccurrences(of: "✔ Test testOther() passed", with: "✘ Test testOther() failed")
            .replacingOccurrences(of: "✔ Test run with 1 test in 0 suites passed", with: "✘ Test run with 1 test in 0 suites failed")))
    #expect(failed.state == .failed)
    #expect(failed.failedTests == ["swift-testing:testOther()"])
    #expect(TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false, output: "error: test command crashed")).state == .unconfirmed)
    #expect(TestResult.parse(CommandResult(code: 0, signal: 0, timedOut: false, output: "")).state == .unconfirmed)
    #expect(TestResult.parse(CommandResult(code: 0, signal: 0, timedOut: false,
        output: mixed.replacingOccurrences(of: "run with 1 test", with: "run with 2 tests"))).state == .unconfirmed)
    #expect(TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false,
        output: "✘ Test testOther() failed after 0.001 seconds.")).state == .unconfirmed)
}

@Test func buildTimeoutTakesPriorityAndDiagnosticsMustMatchTheEditedFile() {
    let diagnostic = "/tmp/work/Sources/Edited.swift:4:7: error: cannot convert value"
    let warning = diagnostic.replacingOccurrences(of: ": error:", with: ": warning:")
    let otherFile = diagnostic.replacingOccurrences(of: "/Edited.swift:", with: "/Other.swift:")
    let cases: [(output: String, timedOut: Bool, expected: Verdict)] = [
        (diagnostic, true, .timeout),
        (diagnostic, false, .nonViable),
        (warning, false, .buildError),
        (otherFile, false, .buildError),
        (warning + "\n" + otherFile, false, .buildError)
    ]
    for scenario in cases {
        let result = CommandResult(code: 1, signal: 0, timedOut: scenario.timedOut, output: scenario.output)
        #expect(BuildClassifier.verdict(result, file: "Sources/Edited.swift") == scenario.expected)
    }
}
