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
    let projectRoot = URL(fileURLWithPath: "/tmp/work", isDirectory: true)
    let callerError = CommandResult(code: 1, signal: 0, timedOut: false,
                                    output: "/tmp/work/Tests/EditedTests.swift:12:5: error: type mismatch")
    #expect(BuildClassifier.verdict(callerError, file: "Sources/Edited.swift", projectRoot: projectRoot) == .nonViable)
    let externalError = CommandResult(code: 1, signal: 0, timedOut: false,
                                      output: "/other/pkg/Sources/Edited.swift:12:5: error: unrelated")
    #expect(BuildClassifier.verdict(externalError, file: "Sources/Edited.swift", projectRoot: projectRoot) == .buildError)
}

@Test func swiftTestingEventStreamDisambiguatesDuplicateNamesAcrossSuites() {
    let stream = """
    {"kind":"test","payload":{"id":"DTests.SuiteA/testEdge()/DTests.swift:5:18","kind":"function","name":"testEdge()"}}
    {"kind":"test","payload":{"id":"DTests.SuiteB/testEdge()/DTests.swift:6:18","kind":"function","name":"testEdge()"}}
    {"kind":"event","payload":{"kind":"testEnded","messages":[{"symbol":"pass","text":"Test testEdge() passed after 0.001 seconds."}],"testID":"DTests.SuiteA/testEdge()/DTests.swift:5:18"}}
    {"kind":"event","payload":{"kind":"testEnded","messages":[{"symbol":"fail","text":"Test testEdge() failed after 0.001 seconds."}],"testID":"DTests.SuiteB/testEdge()/DTests.swift:6:18"}}
    {"kind":"event","payload":{"kind":"runEnded","messages":[{"symbol":"fail","text":"Test run with 2 tests in 2 suites failed."}]}}
    """
    let parsed = TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false, output: ""), eventStream: Data(stream.utf8))
    #expect(parsed.state == .failed)
    #expect(parsed.inventory == [
        "swift-testing:DTests.SuiteA/testEdge()/DTests.swift:5:18",
        "swift-testing:DTests.SuiteB/testEdge()/DTests.swift:6:18"
    ])
    #expect(parsed.failedTests == ["swift-testing:DTests.SuiteB/testEdge()/DTests.swift:6:18"])

    let skippedStream = """
    {"kind":"test","payload":{"id":"DTests.SuiteA/active()/DTests.swift:5:18","kind":"function","name":"active()"}}
    {"kind":"test","payload":{"id":"DTests.SuiteA/disabled()/DTests.swift:6:18","kind":"function","name":"disabled()"}}
    {"kind":"event","payload":{"kind":"testEnded","messages":[{"symbol":"pass","text":"passed"}],"testID":"DTests.SuiteA/active()/DTests.swift:5:18"}}
    {"kind":"event","payload":{"kind":"testSkipped","messages":[{"symbol":"skip","text":"skipped"}],"testID":"DTests.SuiteA/disabled()/DTests.swift:6:18"}}
    {"kind":"event","payload":{"kind":"runEnded","messages":[{"symbol":"pass","text":"passed"}]}}
    """
    let withSkip = TestResult.parse(CommandResult(code: 0, signal: 0, timedOut: false, output: ""), eventStream: Data(skippedStream.utf8))
    #expect(withSkip.state == .passed)
    #expect(withSkip.inventory == [
        "swift-testing:DTests.SuiteA/active()/DTests.swift:5:18",
        "swift-testing:DTests.SuiteA/disabled()/DTests.swift:6:18:skipped"
    ])
}

#if os(macOS)
import Darwin

@Test func runnerKeepsACancelledTreeStoppedDuringCleanup() throws {
    let script = #"""
    $| = 1;
    $SIG{TERM} = sub { print "termination handler ran\n"; exit 0; };
    print "ready\n";
    sleep 2;
    """#
    let result = try ProcessRunner().run("/usr/bin/perl", ["-e", script],
                                        at: FileManager.default.temporaryDirectory, timeout: 0.4)
    #expect(result.timedOut)
    #expect(result.output == "ready\n")
}

@Test(arguments: [
    ["timeout", "detached", "grandchild"],
    ["timeout", "same", "child"],
    ["normal", "detached", "child"],
    ["normal", "same", "grandchild"]
]) func runnerCleansUpTrackedDescendants(_ configuration: [String]) throws {
    let script = #"""
    use strict;
    use POSIX qw(setsid);
    $| = 1;
    my ($completion, $group, $depth) = @ARGV;
    if (my $pid = fork()) { waitpid($pid, 0); exit 0; }
    if ($depth eq 'grandchild') {
        if (my $pid = fork()) { waitpid($pid, 0); exit 0; }
    }
    if ($group eq 'detached') { setsid() != -1 or die 'setsid failed'; }
    print "$$\n";
    if ($completion eq 'timeout') { sleep 2; }
    """#
    let timesOut = configuration[0] == "timeout"
    let result = try ProcessRunner().run("/usr/bin/perl", ["-e", script, "--"] + configuration,
                                        at: FileManager.default.temporaryDirectory, timeout: timesOut ? 0.4 : 4)
    #expect(result.timedOut == timesOut)
    let pid = try #require(Int32(result.output.trimmingCharacters(in: .whitespacesAndNewlines)))
    let deadline = ContinuousClock.now + .milliseconds(500)
    while Darwin.kill(pid, 0) == 0, ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    #expect(Darwin.kill(pid, 0) == -1 && errno == ESRCH)
}
#endif

@Test func commandResultBriefPreservesFirstCompilerDiagnosticWhenOutputExceedsLimit() {
    let diagnostic = "/tmp/Futaba/Sources/Client.swift:42:10: error: capture of 'URLProtocol' with non-Sendable type in a '@Sendable' closure"
    let note = "/tmp/Futaba/Sources/Client.swift:42:10: note: consider marking type as Sendable"
    let filler = String(repeating: "SwiftCompile normal arm64 /tmp/Futaba/Sources/Other.swift\n", count: 90)
    let tailSummary = "** TEST BUILD FAILED **\nThe following build commands failed:\n\tSwiftCompile normal arm64 Client.swift\n"
    let longOutput = "Build started\n" + diagnostic + "\n" + note + "\n" + filler + tailSummary
    let result = CommandResult(code: 65, signal: 0, timedOut: false, output: longOutput)
    let brief = result.brief
    #expect(brief.count <= 4000)
    #expect(brief.contains(diagnostic))
    #expect(brief.contains("** TEST BUILD FAILED **"))
    #expect(brief.contains("... (truncated) ..."))

    // When the error is already within the last 4000 characters, do not duplicate it.
    let nearEnd = filler + diagnostic + "\n" + tailSummary
    let nearBrief = CommandResult(code: 65, signal: 0, timedOut: false, output: nearEnd).brief
    #expect(nearBrief.contains(diagnostic))
    #expect(!nearBrief.contains("... (truncated) ..."))

    // Short output stays intact.
    let short = CommandResult(code: 1, signal: 0, timedOut: false, output: "short error\n").brief
    #expect(short == "short error")

    // Long compiler command line immediately before the error must not push the error out of brief.
    let longCmd = "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend " +
        String(repeating: "-I /some/very/long/include/path/Framework ", count: 80)
    let afterLongCmd = longCmd + "\n" + diagnostic + "\n" + note + "\n" + filler + tailSummary
    let briefAfterLongCmd = CommandResult(code: 65, signal: 0, timedOut: false, output: afterLongCmd).brief
    #expect(briefAfterLongCmd.count <= 4000)
    #expect(briefAfterLongCmd.contains(diagnostic))
    #expect(briefAfterLongCmd.contains("** TEST BUILD FAILED **"))
}

@Test func buildLogWriterRejectsConcurrentOpenOnSameFile() throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-buildlog-lock-\(UUID()).log")
    defer { try? FileManager.default.removeItem(at: log) }
    let first = try BuildLogWriter(url: log)
    #expect(throws: TMTError.self) {
        _ = try BuildLogWriter(url: log)
    }
    try first.append(phase: "test", result: CommandResult(code: 0, signal: 0, timedOut: false, output: "ok\n"))
    let contents = try String(contentsOf: log, encoding: .utf8)
    #expect(contents.contains("=== [test] exit=0"))
}

@Test func processRunnerHeartbeatEmitsElapsedAndLatestBuildActivity() throws {
    final class Box: @unchecked Sendable {
        let lock = NSLock()
        var ticks: [(Double, String?)] = []
        func add(_ elapsed: Double, _ activity: String?) {
            lock.lock()
            ticks.append((elapsed, activity))
            lock.unlock()
        }
        func snapshot() -> [(Double, String?)] {
            lock.lock()
            defer { lock.unlock() }
            return ticks
        }
    }
    let box = Box()
    let heartbeat = ProcessHeartbeat(interval: 0.05) { elapsed, activity in
        box.add(elapsed, activity)
    }
    let result = try ProcessRunner().run(
        "/bin/sh",
        ["-c", "printf 'Resolve Package Graph\\n'; sleep 0.35; printf 'CompileSwift normal arm64 App.swift\\n'; sleep 0.35"],
        at: FileManager.default.temporaryDirectory,
        timeout: 5,
        heartbeat: heartbeat
    )
    #expect(result.success)
    let ticks = box.snapshot()
    #expect(!ticks.isEmpty)
    #expect(ticks.contains { ($0.1 ?? "").contains("Resolve Package Graph") || ($0.1 ?? "").contains("CompileSwift") })
}

@Test func xcodeFilterGuidanceExplainsSwiftTestingParenthesesAndRanksEnumeratedTests() {
    let enumeratedJSON = """
    Command line invocation:
        xcodebuild test-without-building -enumerate-tests
    {
      "values": [
        {
          "testPlanConfigurations": [
            {
              "tests": [
                {"identifier": "OtherTests/UnrelatedSuite/otherTest()"},
                {"identifier": "FutabaTests/MediaAccessibilityDateFormatterTests/sixHundredDatesCreateOneFormatter()"},
                {"identifier": "FutabaTests/MediaAccessibilityDateFormatterTests/formatsWithLocale(_:)"},
                {"identifier": "FutabaTests/LegacyXCTestCase/testLegacy"}
              ]
            }
          ]
        }
      ]
    }
    """
    let parsed = XcodeFilterGuidance.parseEnumeratedTests(enumeratedJSON)
    #expect(parsed.count == 4)
    let missingParens = "FutabaTests/MediaAccessibilityDateFormatterTests/sixHundredDatesCreateOneFormatter"
    let msg = XcodeFilterGuidance.message(filter: missingParens, availableTests: parsed, limit: 2)
    #expect(msg.contains("Filter '\(missingParens)' matched 0 tests."))
    #expect(msg.contains("\(missingParens)()"))
    #expect(msg.contains("\(missingParens)(_:)"))
    #expect(msg.contains("Available test identifiers: FutabaTests/MediaAccessibilityDateFormatterTests/sixHundredDatesCreateOneFormatter()"))
    #expect(msg.contains("(+2 more)"))

    // Suite-level filter (2 segments) does not add the method parentheses hint.
    let suiteMsg = XcodeFilterGuidance.message(filter: "FutabaTests/MissingSuite", availableTests: parsed)
    #expect(suiteMsg.contains("matched 0 tests."))
    #expect(!suiteMsg.contains("include parentheses"))
}
