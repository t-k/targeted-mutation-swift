import Foundation
import Testing
@testable import TMTCore

@Test func normalizeComparisonExpressionPreservesStringLiteralsAndCollapsesOuterWhitespace() {
    #expect(Reporting.normalizeComparisonExpression("  weightGrams   >= \n\t 2000  ") == "weightGrams >= 2000")
    #expect(Reporting.normalizeComparisonExpression("name  ==  \"a  b\"") == "name == \"a  b\"")
    #expect(Reporting.normalizeComparisonExpression("name == \"a b\"") != Reporting.normalizeComparisonExpression("name == \"a  b\""))
    #expect(Reporting.normalizeComparisonExpression("raw  ==  #\"hello   \"world\"\"#") == "raw == #\"hello   \"world\"\"#")
    #expect(Reporting.normalizeComparisonExpression("raw2\n == \n ##\"x  \"#  y\"##") == "raw2 == ##\"x  \"#  y\"##")
    #expect(Reporting.normalizeComparisonExpression("esc  ==  \"a \\\"  b\"") == "esc == \"a \\\"  b\"")
    #expect(Reporting.normalizeComparisonExpression("interp  ==  \"p  \\(x == \"a  b\")  s\"") == "interp == \"p  \\(x == \"a  b\")  s\"")
    let multi = """
    text   ==   \"\"\"
      a   b
      \"\"\"
    """
    #expect(Reporting.normalizeComparisonExpression(multi) == "text == \"\"\"\n  a   b\n  \"\"\"")

    // Interpolation containing comments with `)` and `"` must not corrupt outer string whitespace.
    let commentInterpA = #"s  ==  "\(1 /* ) " */ + 2) a  b""#
    let commentInterpB = #"s  ==  "\(1 /* ) " */ + 2) a b""#
    #expect(Reporting.normalizeComparisonExpression(commentInterpA) != Reporting.normalizeComparisonExpression(commentInterpB))
    #expect(Reporting.normalizeComparisonExpression(commentInterpA).contains("a  b"))

    // Regex literals preserve internal spaces.
    #expect(Reporting.normalizeComparisonExpression("r  ==  #/a  b/#") != Reporting.normalizeComparisonExpression("r == #/a b/#"))
    #expect(Reporting.normalizeComparisonExpression("r  ==  #/a  b/#") == "r == #/a  b/#")

    // Line comments keep a newline boundary before subsequent code.
    let withCodeAfterComment = "fn({\n// note\nsideEffect()\nreturn 1\n}) >= 0"
    let withCallInsideComment = "fn({\n// note sideEffect()\nreturn 1\n}) >= 0"
    #expect(Reporting.normalizeComparisonExpression(withCodeAfterComment) != Reporting.normalizeComparisonExpression(withCallInsideComment))
}

@Test func foldedMultilineComparisonAndLegacyMigrationStrictnessWorkEndToEnd() throws {
    // 1. Precedence-folded multiline comparison (`a +\n b >= limit` vs `c +\n b >= limit`) must get distinct IDs.
    let foldedA = """
    func check(_ a: Int, _ b: Int, _ c: Int, _ limit: Int) -> Bool {
        return a +
            b >= limit
    }
    """
    let foldedB = """
    func check(_ a: Int, _ b: Int, _ c: Int, _ limit: Int) -> Bool {
        return c +
            b >= limit
    }
    """
    let boundA = try #require(try Scanner.scan(file: "Sources/App/Fold.swift", source: foldedA, full: false).first { $0.rule == "comparison-boundary" })
    let boundB = try #require(try Scanner.scan(file: "Sources/App/Fold.swift", source: foldedB, full: false).first { $0.rule == "comparison-boundary" })
    #expect(boundA.id != boundB.id)
    #expect(boundA.legacyID != nil)

    // 2. Legacy migration requires non-empty `comparison` metadata; missing comparison warns and does NOT suppress.
    let legacyID = try #require(boundA.legacyID)
    var noCompCfg = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    noCompCfg.baselineEntries[legacyID] = BaselineEntry(
        id: legacyID, file: boundA.file, line: boundA.line, rule: boundA.rule,
        before: boundA.before, after: boundA.after, reason: "old", comparison: nil
    )
    let noCompRes = Campaign.applyBaselineWithWarning(Finding(boundA, .assertionGap, "replayed"), config: noCompCfg)
    #expect(noCompRes.finding.status == .assertionGap)
    #expect(noCompRes.warning?.contains("missing non-empty comparison") == true)

    // 3. Scoped merge removes migrated legacyID so it cannot linger and collide later.
    let validLegacyEntry = BaselineEntry(
        id: legacyID, file: boundA.file, line: boundA.line, rule: boundA.rule,
        before: boundA.before, after: boundA.after, reason: "migrated-reason", comparison: boundA.expression
    )
    let migratedReport = Report(findings: [Finding(boundA, .suppressed, "baseline", "assertion-gap: migrated-reason")], stats: RunStats(), elapsedSeconds: 0.1)
    let scopedMerged = try Reporting.mergedBaseline(
        migratedReport,
        existingEntries: [validLegacyEntry],
        preservingReasons: [legacyID: "migrated-reason"],
        preservingEntries: [legacyID: validLegacyEntry],
        isScoped: true
    )
    let scopedDoc = try JSONDecoder().decode(BaselineDocument.self, from: scopedMerged.data)
    #expect(scopedDoc.entries.map(\.id) == [boundA.id])
    #expect(scopedDoc.entries.first?.reason == "migrated-reason")

    // 4. Preserving legacy ID-only entry through scoped save + reload keeps it ID-only (metadataFields == nil).
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v093-roundtrip-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let legacyArrayURL = tmpDir.appendingPathComponent("legacy-ids.json")
    try Data("[\"old-unscoped-id\"]".utf8).write(to: legacyArrayURL)
    let loadedLegacy = try Reporting.baselineEntries(from: legacyArrayURL)
    let savedScoped = try Reporting.mergedBaseline(
        migratedReport,
        existingEntries: loadedLegacy,
        isScoped: true
    )
    let savedURL = tmpDir.appendingPathComponent("saved.json")
    try savedScoped.data.write(to: savedURL)
    let reloaded = try Reporting.baselineEntries(from: savedURL)
    let reloadedOld = try #require(reloaded.first { $0.id == "old-unscoped-id" })
    #expect(reloadedOld.metadataFields == nil)

    // 5. Separate --baseline and --write-baseline files must not carry over mismatched reason.
    let mismatchedInputEntry = BaselineEntry(
        id: boundA.id, file: boundA.file, line: boundA.line, rule: "comparison-negation",
        before: boundA.before, after: boundA.after, reason: "wrong-rule-reason", comparison: boundA.expression
    )
    let separateMerged = try Reporting.mergedBaseline(
        Report(findings: [Finding(boundA, .assertionGap, "replayed")], stats: RunStats(), elapsedSeconds: 0.1),
        existingEntries: [],
        preservingReasons: [boundA.id: "wrong-rule-reason"],
        preservingEntries: [boundA.id: mismatchedInputEntry],
        isScoped: false
    )
    let separateDoc = try JSONDecoder().decode(BaselineDocument.self, from: separateMerged.data)
    #expect(separateDoc.entries.first?.reason == "")
}

@Test func singleLineCompactComparisonPreservesLegacyIDAndCommentCannotBypassMultilineScope() throws {
    // Single-line compact comparison `return x>=0` must keep the exact v0.9.2 ID (no expression appended).
    let compactSource = """
    func check(_ x: Int) -> Bool {
        return x>=0
    }
    """
    let compactCands = try Scanner.scan(file: "Sources/App/Compact.swift", source: compactSource, full: false)
    let compactBoundary = try #require(compactCands.first { $0.rule == "comparison-boundary" })
    let expectedLegacyKey = fingerprint(["Sources/App/Compact.swift", "check(_:Int)", "comparison-boundary", ">=", ">", "return x>=0"])
    let expectedLegacyID = fingerprint([expectedLegacyKey, "0"])
    #expect(compactBoundary.id == expectedLegacyID)
    #expect(compactBoundary.legacyID == nil)

    // Multiline comparison with misleading comment on operator line still scopes ID by comparison expression.
    let commentBypassA = """
    func check(_ x: Int, _ y: Int) -> Bool {
        if x
            >= /* x >= 0, y >= 0 */
            0 { return true }
        return false
    }
    """
    let commentBypassB = """
    func check(_ x: Int, _ y: Int) -> Bool {
        if y
            >= /* x >= 0, y >= 0 */
            0 { return true }
        if x
            >= /* x >= 0, y >= 0 */
            0 { return true }
        return false
    }
    """
    let aBoundary = try #require(try Scanner.scan(file: "Sources/App/C.swift", source: commentBypassA, full: false).first { $0.rule == "comparison-boundary" })
    let bBoundaries = try Scanner.scan(file: "Sources/App/C.swift", source: commentBypassB, full: false).filter { $0.rule == "comparison-boundary" }
    #expect(bBoundaries.count == 2)
    let yBoundary = try #require(bBoundaries.first { ($0.expression ?? "").hasPrefix("y ") })
    let xBoundary = try #require(bBoundaries.first { ($0.expression ?? "").hasPrefix("x ") })
    #expect(yBoundary.id != aBoundary.id)
    #expect(xBoundary.id == aBoundary.id)

    // Pre-v0.9.3 multiline baseline entry with matching structured metadata migrates cleanly via legacyID.
    let legacyID = try #require(aBoundary.legacyID)
    var migrateConfig = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    let legacyEntry = BaselineEntry(
        id: legacyID,
        file: aBoundary.file,
        line: aBoundary.line,
        rule: aBoundary.rule,
        before: aBoundary.before,
        after: aBoundary.after,
        reason: "migrated reason",
        comparison: "x >= 0",
        metadataFields: ["file", "rule", "before", "after", "comparison"]
    )
    migrateConfig.baselineEntries = [legacyID: legacyEntry]
    migrateConfig.baselineReasons = [legacyID: legacyEntry.reason]
    migrateConfig.baselineIDs = [legacyID]
    let migrated = Campaign.applyBaselineWithWarning(Finding(aBoundary, .assertionGap, "replayed"), config: migrateConfig)
    #expect(migrated.finding.status == .suppressed)
    #expect(migrated.finding.detail == "assertion-gap: migrated reason")
    #expect(migrated.warning == nil)

    // Legacy ID-only entry without metadata must NOT migrate to a different comparison.
    var idOnlyConfig = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    idOnlyConfig.baselineEntries = [legacyID: BaselineEntry(id: legacyID, file: "", line: 0, rule: "", before: "", after: "", reason: "", comparison: nil, metadataFields: nil)]
    idOnlyConfig.baselineIDs = [legacyID]
    let notMigrated = Campaign.applyBaselineWithWarning(Finding(aBoundary, .assertionGap, "replayed"), config: idOnlyConfig)
    #expect(notMigrated.finding.status == .assertionGap)
}

@Test func structuredEmptyAfterAndArrayMetadataEntriesAreVerifiedStrictly() throws {
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v093-base-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }

    // 1. Structured schema 1 baseline with empty `after: ""` must NOT match `after: ">"`.
    let docJSON = """
    {"schema":1,"entries":[{"id":"cand-del","file":"Sources/A.swift","line":5,"rule":"remove-call","before":"foo()","after":"","reason":"ok"}]}
    """
    let docURL = tmpDir.appendingPathComponent("doc.json")
    try Data(docJSON.utf8).write(to: docURL)
    let docEntries = try Reporting.baselineEntries(from: docURL)
    let docEntry = try #require(docEntries.first)

    let candWithNonEmptyAfter = Candidate(
        id: "cand-del", file: "Sources/A.swift", line: 5, column: 1, utf16Column: 1,
        endLine: 5, endUTF16Column: 6, rule: "remove-call", before: "foo()", after: ">",
        suggestion: nil, suppression: nil, expression: nil, likelyEquivalent: nil, start: 0, end: 5, schema: nil
    )
    var cfg = Configuration(project: tmpDir, swift: "/usr/bin/swift")
    cfg.baselineEntries = [docEntry.id: docEntry]
    cfg.baselineIDs = [docEntry.id]
    let mismatchDel = Campaign.applyBaselineWithWarning(Finding(candWithNonEmptyAfter, .survivor, "source-replay"), config: cfg)
    #expect(mismatchDel.finding.status == .survivor)
    #expect(mismatchDel.warning?.contains("after mismatch") == true)

    // 2. Array-format baseline with metadata fields must preserve and verify them.
    let arrJSON = """
    [{"id":"cand-arr","file":"Sources/A.swift","rule":"comparison-negation","before":">=","after":"<","reason":"r"}]
    """
    let arrURL = tmpDir.appendingPathComponent("arr.json")
    try Data(arrJSON.utf8).write(to: arrURL)
    let arrEntries = try Reporting.baselineEntries(from: arrURL)
    let arrEntry = try #require(arrEntries.first)
    #expect(arrEntry.rule == "comparison-negation")
    let wrongRuleCand = Candidate(
        id: "cand-arr", file: "Sources/A.swift", line: 5, column: 1, utf16Column: 1,
        endLine: 5, endUTF16Column: 3, rule: "comparison-boundary", before: ">=", after: ">",
        suggestion: nil, suppression: nil, expression: nil, likelyEquivalent: nil, start: 0, end: 2, schema: nil
    )
    var arrCfg = Configuration(project: tmpDir, swift: "/usr/bin/swift")
    arrCfg.baselineEntries = [arrEntry.id: arrEntry]
    arrCfg.baselineIDs = [arrEntry.id]
    let arrRes = Campaign.applyBaselineWithWarning(Finding(wrongRuleCand, .assertionGap, "replayed"), config: arrCfg)
    #expect(arrRes.finding.status == .assertionGap)
    #expect(arrRes.warning?.contains("rule mismatch") == true)

    // 3. mergedBaseline must not carry over old reason when existing entry metadata mismatched.
    let report = Report(findings: [Finding(wrongRuleCand, .assertionGap, "replayed")], stats: RunStats(), elapsedSeconds: 0.1)
    let merged = try Reporting.mergedBaseline(report, existingEntries: [arrEntry], preservingReasons: [arrEntry.id: "r"], isScoped: false)
    let mergedDoc = try JSONDecoder().decode(BaselineDocument.self, from: merged.data)
    #expect(mergedDoc.entries.first?.reason == "")
}

@Test func multilineComparisonIDsDoNotCollideWhenEarlierComparisonInserted() throws {
    let original = """
    func evaluate(_ delayMinutes: Int, _ weightGrams: Int) -> Bool {
        if weightGrams
            >=
            2000 {
            return true
        }
        return false
    }
    """
    let withInserted = """
    func evaluate(_ delayMinutes: Int, _ weightGrams: Int) -> Bool {
        if delayMinutes
            >=
            30 {
            return true
        }
        if weightGrams
            >=
            2000 {
            return true
        }
        return false
    }
    """
    let beforeCandidates = try Scanner.scan(file: "Sources/App/Policy.swift", source: original, full: false)
    let afterCandidates = try Scanner.scan(file: "Sources/App/Policy.swift", source: withInserted, full: false)

    let origWeightBoundary = try #require(beforeCandidates.first { $0.rule == "comparison-boundary" })
    let afterBoundaries = afterCandidates.filter { $0.rule == "comparison-boundary" }
    #expect(afterBoundaries.count == 2)

    let insertedDelayBoundary = try #require(afterBoundaries.first { ($0.expression ?? "").contains("delayMinutes") })
    let shiftedWeightBoundary = try #require(afterBoundaries.first { ($0.expression ?? "").contains("weightGrams") })

    #expect(insertedDelayBoundary.id != origWeightBoundary.id)
    #expect(shiftedWeightBoundary.id == origWeightBoundary.id)
}

@Test func multilineStringLiteralComparisonsWithDifferentInternalSpacesHaveDistinctIDs() throws {
    let sourceA = """
    func check(_ s: String) -> Bool {
        return s
            ==
            "a b"
    }
    """
    let sourceB = """
    func check(_ s: String) -> Bool {
        return s
            ==
            "a  b"
    }
    """
    let candsA = try Scanner.scan(file: "Sources/App/Text.swift", source: sourceA, full: false)
    let candsB = try Scanner.scan(file: "Sources/App/Text.swift", source: sourceB, full: false)
    let negA = try #require(candsA.first { $0.rule == "comparison-negation" })
    let negB = try #require(candsB.first { $0.rule == "comparison-negation" })
    #expect(negA.id != negB.id)
}

@Test func baselineMetadataGuardBlocksMismatchedEntriesAndEmitsWarning() throws {
    let candidate = Candidate(
        id: "cand-1",
        file: "Sources/App/Policy.swift",
        line: 10,
        column: 12,
        utf16Column: 12,
        endLine: 10,
        endUTF16Column: 14,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        suggestion: "Test at boundary",
        suppression: nil,
        expression: "weightGrams >= 2000",
        likelyEquivalent: nil,
        start: 0,
        end: 2,
        schema: nil
    )
    let gapFinding = Finding(candidate, .assertionGap, "replayed", "Observed flipped result")

    // Exact match suppresses without warning.
    var exactConfig = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    let exactEntry = BaselineEntry(
        id: candidate.id,
        file: candidate.file,
        line: 10,
        rule: candidate.rule,
        before: candidate.before,
        after: candidate.after,
        reason: "known legacy gap",
        comparison: "weightGrams   >=  2000"
    )
    exactConfig.baselineEntries = [candidate.id: exactEntry]
    exactConfig.baselineReasons = [candidate.id: exactEntry.reason]
    exactConfig.baselineIDs = [candidate.id]
    let exactResult = Campaign.applyBaselineWithWarning(gapFinding, config: exactConfig)
    #expect(exactResult.finding.status == .suppressed)
    #expect(exactResult.finding.evidence == "baseline")
    #expect(exactResult.finding.detail == "assertion-gap: known legacy gap")
    #expect(exactResult.warning == nil)

    // Comparison mismatch refuses suppression and warns.
    var compMismatchConfig = exactConfig
    compMismatchConfig.baselineEntries[candidate.id] = BaselineEntry(
        id: candidate.id,
        file: candidate.file,
        line: 10,
        rule: candidate.rule,
        before: candidate.before,
        after: candidate.after,
        reason: "old comparison",
        comparison: "delayMinutes >= 30"
    )
    let compMismatch = Campaign.applyBaselineWithWarning(gapFinding, config: compMismatchConfig)
    #expect(compMismatch.finding.status == .assertionGap)
    #expect(compMismatch.warning?.contains("comparison mismatch") == true)

    // Rule mismatch refuses suppression and warns.
    var ruleMismatchConfig = exactConfig
    ruleMismatchConfig.baselineEntries[candidate.id] = BaselineEntry(
        id: candidate.id,
        file: candidate.file,
        line: 10,
        rule: "comparison-negation",
        before: candidate.before,
        after: candidate.after,
        reason: "",
        comparison: candidate.expression
    )
    let ruleMismatch = Campaign.applyBaselineWithWarning(gapFinding, config: ruleMismatchConfig)
    #expect(ruleMismatch.finding.status == .assertionGap)
    #expect(ruleMismatch.warning?.contains("rule mismatch") == true)

    // File mismatch refuses suppression and warns.
    var fileMismatchConfig = exactConfig
    fileMismatchConfig.baselineEntries[candidate.id] = BaselineEntry(
        id: candidate.id,
        file: "Sources/App/Other.swift",
        line: 10,
        rule: candidate.rule,
        before: candidate.before,
        after: candidate.after,
        reason: "",
        comparison: candidate.expression
    )
    let fileMismatch = Campaign.applyBaselineWithWarning(gapFinding, config: fileMismatchConfig)
    #expect(fileMismatch.finding.status == .assertionGap)
    #expect(fileMismatch.warning?.contains("file mismatch") == true)

    // Before/after mismatch refuses suppression and warns.
    var editMismatchConfig = exactConfig
    editMismatchConfig.baselineEntries[candidate.id] = BaselineEntry(
        id: candidate.id,
        file: candidate.file,
        line: 10,
        rule: candidate.rule,
        before: "<=",
        after: "<",
        reason: "",
        comparison: candidate.expression
    )
    let editMismatch = Campaign.applyBaselineWithWarning(gapFinding, config: editMismatchConfig)
    #expect(editMismatch.finding.status == .assertionGap)
    #expect(editMismatch.warning?.contains("before mismatch") == true)

    // String literal whitespace difference inside comparison is treated as mismatch.
    let stringCand = Candidate(
        id: "cand-str",
        file: "Sources/App/Text.swift",
        line: 5,
        column: 10,
        utf16Column: 10,
        endLine: 5,
        endUTF16Column: 12,
        rule: "comparison-negation",
        before: "==",
        after: "!=",
        suggestion: nil,
        suppression: nil,
        expression: "label == \"a  b\"",
        likelyEquivalent: nil,
        start: 0,
        end: 2,
        schema: nil
    )
    var strConfig = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    strConfig.baselineEntries[stringCand.id] = BaselineEntry(
        id: stringCand.id,
        file: stringCand.file,
        line: 5,
        rule: stringCand.rule,
        before: stringCand.before,
        after: stringCand.after,
        reason: "",
        comparison: "label == \"a b\""
    )
    let strResult = Campaign.applyBaselineWithWarning(Finding(stringCand, .inputGap, "observed"), config: strConfig)
    #expect(strResult.finding.status == .inputGap)
    #expect(strResult.warning?.contains("comparison mismatch") == true)

    // Legacy ID-only entry (empty metadata) still suppresses without warning.
    var legacyConfig = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    legacyConfig.baselineEntries[candidate.id] = BaselineEntry(
        id: candidate.id, file: "", line: 0, rule: "", before: "", after: "", reason: "legacy"
    )
    let legacyResult = Campaign.applyBaselineWithWarning(gapFinding, config: legacyConfig)
    #expect(legacyResult.finding.status == .suppressed)
    #expect(legacyResult.warning == nil)

    // Incomplete finding is never suppressed even when metadata matches.
    let incompleteFinding = Finding(candidate, .timeout, "replayed", "Timed out")
    let incompleteResult = Campaign.applyBaselineWithWarning(incompleteFinding, config: exactConfig)
    #expect(incompleteResult.finding.status == .timeout)
    #expect(incompleteResult.warning == nil)
}

@Test func sarifIncludesExpressionPropertiesReachedTestsAndOmitsInvalidColumns() throws {
    let validCand = Candidate(
        id: "sarif-1",
        file: "Sources/App/Pricing.swift",
        line: 14,
        column: 16,
        utf16Column: 16,
        endLine: 14,
        endUTF16Column: 18,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        suggestion: "Add a test with total == 100",
        suppression: nil,
        expression: "total >= 100",
        likelyEquivalent: nil,
        start: 0,
        end: 2,
        schema: nil
    )
    let missingColCand = Candidate(
        id: "sarif-2",
        file: "Sources/App/Pricing.swift",
        line: 20,
        column: 0,
        utf16Column: 0,
        endLine: 20,
        endUTF16Column: 0,
        rule: "comparison-negation",
        before: "==",
        after: "!=",
        suggestion: nil,
        suppression: nil,
        expression: nil,
        likelyEquivalent: nil,
        start: 0,
        end: 2,
        schema: nil
    )
    let findings = [
        Finding(validCand, .inputGap, "observed", "Boundary 100 not tested",
                reachedTests: ["AppTests.PricingTests/testBasic", "AppTests.PricingTests/testDiscount"]),
        Finding(missingColCand, .timeout, "source-replay", "Timed out")
    ]
    var stats = RunStats()
    stats.warnings = ["Baseline entry sarif-1 did not match finding metadata (comparison mismatch); finding was not suppressed."]
    let report = Report(findings: findings, stats: stats, elapsedSeconds: 1.2)
    let data = try Reporting.report(report, as: .sarif)
    let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    let runs = try #require(root["runs"] as? [[String: Any]])
    let run = try #require(runs.first)
    let tool = try #require(run["tool"] as? [String: Any])
    let driver = try #require(tool["driver"] as? [String: Any])
    #expect(driver["version"] as? String == TMTVersion.current)

    let invocations = try #require(run["invocations"] as? [[String: Any]])
    let notifications = try #require(invocations.first?["toolExecutionNotifications"] as? [[String: Any]])
    #expect(notifications.count == 1)
    #expect(notifications.first?["level"] as? String == "warning")
    let notifText = try #require((notifications.first?["message"] as? [String: Any])?["text"] as? String)
    #expect(notifText.contains("comparison mismatch"))

    let results = try #require(run["results"] as? [[String: Any]])
    #expect(results.count == 2)

    let first = results[0]
    let firstMsg = try #require((first["message"] as? [String: Any])?["text"] as? String)
    #expect(firstMsg.contains("Expression: total >= 100"))
    #expect(firstMsg.contains("Reached by: AppTests.PricingTests/testBasic, AppTests.PricingTests/testDiscount"))
    #expect(firstMsg.contains("Add a test with total == 100"))

    let props = try #require(first["properties"] as? [String: Any])
    #expect(props["findingId"] as? String == "sarif-1")
    #expect(props["status"] as? String == "input-gap")
    #expect(props["rule"] as? String == "comparison-boundary")
    #expect(props["expression"] as? String == "total >= 100")
    #expect(props["ignoreHint"] == nil)
    #expect(props["reachedTests"] as? [String] == ["AppTests.PricingTests/testBasic", "AppTests.PricingTests/testDiscount"])

    let second = results[1]
    let secondLocs = try #require(second["locations"] as? [[String: Any]])
    let secondPhys = try #require(secondLocs.first?["physicalLocation"] as? [String: Any])
    let secondRegion = try #require(secondPhys["region"] as? [String: Any])
    #expect(secondRegion["startLine"] as? Int == 20)
    #expect(secondRegion["startColumn"] == nil)
    #expect(secondRegion["endColumn"] == nil)
}

@Test func capabilitiesRoundTripInJSONAndJSONLAndDecodeLegacyReports() throws {
    var config = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: "/usr/bin/swift")
    config.perTestReachability = true
    config.assumeStandardIntegerOperators = true
    config.audit = true
    let caps = Campaign.capabilities(for: config)
    #expect(caps.toolVersion == TMTVersion.current)
    #expect(caps.runner == "swiftpm")
    #expect(caps.sharedSchema == true)
    #expect(caps.operandRecording == true)
    #expect(caps.thresholdSynthesis == true)
    #expect(caps.reachability == "per-test")
    #expect(caps.audit == true)
    #expect(caps.auditIgnores == false)

    // source-only disables shared reachability probing even if perTestReachability is set.
    var sourceOnlyConfig = config
    sourceOnlyConfig.sourceOnly = true
    let sourceOnlyCaps = Campaign.capabilities(for: sourceOnlyConfig)
    #expect(sourceOnlyCaps.sharedSchema == false)
    #expect(sourceOnlyCaps.reachability == "none")

    let report = Report(findings: [], stats: RunStats(), elapsedSeconds: 0.5, capabilities: caps)
    let jsonData = try Reporting.report(report, as: .json)
    let decodedJSON = try Reporting.decodeReport(jsonData)
    #expect(decodedJSON.capabilities == caps)

    let jsonlData = try Reporting.report(report, as: .jsonl)
    let decodedJSONL = try Reporting.decodeReport(jsonlData)
    #expect(decodedJSONL.capabilities == caps)

    // Legacy JSON without `capabilities` still decodes cleanly.
    let legacyJSON = """
    {"schema":1,"evaluation":"complete","candidates":0,"counts":{},"stats":{"builds":0,"mutationReplays":0,"directReplays":0,"sourceRuns":0,"resumed":0,"killGraceExited":0,"killGraceEscalations":0},"findings":[],"elapsedSeconds":0.1}
    """
    let decodedLegacy = try Reporting.decodeReport(Data(legacyJSON.utf8))
    #expect(decodedLegacy.capabilities == nil)
    #expect(decodedLegacy.evaluation == "complete")
}

@Test func textMarkdownAndTodosIncludeReachedTestsTraceability() throws {
    let cand = Candidate(
        id: "trace-1",
        file: "Sources/App/Eligibility.swift",
        line: 8,
        column: 12,
        utf16Column: 12,
        endLine: 8,
        endUTF16Column: 14,
        rule: "comparison-boundary",
        before: ">=",
        after: ">",
        suggestion: "Call with age = 18",
        suppression: nil,
        expression: "age >= 18",
        likelyEquivalent: nil,
        start: 0,
        end: 2,
        schema: nil
    )
    let reached = (1...12).map { "AppTests.EligibilityTests/testCase\($0)" }
    let report = Report(
        findings: [Finding(cand, .inputGap, "observed", "No boundary input", reachedTests: reached)],
        stats: RunStats(),
        elapsedSeconds: 0.3
    )

    let text = String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
    #expect(text.contains("Reached by  AppTests.EligibilityTests/testCase1"))
    #expect(text.contains("(+2 more)"))

    let markdown = String(decoding: try Reporting.report(report, as: .markdown), as: UTF8.self)
    #expect(markdown.contains("Reached by: `AppTests.EligibilityTests/testCase1`"))
    #expect(markdown.contains("(+9 more)"))

    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-v093-todos-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let todoFile = tmpDir.appendingPathComponent("GeneratedTodos.swift")
    let emitted = try Reporting.emitTodos(from: report, to: todoFile)
    #expect(emitted == 1)
    let todoSource = try String(contentsOf: todoFile, encoding: .utf8)
    #expect(todoSource.contains("[trace-1]"))
    #expect(todoSource.contains("// Reached tests: AppTests.EligibilityTests/testCase1"))
    #expect(todoSource.contains("(+2 more)"))
}
