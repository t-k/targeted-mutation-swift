import Foundation
import Testing
@testable import TMTCore

private func fixture() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cross-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo")])
    """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    let code = (1...8).map { "public func f\($0)(_ x: Int) -> Bool { x >= \($0) }" }.joined(separator: "\n")
    try code.write(to: root.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)
    return root
}

@Test func crossLanguageInputOutputCollisions() throws {
    let cli = try builtCLI()
    // Generated from cross-lang.pict with all six mandatory seeds.
    let rows = """
    baseline out same
    baseline write-baseline same
    baseline write-baseline link
    discovered build-log same
    replay json-out link
    explicit checkpoint same
    explicit out link
    explicit write-baseline same
    replay out same
    discovered checkpoint link
    explicit json-out same
    baseline build-log link
    replay checkpoint link
    replay build-log same
    discovered json-out link
    discovered out same
    baseline checkpoint same
    replay write-baseline same
    explicit build-log same
    discovered write-baseline link
    baseline json-out link
    """
    for row in rows.split(separator: "\n") {
        let cells = row.split(separator: " ")
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent(cells[0] == "discovered" ? "tmt.toml" : "input.json")
        let content: String
        var args = ["list", root.path]
        switch cells[0] {
        case "baseline":
            content = #"{"schema":1,"entries":[]}"#
            args += ["--baseline", input.path]
        case "replay":
            content = #"{"candidate":{"id":"alive"},"status":"source-survivor"}"#
            args += ["--replay-survivors", input.path]
        case "explicit":
            content = "{}"
            args += ["--config", input.path]
        default:
            content = "jobs = 2"
        }
        try content.write(to: input, atomically: true, encoding: .utf8)
        let output = cells[2] == "same" ? input : root.appendingPathComponent("alias.json")
        if output != input { try FileManager.default.linkItem(at: input, to: output) }
        args += ["--\(cells[1])", output.path]
        let result = try ProcessRunner().run(cli.path, args, at: root, timeout: 30)
        if row == "baseline write-baseline same" {
            #expect(result.success, "\(result.output)")
        } else {
            #expect(result.code == 1 && result.output.contains("must be different files"), "\(row): \(result.output)")
        }
        #expect(try String(contentsOf: input, encoding: .utf8) == content, "\(row)")
    }
}

@Test func crossLanguageSourceBuildsShareJobs() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let log = root.appendingPathComponent("builds")
    let driver = root.appendingPathComponent("swift")
    try """
    #!/bin/sh
    case "$1" in
      --version) echo 'Swift version 6.0' ;;
      package) echo '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}' ;;
      build)
        while [ "$1" != "--jobs" ] && [ "$#" -gt 0 ]; do shift; done
        echo "+$2" >> "\(log.path)"
        sleep 0.15
        echo "-$2" >> "\(log.path)" ;;
      test)
        echo "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)."
        echo "Test Suite 'All tests' passed at 2026-11-30."
        echo "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds" ;;
    esac
    """.write(to: driver, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: root, swift: driver.path)
    config.sourceOnly = true
    config.rules = ["comparison-boundary"]
    config.workers = 8
    config.jobs = 2
    final class Lines: @unchecked Sendable { var lines: [String] = [] }
    let output = Lines()
    let report = try Campaign.run(config) { output.lines.append($0) }
    #expect(output.lines.contains { $0.contains("Evaluating 8 source candidates") && $0.contains("2 workers") })
    #expect(report.stats.sourceRuns == 8)
    var active = 0
    let events = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
    #expect(events.count == 18)
    for event in events {
        active += try #require(Int(event))
        #expect((0...config.jobs).contains(active), "\(events)")
    }
    #expect(active == 0)
}

@Test func crossLanguageProgressUsesWorkerTime() throws {
    final class Lines: @unchecked Sendable { var lines: [String] = [] }
    let output = Lines()
    let telemetry = Telemetry { output.lines.append($0) }
    telemetry.selected(9, resumed: 0)
    telemetry.beginEvaluation(mode: "shared", candidates: 5, perCandidateSeconds: 1, parallelism: 2,
                              source: .init(candidates: 3, perCandidateSeconds: 4, parallelism: 1))
    func candidate(_ id: String) -> Candidate {
        Candidate(id: id, file: "Demo.swift", line: 1, column: 1, utf16Column: 1, endLine: 1,
                  endUTF16Column: 2, rule: "comparison-boundary", before: ">=", after: ">",
                  suggestion: nil, suppression: nil, expression: nil, likelyEquivalent: nil, start: 0, end: 2, schema: nil)
    }
    let start = ContinuousClock.now
    func finish(_ id: String, _ elapsed: Int, _ offset: Int, evidence: String = "replayed", reused: String? = nil) {
        let end = start + .seconds(offset)
        telemetry.complete(Finding(candidate(id), .killed, evidence, reusedFrom: reused), since: end - .seconds(elapsed), now: end)
    }
    finish("first", 10, 10)
    #expect(output.lines.last?.contains(" ETA 32s") == true)
    finish("second", 2, 10) // Throttled output still updates the EMA to 8s.
    telemetry.complete(Finding(candidate("alias"), .killed, "replayed", reusedFrom: "first"), isAlias: true, now: start + .seconds(11))
    #expect(output.lines.last?.contains(" ETA 24s") == true)
    telemetry.workerFinished()
    finish("skipped", 100, 12, evidence: "sibling-survivor")
    #expect(output.lines.last?.contains(" ETA 28s") == true)
    finish("probe", 100, 13, evidence: "observed")
    #expect(output.lines.last?.contains(" ETA 20s") == true)
    finish("semantic", 100, 14, reused: "first")
    #expect(output.lines.last?.contains(" ETA 12s") == true)
    telemetry.beginEvaluation(mode: "source", candidates: 3, perCandidateSeconds: 1, parallelism: 3)
    finish("source", 4, 17, evidence: "source-replay")
    #expect(output.lines.last?.contains(" ETA 4s") == true)
    finish("tail", 8, 25, evidence: "source-replay")
    #expect(output.lines.last?.contains(" ETA 5s") == true)
    finish("last", 1, 26, evidence: "source-replay")
    #expect(output.lines.last?.contains(" ETA ") == false)
}

@Test func crossLanguageTraceRequiresTargetAndProcessCoverage() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let test = root.appendingPathComponent("Checks.swift")
    try "import Testing".write(to: test, atomically: true, encoding: .utf8)
    let module = SwiftPMInventory.Target(path: "Sources/Demo", sources: ["Demo.swift"], type: "library")
    let suite = SwiftPMInventory.Target(path: ".", sources: ["Checks.swift"], type: "test")
    let inventory = SwiftPMInventory(targets: [module, suite])
    let file = "Sources/Demo/Demo.swift"
    let candidate = try #require(try Scanner.scan(file: file, source: "func f(_ x: Int) -> Bool { x >= 1 }", full: false).first)
    let variants = [candidate.id: Variant(candidate: candidate, selector: 1, site: "a")]
    let trace = root.appendingPathComponent("trace")
    try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: false)
    try Data().write(to: trace.appendingPathComponent("r-a"))
    let xcodePaths = inventory.paths(includeTestTargets: true)
    func covers(_ targets: SwiftPMInventory?, _ path: URL) -> Bool {
        Observations(path: path).coversTargets(targets, project: root, variants: variants, compiledXcodeSources: xcodePaths)
    }
    let objc = root.appendingPathComponent("Helper.m")
    try "void launch(void) { unsetenv(key); }".write(to: objc, atomically: true, encoding: .utf8)
    #expect(!covers(nil, trace))
    try FileManager.default.removeItem(at: objc)
    #expect(!covers(inventory, trace))
    #expect(covers(nil, trace)) // Xcode has no SwiftPM ready marker.
    try Observations.arm(trace)
    try "struct Other {}".write(to: root.appendingPathComponent("Other.swift"), atomically: true, encoding: .utf8)
    let other = SwiftPMInventory.Target(path: ".", sources: ["Other.swift"], type: "library")
    let second = SwiftPMInventory.Target(path: ".", sources: ["Other.swift"], type: "test")
    let dependency = try JSONDecoder().decode(SwiftPMInventory.self, from: Data(
        #"{"dependencies":[{"name":"Support"}],"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"},{"path":".","sources":["Checks.swift"],"type":"test"}]}"#.utf8))
    let layouts: [SwiftPMInventory?] = [inventory, SwiftPMInventory(targets: [module, other, suite]),
                                       SwiftPMInventory(targets: [module, suite, second]), dependency, nil]
    let lane = Lane(root: root, checkout: root, project: root, build: root)
    for (launch, lost) in [("app.launch()", false), ("app?.launch()", true)] {
        let source = "import XCTest\nlet app = XCUIApplication()\n" + launch
        try source.write(to: test, atomically: true, encoding: .utf8)
        let covered = covers(nil, trace)
        let bridges = try XCUIBridge.apply(in: lane, compiledFiles: xcodePaths)
        let missing = XCUIBridge.unbridged(in: lane, compiledFiles: xcodePaths, bridged: Set(bridges.keys))
        #expect(covered && !missing.isEmpty == lost)
        let coverage = TraceCoverage(config: Configuration(project: root, swift: "swift"), observations: Observations(path: trace),
                                     isBridged: !bridges.isEmpty, lostBridge: !missing.isEmpty, coversTargets: covered)
        #expect(coverage.partialTrace == lost)
    }
    // Superset of r1-trace.pict, r2-trace.pict and r3-trace.pict. Only the parent's events are visible.
    let empty = root.appendingPathComponent("empty")
    try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
    try Observations.arm(empty)
    let harmless = ["", "// fork of an operating system", #""Process order, unsetenv()""#,
                    "Text().font(.system(size: 14))", "XCUIApplication().launch()", "enum Role { case system }",
                    "let style = Font.system(size: 14)", "func fork() {}", "let process = info.executableURL"]
    for launch in harmless + ["Foundation.Process()", "let p: Process = .init()", "typealias TaskType = Foundation.Process",
                   "Darwin.system(cmd)", "Glibc.fork()", "execve(path, args, env)", "popen(cmd, mode)",
                   "Subprocess.run(command)", "posix_spawn(&pid, path, nil, nil, args, env)", "posix_spawnp(&pid, path, nil, nil, args, env)",
                   "#expect(processExitsWith: .success) {}", "#require(processExitsWith: .success) {}",
                   "unsetenv(key)", "setenv(key, value, 1)", "putenv(value)", "clearenv()",
                   "NSWorkspace.shared", "NSUserUnixTask()", "dlsym(handle, key)"] {
        try launch.write(to: test, atomically: true, encoding: .utf8)
        for layout in layouts {
            for reach in ["parent", "both", "child", "neither"] {
                let visible = reach == "parent" || reach == "both"
                let path = visible ? trace : empty
                let covered = covers(layout, path)
                #expect(covered == (harmless.contains(launch) && visible), "\(launch)")
                for mode in ["default", "conventional", "deterministic"] {
                    var config = Configuration(project: root, swift: "swift")
                    config.deterministic = mode == "deterministic"
                    config.probePruning = mode != "conventional"
                    let coverage = TraceCoverage(config: config, observations: Observations(path: path), isBridged: launch.contains("XCUIApplication"),
                                                 lostBridge: false, coversTargets: covered)
                    if visible { #expect(coverage.warning == nil) }
                    #expect(coverage.partialTrace == (!covered && !config.deterministic))
                    #expect(coverage.skipsUnreached == (config.deterministic || (covered && config.probePruning && !launch.contains("XCUIApplication"))))
                }
            }
        }
    }
}

@Test func crossLanguageAuditDoesNotSkipIgnoredSiblings() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let source = root.appendingPathComponent("Sources/Demo/Demo.swift")
    try "public func value() -> Double { 0.4 } // tmt:ignore[float-literal:1.0] intentional"
        .write(to: source, atomically: true, encoding: .utf8)
    let driver = root.appendingPathComponent("swift")
    try """
    #!/bin/sh
    case "$1" in
      --version) echo 'Swift version 6.0' ;;
      package) echo '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}' ;;
      test)
        if grep -q '{ 1.0 }' Sources/Demo/Demo.swift; then
          echo "Test Case '-[DemoTests testCheck]' failed (0.001 seconds)."
          echo "Test Suite 'All tests' failed at 2026-11-30."
          echo "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
          exit 1
        fi
        echo "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)."
        echo "Test Suite 'All tests' passed at 2026-11-30."
        echo "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds" ;;
    esac
    """.write(to: driver, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: root, swift: driver.path)
    config.sourceOnly = true
    config.full = true
    config.auditIgnores = true
    config.skipSiblings = .expression
    config.rules = ["float-literal"]
    let checkpoint = root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent).jsonl")
    defer { try? FileManager.default.removeItem(at: checkpoint) }
    config.checkpoint = checkpoint
    let report = try Campaign.run(config)
    #expect(report.stats.sourceRuns == 2 && report.stats.siblingSkipped == nil)
    #expect(report.stats.warnings?.contains { $0.contains("1 killed mutation") } == true)
    let owner = try #require(report.findings.first { $0.status.gap })
    let ignored = try #require(report.findings.first { $0.evidence == "directive" }).candidate
    // Simulate a checkpoint written before ignored candidates were exempt from skipping.
    let skipped = Finding(ignored, .suppressed, "sibling-survivor",
                          "Skipped because sibling candidate \(owner.candidate.id) survived (\(owner.status.rawValue))")
    let handle = try FileHandle(forWritingTo: checkpoint)
    try handle.seekToEnd()
    try handle.write(contentsOf: JSONEncoder().encode(skipped) + Data([10]))
    try handle.close()
    config.reportOnly = true
    let restored = try Campaign.run(config)
    #expect(restored.stats.unevaluated == 1 && restored.stats.siblingSkipped == nil)
    #expect(restored.findings.contains { $0.candidate.id == ignored.id && $0.evidence == "checkpoint-report" })
    let entry = BaselineEntry(id: ignored.id, file: ignored.file, line: ignored.line, rule: ignored.rule,
                              before: ignored.before, after: ignored.after, reason: "keep this reason")
    for scoped in [true, false] {
        let merged = try Reporting.mergedBaseline(restored, existingEntries: [entry], isScoped: scoped)
        #expect(merged.removed == 0 && String(decoding: merged.data, as: UTF8.self).contains(entry.reason))
    }
}

@Test func crossLanguageKillOverridesTrap() {
    let log = "◇ Test run started.\n◇ Test a() started.\nFatal error: child\n"
    let cases: [(Int32, Int32, String)] = [
        (0, SIGKILL, ""), (137, 0, ""), (1, 0, "error: Exited with unexpected signal code 9"),
        (1, 0, "Killed by signal SIGKILL"), (1, 0, "Out of memory: Killed process 123")
    ]
    for (code, signal, message) in cases {
        let parsed = TestResult.parse(CommandResult(code: code, signal: signal, timedOut: false, output: log + message))
        #expect(parsed.state == .unconfirmed, "\(code), \(signal), \(message)")
        #expect(Assessment.shared(parsed, baseline: [], activated: true, reached: true) == nil)
        #expect(Assessment.source(parsed, baseline: []) == .error)
    }
    #expect(TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false,
                                          output: log + "Exited with unexpected signal code 90")).state == .crashed)
}

@Test func crossLanguageKillEvidenceRequiresTermination() {
    let completed = """
    Test Case '-[DemoTests testSIGKILL]' failed (0.001 seconds).
    Test Suite 'All tests' failed at 2026-11-30.
    Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds
    """
    let trap = "◇ Test run started.\nFatal error: child\n"
    let diagnostic = "/project/File.swift:1:2: error: bad type\n"
    for text in ["XCTAssertEqual failed: SIGKILL", "OOMKilled", "expected unexpected signal code 9",
                 "Test Killed by signal SIGKILL", "Exited with unexpected signal code 90"] {
        let parsed = TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false, output: trap + text))
        #expect(parsed.state == .crashed, "\(text)")
    }
    for text in ["SIGKILL", "OOMKilled", "error: Exited with unexpected signal code 9"] {
        let parsed = TestResult.parse(CommandResult(code: 1, signal: 0, timedOut: false, output: text + "\n" + completed))
        #expect(parsed.state == .failed)
        #expect(Assessment.source(parsed, baseline: parsed.inventory) == .killed)
    }
    for (code, signal) in [(Int32(137), Int32(0)), (1, SIGKILL)] {
        #expect(TestResult.parse(CommandResult(code: code, signal: signal, timedOut: false, output: completed)).state == .unconfirmed)
        for timeout in [true, false] {
            let result = CommandResult(code: code, signal: signal, timedOut: timeout, output: diagnostic)
            #expect(BuildClassifier.verdict(result, file: "File.swift") == (timeout ? .timeout : .buildError))
        }
    }
    for text in ["error: compile command failed due to signal 9 (use -v to see invocation)", "Out of memory: Killed process 123"] {
        let result = CommandResult(code: 1, signal: 0, timedOut: false, output: diagnostic + text)
        #expect(BuildClassifier.verdict(result, file: "File.swift") == .buildError)
    }
    #expect(BuildClassifier.verdict(CommandResult(code: 1, signal: 0, timedOut: false, output: diagnostic + "SIGKILL"), file: "File.swift") == .nonViable)
}

@Test(arguments: ["none", "putenv", "clearenv", "dependency"]) func crossLanguageTraceDiagnostics(api: String) throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let hazard = api != "none"
    let setup: String
    switch api {
    case "dependency": setup = "hideTrace()"
    case "putenv":
        setup = """
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        XCTAssertEqual(putenv(strdup("TMT_SWIFT_RUN_TRACE=" + dir.path)!), 0)
        """
    case "clearenv":
        setup = """
        #if os(Linux)
        XCTAssertEqual(clearenv(), 0)
        #endif
        """
    default: setup = ""
    }
    let files = [
        "Package.swift": """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Demo", dependencies: [.package(path: "Support")], targets: [
            .target(name: "Demo", dependencies: ["Support"]), .target(name: "Other"),
            .testTarget(name: "DemoTests", dependencies: ["Demo", "Other", "Support"])
        ])
        """,
        "Support/Package.swift": """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Support", products: [.library(name: "Support", targets: ["Support"])],
                              targets: [.target(name: "Support")])
        """,
        "Support/Sources/Support/Support.swift": api == "dependency"
            ? "import Foundation\npublic func hideTrace() { unsetenv(\"TMT_SWIFT_RUN_TRACE\") }"
            : "public let value = 1 // Process() and system(command)",
        "Sources/Demo/Demo.swift": """
        public func boundary(_ x: Int) -> Bool { x >= 1 }
        public func ignored(_ x: Int) -> Bool { x >= 2 }
        public func unused(_ x: Int) -> Bool { x >= 3 }
        """,
        "Sources/Other/Other.swift": "public func checked(_ x: Int) -> Bool { x >= 4 }",
        "Tests/DemoTests/Checks.swift": """
        import XCTest
        #if os(Linux)
        import Glibc
        #endif
        import Demo
        import Other
        import Support
        final class Checks: XCTestCase {
            func testCheck() throws {
                XCTAssertTrue(boundary(5))
                _ = ignored(2)
                \(setup)
                XCTAssertTrue(checked(4))
            }
        }
        """
    ]
    for (name, text) in files {
        let file = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: file, atomically: true, encoding: .utf8)
    }
    var config = Configuration(project: root, swift: "swift")
    config.rules = ["comparison-boundary"]
    config.jobs = 1
    config.assumeStandardIntegerOperators = true
    let report = try Campaign.run(config)
    #expect(report.findings.count == 4)
    let demo = report.findings.filter { $0.candidate.file.contains("/Demo/") }.sorted { $0.candidate.line < $1.candidate.line }
    if hazard {
        #expect(demo.map(\.status) == [.survivor, .survivor, .survivor])
        #expect(demo.prefix(2).allSatisfy { $0.detail == nil && $0.reachedTests == nil })
        #expect(report.stats.mutationReplays == 0)
    } else {
        #expect(demo.map(\.status) == [.inputGap, .assertionGap, .unreached])
        for gap in demo.prefix(2) {
            #expect(gap.detail?.isEmpty == false && gap.reachedTests?.count == 1)
        }
    }
    #expect(report.findings.contains { $0.candidate.file.contains("/Other/") && $0.status == .killed })
    #expect(report.stats.sourceRuns == (hazard ? 4 : 0))
    if !hazard {
        config.baselineIDs = Set(demo.prefix(2).map { $0.candidate.id })
        // The two observed gaps are suppressed, so only the kill and the unreached edit remain.
        let filtered = try Campaign.run(config)
        #expect(filtered.exitCode == 0 && filtered.stats.sourceRuns == 0)
    }
}

@Test(arguments: ["timeout", "timeoutKilled", "siblings", "sigkill", "empty", "build137", "audit"]) func crossLanguageRecheckBeforeSaving(scenario: String) throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let file = "Sources/Demo/Demo.swift"
    let body = scenario == "siblings" ? "(x >= 1, x >= 2)" : "(x >= 1, true)"
    let code = "import Foundation\nfunc launch() { _ = Process() }\nfunc f(_ x: Int) -> (Bool, Bool) { return \(body) }"
    try code.write(to: root.appendingPathComponent(file), atomically: true, encoding: .utf8)
    let sites = try Scanner.scan(file: file, source: code, full: false).filter { $0.rule == "comparison-boundary" }
    let events = try sites.map { candidate in
        let schema = try #require(candidate.schema)
        return "touch \"$TMT_SWIFT_RUN_TRACE/r-0_\(schema.start)\""
    }.joined(separator: "\n")
    let driver = root.appendingPathComponent("swift")
    try """
    #!/bin/sh
    case "$1" in
      --version) echo 'Swift version 6.0' ;;
      package) echo '{"targets":[{"path":"Sources/Demo","sources":["Demo.swift"],"type":"library"}]}' ;;
      build)
        if [ "\(scenario)" = build137 ] && grep -q 'x > 1' \(file); then
          echo "$PWD/\(file):1:1: error: type mismatch"
          exit 137
        fi ;;
      test)
        if [ -n "$TMT_SWIFT_RUN_VARIANT" ]; then
          touch "$TMT_SWIFT_RUN_TRACE/a-$TMT_SWIFT_RUN_VARIANT"
          case "\(scenario)" in
            timeout*) sleep 15 ;;
            empty)
              echo "Test Case '-[DemoTests testCheck]' failed (0.001 seconds)."
              echo "Test Suite 'All tests' failed at 2026-11-30."
              echo "Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds"
              exit 1 ;;
          esac
        elif [ -n "$TMT_SWIFT_RUN_TRACE" ] && [ "\(scenario)" != empty ]; then
          \(events)
        fi
        if [ "\(scenario)" = sigkill ] && { [ -n "$TMT_SWIFT_RUN_VARIANT" ] || grep -q 'x > 1' \(file); }; then
          echo "Test Case '-[DemoTests testCheck]' started."
          echo "Fatal error: child"
          echo "error: Exited with unexpected signal code 9"
          exit 1
        fi
        echo "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)."
        echo "Test Suite 'All tests' passed at 2026-11-30."
        echo "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds" ;;
    esac
    """.write(to: driver, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: root, swift: driver.path)
    config.rules = ["comparison-boundary"]
    config.timeout = 2
    config.timeoutAsKilled = scenario == "timeoutKilled"
    config.audit = scenario == "audit"
    if !config.audit {
        config.workers = 3
        config.skipSiblings = .statement
    }
    let checkpoint = root.deletingLastPathComponent().appendingPathComponent("\(root.lastPathComponent).jsonl")
    defer { try? FileManager.default.removeItem(at: checkpoint) }
    config.checkpoint = checkpoint
    let report = try Campaign.run(config)
    #expect(report.stats.sourceRuns == 1, "\(report.findings)")
    #expect(report.stats.mutationReplays == (config.audit ? 1 : 0))
    switch scenario {
    case "sigkill", "build137":
        #expect(report.findings.first?.status == (scenario == "sigkill" ? .error : .buildError))
        #expect(try String(contentsOf: checkpoint, encoding: .utf8).split(separator: "\n").count == 1)
        config.resume = true
        let retry = try Campaign.run(config)
        #expect(retry.stats.resumed == 0 && retry.stats.sourceRuns == 1)
    case "siblings":
        #expect(report.stats.siblingSkipped == 1)
        #expect(report.findings.contains { $0.isSiblingSkip })
        #expect(report.findings.contains { $0.status == .survivor && $0.routeReason == "partial-trace-observed" })
    default:
        let finding = try #require(report.findings.first)
        #expect(finding.status == .survivor && finding.failedTests.isEmpty && finding.reachedTests == nil)
        config.reportOnly = true
        #expect(try Campaign.run(config).findings.first?.status == .survivor)
    }
}

@Test func crossLanguageTransferredETA() {
    final class Lines: @unchecked Sendable { var lines: [String] = [] }
    for initial in [0, 2] {
        let output = Lines()
        let telemetry = Telemetry { output.lines.append($0) }
        telemetry.selected(3 + initial, resumed: 0)
        telemetry.beginEvaluation(mode: "shared", candidates: 3, perCandidateSeconds: 1, parallelism: 1,
                                  source: .init(candidates: initial, perCandidateSeconds: 10, parallelism: 2))
        let start = ContinuousClock.now
        telemetry.moveToSource(since: start, now: start + .seconds(2))
        #expect(output.lines.last?.contains(" ETA \(initial == 0 ? 14 : 19)s") == true)
        telemetry.moveToSource(since: start + .seconds(2), now: start + .seconds(4))
        #expect(output.lines.last?.contains(" ETA \(initial == 0 ? 12 : 22)s") == true)
        telemetry.moveToSource(since: start + .seconds(4), now: start + .seconds(6))
        #expect(output.lines.last?.contains(" ETA \(initial == 0 ? 15 : 25)s") == true)
        #expect(!output.lines.contains { $0.contains("Completed") })
    }
}

@Test func crossLanguageSpawnRetryHonorsInterrupt() throws {
    let root = try fixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let process = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/CTMTProcess")
    // Force an interruption between attempts without sending a signal to the test process or launching a child.
    let harness = """
    #define _GNU_SOURCE
    #include <spawn.h>
    static int attempts;
    #define posix_spawnp(...) (++attempts, mark_interrupted(SIGTERM), ETXTBSY)
    #include "process.c"
    int main(void) {
        TMTProcessResult result = tmt_run_process("unused", NULL, NULL, ".", "output", 100, 0);
        return result.error == EINTR && attempts == 1 ? 0 : 1;
    }
    """
    try harness.write(to: root.appendingPathComponent("retry.c"), atomically: true, encoding: .utf8)
    let compiler = try ProcessRunner().run("clang", ["-I", process.path, "-I", process.appendingPathComponent("include").path,
                                                     "retry.c", "-o", "retry"], at: root, timeout: 30)
    try #require(compiler.success, "\(compiler.output)")
    let run = try ProcessRunner().run(root.appendingPathComponent("retry").path, [], at: root, timeout: 10)
    #expect(run.success, "\(run.output)")
}
