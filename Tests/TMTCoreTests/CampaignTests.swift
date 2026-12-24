import Foundation
import Testing
@testable import TMTCore

@Test func sharedProofRejectsMissingActivationAndChangedInventory() {
    let ok = TestResult(state: .passed, inventory: ["a"], failedTests: [], detail: "")
    let changed = TestResult(state: .passed, inventory: ["b"], failedTests: [], detail: "")
    #expect(Assessment.shared(ok, baseline: ["a"], activated: false, reached: true) == nil)
    #expect(Assessment.shared(changed, baseline: ["a"], activated: true, reached: true) == .unstable)
    #expect(Assessment.shared(ok, baseline: ["a"], activated: false, reached: false) == .unreached)
    #expect(Assessment.shared(ok, baseline: ["a"], activated: true, reached: true) == .survivor)
}

@Test func routesSatisfyGeneratedPICTCombinations() throws {
    let rows = """
    shared ready passed active
    shared ready passed absent
    source rejected passed absent
    xcode ready failed active
    shared rejected unconfirmed active
    shared infrastructure failed absent
    shared infrastructure timedOut active
    source ready timedOut absent
    xcode infrastructure passed absent
    source infrastructure unconfirmed absent
    xcode rejected timedOut active
    source ready unconfirmed active
    xcode rejected unconfirmed absent
    source rejected failed absent
    """
    let states: [String: TestState] = [.init("passed"): .passed, "failed": .failed,
                                        "timedOut": .timedOut, "unconfirmed": .unconfirmed]
    for row in rows.split(separator: "\n") {
        let factors = row.split(separator: " ").map(String.init)
        let state = try #require(states[factors[2]])
        let result = TestResult(state: state, inventory: ["case"], failedTests: state == .failed ? ["case"] : [], detail: "")
        let verdict: Verdict?
        if factors[1] == "rejected" { verdict = BuildClassifier.verdict(CommandResult(code: 1, signal: 0, timedOut: false, output: "/A.swift:1:1: error: invalid"), file: "A.swift") }
        else if factors[1] == "infrastructure" { verdict = BuildClassifier.verdict(CommandResult(code: 1, signal: 0, timedOut: false, output: "error: could not resolve package"), file: "A.swift") }
        else if factors[0] == "shared" { verdict = Assessment.shared(result, baseline: ["case"], activated: factors[3] == "active", reached: true) }
        else { verdict = Assessment.source(result, baseline: ["case"]) }
        switch (factors[1], factors[2], factors[0], factors[3]) {
        case ("rejected", _, _, _): #expect(verdict == .nonViable)
        case ("infrastructure", _, _, _): #expect(verdict == .buildError)
        case ("ready", "passed", "shared", "active"): #expect(verdict == .survivor)
        case ("ready", "passed", "shared", "absent"): #expect(verdict == nil)
        case ("ready", "failed", "xcode", "active"): #expect(verdict == .killed)
        case ("ready", "timedOut", _, _): #expect(verdict == .timeout)
        default: #expect(verdict == .error)
        }
    }
}

@Test func sourceAndSharedVerdictsRequireEvidenceFromSelectedTests() {
    let baseline = ["swift-testing:edges()", "swift-testing:defaults()"]
    let foreign = ["swift-testing:unselected()"]
    let mixed = [baseline[0], foreign[0]]
    let cases: [(shared: Bool, state: TestState, names: [String], active: Bool, expected: Verdict?)] = [
        (false, .passed, foreign, true, .unstable),
        (false, .failed, [], true, .error),
        (false, .failed, mixed, true, .error),
        (true, .failed, baseline, false, nil),
        (true, .failed, baseline, true, .killed),
        (true, .passed, mixed, false, .unstable),
        (true, .failed, foreign, false, nil),
        (true, .passed, baseline, false, nil),
        (false, .passed, baseline, true, .survivor),
        (true, .passed, [], false, .unstable)
    ]

    for scenario in cases {
        let failed = scenario.state == .failed
        let result = TestResult(state: scenario.state, inventory: scenario.names,
                                failedTests: failed ? scenario.names : [], detail: "")
        let verdict: Verdict?
        if scenario.shared {
            verdict = Assessment.shared(result, baseline: baseline, activated: scenario.active, reached: true)
        } else {
            verdict = Assessment.source(result, baseline: baseline)
        }
        #expect(verdict == scenario.expected,
                Comment(rawValue: "\(scenario.state), shared=\(scenario.shared), active=\(scenario.active), names=\(scenario.names)"))
    }
    let partialFailure = TestResult(state: .failed, inventory: [baseline[0]], failedTests: [baseline[0]], detail: "")
    #expect(Assessment.source(partialFailure, baseline: baseline) == .error)
    let nonViable = TestResult(state: .nonViable, inventory: [], failedTests: [], detail: "")
    #expect(Assessment.source(nonViable, baseline: baseline) == .nonViable)
}

@Test func thresholdDistinguishingInputsAreExact() throws {
    let expectations = [
        ("<", "left", "equal"),
        ("<=", "equal", "right"),
        (">", "equal", "right"),
        (">=", "left", "equal")
    ]
    for (symbol, lower, upper) in expectations {
        let candidates = try Scanner.scan(file: "F.swift",
            source: "func eligible(_ x: Int) -> Bool { return x \(symbol) 18 }", full: false)
        let boundary = try #require(candidates.first { $0.rule == "comparison-boundary" })
        let left = try #require(candidates.first { $0.rule == "integer-threshold" && $0.after == "17" })
        let right = try #require(candidates.first { $0.rule == "integer-threshold" && $0.after == "19" })
        #expect(Observation.distinguishingBucket(for: boundary) == "equal")
        #expect(Observation.distinguishingBucket(for: left) == lower)
        #expect(Observation.distinguishingBucket(for: right) == upper)
    }
}

@Test func identicalEditsReuseOneRunAndKeepBothIdentities() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-identical-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = root.appendingPathComponent("Fixture")
    let sources = project.appendingPathComponent("Sources/Fixture")
    try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
    let source = sources.appendingPathComponent("Value.swift")
    try "public func value() -> Bool { return true }\n".write(to: source, atomically: true, encoding: .utf8)
    let driver = root.appendingPathComponent("swift")
    let script = """
    #!/bin/sh
    case "$1" in
      package) printf '%s\\n' '{"targets":[{"path":"Sources/Fixture","sources":["Value.swift"],"type":"library"}]}' ;;
      build) exit 0 ;;
      test)
        printf '%s\\n' 'Test Case '\\''-[FixtureTests testValue]'\\'' passed (0.001 seconds).' \\
          "Test Suite 'All tests' passed at 2026-11-26." 'Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds' ;;
    esac
    """
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: project, swift: driver.path)
    config.full = true
    config.sourceOnly = true
    config.jobs = 1
    let candidates = try Campaign.preview(config)
    #expect(Set(candidates.map(\.rule)) == ["boolean-literal", "return-value"])
    config.baselineIDs = Set(candidates.filter { $0.rule == "boolean-literal" }.map(\.id))
    let result = try Campaign.run(config)
    #expect(result.stats.sourceRuns == 1)
    #expect(result.stats.reusedEdits == 1)
    #expect(result.findings.filter { $0.reusedFrom != nil }.count == 1)
    #expect(Set(result.findings.map(\.candidate.id)) == Set(candidates.map(\.id)))
    #expect(result.counts == ["source-survivor": 1, "suppressed": 1])
    #expect(try String(contentsOf: source, encoding: .utf8).contains("return true"))
}

@Test func observationEvaluatesFullTargetedRulesAndGuardsNonIntAndPurity() throws {
    let fm = FileManager.default
    func makeTrace(_ events: [String], nearest: [String: String] = [:]) throws -> (URL, Observations) {
        let dir = fm.temporaryDirectory.appendingPathComponent("tmt-obs-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        for event in events {
            fm.createFile(atPath: dir.appendingPathComponent(event).path, contents: nil)
        }
        for (site, payload) in nearest {
            try payload.write(to: dir.appendingPathComponent("m-\(site)"), atomically: true, encoding: .utf8)
        }
        return (dir, Observations(path: dir))
    }

    // 1. comparison-operator: x > 50 -> x != 50 differs only on LT (below/left)
    let cmpCandidates = try Scanner.scan(file: "A.swift", source: "func f(_ x: Int) -> Bool { return x > 50 }", full: true)
    let gtToNe = try #require(cmpCandidates.first { $0.rule == "comparison-operator" && $0.after == "!=" })
    let gtToEq = try #require(cmpCandidates.first { $0.rule == "comparison-operator" && $0.after == "==" })
    let (t1, obs1) = try makeTrace(["r-s", "i-s-equal", "i-s-above"], nearest: ["s": "|1|60"])
    defer { try? fm.removeItem(at: t1) }
    if case .inputGap = Observation.evaluate(candidate: gtToNe, siteKey: "s", observations: obs1, assumeStandardIntegerOperators: true) {}
    else { Issue.record("Expected inputGap for > -> != when only equal/above observed") }
    #expect(Observation.evaluate(candidate: gtToEq, siteKey: "s", observations: obs1, assumeStandardIntegerOperators: true) == .distinguished)
    #expect(Observation.evaluate(candidate: gtToNe, siteKey: "s", observations: obs1, assumeStandardIntegerOperators: false) == .uncertified)

    // Non-Int mixed observation must disqualify integer certification
    let (tNonInt, obsNonInt) = try makeTrace(["r-s", "i-s-above", "i-s-non-int"])
    defer { try? fm.removeItem(at: tNonInt) }
    #expect(Observation.evaluate(candidate: gtToNe, siteKey: "s", observations: obsNonInt, assumeStandardIntegerOperators: true) == .uncertified)

    // 2. integer-literal interval: x > 50 -> x > 0 differs on (0, 50]; if nearest below is -5 and no equal, inputGap
    let litZero = try #require(cmpCandidates.first { $0.rule == "integer-literal" && $0.after == "0" })
    let (t2, obs2) = try makeTrace(["r-s", "i-s-below", "i-s-above"], nearest: ["s": "-5|0|60"])
    defer { try? fm.removeItem(at: t2) }
    if case .inputGap = Observation.evaluate(candidate: litZero, siteKey: "s", observations: obs2, assumeStandardIntegerOperators: true) {}
    else { Issue.record("Expected inputGap for x > 50 -> x > 0 when observed values are -5 and 60") }
    let (t2b, obs2b) = try makeTrace(["r-s", "i-s-below", "i-s-above"], nearest: ["s": "25|0|60"])
    defer { try? fm.removeItem(at: t2b) }
    #expect(Observation.evaluate(candidate: litZero, siteKey: "s", observations: obs2b, assumeStandardIntegerOperators: true) == .distinguished)

    // Multi-process nearest files (m-s-<pid>) must merge across processes rather than overwriting
    let (tMulti, obsMulti) = try makeTrace(["r-s", "i-s-below", "i-s-above"], nearest: ["s-101": "25|0|", "s-102": "-5|0|60"])
    defer { try? fm.removeItem(at: tMulti) }
    #expect(Observation.evaluate(candidate: litZero, siteKey: "s", observations: obsMulti, assumeStandardIntegerOperators: true) == .distinguished)

    // 3. Logical short-circuit truth table: a && b
    let logCandidates = try Scanner.scan(file: "L.swift", source: "func f(_ a: Bool, _ b: Bool) -> Bool { return a && b }", full: true)
    let andToOr = try #require(logCandidates.first { $0.rule == "logical-operator" && $0.after == "||" })
    let keepLeft = try #require(logCandidates.first { $0.rule == "logical-operand" && $0.after == "(a)" })
    let keepRight = try #require(logCandidates.first { $0.rule == "logical-operand" && $0.after == "(b)" })
    let (t3, obs3) = try makeTrace(["r-s", "v-s-1", "l-s-11"])
    defer { try? fm.removeItem(at: t3) }
    if case .inputGap = Observation.evaluate(candidate: andToOr, siteKey: "s", observations: obs3, assumeStandardIntegerOperators: false) {}
    else { Issue.record("Expected inputGap for && -> || when only (T,T) observed") }
    if case .inputGap = Observation.evaluate(candidate: keepLeft, siteKey: "s", observations: obs3, assumeStandardIntegerOperators: false) {}
    else { Issue.record("Expected inputGap for a && b -> (a) when only (T,T) observed") }
    if case .inputGap = Observation.evaluate(candidate: keepRight, siteKey: "s", observations: obs3, assumeStandardIntegerOperators: false) {}
    else { Issue.record("Expected inputGap for a && b -> (b) when only (T,T) observed") }

    // 4. Semantic canonical equivalence
    let eqCandidates = try Scanner.scan(file: "E.swift", source: "func f(_ x: Int) -> Bool { if x >= 18 { return true }; return false }", full: true)
    let boundary = try #require(eqCandidates.first { $0.rule == "comparison-boundary" && $0.after == ">" })
    let raised = try #require(eqCandidates.first { $0.rule == "integer-threshold" && $0.after == "19" })
    let cmpNeg = try #require(eqCandidates.first { $0.rule == "comparison-negation" && $0.after == "<" })
    let condNeg = try #require(eqCandidates.first { $0.rule == "condition-negation" })
    #expect(Observation.canonicalComparison(for: boundary, siteKey: "s") == Observation.canonicalComparison(for: raised, siteKey: "s"))
    #expect(Observation.canonicalComparison(for: cmpNeg, siteKey: "s") == Observation.canonicalComparison(for: condNeg, siteKey: "s"))
}

@Test func fullTargetedObservationMatchesIsolatedSourceAuditAndReusesSemanticEquivalents() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-full-targeted-\(UUID())", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "FullTargetedFixture",
        targets: [
            .target(name: "FullTargetedFixture"),
            .testTarget(name: "FullTargetedFixtureTests", dependencies: ["FullTargetedFixture"])
        ]
    )
    """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    let sources = root.appendingPathComponent("Sources/FullTargetedFixture")
    let tests = root.appendingPathComponent("Tests/FullTargetedFixtureTests")
    try fm.createDirectory(at: sources, withIntermediateDirectories: true)
    try fm.createDirectory(at: tests, withIntermediateDirectories: true)

    try """
    public func highPriority(_ score: Int) -> Bool {
        return score > 50
    }

    public func gate(_ value: Int, _ enabled: Bool) -> Int {
        if value >= 10 {
            if enabled {
                return 1
            }
        }
        return 0
    }

    public func both(_ a: Bool, _ b: Bool) -> Bool {
        return a && b
    }

    public func pick(_ flag: Bool) -> Int {
        return flag ? 10 : 20
    }

    public func fallback(_ opt: Int?) -> Int {
        return opt ?? 42
    }

    public func zeroSum(_ a: Int, _ b: Int) -> Int {
        return a + b
    }

    public func genericGreater<T: Comparable>(_ a: T, _ b: T) -> Bool {
        return a > b
    }
    """.write(to: sources.appendingPathComponent("Lib.swift"), atomically: true, encoding: .utf8)

    try """
    import XCTest
    @testable import FullTargetedFixture

    final class LibTests: XCTestCase {
        func testSuite() {
            // highPriority: only observes 50 (equal) and 60 (above), never < 50
            XCTAssertFalse(highPriority(50))
            XCTAssertTrue(highPriority(60))
            // gate: value always 20 (>= 10 true), enabled always true
            XCTAssertEqual(gate(20, true), 1)
            // both: only observes (true, true)
            XCTAssertTrue(both(true, true))
            // pick: flag always true
            XCTAssertEqual(pick(true), 10)
            // fallback: opt always nil
            XCTAssertEqual(fallback(nil), 42)
            // zeroSum: always returns 0
            XCTAssertEqual(zeroSum(0, 0), 0)
            // genericGreater: Int call only sees 2 > 1 (above), Double call sees 0.5 > 1.0 (below)
            XCTAssertTrue(genericGreater(2, 1))
            XCTAssertFalse(genericGreater(0.5, 1.0))
        }
    }
    """.write(to: tests.appendingPathComponent("LibTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif

    // Select a targeted subset of candidates across all newly supported rules and run with --audit
    var previewConfig = Configuration(project: root, swift: swift)
    previewConfig.full = true
    let all = try Campaign.preview(previewConfig)

    let gtToNe = try #require(all.first { $0.line == 2 && $0.rule == "comparison-operator" && $0.after == "!=" })
    let gtToEq = try #require(all.first { $0.line == 2 && $0.rule == "comparison-operator" && $0.after == "==" })
    let condTrue = try #require(all.first { $0.line == 6 && $0.rule == "condition-constant" && $0.after == "true" })
    let condFalse = try #require(all.first { $0.line == 6 && $0.rule == "condition-constant" && $0.after == "false" })
    let boolCondTrue = try #require(all.first { $0.line == 7 && $0.rule == "condition-constant" && $0.after == "true" })
    let andToOr = try #require(all.first { $0.line == 15 && $0.rule == "logical-operator" && $0.after == "||" })
    let ternaryThen = try #require(all.first { $0.line == 19 && $0.rule == "ternary-branch" && $0.after == "(10)" })
    let ternaryElse = try #require(all.first { $0.line == 19 && $0.rule == "ternary-branch" && $0.after == "(20)" })
    let fallbackOnly = try #require(all.first { $0.line == 23 && $0.rule == "null-fallback" && $0.after == "(42)" })
    let zeroRet = try #require(all.first { $0.line == 27 && $0.rule == "return-value" && $0.after == "0" })
    let genericGtToNe = try #require(all.first { $0.line == 31 && $0.rule == "comparison-operator" && $0.after == "!=" })

    var auditConfig = Configuration(project: root, swift: swift)
    auditConfig.full = true
    auditConfig.deterministic = true
    auditConfig.assumeStandardIntegerOperators = true
    auditConfig.audit = true
    auditConfig.jobs = 2
    auditConfig.selectedIDs = Set([
        gtToNe.id, gtToEq.id, condTrue.id, condFalse.id, boolCondTrue.id,
        andToOr.id, ternaryThen.id, ternaryElse.id, fallbackOnly.id, zeroRet.id, genericGtToNe.id
    ])

    let auditReport = try Campaign.run(auditConfig)
    let byID = Dictionary(uniqueKeysWithValues: auditReport.findings.map { ($0.candidate.id, $0) })

    // Zero audit disagreements across all 11 newly targeted candidates
    #expect(auditReport.findings.allSatisfy { $0.status != .auditDisagreement },
            "\(auditReport.findings.filter { $0.status == .auditDisagreement }.map { "\($0.candidate.line) \($0.candidate.after): \($0.detail ?? "")" })")

    // The audit replays every edit in the shared binary too, also the input gaps that the observations would settle
    let inputGaps = [gtToNe.id, condTrue.id, boolCondTrue.id, andToOr.id, ternaryThen.id, fallbackOnly.id, zeroRet.id]
    // genericGtToNe must NOT be falsely skipped due to the Double call
    let distinguished = [gtToEq.id, condFalse.id, ternaryElse.id, genericGtToNe.id]
    for (ids, status) in [(inputGaps, Verdict.inputGap), (distinguished, .killed)] {
        for id in ids {
            let finding = try #require(byID[id])
            #expect(finding.status == status)
            #expect(finding.evidence == "replayed+source-audit")
        }
    }
    #expect(auditReport.stats.mutationReplays == 11)

    // Without the audit the observations settle the same input gaps, and only the other 4 candidates replay
    var observedConfig = auditConfig
    observedConfig.audit = false
    let observedReport = try Campaign.run(observedConfig)
    let observedByID = Dictionary(uniqueKeysWithValues: observedReport.findings.map { ($0.candidate.id, $0) })
    for (ids, status, evidence) in [(inputGaps, Verdict.inputGap, "observed"), (distinguished, .killed, "replayed")] {
        for id in ids {
            let finding = try #require(observedByID[id])
            #expect(finding.status == status)
            #expect(finding.evidence == evidence)
        }
    }
    #expect(observedReport.stats.mutationReplays == 4)

    // Verify semantic equivalence reuse in non-audit mode: score > 50 -> >= 50 and > 49 share 1 replay
    let gtToGe = try #require(all.first { $0.line == 2 && $0.rule == "comparison-boundary" && $0.after == ">=" })
    let gt49 = try #require(all.first { $0.line == 2 && $0.rule == "integer-threshold" && $0.after == "49" })
    var reuseConfig = Configuration(project: root, swift: swift)
    reuseConfig.full = true
    reuseConfig.deterministic = true
    reuseConfig.assumeStandardIntegerOperators = true
    reuseConfig.audit = false
    reuseConfig.jobs = 1
    reuseConfig.selectedIDs = Set([gtToGe.id, gt49.id])
    let reuseReport = try Campaign.run(reuseConfig)
    #expect(reuseReport.stats.mutationReplays == 1)
    #expect(reuseReport.stats.reusedEdits == 1)
    #expect(reuseReport.findings.allSatisfy { $0.status == .killed })
    #expect(reuseReport.findings.count { $0.reusedFrom != nil } == 1)
}
