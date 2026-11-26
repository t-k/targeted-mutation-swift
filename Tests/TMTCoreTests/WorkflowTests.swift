import Foundation
import Testing
@testable import TMTCore

@Test func lineSelectionMatchesTheEditedSpan() throws {
    let source = """
    func threshold(_ value: Int) -> Bool { value >= 3 }
    func chooser(_ flag: Bool) -> Int {
        return flag ?
            10 :
            20
    }
    """
    let mutations = try Scanner.scan(file: "Sources/F.swift", source: source, full: true)
    let swap = try #require(mutations.first { $0.rule == "ternary-swap" })
    let boundary = try #require(mutations.first { $0.rule == "comparison-boundary" })
    #expect(try SourceLines("./Sources/F.swift:4-5").contains(swap))
    #expect(try !SourceLines("Sources/F.swift:4-5").contains(boundary))
    #expect(try SourceLines("Sources/F.swift").contains(boundary))
    for invalid in ["Sources/F.swift:0", "Sources/F.swift:5-2", "Sources/F.swift:two", "../F.swift:1", "/F.swift:1"] {
        #expect(throws: TMTError.self) { try SourceLines(invalid) }
    }
}

@Test func survivorSelectionReadsLegacyJSONAndJSONL() throws {
    let entries = """
    {"schema":1,"candidates":5,"findings":[
        {"candidate":{"id":"alive"},"status":"source-survivor"},
        {"candidate":{"id":"gap"},"status":"input-gap"},
        {"candidate":{"id":"killed"},"status":"killed"},
        {"candidate":{"id":"unknown"},"status":"error"},
        {"candidate":{"id":"ignored"},"status":"suppressed"}
    ]}
    """
    #expect(try Reporting.replayIDs(Data(entries.utf8)) == ["alive", "gap"])
    let olderLines = """
    {"schema":1,"candidates":2,"exitCode":2}
    {"candidate":{"id":"alive"},"status":"assertion-gap"}
    {"candidate":{"id":"unreached"},"status":"unreached"}

    """
    #expect(try Reporting.replayIDs(Data(olderLines.utf8)) == ["alive", "unreached"])
    #expect(try Reporting.replayIDs(Data(#"{"schema":1,"candidates":0,"findings":[]}"#.utf8)).isEmpty)
    #expect(throws: TMTError.self) {
        try Reporting.replayIDs(Data(#"{"schema":1,"candidates":1,"exitCode":0}"#.utf8))
    }
    #expect(throws: TMTError.self) {
        try Reporting.replayIDs(Data(#"{"schema":2,"candidates":0,"findings":[]}"#.utf8))
    }
    #expect(throws: TMTError.self) {
        try Reporting.replayIDs(Data(#"{"schema":1,"candidates":20,"findings":[]}"#.utf8))
    }
    #expect(throws: TMTError.self) {
        try Reporting.replayIDs(Data(#"{"schema":1,"candidates":0,"exitCode":0,"findings":null}"#.utf8))
    }
}

@Test func reportShowsReusableMutationIDsAndPhaseDetails() throws {
    let candidates = try Scanner.scan(file: "F.swift", source: "func check(_ x: Int) -> Bool { x >= 3 }", full: false)
    let candidate = try #require(candidates.first)
    let finding = Finding(candidate, .survivor, "source-replay", routeReason: "source-only-requested")
    var stats = RunStats()
    stats.timing = ["baseline-build": PhaseTiming(seconds: 1.25, invocations: 1)]
    let output = try Reporting.report(Report(findings: [finding], stats: stats, elapsedSeconds: 2), as: .text)
    let text = String(decoding: output, as: UTF8.self)
    #expect(text.contains(candidate.id))
    #expect(text.contains("source-only-requested"))
    #expect(text.contains("baseline-build 1.250s"))
}

@Test func testHintsGiveDistinguishingInputsForFullMutations() throws {
    let source = """
    func accepts(_ failures: [String], _ baseline: Set<String>) -> Bool {
        !failures.isEmpty && failures.allSatisfy { baseline.contains($0) }
    }
    func name(_ enabled: Bool) -> String { enabled ? "on" : "off" }
    """
    let items = try Scanner.scan(file: "F.swift", source: source, full: true)
    let logical = try #require(items.first { $0.rule == "logical-operator" })
    let all = try #require(items.first { $0.before == "allSatisfy" && $0.after == "contains" })
    let swap = try #require(items.first { $0.rule == "ternary-swap" })
    #expect(logical.suggestion?.contains("empty") == true)
    #expect(logical.suggestion?.contains("false") == true)
    #expect(all.suggestion?.contains("one element") == true)
    #expect(swap.suggestion?.contains("enabled") == true)
    #expect(swap.suggestion?.contains("on") == true)
}

@Test func previousSurvivorsIntersectLinesAndRulesIncludingAnEmptySelection() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("workflow-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let source = """
    func open(_ value: Int) -> Bool {
        value >= 3
    }
    func close(_ value: Int) -> Bool {
        value < 10
    }
    """
    try source.write(to: directory.appendingPathComponent("F.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: directory, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    config.full = true
    let all = try Campaign.preview(config)
    let survivor = try #require(all.first { $0.rule == "comparison-boundary" && $0.line == 2 })
    let rows = """
    all whole all
    subset select match
    empty whole all
    subset miss match
    all select miss
    all whole match
    subset whole miss
    empty miss miss
    empty select match
    all miss all
    subset select all
    """
    for row in rows.split(separator: "\n") {
        let values = row.split(separator: " ")
        let previous: Set<String>?
        switch values[0] {
        case "subset": previous = [survivor.id]
        case "empty": previous = []
        default: previous = nil
        }
        config.replayIDs = previous
        config.lines = values[1] == "whole" ? [] : [try SourceLines("F.swift:\(values[1] == "select" ? 2 : 5)")]
        config.rules = values[2] == "all" ? [] : [values[2] == "match" ? "comparison-boundary" : "absent-rule"]
        let choices = try Campaign.preview(config)
        let expected = all.filter {
            (previous?.contains($0.id) ?? true) &&
            (values[1] == "whole" || $0.line == (values[1] == "select" ? 2 : 5)) &&
            (values[2] == "all" || (values[2] == "match" && $0.rule == "comparison-boundary"))
        }
        #expect(choices.map(\.id) == expected.map(\.id), Comment(rawValue: String(row)))
    }
    config.replayIDs = []
    #expect(try Campaign.run(config).stats.builds == 0)
    config.selectedIDs = ["stale-explicit-candidate"]
    #expect(throws: TMTError.self) { try Campaign.preview(config) }
    config.selectedIDs = []
    config.replayIDs = [survivor.id, "stale-candidate"]
    #expect(throws: TMTError.self) { try Campaign.preview(config) }
    config.replayIDs = nil
    config.lines = [try SourceLines("Missing.swift:1")]
    #expect(throws: TMTError.self) { try Campaign.preview(config) }
}

@Test func diffAndLineSelectionMustShareAnEditedLine() throws {
    let source = """
    func chooser(_ flag: Bool) -> Int {
        return flag ?
            10 :
            20
    }
    """
    let candidates = try Scanner.scan(file: "F.swift", source: source, full: true)
    let swap = try #require(candidates.first { $0.rule == "ternary-swap" })
    let changed = Scope(lines: ["F.swift": [2..<3]], reverts: [])
    #expect(changed.contains(swap))
    #expect(try !changed.contains(swap, restricting: [SourceLines("F.swift:4")]))
    #expect(try changed.contains(swap, restricting: [SourceLines("F.swift:2")]))
}
