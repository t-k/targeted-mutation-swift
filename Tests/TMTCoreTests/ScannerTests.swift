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

@Test func overlappingAndConditionalSyntaxIsSourceOnly() throws {
    let source = """
    func f(_ x: Int) -> Bool { return x < 4 || x >= 6 }
    #if DEBUG
    func g(_ x: Int) -> Bool { return x >= 4 }
    #endif
    """
    let items = try Scanner.scan(file: "A.swift", source: source, full: true)
    #expect(items.contains { $0.rule == "logical-operator" })
    #expect(items.filter { $0.rule == "comparison-boundary" }.count == 3)
    #expect(items.allSatisfy { $0.schema == nil })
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
