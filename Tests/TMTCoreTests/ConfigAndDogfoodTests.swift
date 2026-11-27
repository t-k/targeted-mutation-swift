import Foundation
import Testing
@testable import TMTCore

@Test func projectConfigDiscoversTomlAndJsonAndRejectsAmbiguityAndInvalidInputs() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-cfg-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)

    #expect(try ProjectConfig.discover(in: root) == nil)

    let toml = root.appendingPathComponent("tmt.toml")
    try """
    # Sample project defaults
    full = true
    deterministic = true
    jobs = 2
    timeout = 30.5
    include = [
      "Sources/Core/**/*.swift",
      "Sources/App.swift",
    ]
    exclude_rule = ["empty-block"]
    format = "json"
    progress = true
    """.write(to: toml, atomically: true, encoding: .utf8)

    let discovered = try ProjectConfig.discover(in: root)
    let loaded = try #require(discovered)
    #expect(loaded.full == true)
    #expect(loaded.deterministic == true)
    #expect(loaded.jobs == 2)
    #expect(loaded.timeout == 30.5)
    #expect(loaded.includes == ["Sources/Core/**/*.swift", "Sources/App.swift"])
    #expect(loaded.excludedRules == ["empty-block"])
    #expect(loaded.format == "json")
    #expect(loaded.progress == true)

    // Ambiguous config files must be rejected.
    let jsonFile = root.appendingPathComponent("tmt.json")
    try #"{"jobs": 4}"#.write(to: jsonFile, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.discover(in: root) }

    // Explicit JSON load works and rejects booleans for integer fields.
    let explicit = try ProjectConfig.load(from: jsonFile)
    #expect(explicit.jobs == 4)

    let badKey = root.appendingPathComponent("bad.json")
    try #"{"unknown_option": true}"#.write(to: badKey, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badKey) }

    let badBidi = root.appendingPathComponent("bidi.json")
    try "{\"filter\": \"ok\u{202E}bad\"}".write(to: badBidi, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badBidi) }

    let badJobs = root.appendingPathComponent("badjobs.toml")
    try "jobs = 999\n".write(to: badJobs, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badJobs) }

    let boolAsInt = root.appendingPathComponent("boolint.json")
    try #"{"jobs": true}"#.write(to: boolAsInt, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: boolAsInt) }

    let hugeInt = root.appendingPathComponent("huge.json")
    try #"{"jobs": 9223372036854775808}"#.write(to: hugeInt, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: hugeInt) }

    let crlfToml = root.appendingPathComponent("crlf.toml")
    try "# comment\r\nfull = true\r\njobs = 3\r\n".write(to: crlfToml, atomically: true, encoding: .utf8)
    let crlfLoaded = try ProjectConfig.load(from: crlfToml)
    #expect(crlfLoaded.full == true && crlfLoaded.jobs == 3)
}

@Test func excludeRuleFiltersOutSelectedRules() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-exrule-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try "func ok(_ x: Int) -> Bool { return x >= 10 }\n".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: dir, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    config.excludedRules = ["integer-threshold"]
    let items = try Campaign.preview(config)
    #expect(!items.isEmpty)
    #expect(items.allSatisfy { $0.rule != "integer-threshold" })
}

@Test func sourceMapExactLineStartsFinalLineAndNegativeReplaceRange() throws {
    let text = "abc\ndef\nghi"
    let map = SourceMap(text)
    // Exact line start offsets exercise starts[mid] == offset in binary search.
    #expect(map.location(0).line == 1)
    #expect(map.location(4).line == 2)
    #expect(map.location(4).byte == 1)
    #expect(map.location(8).line == 3)
    #expect(map.location(8).byte == 1)
    // Final line without trailing newline exercises number == starts.count.
    #expect(map.line(1) == "abc")
    #expect(map.line(2) == "def")
    #expect(map.line(3) == "ghi")
    // Negative lowerBound must throw rather than trapping.
    #expect(throws: TMTError.self) {
        _ = try replacing(in: text, range: -1..<0, expected: "", with: "x")
    }
}

@Test func telemetryEmitsFinalCandidateImmediatelyAndAggregatesTiming() throws {
    final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var messages: [String] = []
        func append(_ msg: String) { lock.lock(); messages.append(msg); lock.unlock() }
        func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return messages }
    }
    let collector = Collector()
    let telemetry = Telemetry { collector.append($0) }
    let candidates = try Scanner.scan(file: "F.swift", source: "func ok(_ x: Int) -> Bool { return x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    telemetry.selected(2, resumed: 0)
    telemetry.complete(Finding(candidates[0], .killed, "test"))
    // Second completion happens well within 1s, but completed.count == total must flush immediately.
    telemetry.complete(Finding(candidates[1], .killed, "test"))
    let afterTwo = collector.snapshot()
    #expect(afterTwo.contains { $0.contains("Completed 1/2") })
    #expect(afterTwo.contains { $0.contains("Completed 2/2") })

    let countBefore = afterTwo.count
    telemetry.complete(Finding(candidates[1], .killed, "test"))
    #expect(collector.snapshot().count == countBefore)

    telemetry.measure("phase-a") {}
    telemetry.measure("phase-a") {}
    #expect(telemetry.snapshot()["phase-a"]?.invocations == 2)
}

@Test func instrumentationAppliesMultipleFilesAndSkipsUnmatchedFiles() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-inst-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Pkg"), withIntermediateDirectories: true)
    let srcA = "public func a(_ x: Int) -> Bool { return x >= 10 }\npublic func b(_ y: Int) -> Bool { return y < 5 }\n"
    let srcB = "public func c(_ z: Int) -> Bool { return z == 1 }\n"
    let srcEmpty = "public let constant = 42\n"
    try srcA.write(to: project.appendingPathComponent("Sources/Pkg/A.swift"), atomically: true, encoding: .utf8)
    try srcB.write(to: project.appendingPathComponent("Sources/Pkg/B.swift"), atomically: true, encoding: .utf8)
    try srcEmpty.write(to: project.appendingPathComponent("Sources/Pkg/C.swift"), atomically: true, encoding: .utf8)

    let ws = try Workspace(project: project, workspace: project)
    defer { try? ws.cleanup() }
    let lane = try ws.makeLane("inst")
    let sources = [
        "Sources/Pkg/A.swift": SourceFile(path: "Sources/Pkg/A.swift", text: srcA),
        "Sources/Pkg/B.swift": SourceFile(path: "Sources/Pkg/B.swift", text: srcB),
        "Sources/Pkg/C.swift": SourceFile(path: "Sources/Pkg/C.swift", text: srcEmpty)
    ]
    let candidates = try Scanner.scan(file: "Sources/Pkg/A.swift", source: srcA, full: false) +
        Scanner.scan(file: "Sources/Pkg/B.swift", source: srcB, full: false)
    let variants = try Instrumentation.apply(candidates: candidates, sources: sources, to: lane)
    #expect(variants.count == candidates.count)
    let rewrittenA = try String(contentsOf: lane.source("Sources/Pkg/A.swift"), encoding: .utf8)
    let rewrittenC = try String(contentsOf: lane.source("Sources/Pkg/C.swift"), encoding: .utf8)
    #expect(rewrittenA.contains("recordMutant"))
    #expect(rewrittenA.contains("observe("))
    #expect(rewrittenC == srcEmpty)
}

@Test func runtimeTrapAfterSuiteStartCountsAsKilledWhilePreStartCrashStaysError() {
    let crashAfterStart = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "◇ Test run started.\n◇ Test foo() started.\nSwift/ContiguousArrayBuffer.swift: Fatal error: Index out of range\n"
    )
    let parsedCrash = TestResult.parse(crashAfterStart)
    #expect(parsedCrash.state == .crashed)
    #expect(Assessment.source(parsedCrash, baseline: ["swift-testing:foo()"]) == .killed)

    let crashBeforeStart = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "dyld: Library not loaded\n"
    )
    let parsedPre = TestResult.parse(crashBeforeStart)
    #expect(parsedPre.state == .unconfirmed)
    #expect(Assessment.source(parsedPre, baseline: ["swift-testing:foo()"]) == .error)

    let traceFailure = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "◇ Test run started.\n◇ Test foo() started.\nFatal error: Could not write targeted-mutation-swift trace\n"
    )
    #expect(TestResult.parse(traceFailure).state == .unconfirmed)
}

@Test func minScoreGateAndMarkdownHtmlReportsEscapeUntrustedText() throws {
    let candidates = try Scanner.scan(file: "Sources/A<script>.swift", source: "func ok(_ x: Int) -> Bool { return x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    let findings = [
        Finding(candidates[0], .killed, "replayed"),
        Finding(candidates[1], .survivor, "source-replay", "detail <img onerror=alert(1)> | pipe")
    ]
    let passGate = Report(findings: findings, stats: RunStats(), elapsedSeconds: 1.5, minScore: 50.0)
    #expect(passGate.mutationScore == 50.0)
    #expect(passGate.exitCode == 0)

    let failGate = Report(findings: findings, stats: RunStats(), elapsedSeconds: 1.5, minScore: 80.0)
    #expect(failGate.exitCode == 2)

    let incompleteGate = Report(findings: findings + [Finding(candidates[0], .timeout, "source-replay")],
                                stats: RunStats(), elapsedSeconds: 1.5, minScore: 0.0)
    #expect(incompleteGate.exitCode == 3)

    let md = String(decoding: try Reporting.report(failGate, as: .markdown), as: UTF8.self)
    #expect(md.contains("50.0% (min 80.0%)"))
    #expect(md.contains("\\| pipe"))
    #expect(md.contains("&lt;img onerror=alert(1)&gt;"))
    #expect(!md.contains("<img onerror"))

    let html = String(decoding: try Reporting.report(failGate, as: .html), as: UTF8.self)
    #expect(html.contains("&lt;script&gt;"))
    #expect(html.contains("&lt;img onerror=alert(1)&gt;"))
    #expect(!html.contains("<script>"))
    #expect(!html.contains("<img onerror"))
    #expect(html.contains(candidates[0].id))
    #expect(html.contains(candidates[1].id))
}

@Test func memberComparisonsAndConditionBooleansReceiveSharedSchema() throws {
    let source = """
    struct Box {
        let count: Int
        let ready: Bool
        let enabled: Bool
        func check(_ limit: Int) -> Int {
            if self.count >= limit { return 1 }
            if ready && enabled { return 2 }
            if !ready { return 3 }
            return 0
        }
    }
    """
    let items = try Scanner.scan(file: "Box.swift", source: source, full: true)
    let memberCmp = try #require(items.first { $0.line == 6 && $0.rule == "comparison-boundary" })
    #expect(memberCmp.schema != nil)
    #expect(memberCmp.schema?.integerParameter == nil)
    let condLogical = try #require(items.first { $0.line == 7 && $0.rule == "logical-operator" })
    #expect(condLogical.schema != nil)
    let condNot = try #require(items.first { $0.line == 8 && $0.rule == "remove-not" })
    #expect(condNot.schema != nil)
}
