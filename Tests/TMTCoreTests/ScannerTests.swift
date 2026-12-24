import Foundation
import Testing
@testable import TMTCore

@Test func comparisonLocationsAreUTF8AndIDsSurviveLineMoves() throws {
    let source = """
    func eligible(_ age: Int) -> Bool { /* 🚀 */ return age >= 18 }
    """
    let one = try Scanner.scan(file: "Sources/Feature.swift", source: source, full: false)
    let moved = try Scanner.scan(file: "Sources/Feature.swift", source: "\n\n" + source, full: false)
    let boundary = try #require(one.first { $0.rule == "comparison-boundary" })
    #expect(boundary.before == ">=")
    #expect(boundary.after == ">")
    #expect(boundary.id == moved.first { $0.rule == "comparison-boundary" }?.id)
    #expect(boundary.column == 59)
    #expect(try boundary.applying(to: source) == source.replacingOccurrences(of: ">=", with: ">"))
    #expect(boundary.suggestion?.contains("eligible(18)") == true)
}

@Test func overlappingComparisonsSwitchAndConditionalSyntaxIsSourceOnly() throws {
    let source = """
    func f(_ x: Int) -> Bool { return x < 4 || x >= 6 }
    #if DEBUG
    func g(_ x: Int) -> Bool { return x >= 4 }
    #endif
    """
    let items = try Scanner.scan(file: "A.swift", source: source, full: true)
    #expect(items.contains { $0.rule == "logical-operator" })
    #expect(items.filter { $0.rule == "comparison-boundary" }.count == 3)
    #expect(items.filter { $0.line >= 2 }.allSatisfy { $0.schema == nil && $0.schemaIneligibleReason == "if-config" })
    let inner = items.filter { $0.line == 1 && $0.rule.hasPrefix("comparison-") && $0.rule != "comparison-constant" }
    #expect(!inner.isEmpty && inner.allSatisfy { $0.schema?.resolvedKind == .ordering })
    #expect(items.filter { $0.line == 1 && $0.rule.hasPrefix("logical-") }.allSatisfy { $0.schema?.resolvedKind == .shortCircuit })
    #expect(items.filter { $0.line == 1 && $0.rule == "integer-literal" }.allSatisfy { $0.schema?.resolvedKind == .expression })
}

@Test func ignoresCommentsStringsAndDirectives() throws {
    let source = """
    func f(_ x: Int) -> Bool {
        let url = "https://example.com/?x=>=3"
        // tmt:ignore Intentional clamp
        let yes = x >= 0
        return x <= 10 // tmt:ignore Platform limit
    }
    """
    let items = try Scanner.scan(file: "A.swift", source: source, full: false)
    #expect(items.count == 8)
    #expect(items.count { $0.suppression == "Intentional clamp" } == 4)
    #expect(items.count { $0.suppression == "Platform limit" } == 4)
}

@Test func checkedEditRejectsWrongSnapshot() throws {
    let items = try Scanner.scan(file: "A.swift", source: "func f(_ n: Int) -> Bool { n >= 2 }", full: false)
    let item = try #require(items.first)
    #expect(throws: TMTError.self) { try item.applying(to: "func f(_ n: Int) -> Bool { n != 2 }") }
}

@Test func baselineIdentityCannotMoveToANewFunctionWithTheSameComparison() throws {
    let original = """
    func old(_ value: Int) -> Bool {
        return value >= 18
    }
    """
    let added = """
    func new(_ value: Int) -> Bool {
        return value >= 18
    }

    """
    let before = try Scanner.scan(file: "A.swift", source: original, full: false).filter { $0.rule == "comparison-boundary" }
    let after = try Scanner.scan(file: "A.swift", source: added + original, full: false).filter { $0.rule == "comparison-boundary" }
    #expect(after.count == 2)
    #expect(before.first?.id == after.last?.id)
    #expect(before.first?.id != after.first?.id)
}

@Test func fullEditsReuseAnEligibleComparisonSite() throws {
    let source = """
    func explicit(_ x: Int) -> Bool { return x >= 4 }
    func implicit(_ x: Int) -> Bool { x >= 4 }
    func branch(_ x: Int) -> Int { if x >= 4 { return 1 }; return 2 }
    func local(_ x: Int) -> Bool { let y = transform(x); return y >= 4 }
    func optional(_ x: Int) -> Bool? { x >= 4 }
    let closure: (Int) -> Bool = { x in x >= 4 }
    func independent(_ x: Int) -> Bool { return x >= 4 || x >= 9 }
    """
    let candidates = try Scanner.scan(file: "Rules.swift", source: source, full: true)
    for line in 1...4 {
        let boundary = try #require(candidates.first { $0.line == line && $0.rule == "comparison-boundary" })
        let site = try #require(boundary.schema)
        let literal = candidates.filter { $0.line == line && $0.before == "4" && $0.rule == "integer-literal" }
        #expect(Set(literal.map(\.after)) == ["0", "1"])
        #expect(literal.allSatisfy { $0.schema == site })
        let constants = candidates.filter { $0.line == line && $0.rule == "return-value" && $0.before.hasSuffix(">= 4") }
        if line <= 2 {
            #expect(Set(constants.map(\.after)) == ["true", "false"])
            #expect(constants.allSatisfy { $0.schema == site })
        } else {
            #expect(constants.allSatisfy { $0.schema == nil })
        }
    }
    let condition = try #require(candidates.first { $0.line == 3 && $0.rule == "condition-negation" })
    #expect(condition.schema != nil)
    let condConstants = candidates.filter { $0.line == 3 && $0.rule == "condition-constant" }
    #expect(Set(condConstants.map(\.after)) == ["true", "false"])
    #expect(condConstants.allSatisfy { $0.schema == condition.schema })
    // Places where the type of the result is not certain use the switched form. The rules of the full profile stay out of it.
    for line in 5...7 {
        let boundary = try #require(candidates.first { $0.line == line && $0.rule == "comparison-boundary" })
        #expect(boundary.schema?.resolvedKind == .ordering)
        #expect(candidates.filter { $0.line == line && $0.rule == "comparison-constant" }.allSatisfy { $0.schema == nil })
    }
    #expect(candidates.filter { $0.line == 6 && $0.rule == "integer-literal" }.allSatisfy { $0.schemaIneligibleReason == "closure" })
}

@Test func fullTargetedSchemataCoverPureConditionsTernaryAndNilCoalescingSafely() throws {
    let source = """
    func pureBranch(_ flag: Bool, _ other: Bool) -> Int {
        if flag { return 1 }
        if !flag { return 2 }
        if flag && other { return 3 }
        return 0
    }
    func impureBranch(_ flag: inout Bool, _ obj: Box) -> Int {
        if flag { return 1 }
        if obj.enabled { return 2 }
        return 0
    }
    func ternarySafe(_ flag: Bool) -> Int { return flag ? 10 : 20 }
    func ternaryInferred(_ flag: Bool) -> Int? {
        let v = flag ? 10 : nil
        return v
    }
    func fallbackSafe(_ opt: Int?) -> Int { return opt ?? 42 }
    func fallbackOptional(_ opt: Int?, _ alt: Int?) -> Int? { return opt ?? alt }
    """
    let items = try Scanner.scan(file: "Targeted.swift", source: source, full: true)

    let pureFlag = items.filter { $0.line == 2 && $0.rule == "condition-constant" }
    #expect(pureFlag.count == 2)
    #expect(pureFlag.allSatisfy { $0.schema?.resolvedKind == .booleanCondition && $0.schema?.pureLeft == true })

    let pureNot = items.filter { $0.line == 3 && $0.rule == "condition-constant" }
    #expect(pureNot.count == 2)
    #expect(pureNot.allSatisfy { $0.schema?.resolvedKind == .booleanCondition && $0.schema?.pureLeft == true })

    let pureAnd = items.filter { $0.line == 4 && $0.rule == "logical-operator" }
    #expect(pureAnd.count == 1)
    #expect(pureAnd[0].schema?.resolvedKind == .logical)
    #expect(pureAnd[0].schema?.pureLeft == true && pureAnd[0].schema?.pureRight == true)

    let inoutCond = items.filter { $0.line == 8 && $0.rule == "condition-constant" }
    #expect(inoutCond.allSatisfy { $0.schema?.pureLeft == false })

    let memberCond = items.filter { $0.line == 9 && $0.rule == "condition-constant" }
    #expect(memberCond.allSatisfy { $0.schema?.pureLeft == false })

    let safeTernary = items.filter { $0.line == 12 && ($0.rule == "ternary-branch" || $0.rule == "ternary-swap") }
    #expect(safeTernary.count == 3)
    #expect(safeTernary.allSatisfy { $0.schema?.resolvedKind == .ternary && $0.schema?.pureLeft == true })

    let inferredTernary = items.filter { $0.line == 14 && ($0.rule == "ternary-branch" || $0.rule == "ternary-swap") }
    #expect(inferredTernary.allSatisfy { $0.schema == nil })

    let safeFallback = try #require(items.first { $0.line == 17 && $0.rule == "null-fallback" })
    #expect(safeFallback.schema?.resolvedKind == .nilCoalescing && safeFallback.schema?.pureLeft == true)
    let keepLeft = try #require(items.first { $0.line == 17 && $0.rule == "nil-coalescing" })
    #expect(keepLeft.schema == nil)

    let optFallback = try #require(items.first { $0.line == 18 && $0.rule == "null-fallback" })
    #expect(optFallback.schema?.resolvedKind == .coalesce)

    // Nested computed getter shadowing, #column in ternary, and unknown typealias in ?? must be excluded from unsafe shortcuts
    let hazards = """
    func shadowed(_ flag: Bool) -> Int {
        do {
            var flag: Bool { true }
            if flag { return 1 }
        }
        return 0
    }
    func columnTernary(_ flag: Bool) -> Int { return flag ? #column : 0 }
    func aliasedFallback(_ opt: Int?) -> CustomOpt { return opt ?? 1 }
    """
    let hazardItems = try Scanner.scan(file: "Hazards.swift", source: hazards, full: true)
    let shadowedCond = hazardItems.filter { $0.line == 4 && $0.rule == "condition-constant" }
    #expect(shadowedCond.count == 2)
    #expect(shadowedCond.allSatisfy { $0.schema?.pureLeft == false })
    let colTernary = hazardItems.filter { $0.line == 8 && ($0.rule == "ternary-branch" || $0.rule == "ternary-swap") }
    #expect(colTernary.count == 3)
    #expect(colTernary.allSatisfy { $0.schema == nil })
    let aliased = try #require(hazardItems.first { $0.line == 9 && $0.rule == "null-fallback" })
    #expect(aliased.schema?.resolvedKind == .coalesce)
}

@Test func fullScalarSchemataRequireCompleteTypedReturns() throws {
    let source = """
    func add(_ a: Int, _ b: Swift.Int) -> Swift.Int { a + b }
    func allowed(_ a: Bool, _ b: Swift.Bool) -> Swift.Bool { return a && b }
    func divide(_ a: Int) -> Int { a - 0 }
    func opaque(_ a: Int) -> OtherInt { a + 2 }
    func effects(_ a: Int) -> Int { a + fetch() }
    func labelled(_ a: Int) -> Int { let x = a; return x + 2 }
    struct Inside { func add(_ a: Int) -> Int { a + 2 } }
    """
    let candidates = try Scanner.scan(file: "Rules.swift", source: source, full: true)
    let arithmetic = candidates.filter { $0.line == 1 && ($0.rule == "arithmetic-operator" || $0.rule == "return-value") }
    #expect(arithmetic.count == 5)
    #expect(arithmetic.allSatisfy { $0.schema != nil })
    let bool = candidates.filter { $0.line == 2 && ["logical-operator", "logical-operand", "return-value"].contains($0.rule) }
    #expect(bool.count == 5)
    #expect(bool.allSatisfy { $0.schema != nil })
    let division = try #require(candidates.first { $0.line == 3 && $0.rule == "arithmetic-operator" && $0.after == "/" })
    #expect(division.schema == nil)
    // Elsewhere only the exchange of the default profile switches, by value and without an assumed type.
    let elsewhere = candidates.filter { $0.line >= 4 && $0.rule == "arithmetic-operator" }
    #expect(elsewhere.filter { $0.after == "-" }.count == 4)
    #expect(elsewhere.filter { $0.after == "-" }.allSatisfy { $0.schema?.resolvedKind == .additive })
    #expect(elsewhere.filter { $0.after == "*" }.allSatisfy { $0.schema == nil })
    let targeted = try Scanner.scan(file: "Rules.swift", source: source, full: false)
    #expect(targeted.map(\.line) == [1, 2, 2, 2, 4, 5, 6, 7])
}

@Test func structMethodAndVariableRhsComparisonsEnableObservationAndMarginEdits() throws {
    let source = """
    struct Pricing {
        static func eligible(_ age: Int, _ minimum: Int) -> Bool {
            let cap = 100
            if age >= 18 { return age <= cap }
            return age >= minimum
        }
    }
    func compound(_ x: Int) -> Bool {
        return x >= 18 && x % 2 == 1
    }
    """
    let items = try Scanner.scan(file: "Pricing.swift", source: source, full: false)
    let constBoundary = try #require(items.first { $0.line == 4 && $0.rule == "comparison-boundary" && $0.before == ">=" })
    #expect(constBoundary.schema?.integerParameter == "age")
    #expect(constBoundary.schema?.threshold == "18")
    let margins = items.filter { $0.line == 5 && $0.rule == "comparison-margin" }
    #expect(Set(margins.map(\.after)) == ["(minimum - 1)", "(minimum + 1)"])
    #expect(margins.allSatisfy { $0.schema?.rightOperand == "minimum" })
    let lowered = try #require(margins.first { $0.after == "(minimum - 1)" })
    let raised = try #require(margins.first { $0.after == "(minimum + 1)" })
    #expect(Observation.distinguishingBucket(for: lowered) == "left")
    #expect(Observation.distinguishingBucket(for: raised) == "equal")
    let compoundBoundary = try #require(items.first { $0.line == 9 && $0.rule == "comparison-boundary" })
    #expect(compoundBoundary.suggestion == nil)
}

@Test func inlineIgnoreDoesNotSuppressOuterBlocksOrFollowingLines() throws {
    let source = """
    func process(_ xs: [Int], _ out: inout Int) {
        out = xs.count
        _ = xs.isEmpty // tmt:ignore debug only
    }
    func blockComment(_ x: Int) -> Bool {
        /* tmt:ignore first line */ let a = x >= 1
        return x >= 2
    }
    """
    let items = try Scanner.scan(file: "Block.swift", source: source, full: true)
    let emptyBlock = try #require(items.first { $0.rule == "empty-block" && $0.line == 1 })
    #expect(emptyBlock.suppression == nil)
    let secondComparison = try #require(items.first { $0.rule == "comparison-boundary" && $0.line == 7 })
    #expect(secondComparison.suppression == nil)
}

@Test func ruleScopedIgnoreDirectivesSuppressOnlyMatchingRules() throws {
    let source = """
    func check(_ x: Int) -> Bool {
        let a = x >= 10 // tmt:ignore[comparison-boundary] boundary equivalent
        // tmt:ignore[comparison-boundary, integer-threshold] range checked elsewhere
        let b = x <= 20
        // tmt:ignore[comparison-boundary] b-reason
        // tmt:ignore[comparison-negation] n-reason
        let c = x > 5
        let d = x < 3 // tmt:ignore[] empty list must not suppress
        let e = x >= 1 // tmt:ignore[comparison-boundary unclosed bracket
        /* tmt:ignore[comparison-negation] block rule */ let f = x == 0
        return a && b && c && d && e && f
    }
    """
    let items = try Scanner.scan(file: "Scoped.swift", source: source, full: false)

    let line2 = items.filter { $0.line == 2 }
    #expect(line2.first { $0.rule == "comparison-boundary" }?.suppression == "boundary equivalent")
    #expect(line2.first { $0.rule == "comparison-negation" }?.suppression == nil)
    #expect(line2.filter { $0.rule == "integer-threshold" }.allSatisfy { $0.suppression == nil })

    let line4 = items.filter { $0.line == 4 }
    #expect(line4.first { $0.rule == "comparison-boundary" }?.suppression == "range checked elsewhere")
    #expect(line4.filter { $0.rule == "integer-threshold" }.allSatisfy { $0.suppression == "range checked elsewhere" })
    #expect(line4.first { $0.rule == "comparison-negation" }?.suppression == nil)

    let line7 = items.filter { $0.line == 7 }
    #expect(line7.first { $0.rule == "comparison-boundary" }?.suppression == "b-reason")
    #expect(line7.first { $0.rule == "comparison-negation" }?.suppression == "n-reason")
    #expect(line7.filter { $0.rule == "integer-threshold" }.allSatisfy { $0.suppression == nil })

    #expect(items.filter { $0.line == 8 }.allSatisfy { $0.suppression == nil })
    #expect(items.filter { $0.line == 9 }.allSatisfy { $0.suppression == nil })

    let line10 = items.filter { $0.line == 10 }
    #expect(line10.first { $0.rule == "comparison-negation" }?.suppression == "block rule")
}

@Test func excludeMessageStringsFiltersLoggingAndAssertionMessagesOnly() throws {
    let source = """
    func demo(_ name: String, _ x: Int, _ logger: AnyLogger, _ api: AnyAPI, _ catalog: AnyCatalog) -> String {
        print("starting")
        debugPrint("debug")
        NSLog("nslog")
        os_log("oslog")
        assert(name == "admin", "bad name")
        Swift.assert(name == "root", "swift bad name")
        precondition(x > 0, "must be positive")
        Swift.precondition(x < 100, "swift too large")
        logger.info("info msg")
        appLogger.error("error msg")
        if x < 0 { fatalError("negative") }
        let code = api.error("ERR_CODE")
        _ = catalog.error("CATALOG_ERR")
        _ = api.print("INVOICE")
        print("dup"); return "dup"
    }
    """
    let allStrings = try Scanner.scan(file: "Msg.swift", source: source, full: true, excludeMessageStrings: false)
        .filter { $0.rule == "string-empty" }
    let filteredStrings = try Scanner.scan(file: "Msg.swift", source: source, full: true, excludeMessageStrings: true)
        .filter { $0.rule == "string-empty" }

    #expect(allStrings.count == 18)
    let kept = Set(filteredStrings.map(\.before))
    #expect(kept == ["\"admin\"", "\"root\"", "\"ERR_CODE\"", "\"CATALOG_ERR\"", "\"INVOICE\"", "\"dup\""])

    // Candidate ID of the non-message string on the same line must remain identical with or without exclusion.
    let dupAll = allStrings.filter { $0.before == "\"dup\"" }
    let dupFiltered = filteredStrings.filter { $0.before == "\"dup\"" }
    #expect(dupAll.count == 2)
    #expect(dupFiltered.count == 1)
    #expect(dupFiltered[0].id == dupAll[1].id)

    // Message candidate survives JSON round-trip with Equatable/Hashable equality.
    let msgCandidate = try #require(allStrings.first { $0.before == "\"starting\"" })
    let decoded = try JSONDecoder().decode(Candidate.self, from: JSONEncoder().encode(msgCandidate))
    #expect(decoded == msgCandidate)
    #expect(Set([msgCandidate]).contains(decoded))
}
