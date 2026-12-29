import Foundation
internal import SwiftParser
internal import SwiftSyntax

struct Variant: Sendable {
    let candidate: Candidate
    let selector: Int
    let site: String
    /// Position of the edit among those whose results the site compares with the original.
    var probe: Int? = nil
}

private final class TraceHazardVisitor: SyntaxVisitor {
    private static let types: Set<String> = ["Process", "NSTask", "Subprocess", "Subprocesses", "NSWorkspace", "NSUserUnixTask"]
    private static let functions: Set<String> = [
        "posix_spawn", "posix_spawnp", "fork", "vfork", "execl", "execle", "execlp", "execv", "execve", "execvp",
        "execvpe", "fexecve", "execveat", "system", "popen", "unsetenv", "setenv", "putenv", "clearenv", "dlsym"
    ]
    private static let modules: Set<String> = ["Darwin", "Glibc", "Musl", "Foundation", "SwiftGlibc", "CSystem"]
    private(set) var found = false

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        if let call = node.calledExpression.as(DeclReferenceExprSyntax.self) {
            found = found || Self.functions.contains(call.baseName.text)
        } else if let member = node.calledExpression.as(MemberAccessExprSyntax.self),
                  let base = member.base?.as(DeclReferenceExprSyntax.self), Self.modules.contains(base.baseName.text) {
            found = found || Self.functions.contains(member.declName.baseName.text)
        }
        return found ? .skipChildren : .visitChildren
    }

    override func visit(_ node: DeclReferenceExprSyntax) -> SyntaxVisitorContinueKind {
        found = found || Self.types.contains(node.baseName.text)
        return .skipChildren
    }

    override func visit(_ node: IdentifierTypeSyntax) -> SyntaxVisitorContinueKind {
        found = found || Self.types.contains(node.name.text)
        return found ? .skipChildren : .visitChildren
    }

    override func visit(_ node: MemberTypeSyntax) -> SyntaxVisitorContinueKind {
        found = found || Self.types.contains(node.name.text)
        return found ? .skipChildren : .visitChildren
    }

    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind {
        if node.macroName.text == "expect" || node.macroName.text == "require" {
            found = found || node.arguments.contains { $0.label?.text == "processExitsWith" || $0.label?.text == "exitsWith" }
        }
        return found ? .skipChildren : .visitChildren
    }
}

struct Observations: Sendable {
    let root: URL
    let events: Set<String>

    init(path: URL) {
        root = path
        events = Set((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? [])
    }

    /// Written by the tool before a control run. It only verifies that the directory is writable.
    static let readyMarker = "trace-ready"

    static func arm(_ directory: URL) throws {
        guard FileManager.default.createFile(atPath: directory.appendingPathComponent(readyMarker).path, contents: nil) else {
            throw TMTError("Could not write the trace directory: \(directory.path)")
        }
    }

    /// Whether the trace arrived at all. An empty one can still mean that the code ran in a process without the trace settings.
    var isUsable: Bool { !events.isEmpty }
    var hasReachEvents: Bool { events.contains { $0.hasPrefix("r-") } }

    /// A trace from a known site is usable across linked modules unless local code may isolate the runtime.
    func coversTargets(_ inventory: SwiftPMInventory?, project: URL, variants: [String: Variant],
                       compiledXcodeSources: Set<String>, swift: String = "swift") -> Bool {
        guard inventory == nil || events.contains(Self.readyMarker),
              variants.values.contains(where: { reached($0.site) }) else { return false }
        if let inventory {
            var visited = Set<String>()
            return Self.coversPackage(inventory, at: project, root: project, swift: swift, visited: &visited)
        }
        // SwiftFileList omits Objective-C and C helpers, including inline functions in headers.
        var paths = compiledXcodeSources
        var failed = false
        guard let files = FileManager.default.enumerator(at: project, includingPropertiesForKeys: nil,
            errorHandler: { _, _ in failed = true; return false }) else { return false }
        let extensions: Set<String> = ["m", "mm", "c", "cc", "cpp", "cxx", "h", "hh", "hpp", "hxx"]
        for case let file as URL in files where extensions.contains(file.pathExtension.lowercased()) {
            guard let relative = Workspace.relative(file, to: project) else { return false }
            paths.insert(relative)
        }
        return !failed && !Self.hasTraceHazard(in: paths, project: project)
    }

    /// Keep dependency sources out of mutation selection. Only inspect packages within the snapshot.
    private static func coversPackage(_ package: SwiftPMInventory, at project: URL, root: URL, swift: String,
                                      visited: inout Set<String>) -> Bool {
        guard visited.insert(Workspace.canonical(project).path).inserted else { return true }
        guard !hasTraceHazard(in: package.paths(includeTestTargets: true), project: project) else { return false }
        for dependency in package.dependencies ?? [] {
            guard let path = dependency.path else {
                if dependency.type?.lowercased() == "filesystem" { return false }
                continue
            }
            let child = Workspace.canonical(URL(fileURLWithPath: path, relativeTo: project))
            guard Workspace.relative(child, to: root) != nil else { return false }
            if visited.contains(child.path) { continue }
            guard let inventory = try? SwiftPMInventory.load(driver: swift, project: child),
                  coversPackage(inventory, at: child, root: root, swift: swift, visited: &visited) else { return false }
        }
        return true
    }

    private static func hasTraceHazard(in paths: Set<String>, project: URL) -> Bool {
        for path in paths {
            let file = project.appendingPathComponent(path)
            guard Workspace.relative(Workspace.canonical(file), to: project) != nil,
                  (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let text = try? String(contentsOf: file, encoding: .utf8) else { return true }
            if file.pathExtension == "swift" {
                let visitor = TraceHazardVisitor(viewMode: .sourceAccurate)
                visitor.walk(Parser.parse(source: text))
                if visitor.found { return true }
            } else {
                let pattern = #"\b(?:NSTask|NSWorkspace|NSUserUnixTask)\b|\b(?:posix_spawnp?|v?fork|exec[lv]p?e?|system|popen|unsetenv|setenv|putenv|clearenv|dlsym)\s*\("#
                if text.range(of: pattern, options: .regularExpression) != nil { return true }
            }
        }
        return false
    }

    func reached(_ site: String) -> Bool { events.contains("r-\(site)") }
    func activated(_ selector: Int) -> Bool { events.contains("a-\(selector)") }
    func diverged(_ site: String) -> Bool { events.contains("d-\(site)") }
    /// Whether some recorded operands gave another result with the edit.
    func distinguished(_ site: String, probe: Int) -> Bool { events.contains("x-\(site)-\(probe)") }
    /// Whether the edit has another type in the source than in the shared build, so that only a build of its own can judge it.
    func changesType(_ candidate: Candidate, site: String) -> Bool {
        guard candidate.schema?.resolvedKind == .coalesce, candidate.rule == "null-fallback" else { return false }
        return events.contains(candidate.after.hasSuffix(")!") ? "k-\(site)-force" : "k-\(site)-right")
    }
    func results(_ site: String) -> Set<Bool> {
        Set([false, true].filter { events.contains("v-\(site)-\($0 ? 1 : 0)") })
    }
    func integer(_ site: String) -> Set<String> {
        Set(["below", "left", "equal", "right", "above"].filter { events.contains("i-\(site)-\($0)") })
    }
    func hasNonInt(_ site: String) -> Bool {
        events.contains("i-\(site)-non-int")
    }
    func logical(_ site: String) -> Set<String> {
        Set(["0", "10", "11", "1", "01", "00"].filter { events.contains("l-\(site)-\($0)") })
    }
    func integerResults(_ site: String) -> Set<String> {
        Set(["0", "1", "m1", "other"].filter { events.contains("iv-\(site)-\($0)") })
    }
    func marginOverflows(_ site: String, lowered: Bool) -> Bool {
        events.contains(lowered ? "i-\(site)-ovf-lo" : "i-\(site)-ovf-hi")
    }
    func nearestBounds(_ site: String) -> (below: Int?, equal: Bool, above: Int?)? {
        let exact = "m-\(site)"
        let prefix = "m-\(site)-"
        let files = events.filter { $0 == exact || $0.hasPrefix(prefix) }.sorted()
        guard !files.isEmpty else { return nil }
        var below: Int?
        var equal = false
        var above: Int?
        var anyValid = false
        for file in files {
            guard let raw = try? String(contentsOf: root.appendingPathComponent(file), encoding: .utf8) else { return nil }
            let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false)
            guard parts.count == 3 else { return nil }
            let b = parts[0].isEmpty ? nil : Int(parts[0])
            let a = parts[2].isEmpty ? nil : Int(parts[2])
            if (!parts[0].isEmpty && b == nil) || (!parts[2].isEmpty && a == nil) { return nil }
            anyValid = true
            if let b, below.map({ b > $0 }) ?? true { below = b }
            if parts[1] == "1" { equal = true }
            if let a, above.map({ a < $0 }) ?? true { above = a }
        }
        return anyValid ? (below, equal, above) : nil
    }
    func nearestSummary(_ site: String, relative: Bool) -> String? {
        guard let bounds = nearestBounds(site) else { return nil }
        var values: [String] = []
        if let below = bounds.below { values.append(String(below)) }
        if bounds.equal { values.append(relative ? "0" : "equal") }
        if let above = bounds.above { values.append(String(above)) }
        guard !values.isEmpty else { return nil }
        let label = relative ? "nearest observed lhs - rhs" : "nearest observed values"
        return "\(label): \(values.joined(separator: ", "))"
    }

    static func merge(_ directories: [URL], into target: URL) throws -> Observations {
        let fm = FileManager.default
        if !fm.fileExists(atPath: target.path) {
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
        }
        for (index, dir) in directories.enumerated() {
            let entries = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            for entry in entries {
                if entry.hasPrefix("m-") {
                    let src = dir.appendingPathComponent(entry)
                    let dst = target.appendingPathComponent("\(entry)-\(index)")
                    if let data = try? Data(contentsOf: src) {
                        try data.write(to: dst, options: .atomic)
                    }
                } else {
                    let dst = target.appendingPathComponent(entry).path
                    if !fm.fileExists(atPath: dst) {
                        _ = fm.createFile(atPath: dst, contents: nil)
                    }
                }
            }
        }
        return Observations(path: target)
    }
}

enum ObservationDecision: Equatable, Sendable {
    case inputGap(String)
    case distinguished
    case uncertified
}

struct CanonicalComparison: Hashable, Sendable {
    let site: String
    let op: String
    let threshold: Int
}

enum Observation {
    static func distinguishingBucket(for candidate: Candidate) -> String? {
        guard let buckets = distinguishingBuckets(for: candidate), buckets.count == 1 else { return nil }
        return buckets.first
    }

    static func distinguishingBuckets(for candidate: Candidate) -> Set<String>? {
        guard let site = candidate.schema, site.threshold != nil || site.rightOperand != nil else { return nil }
        if candidate.rule == "comparison-boundary" { return ["equal"] }
        if candidate.rule == "comparison-operator" {
            return operatorDiffBuckets(from: site.comparisonOperator, to: candidate.after)
        }
        if candidate.rule == "comparison-margin" {
            let lowered = candidate.after.hasSuffix(" - 1)")
            let raised = candidate.after.hasSuffix(" + 1)")
            guard lowered || raised else { return nil }
            switch site.comparisonOperator {
            case "<", ">=": return [lowered ? "left" : "equal"]
            case "<=", ">": return [lowered ? "equal" : "right"]
            default: return nil
            }
        }
        guard candidate.rule == "integer-threshold", let rhs = site.threshold,
              let value = Int64(rhs.replacingOccurrences(of: "_", with: "")), let alternative = Int64(candidate.after) else {
            return nil
        }
        switch site.comparisonOperator {
        case "<", ">=": return [alternative < value ? "left" : "equal"]
        case "<=", ">": return [alternative < value ? "equal" : "right"]
        default: return nil
        }
    }

    static func operatorDiffBuckets(from original: String, to mutated: String) -> Set<String>? {
        func truth(_ op: String) -> (Bool, Bool, Bool)? {
            switch op {
            case "<": (true, false, false)
            case "<=": (true, true, false)
            case ">": (false, false, true)
            case ">=": (false, true, true)
            case "==": (false, true, false)
            case "!=": (true, false, true)
            default: nil
            }
        }
        guard let a = truth(original), let b = truth(mutated) else { return nil }
        var buckets: Set<String> = []
        if a.0 != b.0 { buckets.formUnion(["below", "left"]) }
        if a.1 != b.1 { buckets.insert("equal") }
        if a.2 != b.2 { buckets.formUnion(["right", "above"]) }
        return buckets.isEmpty ? nil : buckets
    }

    static func canonicalComparison(for candidate: Candidate, siteKey: String) -> CanonicalComparison? {
        guard let site = candidate.schema, site.resolvedKind == .comparison,
              let rhsText = site.threshold,
              let rhs = Int(rhsText.replacingOccurrences(of: "_", with: "")) else { return nil }
        let op: String
        let threshold: Int
        switch candidate.rule {
        case "comparison-boundary", "comparison-negation", "comparison-operator":
            op = candidate.after
            threshold = rhs
        case "condition-negation":
            let complements = ["<": ">=", "<=": ">", ">": "<=", ">=": "<", "==": "!=", "!=": "=="]
            guard let comp = complements[site.comparisonOperator] else { return nil }
            op = comp
            threshold = rhs
        case "integer-threshold", "integer-literal":
            guard let alt = Int(candidate.after.replacingOccurrences(of: "_", with: "")) else { return nil }
            op = site.comparisonOperator
            threshold = alt
        default:
            return nil
        }
        switch op {
        case ">":
            let (next, overflow) = threshold.addingReportingOverflow(1)
            return overflow ? CanonicalComparison(site: siteKey, op: ">", threshold: threshold)
                            : CanonicalComparison(site: siteKey, op: ">=", threshold: next)
        case "<=":
            let (next, overflow) = threshold.addingReportingOverflow(1)
            return overflow ? CanonicalComparison(site: siteKey, op: "<=", threshold: threshold)
                            : CanonicalComparison(site: siteKey, op: "<", threshold: next)
        case "<", ">=", "==", "!=":
            return CanonicalComparison(site: siteKey, op: op, threshold: threshold)
        default:
            return nil
        }
    }

    static func evaluate(candidate: Candidate, siteKey: String, observations: Observations,
                         assumeStandardIntegerOperators: Bool, replayFallback: Bool = false,
                         probe: Int? = nil) -> ObservationDecision {
        guard let site = candidate.schema else { return .uncertified }
        let kind = site.resolvedKind
        let prefix = replayFallback ? "No baseline test" : "No test"

        // 0. Sites that compare the result of the edit with the original for every recorded value
        if kind.recordsDifferences, let probe {
            guard observations.reached(siteKey), !observations.events.contains("u-\(siteKey)") else { return .uncertified }
            if observations.distinguished(siteKey, probe: probe) { return .distinguished }
            let change = candidate.rule == "integer-threshold" ? "the bound \(candidate.after)" : "`\(candidate.after)`"
            return .inputGap("\(prefix) used operands for which \(change) gives another result.")
        }

        // 1. Integer comparison rules
        if kind == .comparison, site.threshold != nil || site.rightOperand != nil {
            let operands = observations.integer(siteKey)
            let isPureInt = assumeStandardIntegerOperators && !operands.isEmpty && !observations.hasNonInt(siteKey)
            if isPureInt {
                if let buckets = distinguishingBuckets(for: candidate) {
                    let marginOverflow = candidate.rule == "comparison-margin" &&
                        observations.marginOverflows(siteKey, lowered: candidate.after.hasSuffix(" - 1)"))
                    if !marginOverflow {
                        if operands.isDisjoint(with: buckets) {
                            let isRelative = site.rightOperand != nil
                            let nearest = observations.nearestSummary(siteKey, relative: isRelative)
                            let detail = nearest.map { "\(prefix) exercised the distinguishing integer input (\($0))." } ??
                                "\(prefix) exercised the distinguishing integer input."
                            return .inputGap(detail)
                        }
                        return .distinguished
                    }
                } else if candidate.rule == "integer-literal", let rhsText = site.threshold,
                          let rhs = Int(rhsText.replacingOccurrences(of: "_", with: "")),
                          let alt = Int(candidate.after.replacingOccurrences(of: "_", with: "")),
                          alt != rhs,
                          let bounds = observations.nearestBounds(siteKey) {
                    let decision = evaluateIntegerLiteralInterval(op: site.comparisonOperator, rhs: rhs, alt: alt, bounds: bounds)
                    if let distinguished = decision {
                        if !distinguished {
                            let nearest = observations.nearestSummary(siteKey, relative: false)
                            let detail = nearest.map { "\(prefix) exercised an integer input between \(min(rhs, alt)) and \(max(rhs, alt)) (\($0))." } ??
                                "\(prefix) exercised an integer input distinguishing \(rhs) from \(alt)."
                            return .inputGap(detail)
                        }
                        return .distinguished
                    }
                }
            }
        }

        // 2. Boolean constant replacements (condition-constant, comparison-constant, Bool return-value)
        if ["condition-constant", "comparison-constant", "return-value", "guard-outcome"].contains(candidate.rule),
           (candidate.after == "true" || candidate.after == "false"),
           kind != .scalarInt, kind != .ternary, kind != .nilCoalescing {
            let results = observations.results(siteKey)
            guard !results.isEmpty else { return .uncertified }
            let pure: Bool
            switch kind {
            case .comparison:
                pure = assumeStandardIntegerOperators && !observations.integer(siteKey).isEmpty && !observations.hasNonInt(siteKey)
            case .logical:
                pure = site.pureLeft == true && site.pureRight == true
            case .booleanCondition:
                pure = site.pureLeft == true
            default:
                pure = false
            }
            if pure {
                let needed = candidate.after == "false"
                if !results.contains(needed) {
                    return .inputGap("\(prefix) observed \(needed) for this pure boolean expression.")
                }
                return .distinguished
            }
        }

        // 3. Logical operator and operand rules
        if kind == .logical || kind == .shortCircuit, candidate.rule == "logical-operator" || candidate.rule == "logical-operand" {
            let observed = observations.logical(siteKey)
            guard !observed.isEmpty else { return .uncertified }
            let op = site.comparisonOperator
            let check: (pure: Bool, buckets: Set<String>, label: String)?
            if candidate.rule == "logical-operator" {
                if op == "&&" {
                    check = (site.pureRight == true, ["0", "10"], "false on either operand of &&")
                } else if op == "||" {
                    check = (site.pureRight == true, ["1", "01"], "true on either operand of ||")
                } else { check = nil }
            } else {
                let keptLeft = site.leftText.map { candidate.after == "(\($0))" } ?? false
                let keptRight = site.rightText.map { candidate.after == "(\($0))" } ?? false
                if keptLeft && keptRight {
                    // Identical operands: keeping either operand is equivalent to a && a or a || a when pure.
                    check = (site.pureLeft == true && site.pureRight == true, [], "differing operands")
                } else if keptLeft {
                    check = op == "&&"
                        ? (site.pureRight == true, ["10"], "true && false")
                        : (site.pureRight == true, ["01"], "false || true")
                } else if keptRight {
                    check = op == "&&"
                        ? (site.pureLeft == true, ["0"], "false on the left operand of &&")
                        : (site.pureLeft == true, ["1"], "true on the left operand of ||")
                } else { check = nil }
            }
            if let check, check.pure {
                if observed.isDisjoint(with: check.buckets) {
                    return .inputGap("\(prefix) observed \(check.label).")
                }
                return .distinguished
            }
        }

        // 4. Ternary branch selection
        if kind == .ternary, candidate.rule == "ternary-branch", site.pureLeft == true {
            let results = observations.results(siteKey)
            guard !results.isEmpty else { return .uncertified }
            let alwaysThen = site.leftText.map { candidate.after == "(\($0))" } ?? false
            let alwaysElse = site.rightText.map { candidate.after == "(\($0))" } ?? false
            if alwaysThen && !alwaysElse {
                if !results.contains(false) {
                    return .inputGap("\(prefix) observed the ternary condition evaluating to false.")
                }
                return .distinguished
            }
            if alwaysElse && !alwaysThen {
                if !results.contains(true) {
                    return .inputGap("\(prefix) observed the ternary condition evaluating to true.")
                }
                return .distinguished
            }
        }

        // 5. Nil-coalescing fallback
        if kind == .nilCoalescing || kind == .coalesce, candidate.rule == "null-fallback" {
            let results = observations.results(siteKey)
            guard !results.isEmpty, !observations.changesType(candidate, site: siteKey) else { return .uncertified }
            if candidate.after.hasSuffix(")!") {
                // With a value on the left, both forms evaluate the left operand once and nothing else.
                return results.contains(false) ? .distinguished : .inputGap("\(prefix) observed nil on the left of ??.")
            }
            guard kind == .nilCoalescing ? site.pureLeft == true : site.leftHasEffects != true else { return .uncertified }
            if !results.contains(true) {
                return .inputGap("\(prefix) observed a non-nil left operand for ??.")
            }
            return .distinguished
        }

        // 6. Scalar Int return-value
        if kind == .scalarInt, candidate.rule == "return-value", assumeStandardIntegerOperators {
            let results = observations.integerResults(siteKey)
            guard !results.isEmpty else { return .uncertified }
            let tag: String? = switch candidate.after {
            case "0": "0"
            case "1": "1"
            case "-1": "m1"
            default: nil
            }
            if let tag {
                if results == [tag] {
                    return .inputGap("\(prefix) observed an integer return value different from \(candidate.after).")
                }
                return .distinguished
            }
        }

        return .uncertified
    }

    private static func evaluateIntegerLiteralInterval(
        op: String, rhs: Int, alt: Int, bounds: (below: Int?, equal: Bool, above: Int?)
    ) -> Bool? {
        if alt < rhs {
            switch op {
            case "<", ">=": return bounds.below.map { $0 >= alt } ?? false
            case "<=", ">": return bounds.equal || (bounds.below.map { $0 > alt } ?? false)
            case "==", "!=":
                if bounds.equal || bounds.below == alt { return true }
                if bounds.below == nil || bounds.below! < alt { return false }
                return nil
            default: return nil
            }
        } else {
            switch op {
            case "<", ">=": return bounds.equal || (bounds.above.map { $0 < alt } ?? false)
            case "<=", ">": return bounds.above.map { $0 <= alt } ?? false
            case "==", "!=":
                if bounds.equal || bounds.above == alt { return true }
                if bounds.above == nil || bounds.above! > alt { return false }
                return nil
            default: return nil
            }
        }
    }
}

struct InstrumentationResult: Sendable {
    let variants: [String: Variant]
    let files: [String: EmittedFile]
    let overlappingIDs: Set<String>
}

enum Instrumentation {
    static func apply(candidates: [Candidate], sources: [String: SourceFile], to lane: Lane) throws -> [String: Variant] {
        try applyDetailed(candidates: candidates, sources: sources, to: lane).variants
    }

    static func applyDetailed(candidates: [Candidate], sources: [String: SourceFile], to lane: Lane,
                              plan: SwitchingPlan = SwitchingPlan()) throws -> InstrumentationResult {
        var variants: [String: Variant] = [:]
        var emitted: [String: EmittedFile] = [:]
        var overlappingIDs: Set<String> = []
        var counter = 1
        let files = Dictionary(grouping: candidates.filter {
            $0.schema != nil && !plan.droppedIDs.contains($0.id) && plan.nonViable[$0.id] == nil
        }, by: \.file)
        for (index, file) in files.keys.sorted().enumerated() {
            guard let source = sources[file]?.text, let choices = files[file] else { continue }
            let excluded = plan.excludedSites[file] ?? []
            let groups = Dictionary(grouping: choices, by: { $0.schema! }).filter { !excluded.contains($0.key) }
                .map { (site: $0.key, options: $0.value) }
            let prefix = "__tmt_\(fingerprint([file, source]).prefix(12))"
            guard !source.contains(prefix) else { continue }
            let renderer = SiteRenderer(map: SourceMap(source), prefix: prefix, fileIndex: index, firstSelector: counter,
                                        written: plan.writtenSites[file] ?? [], probed: plan.probedIDs)
            let result = try DeepStack.run { try renderer.render(groups) }
            overlappingIDs.formUnion(renderer.overlappingIDs)
            counter = renderer.nextSelector
            guard let result else { continue }
            try FileTimes.write(Data(result.map.bytes), to: lane.source(file))
            emitted[file] = result
            variants.merge(renderer.variants) { first, _ in first }
        }
        return InstrumentationResult(variants: variants, files: emitted, overlappingIDs: overlappingIDs)
    }

    /// The runtime is called from any isolation, also in a module whose default isolation is the main actor. Compilers before
    /// 6.1 cannot mark a type `nonisolated`, and they have no default isolation either.
    static func runtime(prefix: String, siteNames: [String]) -> String {
        """
        \(runtimeImports)
        #if compiler(>=6.1)
        nonisolated \(runtimeSource)
        #else
        \(runtimeSource)
        #endif

        """.replacingOccurrences(of: "__PREFIX__", with: prefix)
            .replacingOccurrences(of: "__SITE_NAMES__", with: siteNames.map { "\"\($0)\"" }.joined(separator: ", "))
            .replacingOccurrences(of: "__SITE_COUNT__", with: String(siteNames.count))
    }

    private static let runtimeImports = """

    import Foundation
    #if canImport(Darwin)
    import Darwin
    #elseif canImport(Glibc)
    import Glibc
    #elseif canImport(Musl)
    import Musl
    #endif

    """

    private static let runtimeSource = #"""
    private enum __PREFIX__ {
        private static let environment = Foundation.ProcessInfo.processInfo.environment
        private static let active = environment["TMT_SWIFT_RUN_VARIANT"].flatMap(Swift.Int.init) ?? 0
        private static let directory = environment["TMT_SWIFT_RUN_TRACE"]
        private static let endpoint: (port: Swift.UInt16, token: Swift.String)? = {
            guard let raw = environment["TMT_SWIFT_RUN_TRACE_URL"],
                  let token = environment["TMT_SWIFT_RUN_TRACE_TOKEN"], !token.isEmpty else { return nil }
            let prefix = "http://127.0.0.1:"
            guard raw.hasPrefix(prefix) else { return nil }
            let rest = raw.dropFirst(prefix.count).split(separator: "/", maxSplits: 1).first ?? ""
            guard let port = Swift.UInt16(rest), port > 0 else { return nil }
            return (port, token)
        }()
        private static let state = State()
        private static let watching = environment["TMT_SWIFT_RUN_SITE"]
        private static var hasSink: Swift.Bool { endpoint != nil || directory != nil }
        static var tracksOperands: Swift.Bool { active == 0 && hasSink }

        private final class State: @unchecked Sendable {
            private let lock = Foundation.NSLock()
            private var emitted: Swift.Set<Swift.String> = []
            private var nearest: [Swift.String: (below: Swift.Int?, equal: Swift.Bool, above: Swift.Int?)] = [:]

            private func postHTTP(_ body: Swift.String, port: Swift.UInt16, token: Swift.String) -> Swift.Bool {
                #if os(Linux)
                let streamType = Swift.Int32(SOCK_STREAM.rawValue)
                let sendFlags = Swift.Int32(MSG_NOSIGNAL)
                #else
                let streamType = SOCK_STREAM
                let sendFlags: Swift.Int32 = 0
                #endif
                let fd = socket(AF_INET, streamType, 0)
                guard fd >= 0 else { return false }
                defer { _ = close(fd) }
                #if canImport(Darwin)
                var one: Swift.Int32 = 1
                _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(Swift.MemoryLayout<Swift.Int32>.size))
                #endif
                var tv = timeval(tv_sec: 2, tv_usec: 0)
                _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(Swift.MemoryLayout<timeval>.size))
                _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(Swift.MemoryLayout<timeval>.size))
                var addr = sockaddr_in()
                #if canImport(Darwin)
                addr.sin_len = Swift.UInt8(Swift.MemoryLayout<sockaddr_in>.size)
                #endif
                addr.sin_family = sa_family_t(AF_INET)
                addr.sin_port = port.bigEndian
                addr.sin_addr.s_addr = inet_addr("127.0.0.1")
                let connected = Swift.withUnsafePointer(to: &addr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                        connect(fd, $0, socklen_t(Swift.MemoryLayout<sockaddr_in>.size))
                    }
                }
                guard connected == 0 else { return false }
                let bodyBytes = Swift.Array(body.utf8)
                let request = "POST /trace HTTP/1.1\r\nHost: 127.0.0.1:\(port)\r\nX-TMT-Token: \(token)\r\nContent-Length: \(bodyBytes.count)\r\nConnection: close\r\n\r\n" + body
                let bytes = Swift.Array(request.utf8)
                var sent = 0
                while sent < bytes.count {
                    let n = bytes.withUnsafeBytes { raw in
                        send(fd, raw.baseAddress!.advanced(by: sent), bytes.count - sent, sendFlags)
                    }
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    sent += n
                }
                var reply: [Swift.UInt8] = []
                var chunk = [Swift.UInt8](repeating: 0, count: 64)
                while reply.count < 128 {
                    let readCount = recv(fd, &chunk, chunk.count, 0)
                    if readCount < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if readCount == 0 { break }
                    reply.append(contentsOf: chunk[..<readCount])
                    if reply.contains(10) { break }
                }
                guard reply.contains(10) else { return false }
                let statusLine = Swift.String(decoding: reply, as: Swift.UTF8.self)
                return statusLine.hasPrefix("HTTP/1.1 2") || statusLine.hasPrefix("HTTP/1.0 2")
            }

            func emit(_ event: Swift.String) {
                lock.lock()
                defer { lock.unlock() }
                if emitted.insert(event).inserted {
                    if let ep = __PREFIX__.endpoint {
                        if !postHTTP("E " + event + "\n", port: ep.port, token: ep.token) {
                            Swift.fatalError("Could not write targeted-mutation-swift trace")
                        }
                    } else if let directory = __PREFIX__.directory {
                        let path = directory + "/" + event
                        if !Foundation.FileManager.default.createFile(atPath: path, contents: nil) {
                            Swift.fatalError("Could not write targeted-mutation-swift trace")
                        }
                    }
                }
            }

            func updateNearest(_ site: Swift.String, below: Swift.Int?, equal: Swift.Bool, above: Swift.Int?) {
                lock.lock()
                defer { lock.unlock() }
                var entry = nearest[site] ?? (nil, false, nil)
                var changed = false
                if let below, entry.below.map({ below > $0 }) ?? true { entry.below = below; changed = true }
                if equal, !entry.equal { entry.equal = true; changed = true }
                if let above, entry.above.map({ above < $0 }) ?? true { entry.above = above; changed = true }
                guard changed else { return }
                nearest[site] = entry
                let lo = entry.below.map(Swift.String.init) ?? ""
                let eq = entry.equal ? "1" : "0"
                let hi = entry.above.map(Swift.String.init) ?? ""
                let payloadText = lo + "|" + eq + "|" + hi
                let pid = Swift.String(Foundation.ProcessInfo.processInfo.processIdentifier)
                if let ep = __PREFIX__.endpoint {
                    if !postHTTP("M " + site + " " + pid + " " + payloadText + "\n", port: ep.port, token: ep.token) {
                        Swift.fatalError("Could not write targeted-mutation-swift trace")
                    }
                } else if let directory = __PREFIX__.directory {
                    let payload = payloadText.data(using: .utf8)
                    let path = directory + "/m-" + site + "-" + pid
                    if !Foundation.FileManager.default.createFile(atPath: path, contents: payload) {
                        Swift.fatalError("Could not write targeted-mutation-swift trace")
                    }
                }
            }
        }

        static func pick(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int) -> Swift.Int {
            if active >= lower && active < upper {
                if hasSink { state.emit("a-" + Swift.String(active)) }
                return active
            }
            return 0
        }

        static func record(_ site: Swift.String, _ value: Swift.Bool) -> Swift.Bool {
            if hasSink, active == 0 || watching == site {
                if active == 0 { state.emit("r-" + site) }
                state.emit("v-" + site + (value ? "-1" : "-0"))
            }
            return value
        }

        static func recordMutant(_ site: Swift.String, original: Swift.Bool, mutated: Swift.Bool) -> Swift.Bool {
            if hasSink, watching == site {
                state.emit("v-" + site + (mutated ? "-1" : "-0"))
                if original != mutated { state.emit("d-" + site) }
            }
            return mutated
        }

        static func recordInteger(_ site: Swift.String, _ value: Swift.Int) -> Swift.Int {
            if active == 0, hasSink {
                state.emit("r-" + site)
                let tag: Swift.String = value == 0 ? "0" : value == 1 ? "1" : value == -1 ? "m1" : "other"
                state.emit("iv-" + site + "-" + tag)
            }
            return value
        }

        static func recordLogicalAnd(_ site: Swift.String, _ left: Swift.Bool, _ right: @autoclosure () -> Swift.Bool) -> Swift.Bool {
            if !left {
                if hasSink, active == 0 || watching == site {
                    if active == 0 {
                        state.emit("r-" + site)
                        state.emit("l-" + site + "-0")
                    }
                    state.emit("v-" + site + "-0")
                }
                return false
            }
            let rhs = right()
            if hasSink, active == 0 || watching == site {
                if active == 0 {
                    state.emit("r-" + site)
                    state.emit("l-" + site + (rhs ? "-11" : "-10"))
                }
                state.emit("v-" + site + (rhs ? "-1" : "-0"))
            }
            return rhs
        }

        static func recordLogicalOr(_ site: Swift.String, _ left: Swift.Bool, _ right: @autoclosure () -> Swift.Bool) -> Swift.Bool {
            if left {
                if hasSink, active == 0 || watching == site {
                    if active == 0 {
                        state.emit("r-" + site)
                        state.emit("l-" + site + "-1")
                    }
                    state.emit("v-" + site + "-1")
                }
                return true
            }
            let rhs = right()
            if hasSink, active == 0 || watching == site {
                if active == 0 {
                    state.emit("r-" + site)
                    state.emit("l-" + site + (rhs ? "-01" : "-00"))
                }
                state.emit("v-" + site + (rhs ? "-1" : "-0"))
            }
            return rhs
        }

        static func ternary<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                               thenVariant: Swift.Int, elseVariant: Swift.Int, swapVariant: Swift.Int,
                               condition: () -> Swift.Bool, then: () -> T, otherwise: () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked != 0 {
                if picked == thenVariant { return then() }
                if picked == elseVariant { return otherwise() }
                let value = condition()
                if picked == swapVariant { return value ? otherwise() : then() }
                return value ? then() : otherwise()
            }
            let value = condition()
            if active == 0, hasSink {
                state.emit("r-" + site)
                state.emit("v-" + site + (value ? "-1" : "-0"))
            }
            return value ? then() : otherwise()
        }

        static func nilCoalescing<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                                     fallbackVariant: Swift.Int, forceVariant: Swift.Int,
                                     left: () -> T?, right: () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked != 0, picked == fallbackVariant { return right() }
            if picked != 0, picked == forceVariant { return left()! }
            let value = left()
            if active == 0, hasSink {
                state.emit("r-" + site)
                state.emit("v-" + site + (value != nil ? "-1" : "-0"))
            }
            if let value { return value }
            return right()
        }

        // Tests can reach a site concurrently. Claim each event once before formatting or writing it.
        private static let siteNames: [Swift.String] = [__SITE_NAMES__]
        private static let probing = active == 0 && hasSink
        private static let seen = Seen(count: __SITE_COUNT__ + 1)

        private final class Seen: @unchecked Sendable {
            private let lock = Foundation.NSLock()
            private var bits: [Swift.UInt32]

            init(count: Swift.Int) { bits = .init(repeating: 0, count: count) }

            func has(_ index: Swift.Int, _ bit: Swift.UInt32) -> Swift.Bool {
                lock.lock()
                defer { lock.unlock() }
                return bits[index] & bit != 0
            }

            func claim(_ index: Swift.Int, _ bit: Swift.UInt32) -> Swift.Bool {
                lock.lock()
                defer { lock.unlock() }
                guard bits[index] & bit == 0 else { return false }
                bits[index] |= bit
                return true
            }
        }

        private static func report(_ site: Swift.Int, _ bit: Swift.UInt32, _ kind: Swift.String, _ detail: Swift.String = "") {
            guard seen.claim(site, bit) else { return }
            state.emit(kind + "-" + siteNames[site] + detail)
        }

        private static func reached(_ site: Swift.Int) { report(site, 1, "r") }

        private static func differs(_ site: Swift.Int, _ option: Swift.Int) {
            report(site, 4 << Swift.UInt32(option), "x", "-" + Swift.String(option))
        }

        private static func activate(_ site: Swift.Int, differs: Swift.Bool = false) {
            guard hasSink else { return }
            if seen.claim(site, 1) {
                state.emit("a-" + Swift.String(active))
            }
            if differs { report(site, 2, "d") }
        }

        static func on(_ site: Swift.Int, _ variant: Swift.Int) -> Swift.Bool {
            if active == variant { activate(site); return true }
            if probing { reached(site) }
            return false
        }

        static func takes(_ index: Swift.Int, _ from: Swift.Int, _ to: Swift.Int, _ without: Swift.Int) -> Swift.Bool {
            index >= from && index < to && index != without
        }

        /// `run` joins the operands from its first to before its second argument, without the third.
        static func chain(_ site: Swift.Int, _ first: Swift.Int, _ count: Swift.Int, _ codes: @autoclosure () -> [Swift.Int],
                          _ terms: Swift.Int, _ joinsAll: Swift.Bool, _ run: (Swift.Int, Swift.Int, Swift.Int) -> Swift.Bool) -> Swift.Bool {
            guard active >= first, active < first + count else {
                if probing { reached(site) }
                return run(0, terms, -1)
            }
            activate(site)
            let code = codes()[active - first]
            if code < 0 { return run(0, terms, -code - 1) }
            // `&&` binds tighter: `a && b || c && d` has two halves, and `a || b && c || d` has a pair in the middle.
            if joinsAll { return run(0, code + 1, -1) || run(code + 1, terms, -1) }
            return run(0, code, -1) || run(code, code + 1, -1) && run(code + 1, code + 2, -1) || run(code + 2, terms, -1)
        }

        static func enters(_ site: Swift.Int, _ variant: Swift.Int) -> Swift.Bool { !on(site, variant) }

        static func flag(_ site: Swift.Int, _ variant: Swift.Int, _ value: Swift.Bool) -> Swift.Bool {
            if active == variant { activate(site, differs: true); return !value }
            if probing { reached(site) }
            return value
        }

        // Calling a generic comparison or even reading .zero can run user code. Only compare alternatives for
        // standard integers. A single unknown specialization invalidates the observation for the whole site.
        private static func canObserve<T>(_ site: Swift.Int, _ type: T.Type) -> Swift.Bool {
            let standard = type == Swift.Int.self || type == Swift.Int8.self || type == Swift.Int16.self ||
                type == Swift.Int32.self || type == Swift.Int64.self || type == Swift.UInt.self ||
                type == Swift.UInt8.self || type == Swift.UInt16.self || type == Swift.UInt32.self || type == Swift.UInt64.self
            if probing {
                reached(site)
                if !standard { report(site, 2, "u") }
            }
            return standard
        }

        private static func compare<T: Swift.Comparable>(_ code: Swift.Int, _ left: T, _ right: T) -> Swift.Bool {
            switch code {
            case 0: return left < right
            case 1: return left <= right
            case 2: return left > right
            case 3: return left >= right
            case 4: return left == right
            default: return left != right
            }
        }

        static func ordered<T: Swift.Comparable>(_ site: Swift.Int, _ first: Swift.Int, _ count: Swift.Int, _ codes: Swift.Int,
                                                 _ code: Swift.Int, _ left: T, _ right: T) -> Swift.Bool {
            ordered(site, first, count, codes, code, left, right, right, right)
        }

        static func ordered<T: Swift.Comparable>(_ site: Swift.Int, _ first: Swift.Int, _ count: Swift.Int, _ codes: Swift.Int,
                                                 _ code: Swift.Int, _ left: T, _ right: T, _ lower: @autoclosure () -> T,
                                                 _ upper: @autoclosure () -> T) -> Swift.Bool {
            func result(_ option: Swift.Int) -> Swift.Bool {
                let edit = (codes >> (4 * option)) & 15
                return edit < 6 ? compare(edit, left, right) : compare(code, left, edit == 6 ? lower() : upper())
            }
            let selected = active >= first && active < first + count
            guard canObserve(site, T.self) else {
                if selected { activate(site); return result(active - first) }
                return compare(code, left, right)
            }
            let original = compare(code, left, right)
            if probing {
                for option in 0..<count where !seen.has(site, 4 << Swift.UInt32(option)) {
                    if result(option) != original { differs(site, option) }
                }
            } else if active >= first && active < first + count {
                let mutated = result(active - first)
                activate(site, differs: mutated != original)
                return mutated
            }
            return original
        }

        static func additive<T: Swift.AdditiveArithmetic>(_ site: Swift.Int, _ variant: Swift.Int, _ subtracts: Swift.Bool,
                                                          _ left: T, _ right: T) -> T {
            if active == variant {
                activate(site, differs: canObserve(site, T.self) && right != .zero)
                return subtracts ? left + right : left - right
            }
            if probing, canObserve(site, T.self) {
                if !seen.has(site, 4), right != .zero { differs(site, 0) }
            }
            return subtracts ? left - right : left + right
        }

        static func times<T: Swift.BinaryInteger>(_ site: Swift.Int, _ variant: Swift.Int, _ divides: Swift.Bool,
                                                  _ left: T, _ right: T) -> T {
            if active == variant {
                activate(site, differs: canObserve(site, T.self) && !sameProduct(left, right))
                return divides ? left * right : left / right
            }
            if probing, canObserve(site, T.self) {
                if !seen.has(site, 4), !sameProduct(left, right) { differs(site, 0) }
            }
            return divides ? left / right : left * right
        }

        /// Whether `left * right` and `left / right` are equal or stop the program alike.
        static func sameProduct<T: Swift.BinaryInteger>(_ left: T, _ right: T) -> Swift.Bool {
            right.magnitude == 1 || (left == 0 && right != 0)
        }

        /// Whether `left % right` and `left / right` are equal or stop the program alike.
        static func sameRemainder<T: Swift.BinaryInteger>(_ left: T, _ right: T) -> Swift.Bool {
            // Apart from a zero on the left, a negative divisor never gives the same result, and a division by -1 can overflow.
            right == 0 || left == 0 || (right.signum() > 0 && left % right == left / right)
        }

        static func times<T: Swift.FloatingPoint>(_ site: Swift.Int, _ variant: Swift.Int, _ divides: Swift.Bool,
                                                  _ left: T, _ right: T) -> T {
            if active == variant {
                activate(site)
                return divides ? left * right : left / right
            }
            if probing { _ = canObserve(site, T.self) }
            return divides ? left / right : left * right
        }

        static func remainder<T: Swift.BinaryInteger>(_ site: Swift.Int, _ variant: Swift.Int, _ left: T, _ right: T) -> T {
            if active == variant {
                activate(site, differs: canObserve(site, T.self) && !sameRemainder(left, right))
                return left / right
            }
            if probing, canObserve(site, T.self) {
                if !seen.has(site, 4), !sameRemainder(left, right) { differs(site, 0) }
            }
            return left % right
        }

        static func and(_ site: Swift.Int, _ exchanged: Swift.Int, _ keepsLeft: Swift.Int, _ keepsRight: Swift.Int,
                        _ left: Swift.Bool, _ right: @autoclosure () throws -> Swift.Bool) rethrows -> Swift.Bool {
            if active == 0 {
                if probing { reached(site) }
                guard left else {
                    if probing { report(site, 4, "l", "-0") }
                    return false
                }
                let value = try right()
                if probing { report(site, value ? 8 : 16, "l", value ? "-11" : "-10") }
                return value
            }
            if active == exchanged {
                activate(site)
                if left { return true }
                let value = try right()
                activate(site, differs: value)
                return value
            }
            if active == keepsLeft { activate(site); return left }
            if active == keepsRight {
                activate(site)
                let value = try right()
                activate(site, differs: value && !left)
                return value
            }
            return try left && right()
        }

        static func or(_ site: Swift.Int, _ exchanged: Swift.Int, _ keepsLeft: Swift.Int, _ keepsRight: Swift.Int,
                       _ left: Swift.Bool, _ right: @autoclosure () throws -> Swift.Bool) rethrows -> Swift.Bool {
            if active == 0 {
                if probing { reached(site) }
                guard !left else {
                    if probing { report(site, 4, "l", "-1") }
                    return true
                }
                let value = try right()
                if probing { report(site, value ? 8 : 16, "l", value ? "-01" : "-00") }
                return value
            }
            if active == exchanged {
                activate(site)
                if !left { return false }
                let value = try right()
                activate(site, differs: !value)
                return value
            }
            if active == keepsLeft { activate(site); return left }
            if active == keepsRight {
                activate(site)
                let value = try right()
                activate(site, differs: left && !value)
                return value
            }
            return try left || right()
        }

        private static func holdsValue(_ site: Swift.Int, _ value: Swift.Bool) {
            guard probing else { return }
            reached(site)
            report(site, value ? 4 : 8, "v", value ? "-1" : "-0")
        }

        /// The type that an expression has on its own. The expression is never evaluated.
        static func kind<T>(_ value: @autoclosure () throws -> T) -> Any.Type { T.self }

        /// Passes a value on, next to an edit that only has to be type checked.
        static func checked<T>(_ kind: @autoclosure () -> Any.Type, _ value: T) -> T { value }

        /// Reports an edit of `??` that would have another type in the source, where the code around it can take another meaning.
        private static func compareTypes(_ site: Swift.Int, _ right: Any.Type?, _ left: Any.Type?, _ result: Any.Type, _ optional: Any.Type) {
            if let right, right != result { report(site, 32, "k", "-right") }
            if let left, left != optional { report(site, 64, "k", "-force") }
        }

        static func coalesce<T>(_ site: Swift.Int, _ keepsRight: Swift.Int, _ forces: Swift.Int,
                                _ rightType: @autoclosure () -> Any.Type?, _ leftType: @autoclosure () -> Any.Type?,
                                _ left: T?, _ right: @autoclosure () throws -> T) rethrows -> T {
            if active == keepsRight { activate(site); return try right() }
            if active == forces { activate(site); return left! }
            if probing { compareTypes(site, rightType(), leftType(), T.self, T?.self) }
            holdsValue(site, left != nil)
            if let left { return left }
            return try right()
        }

        // Both forms rank the same on purpose, like those of `??`. If one were preferred, `nil ?? other` could wrap the nil in
        // a second optional and keep it. An ambiguous call fails to compile and leaves the edits to builds of their own.
        static func coalesce<T>(_ site: Swift.Int, _ keepsRight: Swift.Int, _ forces: Swift.Int,
                                _ rightType: @autoclosure () -> Any.Type?, _ leftType: @autoclosure () -> Any.Type?,
                                _ left: T?, _ right: @autoclosure () throws -> T?) rethrows -> T? {
            if active == keepsRight { activate(site); return try right() }
            if active == forces { activate(site); return left! }
            if probing { compareTypes(site, rightType(), leftType(), T?.self, T??.self) }
            holdsValue(site, left != nil)
            if let left { return left }
            return try right()
        }

        static func extreme<T: Swift.Comparable>(_ site: Swift.Int, _ variant: Swift.Int, _ takesMax: Swift.Bool,
                                                 _ first: T, _ second: T) -> T {
            if active == variant {
                activate(site, differs: canObserve(site, T.self) && first != second)
                return takesMax ? Swift.min(first, second) : Swift.max(first, second)
            }
            if probing, canObserve(site, T.self) {
                if !seen.has(site, 4), first != second { differs(site, 0) }
            }
            return takesMax ? Swift.max(first, second) : Swift.min(first, second)
        }

        static func extreme<T: Swift.Comparable>(_ site: Swift.Int, _ variant: Swift.Int, _ takesMax: Swift.Bool,
                                                 _ first: T, _ second: T, _ third: T) -> T {
            let differ = (probing || active == variant) && canObserve(site, T.self) && (first != second || second != third)
            if active == variant {
                activate(site, differs: differ)
                return takesMax ? Swift.min(first, second, third) : Swift.max(first, second, third)
            }
            if probing && differ { differs(site, 0) }
            return takesMax ? Swift.max(first, second, third) : Swift.min(first, second, third)
        }

        struct Steps<Bound: Swift.Strideable>: Swift.Sequence, Swift.IteratorProtocol where Bound.Stride: Swift.SignedInteger {
            var upcoming: Bound?
            let last: Bound
            let includesLast: Swift.Bool

            mutating func next() -> Bound? {
                guard let current = upcoming else { return nil }
                if current == last {
                    upcoming = nil
                    return includesLast ? current : nil
                }
                upcoming = current.advanced(by: 1)
                return current
            }
        }

        /// Replaces `for x in a..<b` and `for x in a...b`, which have different types.
        static func steps<Bound: Swift.Strideable>(_ site: Swift.Int, _ variant: Swift.Int, _ includesLast: Swift.Bool,
                                                   _ first: Bound, _ last: Bound) -> Steps<Bound> where Bound.Stride: Swift.SignedInteger {
            _ = first..<last
            return Steps(upcoming: first, last: last, includesLast: on(site, variant) != includesLast)
        }

        static func choose<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                              _ original: @autoclosure () -> T,
                              _ v1: Swift.Int, _ a1: @autoclosure () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked == v1 { return a1() }
            if active == 0, hasSink { state.emit("r-" + site) }
            return original()
        }

        static func choose<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                              _ original: @autoclosure () -> T,
                              _ v1: Swift.Int, _ a1: @autoclosure () -> T,
                              _ v2: Swift.Int, _ a2: @autoclosure () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked == v1 { return a1() }
            if picked == v2 { return a2() }
            if active == 0, hasSink { state.emit("r-" + site) }
            return original()
        }

        static func choose<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                              _ original: @autoclosure () -> T,
                              _ v1: Swift.Int, _ a1: @autoclosure () -> T,
                              _ v2: Swift.Int, _ a2: @autoclosure () -> T,
                              _ v3: Swift.Int, _ a3: @autoclosure () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked == v1 { return a1() }
            if picked == v2 { return a2() }
            if picked == v3 { return a3() }
            if active == 0, hasSink { state.emit("r-" + site) }
            return original()
        }

        static func choose<T>(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int,
                              _ original: @autoclosure () -> T,
                              _ v1: Swift.Int, _ a1: @autoclosure () -> T,
                              _ v2: Swift.Int, _ a2: @autoclosure () -> T,
                              _ v3: Swift.Int, _ a3: @autoclosure () -> T,
                              _ v4: Swift.Int, _ a4: @autoclosure () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked == v1 { return a1() }
            if picked == v2 { return a2() }
            if picked == v3 { return a3() }
            if picked == v4 { return a4() }
            if active == 0, hasSink { state.emit("r-" + site) }
            return original()
        }

        static func observe<T, U>(_ site: Swift.String, _ left: T, _ right: U, relative: Swift.Bool) {
            guard hasSink else { return }
            guard T.self == Swift.Int.self, U.self == Swift.Int.self,
                  let left = left as? Swift.Int, let right = right as? Swift.Int else {
                state.emit("i-" + site + "-non-int")
                return
            }
            let (lower, minOverflow) = right.subtractingReportingOverflow(1)
            let (upper, maxOverflow) = right.addingReportingOverflow(1)
            let bucket: Swift.String
            if left == right { bucket = "equal" }
            else if !minOverflow && left == lower { bucket = "left" }
            else if !maxOverflow && left == upper { bucket = "right" }
            else if left < right { bucket = "below" }
            else { bucket = "above" }
            state.emit("i-" + site + "-" + bucket)
            if minOverflow { state.emit("i-" + site + "-ovf-lo") }
            if maxOverflow { state.emit("i-" + site + "-ovf-hi") }
            if relative {
                let (diff, overflow) = left.subtractingReportingOverflow(right)
                if !overflow {
                    state.updateNearest(site, below: diff < 0 ? diff : nil, equal: diff == 0, above: diff > 0 ? diff : nil)
                }
            } else {
                state.updateNearest(site, below: left < right ? left : nil, equal: left == right, above: left > right ? left : nil)
            }
        }
    }
    """#
}

enum XCUIBridge {
    static func apply(in lane: Lane, compiledFiles: Set<String>) throws -> [String: String] {
        var originals: [String: String] = [:]
        for relative in compiledFiles.sorted() where relative.hasSuffix(".swift") {
            let url = lane.source(relative)
            guard let source = try? String(contentsOf: url, encoding: .utf8),
                  source.contains("XCTest"), source.contains(".launch") else { continue }
            guard let rewritten = instrument(source: source, file: relative) else { continue }
            originals[relative] = source
            try FileTimes.write(rewritten, to: url)
        }
        return originals
    }

    /// The compiled files that use `XCUIApplication` without the bridge. They can start the app in a way that `instrument`
    /// does not change, such as `app?.launch()` or `activate()`.
    static func unbridged(in lane: Lane, compiledFiles: Set<String>, bridged: Set<String>) -> [String] {
        compiledFiles.subtracting(bridged).sorted().filter { path in
            path.hasSuffix(".swift") && (try? String(contentsOf: lane.source(path), encoding: .utf8))?.contains("XCUIApplication") == true
        }
    }

    static func instrument(source: String, file: String) -> String? {
        guard !source.contains("__tmt_xcui_") else { return nil }
        let prefix = "__tmt_xcui_\(fingerprint([file, source]).prefix(12))"
        let tree = Parser.parse(source: source)
        let collector = LaunchBaseCollector(viewMode: .sourceAccurate)
        collector.walk(tree)
        let ranges = collector.ranges.sorted { $0.lowerBound < $1.lowerBound }
        guard !ranges.isEmpty else { return nil }
        let bytes = Array(source.utf8)
        var output: [UInt8] = []
        output.reserveCapacity(bytes.count + 512)
        var cursor = 0
        for range in ranges where range.lowerBound >= cursor && range.upperBound <= bytes.count {
            output += bytes[cursor..<range.lowerBound]
            output += "\(prefix)(".utf8
            output += bytes[range]
            output += ")".utf8
            cursor = range.upperBound
        }
        guard cursor > 0 else { return nil }
        output += bytes[cursor...]
        let helper = #"""

        #if canImport(XCTest) && (os(iOS) || os(macOS) || os(tvOS) || os(watchOS) || os(visionOS))
        import Foundation
        import XCTest

        nonisolated private func __PREFIX__<T>(_ target: T) -> T { target }
        @MainActor
        private func __PREFIX__(_ app: XCUIApplication) -> XCUIApplication {
            for (key, value) in Foundation.ProcessInfo.processInfo.environment where key.hasPrefix("TMT_SWIFT_RUN_") {
                app.launchEnvironment[key] = value
            }
            return app
        }
        #endif

        """#.replacingOccurrences(of: "__PREFIX__", with: prefix)
        output += helper.utf8
        return String(decoding: output, as: UTF8.self)
    }

    private final class LaunchBaseCollector: SyntaxVisitor {
        var ranges: [Range<Int>] = []

        override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
            guard node.arguments.isEmpty,
                  node.trailingClosure == nil,
                  node.additionalTrailingClosures.isEmpty,
                  let member = node.calledExpression.as(MemberAccessExprSyntax.self),
                  member.declName.baseName.text == "launch",
                  let base = member.base,
                  !base.is(OptionalChainingExprSyntax.self) else {
                return .visitChildren
            }
            let start = base.positionAfterSkippingLeadingTrivia.utf8Offset
            let end = base.endPositionBeforeTrailingTrivia.utf8Offset
            if start < end {
                ranges.append(start..<end)
            }
            return .skipChildren
        }
    }
}

enum Assessment {
    static func source(_ result: TestResult, baseline: [String]) -> Verdict {
        switch result.state {
        case .passed: return result.inventory == baseline ? .survivor : .unstable
        case .failed:
            guard !result.failedTests.isEmpty,
                  result.failedTests.allSatisfy({ baseline.contains($0) }),
                  result.inventory == baseline else { return .error }
            return .killed
        case .crashed: return .killed
        case .nonViable: return .nonViable
        case .timedOut: return .timeout
        case .unconfirmed: return .error
        }
    }

    static func shared(_ result: TestResult, baseline: [String], activated: Bool, reached: Bool) -> Verdict? {
        switch result.state {
        case .passed:
            guard result.inventory == baseline else { return .unstable }
            if activated { return .survivor }
            return reached ? nil : .unreached
        case .failed, .crashed:
            return activated ? source(result, baseline: baseline) : nil
        case .timedOut:
            return activated ? .timeout : nil
        case .nonViable, .unconfirmed:
            return nil
        }
    }
}
