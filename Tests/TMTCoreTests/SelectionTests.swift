import Foundation
import Testing
@testable import TMTCore

@Test func gitScopeIncludesOnlyChangedLinesAndRevertsTheHunk() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-scope-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    let file = root.appendingPathComponent("Example.swift")
    let old = """
    func f(_ x: Int) -> Bool { x >= 20 }
    func g(_ x: Int) -> Bool { x <= 20 }

    """
    let new = old.replacingOccurrences(of: "x >= 20", with: "x >= 22")
    try old.write(to: file, atomically: true, encoding: .utf8)
    func git(_ args: [String]) throws {
        let result = try ProcessRunner().run("git", args, at: root, timeout: 10)
        try #require(result.success, Comment(rawValue: result.brief))
    }
    try git(["init", "-q"])
    try git(["add", "--", "Example.swift"])
    try git(["-c", "user.name=TMT Test", "-c", "user.email=tmt@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "baseline"])
    try new.write(to: file, atomically: true, encoding: .utf8)
    let scope = try Scope.changes(since: "HEAD", project: root, sources: [SourceFile(path: "Example.swift", text: new)], undo: true)
    let selected = try Scanner.scan(file: "Example.swift", source: new, full: false).filter(scope.contains)
    #expect(selected.count == 4)
    #expect(selected.allSatisfy { $0.line == 1 })
    let revert = try #require(scope.reverts.first)
    #expect(scope.reverts.count == 1)
    #expect(try revert.applying(to: new) == old)
}

@Test func sarifPreservesUtf16AndJsonLinesHasOneRecordPerFinding() throws {
    let source = "func ok(_ x: Int) -> Bool { /* 🚀 */ return x >= 2 }"
    let candidate = try #require(Scanner.scan(file: "Sources/A#?.swift", source: source, full: false).first)
    let report = Report(findings: [Finding(candidate, .inputGap, "observed")], stats: RunStats(), elapsedSeconds: 0)
    let sarif = try Reporting.report(report, as: .sarif)
    let text = String(decoding: sarif, as: UTF8.self)
    #expect(text.contains("utf16CodeUnits"))
    #expect(text.contains("originalUriBaseIds"))
    #expect(text.contains("Sources/A%23%3F.swift"))
    #expect(text.contains("\"startColumn\" : \(candidate.utf16Column)"))
    #expect(candidate.utf16Column == candidate.column - 2)
    let lines = try Reporting.report(report, as: .jsonl).split(separator: 10)
    #expect(lines.count == 2)
    #expect(report.exitCode == 2)
    #expect(Reporting.safe("a\u{1B}[31mb\u{202E}") == "ab ")
}

@Test func reportExitCodeDistinguishesCleanRunsGapsAndIncompleteResults() throws {
    let candidates = try Scanner.scan(file: "F.swift", source: "func eligible(_ x: Int) -> Bool { x >= 18 }", full: false)
    try #require(candidates.count >= 2)
    let cases: [(statuses: [Verdict], exitCode: Int32)] = [
        ([], 0),
        ([.killed, .suppressed], 0),
        ([.survivor], 2),
        ([.timeout], 3),
        ([.inputGap, .buildError], 3)
    ]
    for scenario in cases {
        let findings = zip(candidates, scenario.statuses).map { Finding($0.0, $0.1, "test") }
        let report = Report(findings: findings, stats: RunStats(), elapsedSeconds: 0)
        #expect(report.exitCode == scenario.exitCode)
    }
}

@Test func gitScopeHandlesCRLFMultipleHunksAndIgnoreDirectives() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-crlf-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    let file = root.appendingPathComponent("Crlf.swift")
    let old = "func a(_ x: Int) -> Bool { x >= 10 }\r\nlet middle = 0\r\nfunc b(_ x: Int) -> Bool { x >= 20 }\r\n"
    let new = "func a(_ x: Int) -> Bool { x >= 11 } // tmt:ignore skip revert\r\nlet middle = 0\r\nfunc b(_ x: Int) -> Bool { x >= 21 }\r\n"
    try old.write(to: file, atomically: true, encoding: .utf8)
    func git(_ args: [String]) throws {
        let result = try ProcessRunner().run("git", args, at: root, timeout: 10)
        try #require(result.success, Comment(rawValue: result.brief))
    }
    try git(["init", "-q"])
    try git(["add", "--", "Crlf.swift"])
    try git(["-c", "user.name=TMT Test", "-c", "user.email=tmt@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "baseline"])
    try new.write(to: file, atomically: true, encoding: .utf8)
    let scope = try Scope.changes(since: "HEAD", project: root, sources: [SourceFile(path: "Crlf.swift", text: new)], undo: true)
    #expect(scope.reverts.count == 2)
    #expect(scope.reverts.first(where: { $0.line == 1 })?.suppression == "skip revert")
    #expect(scope.reverts.first(where: { $0.line == 3 })?.suppression == nil)
}

@Test func gitScopeRespectsRuleScopedIgnoreForPrRevert() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-revert-rule-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: root, withIntermediateDirectories: false)
    let file = root.appendingPathComponent("Rule.swift")
    let old = "func a(_ x: Int) -> Bool { x >= 10 }\nlet sep = 0\nfunc b(_ x: Int) -> Bool { x >= 20 }\n"
    let new = "func a(_ x: Int) -> Bool { x >= 11 } // tmt:ignore[comparison-boundary] only boundary\nlet sep = 0\nfunc b(_ x: Int) -> Bool { x >= 21 } // tmt:ignore[pr-revert] intentional\n"
    try old.write(to: file, atomically: true, encoding: .utf8)
    func git(_ args: [String]) throws {
        let result = try ProcessRunner().run("git", args, at: root, timeout: 10)
        try #require(result.success, Comment(rawValue: result.brief))
    }
    try git(["init", "-q"])
    try git(["add", "--", "Rule.swift"])
    try git(["-c", "user.name=TMT Test", "-c", "user.email=tmt@example.invalid",
             "-c", "commit.gpgsign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", "baseline"])
    try new.write(to: file, atomically: true, encoding: .utf8)
    let scope = try Scope.changes(since: "HEAD", project: root, sources: [SourceFile(path: "Rule.swift", text: new)], undo: true)
    #expect(scope.reverts.first(where: { $0.line == 1 })?.suppression == nil)
    #expect(scope.reverts.first(where: { $0.line == 3 })?.suppression == "intentional")
}

@Test func structuredBaselineRoundTripsReasonsAndAcceptsLegacyFormats() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-baseline-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let candidates = try Scanner.scan(file: "Sources/A.swift", source: "func ok(_ x: Int) -> Bool { x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    let findings = [
        Finding(candidates[0], .inputGap, "observed"),
        Finding(candidates[1], .suppressed, "baseline", "source-survivor")
    ]
    let report = Report(findings: findings, stats: RunStats(), elapsedSeconds: 0.1)

    // Write structured baseline preserving an existing reason for candidates[0].
    let structuredURL = dir.appendingPathComponent("baseline.json")
    let data = try Reporting.baseline(report, preservingReasons: [candidates[0].id: "equivalent boundary"])
    try data.write(to: structuredURL, options: .atomic)

    let doc = try JSONDecoder().decode(BaselineDocument.self, from: data)
    #expect(doc.schema == 1)
    #expect(doc.entries.count == 2)
    let entry0 = try #require(doc.entries.first { $0.id == candidates[0].id })
    #expect(entry0.file == "Sources/A.swift")
    #expect(entry0.rule == candidates[0].rule)
    #expect(entry0.before == candidates[0].before)
    #expect(entry0.after == candidates[0].after)
    #expect(entry0.reason == "equivalent boundary")
    let entry1 = try #require(doc.entries.first { $0.id == candidates[1].id })
    #expect(entry1.reason == "")

    let loadedReasons = try Reporting.baselineReasons(from: structuredURL)
    #expect(loadedReasons[candidates[0].id] == "equivalent boundary")
    #expect(loadedReasons[candidates[1].id] == "")
    #expect(try Reporting.baseline(from: structuredURL) == Set([candidates[0].id, candidates[1].id]))

    // Legacy [String] array format still loads.
    let legacyArrayURL = dir.appendingPathComponent("legacy-array.json")
    try JSONEncoder().encode([candidates[0].id]).write(to: legacyArrayURL)
    #expect(try Reporting.baselineReasons(from: legacyArrayURL) == [candidates[0].id: ""])

    // Legacy Report JSON format still loads.
    let legacyReportURL = dir.appendingPathComponent("legacy-report.json")
    try Reporting.report(report, as: .json).write(to: legacyReportURL)
    #expect(try Reporting.baseline(from: legacyReportURL) == Set([candidates[0].id, candidates[1].id]))

    // Structured baseline allows omitted or null reason fields.
    let omittedReasonURL = dir.appendingPathComponent("omitted-reason.json")
    try """
    {"schema": 1, "entries": [
      {"id": "\(candidates[0].id)", "file": "Sources/A.swift", "line": 1, "rule": "r", "before": ">=", "after": ">"},
      {"id": "\(candidates[1].id)", "file": "Sources/A.swift", "line": 1, "rule": "r", "before": ">=", "after": "<", "reason": null}
    ]}
    """.write(to: omittedReasonURL, atomically: true, encoding: .utf8)
    let omittedLoaded = try Reporting.baselineReasons(from: omittedReasonURL)
    #expect(omittedLoaded == [candidates[0].id: "", candidates[1].id: ""])

    // Unknown schema and empty IDs are rejected.
    let badSchemaURL = dir.appendingPathComponent("bad-schema.json")
    try #"{"schema": 99, "entries": []}"#.write(to: badSchemaURL, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try Reporting.baselineReasons(from: badSchemaURL) }

    let emptyIDURL = dir.appendingPathComponent("empty-id.json")
    try #"{"schema": 1, "entries": [{"id": "", "file": "A.swift", "line": 1, "rule": "r", "before": "a", "after": "b", "reason": ""}]}"#
        .write(to: emptyIDURL, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try Reporting.baselineReasons(from: emptyIDURL) }

    // Missing or mistyped required fields in a structured schema 1 document are rejected.
    let corruptEntryURL = dir.appendingPathComponent("corrupt-entry.json")
    try #"{"schema": 1, "entries": [{"id": "abc", "file": 17}]}"#
        .write(to: corruptEntryURL, atomically: true, encoding: .utf8)
    #expect(throws: Error.self) { _ = try Reporting.baselineReasons(from: corruptEntryURL) }
}
