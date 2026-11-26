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
