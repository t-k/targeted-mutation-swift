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

@Test func thresholdDistinguishingInputsAreExact() throws {
    let cases = try Scanner.scan(file: "F.swift", source: "func eligible(_ x: Int) -> Bool { return x >= 18 }", full: false)
    let boundary = try #require(cases.first { $0.rule == "comparison-boundary" })
    let left = try #require(cases.first { $0.after == "17" })
    let right = try #require(cases.first { $0.after == "19" })
    #expect(Observation.distinguishingBucket(for: boundary) == "equal")
    #expect(Observation.distinguishingBucket(for: left) == "left")
    #expect(Observation.distinguishingBucket(for: right) == "equal")
}
