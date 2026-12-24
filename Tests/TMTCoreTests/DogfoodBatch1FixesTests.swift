import Foundation
import Testing
@testable import TMTCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private var swiftDriver: String {
    if let env = ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"], !env.isEmpty { return env }
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

private func withTemporaryDirectory<T>(_ label: String, _ body: (URL) throws -> T) throws -> T {
    let root = Workspace.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent("tmt-batch1-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

/// `swift test` wraps a child that died from a signal as exit 1 without a signal.
private func parse(_ output: String, code: Int32 = 1, signal: Int32 = 0) -> TestResult {
    TestResult.parse(CommandResult(code: code, signal: signal, timedOut: false, output: output))
}

private let emptyXCTestRun = """
Test Suite 'All tests' started at 2026-12-23 09:00:00.000
Test Suite 'All tests' passed at 2026-12-23 09:00:00.001
\t Executed 0 tests, with 0 failures (0 unexpected) in 0.0 (0.0) seconds

"""

// MARK: - F-01 runtime traps

// The samples are looped over instead of being passed as test arguments: Swift Testing prints arguments, and raw runner
// output in the log of this suite would confuse tools that read it, including this one.
private let trapMessages = [
    "Demo/A.swift:3: Precondition failed: Invalid code",
    "Demo/A.swift:3: Precondition failed",
    "Precondition failed",
    "Demo/A.swift:3: Assertion failed: Invalid state",
    "Demo/A.swift:3: Assertion failed",
    "Demo/A.swift:3: Fatal error: Index out of range",
    "Demo/A.swift:3: Fatal error",
    "Fatal error",
    "Swift runtime failure: arithmetic overflow",
    "*** Program crashed: System trap at 0x0000ffffa36c51e4 ***",
    "error: Exited with unexpected signal code 4",
    "error: Exited with unexpected signal code 5",
    "error: Exited with unexpected signal code 6",
    "error: Exited with unexpected signal code 7",
    "error: Exited with unexpected signal code 10",
    "error: Exited with unexpected signal code 11",
    "0x0000ffffa36c51e4 in main error: Exited with unexpected signal code 5"
]

@Test func wrappedRuntimeTrapIsCrashedForEveryFrameworkOrder() {
    for message in trapMessages { expectCrashed(message) }
}

private func expectCrashed(_ message: String) {
    // XCTest finished with zero tests, then Swift Testing crashed before finishing a test.
    let swiftTesting = parse(emptyXCTestRun + "◇ Test run started.\n◇ Test crashes() started.\n" + message + "\n")
    #expect(swiftTesting.state == .crashed, "\(message)")
    #expect(swiftTesting.failedTests == ["runtime-trap"])

    // XCTest crashed before finishing a test, then Swift Testing finished with zero tests.
    let xctest = parse("""
    Test Suite 'All tests' started at 2026-12-23 09:00:00.000
    Test Case 'DemoTests.testCrash' started at 2026-12-23 09:00:00.001
    \(message)
    ◇ Test run started.
    ✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.

    """)
    #expect(xctest.state == .crashed, "\(message)")

    // Some tests had already finished.
    let partial = parse("""
    ◇ Test run started.
    ◇ Test first() started.
    ✔ Test first() passed after 0.001 seconds.
    ◇ Test second() started.
    \(message)

    """)
    #expect(partial.state == .crashed, "\(message)")
}

private let outputsWithoutTrapEvidence: [(output: String, code: Int32)] = [
    // The run never started, so this is not evidence about a test.
    ("error: Exited with unexpected signal code 5\nPrecondition failed\n", 1),
    // The process was stopped from outside.
    ("◇ Test run started.\n◇ Test a() started.\nerror: Exited with unexpected signal code 9\n", 1),
    ("◇ Test run started.\n◇ Test a() started.\nerror: Exited with unexpected signal code 15\n", 1),
    ("◇ Test run started.\n◇ Test a() started.\nerror: Exited with unexpected signal code 55\n", 1),
    // Prose that only mentions the words.
    ("◇ Test run started.\n◇ Test a() started.\nFatal errors are handled\nPrecondition failed twice before\n", 1),
    // The trace could not be written, so the mutant did not cause the trap.
    ("◇ Test run started.\n◇ Test a() started.\nA.swift:1: Fatal error: Could not write targeted-mutation-swift trace\n", 1),
    // The process succeeded.
    ("◇ Test run started.\n◇ Test a() started.\nA.swift:1: Precondition failed\n", 0),
    (emptyXCTestRun + "◇ Test run started.\n✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.\n", 0)
]

@Test func trapPrefilterFindsPhrasesAtEveryPosition() {
    #expect(!RuntimeTrap.mayBeReported(in: ""))
    #expect(!RuntimeTrap.mayBeReported(in: "Fatal erro"))
    #expect(!RuntimeTrap.mayBeReported(in: "FFFatal Precondition Assertion Swift runtime ***"))
    #expect(RuntimeTrap.mayBeReported(in: "Fatal error"))
    #expect(RuntimeTrap.mayBeReported(in: "FFatal error"))
    #expect(RuntimeTrap.mayBeReported(in: "◇ log\nA.swift:1: Assertion failed"))
    #expect(RuntimeTrap.mayBeReported(in: "** *** Program crashed: x"))
}

@Test func outputWithoutTrapEvidenceIsUnconfirmed() {
    for (index, sample) in outputsWithoutTrapEvidence.enumerated() {
        #expect(parse(sample.output, code: sample.code).state == .unconfirmed, "sample \(index)")
    }
}

@Test func completedAssertionFailureMentioningATrapStaysFailed() {
    let swiftTesting = parse(emptyXCTestRun + """
    ◇ Test run started.
    ◇ Test message() started.
    A.swift:1: Precondition failed
    ✘ Test message() recorded an issue at A.swift:3:5: Expectation failed: text == "Precondition failed: x"
    ✘ Test message() failed after 0.001 seconds with 1 issue.
    ✘ Test run with 1 test in 0 suites failed after 0.001 seconds with 1 issue.
    """)
    #expect(swiftTesting.state == .failed)
    #expect(swiftTesting.failedTests == ["swift-testing:message()"])

    let xctest = parse("""
    Test Suite 'All tests' started at 2026-12-23 09:00:00.000
    Test Case 'DemoTests.testA' started at 2026-12-23 09:00:00.001
    A.swift:3: error: DemoTests.testA : XCTAssertTrue failed - Assertion failed
    Test Case 'DemoTests.testA' failed (0.001 seconds)
    Test Suite 'All tests' failed at 2026-12-23 09:00:00.002
    \t Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.001) seconds
    ◇ Test run started.
    ✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.
    """)
    #expect(xctest.state == .failed)
    #expect(xctest.failedTests == ["xctest:DemoTests.testA"])
}

@Test func completedRunsOfBothFrameworksStillPass() {
    let result = parse("""
    Test Suite 'Selected tests' started at 2026-12-23 09:00:00.000
    Test Case 'DemoTests.testA' started at 2026-12-23 09:00:00.001
    Test Case 'DemoTests.testA' passed (0.001 seconds)
    Test Suite 'Selected tests' passed at 2026-12-23 09:00:00.002
    \t Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds
    ◇ Test run started.
    ◇ Test b() started.
    ✔ Test b() passed after 0.001 seconds.
    ✔ Test run with 1 test in 0 suites passed after 0.001 seconds.
    """, code: 0)
    #expect(result.state == .passed)
    #expect(result.inventory == ["swift-testing:b()", "xctest:DemoTests.testA"])
}

// MARK: - F-07 and F-08 crash diagnostics

private let crashReasons = [
    "A.swift:3: Fatal error: boom", "A.swift:3: Precondition failed", "A.swift:3: Assertion failed: boom",
    "Swift runtime failure: overflow", "*** Program crashed: System trap at 0x1 ***",
    "error: Exited with unexpected signal code 5"
]

@Test func crashReasonSurvivesALongBacktrace() {
    let backtrace = (0..<400).map { "\($0) 0x0000ffffba2151e4 frame in Demo" }.joined(separator: "\n")
    for reason in crashReasons {
        #expect(CommandResult.isDiagnosticErrorLine(Substring(reason)), "\(reason)")
        let brief = CommandResult(code: 1, signal: 0, timedOut: false,
                                  output: "Building\n" + reason + "\n" + backtrace).brief
        #expect(brief.hasPrefix(reason), "\(reason)")
        #expect(brief.count <= 4000)
    }
}

@Test func crashReasonOutranksEarlierAssertionFailures() {
    let failures = (0..<20).map { "A.swift:\($0): error: DemoTests.testA : XCTAssertTrue failed" }.joined(separator: "\n")
    let backtrace = String(repeating: "0x0000ffffba2151e4 frame in Demo\n", count: 400)
    let brief = CommandResult(code: 1, signal: 0, timedOut: false,
                              output: failures + "\nA.swift:9: Precondition failed\n" + backtrace).brief
    #expect(brief.hasPrefix("A.swift:9: Precondition failed"))
}

@Test func lastStartedTestIgnoresTheRunMarkerAndReadsLinuxXCTest() {
    #expect(TestResult.extractLastStartedTest(from: "◇ Test run started.\n") == nil)
    #expect(TestResult.extractLastStartedTest(from: "◇ Test run started.\n◇ Test runner() started.\n") == "runner()")
    let linux = "Test Case 'DemoTests.testA' started at 2026-12-23 09:00:00.001\n"
    #expect(TestResult.extractLastStartedTest(from: linux) == "DemoTests.testA")
    #expect(TestResult.extractLastStartedTest(from: linux + "◇ Test run started.\n") == "DemoTests.testA")
    #expect(TestResult.extractLastStartedTest(from: "Test Case '-[Demo testB]' started.\n") == "-[Demo testB]")

    let runOnly = parse("◇ Test run started.\nA.swift:3: Precondition failed\n")
    #expect(runOnly.state == .crashed)
    #expect(!runOnly.detail.contains("lastTest="))
    #expect(parse(linux + "A.swift:3: Precondition failed\n").detail.contains("lastTest=DemoTests.testA"))
}

// MARK: - F-02 cleanup and descendants

private func sampleReport() -> Report {
    var stats = RunStats()
    stats.warnings = ["existing"]
    stats.interrupted = true
    return Report(findings: [], stats: stats, elapsedSeconds: 1.5, minScore: 80, ignoreLikelyEquivalent: true)
}

@Test func failedWorkspaceCleanupKeepsTheReportAndAddsAWarning() throws {
    try withTemporaryDirectory("cleanup") { root in
        var calls = 0
        let report = Campaign.finish(sampleReport(), root: root, attempts: 3, retryDelay: 0.001) {
            calls += 1
            throw TMTError("directory not empty")
        }
        #expect(calls == 3)
        let warnings = try #require(report.stats.warnings)
        #expect(warnings.count == 2)
        #expect(warnings.first == "existing")
        #expect(warnings.last?.contains(root.path) == true)
        #expect(warnings.last?.contains("directory not empty") == true)
        #expect(report.evaluation == "incomplete")
        #expect(report.stats.interrupted == true)
        #expect(report.minScore == 80)
        #expect(report.ignoreLikelyEquivalent == true)
        #expect(report.elapsedSeconds == 1.5)
    }
}

@Test func workspaceCleanupIsRetriedBeforeWarning() throws {
    try withTemporaryDirectory("retry") { root in
        var calls = 0
        let report = Campaign.finish(sampleReport(), root: root, attempts: 3, retryDelay: 0.001) {
            calls += 1
            if calls < 3 { throw TMTError("busy") }
        }
        #expect(calls == 3)
        #expect(report.stats.warnings == ["existing"])
    }
}

@Test(arguments: [0.0, 0.3])
func timeoutKillsDescendantsThatMovedToAnotherProcessGroup(killGrace: Double) throws {
    try withTemporaryDirectory("orphan") { root in
        let pidFile = root.appendingPathComponent("pid")
        // `set -m` starts the background job in its own process group. Its parent then exits, so the job is an orphan.
        let script = "(set -m; /bin/sh -c 'echo $$ > \"\(pidFile.path)\"; exec sleep 30' & sleep 0.4) & wait; sleep 30"
        let result = try ProcessRunner().run("/bin/bash", ["-c", script], at: root, timeout: 1.2, killGrace: killGrace)
        #expect(result.timedOut)
        let text = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let pid = try #require(Int32(text))
        var stopped = false
        for _ in 0..<100 where !stopped {
            // An unreaped zombie still answers signal 0 when the container has no init process.
            let state = try ProcessRunner().run("/bin/sh", ["-c", "ps -o stat= -p \(pid) 2>/dev/null || cut -d' ' -f3 /proc/\(pid)/stat 2>/dev/null || true"],
                                                at: root, timeout: 5).output.trimmingCharacters(in: .whitespacesAndNewlines)
            stopped = kill(pid, 0) != 0 || state.hasPrefix("Z")
            if !stopped { usleep(20_000) }
        }
        #expect(stopped)
        if !stopped { kill(pid, SIGKILL) }
    }
}

// MARK: - F-03 modification times

private func setTime(_ url: URL, seconds: Int, nanoseconds: Int) throws {
    let time = timespec(tv_sec: seconds, tv_nsec: nanoseconds)
    try #require(utimensat(AT_FDCWD, url.path, [time, time], AT_SYMLINK_NOFOLLOW) == 0)
}

private func time(_ url: URL) throws -> [Int] {
    let value = try #require(FileTimes.modification(of: url))
    return [value.tv_sec, value.tv_nsec]
}

@Test func workspaceCopiesAndCheckoutRestoreKeepModificationTimes() throws {
    try withTemporaryDirectory("mtime") { root in
        let project = root.appendingPathComponent("Pkg", isDirectory: true)
        let paths = ["Package.swift", "Sources/Pkg/A.swift", "Sources/Pkg/Nested/B.swift"]
        for (index, path) in paths.enumerated() {
            try write("// \(index)\n", to: project.appendingPathComponent(path))
            try setTime(project.appendingPathComponent(path), seconds: 1_600_000_000 + index, nanoseconds: 123_456_789)
        }
        let workspace = try Workspace(project: project, workspace: project)
        defer { try? workspace.cleanup() }
        let lane = try workspace.makeLane("lane")
        func verify() throws {
            for (index, path) in paths.enumerated() {
                #expect(try time(lane.source(path)) == [1_600_000_000 + index, 123_456_789], "\(path)")
            }
        }
        try verify()
        try lane.withRestoredCheckout {
            try write("changed\n", to: lane.source(paths[1]))
            try FileManager.default.removeItem(at: lane.source(paths[2]))
        }
        try verify()
        #expect(try String(contentsOf: lane.source(paths[1]), encoding: .utf8) == "// 1\n")
    }
}

@Test func treeRestoreCopiesTimesOfNestedFilesDirectoriesAndLinks() throws {
    try withTemporaryDirectory("tree") { root in
        let source = root.appendingPathComponent("a", isDirectory: true)
        let copy = root.appendingPathComponent("b", isDirectory: true)
        for tree in [source, copy] {
            try write("x", to: tree.appendingPathComponent("sub/file.o"))
            try FileManager.default.createSymbolicLink(atPath: tree.appendingPathComponent("link").path, withDestinationPath: "sub/file.o")
        }
        let entries = ["sub/file.o", "link", "sub", ""]
        for (index, entry) in entries.enumerated() {
            try setTime(source.appendingPathComponent(entry), seconds: 1_500_000_000 + index, nanoseconds: 42)
        }
        FileTimes.restoreTree(from: source, to: copy)
        for (index, entry) in entries.enumerated() {
            #expect(try time(copy.appendingPathComponent(entry)) == [1_500_000_000 + index, 42], "\(entry)")
        }
    }
}

@Test func buildCacheKeepsArtifactModificationTimes() throws {
    try withTemporaryDirectory("cache-mtime") { root in
        let project = root.appendingPathComponent("Pkg", isDirectory: true)
        try write("// swift-tools-version: 6.0\n", to: project.appendingPathComponent("Package.swift"))
        let workspace = try Workspace(project: project, workspace: project)
        defer { try? workspace.cleanup() }
        let cache = try #require(try BaselineBuildCache(location: root.appendingPathComponent("cache"), workspace: workspace))
        let artifact = "debug/Pkg.build/A.o"
        let cold = try cache.prepare(workspace, key: "k").lane
        try write("object", to: cold.build.appendingPathComponent(artifact))
        try setTime(cold.build.appendingPathComponent(artifact), seconds: 1_600_000_000, nanoseconds: 987_654_321)
        try cache.stage(cold, key: "k")
        try cache.publish()
        let warm = try cache.prepare(workspace, key: "k")
        #expect(warm.hit)
        #expect(try time(warm.lane.build.appendingPathComponent(artifact)) == [1_600_000_000, 987_654_321])
    }
}

@Test func releasedBuildCacheIsFreeWhileASpawnedProcessStillHoldsItsLockFile() throws {
    try withTemporaryDirectory("cache-lock") { root in
        let project = root.appendingPathComponent("Pkg", isDirectory: true)
        try write("// swift-tools-version: 6.0\n", to: project.appendingPathComponent("Package.swift"))
        let workspace = try Workspace(project: project, workspace: project)
        defer { try? workspace.cleanup() }
        let location = root.appendingPathComponent("cache")
        var cache = try BaselineBuildCache(location: location, workspace: workspace)
        #expect(cache != nil)
        #expect(try BaselineBuildCache(location: location, workspace: workspace) == nil)

        // Until it executes its program, a process spawned by another thread has a copy of every descriptor.
        let slot = try #require(FileManager.default.contentsOfDirectory(at: location, includingPropertiesForKeys: nil).first)
        var lock = stat()
        #expect(stat(slot.appendingPathComponent("lock").path, &lock) == 0)
        let held = (Int32(0)..<1024).filter { descriptor in
            var info = stat()
            return fstat(descriptor, &info) == 0 && info.st_dev == lock.st_dev && info.st_ino == lock.st_ino
        }
        let copies = held.map { dup($0) }
        defer { for copy in copies where copy >= 0 { close(copy) } }
        // Without a real copy, the lock would be free even if closing the cache did not release it.
        try #require(copies.count == 1 && copies.allSatisfy { $0 >= 0 }, "dup returned \(copies) for \(held)")
        cache = nil
        #expect(try BaselineBuildCache(location: location, workspace: workspace) != nil)
    }
}

@Test func sourceEditsAlwaysAdvanceTheModificationTime() throws {
    try withTemporaryDirectory("edit") { root in
        let file = root.appendingPathComponent("A.swift")
        try FileTimes.write("0", to: file)
        var previous = try time(file)
        for index in 1...50 {
            try FileTimes.write("\(index)", to: file)
            let current = try time(file)
            #expect(previous.lexicographicallyPrecedes(current))
            previous = current
        }
        // A source from a clock that runs ahead must still look edited.
        let future = Int(Date().timeIntervalSince1970) + 3_600
        try setTime(file, seconds: future, nanoseconds: 7)
        try FileTimes.write("mutated", to: file)
        #expect(try time(file) == [future + 1, 7])
        #expect(try String(contentsOf: file, encoding: .utf8) == "mutated")
    }
}

// MARK: - F-04 direct replay

@Test func testBundlesAreFoundThroughASymlinkedDebugDirectory() throws {
    try withTemporaryDirectory("bundles") { root in
        let build = root.appendingPathComponent("build", isDirectory: true)
        let products = build.appendingPathComponent("aarch64-unknown-linux-gnu/debug", isDirectory: true)
        try write("", to: products.appendingPathComponent("PkgPackageTests.xctest"))
        try write("", to: products.appendingPathComponent("Pkg.o"))
        #expect(DirectSwiftTests.testBundles(in: build).isEmpty)
        try FileManager.default.createSymbolicLink(atPath: build.appendingPathComponent("debug").path,
                                                   withDestinationPath: "aarch64-unknown-linux-gnu/debug")
        let bundles = DirectSwiftTests.testBundles(in: build)
        #expect(bundles.map(\.lastPathComponent) == ["PkgPackageTests.xctest"])
        #expect(bundles.first?.path.contains("aarch64-unknown-linux-gnu") == true)
    }
}

// MARK: - F-12 deterministic reachability

@Test func readyMarkerSeparatesAnEmptyTraceFromBrokenTracing() throws {
    try withTemporaryDirectory("marker") { root in
        #expect(!Observations(path: root).isUsable)
        try Observations.arm(root)
        let armed = Observations(path: root)
        #expect(armed.isUsable && !armed.provesReachability)
        #expect(!armed.reached("site"))
        #expect(!Observations(path: root.appendingPathComponent("missing")).isUsable)
        #expect(throws: TMTError.self) { try Observations.arm(root.appendingPathComponent("missing")) }
    }
}

@Test func deterministicReportsUnreachedWhenNoSelectedSiteIsReached() throws {
    try withTemporaryDirectory("unreached") { root in
        try write("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Demo", targets: [
            .target(name: "Demo"), .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ])
        """, to: root.appendingPathComponent("Package.swift"))
        try write("""
        public func used(_ x: Int) -> Int { x }
        public func neverCalled(_ x: Int) -> Bool {
            return x >= 18
        }
        """, to: root.appendingPathComponent("Sources/Demo/Demo.swift"))
        try write("""
        import Demo
        import Testing
        @Test func callsUsed() { #expect(used(1) == 1) }
        """, to: root.appendingPathComponent("Tests/DemoTests/DemoTests.swift"))
        var config = Configuration(project: root, swift: swiftDriver)
        config.deterministic = true
        let report = try Campaign.run(config)
        #expect(!report.findings.isEmpty)
        #expect(report.findings.allSatisfy { $0.status == .unreached })
        #expect(report.stats.mutationReplays == 0)
        #expect(report.stats.sourceRuns == 0)
        #expect(report.stats.warnings?.contains { $0.contains("--deterministic declares") } == true)
    }
}

// MARK: - F-16 build cache key

@Test(arguments: ["baseline.json", "mutation/baseline.json"])
func baselineInsideTheProjectDoesNotChangeTheBuildCacheKey(path: String) throws {
    try withTemporaryDirectory("key") { root in
        let project = root.appendingPathComponent("Pkg", isDirectory: true)
        try write("// swift-tools-version: 6.0\n", to: project.appendingPathComponent("Package.swift"))
        try write("public let x = 1\n", to: project.appendingPathComponent("Sources/Pkg/A.swift"))
        try write("[\"unrelated\"]\n", to: project.appendingPathComponent("Fixtures/ids.json"))
        let compiler = root.appendingPathComponent("fake-swift")
        try write("#!/bin/sh\necho 'fixture compiler'\n", to: compiler)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: compiler.path)
        let config = Configuration(project: project, swift: compiler.path)
        let baseline = project.appendingPathComponent(path)

        func key(excluding excluded: URL? = nil) throws -> String {
            let workspace = try Workspace(project: project, workspace: project, excludingPaths: excluded.map { [$0] } ?? [])
            defer { try? workspace.cleanup() }
            return try BaselineBuildCache.key(workspace: workspace, config: config)
        }

        let first = try key(excluding: baseline)
        try write("""
        {"schema":1,"entries":[{"id":"abc","file":"Sources/Pkg/A.swift","line":1,"rule":"r","before":"1","after":"2"}]}
        """, to: baseline)
        #expect(try key(excluding: baseline) == first)
        // A non-excluded file (even with identical JSON content) remains a real build input.
        #expect(try key() != first)
        // Real inputs still invalidate the cache.
        try write("[\"changed\"]\n", to: project.appendingPathComponent("Fixtures/ids.json"))
        #expect(try key(excluding: baseline) != first)
    }
}
