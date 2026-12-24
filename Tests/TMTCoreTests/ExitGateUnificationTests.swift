import Foundation
import Testing
@testable import TMTCore

private func withTemporaryDirectory<T>(_ label: String, _ body: (URL) throws -> T) throws -> T {
    let root = Workspace.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent("tmt-gate-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

private func write(_ text: String, to url: URL) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
}

private func runCLI(_ arguments: [String], in directory: URL, environment: [String: String] = [:]) throws -> (code: Int32, output: String, error: String) {
    let files = try ["stdout", "stderr"].map { name in
        let url = directory.appendingPathComponent(".cli-\(name)-\(UUID().uuidString)")
        try write("", to: url)
        return url
    }
    defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
    let process = Process()
    process.executableURL = try builtCLI()
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = try FileHandle(forWritingTo: files[0])
    process.standardError = try FileHandle(forWritingTo: files[1])
    try process.run()
    process.waitUntilExit()
    return (process.terminationStatus, try String(contentsOf: files[0], encoding: .utf8),
            try String(contentsOf: files[1], encoding: .utf8))
}

/// Collects results from concurrent processes so that expectations run on the test's own thread.
private final class Results: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int: Result<(code: Int32, output: String, error: String), any Error>] = [:]

    func set(_ index: Int, _ value: Result<(code: Int32, output: String, error: String), any Error>) {
        lock.withLock { values[index] = value }
    }

    func get(_ index: Int) throws -> (code: Int32, output: String, error: String) {
        try #require(lock.withLock { values[index] }).get()
    }
}

private func finding(_ id: String, _ status: Verdict, equivalent: Bool = false, file: String = "Sources/Demo/A.swift") -> Finding {
    Finding(Candidate(id: id, file: file, line: 3, column: 5, utf16Column: 5, endLine: 3, endUTF16Column: 6,
                      rule: "comparison-boundary", before: ">", after: ">=", suggestion: nil, suppression: nil, expression: nil,
                      likelyEquivalent: equivalent ? "clamp" : nil, start: 0, end: 1, schema: nil), status, "replayed")
}

/// A gap that a baseline file accepts, as `Campaign` records it.
private func baselined(_ id: String, _ original: Verdict) -> Finding {
    Finding(finding(id, .suppressed).candidate, .suppressed, "baseline", "\(original.rawValue): accepted")
}

private func makeReport(_ findings: [Finding], minScore: Double? = nil, ignoreLikelyEquivalent: Bool = false,
                        failOnGaps: Bool? = nil, failOnUnreached: Bool = false) -> Report {
    Report(findings: findings, stats: RunStats(), elapsedSeconds: 1, minScore: minScore,
           ignoreLikelyEquivalent: ignoreLikelyEquivalent, failOnGaps: failOnGaps, failOnUnreached: failOnUnreached)
}

private func render(_ report: Report, _ format: OutputFormat = .text) throws -> String {
    String(decoding: try Reporting.report(report, as: format), as: UTF8.self)
}

private func object(_ text: some StringProtocol) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
}

private func sarifRun(_ report: Report) throws -> [String: Any] {
    try #require((object(render(report, .sarif))["runs"] as? [[String: Any]])?.first)
}

// MARK: - Exit gate

struct GateRow: Sendable, CustomTestStringConvertible {
    let killed, gap, unreached, incomplete, minScore, ignoreEquivalent, failOnGaps, failOnUnreached: String
    let exit: Int32

    init(_ row: String, _ exit: Int32) {
        let cells = row.split(separator: " ").map(String.init)
        (killed, gap, unreached, incomplete) = (cells[0], cells[1], cells[2], cells[3])
        (minScore, ignoreEquivalent, failOnGaps, failOnUnreached) = (cells[4], cells[5], cells[6], cells[7])
        self.exit = exit
    }

    var testDescription: String {
        "killed=\(killed) gap=\(gap) unreached=\(unreached) incomplete=\(incomplete) min=\(minScore) ignoreEquivalent=\(ignoreEquivalent) failOnGaps=\(failOnGaps) failOnUnreached=\(failOnUnreached)"
    }
}

// Rows come from a pairwise PICT model; the first sixteen are its required cases. The expected codes follow the
// truth table of the specification shared by the TMT tools.
@Test(arguments: [
    // killed gap unreached incomplete minScore ignoreEquivalent failOnGaps failOnUnreached
    GateRow("yes none none no off no default off", 0),
    GateRow("yes none normal no off no default off", 0),
    GateRow("yes none normal no off no default on", 2),
    GateRow("yes normal none no off no default off", 2),
    GateRow("yes normal none no met no default off", 0),
    GateRow("yes normal none no met no on off", 2),
    GateRow("yes normal normal no met no default on", 2),
    GateRow("yes normal none no missed no off off", 2),
    GateRow("yes normal normal no off no off off", 0),
    GateRow("yes none equivalent no off yes default on", 2),
    GateRow("yes normal normal yes met no off on", 3),
    GateRow("no none normal no off no default off", 3),
    GateRow("no none normal no met no off off", 3),
    GateRow("no none normal no off no default on", 3),
    GateRow("no baselined normal no off no default off", 0),
    GateRow("no none none no off no default off", 0),
    GateRow("no both equivalent yes missed yes on off", 3),
    GateRow("yes both none no met yes off on", 0),
    GateRow("no equivalent normal yes off yes on on", 3),
    GateRow("yes equivalent equivalent no met no off off", 0),
    GateRow("no normal equivalent yes missed yes default on", 3),
    GateRow("no equivalent none yes off yes default on", 3),
    GateRow("yes baselined equivalent yes met yes off on", 3),
    GateRow("no baselined none no off no on on", 0),
    GateRow("yes both normal yes off no default off", 3),
    GateRow("yes none none yes off yes on off", 3),
    GateRow("yes equivalent normal yes missed no default on", 3)
])
func exitGateFollowsTheSharedContract(row: GateRow) throws {
    var findings: [Finding] = []
    if row.killed == "yes" { findings.append(finding("killed", .killed)) }
    if row.gap == "baselined" { findings.append(baselined("accepted", .assertionGap)) }
    if ["normal", "both"].contains(row.gap) { findings.append(finding("gap", .assertionGap)) }
    if ["equivalent", "both"].contains(row.gap) { findings.append(finding("gap-eq", .inputGap, equivalent: true)) }
    if row.unreached != "none" { findings.append(finding("unreached", .unreached, equivalent: row.unreached == "equivalent")) }
    if row.incomplete == "yes" { findings.append(finding("timeout", .timeout)) }
    let report = makeReport(findings, minScore: ["met": 10, "missed": 90][row.minScore],
                            ignoreLikelyEquivalent: row.ignoreEquivalent == "yes",
                            failOnGaps: ["on": true, "off": false][row.failOnGaps], failOnUnreached: row.failOnUnreached == "on")
    #expect(report.exitCode == row.exit)

    let expectedGaps = ["none": 0, "baselined": 0, "normal": 1, "equivalent": 1, "both": 2][row.gap]
    #expect(report.remainingGaps == expectedGaps)
    #expect(try render(report).contains("\nRemaining gaps \(expectedGaps ?? -1)"))
    let json = try object(render(report, .json))
    #expect(json["remainingGaps"] as? Int == expectedGaps)
    #expect(json["exitCode"] as? Int32 == row.exit)
    let header = try object(#require(render(report, .jsonl).split(separator: "\n").first))
    #expect(header["remainingGaps"] as? Int == expectedGaps)
    #expect(header["exitCode"] as? Int32 == row.exit)
    // Reading a report back must reach the same verdict, so the gate settings travel with it.
    for format in [OutputFormat.json, .jsonl] {
        let decoded = try Reporting.decodeReport(Reporting.report(report, as: format))
        #expect(decoded.exitCode == row.exit)
        #expect(decoded.failOnGaps == report.failOnGaps)
        #expect(decoded.evaluation == report.evaluation)
    }
    #expect(report.evaluation == (row.exit == 3 ? "incomplete" : "complete"))
    for (format, gate) in [(OutputFormat.markdown, "| Gate | "), (.html, "<h3>Gate</h3><p>")] {
        let result = [0: "passed (exit 0)", 2: "failed (exit 2", 3: "incomplete (exit 3"][row.exit] ?? ""
        #expect(try render(report, format).contains(gate + result), "\(format)")
    }
    let run = try sarifRun(report)
    let invocation = try #require((run["invocations"] as? [[String: Any]])?.first)
    #expect(invocation["exitCode"] as? Int32 == row.exit)
    #expect(invocation["executionSuccessful"] as? Bool == (row.exit != 3))
    #expect((run["properties"] as? [String: Any])?["remainingGaps"] as? Int == expectedGaps)
}

@Test func aRunThatJudgedNothingIsIncomplete() throws {
    for statuses in [[Verdict.unreached], [.nonViable], [.unreached, .nonViable], [.unreached, .suppressed]] {
        let findings = statuses.enumerated().map { finding("f\($0.offset)", $0.element) }
        for (minScore, failOnGaps, failOnUnreached) in [(nil, nil, false), (100, nil, false), (0, true, true), (nil, false, true)] as [(Double?, Bool?, Bool)] {
            let report = makeReport(findings, minScore: minScore, failOnGaps: failOnGaps, failOnUnreached: failOnUnreached)
            #expect(report.exitCode == 3, "\(statuses)")
            let text = try render(report)
            #expect(text.contains("\nNothing judged: "), "\(statuses)")
            // A filter cannot be the cause when the compiler rejected every edit.
            #expect(text.contains("Check the test filter and the test command.") == statuses.contains(.unreached), "\(statuses)")
            #expect(text.contains("The compiler rejected every evaluated edit") == !statuses.contains(.unreached), "\(statuses)")
        }
    }
    // Accepting every edit, or selecting none, is a complete run, and an accepted gap shows that the tests ran.
    #expect(makeReport([]).exitCode == 0)
    #expect(makeReport([finding("s", .suppressed)]).exitCode == 0)
    #expect(makeReport([baselined("b", .unreached)]).exitCode == 0)
    #expect(makeReport([baselined("b", .unreached), finding("u", .unreached)]).exitCode == 3)
    #expect(makeReport([baselined("b", .survivor), finding("u", .unreached)]).exitCode == 0)
    #expect(!(try render(makeReport([finding("k", .killed)])).contains("Nothing judged")))
}

@Test func aScoreEqualToTheThresholdPasses() throws {
    func report(_ killed: Int, _ total: Int, _ minScore: Double) -> Report {
        makeReport((0..<total).map { finding("f\($0)", $0 < killed ? .killed : .survivor) }, minScore: minScore)
    }
    for percent in 0...100 {
        let equal = report(percent, 100, Double(percent))
        #expect(equal.exitCode == 0, "\(percent)")
        #expect(equal.mutationScore == Double(percent))
        #expect(equal.gatedMutationScore == Double(percent))
    }
    #expect(report(333, 1000, 33.3).exitCode == 0)
    #expect(report(29, 100, 29.0001).exitCode == 2)
    #expect(report(28, 100, 29).exitCode == 2)
}

@Test func olderReportsReadTheSameFromJSONAndJSONL() throws {
    let cases: [(findings: [Finding], minScore: Double?, score: Double?, gaps: Int, code: Int32)] = [
        ([finding("k", .killed), finding("u", .unreached)], 80, 100, 0, 0),
        ([finding("k", .killed), finding("g", .survivor), finding("u", .unreached)], nil, 50, 1, 2),
        ([finding("u", .unreached)], 80, nil, 0, 3)
    ]
    for scenario in cases {
        let report = makeReport(scenario.findings, minScore: scenario.minScore)
        // Before v0.10 unreached edits were gaps, and the header had neither gate settings nor a gap count.
        let killed = scenario.findings.count { $0.status == .killed }
        func older(_ text: some StringProtocol) throws -> Data {
            var header = try object(text)
            header["remainingGaps"] = nil
            header["mutationScore"] = Double(killed) / Double(scenario.findings.count) * 100
            header["exitCode"] = 2
            header["evaluation"] = "complete"
            return try JSONSerialization.data(withJSONObject: header)
        }
        let lines = try render(report, .jsonl).split(separator: "\n")
        let jsonl = try older(lines[0]) + Data(("\n" + lines.dropFirst().joined(separator: "\n")).utf8)
        for data in [try older(render(report, .json)), jsonl] {
            let decoded = try Reporting.decodeReport(data)
            #expect(decoded.mutationScore == scenario.score)
            #expect(decoded.gatedMutationScore == scenario.score)
            #expect(decoded.remainingGaps == scenario.gaps)
            #expect(decoded.exitCode == scenario.code)
            #expect(decoded.evaluation == (scenario.code == 3 ? "incomplete" : "complete"))
            #expect(decoded.counts == report.counts)
        }
    }
}

@Test func unreachedIsNotAGapButStaysAnUndetectedEdit() throws {
    #expect([Verdict.inputGap, .assertionGap, .survivor].allSatisfy { $0.gap && $0.undetected })
    #expect(!Verdict.unreached.gap)
    #expect(Verdict.unreached.undetected)
    let others: [Verdict] = [.killed, .nonViable, .suppressed, .timeout, .unstable, .buildError, .error, .auditDisagreement]
    #expect(others.allSatisfy { !$0.gap && !$0.undetected })

    let report = makeReport([finding("k", .killed), finding("g", .survivor), finding("u", .unreached)])
    #expect(report.mutationScore == 50)
    // Consumers that ask for a new test keep working on unreached edits.
    #expect(try Reporting.replayIDs(Reporting.report(report, as: .json)) == ["g", "u"])
    let baseline = try JSONDecoder().decode(BaselineDocument.self, from: Reporting.baseline(report))
    #expect(baseline.entries.map(\.id) == ["g", "u"])
    let merged = try Reporting.mergedBaseline(report, existingEntries: baseline.entries, isScoped: false)
    #expect(merged.total == 2 && merged.removed == 0)
    #expect(try render(report, .sarif).contains("targetedMutationId/v1\" : \"u\""))
    #expect(try render(report, .markdown).contains("## Findings (2)"))
    var config = Configuration(project: URL(fileURLWithPath: "/"), swift: "swift")
    config.baselineIDs = ["u"]
    #expect(Campaign.applyBaselineWithWarning(finding("u", .unreached), config: config).finding.status == .suppressed)
    try withTemporaryDirectory("todos") { root in
        // A previous report can serve as the baseline, and it must cover the same edits.
        let previous = root.appendingPathComponent("previous.json")
        try write(render(report, .json), to: previous)
        let entries = try Reporting.baselineEntries(from: previous)
        let reasons = try Reporting.baselineReasons(from: previous)
        #expect(entries.map(\.id) == ["g", "u"])
        #expect(Set(reasons.keys) == ["g", "u"])
        let count = try Reporting.emitTodos(from: report, to: root.appendingPathComponent("Todos.swift"))
        #expect(count == 2)
    }
}

// MARK: - Remaining gaps in reports

@Test func textReportSaysWhyRemainingGapsAreAccepted() throws {
    func line(_ report: Report) throws -> String {
        String(try #require(render(report).split(separator: "\n").first { $0.hasPrefix("Remaining gaps") }))
    }
    let gap = finding("g", .assertionGap)
    let killed = finding("k", .killed)
    let equivalent = finding("e", .inputGap, equivalent: true)
    #expect(try line(makeReport([killed])) == "Remaining gaps 0")
    #expect(try line(makeReport([gap])) == "Remaining gaps 1")
    #expect(try line(makeReport([finding("k", .killed), gap], minScore: 50)) == "Remaining gaps 1 (accepted by --min-score 50.0%)")
    #expect(try line(makeReport([finding("k", .killed), gap], minScore: 51)) == "Remaining gaps 1")
    #expect(try line(makeReport([gap], failOnGaps: false)) == "Remaining gaps 1 (accepted by --no-fail-on-gaps)")
    #expect(try line(makeReport([finding("e", .inputGap, equivalent: true)], ignoreLikelyEquivalent: true))
        == "Remaining gaps 1 (accepted by --ignore-likely-equivalent)")
    #expect(try line(makeReport([gap, finding("t", .timeout)], failOnGaps: false)) == "Remaining gaps 1")
    let unreached = finding("u", .unreached)
    #expect(try line(makeReport([killed, unreached])) == "Remaining gaps 0, unreached 1 (accepted without --fail-on-unreached)")
    #expect(try line(makeReport([killed, unreached], failOnUnreached: true)) == "Remaining gaps 0, unreached 1")
    #expect(try line(makeReport([unreached])) == "Remaining gaps 0, unreached 1")
    // Every option that the result depends on is named, and no other.
    #expect(try line(makeReport([killed, equivalent], minScore: 80, ignoreLikelyEquivalent: true))
        == "Remaining gaps 1 (accepted by --min-score 80.0% and --ignore-likely-equivalent)")
    #expect(try line(makeReport([killed, equivalent], minScore: 50, ignoreLikelyEquivalent: true))
        == "Remaining gaps 1 (accepted by --min-score 50.0%)")
    #expect(try line(makeReport([killed, equivalent], minScore: 50, ignoreLikelyEquivalent: true, failOnGaps: true))
        == "Remaining gaps 1 (accepted by --ignore-likely-equivalent)")
    #expect(try line(makeReport([killed, gap], minScore: 50, failOnGaps: false))
        == "Remaining gaps 1 (accepted by --no-fail-on-gaps and --min-score 50.0%)")
    #expect(try line(makeReport([killed, equivalent], minScore: 80, ignoreLikelyEquivalent: true, failOnGaps: false))
        == "Remaining gaps 1 (accepted by --no-fail-on-gaps, --min-score 80.0% and --ignore-likely-equivalent)")
    #expect(try line(makeReport([killed, gap], minScore: 50, failOnGaps: true)) == "Remaining gaps 1")
}

@Test func markdownAndHTMLSayWhatDecidedTheGate() throws {
    let killed = finding("k", .killed), gap = finding("g", .assertionGap), unreached = finding("u", .unreached)
    var failure = RunStats()
    failure.baselineFailure = "tests failed"
    let cases: [(report: Report, gate: String)] = [
        (makeReport([killed]), "passed (exit 0)"),
        (makeReport([killed, gap], failOnGaps: false), "passed (exit 0): gaps accepted by --no-fail-on-gaps"),
        (makeReport([killed, gap]), "failed (exit 2): remaining gaps"),
        (makeReport([killed, gap], minScore: 80), "failed (exit 2): score below --min-score"),
        (makeReport([killed, gap, unreached], minScore: 80, failOnGaps: true, failOnUnreached: true),
         "failed (exit 2): remaining gaps, unreached edits, score below --min-score"),
        (makeReport([killed, unreached], failOnUnreached: true), "failed (exit 2): unreached edits"),
        (makeReport([killed, finding("t", .timeout)]), "incomplete (exit 3)"),
        (makeReport([unreached], minScore: 80), "incomplete (exit 3): no edit was killed and none is a gap"),
        (Report(findings: [], stats: failure, elapsedSeconds: 1), "baseline failed (exit 1)")
    ]
    #expect(cases.last?.report.evaluation == "baseline-failed")
    for (report, gate) in cases {
        #expect(try render(report, .markdown).contains("| Gate | \(gate) |"), "\(gate)")
        #expect(try render(report, .html).contains("<h3>Gate</h3><p>\(gate)</p>"), "\(gate)")
        let run = try sarifRun(report)
        #expect((run["invocations"] as? [[String: Any]])?.first?["exitCodeDescription"] as? String == gate)
    }
}

@Test func everyFormatShowsTheThresholdWithoutAScore() throws {
    let report = makeReport([finding("u", .unreached)], minScore: 80)
    #expect(try render(report).contains("  score N/A (min 80.0%)\n"))
    #expect(try render(report, .markdown).contains("| Mutation score | N/A (min 80.0%) |"))
    #expect(try render(report, .html).contains("N/A (min 80.0%)"))
    #expect(!(try render(makeReport([finding("u", .unreached)])).contains("score")))
}

@Test func theGateScoreIsShownOnlyWhenItCanDiffer() throws {
    let killed = finding("k", .killed), gap = finding("g", .assertionGap), equivalent = finding("e", .inputGap, equivalent: true)
    let cases: [(report: Report, score: String)] = [
        (makeReport([killed, gap], ignoreLikelyEquivalent: true), "50.0%"),
        (makeReport([killed, equivalent], ignoreLikelyEquivalent: true), "50.0% (gate 100.0%)"),
        (makeReport([killed, gap], minScore: 40, ignoreLikelyEquivalent: true), "50.0% (gate 50.0%, min 40.0%)"),
        (makeReport([killed, equivalent], minScore: 40), "50.0% (min 40.0%)")
    ]
    for (report, score) in cases {
        #expect(try render(report).contains("  score \(score)\n"), "\(score)")
        #expect(try render(report, .markdown).contains("| Mutation score | \(score) |"), "\(score)")
        #expect(try render(report, .html).contains("<h3>Mutation Score</h3><p>\(score)</p>"), "\(score)")
    }
}

@Test func sarifLevelsSeparateGapsFromUnreachedEdits() throws {
    let report = makeReport([finding("k", .killed), finding("g", .survivor), finding("u", .unreached), finding("t", .timeout)])
    let results = try #require(sarifRun(report)["results"] as? [[String: Any]])
    let levels = Dictionary(uniqueKeysWithValues: results.map { result in
        ((result["properties"] as? [String: Any])?["findingId"] as? String ?? "", result["level"] as? String ?? "")
    })
    #expect(levels == ["g": "warning", "u": "note", "t": "error"])
}

@Test func markdownAndHTMLShowRemainingGapsAndSeparateUnreached() throws {
    let report = makeReport([finding("k", .killed), finding("g", .assertionGap),
                             finding("u", .unreached, file: "Sources/Demo/B.swift")], minScore: 50)
    let markdown = try render(report, .markdown)
    #expect(markdown.contains("| Remaining gaps | 1 |"))
    #expect(markdown.contains("| File | Total | Killed | Gaps | Incomplete | Suppressed | Unreached |"))
    #expect(markdown.contains("| `Sources/Demo/A.swift` | 2 | 1 | 1 | 0 | 0 | 0 |"))
    #expect(markdown.contains("| `Sources/Demo/B.swift` | 1 | 0 | 0 | 0 | 0 | 1 |"))
    let html = try render(report, .html)
    #expect(html.contains("<h3>Remaining Gaps</h3><p>1</p>"))
    #expect(html.contains("Gaps only (1)"))
    #expect(html.contains("Unreached only (1)"))
    #expect(html.contains("data-status=\"unreached\" class=\"unreached\""))
    #expect(!html.contains("Suppressed / Other"))
    #expect(!(try render(makeReport([finding("g", .assertionGap)]), .html).contains("Unreached only")))
}

@Test func failedCleanupKeepsTheGateSettings() throws {
    struct Busy: Error {}
    func finish(_ report: Report) -> Report {
        Campaign.finish(report, root: FileManager.default.temporaryDirectory, attempts: 1, retryDelay: 0) { throw Busy() }
    }
    let equivalent = finding("e", .assertionGap, equivalent: true)
    let relaxed = finish(makeReport([finding("g", .assertionGap)], failOnGaps: false))
    #expect(relaxed.stats.warnings?.count == 1)
    #expect(relaxed.exitCode == 0)
    #expect(finish(makeReport([finding("k", .killed), finding("u", .unreached)], failOnUnreached: true)).exitCode == 2)
    #expect(finish(makeReport([finding("k", .killed), finding("g", .survivor)], minScore: 0, failOnGaps: true)).exitCode == 2)
    #expect(finish(makeReport([equivalent], ignoreLikelyEquivalent: true)).exitCode == 0)
    #expect(finish(makeReport([equivalent])).exitCode == 2)
}

@Test func gateSettingsAreWrittenOnlyWhenTheyAreSet() throws {
    let plain = try object(render(makeReport([finding("g", .assertionGap)]), .json))
    #expect(plain["failOnGaps"] == nil && plain["failOnUnreached"] == nil)
    let custom = try object(render(makeReport([finding("g", .assertionGap)], failOnGaps: false, failOnUnreached: true), .json))
    #expect(custom["failOnGaps"] as? Bool == false)
    #expect(custom["failOnUnreached"] as? Bool == true)
    let explicit = try object(render(makeReport([finding("g", .assertionGap)], failOnGaps: true), .json))
    #expect(explicit["failOnGaps"] as? Bool == true)
}

// MARK: - Configuration sections

private let exoticForeignSection = #"""
[rust]
packages = [
  ["a", "b"], # nested ] bracket
]
"quoted key" = { inline = "}", list = [1, 2] }
released = 2026-12-24T00:00:00Z
pattern = '\d+\'
escaped = "\u00e9 \" # not a comment"
text = """
[swift]
fail_on_gaps = "inside a string" ""
\"""
"""
literal = '''
[unknown]
'''
empty = ""

[rust.package."demo.app"]
show_unreached = true

[[rust.overrides]]
name = "x"

"""#

private let quotedForeignSections = #"""
["rust"]
jobs = 8

["rust"."package.demo"]
enabled = true

['rust' . "\u0070ackage"]
enabled = true

[["rust".overrides]]
name = "x"

"""#

private func load(_ text: String, _ name: String = "tmt.toml") throws -> ProjectConfig {
    try withTemporaryDirectory("config") { root in
        let url = root.appendingPathComponent(name)
        try write(text, to: url)
        return try ProjectConfig.load(from: url)
    }
}

struct SectionRow: Sendable {
    let format, top, swift, backend, nested, foreign, unknown: String

    init(_ row: String) {
        let cells = row.split(separator: " ").map(String.init)
        (format, top, swift, backend) = (cells[0], cells[1], cells[2], cells[3])
        (nested, foreign, unknown) = (cells[4], cells[5], cells[6])
    }

    var document: (text: String, name: String) {
        if format == "json" {
            var fields: [String] = []
            if foreign != "none" { fields.append(#""rust": {"show_unreached": true, "jobs": 99}, "c": {}"#) }
            if top == "present" { fields.append(#""jobs": 1, "workers": 1, "timeout": 1"#) }
            var own: [String] = []
            if swift == "present" { own.append(#""workers": 2, "timeout": 2"#) }
            if nested == "present" { own.append(#""swiftpm": {"timeout": 4}"#) }
            if !own.isEmpty { fields.append("\"swift\": {" + own.joined(separator: ",") + "}") }
            if backend == "present" { fields.append(#""swiftpm": {"timeout": 3}"#) }
            if unknown == "yes" { fields.append(#""java": {"jobs": 1}"#) }
            return ("{" + fields.joined(separator: ",") + "}", "tmt.json")
        }
        let top = top == "present" ? "jobs = 1\nworkers = 1\ntimeout = 1\n" : ""
        let swift = swift == "present" ? "[swift]\nworkers = 2\ntimeout = 2\n" : ""
        let backend = backend == "present" ? "[swiftpm]\ntimeout = 3\n" : ""
        let other = ["plain": "[rust]\nshow_unreached = true\njobs = 99\n[c]\n",
                     "before_swift": "[rust]\njobs = 99\n", "exotic_syntax": exoticForeignSection, "quoted": quotedForeignSections][foreign] ?? ""
        // TOML allows a nested table before its parent, so both orders are covered.
        let nested = nested == "present" ? "[swift.swiftpm]\ntimeout = 4\n" : ""
        let sections = foreign == "plain" ? nested + backend + swift + other : other + swift + backend + nested
        return (top + sections + (unknown == "yes" ? "[java]\njobs = 1\n" : ""), "tmt.toml")
    }
}

@Test(arguments: [
    // format top swift backend nested foreign unknown
    SectionRow("toml present absent absent absent none no"),
    SectionRow("toml present present present absent plain no"),
    SectionRow("toml present present present present plain no"),
    SectionRow("toml present present absent absent before_swift no"),
    SectionRow("toml present present absent present exotic_syntax no"),
    SectionRow("toml present present absent absent quoted no"),
    SectionRow("toml present present absent absent plain yes"),
    SectionRow("json present present present present plain no"),
    SectionRow("json absent absent present present before_swift yes"),
    SectionRow("json absent present absent absent plain no"),
    SectionRow("json absent present present present none yes"),
    SectionRow("toml absent absent absent absent plain yes"),
    SectionRow("toml absent absent present present quoted yes"),
    SectionRow("toml absent absent present absent exotic_syntax yes")
])
func configurationSectionsAreLayered(row: SectionRow) throws {
    let document = row.document
    guard row.unknown == "no" else {
        let error = #expect(throws: TMTError.self) { try load(document.text, document.name) }
        #expect(error?.description.contains("java") == true, "\(String(describing: error))")
        return
    }
    let config = try load(document.text, document.name).resolved(forXcode: false)
    let top: Int? = row.top == "present" ? 1 : nil
    let swift: Int? = row.swift == "present" ? 2 : nil
    #expect(config.jobs == top)
    #expect(config.workers == swift ?? top)
    let backend: Double? = row.nested == "present" ? 4 : row.backend == "present" ? 3 : nil
    #expect(config.timeout == backend ?? (swift ?? top).map(Double.init))
}

@Test func everySiblingSectionIsIgnoredAndOthersAreRejected() throws {
    for name in ["rust", "c", "go", "kotlin", "python", "ts", "fstar"] {
        #expect(try load("[\(name)]\nunknown_here = 1\n[swift]\njobs = 3\n").jobs == 3, "\(name)")
        #expect(try load("{\"\(name)\": {\"unknown_here\": 1}, \"jobs\": 3}", "tmt.json").jobs == 3, "\(name)")
        // Only tables are ignored: a stray top-level key with the same name is still a mistake.
        #expect(throws: TMTError.self) { try load("\(name) = 1\n") }
    }
    for text in ["[java]\n", "[Rust]\n", "[java.nested]\n", "[[java]]\n", "[swift.nested]\n", "[[swift]]\n", "[swift]\nunknown_here = 1\n",
                 "[rust]\n[rust]\n", "[rust]\na = [1\n", "[rust]\na = \"open\n", "[rust]\na = \"\"\"open\n", "[rust]\na = ]\n", "[rust]\na = ][\n", "[rust.x\n",
                 "[[rust_x]]\n", "[[rust-x]]\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
    let error = #expect(throws: TMTError.self) { try load("[java]\n") }
    #expect(error?.description.contains("[swift], [swiftpm], [xcode]") == true)
}

@Test func siblingStatementsEndWhereTOMLSaysTheyDo() throws {
    // A file may end without a newline right after any kind of token.
    for tail in ["a = 1", "a = 1 # note", #"a = "x""#, #"a = """#, #"a = """x""""#, "a = 'x'", "a = [1]", "# note", ""] {
        #expect(try load("jobs = 3\n[rust]\n\(tail)").jobs == 3, "\(tail)")
    }
    for statement in [#"a = "[""#, #"a = '\'"#, #"a = "\"[""#, "a = '''\n'[\n'''", ##"a = """["""""##, "a = [ # ]\n]", "a = {b = [1]}", "# [", "a = 1 # ["] {
        #expect(try load("[rust]\n\(statement)\n[swift]\njobs = 3\n").jobs == 3, "\(statement)")
    }
    for header in ["[ rust ]", "[rust.x]", "[ rust.x ]", "[\trust\t.\tx ]", "[rust .x]", "[[rust]]", "[[ rust ]]", "[[rust.x]] # note"] {
        #expect(try load("\(header)\na = {}\n[swift]\njobs = 3\n").jobs == 3, "\(header)")
    }
}

@Test func malformedSiblingSyntaxIsAnError() throws {
    let malformed = [
        // Trailing tokens after a header would otherwise swallow the [swift] header and its gates.
        "[rust.package] [swift]\nfail_on_unreached = true\n", "[rust.x] trailing\n", "[[rust.x]] y\n", "[[rust.x]\n", "[rust.x]]\n",
        "[\"rust\"] [swift]\n", "[rust.]\n", "[rust..x]\n", "[.rust]\n", "[\"rust]\n", "[rust\n]\n",
        "[rust]\njobs\n", "[rust]\njobs =\n", "[rust]\njobs = # note\n", "[rust]\n= 1\n", "[rust]\na. = 1\n", "[rust]\n! = 1\n",
        "[rust]\na = [1, 2}\n", "[rust]\na = {b = 1]\n", "[rust]\na = {[}]\n", "[rust]\na = {b = [1}\n", "[rust]\na = 1]\n",
        "[rust]\na = 1 2\n", "[rust]\na = 1 b = 2\n", "[rust]\na = [1] [2]\n", "[rust]\na = \"x\" \"y\"\n",
        // The file may also end in the middle of a statement.
        "[", "[[", "[rust.", "[rust", "[rust]\njobs", "[rust]\njobs.", "[rust]\njobs =", "[rust]\na = [", "[rust]\na = \"\\", "jobs", "jobs =", "[\"\\u00",
        // A backslash cannot continue a single-line string on the next line.
        "[rust]\na = \"open\\\n[swift]\nb = \"\n", "[rust]\na = [\"open\\\n\"]\n", "[rust]\na = \"open\\", "[rust]\n\"a\\\n\" = 1\n",
        "[rust]\na = 'x\n'\n", "[rust]\na = \"\"\"x\"\"\"\"\"\"\n"
    ]
    for text in malformed {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
    for text in ["[rust]\na.b.\"c d\" = 1\n", "[rust]\na = 2026-12-24 01:02:03\n", "[rust]\na = -inf\n", "[rust]\na = [[1], {b = \"}\"}]\n",
                 "[rust]\na = \"\"\"x\\\n  y\"\"\"\n", "[rust]\na = 'C:\\'\n"] {
        #expect(try load(text + "[swift]\njobs = 3\n").jobs == 3, "\(text)")
    }
}

@Test func malformedSiblingValuesCannotHideTheSwiftGates() throws {
    let gates = "[swift]\nfail_on_unreached = true\n"
    // The brackets are balanced, so only the grammar inside them shows that the [swift] table was swallowed.
    for text in ["[rust]\npackages = [\n\(gates)]\n", "[rust]\npackages = [\n1,\n\(gates)]\n", "[rust]\npackages = {\n\(gates)}\n",
                 "[rust]\na = [{\n\(gates)}]\n",
                 // A combining mark does not merge with the delimiter before it.
                 "[rust]\na = \"\"\"x\"\"\"\u{301}\n\(gates)b = \"\"\"\"\"\"\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
    let malformed = [
        // Arrays hold values, and inline tables hold assignments.
        "[1 2]", "[x = 1]", "[1, x = 1]", "[1 = 2]", "[,]", "[1,,2]", "[, 1]", "[[1] [2]]", "[\"a\" \"b\"]", "[1, [2 3]]", "[1.]", "[.]",
        "{1}", "{a}", "{a = 1 b = 2}", "{a = 1,, b = 2}", "{,}", "{a = }", "{a = 1, 2}", "{a = {b}}", "{a = [1 2]}", "{[1]}", "{= 1}", "{a =\n1}",
        // Bare values
        "nonsense", "True", "yes", "truefalse", "swift", "1x", "-", "+", "+true", "--1", "+-1", "Inf", "NaN", "$x", "a.b",
        // Numbers
        "_0", "1__0", "10_", "1_", "-_1", "01", "-01", "1.", ".5", "1._5", "1_.5", "1.5_", "1.5.5", "1e", "1e_5", "1e5_", "1e5.0", "e5",
        "0x", "0x_1", "0x1_", "0xg", "+0x1", "0X1", "0o8", "0b2", "0b", "1,2", "\u{0661}",
        // Dates and times
        "2026-13-01", "2026-00-01", "2026-12-32", "2026-1-1", "2026-12-24T", "2026-12-24T24:00:00", "2026-12-24T00:60:00", "2026-12-24T00:00:00+1",
        "2026-02-29", "2026-02-30", "2026-04-31", "2026-06-31", "2026-09-31", "2026-11-31", "1900-02-29", "2024-02-30", "2026-02-29T00:00:00Z", "2026-04-31 00:00:00",
        "2026-12-24T00:00:00.", "2026-12-24 x", "2026-12-24 1", "2026-12-24  00:00:00", "00:00:00Z", "2026-12-24Z",
        // Escapes
        #""\q""#, #""\u12""#, #""\u{41}""#, #""\uD800""#, #""\U00110000""#, #""\x4""#, #""""\q""""#, #""""\ x""""#, #""""\uD800""""#,
        // Nesting is limited, so that a crafted file cannot exhaust the stack.
        String(repeating: "[", count: 200_000), String(repeating: "[", count: 33) + String(repeating: "]", count: 33),
        String(repeating: "{a = ", count: 200_000), String(repeating: "{a = ", count: 32) + "{}" + String(repeating: "}", count: 32)
    ]
    for value in malformed {
        #expect(throws: TMTError.self, "\(value.prefix(80))") { try load("[rust]\na = \(value)\n\(gates)") }
    }
    let valid = [
        "[]", "[1]", "[1,]", "[\n  1, # one\n  2,\n]", "[1, \"a\", [true, {b = 1}], {}]", "{}", "{a = 1}", "{a.b = 1, a.c = 2, \"d e\" = [1]}",
        "true", "false", "0", "+0", "-0", "1_000", "+99", "1_0.0_1", "1e5", "1E+0_5", "6.626e-34", "inf", "+inf", "-nan", "nan",
        "0xDEAD_beef", "0o755", "0b1_0", "2026-12-24", "2026-12-24T01:02:03", "2026-12-24t01:02:03.5z", "2026-12-24 01:02:03-09:00", "01:02:03.25",
        "2024-02-29", "2000-02-29", "2024-02-29 01:02:03", "2026-02-28", "2026-01-31", "2026-03-31", "2026-04-30", "2026-05-31", "2026-07-31", "2026-08-31", "2026-10-31", "2026-12-31",
        #""\b""#.replacingOccurrences(of: "b", with: "t"), #""\u00e9\U0001F600\\\"\n\r""#, "\"\"\"a\\  \n  b\"\"\"", "\"\u{301}x\"",
        // TOML 1.1 also has these forms, and another tool may already read them.
        "{\n  a = 1, # one\n  b = 2,\n}", "2026-12-24T01:02", #""\x41""#,
        String(repeating: "[", count: 32) + String(repeating: "]", count: 32), String(repeating: "[", count: 32) + "1" + String(repeating: "]", count: 32),
        String(repeating: "{a = ", count: 32) + "1" + String(repeating: "}", count: 32)
    ]
    for value in valid {
        #expect(try load("[rust]\na = \(value)\n\(gates)").failOnUnreached == true, "\(value)")
    }
}

@Test(arguments: [
    // header container fault order
    "table array swallowed_table before_swift",
    "table array missing_comma before_swift",
    "table direct bare_word before_swift",
    "table direct bad_number before_swift",
    "table direct bidi_escape before_swift",
    "table direct none before_swift",
    "quoted inline_table swallowed_table after_swift",
    "nested inline_table none after_swift",
    "nested nested_array swallowed_table before_swift",
    "array_of_tables inline_table missing_comma after_swift",
    "quoted nested_array bare_word after_swift",
    "array_of_tables nested_array none before_swift",
    "nested table_in_array missing_comma after_swift",
    "nested inline_table bare_word before_swift",
    "quoted table_in_array bad_number before_swift",
    "table inline_table bad_escape after_swift",
    "nested array bidi_escape after_swift",
    "array_of_tables table_in_array bad_escape before_swift",
    "quoted inline_table bidi_escape after_swift",
    "quoted nested_array missing_comma before_swift",
    "array_of_tables nested_array bidi_escape after_swift",
    "nested inline_table bad_number after_swift",
    "array_of_tables array bare_word after_swift",
    "quoted direct bad_escape after_swift",
    "table nested_array bad_escape before_swift",
    "table table_in_array none after_swift",
    "nested table_in_array bare_word after_swift",
    "quoted array none before_swift",
    "array_of_tables nested_array bad_number before_swift",
    "nested table_in_array bidi_escape before_swift",
    "nested array bad_escape after_swift",
    "nested array bad_number after_swift",
    "nested direct bidi_escape after_swift",
    "array_of_tables table_in_array swallowed_table after_swift",
    "array_of_tables direct bidi_escape after_swift"
])
func aFaultInAnotherToolsTableIsAnErrorWhereverItIs(row: String) throws {
    let cells = row.split(separator: " ").map(String.init)
    let header = ["table": "[rust]", "quoted": "[\"rust\"]", "nested": "[rust.x]", "array_of_tables": "[[rust.x]]"]
    let gates = "[swift]\nfail_on_unreached = true\n"
    let value = ["none": "1", "bare_word": "nonsense", "bad_number": "1__0", "bad_escape": #""\q""#, "bidi_escape": #""\u202E""#,
                 "missing_comma": "1 2", "swallowed_table": "\n\(gates)"]
    let container = ["direct": ("", ""), "array": ("[", "]"), "inline_table": ("{b = ", "}"), "nested_array": ("[[", "]]"), "table_in_array": ("[{b = ", "}]")]
    let (opening, closing) = try #require(container[cells[1]])
    let sibling = try "\(#require(header[cells[0]]))\na = \(opening)\(#require(value[cells[2]]))\(closing)\n"
    let text = cells[3] == "before_swift" ? sibling + gates : gates + sibling
    if cells[2] == "none" {
        #expect(try load(text).failOnUnreached == true, "\(text)")
    } else {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
}

@Test func siblingSyntaxErrorsNameTheirCause() throws {
    for (value, message) in [("[1", "Unterminated array or table"), ("{b = 1", "Unterminated array or table"), ("[", "Unterminated array or table"),
                             ("[1 2]", "Expected ',' or ']'"), ("{b = 1 c = 2}", "Expected ',' or '}'"), ("nonsense", "Invalid TOML value 'nonsense'"),
                             ("\"x", "Unterminated string"), ("\"x\\", "Unterminated escape")] {
        let error = #expect(throws: TMTError.self) { try load("[rust]\na = \(value)") }
        #expect(error?.description.contains(message) == true, "\(value): \(String(describing: error))")
    }
    // The deepest accepted name, and one level more.
    let deepest = "rust" + String(repeating: ".x", count: 31)
    #expect(try load("[\(deepest)]\n[swift]\njobs = 3\n").jobs == 3)
    let error = #expect(throws: TMTError.self) { try load("[\(deepest).x]\n") }
    #expect(error?.description.contains("nested too deeply") == true)
}

@Test func siblingNamesAreDefinedOnce() throws {
    for text in ["a = 1\na = 2\n", "a = 1\n\"a\" = 2\n", "a.b = 1\na.b = 2\n", "a = 1\na.b = 2\n", "a.b = 1\na = 2\n", "a = {b = 1, b = 2}\n",
                 "a = {b = 1, b.c = 2}\n", "a = {b = 1}\na.c = 2\n", "a = [{b = 1, b = 2}]\n", "[rust.x]\n[rust.x]\n", "x = 1\n[rust.x]\n",
                 "x.y = 1\n[rust.x]\n", "x = {y = 1}\n[rust.x.z]\n", "[rust.x]\n[[rust.x]]\n", "[[rust.x]]\n[rust.x]\n", "x = []\n[[rust.x]]\n",
                 "[[rust.x]]\na = 1\na = 2\n", "[[rust.x]]\n[rust.x.y]\n[rust.x.y]\n", "[rust.x.y]\n[[rust.x]]\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load("[rust]\n" + text) }
    }
    // A header such as `[rust.x.y]` only implies `rust.x`, so dotted keys may still add to it, which then defines it.
    for text in ["x.z = 1\n", "x.z = 1\nx.w = 2\n", "x.z.a = 1\n[rust.x.w]\n"] {
        for header in ["[rust.x.y]", "[[rust.x.y]]"] {
            #expect(try load("\(header)\n[rust]\n\(text)[swift]\njobs = 3\n").jobs == 3, "\(header) \(text)")
        }
    }
    for text in ["x = 1\n", "x.y = 1\n", "x.y.z = 1\n", "x.z = 1\nx.z = 2\n", "x.z = 1\n[rust.x]\n", "x.z = 1\n[rust.x.y]\n", "x.z = 1\n[rust.x.z]\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load("[rust.x.y]\n[rust]\n" + text) }
    }
    #expect(throws: TMTError.self) { try load("[rust" + String(repeating: ".x", count: 100_000) + "]\n") }
    for text in ["a = 1\nb.a = 1\nb.c = 2\n[rust.a2]\na = 1\n[rust.b2]\na = 1\n", "[rust.x.y]\na = 1\n[rust.x]\na = 1\n", "x.y = 1\n[rust.x.z]\n",
                 "[[rust.x]]\na = 1\n[rust.x.y]\na = 1\n[[rust.x]]\na = 1\n[rust.x.y]\na = 1\n", "a = [{b = 1}, {b = 1}]\n"] {
        #expect(try load("[rust]\n" + text + "[c]\na = 1\n[swift]\njobs = 3\n").jobs == 3, "\(text)")
    }
    #expect(try load("[rust.x]\na = 1\n[rust]\nb = 1\n[swift]\njobs = 3\n").jobs == 3)
}

@Test func ownNumbersFollowTheTOMLGrammar() throws {
    for value in ["_0", "1__0", "10_", "01", "1.", ".5", "1_.5", "+_1", "0x1p3", "0x_1", "nan", "inf"] {
        for key in ["min_score", "timeout", "jobs"] {
            #expect(throws: TMTError.self, "\(key) = \(value)") { try load("[swift]\n\(key) = \(value)\n") }
        }
    }
    for value in ["[\"a\" \"b\"]", "[\"a\"", "[\"a\",", "[", "[,]", "[\n[swift]\n]"] {
        #expect(throws: TMTError.self, "\(value)") { try load("[swift]\ninclude = \(value)") }
    }
    #expect(try load("[swift]\ninclude = [\n\"a\", # one\n\"b\",\n]\nexclude = [\"c\"]\n").includes == ["a", "b"])
    let config = try load("[swift]\nmin_score = 1_0.2_5\ntimeout = 1_000\nkill_grace = 1e1\njobs = +4\n")
    #expect(config.minScore == 10.25 && config.timeout == 1000 && config.killGrace == 10 && config.jobs == 4)
}

@Test func aLoneCarriageReturnCannotHideTheSwiftGates() throws {
    let gates = "[swift]\nfail_on_unreached = true\n"
    for text in ["# comment\r\(gates)", "# comment\r\r\n\(gates)", "\(gates)\r", "\r\(gates)", "jobs = 3\r\(gates)", "[rust]\ra = 1\n\(gates)",
                 "[rust]\na = 1 # note\r\(gates)", "[rust]\na = \"\"\"x\ry\"\"\"\n\(gates)", "[swift]\ninclude = [\"a\", # note\r\"b\"]\n"] {
        let error = #expect(throws: TMTError.self, "\(text.debugDescription)") { try load(text) }
        #expect(error?.description.contains("carriage return") == true, "\(text.debugDescription): \(String(describing: error))")
        #expect(error?.description.contains("\r") == false)
    }
    for text in ["# comment\n\(gates)", "[rust] # note\na = \"\"\"x\n\u{301}y\"\"\"\nb = [\n1,\n]\n\n\(gates)"] {
        #expect(try load(text.replacingOccurrences(of: "\n", with: "\r\n")).failOnUnreached == true, "\(text)")
    }
}

@Test func ownArraysHaveTheSameNestingLimit() throws {
    func nested(_ depth: Int, _ element: String = "") -> String {
        "[swift]\ninclude = " + String(repeating: "[", count: depth) + element + String(repeating: "]", count: depth) + "\n"
    }
    // The deepest array that is read still has the wrong type, and one level more is refused while reading.
    for (text, message) in [(nested(32), "expects a string"), (nested(32, "\"a\""), "expects a string"), (nested(33), "nested too deeply"),
                            (nested(33, "\"a\""), "nested too deeply"), (nested(200_000), "nested too deeply"),
                            ("include = " + String(repeating: "[", count: 200_000), "nested too deeply")] {
        let error = #expect(throws: TMTError.self) { try load(text) }
        #expect(error?.description.contains(message) == true, "\(text.count): \(String(describing: error))")
    }
}

@Test func unsupportedEscapesAreReportedWithoutControlCharacters() throws {
    for (character, shown) in [("\n", "U+000A"), ("\r\n", "U+000A"), ("\t", "U+0009"), ("\u{2028}", "U+2028"), ("é", "U+00E9"), (" ", "U+0020"), ("q", "'\\q'")] {
        for section in ["swift", "rust"] {
            let error = #expect(throws: TMTError.self) { try load("[\(section)]\nfilter = \"x\\\(character)\"\n") }
            let description = try #require(error?.description)
            #expect(description.contains("Unsupported TOML escape \(shown)"), "\(description.debugDescription)")
            #expect(!description.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x2028 }, "\(description.debugDescription)")
        }
    }
}

@Test func quotedTableNamesMeanTheSameAsBareOnes() throws {
    let config = try load(quotedForeignSections + "[\"swift\"]\njobs = 3\n['swift'.\"xcode\"]\nscheme = \"Demo\"\n")
    #expect(config.jobs == 3)
    #expect(config.resolved(forXcode: true).scheme == "Demo")
    // A dot inside quotes belongs to the name.
    for text in ["[\"rust.x\"]\n", "[\"swift.xcode\"]\nscheme = \"Demo\"\n", "[\"\"]\n", "[\"rust\"]\n[rust]\n", "[swift]\n[\"swift\"]\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
}

@Test func backendSectionsCanLiveInsideTheSwiftSection() throws {
    let toml = try load("""
    [xcode]
    scheme = "Outer"
    timeout = 9
    [swift]
    jobs = 2
    [swift.swiftpm]
    jobs = 3
    swift_build_system = "native"
    [swift.xcode]
    scheme = "Inner"
    """)
    let json = try load("""
    {"xcode": {"scheme": "Outer", "timeout": 9},
     "swift": {"jobs": 2, "swiftpm": {"jobs": 3, "swift_build_system": "native"}, "xcode": {"scheme": "Inner"}}}
    """, "tmt.json")
    for config in [toml, json] {
        #expect(config.jobs == 2)
        let package = config.resolved(forXcode: false)
        #expect(package.jobs == 3 && package.swiftBuildSystem == "native" && package.scheme == nil)
        let xcode = config.resolved(forXcode: true)
        #expect(xcode.jobs == 2 && xcode.scheme == "Inner" && xcode.timeout == 9 && xcode.swiftBuildSystem == nil)
    }
    for text in ["[swift.xcode]\n[swift.xcode]\n", "[[swift.xcode]]\n", "[swift.xcode.x]\n", "[xcode.x]\n", "[swift.xcode]\nswift = \"/x\"\n",
                 "[swift.swiftpm]\nscheme = \"Demo\"\n", "[swift.swiftpm]\nunknown_here = 1\n", "[swift]\nswiftpm = 1\n",
                 // A name is either a value or a table, in either order.
                 "[swift]\nxcode = \"D.xcodeproj\"\n[swift.xcode]\n", "[swift.xcode]\n[swift]\nxcode = \"D.xcodeproj\"\n"] {
        #expect(throws: TMTError.self, "\(text)") { try load(text) }
    }
    #expect(throws: TMTError.self) { try load(#"{"swift": {"xcode": {"xcode": {}}}}"#, "tmt.json") }
}

@Test func aTopLevelKeyCannotShareItsNameWithATable() throws {
    let swift = "swift = \"/opt/swift\"\n", xcode = "xcode = \"D.xcodeproj\"\n"
    for (text, name) in [(swift + "[swift]\njobs = 1\n", "swift"), (swift + "[swift.xcode]\n", "swift"), (swift + "[swift.swiftpm]\n", "swift"),
                         (swift + "[swift]\n[swift.xcode]\n", "swift"), (swift + "[swift.xcode]\n[swift]\n", "swift"),
                         (swift + "[rust]\n[\"swift\"]\n", "swift"), (xcode + "[xcode]\n", "xcode")] {
        let error = #expect(throws: TMTError.self, "\(text)") { try load(text) }
        #expect(error?.description.contains("Duplicate definition: '\(name)' is both a key and a table") == true, "\(text): \(String(describing: error))")
    }
    // A key after a header belongs to that table, so in this order the same name is not defined twice.
    #expect(try load("[swift.xcode]\n[swift]\n" + swift).swift == "/opt/swift")
    #expect(try load("[xcode]\n[swift]\n" + xcode).xcode == "D.xcodeproj")
    #expect(try load(swift + "[xcode]\nscheme = \"D\"\n").swift == "/opt/swift")
    #expect(try load(xcode + "[swift.xcode]\nscheme = \"D\"\n").xcode == "D.xcodeproj")
}

@Test func theREADMEExampleIsAValidConfiguration() throws {
    let readme = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("README.md")
    let text = try String(contentsOf: readme, encoding: .utf8)
    let example = try #require(text.components(separatedBy: "```toml\n").dropFirst().first?.components(separatedBy: "```").first)
    let config = try load(example)
    #expect(config.full == true && config.failOnUnreached == true)
    #expect(config.resolved(forXcode: false).swiftBuildSystem == "native")
    #expect(config.resolved(forXcode: true).scheme == "DemoApp")
    // The other TMT tools accept tables only, one per language.
    #expect(example.split(separator: "\n").first { !$0.hasPrefix("#") } == "[swift]")
    #expect(example.split(separator: "\n").filter { $0.hasPrefix("[") }.allSatisfy { $0.hasPrefix("[swift") || $0 == "[rust]" })
}

@Test func jsonNumbersAreNotBooleans() throws {
    for key in ["fail_on_gaps", "fail_on_unreached", "full"] {
        for value in ["0", "1", "1.0", "0.0", "2", "\"true\"", "null", "[true]"] {
            let text = "{\"\(key)\": \(value)}"
            #expect(throws: TMTError.self, "\(text)") { try load(text, "tmt.json") }
            #expect(throws: TMTError.self, "\(text)") { try load("{\"swift\": \(text)}", "tmt.json") }
        }
    }
    let config = try load(#"{"fail_on_gaps": false, "fail_on_unreached": true, "jobs": 1, "timeout": 1}"#, "tmt.json")
    #expect(config.failOnGaps == false && config.failOnUnreached == true && config.jobs == 1 && config.timeout == 1)
    #expect(throws: TMTError.self) { try load(#"{"jobs": true}"#, "tmt.json") }
}

@Test func forbiddenCharactersAreRejectedInTheWholeFile() throws {
    let forbidden: [UInt32] = [0x00, 0x07, 0x1B, 0x7F, 0x85, 0x9F, 0x061C, 0x200E, 0x200F, 0x202A, 0x202E, 0x2066, 0x2069]
    for value in forbidden {
        let character = String(try #require(Unicode.Scalar(value)))
        for text in ["[rust]\na = \"\(character)\"\n", "[rust]\n# \(character)\n", "[rust.\"\(character)\"]\n", "# \(character)\n[swift]\njobs = 1\n"] {
            let error = #expect(throws: TMTError.self) { try load(text) }
            #expect(error?.description.contains("forbidden control or BiDi character") == true, "U+\(String(value, radix: 16))")
        }
        #expect(throws: TMTError.self) { try load("{\"rust\": {\"a\": \"\(character)\"}}", "tmt.json") }
        // An escape reaches the value only after decoding.
        let escape = "\\u" + String(repeating: "0", count: 4 - String(value, radix: 16).count) + String(value, radix: 16)
        #expect(throws: TMTError.self) { try load("[swift]\nfilter = \"\(escape)\"\n") }
        #expect(throws: TMTError.self) { try load("{\"filter\": \"\(escape)\"}", "tmt.json") }
        // The tables of other tools and every name are decoded too, and the message never repeats the character.
        let long = "\\U" + String(repeating: "0", count: 8 - String(value, radix: 16).count) + String(value, radix: 16)
        for text in ["[rust]\na = \"\(escape)\"\n", "[rust]\na = \"\(long)\"\n", "[rust]\na = [{b = \"x\(escape)\"}]\n", "[rust]\na = \"\"\"\n\(escape)\"\"\"\n",
                     "[rust]\n\"\(escape)\" = 1\n", "[rust]\na = {\"\(escape)\" = 1}\n", "[rust.\"\(escape)\"]\n", "[\"\(escape)\"]\n",
                     "[swift]\n\"\(escape)\" = 1\n", "\"\(escape)\" = 1\n"] {
            let error = #expect(throws: TMTError.self) { try load(text) }
            #expect(error?.description.contains("forbidden control or BiDi character") == true, "\(text)")
            #expect(error?.description.contains(character) == false, "\(text)")
        }
        for text in ["{\"rust\": {\"a\": \"\(escape)\"}}", "{\"rust\": {\"a\": [{\"b\": \"\(escape)\"}]}}", "{\"rust\": {\"\(escape)\": 1}}", "{\"\(escape)\": 1}",
                     "{\"swift\": {\"\(escape)\": 1}}"] {
            let error = #expect(throws: TMTError.self) { try load(text, "tmt.json") }
            #expect(error?.description.contains("forbidden control or BiDi character") == true, "\(text)")
            #expect(error?.description.contains(character) == false, "\(text)")
        }
    }
    // Tabs and line breaks are as harmless in a decoded value as they are in the file.
    #expect(try load("[rust]\na = \"\\t\\n\\r\"\n[swift]\njobs = 3\n").jobs == 3)
    #expect(try load(#"{"rust": {"a": "\t\n\r"}, "jobs": 3}"#, "tmt.json").jobs == 3)
    #expect(try load("[rust]\r\n\ta = \"日本語 é\"\r\n[swift]\r\njobs = 3\r\n").jobs == 3)
    #expect(try load("{\r\n\t\"jobs\": 3}", "tmt.json").jobs == 3)
}

@Test func swiftSectionAcceptsEveryTopLevelSetting() throws {
    let config = try load("""
    fail_on_gaps = true
    [swift]
    swift = "/opt/swift"
    xcode = "Demo.xcodeproj"
    scheme = "Demo"
    fail_on_gaps = false
    fail_on_unreached = true
    [xcode]
    fail_on_gaps = true
    """)
    #expect(config.swift == "/opt/swift")
    #expect(config.xcode == "Demo.xcodeproj")
    #expect(config.scheme == "Demo")
    #expect(config.failOnGaps == false)
    #expect(config.failOnUnreached == true)
    #expect(config.resolved(forXcode: true).failOnGaps == true)
    #expect(config.resolved(forXcode: true).failOnUnreached == true)
    #expect(throws: TMTError.self) { try load("fail_on_gaps = 1\n") }
    #expect(throws: TMTError.self) { try load("fail_on_unreached = \"yes\"\n") }
}

// MARK: - Command line

private let demoManifest = """
// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Demo", targets: [.target(name: "Demo")])

"""

@Test func contradictoryOrValuedGateFlagsAreRejected() throws {
    try withTemporaryDirectory("flags") { root in
        let both = try runCLI(["list", ".", "--fail-on-gaps", "--no-fail-on-gaps"], in: root)
        #expect(both.code == 1)
        #expect(both.error.contains("--fail-on-gaps and --no-fail-on-gaps cannot be combined"), "\(both.error)")
        for flag in ["--fail-on-gaps", "--no-fail-on-gaps", "--fail-on-unreached"] {
            let result = try runCLI(["list", ".", "\(flag)=true"], in: root)
            #expect(result.code == 1)
            #expect(result.error.contains("\(flag) does not take a value"), "\(result.error)")
        }
        let typo = try runCLI(["list", ".", "--fail-on-unreachd"], in: root)
        #expect(typo.error.contains("Did you mean '--fail-on-unreached'?"), "\(typo.error)")
    }
}

@Test func configurationErrorsReachTheCommandLine() throws {
    try withTemporaryDirectory("config-cli") { root in
        try write(demoManifest, to: root.appendingPathComponent("Package.swift"))
        let toml = root.appendingPathComponent("bad.toml"), json = root.appendingPathComponent("bad.json")
        try write("[rust]\npackages = [\n[swift]\nfail_on_unreached = true\n]\n", to: toml)
        try write(#"{"rust": {"\u200e\u001b": 1}}"#, to: json)
        for url in [toml, json] {
            let result = try runCLI(["list", ".", "--config", url.path], in: root)
            #expect(result.code == 1, "\(result.output)\n\(result.error)")
            #expect(result.error.contains(url.lastPathComponent), "\(result.error)")
            #expect(!result.error.unicodeScalars.contains { [0x1B, 0x200E].contains($0.value) })
        }
    }
}

@Test func ignoredBackendSettingsPointToTheSwiftTables() throws {
    try withTemporaryDirectory("backend-warnings") { root in
        try write(demoManifest, to: root.appendingPathComponent("Package.swift"))
        try write("public func f(_ x: Int) -> Bool { x > 1 }\n", to: root.appendingPathComponent("Sources/Demo/A.swift"))
        try write("[swift]\nscheme = \"D\"\ndestination = \"platform=macOS\"\n", to: root.appendingPathComponent("tmt.toml"))
        let package = try runCLI(["list", "."], in: root)
        #expect(package.code == 0, "\(package.error)")
        for key in ["scheme", "destination"] {
            #expect(package.error.contains("Ignoring config key '\(key)' because --xcode is not active; move Xcode-specific defaults under [swift.xcode]."), "\(package.error)")
        }
        #if os(macOS)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("D.xcodeproj"), withIntermediateDirectories: true)
        try write("[swift]\nswift_build_system = \"native\"\n", to: root.appendingPathComponent("tmt.toml"))
        let xcode = try runCLI(["list", ".", "--xcode", "D.xcodeproj", "--scheme", "D"], in: root)
        #expect(xcode.code == 0, "\(xcode.error)")
        #expect(xcode.error.contains("because Xcode mode is active; move SwiftPM-specific defaults under [swift.swiftpm]."), "\(xcode.error)")
        #endif
    }
}

#if os(macOS)
@Test func xcodeSectionGatesDecideTheExitCode() throws {
    try withTemporaryDirectory("xcode-gates") { root in
        // `/usr/bin/xcrun` hands over to the copy inside DEVELOPER_DIR, so no real Xcode build is needed.
        let xcrun = root.appendingPathComponent("Developer/usr/bin/xcrun")
        try write(#"""
        #!/bin/sh
        case "$1 $2" in
        "xcodebuild -version") echo "Xcode 26.2" ;;
        "--find "*) echo "/usr/bin/$2" ;;
        "xcodebuild build-for-testing")
          while [ "$#" -gt 0 ]; do [ "$1" = "-derivedDataPath" ] && derived="$2"; shift; done
          mkdir -p "$derived/Build/Intermediates.noindex"
          printf '%s\n' "$PWD/Sources/Rules.swift" > "$derived/Build/Intermediates.noindex/App.SwiftFileList" ;;
        "xcodebuild test-without-building") echo "Test Case '-[DemoTests testOk]' passed (0.001 seconds)." ;;
        "xcresulttool get")
          if [ "$4" = "summary" ]; then echo '{"passedTests":1,"failedTests":0,"skippedTests":0,"testFailures":[]}'
          else echo '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"DemoTests/testOk","result":"Passed"}]}'; fi ;;
        *) exit 1 ;;
        esac
        """#, to: xcrun)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: xcrun.path)
        let app = root.appendingPathComponent("App", isDirectory: true)
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Demo.xcodeproj"), withIntermediateDirectories: true)
        try write("public func ok(_ x: Int) -> Bool { x > 0 }\n", to: app.appendingPathComponent("Sources/Rules.swift"))
        for (gates, code) in [("fail_on_gaps = false\nfail_on_unreached = true", 0), ("fail_on_gaps = true\nfail_on_unreached = false", 2)] as [(String, Int32)] {
            // The opposite settings of the other tables must not win.
            let opposite = gates.replacingOccurrences(of: "true", with: "FALSE").replacingOccurrences(of: "false", with: "true").lowercased()
            let config = root.appendingPathComponent("gates-\(code).toml")
            try write("[swift]\n\(opposite)\n[swift.swiftpm]\n\(opposite)\n[swift.xcode]\nscheme = \"Demo\"\n\(gates)\n", to: config)
            let result = try runCLI(["analyze", app.path, "--xcode", "Demo.xcodeproj", "--source-only", "--rule", "comparison-boundary", "--format", "json",
                                     "--config", config.path], in: root, environment: ["DEVELOPER_DIR": root.appendingPathComponent("Developer").path])
            #expect(result.code == code, "\(result.output)\n\(result.error)")
            let report = try Reporting.decodeReport(Data(result.output.utf8))
            #expect(report.counts == ["source-survivor": 1], "\(report.counts)")
            #expect(report.failOnGaps == (code == 2) && report.failOnUnreached == (code == 0))
        }
    }
}
#endif

@Test func onlyTheCommandLineBuiltWithTheseTestsIsUsed() throws {
    try withTemporaryDirectory("built-cli") { root in
        func addTool(_ directory: String) throws -> URL {
            let url = root.appendingPathComponent(directory).appendingPathComponent("targeted-mutation-swift")
            try write("#!/bin/sh\n", to: url)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
            return url
        }
        // Stale tools in the default build directory, and above the scratch directory.
        for stale in ["Pkg/.build/debug", "Pkg/.build/out/Products/Debug", "Pkg/.build", "scratch"] { _ = try addTool(stale) }
        let products = root.appendingPathComponent("scratch/debug", isDirectory: true)
        try FileManager.default.createDirectory(at: products, withIntermediateDirectories: true)
        let error = #expect(throws: TMTError.self) { try commandLineTool(in: [products]) }
        #expect(error?.description.contains(products.path) == true, "\(String(describing: error))")
        let built = try addTool("scratch/debug")
        #expect(try commandLineTool(in: [products]).path == built.path)
    }
    #expect(testProductDirectories().allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
}

@Test func commandLineGateFlagsDecideTheExitCode() throws {
    try withTemporaryDirectory("cli") { root in
        let project = root.appendingPathComponent("Demo", isDirectory: true)
        try write("""
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Demo", targets: [
            .target(name: "Demo"), .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ])
        """, to: project.appendingPathComponent("Package.swift"))
        try write("""
        public func adult(_ age: Int) -> Bool { return age >= 18 }
        public func neverCalled(_ x: Int) -> Bool { return x >= 7 }
        """, to: project.appendingPathComponent("Sources/Demo/Demo.swift"))
        try write("""
        import Demo
        import Testing
        @Test func far() { #expect(adult(40)); #expect(!adult(3)) }
        """, to: project.appendingPathComponent("Tests/DemoTests/DemoTests.swift"))
        let checkpoint = root.appendingPathComponent("checkpoint.jsonl").path
        let base = ["analyze", project.path, "--rule", "comparison-boundary", "--deterministic", "--checkpoint", checkpoint]

        // The second run selects only the unreached edit, so nothing shows whether the tests work. Both need a build of their own.
        let runs = Results()
        let builds = OperationQueue()
        builds.maxConcurrentOperationCount = 2
        for (index, arguments) in [
            base + ["--format", "json"],
            ["analyze", project.path, "--rule", "comparison-boundary", "--deterministic", "--lines", "Sources/Demo/Demo.swift:2", "--min-score", "90"]
        ].enumerated() {
            builds.addOperation { runs.set(index, Result { try runCLI(arguments, in: root) }) }
        }
        builds.waitUntilAllOperationsAreFinished()
        let first = try runs.get(0), nothing = try runs.get(1)
        try #require(first.code == 2, "\(first.output)\n\(first.error)")
        let report = try Reporting.decodeReport(Data(first.output.utf8))
        #expect(report.counts == ["source-survivor": 1, "unreached": 1] || report.counts == ["input-gap": 1, "unreached": 1]
            || report.counts == ["assertion-gap": 1, "unreached": 1], "\(report.counts)")
        #expect(report.remainingGaps == 1)

        #expect(nothing.code == 3, "\(nothing.output)\n\(nothing.error)")
        #expect(nothing.output.contains("score N/A (min 90.0%)"), "\(nothing.output)")

        let baseline = root.appendingPathComponent("baseline.json")
        try JSONEncoder().encode(report.findings.filter { $0.status.gap }.map(\.candidate.id)).write(to: baseline)
        let onlyUnreached = ["--baseline", baseline.path]
        let gates: [(options: [String], config: String?, code: Int32, line: String)] = [
            ([], nil, 2, "Remaining gaps 1, unreached 1\n"),
            (["--fail-on-gaps"], nil, 2, "Remaining gaps 1, unreached 1\n"),
            (["--no-fail-on-gaps"], nil, 0, "Remaining gaps 1 (accepted by --no-fail-on-gaps), unreached 1"),
            (["--no-fail-on-gaps", "--fail-on-unreached"], nil, 2, "Remaining gaps 1, unreached 1\n"),
            (["--fail-on-gaps", "--min-score", "0"], nil, 2, "Remaining gaps 1, unreached 1\n"),
            (["--min-score", "0"], "[swift]\nfail_on_gaps = true\n", 2, "Remaining gaps 1, unreached 1\n"),
            (["--fail-on-gaps"], "[swift]\nmin_score = 0\n", 2, "Remaining gaps 1, unreached 1\n"),
            (["--min-score", "0"], nil, 0, "Remaining gaps 1 (accepted by --min-score 0.0%), unreached 1"),
            (onlyUnreached, nil, 0, "Remaining gaps 0, unreached 1 (accepted without --fail-on-unreached)\n"),
            (onlyUnreached + ["--fail-on-unreached"], nil, 2, "Remaining gaps 0, unreached 1\n"),
            // Configuration supplies the defaults and the command line wins.
            ([], "[swift]\nfail_on_gaps = false\n", 0, "Remaining gaps 1 (accepted by --no-fail-on-gaps), unreached 1"),
            (["--fail-on-gaps"], "[swift]\nfail_on_gaps = false\n", 2, "Remaining gaps 1, unreached 1\n"),
            (["--no-fail-on-gaps"], "fail_on_gaps = true\n", 0, "Remaining gaps 1 (accepted by --no-fail-on-gaps), unreached 1"),
            (onlyUnreached, "[rust]\nfail_on_unreached = false\n[swift]\nfail_on_unreached = true\n", 2, "Remaining gaps 0, unreached 1\n")
        ]
        // Every gate only renders the saved verdicts, so nothing is rebuilt and the processes are independent.
        let results = Results()
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 4
        for (index, gate) in gates.enumerated() {
            var arguments = base + ["--report-only"] + gate.options
            if let config = gate.config {
                let url = root.appendingPathComponent("gate-\(index).toml")
                try write(config, to: url)
                arguments += ["--config", url.path]
            }
            queue.addOperation { [arguments] in results.set(index, Result { try runCLI(arguments, in: root) }) }
        }
        queue.waitUntilAllOperationsAreFinished()
        for (index, gate) in gates.enumerated() {
            let result = try results.get(index)
            #expect(result.code == gate.code, "\(gate.options) \(gate.config ?? "")\n\(result.error)")
            #expect(result.output.contains(gate.line), "\(gate.options) \(gate.config ?? "")\n\(result.output)")
        }
    }
}
