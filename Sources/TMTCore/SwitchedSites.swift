import Foundation

/// The instrumented text of one file, with the place of every site in it.
struct EmittedFile: Sendable {
    let map: SourceMap
    let sites: [(site: SchemaSite, range: Range<Int>)]
    /// The text of each switched alternative. It is not instrumented, so an error in it is caused by that edit alone.
    let alternatives: [(id: String, range: Range<Int>)]
    /// The text of each edit that is only type checked, apart from the expression it replaces.
    let probes: [(id: String, range: Range<Int>)]
}

struct CompilerDiagnostic: Equatable, Sendable {
    let file: String
    let line: Int
    let column: Int
    let message: String
}

/// What the compiler has rejected so far. A failed shared build narrows the plan, so one edit or site that does not compile
/// does not send the other edits of its file to separate builds.
struct SwitchingPlan: Sendable {
    /// Sites that cannot be switched at all.
    var excludedSites: [String: Set<SchemaSite>] = [:]
    /// Sites whose operands do not fit the generic runtime functions. They choose between two written expressions instead.
    var writtenSites: [String: Set<SchemaSite>] = [:]
    /// Edits that failed inside a site that is otherwise fine.
    var droppedIDs: Set<String> = []
    /// Edits whose operator or member the compiler did not find while they shared a type with the original expression.
    /// The next build checks them on their own, because a form with another result type can exist.
    var probedIDs: Set<String> = []
    /// Edits that the type checker rejects on their own, with its message. An error in a helper of the runtime never puts
    /// an edit here: it only says that the types do not fit the helper.
    var nonViable: [String: String] = [:]

    var rejectedSiteCount: Int { excludedSites.values.reduce(0) { $0 + $1.count } }

    /// Narrows the plan for the given errors. Returns whether anything changed, so that another build can differ.
    mutating func absorb(_ diagnostics: [CompilerDiagnostic], emitted: [String: EmittedFile], candidates: [String: Candidate]) -> Bool {
        // One wrong type also makes the lines after it fail. Settle the errors that name their cause first.
        let direct = diagnostics.filter { !Self.followsAnotherError($0.message) }
        if !direct.isEmpty, direct.count < diagnostics.count,
           absorb(direct, emitted: emitted, candidates: candidates) { return true }
        var changed = false
        for item in diagnostics {
            guard let file = emitted[item.file], item.line >= 1, item.line <= file.map.starts.count else { continue }
            let offset = file.map.starts[item.line - 1] + max(0, item.column - 1)
            if item.message.contains("in reasonable time") {
                let end = item.line < file.map.starts.count ? file.map.starts[item.line] : file.map.bytes.count
                for entry in file.sites where entry.range.contains(offset) || (offset..<end).contains(entry.range.lowerBound) {
                    changed = excludedSites[item.file, default: []].insert(entry.site).inserted || changed
                }
                continue
            }
            if let probe = file.probes.first(where: { $0.range.contains(offset) }) {
                if let candidate = candidates[probe.id], Self.rejects(candidate, message: item.message) {
                    if nonViable[probe.id] == nil { changed = true }
                    nonViable[probe.id] = item.message
                } else {
                    changed = droppedIDs.insert(probe.id).inserted || changed
                }
                continue
            }
            if let alternative = file.alternatives.first(where: { $0.range.contains(offset) }) {
                if let candidate = candidates[alternative.id], candidate.schema?.resolvedKind.isSwitched == true,
                   Self.rejects(candidate, message: item.message) {
                    changed = probedIDs.insert(alternative.id).inserted || changed
                } else {
                    changed = droppedIDs.insert(alternative.id).inserted || changed
                }
                continue
            }
            let line = file.map.starts[item.line - 1]
            let lineEnd = item.line < file.map.starts.count ? file.map.starts[item.line] : file.map.bytes.count
            let innermost = file.sites.filter { $0.range.contains(offset) }.min { $0.range.count < $1.range.count }
            let affected = innermost.map { [$0] } ?? file.sites.filter { $0.range.overlaps(line..<lineEnd) }
            for entry in affected {
                let site = entry.site
                if innermost != nil, site.resolvedKind.takesOperandsByValue, writtenSites[item.file]?.contains(site) != true {
                    writtenSites[item.file, default: []].insert(site)
                    changed = true
                } else {
                    changed = excludedSites[item.file, default: []].insert(site).inserted || changed
                }
            }
        }
        return changed
    }

    private static func followsAnotherError(_ message: String) -> Bool {
        message.contains("cannot infer contextual base") || message.contains("cannot infer key path type") ||
            message.contains("in reasonable time") || message.contains("failed to produce diagnostic")
    }

    /// Whether the message says that the replacement itself does not exist for these types.
    static func rejects(_ candidate: Candidate, message: String) -> Bool {
        let after = candidate.after
        return message.contains("binary operator '\(after)' cannot be applied to") ||
            (message.hasPrefix("referencing ") && message.contains(" '\(after)' on ") && message.contains("requires that")) ||
            message.contains("has no member '\(after)'") ||
            (message.contains("instance method '\(after)") && message.contains("requires that")) ||
            (candidate.rule == "integer-threshold" && message.contains("overflows when stored into"))
    }
}

extension SiteKind {
    /// Kinds that call a generic function with the operands and can fall back to two written expressions. `??` cannot: two
    /// written expressions share one type, and leaving out an operand can change the type.
    var takesOperandsByValue: Bool {
        switch self {
        case .ordering, .additive, .multiplicative, .remainder, .shortCircuit, .extreme, .flag: true
        default: false
        }
    }
}

/// Runs recursive work on a thread of its own. Sites nest as deep as the expression, and a secondary thread has only 512 KB.
enum DeepStack {
    private final class Slot<Value>: @unchecked Sendable {
        var work: (() throws -> Value)?
        var result: Result<Value, any Error>?
    }

    static func run<Value>(_ work: () throws -> Value) throws -> Value {
        try withoutActuallyEscaping(work) { work in
            let slot = Slot<Value>()
            slot.work = work
            let done = DispatchSemaphore(value: 0)
            let thread = Thread {
                slot.result = Result { try slot.work!() }
                slot.work = nil
                done.signal()
            }
            thread.stackSize = 64 << 20
            thread.start()
            done.wait()
            return try slot.result!.get()
        }
    }
}

/// Writes one instrumented file. Every site is emitted once, on the path that runs when no variant is active, and holds the
/// sites inside its operands. The alternatives are plain source text, because only one variant is active in a run.
final class SiteRenderer {
    private final class Node {
        let site: SchemaSite
        let options: [Candidate]
        var children: [Node] = []

        init(site: SchemaSite, options: [Candidate]) {
            self.site = site
            self.options = options
        }
    }

    private let map: SourceMap
    private let prefix: String
    private let fileIndex: Int
    private let written: Set<SchemaSite>
    private let probed: Set<String>
    private var counter: Int
    private var output: [UInt8] = []
    private var names: [String] = []
    private var usedKeys: Set<String> = []
    private(set) var sites: [(site: SchemaSite, range: Range<Int>)] = []
    private(set) var alternatives: [(id: String, range: Range<Int>)] = []
    private(set) var probes: [(id: String, range: Range<Int>)] = []
    private(set) var variants: [String: Variant] = [:]
    private(set) var overlappingIDs: Set<String> = []
    var nextSelector: Int { counter }

    init(map: SourceMap, prefix: String, fileIndex: Int, firstSelector: Int, written: Set<SchemaSite>, probed: Set<String> = []) {
        self.map = map
        self.prefix = prefix
        self.fileIndex = fileIndex
        self.written = written
        self.probed = probed
        counter = firstSelector
    }

    func render(_ groups: [(site: SchemaSite, options: [Candidate])]) throws -> EmittedFile? {
        let roots = nest(groups)
        output.reserveCapacity(map.bytes.count + 256 * groups.count)
        try copy(0..<map.bytes.count, children: roots)
        guard !variants.isEmpty || !probes.isEmpty else { return nil }
        write(Instrumentation.runtime(prefix: prefix, siteNames: names))
        return EmittedFile(map: SourceMap(String(decoding: output, as: UTF8.self)), sites: sites, alternatives: alternatives, probes: probes)
    }

    // MARK: Nesting

    /// Beyond this depth the calls cost the compiler more than separate builds of the remaining edits.
    private static let deepestNesting = 32

    private func nest(_ groups: [(site: SchemaSite, options: [Candidate])]) -> [Node] {
        var roots: [Node] = []
        var open: [Node] = []
        for group in groups.sorted(by: Self.isOutside) {
            let site = group.site
            while let last = open.last, last.site.end <= site.start { open.removeLast() }
            if site.kind?.isSwitched != true, containsUnsafeText(site) { continue }
            guard let parent = open.last else {
                let node = Node(site: site, options: group.options)
                roots.append(node)
                open.append(node)
                continue
            }
            // Closed sites evaluate their text in a closure and stay flat among themselves.
            let bothClosed = parent.site.kind?.isSwitched != true && site.kind?.isSwitched != true
            guard !bothClosed, open.count < Self.deepestNesting, holds(parent.site, site) else {
                for option in group.options { overlappingIDs.insert(option.id) }
                continue
            }
            let node = Node(site: site, options: group.options)
            parent.children.append(node)
            open.append(node)
        }
        return roots
    }

    private static func isOutside(_ lhs: (site: SchemaSite, options: [Candidate]), _ rhs: (site: SchemaSite, options: [Candidate])) -> Bool {
        if lhs.site.start != rhs.site.start { return lhs.site.start < rhs.site.start }
        if lhs.site.end != rhs.site.end { return lhs.site.end > rhs.site.end }
        let ranks = (lhs.site.resolvedKind.nestingRank, rhs.site.resolvedKind.nestingRank)
        if ranks.0 != ranks.1 { return ranks.0 < ranks.1 }
        return (lhs.site.resolvedKind.rawValue, lhs.site.comparisonOperator) < (rhs.site.resolvedKind.rawValue, rhs.site.comparisonOperator)
    }

    private func containsUnsafeText(_ site: SchemaSite) -> Bool {
        let text = map.text(site.start..<site.end)
        return text.contains(where: \.isNewline) || text.contains("//") || text.contains("/*")
    }

    private func operands(_ site: SchemaSite) -> [Range<Int>] {
        guard let spans = site.operands, !spans.isEmpty else { return [site.start..<site.end] }
        return spans.map(\.range)
    }

    private func holds(_ parent: SchemaSite, _ child: SchemaSite) -> Bool {
        operands(parent).contains { $0.lowerBound <= child.start && child.end <= $0.upperBound }
    }

    // MARK: Output

    private func write(_ text: String) { output += text.utf8 }

    private func copy(_ range: Range<Int>, children: [Node]) throws {
        var cursor = range.lowerBound
        for child in children where range.lowerBound <= child.site.start && child.site.end <= range.upperBound {
            output += map.bytes[cursor..<child.site.start]
            try emit(child)
            cursor = child.site.end
        }
        output += map.bytes[cursor..<range.upperBound]
    }

    private func copy(_ span: Range<Int>, of node: Node) throws { try copy(span, children: node.children) }

    private func emit(_ node: Node) throws {
        let start = output.count
        let count = variants.count + probes.count
        if node.site.kind?.isSwitched == true {
            try emitSwitched(node)
        } else {
            try emitClosed(node)
        }
        if variants.count + probes.count > count { sites.append((node.site, start..<output.count)) }
    }

    private func key(_ site: SchemaSite) -> String {
        var key = "\(fileIndex)_\(site.start)"
        if !usedKeys.insert(key).inserted {
            key += "_\(site.end)"
            var suffix = 1
            while !usedKeys.insert(suffix == 1 ? key : "\(key)_\(suffix)").inserted { suffix += 1 }
            if suffix > 1 { key += "_\(suffix)" }
        }
        return key
    }

    private func select(_ option: Candidate, site: String, probe: Int? = nil) -> Int {
        defer { counter += 1 }
        variants[option.id] = Variant(candidate: option, selector: counter, site: site, probe: probe)
        return counter
    }

    private func text(of option: Candidate, in site: SchemaSite) throws -> String? {
        guard site.start <= option.start, option.end <= site.end else { return nil }
        return try replacing(in: map.text(site.start..<site.end), range: (option.start - site.start)..<(option.end - site.start),
                             expected: option.before, with: option.after)
    }

    // MARK: Switched sites

    /// Splits the options into those the runtime function of the site knows and those written out as an expression.
    private func emitSwitched(_ node: Node) throws {
        let site = node.site
        if site.kind == .chain { return try emitChain(node) }
        let name = key(site)
        let ordinal = names.count
        var coded: [(option: Candidate, code: String)] = []
        var writtenOptions: [(option: Candidate, text: String)] = []
        var checks: [(option: Candidate, text: String)] = []
        for option in node.options {
            if probed.contains(option.id) {
                if let text = try text(of: option, in: site) { checks.append((option, text)) }
                continue
            }
            if !written.contains(site), let code = code(option, site: site), accepts(code, coded.map(\.code), kind: site.resolvedKind) {
                coded.append((option, code))
            } else if ![.steps, .earlyExit, .rethrow, .guardPass].contains(site.resolvedKind), let text = try text(of: option, in: site) {
                writtenOptions.append((option, text))
            }
        }
        guard !coded.isEmpty || !writtenOptions.isEmpty || !checks.isEmpty else { return try copy(site.start..<site.end, of: node) }
        names.append(name)
        let first = counter
        var selectors: [String: Int] = [:]
        for (index, entry) in coded.enumerated() {
            selectors[entry.code] = select(entry.option, site: name, probe: site.resolvedKind.recordsDifferences ? index : nil)
        }
        if site.kind == .choice, !site.comparisonOperator.isEmpty { write("\(site.comparisonOperator) ") }
        for check in checks {
            write("\(prefix).checked(\(prefix).kind((")
            let start = output.count
            write(check.text)
            probes.append((check.option.id, start..<output.count))
            write(")), ")
        }
        for entry in writtenOptions {
            write("(\(prefix).on(\(ordinal), \(select(entry.option, site: name))) ? (")
            let start = output.count
            write(entry.text)
            alternatives.append((entry.option.id, start..<output.count))
            write(") : ")
        }
        // Next to `??`, a written edit takes the type of the whole expression. Only the runtime function can tell that the
        // edit has another type in the source.
        let writesRight = site.resolvedKind == .coalesce && site.typeIsFixed != true &&
            writtenOptions.contains { $0.option.after == "(\(site.rightText ?? ""))" }
        if coded.isEmpty && !writesRight {
            write("(")
            try copy(site.start..<site.end, of: node)
            write(")")
        } else {
            try emitCall(node, ordinal: ordinal, first: first, coded: coded, selectors: selectors, writesRight: writesRight)
        }
        write(String(repeating: ")", count: writtenOptions.count + checks.count))
    }

    /// Writes `a && b && c` as `if !a { return false }; if !b { return false }; ...`. An edit leaves an operand out or divides
    /// the run in two, so no operand is written twice.
    private func emitChain(_ node: Node) throws {
        let site = node.site
        let terms = operands(site)
        let joinsAll = site.comparisonOperator == "&&"
        let edits = node.options.compactMap { option in Self.chainCode(option, terms: terms, map: map).map { (option, $0) } }
        guard !edits.isEmpty else { return try copy(site.start..<site.end, of: node) }
        let name = key(site)
        let ordinal = names.count
        names.append(name)
        let first = counter
        for edit in edits { _ = select(edit.0, site: name) }
        let codes = edits.map { String($0.1) }.joined(separator: ", ")
        write("\(prefix).chain(\(ordinal), \(first), \(edits.count), [\(codes)], \(terms.count), \(joinsAll), ")
        write("{ (\(prefix)_from: Swift.Int, \(prefix)_to: Swift.Int, \(prefix)_without: Swift.Int) -> Swift.Bool in\n")
        for (index, term) in terms.enumerated() {
            write("if \(prefix).takes(\(index), \(prefix)_from, \(prefix)_to, \(prefix)_without), \(joinsAll ? "!" : "")(")
            try copy(term, of: node)
            write(") { return \(!joinsAll) }\n")
        }
        write("return \(joinsAll) })")
    }

    /// `n` divides the run after operand `n`. `-n - 1` leaves out operand `n`.
    static func chainCode(_ option: Candidate, terms: [Range<Int>], map: SourceMap) -> Int? {
        if option.rule == "logical-operator" {
            return terms.indices.dropLast().first { terms[$0].upperBound <= option.start && option.end <= terms[$0 + 1].lowerBound }
        }
        guard option.rule == "logical-operand", option.start == terms[0].lowerBound,
              let last = terms.firstIndex(where: { $0.upperBound == option.end }), last > 0 else { return nil }
        return last == 1 && option.after == "(\(map.text(terms[1])))" ? -1 : -last - 1
    }

    /// The name by which the runtime function of the site knows an edit.
    private func code(_ option: Candidate, site: SchemaSite) -> String? {
        let spans = operands(site)
        switch site.resolvedKind {
        case .ordering:
            if ["comparison-boundary", "comparison-negation", "comparison-operator"].contains(option.rule) { return option.after }
            if option.rule == "integer-threshold", spans.count == 2, option.start == spans[1].lowerBound, option.end == spans[1].upperBound {
                return "#" + option.after
            }
            return nil
        case .additive, .multiplicative, .remainder:
            let exchange = ["+": "-", "-": "+", "*": "/", "/": "*", "%": "/"][site.comparisonOperator]
            return option.rule == "arithmetic-operator" && option.after == exchange ? "exchange" : nil
        case .shortCircuit:
            if option.rule == "logical-operator" { return "operator" }
            guard option.rule == "logical-operand" else { return nil }
            if option.after == "(\(site.leftText ?? ""))" { return "left" }
            // The function has the left value already, so an edit that must not evaluate it is written out.
            return option.after == "(\(site.rightText ?? ""))" && site.leftHasEffects != true ? "right" : nil
        case .coalesce:
            guard option.rule == "null-fallback" else { return nil }
            if option.after == "(\(site.leftText ?? ""))!" { return "force" }
            return option.after == "(\(site.rightText ?? ""))" && site.leftHasEffects != true ? "right" : nil
        case .extreme:
            return option.rule == "extreme-swap" ? "exchange" : nil
        case .flag:
            return ["comparison-negation", "remove-not", "boolean-literal", "condition-negation"].contains(option.rule) ? "negate" : nil
        case .guardPass: return option.rule == "guard-outcome" ? "pass" : nil
        case .earlyExit: return option.rule == "guard-outcome" ? "stay" : nil
        case .rethrow: return option.rule == "catch-path" ? "throw" : nil
        case .steps: return option.rule == "range-boundary" ? "exchange" : nil
        default: return nil
        }
    }

    /// The type of a literal without a type from the context.
    private func defaultType(_ span: Range<Int>) -> String? {
        let text = map.text(span)
        if text == "true" || text == "false" { return "Swift.Bool.self" }
        if text == "\"\"" { return "Swift.String.self" }
        return text.allSatisfy { $0.isASCII && ($0.isNumber || $0 == "_") } ? "Swift.Int.self" : nil
    }

    private func accepts(_ code: String, _ taken: [String], kind: SiteKind) -> Bool {
        guard !taken.contains(code) else { return false }
        return kind != .ordering || !code.hasPrefix("#") || taken.count { $0.hasPrefix("#") } < 2
    }

    private func emitCall(_ node: Node, ordinal: Int, first: Int, coded: [(option: Candidate, code: String)],
                          selectors: [String: Int], writesRight: Bool) throws {
        let site = node.site
        let spans = operands(site)
        func list(_ spans: [Range<Int>]) throws {
            for (index, span) in spans.enumerated() {
                if index > 0 { write(", ") }
                try copy(span, of: node)
            }
        }
        func selector(_ code: String) -> Int { selectors[code] ?? -1 }
        switch site.resolvedKind {
        case .ordering:
            let codes = ["<", "<=", ">", ">=", "==", "!="]
            let limits = coded.filter { $0.code.hasPrefix("#") }
            var packed = 0
            for (index, entry) in coded.enumerated() {
                let value = codes.firstIndex(of: entry.code) ?? 6 + (limits.firstIndex { $0.code == entry.code } ?? 0)
                packed |= value << (4 * index)
            }
            write("\(prefix).ordered(\(ordinal), \(first), \(coded.count), \(packed), \(codes.firstIndex(of: site.comparisonOperator) ?? 0), ")
            try list(spans)
            if !limits.isEmpty {
                for index in 0..<2 {
                    let limit = limits[min(index, limits.count - 1)]
                    write(", ")
                    let start = output.count
                    write(limit.option.after)
                    if index < limits.count { alternatives.append((limit.option.id, start..<output.count)) }
                }
            }
            write(")")
        case .additive, .multiplicative:
            let name = site.resolvedKind == .additive ? "additive" : "times"
            let inverse = site.comparisonOperator == "-" || site.comparisonOperator == "/"
            write("\(prefix).\(name)(\(ordinal), \(first), \(inverse), ")
            try list(spans)
            write(")")
        case .remainder:
            write("\(prefix).remainder(\(ordinal), \(first), ")
            try list(spans)
            write(")")
        case .shortCircuit:
            write("\(prefix).\(site.comparisonOperator == "&&" ? "and" : "or")(\(ordinal), \(selector("operator")), \(selector("left")), \(selector("right")), ")
            try list(spans)
            write(")")
        case .coalesce:
            write("\(prefix).coalesce(\(ordinal), \(selector("right")), \(selector("force")), ")
            // Without a type from the context, each edit has the type of the operand it keeps. The control run compares it.
            let open = site.typeIsFixed != true
            write(open && (selectors["right"] != nil || writesRight) ? "\(defaultType(spans[1]) ?? "\(prefix).kind((\(map.text(spans[1]))))"), " : "nil, ")
            write(open && selectors["force"] != nil ? "\(prefix).kind((\(map.text(spans[0])))), " : "nil, ")
            try list(spans)
            write(")")
        case .extreme:
            write("\(prefix).extreme(\(ordinal), \(first), \(site.comparisonOperator == "max"), ")
            try list(spans)
            write(")")
        case .flag:
            write("\(prefix).flag(\(ordinal), \(first), (")
            try copy(site.start..<site.end, of: node)
            write("))")
        case .guardPass:
            for (index, span) in spans.enumerated() {
                if index > 0 { write(", ") }
                write("(\(prefix).on(\(ordinal), \(first)) ? true : (")
                try copy(span, of: node)
                write("))")
            }
        case .earlyExit:
            try copy(site.start..<site.end, of: node)
            write(", \(prefix).enters(\(ordinal), \(first))")
        case .rethrow:
            write("{ if \(prefix).on(\(ordinal), \(first)) { throw \(site.leftText ?? "error") }; ")
            try copy(spans[0], of: node)
        case .steps:
            write("\(prefix).steps(\(ordinal), \(first), \(site.comparisonOperator == "..."), ")
            try list(spans)
            write(")")
        default: break
        }
    }

    // MARK: Closed sites

    private func emitClosed(_ node: Node) throws {
        let site = node.site
        let options = node.options
        let kind = site.resolvedKind
        let whole = site.start..<site.end
        let first = counter
        let name = key(site)

        if kind == .ternary, let thenText = site.leftText, let elseText = site.rightText, let spans = site.operands, spans.count == 3 {
            var thenV = -1
            var elseV = -1
            var swapV = -1
            for option in options {
                if option.rule == "ternary-branch", option.after == "(\(thenText))", thenV == -1 {
                    thenV = select(option, site: name)
                } else if option.rule == "ternary-branch", option.after == "(\(elseText))", elseV == -1 {
                    elseV = select(option, site: name)
                } else if option.rule == "ternary-swap", swapV == -1 {
                    swapV = select(option, site: name)
                }
            }
            guard counter > first else { return try copy(whole, of: node) }
            write("\(prefix).ternary(\"\(name)\", \(first), \(counter), thenVariant: \(thenV), elseVariant: \(elseV), swapVariant: \(swapV), condition: { (")
            try copy(spans[0].range, of: node)
            write(") }, then: { (")
            try copy(spans[1].range, of: node)
            write(") }, otherwise: { (")
            try copy(spans[2].range, of: node)
            write(") })")
        } else if kind == .nilCoalescing, let leftText = site.leftText, let rightText = site.rightText,
                  let spans = site.operands, spans.count == 2 {
            var fallbackV = -1
            var forceV = -1
            for option in options where option.rule == "null-fallback" {
                if option.after == "(\(rightText))", fallbackV == -1 {
                    fallbackV = select(option, site: name)
                } else if option.after == "(\(leftText))!", forceV == -1 {
                    forceV = select(option, site: name)
                }
            }
            guard counter > first else { return try copy(whole, of: node) }
            write("\(prefix).nilCoalescing(\"\(name)\", \(first), \(counter), fallbackVariant: \(fallbackV), forceVariant: \(forceV), left: { (")
            try copy(spans[0].range, of: node)
            write(") }, right: { (")
            try copy(spans[1].range, of: node)
            write(") })")
        } else if kind == .expression {
            guard options.count <= 4 else { return try copy(whole, of: node) }
            var pairs: [(selector: Int, option: Candidate, text: String)] = []
            for option in options {
                guard let new = try text(of: option, in: site) else { continue }
                pairs.append((select(option, site: name), option, new))
            }
            guard !pairs.isEmpty else { return try copy(whole, of: node) }
            write("\(prefix).choose(\"\(name)\", \(first), \(counter), (")
            try copy(whole, of: node)
            write(")")
            for pair in pairs {
                write(", \(pair.selector), (")
                let start = output.count
                write(pair.text)
                alternatives.append((pair.option.id, start..<output.count))
                write(")")
            }
            write(")")
        } else {
            let original = map.text(whole)
            let type = kind == .scalarInt ? "Int" : "Bool"
            let record = kind == .scalarInt ? "recordInteger" : "record"
            let trackBoolDivergence = kind != .scalarInt && (
                site.staticIntComparison == true ||
                (kind == .booleanCondition && site.pureLeft == true) ||
                (kind == .logical && site.pureLeft == true && site.pureRight == true)
            )
            let edits = try options.compactMap { option in try text(of: option, in: site).map { (option, $0) } }
            guard !edits.isEmpty else { return try copy(whole, of: node) }
            write("({ () -> Swift.\(type) in switch \(prefix).pick(\"\(name)\", \(first), \(first + edits.count)) { ")
            for (option, new) in edits {
                let selector = select(option, site: name)
                write(trackBoolDivergence
                    ? "case \(selector): return \(prefix).recordMutant(\"\(name)\", original: (\(original)), mutated: ("
                    : "case \(selector): return \(prefix).\(record)(\"\(name)\", (")
                let start = output.count
                write(new)
                alternatives.append((option.id, start..<output.count))
                write(")); ")
            }
            write("default: ")
            if kind == .logical, let spans = site.operands, spans.count == 2 {
                write("return \(prefix).\(site.comparisonOperator == "&&" ? "recordLogicalAnd" : "recordLogicalOr")(\"\(name)\", (")
                try copy(spans[0].range, of: node)
                write("), (")
                try copy(spans[1].range, of: node)
                write("))")
            } else {
                if let lhs = site.integerParameter, let rhs = site.threshold ?? site.rightOperand {
                    write("if \(prefix).tracksOperands { \(prefix).observe(\"\(name)\", (\(lhs)), (\(rhs)), relative: \(site.threshold == nil)) }; ")
                }
                write("return \(prefix).\(record)(\"\(name)\", (")
                try copy(whole, of: node)
                write("))")
            }
            write(" } }())")
        }
    }
}

extension SiteKind {
    /// Kinds whose runtime function compares the result of each edit with the original for every value it sees.
    var recordsDifferences: Bool {
        switch self {
        case .ordering, .additive, .multiplicative, .remainder, .extreme: true
        default: false
        }
    }
}
