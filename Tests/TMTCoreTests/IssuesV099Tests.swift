import Foundation
import Testing
@testable import TMTCore

private var v099SwiftDriver: String {
    if let env = ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"], !env.isEmpty {
        return env
    }
    #if os(macOS)
    return "/usr/bin/swift"
    #else
    return "swift"
    #endif
}

private final class MockSimulatorClient: SimulatorClient, @unchecked Sendable {
    private let lock = NSLock()
    var devices: [SimulatorDevice]
    var failOnCloneIndex: Int? = nil
    var orphanOnFail = false
    var failDeleteRemainingByUDID: [String: Int] = [:]
    private var cloneCount = 0
    private(set) var shutdowns: [String] = []
    private(set) var deletions: [String] = []

    init(devices: [SimulatorDevice]) {
        self.devices = devices
    }

    func listDevices() throws -> [SimulatorDevice] {
        lock.lock()
        defer { lock.unlock() }
        return devices
    }

    func cloneDevice(udid: String, name: String) throws -> String {
        lock.lock()
        defer { lock.unlock() }
        cloneCount += 1
        let newUDID = String(format: "00000000-0000-0000-0000-%012d", cloneCount)
        if let failIdx = failOnCloneIndex, cloneCount == failIdx {
            if orphanOnFail {
                devices.append(SimulatorDevice(udid: newUDID, name: name, state: "Shutdown", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0"))
            }
            throw TMTError("Simulated simctl clone failure on clone \(cloneCount)")
        }
        devices.append(SimulatorDevice(udid: newUDID, name: name, state: "Shutdown", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0"))
        return newUDID
    }

    @discardableResult
    func shutdownDevice(udid: String) -> Bool {
        lock.lock()
        shutdowns.append(udid)
        lock.unlock()
        return true
    }

    @discardableResult
    func deleteDevice(udid: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if let remaining = failDeleteRemainingByUDID[udid], remaining > 0 {
            failDeleteRemainingByUDID[udid] = remaining - 1
            return false
        }
        deletions.append(udid)
        devices.removeAll { $0.udid == udid }
        return true
    }
}

@Test func sharedSchemaEligibilityPICTMatrix() throws {
    let cases: [(attr: String, ctx: String, rule: String, safety: String)] = [
        ("none", "func_body", "float_literal", "safe_single_line"),
        ("safe_attr", "func_body", "float_literal", "safe_single_line"),
        ("safe_attr", "local_var_init", "int_literal", "safe_single_line"),
        ("safe_attr", "accessor_body", "comparison", "safe_single_line"),
        ("inlinable_attr", "func_body", "float_literal", "safe_single_line"),
        ("builder_attr", "func_body", "float_literal", "safe_single_line"),
        ("unknown_attr", "func_body", "comparison", "safe_single_line"),
        ("none", "stored_prop_init", "float_literal", "safe_single_line"),
        ("none", "closure_body", "float_literal", "safe_single_line"),
        ("none", "if_config", "comparison", "safe_single_line"),
        ("none", "func_body", "string_empty", "multiline_or_comment"),
        ("none", "func_body", "bool_literal", "unsafe_try_await"),
        ("none", "func_body", "remove_call", "safe_single_line"),
        ("safe_attr", "accessor_body", "bool_literal", "safe_single_line"),
        ("safe_attr", "local_var_init", "string_empty", "safe_single_line"),
        ("none", "func_body", "int_literal", "safe_single_line"),
        ("none", "func_body", "bool_literal", "safe_single_line"),
        ("none", "func_body", "string_empty", "safe_single_line"),
    ]

    for c in cases {
        let attrPrefix: String
        switch c.attr {
        case "safe_attr": attrPrefix = "@MainActor "
        case "inlinable_attr": attrPrefix = "@inlinable "
        case "builder_attr": attrPrefix = "@ViewBuilder "
        case "unknown_attr": attrPrefix = "@CustomUnknownAttr "
        default: attrPrefix = ""
        }

        let expr: String
        let targetRule: String
        switch c.rule {
        case "comparison":
            targetRule = "comparison-boundary"
            switch c.safety {
            case "multiline_or_comment": expr = "x >= /* c */ 10"
            case "unsafe_try_await": expr = "try fetch() >= 10"
            default: expr = "x >= 10"
            }
        case "float_literal":
            targetRule = "float-literal"
            expr = "0.42"
        case "int_literal":
            targetRule = "integer-literal"
            expr = "42"
        case "bool_literal":
            targetRule = "boolean-literal"
            expr = "true"
        case "string_empty":
            targetRule = "string-empty"
            expr = c.safety == "multiline_or_comment" ? "\"\"\"\nhello\n\"\"\"" : "\"hello\""
        case "remove_call":
            targetRule = "remove-call"
            expr = "sideEffect()"
        default:
            fatalError("unexpected rule")
        }

        let source: String
        switch c.ctx {
        case "func_body":
            if c.rule == "remove_call" {
                source = "\(attrPrefix)func f(_ x: Int) { \(expr) }"
            } else if c.rule == "comparison" {
                let throwsKw = c.safety == "unsafe_try_await" ? " throws" : ""
                source = "\(attrPrefix)func f(_ x: Int)\(throwsKw) -> Bool { return \(expr) }"
            } else if c.rule == "bool_literal" && c.safety == "unsafe_try_await" {
                source = "\(attrPrefix)func f(_ x: Int) -> Bool { return \(expr) }"
            } else {
                source = "\(attrPrefix)func f(_ x: Int) -> Any { return \(expr) }"
            }
        case "local_var_init":
            source = "\(attrPrefix)func f(_ x: Int) -> Any { let v = \(expr); return v }"
        case "stored_prop_init":
            source = "\(attrPrefix)struct S { let v = \(expr) }"
        case "accessor_body":
            if c.rule == "comparison" {
                source = "\(attrPrefix)struct S { var x: Int; var ok: Bool { if \(expr) { return true }; return false } }"
            } else {
                source = "\(attrPrefix)struct S { var v: Any { return \(expr) } }"
            }
        case "closure_body":
            source = "\(attrPrefix)func f(_ x: Int) -> Any { let g = { \(expr) }; return g() }"
        case "if_config":
            source = "#if DEBUG\n\(attrPrefix)func f(_ x: Int) -> Bool { return \(expr) }\n#endif"
        default:
            fatalError("unexpected ctx")
        }

        let candidates = try Scanner.scan(file: "Case.swift", source: source, full: true)
        let matching = candidates.filter { $0.rule == targetRule }
        #expect(!matching.isEmpty, "Expected candidate for \(c)")

        let shouldBeEligible: Bool
        if c.rule == "remove_call" {
            shouldBeEligible = false
        } else if c.rule == "comparison", c.attr != "inlinable_attr", c.ctx == "func_body" {
            // Switched by value, which needs no knowledge about the attribute.
            shouldBeEligible = true
        } else if ["inlinable_attr", "builder_attr", "unknown_attr"].contains(c.attr) {
            shouldBeEligible = false
        } else if ["stored_prop_init", "closure_body", "if_config"].contains(c.ctx) {
            shouldBeEligible = false
        } else if c.safety == "multiline_or_comment" || (c.rule == "comparison" && c.safety == "unsafe_try_await") {
            shouldBeEligible = false
        } else {
            shouldBeEligible = true
        }

        for cand in matching {
            if shouldBeEligible {
                #expect(cand.schema != nil, "Expected schema for \(c), got ineligible=\(cand.schemaIneligibleReason ?? "nil")")
                #expect(cand.schemaIneligibleReason == nil)
            } else {
                #expect(cand.schema == nil, "Expected nil schema for \(c)")
                #expect(cand.schemaIneligibleReason != nil, "Expected ineligible reason for \(c)")
                if c.attr == "inlinable_attr" {
                    #expect(cand.schemaIneligibleReason == "inlinable")
                } else if c.attr == "builder_attr" {
                    #expect(cand.schemaIneligibleReason == "result-builder")
                } else if c.attr == "unknown_attr" {
                    #expect(cand.schemaIneligibleReason == "attribute")
                } else if c.ctx == "stored_prop_init" {
                    #expect(cand.schemaIneligibleReason == "stored-property")
                } else if c.ctx == "closure_body" {
                    #expect(cand.schemaIneligibleReason == "closure")
                } else if c.ctx == "if_config" {
                    #expect(cand.schemaIneligibleReason == "if-config")
                } else if c.rule == "remove_call" {
                    #expect(cand.schemaIneligibleReason == "rule-unsupported")
                } else if c.safety == "multiline_or_comment" {
                    #expect(cand.schemaIneligibleReason == "multiline")
                } else if c.safety == "unsafe_try_await" {
                    #expect(cand.schemaIneligibleReason == "unsafe-expr")
                }
            }
        }
    }
}

@Test func sharedExpressionLiteralsCompileRunAndTrackActivationWithoutSourceBuilds() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v099-expr-schema-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"]),
        ]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    import Foundation

    @MainActor
    public struct Geometry {
        public static func pointX() -> Double {
            let offset: Double = 0.4
            return offset
        }

        public static func label() -> String {
            return "wing"
        }

        public static func enabled() -> Bool {
            return true
        }

        public static func deadFloat() -> Double {
            return 0.75
        }
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Geometry.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo

    @Test @MainActor func geometryChecks() {
        #expect(Geometry.pointX() == 0.4)
        #expect(Geometry.label() == "wing")
        #expect(Geometry.enabled() == true)
    }
    """.write(to: project.appendingPathComponent("Tests/DemoTests/GeometryTests.swift"), atomically: true, encoding: .utf8)

    var config = Configuration(project: project, swift: v099SwiftDriver)
    config.full = true
    config.deterministic = true
    config.rules = ["float-literal", "string-empty", "boolean-literal"]

    let report = try Campaign.run(config)
    #expect(report.stats.sourceRuns == 0, "All MainActor literal mutations should run via shared schema")
    #expect(report.stats.builds == 2, "Expected only baseline + shared build")
    let killed = report.findings.filter { $0.status == .killed }
    let unreached = report.findings.filter { $0.status == .unreached }
    #expect(killed.count == 4, "0.4->0.0, 0.4->1.0, wing->\"\", true->false should all be killed")
    #expect(unreached.count == 2, "0.75->0.0 and 0.75->1.0 should be observed unreached without replay")

    // Verify parallel shared replay (--workers 2) matches --workers 1 verdicts.
    var parallelConfig = config
    parallelConfig.workers = 2
    let parallelReport = try Campaign.run(parallelConfig)
    #expect(parallelReport.stats.sourceRuns == 0)
    let singleByID = Dictionary(uniqueKeysWithValues: report.findings.map { ($0.candidate.id, $0.status) })
    let parallelByID = Dictionary(uniqueKeysWithValues: parallelReport.findings.map { ($0.candidate.id, $0.status) })
    #expect(singleByID == parallelByID)
}

@Test func simulatorPoolClonesCleansUpOnFailureAndNeverDeletesBase() throws {
    let base = SimulatorDevice(udid: "BASE-UDID-1", name: "iPhone 17", state: "Booted", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0")
    let other = SimulatorDevice(udid: "OTHER-UDID-2", name: "iPhone 17", state: "Shutdown", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-25-0")

    // 1. workers == 1 and macOS never clone.
    let client1 = MockSimulatorClient(devices: [base, other])
    let single = try SimulatorPool.prepare(destination: "platform=iOS Simulator,id=BASE-UDID-1", workers: 1, client: client1)
    #expect(single.destinations == ["platform=iOS Simulator,id=BASE-UDID-1"])
    single.cleanup()
    #expect(client1.deletions.isEmpty)

    let macPool = try SimulatorPool.prepare(destination: "platform=macOS", workers: 3, client: client1)
    #expect(macPool.destinations.count == 3)
    #expect(macPool.destinations.allSatisfy { $0 == "platform=macOS" })
    macPool.cleanup()
    #expect(client1.deletions.isEmpty)

    // 2. workers == 3 clones 2 devices, resolves name -> booted base, and cleans up only clones.
    let client2 = MockSimulatorClient(devices: [base, other])
    let pool = try SimulatorPool.prepare(destination: "platform=iOS Simulator,name=iPhone 17", workers: 3, client: client2, runID: "RUN1")
    let clone1 = "00000000-0000-0000-0000-000000000001"
    let clone2 = "00000000-0000-0000-0000-000000000002"
    #expect(pool.destinations == [
        "platform=iOS Simulator,id=BASE-UDID-1",
        "platform=iOS Simulator,id=\(clone1)",
        "platform=iOS Simulator,id=\(clone2)",
    ])
    let leftover2 = pool.cleanup()
    #expect(leftover2.isEmpty)
    // Idempotent second cleanup
    #expect(pool.cleanup().isEmpty)
    #expect(Set(client2.deletions) == [clone1, clone2])
    #expect(!client2.deletions.contains("BASE-UDID-1"))
    #expect(client2.devices.contains { $0.udid == "BASE-UDID-1" })

    // 3. Failure mid-clone (with orphan created before error) cleans up both registered and orphan clones, never base.
    let client3 = MockSimulatorClient(devices: [base])
    client3.failOnCloneIndex = 2
    client3.orphanOnFail = true
    #expect(throws: TMTError.self) {
        _ = try SimulatorPool.prepare(destination: "platform=iOS Simulator,id=BASE-UDID-1", workers: 3, client: client3, runID: "RUN2")
    }
    #expect(Set(client3.deletions) == [clone1, clone2])
    #expect(!client3.deletions.contains("BASE-UDID-1"))
    #expect(client3.devices.contains { $0.udid == "BASE-UDID-1" })

    // 4. Delete retry recovers transient failure; persistent failure surfaces remaining UDIDs.
    let client4 = MockSimulatorClient(devices: [base])
    client4.failDeleteRemainingByUDID[clone1] = 1
    let pool4 = try SimulatorPool.prepare(destination: "platform=iOS Simulator,id=BASE-UDID-1", workers: 2, client: client4, runID: "RUN4")
    #expect(pool4.cleanup().isEmpty)
    #expect(client4.deletions == [clone1])

    let client5 = MockSimulatorClient(devices: [base])
    client5.failDeleteRemainingByUDID[clone1] = 5
    let pool5 = try SimulatorPool.prepare(destination: "platform=iOS Simulator,id=BASE-UDID-1", workers: 2, client: client5, runID: "RUN5")
    #expect(pool5.cleanup() == [clone1])

    // 5. Strict OS version matching (18.1 must NOT match 18.10; latest picks 18.10 over 18.9) and physical device rejection.
    let ios189 = SimulatorDevice(udid: "IOS-18-9", name: "iPhone 17", state: "Shutdown", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-18-9")
    let ios1810 = SimulatorDevice(udid: "IOS-18-10", name: "iPhone 17", state: "Shutdown", isAvailable: true, runtime: "com.apple.CoreSimulator.SimRuntime.iOS-18-10")
    #expect(SimulatorPool.resolveBaseDevice(parsed: ParsedDestination("platform=iOS Simulator,name=iPhone 17,OS=18.1"), devices: [ios189, ios1810]) == nil)
    #expect(SimulatorPool.resolveBaseDevice(parsed: ParsedDestination("platform=iOS Simulator,name=iPhone 17,OS=latest"), devices: [ios189, ios1810])?.udid == "IOS-18-10")
    #expect(throws: TMTError.self) {
        _ = try SimulatorPool.prepare(destination: "platform=iOS,id=PHYSICAL-DEVICE", workers: 2, client: client1)
    }
}

@Test func skipSiblingsExpressionAndStatementAndMinScoreRejection() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v099-siblings-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"]),
        ]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public struct Point {
        public let x: Double
        public let y: Double
        public init(x: Double, y: Double) { self.x = x; self.y = y }
    }

    public func samplePoint() -> Point {
        return Point(x: 0.4, y: 0.6)
    }

    public func checkedValue() -> Double {
        return 0.8
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Coords.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo

    @Test func coordsSmoke() {
        _ = samplePoint()
        #expect(checkedValue() == 0.8)
    }
    """.write(to: project.appendingPathComponent("Tests/DemoTests/CoordsTests.swift"), atomically: true, encoding: .utf8)

    // 1. --skip-siblings with --min-score must be rejected.
    var rejected = Configuration(project: project, swift: v099SwiftDriver)
    rejected.skipSiblings = .expression
    rejected.minScore = 80
    #expect(throws: TMTError.self) {
        _ = try Campaign.run(rejected)
    }

    // 2. Expression mode: 0.4 has 2 mutations (0.0, 1.0) -> 1 survives, 1 skipped;
    //    0.6 is a separate expression on the same statement -> 1 survives, 1 skipped;
    //    0.8 is killed -> neither mutation skipped.
    var exprConfig = Configuration(project: project, swift: v099SwiftDriver)
    exprConfig.full = true
    exprConfig.rules = ["float-literal"]
    exprConfig.skipSiblings = .expression
    let exprReport = try Campaign.run(exprConfig)
    #expect(exprReport.stats.siblingSkipped == 2)
    #expect(exprReport.findings.filter { $0.evidence == "sibling-survivor" }.count == 2)
    #expect(exprReport.findings.filter { $0.status == .killed }.count == 2)
    #expect(exprReport.findings.filter { $0.status == .survivor }.count == 2)

    // 3. Statement mode: 0.4 and 0.6 are in the same statement -> 1 survives, 3 skipped;
    //    0.8 is killed -> 2 killed.
    var stmtConfig = Configuration(project: project, swift: v099SwiftDriver)
    stmtConfig.full = true
    stmtConfig.rules = ["float-literal"]
    stmtConfig.skipSiblings = .statement
    stmtConfig.checkpoint = root.appendingPathComponent("siblings.jsonl")
    let stmtReport = try Campaign.run(stmtConfig)
    #expect(stmtReport.stats.siblingSkipped == 3)
    #expect(stmtReport.findings.filter { $0.evidence == "sibling-survivor" }.count == 3)
    #expect(stmtReport.findings.filter { $0.status == .killed }.count == 2)
    #expect(stmtReport.findings.filter { $0.status == .survivor }.count == 1)
    let text = String(decoding: try Reporting.report(stmtReport, as: .text), as: UTF8.self)
    #expect(text.contains("Sibling skipped 3 (partial evaluation)"))

    let skipped = try #require(stmtReport.findings.first { $0.evidence == "sibling-survivor" })
    let c = skipped.candidate
    let entry = BaselineEntry(id: c.id, file: c.file, line: c.line, rule: c.rule, before: c.before, after: c.after, reason: "accepted earlier")
    for scoped in [true, false] {
        let merged = try Reporting.mergedBaseline(stmtReport, existingEntries: [entry], isScoped: scoped)
        #expect(merged.removed == 0 && merged.preservedOutOfScope == 1)
        #expect(String(decoding: merged.data, as: UTF8.self).contains(entry.reason))
    }
    #expect(try Reporting.mergedBaseline(stmtReport, existingEntries: [entry], isScoped: false, replace: true).removed == 1)

    stmtConfig.reportOnly = true
    let restored = try Campaign.run(stmtConfig)
    #expect(restored.stats.siblingSkipped == 3)
    #expect(restored.stats.resumed == 3)
    #expect(restored.findings.first { $0.candidate.id == c.id }?.detail == skipped.detail)
    #expect(restored.exitCode == stmtReport.exitCode)

    let owner = try #require(stmtReport.findings.first { $0.status == .survivor })
    stmtConfig.baselineIDs = [owner.candidate.id]
    let stale = try Campaign.run(stmtConfig)
    #expect(stale.exitCode == 3)
    #expect(stale.stats.unevaluated == 3 && stale.stats.siblingSkipped == nil)
    #expect(stale.findings.filter { $0.status == .error && $0.detail?.contains(owner.candidate.id) == true }.count == 3)

    stmtConfig.reportOnly = false
    stmtConfig.resume = true
    let resumed = try Campaign.run(stmtConfig)
    #expect(resumed.stats.resumed == 3)
    #expect(resumed.stats.siblingSkipped == 2)
    #expect(resumed.remainingGaps == 1)

    // Both survivors are now visible. The second one still justifies its two skips.
    stmtConfig.resume = false
    stmtConfig.reportOnly = true
    stmtConfig.baselineIDs = []
    let both = try Campaign.run(stmtConfig)
    #expect(both.exitCode == 2 && both.stats.unevaluated == nil)
    #expect(both.remainingGaps == 2 && both.stats.siblingSkipped == 2)
    stmtConfig.baselineIDs = Set(resumed.findings.filter { $0.status.gap }.map(\.candidate.id))
    #expect(try Campaign.run(stmtConfig).exitCode == 3)
}

@Test func configParsingAndIneligibleReasonReportingAndVersionSync() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v099-config-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    let toml = root.appendingPathComponent("tmt.toml")
    try """
    workers = 3
    skip_siblings = "statement"

    [xcode]
    workers = 4
    skip_siblings = "expression"
    """.write(to: toml, atomically: true, encoding: .utf8)

    let loaded = try ProjectConfig.load(from: toml)
    #expect(loaded.workers == 3)
    #expect(loaded.skipSiblings == .statement)
    let xcodeResolved = loaded.resolved(forXcode: true)
    #expect(xcodeResolved.workers == 4)
    #expect(xcodeResolved.skipSiblings == .expression)

    // Invalid workers / skip_siblings rejected
    let badWorkers = root.appendingPathComponent("bad-workers.toml")
    try "workers = 17\n".write(to: badWorkers, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badWorkers) }

    let badSiblings = root.appendingPathComponent("bad-siblings.toml")
    try "skip_siblings = \"line\"\n".write(to: badSiblings, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badSiblings) }

    // Report renders schemaIneligibleReasons and routeReason detail while preserving legacy routeReason
    let cand = Candidate(
        id: "c1", file: "A.swift", line: 10, column: 5, utf16Column: 5,
        endLine: 10, endUTF16Column: 10, rule: "remove-call", before: "foo()", after: "",
        suggestion: nil, suppression: nil, expression: nil, likelyEquivalent: nil,
        start: 0, end: 5, schema: nil, schemaIneligibleReason: "rule-unsupported"
    )
    let finding = Finding(cand, .survivor, "source-replay", routeReason: "no-shared-schema")
    var stats = RunStats()
    stats.sourceRoutes = ["no-shared-schema": 1]
    stats.schemaIneligibleReasons = ["rule-unsupported": 1]
    let report = Report(findings: [finding], stats: stats, elapsedSeconds: 1.0, minScore: nil)
    let text = String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
    #expect(text.contains("Source route  no-shared-schema (rule-unsupported)"))
    #expect(text.contains("Schema ineligible  rule-unsupported=1"))

    // Version sync check
    #expect(TMTVersion.current == "0.11.0")
}

@Test func reviewFixesDefaultArgsLocalizedStringsDeterministicOverlapAndAuditRejection() throws {
    // 1. Default parameter values and SwiftUI LocalizedStringKey calls must not use expression schema.
    let source = """
    public func greet(_ scale: Double = 0.5) -> String {
        let _ = Text("welcome_title")
        if true { return "ok" }
        return "done"
    }
    public func leftLit(_ x: Int) -> Bool { return 10 < x }
    """
    let candidates = try Scanner.scan(file: "Guards.swift", source: source, full: true)
    let defaultArg = try #require(candidates.first { $0.rule == "float-literal" && $0.before == "0.5" })
    #expect(defaultArg.schema == nil)
    #expect(defaultArg.schemaIneligibleReason == "default-argument")

    let localized = try #require(candidates.first { $0.rule == "string-empty" && $0.before == "\"welcome_title\"" })
    #expect(localized.schema == nil)
    #expect(localized.schemaIneligibleReason == "localized-string-risk")

    // 2. Deterministic overlap tie-break: `10 < x` keeps the enclosing `.comparison` schema over the leading `10` `.expression` schema.
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory.appendingPathComponent("tmt-v099-tiebreak-\(UUID().uuidString)", isDirectory: true)
    try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: tmp) }
    let fileURL = tmp.appendingPathComponent("Guards.swift")
    try source.write(to: fileURL, atomically: true, encoding: .utf8)
    let lane = Lane(root: tmp, checkout: tmp, project: tmp, build: tmp.appendingPathComponent("build"))
    let srcFile = SourceFile(path: "Guards.swift", text: source)
    let applied = try Instrumentation.applyDetailed(candidates: candidates, sources: ["Guards.swift": srcFile], to: lane)
    let leftComp = try #require(candidates.first { $0.line == 6 && $0.rule == "comparison-boundary" })
    #expect(applied.variants[leftComp.id] != nil, "Enclosing comparison site on `10 < x` must win deterministically")
    let leadingLit = try #require(candidates.first { $0.line == 6 && $0.rule == "integer-literal" && $0.before == "10" })
    #expect(applied.overlappingIDs.contains(leadingLit.id), "Leading literal sharing start offset must be recorded as overlapping-site")

    // 3. --skip-siblings + --audit must be rejected.
    var badAudit = Configuration(project: tmp, swift: v099SwiftDriver)
    badAudit.skipSiblings = .expression
    badAudit.audit = true
    #expect(throws: TMTError.self) { _ = try Campaign.run(badAudit) }
}

@Test func buildClassifierFailedLinesAndSiteLevelRecoveryKeepOtherSitesShared() throws {
    let projectRoot = URL(fileURLWithPath: "/tmp/demo-proj")
    let compilerOutput = """
    /tmp/demo-proj/Sources/Demo/Foo.swift:12:20: error: cannot convert value of type 'String' to expected argument type 'StaticString'
    /tmp/demo-proj/Sources/Demo/Foo.swift:18:5: warning: unused variable
    /tmp/demo-proj/Sources/Demo/Bar.swift:7:11: error: ambiguous use of operator
    """
    let failed = BuildClassifier.failedLines(in: compilerOutput, projectRoot: projectRoot, candidates: ["Sources/Demo/Foo.swift", "Sources/Demo/Bar.swift"])
    #expect(failed["Sources/Demo/Foo.swift"] == [12])
    #expect(failed["Sources/Demo/Bar.swift"] == [7])

    // End-to-end site-level recovery: one StaticString-taking helper causes shared-build error on its site,
    // while another literal in the SAME file stays in the shared bundle after site-level retry.
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-v099-site-retry-\(UUID().uuidString)", isDirectory: true)
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Demo"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Tests/DemoTests"), withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"]),
        ]
    )
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func overloaded(_ x: Float) -> Int { 1 }
    public func overloaded(_ x: Double) -> Int { 2 }
    public func runBoth() -> (Int, Double) {
        let a = overloaded(0.5)
        let b: Double = 0.25
        return (a, b)
    }
    """.write(to: project.appendingPathComponent("Sources/Demo/Mixed.swift"), atomically: true, encoding: .utf8)

    try """
    import Testing
    @testable import Demo

    @Test func mixedChecks() {
        let (a, b) = runBoth()
        #expect(a == 2)
        #expect(b == 0.25)
    }
    """.write(to: project.appendingPathComponent("Tests/DemoTests/MixedTests.swift"), atomically: true, encoding: .utf8)

    var config = Configuration(project: project, swift: v099SwiftDriver)
    config.full = true
    config.rules = ["float-literal"]
    let report = try Campaign.run(config)
    #expect(report.findings.count == 4)
    // 0.25 -> 0.0 and 0.25 -> 1.0 stay in the shared bundle; if 0.5 causes an overload ambiguity error,
    // site-level retry drops only the 0.5 site instead of the whole file.
    #expect(report.stats.mutationReplays >= 2, "Expected at least the 0.25 site (2 variants) to stay in shared replay")
    #expect(report.findings.filter { $0.candidate.before == "0.25" }.allSatisfy { $0.status == .killed })
}
