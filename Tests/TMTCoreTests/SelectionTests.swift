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
