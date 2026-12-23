import Foundation
internal import SwiftParser
internal import SwiftSyntax

struct Variant: Sendable {
    let candidate: Candidate
    let selector: Int
    let site: String
}

struct Observations: Sendable {
    let root: URL
    let events: Set<String>

    init(path: URL) {
        root = path
        events = Set((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? [])
    }

    /// Written by the tool before a control run. If it is still there afterwards, an empty trace means
    /// that no site was reached, not that tracing did not work.
    static let readyMarker = "trace-ready"

    static func arm(_ directory: URL) throws {
        guard FileManager.default.createFile(atPath: directory.appendingPathComponent(readyMarker).path, contents: nil) else {
            throw TMTError("Could not write the trace directory: \(directory.path)")
        }
    }

    /// Whether a missing `r-` event proves that a site was not reached.
    var provesReachability: Bool { !events.isEmpty }

    func reached(_ site: String) -> Bool { events.contains("r-\(site)") }
    func activated(_ selector: Int) -> Bool { events.contains("a-\(selector)") }
    func diverged(_ site: String) -> Bool { events.contains("d-\(site)") }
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
                         assumeStandardIntegerOperators: Bool, replayFallback: Bool = false) -> ObservationDecision {
        guard let site = candidate.schema else { return .uncertified }
        let kind = site.resolvedKind
        let prefix = replayFallback ? "No baseline test" : "No test"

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
        if ["condition-constant", "comparison-constant", "return-value"].contains(candidate.rule),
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
        if kind == .logical, candidate.rule == "logical-operator" || candidate.rule == "logical-operand" {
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
        if kind == .nilCoalescing, candidate.rule == "nil-coalescing-fallback", site.pureLeft == true {
            let results = observations.results(siteKey)
            guard !results.isEmpty else { return .uncertified }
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
    let siteLinesByFile: [String: [(site: SchemaSite, lines: ClosedRange<Int>)]]
    let overlappingIDs: Set<String>
}

enum Instrumentation {
    static func apply(candidates: [Candidate], sources: [String: SourceFile], to lane: Lane) throws -> [String: Variant] {
        try applyDetailed(candidates: candidates, sources: sources, to: lane).variants
    }

    static func applyDetailed(candidates: [Candidate], sources: [String: SourceFile], to lane: Lane,
                              excludedSites: [String: Set<SchemaSite>] = [:]) throws -> InstrumentationResult {
        var variants: [String: Variant] = [:]
        var siteLinesByFile: [String: [(site: SchemaSite, lines: ClosedRange<Int>)]] = [:]
        var overlappingIDs: Set<String> = []
        var counter = 1
        let files = Dictionary(grouping: candidates.filter { $0.schema != nil }, by: \.file)
        for (index, file) in files.keys.sorted().enumerated() {
            guard let source = sources[file]?.text, let choices = files[file] else { continue }
            let excluded = excludedSites[file] ?? []
            let groups = Dictionary(grouping: choices, by: { $0.schema! }).sorted { lhs, rhs in
                if lhs.key.start != rhs.key.start { return lhs.key.start < rhs.key.start }
                if lhs.key.end != rhs.key.end { return lhs.key.end > rhs.key.end }
                let lExpr = lhs.key.resolvedKind == .expression ? 1 : 0
                let rExpr = rhs.key.resolvedKind == .expression ? 1 : 0
                if lExpr != rExpr { return lExpr < rExpr }
                return lhs.key.comparisonOperator < rhs.key.comparisonOperator
            }
            let prefix = "__tmt_\(fingerprint([file, source]).prefix(12))"
            guard !source.contains(prefix) else { continue }
            let map = SourceMap(source)
            var output: [UInt8] = []
            output.reserveCapacity(map.bytes.count + 512 * groups.count)
            var cursor = 0
            var currentLine = 1
            var fileSiteLines: [(site: SchemaSite, lines: ClosedRange<Int>)] = []
            for (site, options) in groups {
                if excluded.contains(site) { continue }
                guard site.start >= cursor else {
                    for option in options { overlappingIDs.insert(option.id) }
                    continue
                }
                let original = map.text(site.start..<site.end)
                guard !original.contains(where: \.isNewline), !original.contains("//"), !original.contains("/*") else { continue }
                let key = "\(index)_\(site.start)"
                let first = counter
                let kind = site.resolvedKind
                let replacement: String
                if kind == .ternary, let condText = site.conditionText, let thenText = site.leftText, let elseText = site.rightText {
                    var thenV = -1
                    var elseV = -1
                    var swapV = -1
                    for option in options {
                        let variant = Variant(candidate: option, selector: counter, site: key)
                        if option.rule == "ternary-branch", option.after == "(\(thenText))", thenV == -1 {
                            thenV = counter
                        } else if option.rule == "ternary-branch", option.after == "(\(elseText))", elseV == -1 {
                            elseV = counter
                        } else if option.rule == "ternary-swap", swapV == -1 {
                            swapV = counter
                        } else {
                            continue
                        }
                        variants[option.id] = variant
                        counter += 1
                    }
                    guard counter > first else { continue }
                    replacement = "\(prefix).ternary(\"\(key)\", \(first), \(counter), thenVariant: \(thenV), elseVariant: \(elseV), swapVariant: \(swapV), condition: { (\(condText)) }, then: { (\(thenText)) }, otherwise: { (\(elseText)) })"
                } else if kind == .nilCoalescing, let leftText = site.leftText, let rightText = site.rightText {
                    var fallbackV = -1
                    for option in options where option.rule == "nil-coalescing-fallback" && fallbackV == -1 {
                        variants[option.id] = Variant(candidate: option, selector: counter, site: key)
                        fallbackV = counter
                        counter += 1
                    }
                    guard counter > first else { continue }
                    replacement = "\(prefix).nilCoalescing(\"\(key)\", \(first), \(counter), fallbackVariant: \(fallbackV), left: { (\(leftText)) }, right: { (\(rightText)) })"
                } else if kind == .expression {
                    guard options.count <= 4 else { continue }
                    var pairs: [(selector: Int, text: String)] = []
                    for option in options {
                        let new = try replacing(in: original, range: (option.start - site.start)..<(option.end - site.start),
                                                expected: option.before, with: option.after)
                        variants[option.id] = Variant(candidate: option, selector: counter, site: key)
                        pairs.append((counter, new))
                        counter += 1
                    }
                    guard !pairs.isEmpty else { continue }
                    let args = pairs.map { "\($0.selector), (\($0.text))" }.joined(separator: ", ")
                    replacement = "\(prefix).choose(\"\(key)\", \(first), \(counter), (\(original)), \(args))"
                } else {
                    var cases = ""
                    let type = kind == .scalarInt ? "Int" : "Bool"
                    let record = kind == .scalarInt ? "recordInteger" : "record"
                    let trackBoolDivergence = kind != .scalarInt && (
                        site.staticIntComparison == true ||
                        (kind == .booleanCondition && site.pureLeft == true) ||
                        (kind == .logical && site.pureLeft == true && site.pureRight == true)
                    )
                    for option in options {
                        let new = try replacing(in: original, range: (option.start - site.start)..<(option.end - site.start),
                                                expected: option.before, with: option.after)
                        let variant = Variant(candidate: option, selector: counter, site: key)
                        if trackBoolDivergence {
                            cases += "case \(counter): return \(prefix).recordMutant(\"\(key)\", original: (\(original)), mutated: (\(new))); "
                        } else {
                            cases += "case \(counter): return \(prefix).\(record)(\"\(key)\", (\(new))); "
                        }
                        variants[option.id] = variant
                        counter += 1
                    }
                    let observe: String
                    if let lhs = site.integerParameter, let rhs = site.threshold {
                        observe = "if \(prefix).tracksOperands { \(prefix).observe(\"\(key)\", (\(lhs)), (\(rhs)), relative: false) }; "
                    } else if let lhs = site.integerParameter, let rhs = site.rightOperand {
                        observe = "if \(prefix).tracksOperands { \(prefix).observe(\"\(key)\", (\(lhs)), (\(rhs)), relative: true) }; "
                    } else { observe = "" }
                    let baselineReturn: String
                    if kind == .logical, let leftText = site.leftText, let rightText = site.rightText {
                        let helper = site.comparisonOperator == "&&" ? "recordLogicalAnd" : "recordLogicalOr"
                        baselineReturn = "return \(prefix).\(helper)(\"\(key)\", (\(leftText)), (\(rightText)))"
                    } else {
                        baselineReturn = "\(observe)return \(prefix).\(record)(\"\(key)\", (\(original)))"
                    }
                    let start = "({ () -> Swift.\(type) in switch \(prefix).pick(\"\(key)\", \(first), \(counter)) { "
                    let end = "default: \(baselineReturn) } }())"
                    replacement = start + cases + end
                }
                let prefixSlice = map.bytes[cursor..<site.start]
                currentLine += prefixSlice.count { $0 == 10 }
                let startLine = currentLine
                let replBytes = Array(replacement.utf8)
                let endLine = startLine + replBytes.count { $0 == 10 }
                fileSiteLines.append((site, startLine...endLine))
                currentLine = endLine
                output += prefixSlice
                output += replBytes
                cursor = site.end
            }
            if cursor > 0 {
                output += map.bytes[cursor...]
                output += runtime.replacingOccurrences(of: "__PREFIX__", with: prefix).utf8
                try FileTimes.write(Data(output), to: lane.source(file))
                siteLinesByFile[file] = fileSiteLines
            }
        }
        return InstrumentationResult(variants: variants, siteLinesByFile: siteLinesByFile, overlappingIDs: overlappingIDs)
    }

    private static let runtime = #"""

    import Foundation
    #if canImport(Darwin)
    import Darwin
    #elseif canImport(Glibc)
    import Glibc
    #elseif canImport(Musl)
    import Musl
    #endif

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
                                     fallbackVariant: Swift.Int,
                                     left: () -> T?, right: () -> T) -> T {
            let picked = pick(site, lower, upper)
            if picked != 0, picked == fallbackVariant { return right() }
            let value = left()
            if active == 0, hasSink {
                state.emit("r-" + site)
                state.emit("v-" + site + (value != nil ? "-1" : "-0"))
            }
            if let value { return value }
            return right()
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

        private func __PREFIX__<T>(_ target: T) -> T { target }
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
