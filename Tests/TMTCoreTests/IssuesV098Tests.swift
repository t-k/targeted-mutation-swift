import Foundation
import Testing
@testable import TMTCore

private func v098SwiftDriver() -> String {
    if let env = ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"], !env.isEmpty {
        return env
    }
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

private func v098LocateBuiltCLIBinary() -> URL? {
    let fm = FileManager.default
    let testBin = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    var candidates: [URL] = []
    var dir = testBin.deletingLastPathComponent()
    for _ in 0..<5 {
        candidates.append(dir.appendingPathComponent("targeted-mutation-swift"))
        dir = dir.deletingLastPathComponent()
    }
    let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    candidates.append(packageRoot.appendingPathComponent(".build/out/Products/Debug/targeted-mutation-swift"))
    candidates.append(packageRoot.appendingPathComponent(".build/debug/targeted-mutation-swift"))
    return candidates.first { fm.isExecutableFile(atPath: $0.path) }
}

// MARK: - Issue 2A: switch-inside-loop continue -> break equivalence (PICT 33 rows + edge cases)

@Test func switchContinueLoopControlPICTMatrix() throws {
    struct Row {
        let enclosing: String
        let loopKind: String
        let trailing: String
        let label: String
    }

    let rows: [Row] = [
        .init(enclosing: "switch_in_loop", loopKind: "for", trailing: "none", label: "unlabeled"),
        .init(enclosing: "switch_in_loop", loopKind: "for", trailing: "none", label: "labeled"),
        .init(enclosing: "switch_in_loop", loopKind: "for", trailing: "after_switch", label: "unlabeled"),
        .init(enclosing: "switch_in_loop", loopKind: "repeat_while", trailing: "none", label: "unlabeled"),
        .init(enclosing: "nested_switch_in_loop", loopKind: "for", trailing: "none", label: "unlabeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "for", trailing: "after_if_in_case", label: "unlabeled"),
        .init(enclosing: "guard_inside_switch_in_loop", loopKind: "while", trailing: "none", label: "unlabeled"),
        .init(enclosing: "switch_in_loop", loopKind: "for", trailing: "defer_before_switch", label: "unlabeled"),
        .init(enclosing: "switch_in_loop", loopKind: "for", trailing: "defer_after_switch", label: "unlabeled"),
        .init(enclosing: "direct_loop", loopKind: "for", trailing: "none", label: "unlabeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "while", trailing: "defer_after_switch", label: "labeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "repeat_while", trailing: "defer_before_switch", label: "labeled"),
        .init(enclosing: "guard_inside_switch_in_loop", loopKind: "repeat_while", trailing: "after_if_in_case", label: "labeled"),
        .init(enclosing: "switch_inside_if_in_loop", loopKind: "repeat_while", trailing: "defer_after_switch", label: "labeled"),
        .init(enclosing: "guard_inside_switch_in_loop", loopKind: "for", trailing: "defer_after_switch", label: "unlabeled"),
        .init(enclosing: "switch_inside_if_in_loop", loopKind: "while", trailing: "after_switch", label: "labeled"),
        .init(enclosing: "switch_inside_do_in_loop", loopKind: "for", trailing: "none", label: "unlabeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "repeat_while", trailing: "after_switch", label: "labeled"),
        .init(enclosing: "switch_inside_do_in_loop", loopKind: "while", trailing: "defer_before_switch", label: "labeled"),
        .init(enclosing: "switch_inside_do_in_loop", loopKind: "repeat_while", trailing: "after_switch", label: "labeled"),
        .init(enclosing: "guard_inside_switch_in_loop", loopKind: "while", trailing: "defer_before_switch", label: "labeled"),
        .init(enclosing: "switch_inside_if_in_loop", loopKind: "for", trailing: "none", label: "unlabeled"),
        .init(enclosing: "nested_switch_in_loop", loopKind: "repeat_while", trailing: "defer_after_switch", label: "labeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "while", trailing: "none", label: "labeled"),
        .init(enclosing: "switch_inside_do_in_loop", loopKind: "repeat_while", trailing: "defer_after_switch", label: "unlabeled"),
        .init(enclosing: "nested_switch_in_loop", loopKind: "while", trailing: "after_switch", label: "unlabeled"),
        .init(enclosing: "guard_inside_switch_in_loop", loopKind: "for", trailing: "after_switch", label: "labeled"),
        .init(enclosing: "switch_in_loop", loopKind: "while", trailing: "defer_before_switch", label: "unlabeled"),
        .init(enclosing: "direct_loop", loopKind: "repeat_while", trailing: "none", label: "labeled"),
        .init(enclosing: "switch_inside_if_in_loop", loopKind: "for", trailing: "defer_before_switch", label: "unlabeled"),
        .init(enclosing: "direct_loop", loopKind: "while", trailing: "none", label: "unlabeled"),
        .init(enclosing: "nested_switch_in_loop", loopKind: "for", trailing: "defer_before_switch", label: "unlabeled"),
        .init(enclosing: "if_inside_switch_in_loop", loopKind: "while", trailing: "after_if_in_case", label: "labeled"),
    ]

    for row in rows {
        let prefixStmt = row.trailing == "defer_before_switch" ? "    defer { sink += 1 }\n" : ""
        let suffixStmt: String
        switch row.trailing {
        case "after_switch": suffixStmt = "    sink += 2\n"
        case "defer_after_switch": suffixStmt = "    defer { sink += 2 }\n"
        default: suffixStmt = ""
        }
        let caseTrailing = row.trailing == "after_if_in_case" ? "\n        sink += 3" : ""

        let coreBody: String
        switch row.enclosing {
        case "direct_loop":
            coreBody = "    continue\n"
        case "switch_in_loop":
            coreBody = """
                switch state {
                case 0:
                    continue
                default:
                    sink += 1
                }
            """
        case "nested_switch_in_loop":
            coreBody = """
                switch state {
                case 0:
                    switch sub {
                    case 0:
                        continue
                    default:
                        sink += 1
                    }
                default:
                    sink += 1
                }
            """
        case "if_inside_switch_in_loop":
            coreBody = """
                switch state {
                case 0:
                    if flag {
                        continue
                    }\(caseTrailing)
                default:
                    sink += 1
                }
            """
        case "guard_inside_switch_in_loop":
            coreBody = """
                switch state {
                case 0:
                    guard flag else {
                        continue
                    }\(caseTrailing)
                default:
                    sink += 1
                }
            """
        case "switch_inside_if_in_loop":
            coreBody = """
                if flag {
                    switch state {
                    case 0:
                        continue
                    default:
                        sink += 1
                    }
                }
            """
        case "switch_inside_do_in_loop":
            coreBody = """
                do {
                    switch state {
                    case 0:
                        continue
                    default:
                        sink += 1
                    }
                }
            """
        default:
            Issue.record("Unexpected enclosing kind: \(row.enclosing)")
            continue
        }

        let labelPrefix = row.label == "labeled" ? "outer: " : ""
        let loopCode: String
        switch row.loopKind {
        case "for":
            loopCode = "\(labelPrefix)for _ in 0..<3 {\n\(prefixStmt)\(coreBody)\n\(suffixStmt)}"
        case "while":
            loopCode = "\(labelPrefix)while flag {\n\(prefixStmt)\(coreBody)\n\(suffixStmt)}"
        case "repeat_while":
            loopCode = "\(labelPrefix)repeat {\n\(prefixStmt)\(coreBody)\n\(suffixStmt)} while flag"
        default:
            Issue.record("Unexpected loopKind: \(row.loopKind)")
            continue
        }

        let source = """
        func run(state: Int, sub: Int, flag: Bool) -> Int {
            var sink = 0
            \(loopCode)
            return sink
        }
        """

        let candidates = try Scanner.scan(file: "Sources/Demo.swift", source: source, full: true)
        let loopControls = candidates.filter { $0.rule == "loop-control" && $0.before == "continue" }

        let isEquivalentToUnlabeledBreak =
            row.enclosing != "direct_loop" &&
            row.trailing != "after_switch" &&
            row.trailing != "defer_after_switch"

        if !isEquivalentToUnlabeledBreak {
            #expect(loopControls.count == 1, "Expected continue->break for \(row)")
            #expect(loopControls.first?.after == "break", "Expected 'break' for \(row)")
        } else if row.label == "labeled" {
            #expect(loopControls.count == 1, "Expected continue->break outer for \(row)")
            #expect(loopControls.first?.after == "break outer", "Expected 'break outer' for \(row)")
        } else {
            #expect(loopControls.isEmpty, "Expected no equivalent continue->break for \(row), got \(loopControls)")
        }
    }
}

@Test func switchContinueEdgeCasesPreserveDirectLoopAndInnerLoopMutations() throws {
    // 1. Exact pattern from issue 2026-12-14: guard continue (direct in loop) kept; switch tail continue omitted.
    let solverPattern = """
    func solve(moves: [Int]) -> Int {
        var total = 0
        for move in moves {
            guard move >= 0 else { continue }
            switch move {
            case 0:
                continue
            case 1:
                return total
            default:
                total += move
            }
        }
        return total
    }
    """
    let solverMutations = try Scanner.scan(file: "Sources/Solver.swift", source: solverPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(solverMutations.count == 1)
    #expect(solverMutations[0].line == 4)
    #expect(solverMutations[0].after == "break")

    // 2. Inner loop inside a switch case: continue targets the inner loop, NOT the switch.
    let innerLoopPattern = """
    func nested(x: Int) {
        for _ in 0..<2 {
            switch x {
            case 0:
                for _ in 0..<2 {
                    continue
                }
            default:
                break
            }
        }
    }
    """
    let innerMutations = try Scanner.scan(file: "Sources/Inner.swift", source: innerLoopPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(innerMutations.count == 1)
    #expect(innerMutations[0].after == "break")

    // 3. Switch inside guard else: break exits switch and would fall through guard else (non-equivalent).
    let guardSwitchPattern = """
    func guarded(x: Int, ok: Bool) {
        for _ in 0..<2 {
            guard ok else {
                switch x {
                case 0:
                    continue
                default:
                    return
                }
            }
        }
    }
    """
    let guardMutations = try Scanner.scan(file: "Sources/Guarded.swift", source: guardSwitchPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(guardMutations.count == 1)
    #expect(guardMutations[0].after == "break")

    // 4. Switch inside catch block at tail of loop is equivalent and omitted.
    let catchSwitchPattern = """
    func handle(x: Int) {
        for _ in 0..<2 {
            do {
                try work()
            } catch {
                switch x {
                case 0:
                    continue
                default:
                    return
                }
            }
        }
    }
    """
    let catchMutations = try Scanner.scan(file: "Sources/Catch.swift", source: catchSwitchPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(catchMutations.isEmpty)

    // 5. Labeled switch inside labeled loop emits `break outer`.
    let labeledSwitchPattern = """
    func labeled(x: Int) {
        outer: for _ in 0..<2 {
            inner: switch x {
            case 0:
                continue
            default:
                break inner
            }
        }
    }
    """
    let labeledMutations = try Scanner.scan(file: "Sources/Labeled.swift", source: labeledSwitchPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(labeledMutations.count == 1)
    #expect(labeledMutations[0].after == "break outer")

    // 6. #if wrapping tail switch: omitted when tail, kept when trailing statement follows in branch.
    let ifConfigTail = """
    func condTail(x: Int) {
        for _ in 0..<2 {
            #if DEBUG
            switch x {
            case 0:
                continue
            default:
                return
            }
            #endif
        }
    }
    """
    let ifConfigTailMutations = try Scanner.scan(file: "Sources/CondTail.swift", source: ifConfigTail, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(ifConfigTailMutations.isEmpty)

    let ifConfigNonTail = """
    func condNonTail(x: Int) {
        var n = 0
        for _ in 0..<2 {
            #if DEBUG
            switch x {
            case 0:
                continue
            default:
                n += 1
            }
            n += 2
            #endif
        }
    }
    """
    let ifConfigNonTailMutations = try Scanner.scan(file: "Sources/CondNonTail.swift", source: ifConfigNonTail, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(ifConfigNonTailMutations.count == 1)
    #expect(ifConfigNonTailMutations[0].after == "break")

    // 7. Fallthrough into a case with tail continue: continue -> break is still equivalent and omitted.
    let fallthroughPattern = """
    func fall(x: Int) {
        for _ in 0..<2 {
            switch x {
            case 0:
                fallthrough
            case 1:
                continue
            default:
                return
            }
        }
    }
    """
    let fallthroughMutations = try Scanner.scan(file: "Sources/Fall.swift", source: fallthroughPattern, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(fallthroughMutations.isEmpty)

    // 8. #if wrapping an outer switch case containing a nested switch: omitted when tail, kept when trailing statement follows.
    let ifConfigCaseTail = """
    func condCaseTail(x: Int, y: Int) {
        for _ in 0..<2 {
            switch x {
            #if DEBUG
            case 0:
                switch y {
                case 0:
                    continue
                default:
                    return
                }
            #endif
            default:
                return
            }
        }
    }
    """
    let ifConfigCaseTailMutations = try Scanner.scan(file: "Sources/CondCaseTail.swift", source: ifConfigCaseTail, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(ifConfigCaseTailMutations.isEmpty)

    let ifConfigCaseNonTail = """
    func condCaseNonTail(x: Int, y: Int) {
        var n = 0
        for _ in 0..<2 {
            switch x {
            #if DEBUG
            case 0:
                switch y {
                case 0:
                    continue
                default:
                    n += 1
                }
                n += 2
            #endif
            default:
                return
            }
        }
    }
    """
    let ifConfigCaseNonTailMutations = try Scanner.scan(file: "Sources/CondCaseNonTail.swift", source: ifConfigCaseNonTail, full: true)
        .filter { $0.rule == "loop-control" && $0.before == "continue" }
    #expect(ifConfigCaseNonTailMutations.count == 1)
    #expect(ifConfigCaseNonTailMutations[0].after == "break")
}

// MARK: - Issue 2B: Progress output reports timeout count and cumulative duration

private final class V098LineCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func append(_ s: String) {
        lock.lock()
        items.append(s)
        lock.unlock()
    }
    var last: String? {
        lock.lock()
        defer { lock.unlock() }
        return items.last
    }
}

@Test func telemetryReportsTimeoutCountAndCumulativeDurationIncludingTimeoutAsKilled() {
    let lines = V098LineCollector()
    let telemetry = Telemetry { msg in
        lines.append(msg)
    }

    func makeCandidate(_ id: String, line: Int) -> Candidate {
        Candidate(
            id: id, file: "Sources/Demo.swift", line: line, column: 1,
            utf16Column: 1, endLine: line, endUTF16Column: 2,
            rule: "comparison-boundary", before: "<", after: "<=",
            suggestion: nil, suppression: nil, expression: "a < b",
            likelyEquivalent: nil, start: 0, end: 1, schema: nil
        )
    }

    telemetry.selected(6, resumed: 1)

    // 0. Resumed checkpoint timeout (--timeout-as-killed, countedForETA: false, since: nil) must NOT inflate count.
    telemetry.complete(
        Finding(makeCandidate("m0-resumed", line: 5), .killed, "replayed", "Timed out", failedTests: ["timeout"]),
        countedForETA: false
    )
    #expect(lines.last?.contains("timeouts:") == false)

    // 1. Non-timeout killed: should NOT show timeouts tally.
    let start1 = ContinuousClock.now
    telemetry.complete(Finding(makeCandidate("m1", line: 10), .killed, "replayed", nil), since: start1)
    #expect(lines.last?.contains("timeouts:") == false)

    // 2. Direct timeout (throttled within 1s, must still accumulate).
    let start2 = ContinuousClock.now - .seconds(2)
    telemetry.complete(Finding(makeCandidate("m2", line: 20), .timeout, "replayed", "Timed out"), since: start2)

    // 3. Reused alias of timeout must NOT double-count.
    telemetry.complete(Finding(makeCandidate("m2-alias", line: 21), .timeout, "replayed", "Timed out", reusedFrom: "m2"))

    // 4. --audit-ignores + --timeout-as-killed (status == .suppressed, failedTests == ["timeout"]) must accumulate.
    let start3 = ContinuousClock.now - .seconds(4)
    telemetry.complete(
        Finding(makeCandidate("m3-suppressed", line: 25), .suppressed, "replayed", "Timed out", failedTests: ["timeout"]),
        since: start3
    )

    // 5. --timeout-as-killed finding (status == .killed, failedTests == ["timeout"]) on final item (flushes progress).
    let start4 = ContinuousClock.now - .seconds(3)
    telemetry.complete(
        Finding(makeCandidate("m4", line: 30), .killed, "replayed", "Timed out", failedTests: ["timeout"]),
        since: start4
    )

    let finalLine = lines.last ?? ""
    #expect(finalLine.contains("Completed 6/6 killed"))
    #expect(finalLine.contains("(timeouts: 3, 9s)"))

    // 6. Single sub-second timeout exercises both `timeoutCount == 1` (> 0) and `0 < elapsedSeconds < 1`.
    let singleLines = V098LineCollector()
    let singleTelemetry = Telemetry { singleLines.append($0) }
    singleTelemetry.selected(1, resumed: 0)
    singleTelemetry.complete(
        Finding(makeCandidate("m-sub", line: 40), .timeout, "replayed", "Timed out"),
        since: ContinuousClock.now - .milliseconds(400)
    )
    #expect(singleLines.last?.contains("(timeouts: 1, <1s)") == true)
}

// MARK: - Issue 3: Multiple --filter / --skip-filter (PICT 15 rows, config, fingerprint, Xcode, SwiftPM, CLI)

@Test func filterAndSkipConfigAndFingerprintPICTMatrix() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-filter-pict-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    // 1. TOML string vs array for filter and skip_filter, plus [xcode] / [swiftpm] sections.
    let tomlString = """
    filter = "SuiteA"
    skip_filter = "SlowTests"

    [xcode]
    filter = ["AppTests/SuiteA", "AppTests/SuiteB"]
    skip_filter = ["AppTests/HangTests", "AppUITests"]
    """
    let tomlURL = root.appendingPathComponent("tmt.toml")
    try tomlString.write(to: tomlURL, atomically: true, encoding: .utf8)
    let parsedToml = try ProjectConfig.load(from: tomlURL)
    #expect(parsedToml.filters == ["SuiteA"])
    #expect(parsedToml.filter == "SuiteA")
    #expect(parsedToml.skipFilters == ["SlowTests"])

    let xcodeResolved = parsedToml.resolved(forXcode: true)
    #expect(xcodeResolved.filters == ["AppTests/SuiteA", "AppTests/SuiteB"])
    #expect(xcodeResolved.skipFilters == ["AppTests/HangTests", "AppUITests"])

    let swiftpmResolved = parsedToml.resolved(forXcode: false)
    #expect(swiftpmResolved.filters == ["SuiteA"])
    #expect(swiftpmResolved.skipFilters == ["SlowTests"])

    // 2. JSON string & array parsing and invalid empty value rejection.
    let jsonURL = root.appendingPathComponent("tmt.json")
    try """
    {
      "filter": ["AlphaTests", "BetaTests"],
      "skip_filter": "FlakyTests"
    }
    """.write(to: jsonURL, atomically: true, encoding: .utf8)
    let parsedJSON = try ProjectConfig.load(from: jsonURL)
    #expect(parsedJSON.filters == ["AlphaTests", "BetaTests"])
    #expect(parsedJSON.skipFilters == ["FlakyTests"])

    let emptyFilterJSON = root.appendingPathComponent("bad.json")
    try """
    { "skip_filter": [""] }
    """.write(to: emptyFilterJSON, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) {
        _ = try ProjectConfig.load(from: emptyFilterJSON)
    }

    // 3. Configuration.isScoped & backwards-compatible filter property.
    var cfg = Configuration(project: root, swift: v098SwiftDriver())
    #expect(!cfg.isScoped)
    cfg.skipFilters = ["UITests"]
    #expect(cfg.isScoped)
    cfg.skipFilters = []
    cfg.filters = ["SuiteA", "SuiteB"]
    #expect(cfg.isScoped)
    #expect(cfg.filter == "SuiteA")
    cfg.filter = "OnlyOne"
    #expect(cfg.filters == ["OnlyOne"])
    cfg.filter = nil
    #expect(cfg.filters.isEmpty)
    #expect(!cfg.isScoped)

    // 4. Checkpoint fingerprint distinguishes filters & skipFilters while build cache ignores them.
    let pkg = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: pkg.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "let x = 1\n".write(to: pkg.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
    let ws = try Workspace(project: pkg, workspace: pkg)
    defer { try? ws.cleanup() }

    let cNone = Configuration(project: pkg, swift: v098SwiftDriver())
    var cOne = cNone; cOne.filters = ["A"]
    var cTwo = cNone; cTwo.filters = ["A", "B"]
    var cSkip = cNone; cSkip.skipFilters = ["A"]
    var cBoth = cNone; cBoth.filters = ["A", "B"]; cBoth.skipFilters = ["C"]

    let idNone = try Journal.identity(workspace: ws, configuration: cNone, candidates: [], includeTestFilter: true)
    let idOne = try Journal.identity(workspace: ws, configuration: cOne, candidates: [], includeTestFilter: true)
    let idTwo = try Journal.identity(workspace: ws, configuration: cTwo, candidates: [], includeTestFilter: true)
    let idSkip = try Journal.identity(workspace: ws, configuration: cSkip, candidates: [], includeTestFilter: true)
    let idBoth = try Journal.identity(workspace: ws, configuration: cBoth, candidates: [], includeTestFilter: true)
    #expect(Set<String>([idNone, idOne, idTwo, idSkip, idBoth]).count == 5)

    let cacheNone = try Journal.identity(workspace: ws, configuration: cNone, candidates: [], includeTestFilter: false)
    let cacheBoth = try Journal.identity(workspace: ws, configuration: cBoth, candidates: [], includeTestFilter: false)
    #expect(cacheNone == cacheBoth)

    // 5. Embedded NUL bytes in programmatic Configuration.filters do not collide and are rejected by Campaign.run/preview.
    var cNulA = cNone; cNulA.filters = ["a\0b", "c"]
    var cNulB = cNone; cNulB.filters = ["a", "b\0c"]
    let idNulA = try Journal.identity(workspace: ws, configuration: cNulA, candidates: [], includeTestFilter: true)
    let idNulB = try Journal.identity(workspace: ws, configuration: cNulB, candidates: [], includeTestFilter: true)
    #expect(idNulA != idNulB)

    do {
        _ = try Campaign.run(cNulA)
        Issue.record("Expected NUL filter rejection")
    } catch {
        #expect(String(describing: error).contains("NUL"))
    }
    var cNulSkip = cNone; cNulSkip.skipFilters = ["testSlow\0Suffix"]
    do {
        _ = try Campaign.run(cNulSkip)
        Issue.record("Expected NUL skipFilter rejection")
    } catch {
        #expect(String(describing: error).contains("NUL"))
    }
    var cEmptyFilter = cNone; cEmptyFilter.filters = [""]
    do {
        _ = try Campaign.preview(cEmptyFilter)
        Issue.record("Expected empty filter rejection")
    } catch {
        #expect(String(describing: error).contains("cannot be empty"))
    }
    var cEmptySkip = cNone; cEmptySkip.skipFilters = [""]
    do {
        _ = try Campaign.preview(cEmptySkip)
        Issue.record("Expected empty skipFilter rejection")
    } catch {
        #expect(String(describing: error).contains("cannot be empty"))
    }
}

@Test func xcodeMultipleFiltersAndSkipFiltersEndToEndAndGuidance() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-xcode-multi-filter-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("App", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    func check(_ n: Int) -> Bool {
        n >= 10
    }
    """.write(to: project.appendingPathComponent("Sources/Rules.swift"), atomically: true, encoding: .utf8)

    let recordedArgs = root.appendingPathComponent("args.log")
    let enumFailFlag = root.appendingPathComponent("enum-fail")
    let mockXcrun = root.appendingPathComponent("mock-xcrun")
    let script = """
    #!/bin/sh
    set -eu
    if [ "$1" = "xcodebuild" ] && [ "${2:-}" = "-version" ]; then
      echo "Xcode 26.2"
      exit 0
    fi
    if [ "$1" = "xcodebuild" ] && [ "${2:-}" = "-showsdks" ]; then
      echo "macOS 26.2 -sdk macosx26.2"
      exit 0
    fi
    if [ "$1" = "--find" ] && [ "${2:-}" = "xcodebuild" ]; then
      echo "/Applications/Xcode.app/Contents/Developer/usr/bin/xcodebuild"
      exit 0
    fi
    if [ "$1" = "xcresulttool" ]; then
      sub="$4"
      bundle=""
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "--path" ]; then bundle="$2"; shift; fi
        shift
      done
      if [ "$sub" = "summary" ]; then cat "$bundle/summary.json"; exit 0; fi
      if [ "$sub" = "tests" ]; then cat "$bundle/tests.json"; exit 0; fi
      exit 1
    fi
    shift # xcodebuild
    action="$1"
    shift
    derived=""
    bundle=""
    enumerate=0
    only_list=""
    skip_list=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -derivedDataPath) derived="$2"; shift ;;
        -resultBundlePath) bundle="$2"; shift ;;
        -only-testing:*) only_list="${only_list}${1}|" ;;
        -skip-testing:*) skip_list="${skip_list}${1}|" ;;
        -enumerate-tests) enumerate=1 ;;
      esac
      shift
    done
    if [ "$action" = "build-for-testing" ]; then
      mkdir -p "$derived/Build/Intermediates.noindex"
      printf '%s\\n' "$PWD/Sources/Rules.swift" > "$derived/Build/Intermediates.noindex/App.SwiftFileList"
      if grep -q 'n >= 10' "$PWD/Sources/Rules.swift"; then
        echo "pass" > "$derived/state"
      else
        echo "fail" > "$derived/state"
      fi
      exit 0
    fi
    if [ "$action" = "test-without-building" ]; then
      if [ "$enumerate" = "1" ]; then
        if [ -e "\(enumFailFlag.path)" ]; then
          echo "enumeration broken" >&2
          exit 65
        fi
        printf '%s\\n' '{"values":[{"tests":[{"identifier":"AppTests/SuiteA/testA()"},{"identifier":"AppTests/SuiteB/testB()"},{"identifier":"AppTests/HangTests/testHang()"}]}]}'
        exit 0
      fi
      printf 'ONLY=%s SKIP=%s\\n' "$only_list" "$skip_list" >> "\(recordedArgs.path)"
      mkdir -p "$bundle"
      if [ "$skip_list" = "-skip-testing:AppTests|" ]; then
        printf '%s\\n' '{"passedTests":0,"failedTests":0,"skippedTests":0,"testFailures":[]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[]}' > "$bundle/tests.json"
        exit 0
      fi
      if [ "$(cat "$derived/state")" = "pass" ]; then
        printf '%s\\n' '{"passedTests":2,"failedTests":0,"skippedTests":0,"testFailures":[]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"AppTests/SuiteA/testA()","result":"Passed"},{"nodeType":"Test Case","nodeIdentifier":"AppTests/SuiteB/testB()","result":"Passed"}]}' > "$bundle/tests.json"
        exit 0
      else
        printf '%s\\n' '{"passedTests":1,"failedTests":1,"skippedTests":0,"testFailures":[{"testIdentifierString":"AppTests/SuiteA/testA()"}]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"AppTests/SuiteA/testA()","result":"Failed"},{"nodeType":"Test Case","nodeIdentifier":"AppTests/SuiteB/testB()","result":"Passed"}]}' > "$bundle/tests.json"
        exit 1
      fi
    fi
    exit 1
    """
    try script.write(to: mockXcrun, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockXcrun.path)

    var config = Configuration(project: project, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "App.xcodeproj", scheme: "App", destination: "platform=macOS")
    config.sourceOnly = true
    config.jobs = 1
    config.rules = ["comparison-boundary"]
    // Overlapping include + skip (AppTests includes HangTests, which must be excluded before invoking xcodebuild).
    config.filters = ["AppTests"]
    config.skipFilters = ["AppTests/HangTests", "AppUITests"]
    config.xcrun = mockXcrun.path

    let report = try Campaign.run(config)
    #expect(report.counts == ["killed": 1])

    let argsLog = try String(contentsOf: recordedArgs, encoding: .utf8)
    let argLines = argsLog.split(whereSeparator: \.isNewline)
    #expect(!argLines.isEmpty)
    #expect(argLines.allSatisfy { $0.contains("ONLY=-only-testing:AppTests/SuiteA/testA()|-only-testing:AppTests/SuiteB/testB()|") })
    #expect(argLines.allSatisfy { !$0.contains("HangTests") && $0.hasSuffix("SKIP=") })

    // Multiple --filter without --skip-filter passes multiple -only-testing: directly.
    try "".write(to: recordedArgs, atomically: true, encoding: .utf8)
    var onlyMulti = config
    onlyMulti.filters = ["AppTests/SuiteA", "AppTests/SuiteB"]
    onlyMulti.skipFilters = []
    let onlyMultiReport = try Campaign.run(onlyMulti)
    #expect(onlyMultiReport.counts == ["killed": 1])
    let onlyArgsLog = try String(contentsOf: recordedArgs, encoding: .utf8)
    #expect(onlyArgsLog.contains("ONLY=-only-testing:AppTests/SuiteA|-only-testing:AppTests/SuiteB|"))

    // Multiple --skip-filter without --filter passes multiple -skip-testing: directly.
    try "".write(to: recordedArgs, atomically: true, encoding: .utf8)
    var skipMulti = config
    skipMulti.filters = []
    skipMulti.skipFilters = ["AppTests/HangTests", "AppUITests"]
    let skipMultiReport = try Campaign.run(skipMulti)
    #expect(skipMultiReport.counts == ["killed": 1])
    let skipArgsLog = try String(contentsOf: recordedArgs, encoding: .utf8)
    #expect(skipArgsLog.contains("SKIP=-skip-testing:AppTests/HangTests|-skip-testing:AppUITests|"))

    // Unit-check TestFilter.resolveXcodeFilters & parseEnumeratedTestsDetailed edge cases.
    let resolved = TestFilter.resolveXcodeFilters(
        filters: ["AppTests"],
        skipFilters: ["AppTests/HangTests"],
        enumerated: ["AppTests/SuiteA/testA()", "AppTests/HangTests/testHang()", "AppUITests/UI/testUI"]
    )
    #expect(resolved == ["AppTests/SuiteA/testA()"])

    // Parent suite identifier must not survive when a child test is skipped.
    let leafResolved = TestFilter.resolveXcodeFilters(
        filters: ["AppTests"],
        skipFilters: ["AppTests/Suite/testSlow()"],
        enumerated: ["AppTests/Suite", "AppTests/Suite/testFast()", "AppTests/Suite/testSlow()"]
    )
    #expect(leafResolved == ["AppTests/Suite/testFast()"])

    // Reversed braces `} {` and non-empty `errors` array must return errorDetail without crashing.
    let reversedBraces = XcodeFilterGuidance.parseEnumeratedTestsDetailed("} {")
    #expect(reversedBraces.tests.isEmpty)
    #expect(reversedBraces.errorDetail != nil)

    let withErrors = XcodeFilterGuidance.parseEnumeratedTestsDetailed(
        #"{"errors":["Failed to load bundle"],"values":[{"tests":[{"identifier":"AppTests/SuiteA/testA()"}]}]}"#
    )
    #expect(withErrors.tests.isEmpty)
    #expect(withErrors.errorDetail?.contains("error") == true)

    let nestedWithParent = XcodeFilterGuidance.parseEnumeratedTestsDetailed(
        #"{"values":[{"identifier":"AppTests/Suite","children":[{"identifier":"AppTests/Suite/testFast()"},{"identifier":"AppTests/Suite/testSlow()"}]}]}"#
    )
    #expect(nestedWithParent.errorDetail == nil)
    #expect(nestedWithParent.tests == ["AppTests/Suite/testFast()", "AppTests/Suite/testSlow()"])

    // Enumeration failure when combining --filter and --skip-filter must fail closed without launching tests.
    try "1".write(to: enumFailFlag, atomically: true, encoding: .utf8)
    try "".write(to: recordedArgs, atomically: true, encoding: .utf8)
    do {
        _ = try Campaign.run(config)
        Issue.record("Expected fail-closed error when enumeration fails for --filter + --skip-filter")
    } catch {
        let desc = String(describing: error)
        #expect(desc.contains("Could not enumerate Xcode tests"))
        let launched = try String(contentsOf: recordedArgs, encoding: .utf8)
        #expect(launched.isEmpty, "Tests must not be launched when enumeration fails")
    }
    try? fm.removeItem(at: enumFailFlag)

    // Skip-only excluding all tests surfaces actionable guidance.
    var skipAll = config
    skipAll.filters = []
    skipAll.skipFilters = ["AppTests"]
    do {
        _ = try Campaign.run(skipAll)
        Issue.record("Expected baseline failure when skip-filter excludes all tests")
    } catch {
        let desc = String(describing: error)
        #expect(desc.contains("Skip filter 'AppTests' excluded all tests."))
        #expect(desc.contains("Available test identifiers:"))
    }

    // Unit-check XcodeFilterGuidance for multiple filters + skipFilters.
    let multiMsg = XcodeFilterGuidance.message(
        filters: ["AppTests/SuiteA/testA", "AppTests/SuiteB"],
        skipFilters: ["AppTests/HangTests"],
        availableTests: ["AppTests/SuiteA/testA()", "AppTests/SuiteB/testB()"]
    )
    #expect(multiMsg.contains("Filters 'AppTests/SuiteA/testA', 'AppTests/SuiteB' (excluding 'AppTests/HangTests') matched 0 tests."))
    #expect(multiMsg.contains("AppTests/SuiteA/testA()"))
}

@Test func swiftPMMultipleFiltersAndSkipFiltersWorkEndToEndAndCLIOptions() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-spm-multi-filter-\(UUID().uuidString)", isDirectory: true)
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

    try """
    public func isAdult(_ age: Int) -> Bool {
        age >= 18
    }
    """.write(to: root.appendingPathComponent("Sources/Demo/Demo.swift"), atomically: true, encoding: .utf8)

    try """
    import XCTest
    @testable import Demo

    final class AlphaTests: XCTestCase {
        func testBoundary() {
            XCTAssertTrue(isAdult(18))
            XCTAssertFalse(isAdult(17))
        }
        func testSkipMe() {
            XCTFail("Should have been skipped via --skip-filter")
        }
        func testAlsoSkip() {
            XCTFail("Should also have been skipped via second --skip-filter")
        }
    }

    final class BetaTests: XCTestCase {
        func testOther() {
            XCTAssertTrue(isAdult(30))
        }
    }

    final class GammaTests: XCTestCase {
        func testNeverSelected() {
            XCTFail("Should not be selected by --filter")
        }
    }
    """.write(to: root.appendingPathComponent("Tests/DemoTests/DemoTests.swift"), atomically: true, encoding: .utf8)

    var config = Configuration(project: root, swift: v098SwiftDriver())
    config.rules = ["comparison-boundary"]
    config.filters = ["AlphaTests", "BetaTests"]
    config.skipFilters = ["testSkipMe", "testAlsoSkip"]

    // DirectSwiftTests must stay disabled when filters/skipFilters are set, and only Alpha/Beta minus testSkipMe run.
    let report = try Campaign.run(config)
    #expect(report.counts == ["killed": 1])
    #expect(report.stats.directReplays == 0)

    // CLI help and typo suggestion check.
    if let bin = v098LocateBuiltCLIBinary() {
        let help = try ProcessRunner().run(bin.path, ["--help"], at: root, timeout: 15)
        #expect(help.success)
        #expect(help.output.contains("--skip-filter"))

        let typo = try ProcessRunner().run(bin.path, ["list", root.path, "--skip-flter", "A"], at: root, timeout: 15)
        #expect(typo.code == 1)
        #expect(typo.output.contains("--skip-filter"))
    }
}
