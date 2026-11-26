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
