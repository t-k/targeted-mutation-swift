import Foundation
import Testing
@testable import TMTCore

private func locateBuiltCLIBinaryV092() -> URL? {
    let fm = FileManager.default
    let testBinDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
    var candidates: [URL] = [
        testBinDir.appendingPathComponent("targeted-mutation-swift"),
        testBinDir.deletingLastPathComponent().appendingPathComponent("targeted-mutation-swift")
    ]
    var cursor = testBinDir
    for _ in 0..<5 {
        if cursor.pathExtension == "xctest" {
            candidates.insert(cursor.deletingLastPathComponent().appendingPathComponent("targeted-mutation-swift"), at: 0)
            break
        }
        cursor.deleteLastPathComponent()
    }
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    candidates.append(packageRoot.appendingPathComponent(".build/out/Products/Debug/targeted-mutation-swift"))
    candidates.append(packageRoot.appendingPathComponent(".build/debug/targeted-mutation-swift"))
    return candidates.first { fm.isExecutableFile(atPath: $0.path) }
}

private func systemSwiftDriver() -> String {
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

@Test func equatableComparableAndCompoundComparisonsReceiveSharedSchemaAndRejectUnsafe() throws {
    let source = """
    import Foundation

    enum Mode { case idle, running }
    struct Endpoint { let scheme: String?; let host: String? }

    func checkSimple(_ scope: String, _ mode: Mode, _ deadline: Date, _ endpoint: Endpoint?) -> Bool {
        if scope == "runnable" { return true }
        if mode == .running { return true }
        if Date() < deadline { return true }
        if endpoint?.scheme == "https" { return true }
        if (scope == "ok") { return true }
        return scope == "ok"
    }

    func checkMultiAndOperators(_ target: Endpoint, _ control: Endpoint, _ scheme: String?, _ a: Int, _ b: Int) -> Int {
        if target.scheme == control.scheme, target.host == control.host {
            return 1
        }
        if a + 1 == b {
            return 2
        }
        if !(scheme == "blocked") {
            return 3
        }
        if target.scheme == control.scheme && target.host == control.host {
            return 4
        }
        guard scheme == "https" || scheme == "http" else {
            return 0
        }
        return (scheme == "https") ? 5 : 6
    }

    func checkUnsafe(_ items: [String], _ fetch: () throws -> String, _ asyncFetch: () async -> String) async throws -> Bool {
        if try fetch() == "ok" { return true }
        if await asyncFetch() == "ok" { return true }
        let matched = items.contains { $0 == "ok" }
        let assigned = (items.first == "ok")
        return matched && assigned
    }
    """

    let candidates = try Scanner.scan(file: "Sources/Demo/Checks.swift", source: source, full: false)
    func byLine(_ line: Int) -> [Candidate] {
        candidates.filter { $0.line == line }
    }

    // Line 7: if scope == "runnable"
    let l7 = byLine(7)
    try #require(l7.count == 1)
    #expect(l7[0].schema != nil)
    #expect(l7[0].schema?.integerParameter == nil)
    #expect(l7[0].schema?.staticIntComparison == nil)

    // Line 8: if mode == .running
    let l8 = byLine(8)
    try #require(l8.count == 1)
    #expect(l8[0].schema != nil)

    // Line 9: if Date() < deadline (comparison-boundary + comparison-negation)
    let l9 = byLine(9)
    try #require(l9.count == 2)
    #expect(l9.allSatisfy { $0.schema != nil && $0.schema?.integerParameter == nil })

    // Line 10: if endpoint?.scheme == "https"
    let l10 = byLine(10)
    try #require(l10.count == 1)
    #expect(l10[0].schema != nil)

    // Line 11: if (scope == "ok")
    let l11 = byLine(11)
    try #require(l11.count == 1)
    #expect(l11[0].schema != nil)

    // Line 12: return scope == "ok"
    let l12 = byLine(12)
    try #require(l12.count == 1)
    #expect(l12[0].schema != nil)

    // Line 16: comma-separated conditions `if target.scheme == control.scheme, target.host == control.host`
    let l16 = byLine(16)
    try #require(l16.count == 2)
    #expect(l16.allSatisfy { $0.schema != nil })
    let s16a = try #require(l16[0].schema)
    let s16b = try #require(l16[1].schema)
    #expect(s16a.end < s16b.start, "Comma-separated condition schemas must not overlap")

    // Line 19: arithmetic comparison `if a + 1 == b` (root operator is ==, guaranteed Bool)
    let l19 = byLine(19)
    try #require(l19.count == 1)
    #expect(l19[0].schema != nil)

    // Lines 22, 25, 28: comparisons under `!`, `&&`, `||` stay source-only so custom Predicate DSLs never fail shared build
    #expect(byLine(22).allSatisfy { $0.schema == nil })
    #expect(byLine(25).allSatisfy { $0.schema == nil })
    #expect(byLine(28).allSatisfy { $0.schema == nil })

    // Line 31: parenthesized ternary condition
    let l31 = byLine(31)
    try #require(l31.count == 1)
    #expect(l31[0].schema != nil)

    // Unsafe contexts must NOT receive a shared schema
    #expect(byLine(35).allSatisfy { $0.schema == nil }) // try fetch() == "ok"
    #expect(byLine(36).allSatisfy { $0.schema == nil }) // await asyncFetch() == "ok"
    #expect(byLine(37).allSatisfy { $0.schema == nil }) // closure { $0 == "ok" }
    #expect(byLine(38).allSatisfy { $0.schema == nil }) // let assigned = (items.first == "ok")
}

@Test func equatableAndFunctionCallComparisonsRunInSharedReplayWithoutSourceBuildsOrDoubleEvaluation() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v092-equatable-shared-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ]
    )
    """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let demoSource = """
    import Foundation

    public enum Status: Equatable, Sendable { case idle, running }

    public struct Endpoint: Sendable {
        public let scheme: String?
        public let host: String?
        public init(scheme: String?, host: String?) {
            self.scheme = scheme
            self.host = host
        }
    }

    public final class Ticker {
        public var calls = 0
        public init() {}
        public func next() -> Int {
            calls += 1
            return calls
        }
    }

    public final class CountingToken: Equatable {
        public let value: Int
        public var eqCalls = 0
        public init(_ value: Int) { self.value = value }
        public static func == (lhs: CountingToken, rhs: CountingToken) -> Bool {
            lhs.eqCalls += 1
            return true
        }
    }

    public func sameToken(_ lhs: CountingToken, _ rhs: CountingToken) -> Bool {
        return lhs == rhs
    }

    public func evaluate(scope: String, status: Status, target: Endpoint, control: Endpoint, ticker: Ticker, limit: Int) -> Bool {
        if scope == "runnable" { return true }
        if status == .running { return true }
        if target.scheme == control.scheme, target.host == control.host { return true }
        if ticker.next() < limit { return true }
        return false
    }
    """
    try demoSource.write(to: root.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    // Verify Instrumentation does NOT emit recordMutant for non-Int CountingToken comparison
    let scanned = try Scanner.scan(file: "Sources/Demo/Demo.swift", source: demoSource, full: false)
    let tokenCandidate = try #require(scanned.first { $0.expression == "lhs == rhs" })
    #expect(tokenCandidate.schema != nil)
    #expect(tokenCandidate.schema?.staticIntComparison == nil)

    try """
    import XCTest
    @testable import Demo

    final class DemoTests: XCTestCase {
        func testAllBranchesAndSingleEvaluation() {
            let httpsA = Endpoint(scheme: "https", host: "a.example")
            let httpsB = Endpoint(scheme: "https", host: "b.example")
            let httpA = Endpoint(scheme: "http", host: "a.example")

            XCTAssertTrue(evaluate(scope: "runnable", status: .idle, target: httpsA, control: httpA, ticker: Ticker(), limit: 0))
            XCTAssertTrue(evaluate(scope: "other", status: .running, target: httpsA, control: httpA, ticker: Ticker(), limit: 0))
            XCTAssertTrue(evaluate(scope: "other", status: .idle, target: httpsA, control: httpsA, ticker: Ticker(), limit: 0))
            XCTAssertFalse(evaluate(scope: "other", status: .idle, target: httpsA, control: httpsB, ticker: Ticker(), limit: 0))
            XCTAssertFalse(evaluate(scope: "other", status: .idle, target: httpsA, control: httpA, ticker: Ticker(), limit: 0))

            let t1 = Ticker()
            XCTAssertTrue(evaluate(scope: "other", status: .idle, target: httpsA, control: httpA, ticker: t1, limit: 2))
            XCTAssertEqual(t1.calls, 1, "Function call operand must be evaluated exactly once")

            let t2 = Ticker()
            XCTAssertFalse(evaluate(scope: "other", status: .idle, target: httpsA, control: httpA, ticker: t2, limit: 1))
            XCTAssertEqual(t2.calls, 1)
        }

        func testEquatableOperatorEvaluatedOnceWithoutSideEffectInflation() {
            let a = CountingToken(1)
            let b = CountingToken(1)
            _ = sameToken(a, b)
            // Only checks call count (not return value): if shared replay double-evaluated ==, this would spuriously kill.
            XCTAssertEqual(a.eqCalls, 1)
        }
    }
    """.write(to: root.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    var config = Configuration(project: root, swift: systemSwiftDriver())
    config.jobs = 1
    let report = try Campaign.run(config)
    #expect(report.stats.sourceRuns == 0, "All Equatable/Comparable comparisons should stay in shared-replay")
    #expect(report.stats.builds == 2, "Expected 1 baseline build + 1 shared build")
    #expect(report.findings.count == 7)
    let tokenFinding = try #require(report.findings.first { $0.candidate.expression == "lhs == rhs" })
    #expect(tokenFinding.status == .assertionGap || tokenFinding.status == .survivor,
            "CountingToken == must not be spuriously killed by double evaluation; got \(tokenFinding.status)")
    let otherFindings = report.findings.filter { $0.candidate.expression != "lhs == rhs" }
    #expect(otherFindings.allSatisfy { $0.status == .killed && $0.evidence == "replayed" })
}

@Test func assessmentSharedTimeoutConfirmsOnlyWhenActivated() {
    let timedOut = TestResult(state: .timedOut, inventory: [], failedTests: [], detail: "process timedOut=true")
    let baseline = ["xctest:-[DemoTests testA]"]
    #expect(Assessment.shared(timedOut, baseline: baseline, activated: true, reached: true) == .timeout)
    #expect(Assessment.shared(timedOut, baseline: baseline, activated: false, reached: true) == nil)
    #expect(Assessment.shared(timedOut, baseline: baseline, activated: false, reached: false) == nil)
}

@Test func activatedSharedTimeoutConfirmsWithoutSourceFallbackAndRespectsTimeoutAsKilledAndAudit() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v092-activated-timeout-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let readySource = """
    public func isReady(_ schemaVersion: Int) -> Bool {
        return schemaVersion == 1
    }
    """
    try readySource.write(to: project.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)
    let readyCandidates = try Scanner.scan(file: "Sources/Demo/Demo.swift", source: readySource, full: false)
    let readySiteStart = try #require(readyCandidates.first?.schema?.start)

    let fakeSwift = root.appendingPathComponent("fake-swift.sh")
    try """
    #!/bin/sh
    if [ "$1" = "package" ]; then
      printf '{"targets":[{"name":"Demo","path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}\\n'
      exit 0
    fi
    if [ "$1" = "build" ]; then
      if [ -n "$TMT_FAKE_BUILD_HANG" ] && grep -Eq '^[[:space:]]*return schemaVersion != 1$' Sources/Demo/Demo.swift 2>/dev/null; then
        sleep 5
      fi
      exit 0
    fi
    if [ "$1" = "test" ]; then
      if [ -n "$TMT_SWIFT_RUN_VARIANT" ]; then
        if [ -n "$TMT_SWIFT_RUN_TRACE" ]; then
          : > "$TMT_SWIFT_RUN_TRACE/a-$TMT_SWIFT_RUN_VARIANT"
        fi
        sleep 5
      fi
      if [ -z "$TMT_SWIFT_RUN_TRACE" ] && grep -Eq '^[[:space:]]*return schemaVersion != 1$' Sources/Demo/Demo.swift 2>/dev/null; then
        sleep 5
      fi
      if [ -n "$TMT_SWIFT_RUN_TRACE" ] && [ -z "$TMT_SWIFT_RUN_VARIANT" ]; then
        : > "$TMT_SWIFT_RUN_TRACE/r-0_\(readySiteStart)"
      fi
      printf "Test Suite 'All tests' started at 2026-12-01 00:00:00.000\\n"
      printf "Test Case '-[DemoTests.ReadyTests testReady]' started.\\n"
      printf "Test Case '-[DemoTests.ReadyTests testReady]' passed (0.001 seconds).\\n"
      printf "Test Suite 'All tests' passed at 2026-12-01 00:00:00.001.\\n"
      printf "Executed 1 test, with 0 failures (0 unexpected) in 0.001 (0.001) seconds\\n"
      exit 0
    fi
    exit 1
    """.write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeSwift.path)

    // 1. Default (timeoutAsKilled == false): activated shared-replay timeout confirms directly without source fallback.
    var defaultConfig = Configuration(project: project, swift: fakeSwift.path)
    defaultConfig.timeout = 0.35
    defaultConfig.jobs = 1
    let defaultReport = try Campaign.run(defaultConfig)
    #expect(defaultReport.findings.count == 1)
    let defaultFinding = try #require(defaultReport.findings.first)
    #expect(defaultFinding.status == .timeout)
    #expect(defaultFinding.evidence == "replayed")
    #expect(defaultFinding.routeReason == nil)
    #expect(defaultReport.stats.sourceRuns == 0)
    #expect(defaultReport.exitCode == 3)
    #expect(defaultFinding.detail?.contains("Test timed out after ") == true)
    #expect(defaultFinding.detail?.contains("timeout limit: 0.35s") == true)

    // 2. --audit with timeoutAsKilled == false: matching test timeouts reconcile to audited .timeout (not audit-disagreement).
    var auditDefaultConfig = defaultConfig
    auditDefaultConfig.audit = true
    let auditDefaultReport = try Campaign.run(auditDefaultConfig)
    let auditDefaultFinding = try #require(auditDefaultReport.findings.first)
    #expect(auditDefaultFinding.status == .timeout)
    #expect(auditDefaultFinding.evidence == "replayed+source-audit")
    #expect(auditDefaultFinding.detail?.contains("Test timed out after ") == true)
    #expect(auditDefaultReport.exitCode == 3)

    // 3. timeoutAsKilled == true: activated shared-replay timeout becomes .killed with ["timeout"] and no source fallback.
    var killedConfig = defaultConfig
    killedConfig.timeoutAsKilled = true
    let killedReport = try Campaign.run(killedConfig)
    #expect(killedReport.findings.count == 1)
    let killedFinding = try #require(killedReport.findings.first)
    #expect(killedFinding.status == .killed)
    #expect(killedFinding.evidence == "replayed")
    #expect(killedFinding.failedTests == ["timeout"])
    #expect(killedFinding.detail?.contains("Test timed out after ") == true)
    #expect(killedReport.stats.sourceRuns == 0)
    #expect(killedReport.exitCode == 0)

    // 4. --audit + --timeout-as-killed reconciles shared & source timeouts cleanly as killed.
    var auditConfig = killedConfig
    auditConfig.audit = true
    let auditReport = try Campaign.run(auditConfig)
    let auditFinding = try #require(auditReport.findings.first)
    #expect(auditFinding.status == .killed)
    #expect(auditFinding.evidence == "replayed+source-audit")
    #expect(auditFinding.failedTests == ["timeout"])
    #expect(auditReport.exitCode == 0)

    // 5. --source-only + --timeout-as-killed converts source test timeout to killed.
    var sourceConfig = killedConfig
    sourceConfig.sourceOnly = true
    sourceConfig.rules = ["comparison-negation"]
    let sourceReport = try Campaign.run(sourceConfig)
    let sourceFinding = try #require(sourceReport.findings.first)
    #expect(sourceFinding.status == .killed)
    #expect(sourceFinding.evidence == "source-replay")
    #expect(sourceFinding.failedTests == ["timeout"])
    #expect(sourceReport.exitCode == 0)

    // 6. Build timeout must NEVER become killed even when timeoutAsKilled == true,
    //    and under --audit a shared test timeout vs source build timeout must report audit-disagreement.
    let buildHangSwift = root.appendingPathComponent("fake-build-hang-swift.sh")
    try """
    #!/bin/sh
    export TMT_FAKE_BUILD_HANG=1
    exec "\(fakeSwift.path)" "$@"
    """.write(to: buildHangSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: buildHangSwift.path)

    var buildTimeoutConfig = Configuration(project: project, swift: buildHangSwift.path)
    buildTimeoutConfig.sourceOnly = true
    buildTimeoutConfig.rules = ["comparison-negation"]
    buildTimeoutConfig.timeout = 2.0
    buildTimeoutConfig.buildTimeout = 0.3
    buildTimeoutConfig.timeoutAsKilled = true
    buildTimeoutConfig.jobs = 1
    let buildTimeoutReport = try Campaign.run(buildTimeoutConfig)
    let buildTimeoutFinding = try #require(buildTimeoutReport.findings.first)
    #expect(buildTimeoutFinding.status == .timeout)
    #expect(buildTimeoutFinding.evidence == "source-build")
    #expect(buildTimeoutReport.exitCode == 3)

    var auditMismatchConfig = Configuration(project: project, swift: buildHangSwift.path)
    auditMismatchConfig.audit = true
    auditMismatchConfig.timeout = 0.35
    auditMismatchConfig.buildTimeout = 0.3
    auditMismatchConfig.jobs = 1
    let auditMismatchReport = try Campaign.run(auditMismatchConfig)
    let auditMismatchFinding = try #require(auditMismatchReport.findings.first)
    #expect(auditMismatchFinding.status == .auditDisagreement)
    #expect(auditMismatchReport.stats.mutationReplays == 1)
    #expect(auditMismatchReport.stats.sourceRuns == 1)
    #expect(auditMismatchReport.exitCode == 3)
}

@Test func timeoutAsKilledConfigCheckpointFingerprintAndListEmptyScopeHint() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v092-config-list-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("EmptyPkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Empty"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "EmptyPkg", targets: [.target(name: "Empty")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public struct Empty {}
    """.write(to: project.appendingPathComponent("Sources/Empty/Empty.swift"), atomically: true, encoding: .utf8)

    // 1. ProjectConfig parses timeout_as_killed in TOML and [swiftpm] section
    let tomlURL = root.appendingPathComponent("tmt.toml")
    try """
    timeout_as_killed = false

    [swiftpm]
    timeout_as_killed = true
    """.write(to: tomlURL, atomically: true, encoding: .utf8)
    let loaded = try ProjectConfig.load(from: tomlURL)
    #expect(loaded.timeoutAsKilled == false)
    #expect(loaded.resolved(forXcode: false).timeoutAsKilled == true)
    #expect(loaded.resolved(forXcode: true).timeoutAsKilled == false)

    // 2. Journal identity changes when timeoutAsKilled toggles
    let workspace = try Workspace(project: project, workspace: project)
    defer { try? workspace.cleanup() }
    var cfgOff = Configuration(project: project, swift: systemSwiftDriver())
    cfgOff.timeoutAsKilled = false
    var cfgOn = cfgOff
    cfgOn.timeoutAsKilled = true
    let idOff = try Journal.identity(workspace: workspace, configuration: cfgOff, candidates: [])
    let idOn = try Journal.identity(workspace: workspace, configuration: cfgOn, candidates: [])
    #expect(idOff != idOn)

    // 3. CLI `list` prints emptyScopeReason to stderr while keeping stdout clean
    let cli = try #require(locateBuiltCLIBinaryV092())
    let proc = Process()
    proc.executableURL = cli
    proc.arguments = ["list", project.path, "--no-config"]
    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe
    try proc.run()
    proc.waitUntilExit()
    let stdout = String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    let stderr = String(decoding: errPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(proc.terminationStatus == 0)
    #expect(stdout.isEmpty)
    #expect(stderr.contains("No candidates selected: no mutation sites found in selected source files"))

    // JSON format still outputs valid empty JSON array on stdout + hint on stderr
    let jsonProc = Process()
    jsonProc.executableURL = cli
    jsonProc.arguments = ["list", project.path, "--no-config", "--format", "json"]
    let jsonOutPipe = Pipe()
    let jsonErrPipe = Pipe()
    jsonProc.standardOutput = jsonOutPipe
    jsonProc.standardError = jsonErrPipe
    try jsonProc.run()
    jsonProc.waitUntilExit()
    let jsonStdoutData = jsonOutPipe.fileHandleForReading.readDataToEndOfFile()
    let jsonStderr = String(decoding: jsonErrPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(jsonProc.terminationStatus == 0)
    let decoded = try #require(JSONSerialization.jsonObject(with: jsonStdoutData) as? [Any])
    #expect(decoded.isEmpty)
    #expect(jsonStderr.contains("No candidates selected: no mutation sites found in selected source files"))
}
