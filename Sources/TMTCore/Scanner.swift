import Foundation
internal import SwiftOperators
internal import SwiftParser
internal import SwiftSyntax

struct IgnoreSelector: Hashable, Sendable {
    let rule: String
    let column: Int?
    let after: String?

    func matches(rule: String, column: Int, before: String = "", after: String) -> Bool {
        guard self.rule == rule else { return false }
        if let expectedColumn = self.column, expectedColumn != column {
            return false
        }
        if let expectedAfter = self.after {
            return Self.matchesAfter(expected: expectedAfter, before: before, after: after, rule: rule)
        }
        return true
    }

    static func matchesAfter(expected: String, before: String, after: String, rule: String) -> Bool {
        if matchesSingleAfter(expected: expected, after: after, rule: rule) { return true }
        // Accept diff notation copied from reports: "before → after" or "before -> after"
        for arrow in ["→", "->"] {
            if let range = expected.range(of: arrow) {
                let expBefore = expected[..<range.lowerBound].trimmingCharacters(in: .whitespaces)
                let expAfter = expected[range.upperBound...].trimmingCharacters(in: .whitespaces)
                if !expBefore.isEmpty && !expAfter.isEmpty && expBefore == before {
                    if matchesSingleAfter(expected: expAfter, after: after, rule: rule) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func matchesSingleAfter(expected: String, after: String, rule: String) -> Bool {
        if expected == after { return true }
        // Accept unparenthesized form for parenthesized replacements like "(lhs)" or "(rhs - 1)"
        if Self.matchesUnparenthesized(expected: expected, after: after) {
            return true
        }
        // Accept ".ceil" or "ceil()" for method-alternative "ceil"
        if ["method-alternative", "extreme-swap", "sequence-end", "quantifier-swap"].contains(rule) {
            var normalized = expected
            if normalized.hasPrefix(".") { normalized.removeFirst() }
            if normalized.hasSuffix("()") { normalized.removeLast(2) }
            if !normalized.isEmpty && normalized == after { return true }
        }
        return false
    }

    private static func matchesUnparenthesized(expected: String, after: String) -> Bool {
        guard after.count >= 2, after.hasPrefix("("), after.hasSuffix(")") else { return false }
        let inner = String(after.dropFirst().dropLast())
        guard expected == inner else { return false }
        var depth = 0
        for ch in inner {
            if ch == "(" { depth += 1 }
            else if ch == ")" {
                depth -= 1
                if depth < 0 { return false }
            }
        }
        return depth == 0
    }
}

struct IgnoreDirective: Sendable {
    let id: Int
    let line: Int
    let selectors: [IgnoreSelector]?
    let reason: String
    let standalone: Bool
    let warnings: [String]

    func matches(rule: String, column: Int, before: String = "", after: String) -> Bool {
        guard let selectors else { return true }
        return selectors.contains { $0.matches(rule: rule, column: column, before: before, after: after) }
    }
}

public enum Scanner {
    /// The rules that look only at comparisons.
    public static let comparisonRules: Set<String> = [
        "comparison-boundary", "comparison-negation", "integer-threshold", "comparison-margin"
    ]

    /// Every rule with at least one edit in the default `targeted` profile.
    public static let defaultRules = Set(RuleCatalogue.all.filter { $0.profile != .full }.map(\.name))

    /// Rules where the default profile takes only the edits that usually show a real gap. `--full` adds the others.
    static let partlyDefaultRules = Set(RuleCatalogue.all.filter { $0.profile == .partlyTargeted }.map(\.name))

    /// Names that a rule had in an earlier version. Selectors and baselines written with them still apply.
    static let formerRuleNames = ["nil-coalescing-fallback": "null-fallback"]

    /// The names for which the runtime of the shared build has a function of its own. A declaration of one of them anywhere in
    /// the project can change what an expression means, so its edits then switch between two written expressions.
    static let overloadableNames: Set<String> = [
        "==", "!=", "<", "<=", ">", ">=", "+", "-", "*", "/", "%", "&&", "||", "??", "!", "min", "max"
    ]

    /// The overloadable names that a file declares.
    static func declaredOverloads(in source: String) -> Set<String> {
        // Most files declare none of them, and the text shows that without a parse. A comment after `func` starts with `/`.
        guard overloadPattern.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)) != nil else { return [] }
        let declared = DeclaredNames(viewMode: .sourceAccurate)
        declared.walk(Parser.parse(source: source))
        return declared.names.intersection(overloadableNames)
    }

    private static let overloadPattern = try! NSRegularExpression(pattern: #"\bfunc\s*[-/=+!*%<>&|^~?]|\b(?:min|max)\b"#)

    static func selectsDefaultRule(_ name: String) -> Bool {
        defaultRules.contains(name) || formerRuleNames[name].map(defaultRules.contains) == true
    }

    public static let knownRules = Set(RuleCatalogue.all.map(\.name)).union(formerRuleNames.keys)

    public static let excludeOnlyRules: Set<String> = [
        "string-empty:messages"
    ]

    public static func validateRules(_ rules: [String], allowExcludeOnly: Bool) throws {
        let allowed = allowExcludeOnly ? knownRules.union(excludeOnlyRules) : knownRules
        for rule in rules {
            if !allowExcludeOnly && excludeOnlyRules.contains(rule) {
                throw TMTError("Rule '\(rule)' is only supported with --exclude-rule.")
            }
            guard allowed.contains(rule) else {
                if let suggestion = closestRule(to: rule, in: allowed) {
                    throw TMTError("Unknown rule '\(rule)'. Did you mean '\(suggestion)'?")
                }
                throw TMTError("Unknown rule '\(rule)'.")
            }
        }
    }

    private static func closestRule(to target: String, in candidates: Set<String>) -> String? {
        guard !target.isEmpty else { return nil }
        let limit = max(2, target.count / 3)
        var best: (name: String, distance: Int)?
        for candidate in candidates.sorted() {
            let dist = levenshtein(target, candidate)
            if dist <= limit {
                if best == nil || dist < best!.distance {
                    best = (candidate, dist)
                }
            }
        }
        return best?.name
    }

    private static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// Scans one file and throws when it cannot be parsed, because this variant has no way to report a warning.
    public static func scan(file: String, source: String, full: Bool, excludeMessageStrings: Bool = false,
                            environment: ConditionalCompilationEnvironment = .host) throws -> [Candidate] {
        let tree = Parser.parse(source: source)
        guard !tree.hasError else {
            throw TMTError("SwiftSyntax could not parse \(file) (first error at line \(firstErrorLine(in: tree, source: source)))")
        }
        return scan(tree, file: file, source: source, full: full, excludeMessageStrings: excludeMessageStrings,
                    environment: environment).candidates
    }

    /// Scans one file. A file that cannot be parsed yields no candidates and one warning, so the other files stay usable.
    /// With `named`, the caller asked for this very file through `--lines`, and skipping it would look like a clean result.
    public static func scanWithDiagnostics(file: String, source: String, full: Bool, excludeMessageStrings: Bool = false,
                                           named: Bool = false, projectOverloads: Set<String> = [],
                                           environment: ConditionalCompilationEnvironment = .host) throws -> (candidates: [Candidate], warnings: [String]) {
        let tree = Parser.parse(source: source)
        guard !tree.hasError else {
            let line = firstErrorLine(in: tree, source: source)
            if named {
                throw TMTError("Source file in --lines could not be parsed by SwiftSyntax: \(file) (first error at line \(line))")
            }
            return ([], ["Skipped \(file): SwiftSyntax could not parse file (first error at line \(line))"])
        }
        return scan(tree, file: file, source: source, full: full, excludeMessageStrings: excludeMessageStrings,
                    projectOverloads: projectOverloads, environment: environment)
    }

    private static func scan(_ tree: SourceFileSyntax, file: String, source: String, full: Bool, excludeMessageStrings: Bool,
                             projectOverloads: Set<String> = [], environment: ConditionalCompilationEnvironment) -> (candidates: [Candidate], warnings: [String]) {
        // The walk always lists the full profile and the default one is selected afterwards, so an ID never depends on it.
        let visitor = Catalogue(tree: tree, file: file, source: source, full: full, projectOverloads: projectOverloads)
        visitor.walk(tree)
        visitor.appendSupplementalEdits()
        let sorted = visitor.candidates.filter { full || $0.isTargeted }.sorted {
            ($0.start, $0.end, $0.rule, $0.after) < ($1.start, $1.end, $1.rule, $1.after)
        }
        // Inactive edits are dropped after the walk, not skipped during it: candidate IDs count repeated edits, so they
        // must not depend on the platform or compiler that runs the scan.
        let regions = InactiveRegions(environment: environment)
        regions.walk(tree)
        let filtered = sorted.filter { candidate in
            !(excludeMessageStrings && candidate.isMessageString) &&
                !regions.ranges.contains { $0.lowerBound <= candidate.start && candidate.end <= $0.upperBound }
        }
        return (filtered, visitor.collectIgnoreWarnings())
    }

    private static func firstErrorLine(in tree: SourceFileSyntax, source: String) -> Int {
        var node = Syntax(tree)
        while !node.is(UnexpectedNodesSyntax.self),
              let child = node.children(viewMode: .all).first(where: { $0.hasError || $0.is(UnexpectedNodesSyntax.self) }) {
            node = child
        }
        return SourceMap(source).location(node.positionAfterSkippingLeadingTrivia.utf8Offset).line
    }

    static func ignoreDirectives(in source: String, file: String = "<source>") -> [Int: [IgnoreDirective]] {
        let tree = Parser.parse(source: source)
        return ignoreDirectives(in: tree, map: SourceMap(source), file: file)
    }

    static func ignoreDirectives(in tree: SourceFileSyntax, map: SourceMap, file: String = "<source>") -> [Int: [IgnoreDirective]] {
        var directives: [Int: [IgnoreDirective]] = [:]
        var nextID = 0
        for token in tree.tokens(viewMode: .sourceAccurate) {
            for (trivia, start) in [(token.leadingTrivia, token.position.utf8Offset),
                                    (token.trailingTrivia, token.endPositionBeforeTrailingTrivia.utf8Offset)] {
                var offset = start
                for piece in trivia {
                    let length = piece.sourceLength.utf8Length
                    switch piece {
                    case .lineComment(let comment), .blockComment(let comment):
                        if let range = comment.range(of: "tmt:ignore") {
                            let startLocation = map.location(offset)
                            let endOffset = offset + length
                            let endLocation = map.location(max(offset, endOffset - 1))
                            var tail = String(comment[range.upperBound...])
                            if tail.hasSuffix("*/") { tail.removeLast(2) }
                            let selectors: [IgnoreSelector]?
                            let rawReason: String
                            var warnings: [String] = []
                            if tail.hasPrefix("[") {
                                if let close = matchingBracketIndex(in: tail) {
                                    let inner = tail[tail.index(after: tail.startIndex)..<close]
                                    let parsedTokens = splitTopLevelCommas(inner)
                                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                                        .filter { !$0.isEmpty }
                                    if parsedTokens.isEmpty {
                                        warnings.append("Empty rule list in tmt:ignore at \(file):\(endLocation.line); directive suppresses nothing.")
                                        selectors = []
                                    } else {
                                        var built: [IgnoreSelector] = []
                                        for item in parsedTokens {
                                            let colonSplit = item.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                                            let head = String(colonSplit[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                                            let afterValue: String? = colonSplit.count == 2
                                                ? String(colonSplit[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                                                : nil
                                            let atSplit = head.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
                                            let ruleName = String(atSplit[0]).trimmingCharacters(in: .whitespacesAndNewlines)
                                            var colValue: Int? = nil
                                            if atSplit.count == 2 {
                                                let colRaw = String(atSplit[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                                                guard let parsedCol = Int(colRaw), parsedCol > 0 else {
                                                    warnings.append("Invalid column selector in tmt:ignore '\(item)' at \(file):\(endLocation.line).")
                                                    continue
                                                }
                                                colValue = parsedCol
                                            }
                                            guard !ruleName.isEmpty else {
                                                warnings.append("Missing rule name in tmt:ignore '\(item)' at \(file):\(endLocation.line).")
                                                continue
                                            }
                                            if !knownRules.contains(ruleName) {
                                                if let suggestion = closestRule(to: ruleName, in: knownRules) {
                                                    warnings.append("Unknown rule '\(ruleName)' in tmt:ignore at \(file):\(endLocation.line). Did you mean '\(suggestion)'?")
                                                } else {
                                                    warnings.append("Unknown rule '\(ruleName)' in tmt:ignore at \(file):\(endLocation.line).")
                                                }
                                            }
                                            built.append(IgnoreSelector(rule: ruleName, column: colValue, after: afterValue))
                                        }
                                        selectors = built
                                    }
                                    rawReason = String(tail[tail.index(after: close)...])
                                } else {
                                    // Unclosed rule bracket: fail safe by matching no rules.
                                    warnings.append("Unclosed '[' in tmt:ignore at \(file):\(endLocation.line); directive suppresses nothing.")
                                    selectors = []
                                    rawReason = ""
                                }
                            } else {
                                selectors = nil
                                rawReason = tail
                            }
                            let reason = rawReason.trimmingCharacters(in: .whitespacesAndNewlines)
                            let beforeBlank = map.bytes[map.starts[startLocation.line - 1]..<offset].allSatisfy { $0 == 32 || $0 == 9 }
                            let lineEnd = endLocation.line < map.starts.count ? map.starts[endLocation.line] - 1 : map.bytes.count
                            let afterBlank = endOffset >= lineEnd ||
                                map.bytes[endOffset..<lineEnd].allSatisfy { $0 == 32 || $0 == 9 || $0 == 13 }
                            let standalone = beforeBlank && afterBlank
                            nextID += 1
                            let directive = IgnoreDirective(id: nextID, line: endLocation.line, selectors: selectors,
                                                            reason: reason.isEmpty ? "tmt:ignore" : reason,
                                                            standalone: standalone, warnings: warnings)
                            directives[endLocation.line, default: []].append(directive)
                        }
                    default: break
                    }
                    offset += length
                }
            }
        }
        return directives
    }

    private static func splitTopLevelCommas(_ text: Substring) -> [String] {
        var result: [String] = []
        var depth = 0
        var start = text.startIndex
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "[" || ch == "(" || ch == "{" { depth += 1 }
            else if (ch == "]" || ch == ")" || ch == "}") && depth > 0 { depth -= 1 }
            else if ch == "," && depth == 0 {
                result.append(String(text[start..<idx]))
                start = text.index(after: idx)
            }
            idx = text.index(after: idx)
        }
        result.append(String(text[start..<text.endIndex]))
        return result
    }

    private static func matchingBracketIndex(in text: String) -> String.Index? {
        var depth = 0
        var idx = text.startIndex
        while idx < text.endIndex {
            let ch = text[idx]
            if ch == "[" { depth += 1 }
            else if ch == "]" {
                depth -= 1
                if depth == 0 { return idx }
            }
            idx = text.index(after: idx)
        }
        return nil
    }

    static func suppressionMatch(atLine line: Int, column: Int = 0,
                                 rule: String, formerRule: String? = nil, before: String = "", after: String = "",
                                 directives: [Int: [IgnoreDirective]]) -> (id: Int, line: Int, reason: String)? {
        if let match = suppressionMatch(atLine: line, column: column, named: rule, before: before, after: after,
                                        directives: directives) { return match }
        guard let formerRule else { return nil }
        return suppressionMatch(atLine: line, column: column, named: formerRule, before: before, after: after,
                                directives: directives)
    }

    private static func suppressionMatch(atLine line: Int, column: Int, named rule: String, before: String, after: String,
                                         directives: [Int: [IgnoreDirective]]) -> (id: Int, line: Int, reason: String)? {
        if let sameLine = directives[line]?.first(where: { $0.matches(rule: rule, column: column, before: before, after: after) }) {
            return (sameLine.id, sameLine.line, sameLine.reason)
        }
        var prev = line - 1
        while prev >= 1, let list = directives[prev], !list.isEmpty, list.allSatisfy(\.standalone) {
            if let matched = list.first(where: { $0.matches(rule: rule, column: column, before: before, after: after) }) {
                return (matched.id, matched.line, matched.reason)
            }
            prev -= 1
        }
        return nil
    }

    static func suppression(atLine line: Int, column: Int = 0,
                            rule: String, before: String = "", after: String = "",
                            directives: [Int: [IgnoreDirective]]) -> String? {
        suppressionMatch(atLine: line, column: column,
                         rule: rule, before: before, after: after, directives: directives)?.reason
    }
}

/// Three-valued evaluation of `#if` conditions. `nil` means the result depends on something only the build knows.
enum ConditionalCompilation {
    private static let platforms: Set<String> = [
        "macOS", "OSX", "iOS", "tvOS", "watchOS", "visionOS", "xrOS", "Linux", "Windows", "Android",
        "FreeBSD", "OpenBSD", "WASI", "Cygwin", "Haiku", "PS4"
    ]
    private static let architectures: Set<String> = [
        "arm64", "x86_64", "i386", "arm", "arm64_32", "powerpc64", "powerpc64le", "s390x", "riscv64", "wasm32"
    ]
    private static let platformAliases = ["OSX": "macOS", "xrOS": "visionOS"]
    private static let applePlatforms: Set<String> = ["macOS", "iOS", "tvOS", "watchOS", "visionOS"]
    private static let otherPlatforms: Set<String> = ["Linux", "Windows", "Android", "FreeBSD", "OpenBSD", "WASI"]
    /// Platforms where a system module certainly does not exist. Every module and platform missing here stays unknown.
    /// `CoreFoundation` is missing on purpose: Linux toolchains ship it as part of swift-corelibs-foundation.
    private static let platformsWithoutModule: [String: Set<String>] = {
        let everywhere = applePlatforms.union(otherPlatforms)
        var table: [String: Set<String>] = [
            "WinSDK": everywhere.subtracting(["Windows"]), "ucrt": everywhere.subtracting(["Windows"]),
            "WASILibc": everywhere.subtracting(["WASI"]), "Android": everywhere.subtracting(["Android"])
        ]
        for module in ["Darwin", "Darwin.C", "UIKit", "AppKit", "SwiftUI", "WatchKit", "ObjectiveC", "MachO", "Security", "Combine"] {
            table[module] = otherPlatforms
        }
        // Android and the BSDs have used the Glibc module name too.
        for module in ["Glibc", "Musl"] { table[module] = applePlatforms.union(["Windows", "WASI"]) }
        return table
    }()
    /// `swift(...)` tests the language mode, and 4 is the oldest mode any supported compiler accepts.
    private static let oldestLanguageMode = [4]

    static func evaluate(_ condition: ExprSyntax, in environment: ConditionalCompilationEnvironment) -> Bool? {
        if let literal = condition.as(BooleanLiteralExprSyntax.self) {
            return literal.literal.tokenKind == .keyword(.true)
        }
        if let tuple = condition.as(TupleExprSyntax.self) {
            guard tuple.elements.count == 1, let element = tuple.elements.first, element.label == nil else { return nil }
            return evaluate(element.expression, in: environment)
        }
        if let prefix = condition.as(PrefixOperatorExprSyntax.self) {
            guard prefix.operator.text == "!" else { return nil }
            return evaluate(prefix.expression, in: environment).map { !$0 }
        }
        if let sequence = condition.as(SequenceExprSyntax.self) {
            return evaluate(Array(sequence.elements), in: environment)
        }
        if let call = condition.as(FunctionCallExprSyntax.self) {
            return evaluate(call, in: environment)
        }
        return nil
    }

    /// `&&` binds tighter than `||`, as in the compiler.
    private static func evaluate(_ elements: [ExprSyntax], in environment: ConditionalCompilationEnvironment) -> Bool? {
        guard elements.count % 2 == 1 else { return nil }
        var alternatives: [Bool?] = []
        var conjunction = evaluate(elements[0], in: environment)
        var operands = [elements[0].trimmedDescription]
        for index in stride(from: 1, to: elements.count, by: 2) {
            let operand = evaluate(elements[index + 1], in: environment)
            switch elements[index].as(BinaryOperatorExprSyntax.self)?.operator.text {
            case "&&":
                conjunction = conjunction == false || operand == false ? false
                    : (conjunction == nil || operand == nil ? nil : true)
                operands.append(elements[index + 1].trimmedDescription)
                if requiresPartialFoundation(operands, in: environment) { conjunction = false }
            case "||":
                alternatives.append(conjunction)
                conjunction = operand
                operands = [elements[index + 1].trimmedDescription]
            default: return nil
            }
        }
        alternatives.append(conjunction)
        if alternatives.contains(true) { return true }
        return alternatives.contains(nil) ? nil : false
    }

    /// Linux toolchains ship `CoreFoundation` and, since Swift 6.0, `FoundationEssentials` together. Neither module is
    /// decided on its own, but the first without the second is impossible there.
    private static func requiresPartialFoundation(_ operands: [String], in environment: ConditionalCompilationEnvironment) -> Bool {
        environment.os == "Linux" && environment.compilerVersion.flatMap { reaches($0, [6]) } == true &&
            operands.contains("canImport(CoreFoundation)") && operands.contains("!canImport(FoundationEssentials)")
    }

    private static func evaluate(_ call: FunctionCallExprSyntax, in environment: ConditionalCompilationEnvironment) -> Bool? {
        guard let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text,
              call.arguments.count == 1, let argument = call.arguments.first, argument.label == nil else { return nil }
        let text = argument.expression.trimmedDescription
        switch name {
        case "os":
            guard let os = environment.os, platforms.contains(text) else { return nil }
            return platformAliases[text, default: text] == os
        case "arch":
            guard let arch = environment.arch, architectures.contains(text) else { return nil }
            return text == arch
        case "canImport":
            // Only absence is certain. A module that the platform has can still be missing from the SDK in use.
            guard let os = environment.os, platformsWithoutModule[text]?.contains(os) == true else { return nil }
            return false
        case "compiler", "swift":
            guard let (isMinimum, version) = versionRequirement(text) else { return nil }
            let satisfied = name == "compiler"
                ? environment.compilerVersion.flatMap { reaches($0, version) }
                : languageModeReaches(version, compiler: environment.compilerVersion)
            return satisfied.map { $0 == isMinimum }
        default: return nil
        }
    }

    /// Parses `>=6.2` or `<6.2`, the only forms the compiler accepts.
    private static func versionRequirement(_ text: String) -> (isMinimum: Bool, version: [Int])? {
        let isMinimum = text.hasPrefix(">=")
        guard isMinimum || text.hasPrefix("<") else { return nil }
        let parts = text.dropFirst(isMinimum ? 2 : 1).trimmingCharacters(in: .whitespaces)
            .split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard !parts.contains(nil) else { return nil }
        return (isMinimum, parts.compactMap { $0 })
    }

    /// Whether `version >= required`. Components missing from `version` were not reported, so they cannot decide it.
    private static func reaches(_ version: [Int], _ required: [Int]) -> Bool? {
        for (index, needed) in required.enumerated() {
            guard index < version.count else {
                if needed > 0 { return nil }
                continue
            }
            if version[index] != needed { return version[index] > needed }
        }
        return true
    }

    /// The language mode is set per target and never exceeds the compiler version, so only the bounds are certain.
    private static func languageModeReaches(_ required: [Int], compiler: [Int]?) -> Bool? {
        if reaches(oldestLanguageMode, required) == true { return true }
        guard let compiler, reaches(compiler, required) == false else { return nil }
        return false
    }
}

/// Collects the byte ranges of `#if` clauses that are certainly not compiled.
private final class InactiveRegions: SyntaxVisitor {
    private let environment: ConditionalCompilationEnvironment
    private(set) var ranges: [Range<Int>] = []

    init(environment: ConditionalCompilationEnvironment) {
        self.environment = environment
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind {
        var earlierClauseIsActive = false
        for clause in node.clauses {
            // `#else` has no condition and is taken unless an earlier clause was.
            let value = clause.condition.map { ConditionalCompilation.evaluate($0, in: environment) } ?? true
            if earlierClauseIsActive || value == false, let elements = clause.elements {
                ranges.append(elements.position.utf8Offset..<elements.endPosition.utf8Offset)
            }
            if value == true { earlierClauseIsActive = true }
        }
        return .visitChildren
    }
}

private final class Catalogue: SyntaxVisitor {
    private static let boundaries = ["<": "<=", "<=": "<", ">": ">=", ">=": ">"]
    private static let complements = ["<": ">=", "<=": ">", ">": "<=", ">=": "<", "==": "!=", "!=": "=="]
    private static let alternatives: [String: [String]] = [
        "+": ["-", "*"], "-": ["+", "/"], "*": ["/", "+"], "/": ["*", "%"], "%": ["/", "*"],
        "+=": ["-=", "*=", "="], "-=": ["+=", "/=", "="], "*=": ["/=", "+=", "="],
        "/=": ["*=", "%=", "="], "%=": ["/=", "*=", "="],
        "&+": ["&-", "&*"], "&-": ["&+", "&*"], "&*": ["&+", "&-"],
        "&+=": ["&-=", "&*=", "="], "&-=": ["&+=", "&*=", "="], "&*=": ["&+=", "&-=", "="],
        "&": ["|", "^"], "|": ["&", "^"], "^": ["&", "|"],
        "&=": ["|=", "^=", "="], "|=": ["&=", "^=", "="], "^=": ["&=", "|=", "="],
        "<<": [">>"], ">>": ["<<"], "<<=": [">>=", "="], ">>=": ["<<=", "="],
        "&&": ["||"], "||": ["&&"], "...": ["..<"], "..<": ["..."]
    ]
    private static let methodAlternatives: [String: [String]] = [
        "min": ["max"], "max": ["min"], "first": ["last"], "last": ["first"],
        "prefix": ["suffix"], "suffix": ["prefix"], "dropFirst": ["dropLast"], "dropLast": ["dropFirst"],
        "allSatisfy": ["contains"], "starts": ["contains"], "hasPrefix": ["hasSuffix", "contains"],
        "hasSuffix": ["hasPrefix", "contains"], "floor": ["ceil"], "ceil": ["floor"],
        "filter": ["map"], "map": ["compactMap"], "compactMap": ["map"]
    ]
    private let file: String
    private let map: SourceMap
    private let full: Bool
    private let directives: [Int: [IgnoreDirective]]
    private let shadowsStandardIntegerType: Bool
    private var matchedDirectiveIDs: Set<Int> = []
    private var occurrences: [String: Int] = [:]
    private var legacyOccurrences: [String: Int] = [:]
    private var supplemental: [(ParityEdit, Syntax, SchemaSite?)] = []
    /// What the file declares, and the overloadable names of the rest of the project.
    private let declaredNames: Set<String>
    private let joinedNames: Set<String>
    private var continuationSites: [SyntaxIdentifier: Set<SyntaxIdentifier>] = [:]
    private(set) var candidates: [Candidate] = []

    init(tree: SourceFileSyntax, file: String, source: String, full: Bool, projectOverloads: Set<String>) {
        self.file = file
        map = SourceMap(source)
        self.full = full
        self.directives = Scanner.ignoreDirectives(in: tree, map: map, file: file)
        let typeChecker = StandardIntegerShadowChecker(names: Self.standardIntegerTypeNames)
        typeChecker.walk(tree)
        self.shadowsStandardIntegerType = typeChecker.shadowed
        let declared = DeclaredNames(viewMode: .sourceAccurate)
        declared.walk(tree)
        declaredNames = declared.names.union(projectOverloads)
        let joined = JoinedNameCollector(viewMode: .sourceAccurate)
        joined.walk(tree)
        joinedNames = joined.names
        super.init(viewMode: .sourceAccurate)
    }

    func collectIgnoreWarnings() -> [String] {
        var out: [String] = []
        let candidatesByLine = Dictionary(grouping: candidates.filter { full || $0.isTargeted }, by: \.line)
        let ordered = directives.values.flatMap { $0 }.sorted { ($0.line, $0.id) < ($1.line, $1.id) }
        for directive in ordered {
            out.append(contentsOf: directive.warnings)
            guard directive.warnings.isEmpty, !matchedDirectiveIDs.contains(directive.id) else { continue }
            if let selectors = directive.selectors, !selectors.isEmpty {
                if selectors.allSatisfy({ $0.rule == "pr-revert" }) { continue }
                if !full, selectors.allSatisfy({
                    !Scanner.defaultRules.contains($0.rule) || Scanner.partlyDefaultRules.contains($0.rule)
                }) { continue }
            }
            var targetLine = directive.line
            if directive.standalone {
                targetLine = directive.line + 1
                while let nextList = directives[targetLine], !nextList.isEmpty, nextList.allSatisfy(\.standalone) {
                    targetLine += 1
                }
            }
            if let available = candidatesByLine[targetLine], !available.isEmpty {
                let sample = available.prefix(6).map { "\($0.rule)@\($0.column):\($0.after)" }.joined(separator: ", ")
                let more = available.count > 6 ? ", +\(available.count - 6) more" : ""
                out.append("tmt:ignore at \(file):\(directive.line) did not match any mutation candidate (available on line \(targetLine): \(sample)\(more)).")
            } else {
                out.append("tmt:ignore at \(file):\(directive.line) did not match any mutation candidate.")
            }
        }
        return out
    }

    private func range(_ node: some SyntaxProtocol) -> Range<Int> {
        node.positionAfterSkippingLeadingTrivia.utf8Offset..<node.endPositionBeforeTrailingTrivia.utf8Offset
    }

    private func append(_ node: some SyntaxProtocol, rule: String, after: String,
                        schema: SchemaSite? = nil, schemaIneligibleReason: String? = nil,
                        suggestion: String? = nil,
                        expression: String? = nil, likelyEquivalent: String? = nil,
                        isMessageString: Bool = false, targeted: Bool = false, formerRule: String? = nil) {
        add(range(node), rule: rule, after: after, schema: schema,
            schemaIneligibleReason: schemaIneligibleReason, suggestion: suggestion,
            expression: expression, likelyEquivalent: likelyEquivalent,
            isMessageString: isMessageString, targeted: targeted, formerRule: formerRule, context: Syntax(node))
    }

    private func add(_ edit: Range<Int>, rule: String, after: String,
                     schema: SchemaSite? = nil, schemaIneligibleReason: String? = nil,
                     suggestion: String? = nil,
                     expression: String? = nil, expressionMultiline: Bool = false,
                     likelyEquivalent: String? = nil,
                     isMessageString: Bool = false, targeted: Bool = false, formerRule: String? = nil,
                     context: Syntax) {
        guard !edit.isEmpty else { return }
        let before = map.text(edit)
        guard before != after else { return }
        let start = map.location(edit.lowerBound)
        let end = map.location(edit.upperBound)
        let anchor = map.line(start.line).trimmingCharacters(in: .whitespacesAndNewlines)
        let legacyKey = fingerprint([file, lexicalScope(context), formerRule ?? rule, before, after, anchor])
        let legacyN = legacyOccurrences[legacyKey, default: 0]
        legacyOccurrences[legacyKey] = legacyN + 1
        let key: String
        let legacyID: String?
        if formerRule != nil {
            key = fingerprint([file, lexicalScope(context), rule, before, after, anchor])
            legacyID = fingerprint([legacyKey, String(legacyN)])
        } else if expressionMultiline, let expression {
            let normalizedExpression = Reporting.normalizeComparisonExpression(expression)
            if !normalizedExpression.isEmpty {
                key = fingerprint([file, lexicalScope(context), rule, before, after, anchor, normalizedExpression])
                legacyID = fingerprint([legacyKey, String(legacyN)])
            } else {
                key = legacyKey
                legacyID = nil
            }
        } else {
            key = legacyKey
            legacyID = nil
        }
        let n = occurrences[key, default: 0]
        occurrences[key] = n + 1
        let matched = Scanner.suppressionMatch(atLine: start.line, column: start.byte,
                                               rule: rule, formerRule: formerRule, before: before, after: after,
                                               directives: directives)
        if let matched { matchedDirectiveIDs.insert(matched.id) }
        let suppression = matched?.reason
        let resolvedIneligibleReason: String?
        if schema != nil {
            resolvedIneligibleReason = nil
        } else if let explicit = schemaIneligibleReason {
            resolvedIneligibleReason = explicit
        } else {
            resolvedIneligibleReason = inferSchemaIneligibleReason(rule: rule, context: context)
        }
        let stmtRange = enclosingStatementRange(for: context)
        candidates.append(Candidate(id: fingerprint([key, String(n)]), file: file,
            line: start.line, column: start.byte, utf16Column: start.utf16,
            endLine: end.line, endUTF16Column: end.utf16, rule: rule, before: before, after: after,
            suggestion: suggestion, suppression: suppression, expression: expression,
            likelyEquivalent: likelyEquivalent, start: edit.lowerBound, end: edit.upperBound,
            schema: schema, schemaIneligibleReason: resolvedIneligibleReason,
            isMessageString: isMessageString, suppressionLine: matched?.line,
            legacyID: legacyID, formerRule: formerRule,
            isTargeted: targeted || Scanner.comparisonRules.contains(rule), statementStart: stmtRange?.lowerBound, statementEnd: stmtRange?.upperBound))
    }

    private func enclosingStatementRange(for context: Syntax) -> Range<Int>? {
        var cursor: Syntax? = context
        while let current = cursor {
            if let item = current.as(CodeBlockItemSyntax.self) {
                return range(item)
            }
            cursor = current.parent
        }
        return nil
    }

    private func inferSchemaIneligibleReason(rule: String, context: Syntax) -> String {
        if let disallowed = schemaDisallowedReason(context) {
            return disallowed
        }
        let raw = map.text(range(context))
        if raw.contains(where: \.isNewline) || raw.contains("//") || raw.contains("/*") {
            return "multiline"
        }
        if let expr = context.as(ExprSyntax.self), !isClosureSafeExpr(expr) {
            return "unsafe-expr"
        }
        switch rule {
        case "comparison-boundary", "comparison-negation", "comparison-operator", "comparison-margin",
             "comparison-constant", "integer-threshold", "condition-constant", "condition-negation",
             "logical-operator", "logical-operand", "ternary-branch", "ternary-swap",
             "null-fallback", "remove-not", "extreme-swap", "sort-order", "quantifier-swap", "sequence-end",
             "optional-empty", "catch-path", "guard-outcome":
            return "context-unsupported"
        default:
            return "rule-unsupported"
        }
    }

    private func queue(_ edits: [ParityEdit], in context: some SyntaxProtocol, returnSchema: SchemaSite? = nil) {
        for edit in edits {
            let schema = switch edit.rule {
            case "return-value": returnSchema
            case "optional-empty": choiceSite(edit.bytes, context: Syntax(context))
            default: SchemaSite?.none
            }
            supplemental.append((edit, Syntax(context), schema))
        }
    }

    func appendSupplementalEdits() {
        guard !supplemental.isEmpty else { return }
        var seen = Set(candidates.map { EditIdentity(bytes: $0.start..<$0.end, replacement: $0.after) })
        for (edit, context, schema) in supplemental {
            let identity = EditIdentity(bytes: edit.bytes, replacement: edit.replacement)
            guard seen.insert(identity).inserted else { continue }
            let isEmptyResult = edit.rule == "optional-empty"
            add(edit.bytes, rule: edit.rule, after: edit.replacement, schema: schema, suggestion: edit.suggestion,
                targeted: isEmptyResult, formerRule: isEmptyResult ? "return-value" : nil, context: context)
        }
    }

    private struct EditIdentity: Hashable {
        let bytes: Range<Int>
        let replacement: String
    }

    private func lexicalScope(_ context: Syntax) -> String {
        var path: [String] = []
        var cursor: Syntax? = context
        while let node = cursor {
            if let function = node.as(FunctionDeclSyntax.self) {
                let parameters = function.signature.parameterClause.parameters.map {
                    "\($0.firstName.text):\($0.type.trimmedDescription)"
                }
                path.append(function.name.text + "(" + parameters.joined(separator: ",") + ")")
            } else if let type = node.as(StructDeclSyntax.self) { path.append("struct " + type.name.text) }
            else if let type = node.as(ClassDeclSyntax.self) { path.append("class " + type.name.text) }
            else if let type = node.as(EnumDeclSyntax.self) { path.append("enum " + type.name.text) }
            else if let type = node.as(ActorDeclSyntax.self) { path.append("actor " + type.name.text) }
            else if let type = node.as(ExtensionDeclSyntax.self) { path.append("extension " + type.extendedType.trimmedDescription) }
            else if let binding = node.as(PatternBindingSyntax.self) { path.append(binding.pattern.trimmedDescription) }
            cursor = node.parent
        }
        return path.reversed().joined(separator: "/")
    }

    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: MacroExpansionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

    /// The condition of `#if` is decided by the compiler. No test can tell its mutants apart.
    override func visit(_ node: IfConfigClauseSyntax) -> SyntaxVisitorContinueKind {
        if let elements = node.elements { walk(elements) }
        return .skipChildren
    }

    override func visit(_ node: SequenceExprSyntax) -> SyntaxVisitorContinueKind {
        let elements = Array(node.elements)
        let scalar = scalarSchema(for: node, elements: elements)
        let folded = foldOperators(of: node, elements: elements)
        for slot in elements.indices where slot > 0 && slot + 1 < elements.count {
            guard let op = elements[slot].as(BinaryOperatorExprSyntax.self) else { continue }
            let left = elements[slot - 1]
            let right = elements[slot + 1]
            let symbol = op.operator.text
            let parts = folded[range(op.operator).lowerBound]
            if let complement = Self.complements[symbol] {
                let originalOperator = range(op.operator)
                let closed: SchemaSite?
                if elements.count == 3 {
                    closed = schema(for: node, left: left, right: right, symbol: symbol)
                } else {
                    closed = foldedComparisonSchema(for: node, operatorRange: originalOperator, symbol: symbol)
                }
                let shape = closed ?? parts.flatMap { comparisonSite($0, context: Syntax(node)) }
                let boundaryValue = integer(right)
                let comparisonExpr: String?
                let exprRange: Range<Int>
                if elements.count == 3 {
                    comparisonExpr = "\(left.trimmedDescription) \(symbol) \(right.trimmedDescription)"
                    exprRange = range(left).lowerBound..<range(right).upperBound
                } else if let folded = foldedComparisonExpression(node: node, operatorRange: originalOperator, symbol: symbol) {
                    comparisonExpr = folded.expression
                    exprRange = folded.range
                } else {
                    comparisonExpr = nil
                    exprRange = range(left).lowerBound..<range(right).upperBound
                }
                let leftStartLine = map.location(exprRange.lowerBound).line
                let rightEndByte = max(exprRange.lowerBound, exprRange.upperBound - 1)
                let rightEndLine = map.location(rightEndByte).line
                let exprMultiline = leftStartLine != rightEndLine
                let boundarySuggestion = elements.count == 3 ? witness(for: node, left: left, value: boundaryValue,
                                                  expected: symbol == ">=" || symbol == "<=") : nil
                if let boundary = Self.boundaries[symbol] {
                    let equiv = likelyEquivalentBoundaryReason(node: node, elements: elements, slot: slot,
                                                               left: left, right: right, symbol: symbol)
                    add(originalOperator, rule: "comparison-boundary", after: boundary, schema: shape,
                        suggestion: equiv == nil ? boundarySuggestion : nil,
                        expression: comparisonExpr, expressionMultiline: exprMultiline,
                        likelyEquivalent: equiv, context: Syntax(node))
                }
                add(originalOperator, rule: "comparison-negation", after: complement, schema: shape,
                    expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                if elements.count == 3, let boundaryValue, Self.boundaries[symbol] != nil {
                    for step in [-1, 1] {
                        let (shifted, overflow) = boundaryValue.addingReportingOverflow(Int64(step))
                        guard !overflow else { continue }
                        let input = (symbol == ">" || symbol == "<=") ? max(shifted, boundaryValue) : min(shifted, boundaryValue)
                        add(range(right), rule: "integer-threshold", after: String(shifted), schema: shape,
                            suggestion: witness(for: node, left: left, value: input,
                                expected: symbol == "<" ? input < boundaryValue : symbol == ">" ? input > boundaryValue :
                                    symbol == "<=" ? input <= boundaryValue : input >= boundaryValue),
                            expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                    }
                } else if elements.count > 3, let boundaryValue, Self.boundaries[symbol] != nil,
                          foldedRightOperandMatches(node: node, operatorRange: originalOperator, rightRange: range(right)) {
                    let rightRange = range(right)
                    let thresholdSchema = shape.flatMap { site in
                        site.start <= rightRange.lowerBound && rightRange.upperBound <= site.end ? site : nil
                    }
                    for step in [-1, 1] {
                        let (shifted, overflow) = boundaryValue.addingReportingOverflow(Int64(step))
                        guard !overflow else { continue }
                        add(rightRange, rule: "integer-threshold", after: String(shifted), schema: thresholdSchema,
                            suggestion: nil, expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                    }
                } else if elements.count == 3, boundaryValue == nil, Self.boundaries[symbol] != nil,
                          shape?.rightOperand != nil {
                    let rhsText = right.trimmedDescription
                    add(range(right), rule: "comparison-margin", after: "(\(rhsText) - 1)", schema: shape,
                        expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                    add(range(right), rule: "comparison-margin", after: "(\(rhsText) + 1)", schema: shape,
                        expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                }
                if Self.boundaries[symbol] != nil {
                    for other in ["<", "<=", ">", ">=", "==", "!="]
                    where other != symbol && other != complement && other != Self.boundaries[symbol] {
                        add(originalOperator, rule: "comparison-operator", after: other, schema: shape,
                            expression: comparisonExpr, expressionMultiline: exprMultiline, context: Syntax(node))
                    }
                }
            }
            if symbol == "??" {
                nilFallback(node, elements: elements, left: left, right: right, parts: parts)
                continue
            }
            let family: String
            switch symbol {
            case "&&", "||": family = "logical-operator"
            case "...", "..<": family = "range-boundary"
            case let op where op.hasSuffix("="): family = "compound-assignment"
            default: family = "arithmetic-operator"
            }
            let isLogical = symbol == "&&" || symbol == "||"
            let condLogical = isLogical ? conditionLogicalSchema(for: node, elements: elements) : nil
            let isLongChain = isLogical && (parts?.logicalTerms.count ?? 0) > Self.mostNestedTerms
            let chain = isLongChain ? parts.flatMap { chainSite($0, context: Syntax(node)) } : nil
            let customLogic = isLogical && !declaredNames.isDisjoint(with: ["&&", "||"])
            let closed = customLogic ? choiceSite(range(node), context: Syntax(node)) : (isLongChain ? chain : scalar ?? condLogical)
            let targeted: Bool
            let switched: SchemaSite?
            if isLogical {
                targeted = true
                switched = closed == nil && !isLongChain ? parts.flatMap { logicalOperatorSite($0, context: Syntax(node)) } : nil
            } else if family == "range-boundary" {
                switched = parts.flatMap { rangeSite($0, node: node) }
                targeted = switched != nil
            } else if family == "arithmetic-operator", Self.arithmeticExchanges[symbol] != nil {
                // A string literal in a separate condition says nothing about this addition.
                let lhs = parts?.leftOperand ?? left
                let rhs = parts?.rightOperand ?? right
                let concatenates = symbol == "+" && (isConcatenated(lhs) || isConcatenated(rhs))
                // The folded copy has other positions, which the lookup of a declaration needs.
                let place = left.trimmedDescription == lhs.trimmedDescription ? left : lhs
                targeted = !concatenates && !isNeutralOperand(symbol, left: place, right: rhs, in: enclosingFunction(node))
                switched = targeted && closed == nil ? parts.flatMap { arithmeticSite($0, context: Syntax(node)) } : nil
            } else {
                targeted = false
                switched = nil
            }
            for (index, other) in Self.alternatives[symbol, default: []].enumerated() {
                let recognizableOperands = slot == 1 &&
                    (elements.count == 3 || elements[3].is(UnresolvedTernaryExprSyntax.self))
                let hint = family == "logical-operator" ? TestGuidance.logical(symbol,
                    left: recognizableOperands ? left : nil, right: recognizableOperands ? right : nil) : nil
                let dividesByZero = ["/", "%"].contains(other) && integer(right) == 0
                append(op.operator, rule: family, after: other,
                       schema: dividesByZero ? nil : (closed ?? (index == 0 ? switched : nil)), suggestion: hint,
                       targeted: targeted && index == 0 && !dividesByZero)
            }
            guard isLogical else { continue }
            guard let parts else {
                if elements.count == 3 {
                    for operand in [left, right] {
                        append(node, rule: "logical-operand", after: "(\(operand.trimmedDescription))", schema: closed, targeted: true)
                    }
                }
                continue
            }
            let site = closed ?? (isLongChain ? nil : shortCircuitSite(parts, context: Syntax(node)))
            // In `a && b && c`, keeping only `c` drops two conditions, and each of them is dropped alone elsewhere.
            for operand in parts.leftSymbol == symbol ? [parts.left] : [parts.left, parts.right] {
                add(parts.node, rule: "logical-operand", after: "(\(map.text(operand)))", schema: site,
                    targeted: true, context: Syntax(node))
            }
        }
        queue(ParityEdits.sequence(node, elements: elements), in: node)
        return .visitChildren
    }

    private func nilFallback(_ node: SequenceExprSyntax, elements: [ExprSyntax], left: ExprSyntax, right: ExprSyntax,
                             parts: FoldedOperator?) {
        let simple = elements.count == 3
        if simple { append(node, rule: "nil-coalescing", after: "(\(left.trimmedDescription))") }
        guard parts != nil || simple else { return }
        // `try` and `await` before the left operand cover the whole expression, so the edit starts after them.
        let edit = parts?.node ?? range(node)
        let leftText = map.text(parts?.left ?? range(left))
        let rightText = map.text(parts?.right ?? range(right))
        let closed = simple && !declaredNames.contains("??") ? nilCoalescingSchema(for: node, left: left, right: right) : nil
        let site = closed ?? parts.flatMap { coalesceSite($0, node: node) }
        // On their own, `[]` and `.zero` have no type, and a type cannot be read from an expression with `await`.
        let isOpen = site?.resolvedKind == .coalesce && site?.typeIsFixed != true
        let fallback = parts?.rightOperand ?? right
        let needsContext = fallback.is(NilLiteralExprSyntax.self) || ["[]", "[:]"].contains(rightText) || rightText.hasPrefix(".")
        let waits = map.text(range(node)).range(of: #"\bawait\b"#, options: .regularExpression) != nil ||
            node.parent?.is(AwaitExprSyntax.self) == true
        add(edit, rule: "null-fallback", after: "(\(rightText))", schema: isOpen && needsContext ? nil : site,
            suggestion: TestGuidance.nilFallback(left: leftText, right: rightText),
            targeted: true, formerRule: "nil-coalescing-fallback", context: Syntax(node))
        add(edit, rule: "null-fallback", after: "(\(leftText))!", schema: isOpen && waits ? nil : site,
            suggestion: "Give `\(leftText)` a nil value. Assert that the fallback `\(rightText)` is used.",
            targeted: true, context: Syntax(node))
    }

    private func integer(_ node: ExprSyntax) -> Int64? {
        let spelling = node.trimmedDescription
        guard spelling.utf8.allSatisfy({ $0 == 45 || $0 == 95 || (48...57).contains($0) }) else { return nil }
        return Int64(spelling.replacingOccurrences(of: "_", with: ""))
    }

    private static let standardIntegerTypeNames: Set<String> = [
        "Int", "Int8", "Int16", "Int32", "Int64",
        "UInt", "UInt8", "UInt16", "UInt32", "UInt64"
    ]

    private func isStandardIntegerTypeSpelling(_ spelling: String) -> Bool {
        let stripped = spelling.hasPrefix("Swift.") ? String(spelling.dropFirst("Swift.".count)) : spelling
        return Self.standardIntegerTypeNames.contains(stripped)
    }

    private func isPureStandardIntegerOperand(_ node: ExprSyntax, in function: FunctionDeclSyntax) -> Bool {
        if shadowsStandardIntegerType { return false }
        if integer(node) != nil { return true }
        guard let ref = node.as(DeclReferenceExprSyntax.self) else { return false }
        let name = ref.baseName.text
        guard isPureLocalOrParameter(name, before: node.position, in: function) else { return false }
        if let body = function.body {
            // Reject if any inner block, conditional binding, or loop shadows `name`
            let shadowChecker = NestedNameShadowChecker(name: name, topLevelStatements: body.statements)
            shadowChecker.walk(body)
            if shadowChecker.shadowed { return false }
            var topLevelMatches: [PatternBindingSyntax] = []
            for item in body.statements where item.position < node.position {
                if let decl = item.item.as(VariableDeclSyntax.self), decl.bindingSpecifier.text == "let" {
                    for binding in decl.bindings {
                        if binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name,
                           binding.accessorBlock == nil {
                            topLevelMatches.append(binding)
                        }
                    }
                }
            }
            if let binding = topLevelMatches.last {
                if let ann = binding.typeAnnotation?.type.trimmedDescription {
                    return isStandardIntegerTypeSpelling(ann)
                }
                if let initVal = binding.initializer?.value, integer(initVal) != nil {
                    return true
                }
                return false
            }
        }
        return function.signature.parameterClause.parameters.contains {
            ($0.secondName ?? $0.firstName).text == name &&
            !$0.type.is(AttributedTypeSyntax.self) &&
            isStandardIntegerTypeSpelling($0.type.trimmedDescription)
        }
    }

    private func foldedComparisonExpression(node: SequenceExprSyntax, operatorRange: Range<Int>, symbol: String) -> (expression: String, range: Range<Int>)? {
        guard let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description else { return nil }
        let offset = node.position.utf8Offset - folded.position.utf8Offset
        let matcher = FoldedComparisonExpressionFinder(offset: offset, operatorRange: operatorRange)
        matcher.walk(folded)
        guard let lhs = matcher.leftText, let rhs = matcher.rightText, let range = matcher.exprRange else { return nil }
        return ("\(lhs) \(symbol) \(rhs)", range)
    }

    private func likelyEquivalentBoundaryReason(node: SequenceExprSyntax, elements: [ExprSyntax], slot: Int,
                                                left: ExprSyntax, right: ExprSyntax, symbol: String) -> String? {
        guard Self.boundaries[symbol] != nil,
              let function = enclosingFunction(node),
              function.genericParameterClause == nil,
              isPureStandardIntegerOperand(left, in: function),
              isPureStandardIntegerOperand(right, in: function) else { return nil }
        let lhsText = left.trimmedDescription
        let rhsText = right.trimmedDescription

        func unwrapParens(_ expr: ExprSyntax) -> ExprSyntax {
            var current = expr
            while let tuple = current.as(TupleExprSyntax.self),
                  tuple.elements.count == 1,
                  let inner = tuple.elements.first, inner.label == nil {
                current = inner.expression
            }
            return current
        }

        func isZeroLiteral(_ expr: ExprSyntax) -> Bool {
            let text = unwrapParens(expr).trimmedDescription.replacingOccurrences(of: "_", with: "")
            return text == "0"
        }

        func isDifferenceOfOperands(_ expr: ExprSyntax) -> Bool {
            let unwrapped = unwrapParens(expr)
            if let seq = unwrapped.as(SequenceExprSyntax.self) {
                let parts = Array(seq.elements)
                guard parts.count == 3,
                      let op = parts[1].as(BinaryOperatorExprSyntax.self), op.operator.text == "-" else { return false }
                let a = unwrapParens(parts[0]).trimmedDescription
                let b = unwrapParens(parts[2]).trimmedDescription
                return (a == lhsText && b == rhsText) || (a == rhsText && b == lhsText)
            }
            if let infix = unwrapped.as(InfixOperatorExprSyntax.self),
               let op = infix.operator.as(BinaryOperatorExprSyntax.self), op.operator.text == "-" {
                let a = unwrapParens(infix.leftOperand).trimmedDescription
                let b = unwrapParens(infix.rightOperand).trimmedDescription
                return (a == lhsText && b == rhsText) || (a == rhsText && b == lhsText)
            }
            return false
        }

        func isDifferenceSlice(_ slice: ArraySlice<ExprSyntax>) -> Bool {
            if slice.count == 1, let only = slice.first {
                return isDifferenceOfOperands(only)
            }
            guard slice.count == 3 else { return false }
            let arr = Array(slice)
            guard let op = arr[1].as(BinaryOperatorExprSyntax.self), op.operator.text == "-" else { return false }
            let a = unwrapParens(arr[0]).trimmedDescription
            let b = unwrapParens(arr[2]).trimmedDescription
            return (a == lhsText && b == rhsText) || (a == rhsText && b == lhsText)
        }

        func branchText(_ slice: ArraySlice<ExprSyntax>) -> String? {
            guard slice.count == 1, let only = slice.first else { return nil }
            return unwrapParens(only).trimmedDescription
        }

        // Pattern A1: Unfolded ternary in SequenceExprSyntax: `lhs >= rhs ? 0 : rhs - lhs` or `x < 0 ? 0 : x`
        if slot == 1, elements.count >= 5,
           let ternary = elements[3].as(UnresolvedTernaryExprSyntax.self) {
            let thenExpr = ternary.thenExpression
            let elseSlice = elements[4...]
            let thenText = unwrapParens(thenExpr).trimmedDescription
            if let elseText = branchText(elseSlice),
               (thenText == lhsText && elseText == rhsText) || (thenText == rhsText && elseText == lhsText) {
                return "Boundary clamp: when \(lhsText) == \(rhsText), both branches evaluate to \(rhsText)"
            }
            if (isZeroLiteral(thenExpr) && isDifferenceSlice(elseSlice)) ||
                (elseSlice.count == 1 && isZeroLiteral(elseSlice[elseSlice.startIndex]) && isDifferenceOfOperands(thenExpr)) {
                return "Zero-difference boundary: when \(lhsText) == \(rhsText), both branches evaluate to 0"
            }
        }

        // Pattern A2: Folded TernaryExprSyntax or parenthesized condition `(lhs >= rhs) ? then : else`
        if elements.count == 3 {
            var condRoot: Syntax = Syntax(node)
            while let parent = condRoot.parent {
                if parent.is(LabeledExprSyntax.self) || parent.is(LabeledExprListSyntax.self) || parent.is(TupleExprSyntax.self) {
                    condRoot = parent
                    continue
                }
                break
            }
            if let ternary = condRoot.parent?.as(TernaryExprSyntax.self), ternary.condition.id == condRoot.id {
                let thenExpr = ternary.thenExpression
                let elseExpr = ternary.elseExpression
                let thenText = unwrapParens(thenExpr).trimmedDescription
                let elseText = unwrapParens(elseExpr).trimmedDescription
                if (thenText == lhsText && elseText == rhsText) || (thenText == rhsText && elseText == lhsText) {
                    return "Boundary clamp: when \(lhsText) == \(rhsText), both branches evaluate to \(rhsText)"
                }
                if (isZeroLiteral(thenExpr) && isDifferenceOfOperands(elseExpr)) ||
                    (isZeroLiteral(elseExpr) && isDifferenceOfOperands(thenExpr)) {
                    return "Zero-difference boundary: when \(lhsText) == \(rhsText), both branches evaluate to 0"
                }
            } else if let seq = condRoot.parent?.as(ExprListSyntax.self)?.parent?.as(SequenceExprSyntax.self) {
                let seqElems = Array(seq.elements)
                if seqElems.count >= 3, seqElems[0].id == condRoot.id,
                   let ternary = seqElems[1].as(UnresolvedTernaryExprSyntax.self) {
                    let thenExpr = ternary.thenExpression
                    let elseSlice = seqElems[2...]
                    let thenText = unwrapParens(thenExpr).trimmedDescription
                    if let elseText = branchText(elseSlice),
                       (thenText == lhsText && elseText == rhsText) || (thenText == rhsText && elseText == lhsText) {
                        return "Boundary clamp: when \(lhsText) == \(rhsText), both branches evaluate to \(rhsText)"
                    }
                    if (isZeroLiteral(thenExpr) && isDifferenceSlice(elseSlice)) ||
                        (elseSlice.count == 1 && isZeroLiteral(elseSlice[elseSlice.startIndex]) && isDifferenceOfOperands(thenExpr)) {
                        return "Zero-difference boundary: when \(lhsText) == \(rhsText), both branches evaluate to 0"
                    }
                }
            }
        }

        // Pattern B: Early-return `if` / `guard` clamp followed by matching return or zero-diff binding+return
        if elements.count == 3,
           let condElem = node.parent?.as(ConditionElementSyntax.self),
           let condList = condElem.parent?.as(ConditionElementListSyntax.self),
           condList.count == 1 {
            let earlyReturnExpr: ExprSyntax?
            let stmtNode: Syntax?
            if let ifExpr = condList.parent?.as(IfExprSyntax.self),
               ifExpr.elseBody == nil,
               ifExpr.body.statements.count == 1,
               let ret = ifExpr.body.statements.first?.item.as(ReturnStmtSyntax.self),
               let retExpr = ret.expression {
                earlyReturnExpr = retExpr
                stmtNode = ifExpr.parent?.is(ExpressionStmtSyntax.self) == true ? ifExpr.parent?.parent : ifExpr.parent
            } else if let guardStmt = condList.parent?.as(GuardStmtSyntax.self),
                      guardStmt.body.statements.count == 1,
                      let ret = guardStmt.body.statements.first?.item.as(ReturnStmtSyntax.self),
                      let retExpr = ret.expression {
                earlyReturnExpr = retExpr
                stmtNode = guardStmt.parent
            } else {
                earlyReturnExpr = nil
                stmtNode = nil
            }
            if let earlyReturnExpr,
               let blockItem = stmtNode?.as(CodeBlockItemSyntax.self),
               let blockList = blockItem.parent?.as(CodeBlockItemListSyntax.self) {
                let items = Array(blockList)
                if let idx = items.firstIndex(where: { $0.id == blockItem.id }), idx + 1 < items.count {
                    let isFunctionBody = blockList.parent?.as(CodeBlockSyntax.self)?.id == function.body?.id
                    let nextItem = items[idx + 1].item
                    let earlyText = unwrapParens(earlyReturnExpr).trimmedDescription
                    // Case B1: immediate `return <expr>` (or implicit last-statement expr ONLY at function body level)
                    let nextReturnExpr: ExprSyntax? = nextItem.as(ReturnStmtSyntax.self)?.expression ??
                        (isFunctionBody && idx + 1 == items.count - 1 ? nextItem.as(ExprSyntax.self) : nil)
                    if let nextReturnExpr {
                        let nextText = unwrapParens(nextReturnExpr).trimmedDescription
                        if (earlyText == lhsText && nextText == rhsText) || (earlyText == rhsText && nextText == lhsText) {
                            return "Boundary clamp: when \(lhsText) == \(rhsText), both paths return \(rhsText)"
                        }
                        if isZeroLiteral(earlyReturnExpr) && isDifferenceOfOperands(nextReturnExpr) {
                            return "Zero-difference boundary: when \(lhsText) == \(rhsText), both paths return 0"
                        }
                    }
                    // Case B2: `let d = lhs - rhs` followed immediately by `return d` (no non-zero offset!)
                    if isZeroLiteral(earlyReturnExpr),
                       idx + 2 < items.count,
                       let varDecl = nextItem.as(VariableDeclSyntax.self),
                       varDecl.bindingSpecifier.text == "let",
                       varDecl.bindings.count == 1,
                       let binding = varDecl.bindings.first,
                       let bindingName = binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text,
                       let initExpr = binding.initializer?.value,
                       isDifferenceOfOperands(initExpr) {
                        let afterItem = items[idx + 2].item
                        let afterRetExpr: ExprSyntax? = afterItem.as(ReturnStmtSyntax.self)?.expression ??
                            (isFunctionBody && idx + 2 == items.count - 1 ? afterItem.as(ExprSyntax.self) : nil)
                        if let afterRetExpr, unwrapParens(afterRetExpr).trimmedDescription == bindingName {
                            return "Zero-difference boundary: when \(lhsText) == \(rhsText), \(bindingName) is 0 and both paths return 0"
                        }
                    }
                }
            }
        }

        // Pattern C: Enclosing `if lhs != rhs` (then-branch) or preceding `guard lhs != rhs else { ... }`
        // guarantees that `lhs == rhs` is unreachable at this comparison.
        // Restricted to simple 3-element comparisons so compound expressions like `a + b >= c` are never misclassified.
        if elements.count == 3 {
            func conditionExcludesEquality(_ conditions: ConditionElementListSyntax) -> Bool {
                for element in conditions {
                    guard case .expression(let condExpr) = element.condition else { continue }
                    let unwrapped = unwrapParens(condExpr)
                    if let seq = unwrapped.as(SequenceExprSyntax.self) {
                        let parts = Array(seq.elements)
                        if parts.count == 3,
                           let op = parts[1].as(BinaryOperatorExprSyntax.self), op.operator.text == "!=" {
                            let a = unwrapParens(parts[0]).trimmedDescription
                            let b = unwrapParens(parts[2]).trimmedDescription
                            if (a == lhsText && b == rhsText) || (a == rhsText && b == lhsText) {
                                return true
                            }
                        }
                    } else if let infix = unwrapped.as(InfixOperatorExprSyntax.self),
                              let op = infix.operator.as(BinaryOperatorExprSyntax.self), op.operator.text == "!=" {
                        let a = unwrapParens(infix.leftOperand).trimmedDescription
                        let b = unwrapParens(infix.rightOperand).trimmedDescription
                        if (a == lhsText && b == rhsText) || (a == rhsText && b == lhsText) {
                            return true
                        }
                    }
                }
                return false
            }

            func bindingStableAcrossCondition(operand: ExprSyntax, conditionPosition: AbsolutePosition) -> Bool {
                if integer(operand) != nil { return true }
                guard let name = unwrapParens(operand).as(DeclReferenceExprSyntax.self)?.baseName.text,
                      let body = function.body else { return false }
                let collector = BindingPositionCollector(name: name)
                collector.walk(body)
                let isParam = function.signature.parameterClause.parameters.contains {
                    ($0.secondName ?? $0.firstName).text == name
                }
                if isParam {
                    return collector.positions.isEmpty
                }
                return collector.positions.count == 1 && collector.positions[0] < conditionPosition
            }

            var ancestor: Syntax? = Syntax(node)
            while let current = ancestor, current.id != function.id {
                if let ifExpr = current.parent?.as(IfExprSyntax.self),
                   current.id == ifExpr.body.id,
                   conditionExcludesEquality(ifExpr.conditions),
                   bindingStableAcrossCondition(operand: left, conditionPosition: ifExpr.conditions.position),
                   bindingStableAcrossCondition(operand: right, conditionPosition: ifExpr.conditions.position) {
                    return "Unreachable boundary: enclosing condition guarantees \(lhsText) != \(rhsText)"
                }
                if let blockItem = current.as(CodeBlockItemSyntax.self),
                   let blockList = blockItem.parent?.as(CodeBlockItemListSyntax.self) {
                    for prior in blockList {
                        if prior.id == blockItem.id { break }
                        if let guardStmt = prior.item.as(GuardStmtSyntax.self),
                           conditionExcludesEquality(guardStmt.conditions),
                           bindingStableAcrossCondition(operand: left, conditionPosition: guardStmt.conditions.position),
                           bindingStableAcrossCondition(operand: right, conditionPosition: guardStmt.conditions.position) {
                            return "Unreachable boundary: preceding guard guarantees \(lhsText) != \(rhsText)"
                        }
                    }
                }
                ancestor = current.parent
            }
        }

        return nil
    }

    private func foldedRightOperandMatches(node: SequenceExprSyntax, operatorRange: Range<Int>, rightRange: Range<Int>) -> Bool {
        guard let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description else { return false }
        let offset = node.position.utf8Offset - folded.position.utf8Offset
        let matcher = FoldedComparisonMatcher(offset: offset, operatorRange: operatorRange, rightRange: rightRange)
        matcher.walk(folded)
        return matcher.matched
    }

    private func enclosingFunction(_ node: some SyntaxProtocol) -> FunctionDeclSyntax? {
        var current = node.parent
        while let item = current {
            if let function = item.as(FunctionDeclSyntax.self) { return function }
            if item.is(ClosureExprSyntax.self) || item.is(AccessorDeclSyntax.self) { return nil }
            current = item.parent
        }
        return nil
    }

    private func isGuaranteedBoolContext(for node: Syntax) -> Bool {
        var current = node
        while let parent = current.parent {
            if let labeled = parent.as(LabeledExprSyntax.self),
               labeled.label == nil,
               let list = labeled.parent?.as(LabeledExprListSyntax.self),
               list.count == 1,
               let tuple = list.parent?.as(TupleExprSyntax.self) {
                current = Syntax(tuple)
                continue
            }
            break
        }
        guard let parent = current.parent else { return false }
        if parent.is(ConditionElementSyntax.self) { return true }
        if let ternary = parent.as(TernaryExprSyntax.self), ternary.condition.id == current.id { return true }
        if let exprList = parent.as(ExprListSyntax.self),
           let seq = exprList.parent?.as(SequenceExprSyntax.self) {
            let elements = Array(seq.elements)
            if elements.count >= 3, elements[0].id == current.id, elements[1].is(UnresolvedTernaryExprSyntax.self) {
                return true
            }
        }
        let function = enclosingFunction(current)
        let boolReturn = ["Bool", "Swift.Bool"].contains(function?.signature.returnClause?.type.trimmedDescription ?? "")
        guard boolReturn else { return false }
        if parent.is(ReturnStmtSyntax.self) { return true }
        if parent.is(CodeBlockItemSyntax.self),
           function?.body?.statements.count == 1,
           function?.body?.statements.first?.item.id == current.id {
            return true
        }
        return false
    }

    private func schema(for node: SequenceExprSyntax, left: ExprSyntax, right: ExprSyntax, symbol: String) -> SchemaSite? {
        guard isGuaranteedBoolContext(for: Syntax(node)) else { return nil }
        guard isClosureSafeExpr(left), isClosureSafeExpr(right) else { return nil }
        guard !hasDisallowedAncestor(Syntax(node)) else { return nil }
        let position = range(node)
        let raw = map.text(position)
        guard !raw.contains(where: \.isNewline), !raw.contains("//"), !raw.contains("/*") else { return nil }
        let function = enclosingFunction(node)
        let leftName = left.as(DeclReferenceExprSyntax.self)?.baseName.text
        let pureLeft = leftName.map { isPureLocalOrParameter($0, before: left.position, in: function) } ?? false
        let hasLiteralThreshold = integer(right) != nil
        let rightVarName = right.as(DeclReferenceExprSyntax.self)?.baseName.text
        let pureRightVar = rightVarName.map { isPureLocalOrParameter($0, before: right.position, in: function) } ?? false
        let bothSidesConstantInZeroArg: Bool = {
            guard let function, function.signature.parameterClause.parameters.isEmpty else { return false }
            let leftConst = isCompileTimeConstantOperand(left, before: left.position, in: function)
            let rightConst = isCompileTimeConstantOperand(right, before: right.position, in: function)
            return leftConst && rightConst
        }()
        let observeInteger = pureLeft && (hasLiteralThreshold || pureRightVar) && !bothSidesConstantInZeroArg
        let staticInt = observeInteger && hasLiteralThreshold &&
            !shadowsStandardIntegerType &&
            function?.genericParameterClause == nil &&
            leftName.map { isExplicitIntParameter($0, in: function) } == true
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: symbol, integerParameter: observeInteger ? leftName : nil,
                          threshold: observeInteger && hasLiteralThreshold ? right.trimmedDescription : nil,
                          rightOperand: observeInteger && !hasLiteralThreshold ? rightVarName : nil,
                          kind: .comparison,
                          staticIntComparison: staticInt ? true : nil)
    }

    private func foldedComparisonSchema(for node: SequenceExprSyntax, operatorRange: Range<Int>, symbol: String) -> SchemaSite? {
        guard isGuaranteedBoolContext(for: Syntax(node)),
              !hasDisallowedAncestor(Syntax(node)),
              let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description,
              let rootInfix = folded.as(InfixOperatorExprSyntax.self),
              let op = rootInfix.operator.as(BinaryOperatorExprSyntax.self) else { return nil }
        let offset = node.position.utf8Offset - folded.position.utf8Offset
        let opStart = op.operator.positionAfterSkippingLeadingTrivia.utf8Offset + offset
        let opEnd = op.operator.endPositionBeforeTrailingTrivia.utf8Offset + offset
        guard opStart..<opEnd == operatorRange else { return nil }
        guard isClosureSafeExpr(rootInfix.leftOperand), isClosureSafeExpr(rootInfix.rightOperand) else { return nil }
        let position = range(node)
        guard position.lowerBound <= operatorRange.lowerBound, operatorRange.upperBound <= position.upperBound else { return nil }
        let raw = map.text(position)
        guard !raw.contains(where: \.isNewline), !raw.contains("//"), !raw.contains("/*") else { return nil }
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: symbol, integerParameter: nil, threshold: nil,
                          kind: .comparison)
    }

    private func conditionLogicalSchema(for node: SequenceExprSyntax, elements: [ExprSyntax]) -> SchemaSite? {
        guard elements.count == 3, node.parent?.is(ConditionElementSyntax.self) == true,
              let symbol = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text,
              symbol == "&&" || symbol == "||",
              safeOperand(elements[0]), safeOperand(elements[2]),
              !hasDisallowedAncestor(Syntax(node)) else { return nil }
        let function = enclosingFunction(node)
        let position = range(node)
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: symbol, integerParameter: nil, threshold: nil,
                          kind: .logical,
                          pureLeft: isPureBoolOperand(elements[0], in: function),
                          pureRight: isPureBoolOperand(elements[2], in: function),
                          leftText: elements[0].trimmedDescription,
                          rightText: elements[2].trimmedDescription,
                          operands: [SourceSpan(range(elements[0])), SourceSpan(range(elements[2]))])
    }

    private func conditionPrefixNotSchema(for node: PrefixOperatorExprSyntax) -> SchemaSite? {
        // A custom `!` can have effects, and its operand need not be a Bool.
        guard node.operator.text == "!", !declaredNames.contains("!"), node.parent?.is(ConditionElementSyntax.self) == true,
              safeOperand(node.expression), !hasDisallowedAncestor(Syntax(node)) else { return nil }
        let function = enclosingFunction(node)
        let position = range(node)
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: "!", integerParameter: nil, threshold: nil,
                          kind: .booleanCondition,
                          pureLeft: isPureBoolOperand(node.expression, in: function))
    }

    private func conditionSchema(for expression: ExprSyntax) -> SchemaSite? {
        if let comparison = comparisonSchema(for: expression) { return comparison }
        if let sequence = expression.as(SequenceExprSyntax.self),
           let logical = conditionLogicalSchema(for: sequence, elements: Array(sequence.elements)) {
            return logical
        }
        if let prefix = expression.as(PrefixOperatorExprSyntax.self),
           let negated = conditionPrefixNotSchema(for: prefix) {
            return negated
        }
        guard expression.parent?.is(ConditionElementSyntax.self) == true,
              safeOperand(expression), !hasDisallowedAncestor(Syntax(expression)) else { return nil }
        let function = enclosingFunction(expression)
        let position = range(expression)
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: "bool", integerParameter: nil, threshold: nil,
                          kind: .booleanCondition,
                          pureLeft: isPureBoolOperand(expression, in: function))
    }

    private func isPureBoolOperand(_ node: ExprSyntax, in function: FunctionDeclSyntax?) -> Bool {
        if node.is(BooleanLiteralExprSyntax.self) { return true }
        if let ref = node.as(DeclReferenceExprSyntax.self) {
            return isPureLocalOrParameter(ref.baseName.text, before: node.position, in: function)
        }
        return false
    }

    private func isPureBoolCondition(_ node: ExprSyntax, in function: FunctionDeclSyntax?) -> Bool {
        if isPureBoolOperand(node, in: function) { return true }
        if let prefix = node.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "!", !declaredNames.contains("!") {
            return isPureBoolOperand(prefix.expression, in: function)
        }
        return false
    }

    private func isClosureSafeExpr(_ node: ExprSyntax) -> Bool {
        let text = node.trimmedDescription
        guard !text.contains(where: \.isNewline), !text.contains("//"), !text.contains("/*") else { return false }
        let checker = ClosureSafetyChecker(viewMode: .sourceAccurate)
        checker.walk(node)
        return checker.safe
    }

    private func explicitReturnType(for node: some SyntaxProtocol, in function: FunctionDeclSyntax?) -> TypeSyntax? {
        guard let function,
              function.signature.effectSpecifiers == nil,
              let returnType = function.signature.returnClause?.type,
              !returnType.is(SomeOrAnyTypeSyntax.self) else { return nil }
        let isExplicitReturn = node.parent?.is(ReturnStmtSyntax.self) == true
        let isImplicitReturn = node.parent?.is(CodeBlockItemSyntax.self) == true &&
            function.body?.statements.count == 1 &&
            function.body?.statements.first?.item.id == node.id
        guard isExplicitReturn || isImplicitReturn else { return nil }
        return returnType
    }

    private func isKnownNonOptionalReturnType(_ type: TypeSyntax) -> Bool {
        if type.is(ArrayTypeSyntax.self) || type.is(DictionaryTypeSyntax.self) { return true }
        let name = type.as(IdentifierTypeSyntax.self)?.name.text ??
            type.as(MemberTypeSyntax.self).flatMap { $0.baseType.trimmedDescription == "Swift" ? $0.name.text : nil }
        guard let name else { return false }
        return [
            "Bool", "String", "Substring", "Character",
            "Int", "Int8", "Int16", "Int32", "Int64", "Int128",
            "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "UInt128",
            "Double", "Float", "Float16", "CGFloat", "Array", "Set", "Dictionary"
        ].contains(name)
    }

    private func ternarySchema(for node: some SyntaxProtocol, condition: ExprSyntax,
                               thenExpr: ExprSyntax, elseExpr: ExprSyntax) -> SchemaSite? {
        guard !hasDisallowedAncestor(Syntax(node)),
              let function = enclosingFunction(node),
              explicitReturnType(for: node, in: function) != nil,
              isClosureSafeExpr(condition), isClosureSafeExpr(thenExpr), isClosureSafeExpr(elseExpr) else { return nil }
        let position = range(node)
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: "?:", integerParameter: nil, threshold: nil,
                          kind: .ternary,
                          pureLeft: isPureBoolCondition(condition, in: function),
                          conditionText: condition.trimmedDescription,
                          leftText: thenExpr.trimmedDescription,
                          rightText: elseExpr.trimmedDescription,
                          operands: [SourceSpan(range(condition)), SourceSpan(range(thenExpr)), SourceSpan(range(elseExpr))])
    }

    private func nilCoalescingSchema(for node: SequenceExprSyntax, left: ExprSyntax, right: ExprSyntax) -> SchemaSite? {
        guard !hasDisallowedAncestor(Syntax(node)),
              let function = enclosingFunction(node),
              let returnType = explicitReturnType(for: node, in: function),
              isKnownNonOptionalReturnType(returnType),
              isClosureSafeExpr(left), isClosureSafeExpr(right) else { return nil }
        let pureLeft = left.as(DeclReferenceExprSyntax.self).map {
            isPureLocalOrParameter($0.baseName.text, before: left.position, in: function)
        } ?? false
        let position = range(node)
        return SchemaSite(start: position.lowerBound, end: position.upperBound,
                          comparisonOperator: "??", integerParameter: nil, threshold: nil,
                          kind: .nilCoalescing,
                          pureLeft: pureLeft,
                          leftText: left.trimmedDescription,
                          rightText: right.trimmedDescription,
                          operands: [SourceSpan(range(left)), SourceSpan(range(right))])
    }

    private static let safeDeclarationAttributes: Set<String> = [
        "MainActor", "Observable", "Sendable", "nonisolated", "available", "objc",
        "discardableResult", "frozen", "preconcurrency", "unchecked", "usableFromInline", "inline",
        "Test", "Suite", "Published", "State", "Binding", "Environment",
        "AppStorage", "FocusState", "GestureState", "ObservationIgnored",
        "ObservationTracked", "Model"
    ]

    private func disallowedAttributeReason(_ attributes: AttributeListSyntax) -> String? {
        for element in attributes {
            guard let attr = element.as(AttributeSyntax.self) else { return "attribute" }
            let rawName = attr.attributeName.trimmedDescription
            let baseName = rawName.split(separator: ".").last.map(String.init) ?? rawName
            // `@usableFromInline` alone only widens symbol visibility; the body still stays inside the module.
            if baseName == "inlinable" { return "inlinable" }
            if baseName.hasSuffix("Builder") {
                return "result-builder"
            }
            if !Self.safeDeclarationAttributes.contains(baseName) {
                return "attribute"
            }
        }
        return nil
    }

    private func isInsideExecutableBody(_ node: Syntax) -> Bool {
        var cursor = node.parent
        while let current = cursor {
            if current.is(FunctionDeclSyntax.self) || current.is(InitializerDeclSyntax.self) ||
                current.is(AccessorDeclSyntax.self) || current.is(DeinitializerDeclSyntax.self) ||
                current.is(SubscriptDeclSyntax.self) {
                return true
            }
            if current.is(MemberBlockSyntax.self) || current.is(SourceFileSyntax.self) {
                return false
            }
            cursor = current.parent
        }
        return false
    }

    private func schemaDisallowedReason(_ node: Syntax) -> String? {
        var parent = node.parent
        while let current = parent {
            if current.is(IfConfigDeclSyntax.self) { return "if-config" }
            if current.is(ClosureExprSyntax.self) { return "closure" }
            if current.is(AttributedTypeSyntax.self) { return "attributed-type" }
            if current.is(StringLiteralExprSyntax.self) { return "string-interpolation" }
            if current.is(AttributeSyntax.self) { return "attribute" }
            if current.is(EnumCaseElementSyntax.self) { return "enum-raw-value" }
            if current.is(ExpressionPatternSyntax.self) || current.is(SwitchCaseLabelSyntax.self) { return "pattern" }
            if current.is(GenericArgumentClauseSyntax.self) { return "generic-arg" }
            if current.is(FunctionParameterSyntax.self) { return "default-argument" }

            if let accessor = current.as(AccessorDeclSyntax.self) {
                if let attrReason = disallowedAttributeReason(accessor.attributes) { return attrReason }
            }
            if let decl = current.as(VariableDeclSyntax.self) {
                if let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
                // Check if we came from an accessor block (computed property) vs an initializer.
                let cameFromAccessor = decl.bindings.contains { binding in
                    guard let block = binding.accessorBlock else { return false }
                    return node.id == block.id || isDescendant(node, of: Syntax(block))
                }
                if cameFromAccessor {
                    // Reject opaque `some View` / SwiftUI-like computed properties that may implicitly use a result builder.
                    for binding in decl.bindings {
                        if let type = binding.typeAnnotation?.type, type.is(SomeOrAnyTypeSyntax.self) {
                            let desc = type.trimmedDescription
                            if desc.contains("View") || desc.contains("Scene") || desc.contains("ToolbarContent") || desc.contains("Commands") {
                                return "result-builder"
                            }
                        }
                    }
                } else {
                    // Initializer of a variable declaration: allow local variables inside functions/methods/accessors,
                    // disallow type-level stored properties and top-level globals.
                    if !isInsideExecutableBody(Syntax(decl)) {
                        return decl.parent?.is(CodeBlockItemSyntax.self) == true ? "top-level-var" : "stored-property"
                    }
                }
            }
            if let decl = current.as(FunctionDeclSyntax.self) {
                if let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
                if let ret = decl.signature.returnClause?.type, ret.is(SomeOrAnyTypeSyntax.self) {
                    let desc = ret.trimmedDescription
                    if desc.contains("View") || desc.contains("Scene") || desc.contains("ToolbarContent") || desc.contains("Commands") {
                        return "result-builder"
                    }
                }
            }
            if let decl = current.as(InitializerDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(SubscriptDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(StructDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(ClassDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(EnumDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(ActorDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }
            if let decl = current.as(ExtensionDeclSyntax.self),
               let attrReason = disallowedAttributeReason(decl.attributes) { return attrReason }

            parent = current.parent
        }
        return nil
    }

    private func isDescendant(_ node: Syntax, of ancestor: Syntax) -> Bool {
        var cursor = node.parent
        while let current = cursor {
            if current.id == ancestor.id { return true }
            cursor = current.parent
        }
        return false
    }

    private func hasDisallowedAncestor(_ node: Syntax) -> Bool {
        schemaDisallowedReason(node) != nil
    }

    private func expressionSchema(for node: ExprSyntax) -> (schema: SchemaSite?, reason: String?) {
        if let disallowed = schemaDisallowedReason(Syntax(node)) {
            return (nil, disallowed)
        }
        let position = range(node)
        let raw = map.text(position)
        if raw.contains(where: \.isNewline) || raw.contains("//") || raw.contains("/*") {
            return (nil, "multiline")
        }
        if !isClosureSafeExpr(node) {
            return (nil, "unsafe-expr")
        }
        return (SchemaSite(start: position.lowerBound, end: position.upperBound,
                           comparisonOperator: "expr", integerParameter: nil, threshold: nil,
                           kind: .expression), nil)
    }

    private func isExplicitIntParameter(_ name: String, in function: FunctionDeclSyntax?) -> Bool {
        guard let function else { return false }
        return function.signature.parameterClause.parameters.contains {
            let spelling = $0.type.trimmedDescription
            return ($0.secondName ?? $0.firstName).text == name &&
                !$0.type.is(AttributedTypeSyntax.self) &&
                (spelling == "Int" || spelling == "Swift.Int")
        }
    }

    private func isConstantLiteralExpr(_ expr: ExprSyntax) -> Bool {
        var current = expr
        while let tuple = current.as(TupleExprSyntax.self),
              tuple.elements.count == 1,
              let inner = tuple.elements.first, inner.label == nil {
            current = inner.expression
        }
        if let prefix = current.as(PrefixOperatorExprSyntax.self) {
            let op = prefix.operator.text
            guard op == "-" || op == "+" else { return false }
            var inner = prefix.expression
            while let tuple = inner.as(TupleExprSyntax.self),
                  tuple.elements.count == 1,
                  let only = tuple.elements.first, only.label == nil {
                inner = only.expression
            }
            return inner.is(IntegerLiteralExprSyntax.self) || inner.is(FloatLiteralExprSyntax.self)
        }
        return current.is(IntegerLiteralExprSyntax.self) ||
            current.is(FloatLiteralExprSyntax.self) ||
            current.is(BooleanLiteralExprSyntax.self) ||
            current.is(NilLiteralExprSyntax.self) ||
            (current.as(StringLiteralExprSyntax.self)?.segments.allSatisfy { $0.is(StringSegmentSyntax.self) } ?? false)
    }

    private func isCompileTimeConstantOperand(_ operand: ExprSyntax, before position: AbsolutePosition, in function: FunctionDeclSyntax) -> Bool {
        if isConstantLiteralExpr(operand) { return true }
        guard let name = operand.as(DeclReferenceExprSyntax.self)?.baseName.text,
              let body = function.body else { return false }
        let collector = BindingPositionCollector(name: name)
        collector.walk(body)
        guard collector.positions.count == 1, collector.positions[0] < position else { return false }
        for item in body.statements where item.position < position {
            if let decl = item.item.as(VariableDeclSyntax.self), decl.bindingSpecifier.text == "let",
               let binding = decl.bindings.first(where: {
                   $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name && $0.accessorBlock == nil
               }),
               let initVal = binding.initializer?.value,
               isConstantLiteralExpr(initVal) {
                return true
            }
        }
        return false
    }

    private func isPureLocalOrParameter(_ name: String, before position: AbsolutePosition, in function: FunctionDeclSyntax?) -> Bool {
        guard let function else { return false }
        if let body = function.body {
            let shadowChecker = ImpureBindingChecker(name: name)
            shadowChecker.walk(body)
            if shadowChecker.foundImpure { return false }
            for item in body.statements where item.position < position {
                if let decl = item.item.as(VariableDeclSyntax.self), decl.bindingSpecifier.text == "let",
                   decl.bindings.contains(where: {
                       $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name && $0.accessorBlock == nil
                   }) {
                    return true
                }
            }
        }
        if function.signature.parameterClause.parameters.contains(where: {
            ($0.secondName ?? $0.firstName).text == name &&
            !$0.type.is(AttributedTypeSyntax.self) &&
            !$0.type.trimmedDescription.hasPrefix("inout ")
        }) {
            return true
        }
        return false
    }

    private func comparisonSchema(for expression: ExprSyntax, soleReturn: Bool = false) -> SchemaSite? {
        guard let sequence = expression.as(SequenceExprSyntax.self), sequence.elements.count == 3,
              let left = sequence.elements.first, let right = sequence.elements.last,
              let symbol = sequence.elements.dropFirst().first?.as(BinaryOperatorExprSyntax.self)?.operator.text,
              Self.complements[symbol] != nil else { return nil }
        if soleReturn {
            guard let statements = enclosingFunction(sequence)?.body?.statements, statements.count == 1,
                  let item = statements.first?.item,
                  item.id == sequence.id || item.as(ReturnStmtSyntax.self)?.expression?.id == sequence.id else { return nil }
        }
        return schema(for: sequence, left: left, right: right, symbol: symbol)
    }

    private func scalarSchema(for node: SequenceExprSyntax, elements: [ExprSyntax]) -> SchemaSite? {
        guard elements.count == 3, let symbol = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text else { return nil }
        let logical = symbol == "&&" || symbol == "||"
        guard logical || Self.scalarIntegerOperators.contains(symbol), let function = enclosingFunction(node),
              function.parent?.parent?.parent?.is(SourceFileSyntax.self) == true,
              function.attributes.isEmpty, function.genericParameterClause == nil, function.signature.effectSpecifiers == nil,
              let body = function.body, body.statements.count == 1, let item = body.statements.first?.item,
              item.id == node.id || item.as(ReturnStmtSyntax.self)?.expression?.id == node.id,
              let result = function.signature.returnClause?.type.trimmedDescription else { return nil }
        let type = result.hasPrefix("Swift.") ? String(result.dropFirst("Swift.".count)) : result
        guard type == (logical ? "Bool" : "Int") else { return nil }
        let parameters = function.signature.parameterClause.parameters
        func isParameter(_ operand: ExprSyntax) -> Bool {
            guard let name = operand.as(DeclReferenceExprSyntax.self)?.baseName.text else { return false }
            return parameters.contains {
                let spelling = $0.type.trimmedDescription
                return ($0.secondName ?? $0.firstName).text == name &&
                    !$0.type.is(AttributedTypeSyntax.self) &&
                    (spelling == type || spelling == "Swift.\(type)")
            }
        }
        let right = elements[2]
        guard isParameter(elements[0]),
              isParameter(right) || (logical ? right.is(BooleanLiteralExprSyntax.self) : integer(right) != nil) else { return nil }
        let position = range(node)
        if logical {
            return SchemaSite(start: position.lowerBound, end: position.upperBound, comparisonOperator: symbol,
                              integerParameter: nil, threshold: nil, integerResult: nil,
                              kind: .logical, pureLeft: true, pureRight: true,
                              leftText: elements[0].trimmedDescription, rightText: right.trimmedDescription,
                              operands: [SourceSpan(range(elements[0])), SourceSpan(range(right))])
        }
        return SchemaSite(start: position.lowerBound, end: position.upperBound, comparisonOperator: symbol,
                          integerParameter: nil, threshold: nil, integerResult: true, kind: .scalarInt)
    }

    private static let scalarIntegerOperators: Set<String> = ["+", "-", "*", "/", "%", "&+", "&-", "&*", "&", "|", "^", "<<", ">>"]

    private func returnSchema(for expression: ExprSyntax) -> SchemaSite? {
        if let comparison = comparisonSchema(for: expression, soleReturn: true) { return comparison }
        guard let node = expression.as(SequenceExprSyntax.self) else { return nil }
        return scalarSchema(for: node, elements: Array(node.elements))
    }

    private func safeOperand(_ node: ExprSyntax) -> Bool {
        if node.is(DeclReferenceExprSyntax.self) || node.is(IntegerLiteralExprSyntax.self) ||
            node.is(FloatLiteralExprSyntax.self) || node.is(BooleanLiteralExprSyntax.self) ||
            node.is(NilLiteralExprSyntax.self) {
            return true
        }
        if let member = node.as(MemberAccessExprSyntax.self), let base = member.base {
            return safeOperand(base)
        }
        return false
    }

    private func witness(for node: SequenceExprSyntax, left: ExprSyntax, value: Int64?, expected: Bool) -> String? {
        guard let value, let function = enclosingFunction(node),
              function.parent?.parent?.parent?.is(SourceFileSyntax.self) == true,
              function.genericParameterClause == nil, function.signature.effectSpecifiers == nil,
              function.attributes.isEmpty,
              ["Bool", "Swift.Bool"].contains(function.signature.returnClause?.type.trimmedDescription ?? ""),
              let body = function.body, body.statements.count == 1,
              function.signature.parameterClause.parameters.count == 1,
              let param = function.signature.parameterClause.parameters.first,
              ["Int", "Swift.Int"].contains(param.type.trimmedDescription),
              let name = left.as(DeclReferenceExprSyntax.self)?.baseName.text,
              (param.secondName ?? param.firstName).text == name,
              body.statements.first?.item.id == node.id ||
                body.statements.first?.item.as(ReturnStmtSyntax.self)?.expression?.id == node.id
        else { return nil }
        let label = param.firstName.text == "_" ? "" : "\(param.firstName.trimmedDescription): "
        return "\(expected ? "XCTAssertTrue" : "XCTAssertFalse")(\(function.name.trimmedDescription)(\(label)\(value)))"
    }

    override func visit(_ node: BooleanLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        let (site, reason) = expressionSchema(for: ExprSyntax(node))
        let isResult = isDirectResult(ExprSyntax(node))
        append(node.literal, rule: "boolean-literal", after: node.literal.text == "true" ? "false" : "true",
               schema: site ?? (isResult ? flagSite(range(node), context: Syntax(node)) : nil),
               schemaIneligibleReason: reason, targeted: isResult)
        return .visitChildren
    }

    override func visit(_ node: IntegerLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        let comparison = node.parent?.parent?.as(SequenceExprSyntax.self).flatMap { sequence in
            sequence.elements.last?.id == node.id ? comparisonSchema(for: ExprSyntax(sequence)) : nil
        }
        let site: SchemaSite?
        let reason: String?
        if let comparison {
            site = comparison
            reason = nil
        } else {
            let expr = expressionSchema(for: ExprSyntax(node))
            site = expr.schema
            reason = expr.reason
        }
        for new in ["0", "1"] {
            append(node, rule: "integer-literal", after: new, schema: site, schemaIneligibleReason: reason)
        }
        return .visitChildren
    }

    override func visit(_ node: FloatLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        let (site, reason) = expressionSchema(for: ExprSyntax(node))
        for new in ["0.0", "1.0"] {
            append(node, rule: "float-literal", after: new, schema: site, schemaIneligibleReason: reason)
        }
        return .visitChildren
    }

    private static let localizedStringCallNames: Set<String> = [
        "Text", "Label", "Button", "Toggle", "NavigationLink", "Section", "Picker",
        "TextField", "SecureField", "Link", "Menu", "DisclosureGroup", "LabeledContent",
        "LocalizedStringKey", "LocalizedStringResource"
    ]

    private static func isLocalizedStringSensitiveArgument(_ node: StringLiteralExprSyntax) -> Bool {
        guard let arg = node.parent?.as(LabeledExprSyntax.self),
              let argList = arg.parent?.as(LabeledExprListSyntax.self),
              let call = argList.parent?.as(FunctionCallExprSyntax.self) else {
            return false
        }
        let callee: String?
        if let ref = call.calledExpression.as(DeclReferenceExprSyntax.self) {
            callee = ref.baseName.text
        } else if let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
            callee = member.declName.baseName.text
        } else {
            callee = nil
        }
        guard let callee else { return false }
        return localizedStringCallNames.contains(callee)
    }

    override func visit(_ node: StringLiteralExprSyntax) -> SyntaxVisitorContinueKind {
        if node.segments.contains(where: { !$0.trimmedDescription.isEmpty }) {
            let isMessage = Self.isMessageStringArgument(node)
            let site: SchemaSite?
            let reason: String?
            if isMessage {
                site = nil
                reason = "static-string-risk"
            } else if Self.isLocalizedStringSensitiveArgument(node) {
                site = nil
                reason = "localized-string-risk"
            } else {
                let expr = expressionSchema(for: ExprSyntax(node))
                site = expr.schema
                reason = expr.reason
            }
            append(node, rule: "string-empty", after: "\"\"", schema: site, schemaIneligibleReason: reason,
                   isMessageString: isMessage)
        }
        return .visitChildren
    }

    private static let messageCallNames: Set<String> = [
        "print", "debugPrint", "dump", "NSLog", "os_log",
        "fatalError", "preconditionFailure", "assertionFailure"
    ]
    private static let messageCallModules: Set<String> = ["Swift", "Foundation", "os"]
    private static let assertionCallNames: Set<String> = ["assert", "precondition"]
    private static let loggerMethodNames: Set<String> = [
        "trace", "debug", "info", "notice", "warning", "error", "critical", "fault", "log"
    ]

    private static func isLoggerReceiver(_ base: ExprSyntax?) -> Bool {
        guard let base else { return false }
        let terminal: String?
        if let ref = base.as(DeclReferenceExprSyntax.self) {
            terminal = ref.baseName.text
        } else if let member = base.as(MemberAccessExprSyntax.self) {
            terminal = member.declName.baseName.text
        } else {
            terminal = nil
        }
        guard let name = terminal, !name.isEmpty else { return false }
        let lower = name.lowercased()
        if lower == "log" || lower == "logger" { return true }
        if name.hasSuffix("Log") || name.hasSuffix("Logger") { return true }
        if lower.hasSuffix("_log") || lower.hasSuffix("_logger") { return true }
        return false
    }

    private static func isMessageStringArgument(_ node: StringLiteralExprSyntax) -> Bool {
        // Structured logger metadata dictionary keys, e.g. logger.error("msg", metadata: ["error": ...])
        if let dictElement = node.parent?.as(DictionaryElementSyntax.self),
           dictElement.key.id == node.id,
           let dictList = dictElement.parent?.as(DictionaryElementListSyntax.self),
           let dictExpr = dictList.parent?.as(DictionaryExprSyntax.self),
           let arg = dictExpr.parent?.as(LabeledExprSyntax.self),
           arg.label?.text == "metadata",
           let argList = arg.parent?.as(LabeledExprListSyntax.self),
           let call = argList.parent?.as(FunctionCallExprSyntax.self),
           let member = call.calledExpression.as(MemberAccessExprSyntax.self),
           loggerMethodNames.contains(member.declName.baseName.text),
           isLoggerReceiver(member.base) {
            return true
        }
        // Structured logger subscript metadata keys, e.g. logger[metadataKey: "request_id"]
        if let arg = node.parent?.as(LabeledExprSyntax.self),
           arg.label?.text == "metadataKey",
           let argList = arg.parent?.as(LabeledExprListSyntax.self),
           let sub = argList.parent?.as(SubscriptCallExprSyntax.self),
           isLoggerReceiver(sub.calledExpression) {
            return true
        }
        guard let arg = node.parent?.as(LabeledExprSyntax.self),
              let argList = arg.parent?.as(LabeledExprListSyntax.self),
              let call = argList.parent?.as(FunctionCallExprSyntax.self) else {
            return false
        }
        let label = arg.label?.text
        if label == "file" || label == "line" || label == "fileID" || label == "filePath" {
            return false
        }
        if let ref = call.calledExpression.as(DeclReferenceExprSyntax.self) {
            let name = ref.baseName.text
            if messageCallNames.contains(name) { return true }
            if assertionCallNames.contains(name) {
                if label == "message" { return true }
                if let first = argList.first, first.id != arg.id { return true }
            }
            return false
        }
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self) {
            let method = member.declName.baseName.text
            let baseName = member.base?.trimmedDescription
            if messageCallNames.contains(method), let baseName, messageCallModules.contains(baseName) {
                return true
            }
            if assertionCallNames.contains(method), baseName == "Swift" {
                if label == "message" { return true }
                if let first = argList.first, first.id != arg.id { return true }
            }
            if loggerMethodNames.contains(method), isLoggerReceiver(member.base) {
                return true
            }
        }
        return false
    }

    override func visit(_ node: PrefixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        switch node.operator.text {
        case "!": append(node, rule: "remove-not", after: "(\(node.expression.trimmedDescription))",
                         schema: declaredNames.contains("!") ? choiceSite(range(node), context: Syntax(node)) :
                            conditionPrefixNotSchema(for: node) ?? flagSite(range(node), context: Syntax(node)),
                         targeted: true)
        case "-", "+": append(node.operator, rule: "unary-sign", after: node.operator.text == "-" ? "+" : "-")
        case "~": append(node, rule: "remove-bitwise-not", after: "(\(node.expression.trimmedDescription))")
        default: break
        }
        return .visitChildren
    }

    override func visit(_ node: ConditionElementSyntax) -> SyntaxVisitorContinueKind {
        if let expression = node.condition.as(ExprSyntax.self) {
            let condSchema = conditionSchema(for: expression)
            // `guard true` is the `guard-outcome` edit of the statement.
            for value in isOnlyGuardCondition(node) ? ["false"] : ["true", "false"] {
                append(expression, rule: "condition-constant", after: value,
                       schema: condSchema,
                       suggestion: TestGuidance.condition(expression.trimmedDescription, replacedWith: value))
            }
            let targeted = isPlainCondition(expression) && (leavesEarly(node) || isEmptyCheck(expression))
            append(expression, rule: "condition-negation", after: "!(\(expression.trimmedDescription))",
                   schema: condSchema ?? (targeted ? flagSite(range(expression), context: Syntax(expression)) : nil),
                   targeted: targeted)
        }
        return .visitChildren
    }

    override func visit(_ node: TernaryExprSyntax) -> SyntaxVisitorContinueKind {
        let site = ternarySchema(for: node, condition: node.condition,
                                 thenExpr: node.thenExpression, elseExpr: node.elseExpression)
        append(node, rule: "ternary-branch", after: "(\(node.thenExpression.trimmedDescription))",
               schema: site,
               suggestion: TestGuidance.ternaryBranch(condition: node.condition, originalAlternative: node.elseExpression, alwaysThen: true))
        append(node, rule: "ternary-branch", after: "(\(node.elseExpression.trimmedDescription))",
               schema: site,
               suggestion: TestGuidance.ternaryBranch(condition: node.condition, originalAlternative: node.thenExpression, alwaysThen: false))
        append(node, rule: "ternary-swap", after: "(\(node.condition.trimmedDescription) ? (\(node.elseExpression.trimmedDescription)) : (\(node.thenExpression.trimmedDescription)))",
               schema: site,
               suggestion: TestGuidance.ternary(condition: node.condition, then: node.thenExpression, otherwise: node.elseExpression))
        return .visitChildren
    }

    override func visit(_ node: UnresolvedTernaryExprSyntax) -> SyntaxVisitorContinueKind {
        if let seq = node.parent?.parent?.as(SequenceExprSyntax.self) {
            let expressions = Array(seq.elements)
            if expressions.count == 3, expressions[1].id == node.id {
                let site = ternarySchema(for: seq, condition: expressions[0],
                                         thenExpr: node.thenExpression, elseExpr: expressions[2])
                append(seq, rule: "ternary-branch", after: "(\(node.thenExpression.trimmedDescription))",
                       schema: site,
                       suggestion: TestGuidance.ternaryBranch(condition: expressions[0], originalAlternative: expressions[2], alwaysThen: true))
                append(seq, rule: "ternary-branch", after: "(\(expressions[2].trimmedDescription))",
                       schema: site,
                       suggestion: TestGuidance.ternaryBranch(condition: expressions[0], originalAlternative: node.thenExpression, alwaysThen: false))
                append(seq, rule: "ternary-swap", after: "(\(expressions[0].trimmedDescription) ? (\(expressions[2].trimmedDescription)) : (\(node.thenExpression.trimmedDescription)))",
                       schema: site,
                       suggestion: TestGuidance.ternary(condition: expressions[0], then: node.thenExpression, otherwise: expressions[2]))
            }
        }
        return .visitChildren
    }

    override func visit(_ node: OptionalChainingExprSyntax) -> SyntaxVisitorContinueKind {
        append(node.questionMark, rule: "optional-force", after: "!")
        return .visitChildren
    }

    override func visit(_ node: ForceUnwrapExprSyntax) -> SyntaxVisitorContinueKind {
        append(node, rule: "remove-force-unwrap", after: node.expression.trimmedDescription)
        return .visitChildren
    }

    override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
        let edits = ParityEdits.statement(node, continuationSites: &continuationSites)
        let site = edits.contains { $0.rule == "return-value" } ? node.item.as(ExprSyntax.self).flatMap {
            returnSchema(for: $0)
        } : nil
        queue(edits, in: node, returnSchema: site)
        return .visitChildren
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        queue(ParityEdits.binding(node), in: node)
        return .visitChildren
    }

    override func visit(_ node: MemberAccessExprSyntax) -> SyntaxVisitorContinueKind {
        queue(ParityEdits.member(node), in: node)
        if !memberExchange(node) {
            let name = node.declName.baseName
            for other in Self.methodAlternatives[name.text, default: []] {
                append(name, rule: "method-alternative", after: other)
            }
        }
        if node.declName.baseName.text == "isEmpty", isStandaloneEmptyCheck(node) {
            append(node, rule: "condition-negation", after: "!(\(node.trimmedDescription))",
                   schema: flagSite(range(node), context: Syntax(node)), targeted: true)
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind {
        queue(ParityEdits.call(node), in: node)
        extremeCall(node)
        sortedCall(node)
        return .visitChildren
    }

    override func visit(_ node: ArrayExprSyntax) -> SyntaxVisitorContinueKind {
        if node.elements.count > 0 {
            append(node, rule: "empty-array", after: "[]")
            if (2...8).contains(node.elements.count) {
                for index in node.elements.indices {
                    let contents = node.elements.indices.filter { $0 != index }
                        .map { node.elements[$0].expression.trimmedDescription }.joined(separator: ", ")
                    append(node, rule: "remove-array-element", after: "[\(contents)]")
                }
            }
        }
        return .visitChildren
    }

    override func visit(_ node: DictionaryExprSyntax) -> SyntaxVisitorContinueKind {
        if !node.content.is(TokenSyntax.self) { append(node, rule: "empty-dictionary", after: "[:]") }
        return .visitChildren
    }

    override func visit(_ node: ReturnStmtSyntax) -> SyntaxVisitorContinueKind {
        guard let expression = node.expression, let type = ParityEdits.returnType(at: Syntax(node)) else {
            return .visitChildren
        }
        let replacements = ParityEdits.returnValues(type, expression: expression)
        let site = replacements.isEmpty ? nil : returnSchema(for: expression)
        for replacement in replacements {
            if replacement == "nil" {
                append(expression, rule: "optional-empty", after: replacement,
                       schema: choiceSite(range(expression), context: Syntax(expression)),
                       targeted: true, formerRule: "return-value")
            } else {
                append(expression, rule: "return-value", after: replacement, schema: site)
            }
        }
        return .visitChildren
    }

    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
        if let keyword = node.elseKeyword, let body = node.elseBody {
            add(range(keyword).lowerBound..<range(body).upperBound, rule: "remove-else", after: "", context: Syntax(node))
        }
        return .visitChildren
    }

    override func visit(_ node: CodeBlockSyntax) -> SyntaxVisitorContinueKind {
        if let branch = node.parent?.as(IfExprSyntax.self), branch.body.id == node.id, leavesEarly(branch) {
            append(node, rule: "guard-outcome", after: "{}", schema: earlyExitSite(branch),
                   suggestion: TestGuidance.earlyExit(branch.conditions.trimmedDescription),
                   targeted: true, formerRule: "empty-block")
        } else if !node.statements.isEmpty,
           node.parent?.is(IfExprSyntax.self) == true || node.parent?.is(WhileStmtSyntax.self) == true ||
           node.parent?.is(ForStmtSyntax.self) == true || node.parent?.is(DeferStmtSyntax.self) == true ||
           node.parent?.as(FunctionDeclSyntax.self).map({ $0.signature.returnClause == nil }) == true {
            append(node, rule: "empty-block", after: "{}")
        }
        return .visitChildren
    }

    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
        let conditions = node.conditions.compactMap { $0.condition.as(ExprSyntax.self) }
        // A guard that binds a name cannot go on without the value.
        guard conditions.count == node.conditions.count, let first = conditions.first else { return .visitChildren }
        let text = map.text(range(node.conditions))
        let single = conditions.count == 1
        let context = Syntax(node.conditions)
        // Nothing can observe a guard that only stops the program.
        let stops = node.body.statements.last.map {
            ["fatalError", "preconditionFailure"].contains($0.item.as(FunctionCallExprSyntax.self)?.calledExpression.trimmedDescription ?? "")
        } ?? false
        let site = (single ? conditionSchema(for: first) : nil) ??
            switchedSite(.guardPass, range(node.conditions), operands: conditions.map { range($0) }, context: context)
        add(single ? range(first) : range(node.conditions), rule: "guard-outcome", after: "true", schema: site,
            suggestion: TestGuidance.guardFailure(text), targeted: !stops,
            formerRule: single ? "condition-constant" : nil, context: context)
        return .visitChildren
    }

    override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind {
        guard let error = caughtName(node), canThrow(from: Syntax(node)),
              node.body.statements.last?.item.is(ThrowStmtSyntax.self) != true else { return .visitChildren }
        let body = range(node.body)
        var site = switchedSite(.rethrow, body, operands: [(body.lowerBound + 1)..<body.upperBound], context: Syntax(node))
        site?.leftText = error
        append(node.body, rule: "catch-path", after: "{ throw \(error) }", schema: site,
               suggestion: TestGuidance.caughtError(), targeted: true)
        return .visitChildren
    }

    /// The name of the caught error, or `nil` when the pattern does not bind all of it.
    private func caughtName(_ node: CatchClauseSyntax) -> String? {
        guard let item = node.catchItems.first else { return "error" }
        guard node.catchItems.count == 1 else { return nil }
        guard let pattern = item.pattern else { return "error" }
        let words = pattern.trimmedDescription.split(whereSeparator: \.isWhitespace)
        guard words.count == 2 || (words.count > 3 && words[2] == "as"), words[0] == "let",
              words[1].allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" }), words[1] != "_" else { return nil }
        return String(words[1])
    }

    /// Whether `throw` with any error compiles here. A closure is left out unless it says so, because `throw` changes its type.
    private func canThrow(from node: Syntax) -> Bool {
        var cursor = node.parent
        while let current = cursor {
            let clause: ThrowsClauseSyntax?
            if let function = current.as(FunctionDeclSyntax.self) { clause = function.signature.effectSpecifiers?.throwsClause }
            else if let initializer = current.as(InitializerDeclSyntax.self) { clause = initializer.signature.effectSpecifiers?.throwsClause }
            else if let accessor = current.as(AccessorDeclSyntax.self) { clause = accessor.effectSpecifiers?.throwsClause }
            else if let closure = current.as(ClosureExprSyntax.self) { clause = closure.signature?.effectSpecifiers?.throwsClause }
            else if current.is(DeferStmtSyntax.self) || current.is(MemberBlockSyntax.self) || current.is(AccessorBlockSyntax.self) { clause = nil }
            else { cursor = current.parent; continue }
            return clause.map { $0.throwsSpecifier.text == "throws" && $0.type == nil } ?? false
        }
        return false
    }

    override func visit(_ node: BreakStmtSyntax) -> SyntaxVisitorContinueKind {
        if node.label == nil { append(node.breakKeyword, rule: "loop-control", after: "continue") }
        return .visitChildren
    }

    override func visit(_ node: ContinueStmtSyntax) -> SyntaxVisitorContinueKind {
        if node.label == nil {
            switch switchContinueEquivalence(for: node) {
            case .notEquivalent:
                append(node.continueKeyword, rule: "loop-control", after: "break")
            case .equivalentInLabeledLoop(let label):
                append(node.continueKeyword, rule: "loop-control", after: "break \(label)")
            case .equivalentInUnlabeledLoop:
                break
            }
        }
        return .visitChildren
    }

    private enum SwitchContinueEquivalence {
        case notEquivalent
        case equivalentInUnlabeledLoop
        case equivalentInLabeledLoop(String)
    }

    private func switchContinueEquivalence(for node: ContinueStmtSyntax) -> SwitchContinueEquivalence {
        var cursor: Syntax? = node.parent
        var enclosingSwitch: SwitchExprSyntax?
        while let current = cursor {
            if current.is(ForStmtSyntax.self) || current.is(WhileStmtSyntax.self) || current.is(RepeatStmtSyntax.self) {
                return .notEquivalent
            }
            if current.is(DeferStmtSyntax.self) || current.is(FunctionDeclSyntax.self) ||
               current.is(ClosureExprSyntax.self) || current.is(AccessorDeclSyntax.self) ||
               current.is(InitializerDeclSyntax.self) || current.is(DeinitializerDeclSyntax.self) ||
               current.is(SubscriptDeclSyntax.self) {
                return .notEquivalent
            }
            if let sw = current.as(SwitchExprSyntax.self) {
                enclosingSwitch = sw
                break
            }
            cursor = current.parent
        }
        guard let switchExpr = enclosingSwitch else { return .notEquivalent }

        var current = Syntax(switchExpr)
        while let parent = current.parent {
            if parent.is(ExpressionStmtSyntax.self) || parent.is(LabeledStmtSyntax.self) {
                current = parent
                continue
            }
            if let item = parent.as(CodeBlockItemSyntax.self),
               let list = item.parent?.as(CodeBlockItemListSyntax.self) {
                guard list.last?.id == item.id else { return .notEquivalent }
                current = Syntax(list)
                continue
            }
            if parent.is(CodeBlockSyntax.self) {
                guard let blockOwner = parent.parent else { return .notEquivalent }
                if blockOwner.is(ForStmtSyntax.self) || blockOwner.is(WhileStmtSyntax.self) || blockOwner.is(RepeatStmtSyntax.self) {
                    if let labeled = blockOwner.parent?.as(LabeledStmtSyntax.self) {
                        let name = labeled.label.trimmedDescription
                        return name.isEmpty ? .equivalentInUnlabeledLoop : .equivalentInLabeledLoop(name)
                    }
                    return .equivalentInUnlabeledLoop
                }
                if blockOwner.is(IfExprSyntax.self) || blockOwner.is(DoStmtSyntax.self) {
                    current = blockOwner
                    continue
                }
                if let catchClause = blockOwner.as(CatchClauseSyntax.self),
                   let catchList = catchClause.parent?.as(CatchClauseListSyntax.self),
                   let doStmt = catchList.parent?.as(DoStmtSyntax.self) {
                    current = Syntax(doStmt)
                    continue
                }
                return .notEquivalent
            }
            if parent.is(IfExprSyntax.self) {
                current = parent
                continue
            }
            if let switchCase = parent.as(SwitchCaseSyntax.self),
               switchCase.statements.id == current.id {
                current = parent
                continue
            }
            if parent.is(SwitchCaseListSyntax.self) || parent.is(SwitchExprSyntax.self) {
                current = parent
                continue
            }
            if let clause = parent.as(IfConfigClauseSyntax.self),
               let clauseList = clause.parent?.as(IfConfigClauseListSyntax.self),
               let ifConfig = clauseList.parent?.as(IfConfigDeclSyntax.self) {
                current = Syntax(ifConfig)
                continue
            }
            return .notEquivalent
        }
        return .notEquivalent
    }
}

// MARK: - Edits of the broad default profile

/// One binary operator of a folded expression, with byte ranges in the file. `node` and `left` start after a leading
/// `try`, `await`, or `unsafe`, which covers everything to its right and has to stay in front of any replacement.
private struct FoldedOperator {
    let symbol: String
    let node: Range<Int>
    let left: Range<Int>
    let right: Range<Int>
    let leftOperand: ExprSyntax
    let rightOperand: ExprSyntax
    let leftSymbol: String?
    let parentSymbol: String?
    let isLeftOfParent: Bool
    let isRoot: Bool
    /// The outermost enclosing expression that is joined only by `&&` and `||`.
    let logicalChain: Range<Int>
    /// The operands that one `&&` or `||` after the other joins, for the whole run this operator belongs to.
    let logicalTerms: [Range<Int>]
}

private final class FoldedOperatorCollector: SyntaxVisitor {
    let offset: Int
    var operators: [Int: FoldedOperator] = [:]
    private var terms: [SyntaxIdentifier: [Range<Int>]] = [:]

    init(offset: Int) {
        self.offset = offset
        super.init(viewMode: .sourceAccurate)
    }

    private static func symbol(_ node: some SyntaxProtocol) -> String? {
        node.as(InfixOperatorExprSyntax.self)?.operator.as(BinaryOperatorExprSyntax.self)?.operator.text
    }

    private static func start(_ expression: ExprSyntax) -> Int {
        if let wrapper = expression.as(TryExprSyntax.self) { return start(wrapper.expression) }
        if let wrapper = expression.as(AwaitExprSyntax.self) { return start(wrapper.expression) }
        if let wrapper = expression.as(UnsafeExprSyntax.self) { return start(wrapper.expression) }
        if let infix = expression.as(InfixOperatorExprSyntax.self) { return start(infix.leftOperand) }
        if let ternary = expression.as(TernaryExprSyntax.self) { return start(ternary.condition) }
        if let cast = expression.as(AsExprSyntax.self) { return start(cast.expression) }
        if let check = expression.as(IsExprSyntax.self) { return start(check.expression) }
        return expression.positionAfterSkippingLeadingTrivia.utf8Offset
    }

    private func logicalTerms(around node: InfixOperatorExprSyntax) -> [Range<Int>] {
        guard let symbol = Self.symbol(node), symbol == "&&" || symbol == "||" else { return [] }
        var top = node
        while let outer = top.parent?.as(InfixOperatorExprSyntax.self), outer.leftOperand.id == top.id,
              Self.symbol(outer) == symbol { top = outer }
        if let known = terms[top.id] { return known }
        var found: [Range<Int>] = []
        var next = ExprSyntax(top)
        while let infix = next.as(InfixOperatorExprSyntax.self), Self.symbol(infix) == symbol {
            found.append(range(infix.rightOperand))
            next = infix.leftOperand
        }
        found.append(range(next))
        terms[top.id] = found.reversed()
        return found.reversed()
    }

    private func range(_ node: some ExprSyntaxProtocol) -> Range<Int> {
        (Self.start(ExprSyntax(node)) + offset)..<(node.endPositionBeforeTrailingTrivia.utf8Offset + offset)
    }

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard let token = node.operator.as(BinaryOperatorExprSyntax.self)?.operator else { return .visitChildren }
        let parent = node.parent?.as(InfixOperatorExprSyntax.self)
        var chain = node
        while let outer = chain.parent?.as(InfixOperatorExprSyntax.self),
              let symbol = Self.symbol(outer), symbol == "&&" || symbol == "||" { chain = outer }
        operators[token.positionAfterSkippingLeadingTrivia.utf8Offset + offset] = FoldedOperator(
            symbol: token.text, node: range(node), left: range(node.leftOperand),
            right: (node.rightOperand.positionAfterSkippingLeadingTrivia.utf8Offset + offset)..<(node.rightOperand.endPositionBeforeTrailingTrivia.utf8Offset + offset),
            leftOperand: node.leftOperand, rightOperand: node.rightOperand,
            leftSymbol: Self.symbol(node.leftOperand), parentSymbol: parent.flatMap { Self.symbol($0) },
            isLeftOfParent: parent?.leftOperand.id == node.id,
            isRoot: node.parent == nil || node.parent?.parent == nil && parent == nil,
            logicalChain: range(chain), logicalTerms: logicalTerms(around: node))
        return .visitChildren
    }

    // Sequences in here are visited on their own.
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

private extension Catalogue {
    static let arithmeticExchanges: [String: SiteKind] = [
        "+": .additive, "-": .additive, "*": .multiplicative, "/": .multiplicative, "%": .remainder,
        "&+": .choice, "&-": .choice
    ]
    /// Attributes whose bodies are compiled into other modules, where the private runtime of a file is not visible.
    static let inliningAttributes: Set<String> = [
        "inlinable", "_alwaysEmitIntoClient", "_transparent", "backDeployed", "_backDeploy"
    ]
    static let longestAlternative = 4096
    /// The type checker solves an expression as a whole, and nested calls make a long `&&` or `||` chain much harder:
    /// 40 operands take seconds and 70 take gigabytes. A longer chain than this is written as one statement per operand.
    static let mostNestedTerms = 12

    func foldOperators(of node: SequenceExprSyntax, elements: [ExprSyntax]) -> [Int: FoldedOperator] {
        guard elements.contains(where: { $0.is(BinaryOperatorExprSyntax.self) }),
              let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description else { return [:] }
        let collector = FoldedOperatorCollector(offset: node.position.utf8Offset - folded.position.utf8Offset)
        collector.walk(folded)
        return collector.operators
    }

    // MARK: Sites

    /// Why a call of the per-file runtime cannot stand at this place.
    func switchingBlocker(_ node: Syntax) -> String? {
        var cursor: Syntax? = node
        while let current = cursor {
            if current.is(IfConfigDeclSyntax.self) { return "if-config" }
            if current.is(AttributeSyntax.self) { return "attribute" }
            if current.is(EnumCaseElementSyntax.self) { return "enum-raw-value" }
            if current.is(ExpressionPatternSyntax.self) { return "pattern" }
            if current.is(GenericArgumentClauseSyntax.self) { return "generic-arg" }
            if current.is(FunctionParameterSyntax.self) { return "default-argument" }
            if let attributes = current.asProtocol(WithAttributesSyntax.self)?.attributes,
               attributes.contains(where: { element in
                   element.as(AttributeSyntax.self).map { Self.inliningAttributes.contains($0.attributeName.trimmedDescription) } ?? false
               }) { return "inlinable" }
            cursor = current.parent
        }
        return nil
    }

    func switchedSite(_ kind: SiteKind, _ site: Range<Int>, symbol: String = "", operands: [Range<Int>] = [],
                      context: Syntax) -> SchemaSite? {
        guard switchingBlocker(context) == nil else { return nil }
        return SchemaSite(start: site.lowerBound, end: site.upperBound, comparisonOperator: symbol,
                          integerParameter: nil, threshold: nil, kind: kind,
                          operands: operands.map(SourceSpan.init))
    }

    func flagSite(_ site: Range<Int>, context: Syntax) -> SchemaSite? {
        switchedSite(.flag, site, operands: [site], context: context)
    }

    func choiceSite(_ site: Range<Int>, discards: Bool = false, context: Syntax) -> SchemaSite? {
        guard site.count <= Self.longestAlternative else { return nil }
        return switchedSite(.choice, site, symbol: discards ? "_ =" : "", operands: [site], context: context)
    }

    func comparisonSite(_ parts: FoldedOperator, context: Syntax) -> SchemaSite? {
        if Self.boundaries[parts.symbol] == nil {
            // A user-defined != need not be the inverse of ==.
            if !declaredNames.isDisjoint(with: ["==", "!="]) { return choiceSite(parts.node, context: context) }
            return flagSite(parts.node, context: context)
        }
        if !declaredNames.isDisjoint(with: ["<", "<=", ">", ">="]) { return choiceSite(parts.node, context: context) }
        // Tuples have the operators but not the protocol.
        if let tuple = parts.leftOperand.as(TupleExprSyntax.self), tuple.elements.count > 1 {
            return choiceSite(parts.node, context: context)
        }
        return switchedSite(.ordering, parts.node, symbol: parts.symbol, operands: [parts.left, parts.right], context: context)
    }

    func arithmeticSite(_ parts: FoldedOperator, context: Syntax) -> SchemaSite? {
        guard let kind = Self.arithmeticExchanges[parts.symbol] else { return nil }
        if kind == .choice || declaredNames.contains(parts.symbol) ||
            Self.alternatives[parts.symbol]?.first.map(declaredNames.contains) == true {
            return choiceSite(parts.node, context: context)
        }
        return switchedSite(kind, parts.node, symbol: parts.symbol, operands: [parts.left, parts.right], context: context)
    }

    func shortCircuitSite(_ parts: FoldedOperator, context: Syntax) -> SchemaSite? {
        if !declaredNames.isDisjoint(with: ["&&", "||"]) { return choiceSite(parts.node, context: context) }
        guard var site = switchedSite(.shortCircuit, parts.node, symbol: parts.symbol,
                                      operands: [parts.left, parts.right], context: context) else { return nil }
        site.pureLeft = isPureBool(parts.leftOperand, context: context)
        site.pureRight = isPureBool(parts.rightOperand, context: context)
        site.leftText = map.text(parts.left)
        site.rightText = map.text(parts.right)
        site.leftHasEffects = site.pureLeft != true
        return site
    }

    /// Exchanging a token can regroup the operands: `a && b && c` becomes `a || (b && c)`. The replayed mutant has to be
    /// the one in the report, so these places switch the text of the whole chain.
    func logicalOperatorSite(_ parts: FoldedOperator, context: Syntax) -> SchemaSite? {
        let regroups = parts.symbol == "&&" ? parts.parentSymbol == "&&" && parts.isLeftOfParent : parts.leftSymbol == "||"
        return regroups ? choiceSite(parts.logicalChain, context: context) : shortCircuitSite(parts, context: context)
    }

    /// A run of operands joined by the same operator. The operands become statements of a closure, where `try`, `await`, and
    /// the names of an outer closure would not mean the same.
    func chainSite(_ parts: FoldedOperator, context: Syntax) -> SchemaSite? {
        guard let first = parts.logicalTerms.first, let last = parts.logicalTerms.last else { return nil }
        let run = first.lowerBound..<last.upperBound
        guard map.text(run).range(of: #"\b(try|await)\b|\$\d"#, options: .regularExpression) == nil else { return nil }
        return switchedSite(.chain, run, symbol: parts.symbol, operands: parts.logicalTerms, context: context)
    }

    func coalesceSite(_ parts: FoldedOperator, node: SequenceExprSyntax) -> SchemaSite? {
        let context = Syntax(node)
        let typeIsFixed = parts.isRoot && hasFixedType(node)
        // Two written expressions share one type, so they can stand for the source only where the context gives the type.
        if declaredNames.contains("??") { return typeIsFixed ? choiceSite(parts.node, context: context) : nil }
        guard var site = switchedSite(.coalesce, parts.node, symbol: "??", operands: [parts.left, parts.right],
                                      context: context) else { return nil }
        site.leftText = map.text(parts.left)
        site.rightText = map.text(parts.right)
        // Even an unqualified name can read a computed property. Only discard a known local or parameter by value.
        site.leftHasEffects = !isPureBool(parts.leftOperand, context: context)
        site.typeIsFixed = typeIsFixed ? true : nil
        return site
    }

    /// Whether the expression is a result or an initial value whose declaration names a concrete standard type.
    private func hasFixedType(_ node: SequenceExprSyntax) -> Bool {
        var current = Syntax(node)
        while let parent = current.parent, parent.is(TryExprSyntax.self) || parent.is(AwaitExprSyntax.self) || parent.is(UnsafeExprSyntax.self) {
            current = parent
        }
        var type: TypeSyntax?
        if let binding = current.parent?.parent?.as(PatternBindingSyntax.self), binding.initializer?.value.id == current.id {
            type = binding.typeAnnotation?.type
        } else if let expression = current.as(ExprSyntax.self), isDirectResult(expression) {
            type = ParityEdits.returnType(at: current)
        }
        while let optional = type?.as(OptionalTypeSyntax.self) { type = optional.wrappedType }
        guard let type, !["Array", "Set", "Dictionary"].contains(type.trimmedDescription) else { return false }
        if let array = type.as(ArrayTypeSyntax.self) { return isKnownNonOptionalReturnType(array.element) && !array.element.is(ArrayTypeSyntax.self) }
        return !type.is(DictionaryTypeSyntax.self) && isKnownNonOptionalReturnType(type)
    }

    /// `..<` and `...` have different types. Only places that use a range right away can take either.
    func rangeSite(_ parts: FoldedOperator, node: SequenceExprSyntax) -> SchemaSite? {
        guard parts.isRoot else { return nil }
        let context = Syntax(node)
        if let loop = node.parent?.as(ForStmtSyntax.self), loop.sequence.id == node.id {
            return switchedSite(.steps, parts.node, symbol: parts.symbol, operands: [parts.left, parts.right], context: context)
        }
        guard let argument = node.parent?.as(LabeledExprSyntax.self), argument.label == nil,
              let list = argument.parent?.as(LabeledExprListSyntax.self), list.count == 1, let owner = list.parent else { return nil }
        let user: ExprSyntax
        if let slice = owner.as(SubscriptCallExprSyntax.self), slice.trailingClosure == nil {
            user = ExprSyntax(slice)
        } else if let tuple = owner.as(TupleExprSyntax.self), let member = tuple.parent?.as(MemberAccessExprSyntax.self),
                  member.base?.id == tuple.id {
            user = calledExpression(of: member).map(ExprSyntax.init) ?? ExprSyntax(member)
        } else if let call = owner.as(FunctionCallExprSyntax.self), call.trailingClosure == nil,
                  let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text,
                  ["Array", "Set", "ContiguousArray"].contains(name) {
            user = ExprSyntax(call)
        } else { return nil }
        let root = postfixRoot(user)
        guard !isAssigned(root) else { return nil }
        return choiceSite(range(root), context: context)
    }

    func earlyExitSite(_ branch: IfExprSyntax) -> SchemaSite? {
        let conditions = range(branch.conditions)
        return switchedSite(.earlyExit, conditions, operands: [conditions], context: Syntax(branch.conditions))
    }

    // MARK: Places

    func isPureBool(_ expression: ExprSyntax, context: Syntax) -> Bool {
        if expression.is(BooleanLiteralExprSyntax.self) { return true }
        if let prefix = expression.as(PrefixOperatorExprSyntax.self), prefix.operator.text == "!", !declaredNames.contains("!") {
            return isPureBool(prefix.expression, context: context)
        }
        guard let name = expression.as(DeclReferenceExprSyntax.self)?.baseName.text else { return false }
        return isPureLocalOrParameter(name, before: context.position, in: enclosingFunction(context))
    }

    /// Whether the exchange certainly gives the same result: `x * 1` and `x / 1`, and `x + 0` and `x - 0` for an integer `x`.
    /// A floating-point `-0.0 + 0` is `0.0`, and `0 / x` stops the program for zero, so such edits stay in the list.
    func isNeutralOperand(_ symbol: String, left: ExprSyntax, right: ExprSyntax, in function: FunctionDeclSyntax?) -> Bool {
        guard declaredNames.isDisjoint(with: [symbol, Self.alternatives[symbol]?.first ?? symbol]) else { return false }
        switch symbol {
        case "+", "-": return integer(right) == 0 && function.map { isPureStandardIntegerOperand(left, in: $0) } == true
        case "&+", "&-": return integer(right) == 0
        case "*", "/":
            return integer(right) == 1 || right.is(FloatLiteralExprSyntax.self) && Double(right.trimmedDescription) == 1
        default: return false
        }
    }

    /// Whether the syntax shows that `+` joins strings or arrays, which have no `-`.
    func isConcatenated(_ operand: ExprSyntax) -> Bool {
        if operand.is(StringLiteralExprSyntax.self) || operand.is(ArrayExprSyntax.self) { return true }
        if let group = operand.as(TupleExprSyntax.self), group.elements.count == 1, let inner = group.elements.first?.expression {
            return isConcatenated(inner)
        }
        if let ternary = operand.as(TernaryExprSyntax.self) {
            return isConcatenated(ternary.thenExpression) || isConcatenated(ternary.elseExpression)
        }
        if let infix = operand.as(InfixOperatorExprSyntax.self),
           ["??", "+"].contains(infix.operator.trimmedDescription) {
            return isConcatenated(infix.rightOperand) || isConcatenated(infix.leftOperand)
        }
        if let sequence = operand.as(SequenceExprSyntax.self) {
            let parts = Array(sequence.elements)
            let branch = parts.compactMap { $0.as(UnresolvedTernaryExprSyntax.self)?.thenExpression }.first
            let joins = parts.contains { ["??", "+"].contains($0.as(BinaryOperatorExprSyntax.self)?.trimmedDescription ?? "") }
            return branch.map(isConcatenated) == true || (branch != nil || joins) && parts.last.map(isConcatenated) == true
        }
        if let name = operand.as(DeclReferenceExprSyntax.self)?.baseName.text { return joinedNames.contains(name) }
        if let member = operand.as(MemberAccessExprSyntax.self) {
            let name = member.declName.baseName.text
            if name == "description" || name == "debugDescription" { return true }
            return member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "self" && joinedNames.contains(name)
        }
        guard let call = operand.as(FunctionCallExprSyntax.self) else { return false }
        if let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text { return name == "String" || name == "Array" }
        if call.calledExpression.is(ArrayExprSyntax.self) { return true }
        let method = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        return ["joined", "uppercased", "lowercased", "map", "compactMap", "filter", "sorted"].contains(method ?? "")
    }

    func calledExpression(of member: MemberAccessExprSyntax) -> FunctionCallExprSyntax? {
        guard let call = member.parent?.as(FunctionCallExprSyntax.self), call.calledExpression.id == member.id else { return nil }
        return call
    }

    private static func base(of expression: ExprSyntax) -> ExprSyntax? {
        if let member = expression.as(MemberAccessExprSyntax.self) { return member.base }
        if let call = expression.as(FunctionCallExprSyntax.self) { return call.calledExpression }
        if let item = expression.as(SubscriptCallExprSyntax.self) { return item.calledExpression }
        if let forced = expression.as(ForceUnwrapExprSyntax.self) { return forced.expression }
        if let optional = expression.as(OptionalChainingExprSyntax.self) { return optional.expression }
        return nil
    }

    func isOptionalChain(_ expression: ExprSyntax) -> Bool {
        var cursor: ExprSyntax? = expression
        while let current = cursor {
            if current.is(OptionalChainingExprSyntax.self) { return true }
            cursor = Self.base(of: current)
        }
        return false
    }

    /// The expression that can be wrapped in parentheses without a change. An optional chain ends at a parenthesis, so all
    /// of it is taken.
    func postfixRoot(_ expression: ExprSyntax) -> ExprSyntax {
        guard isOptionalChain(expression) else { return expression }
        var root = expression
        while let parent = root.parent?.as(ExprSyntax.self), Self.base(of: parent)?.id == root.id { root = parent }
        return root
    }

    /// Whether the expression is written to, so that a value cannot take its place.
    func isAssigned(_ expression: ExprSyntax) -> Bool {
        var current = expression
        while let parent = current.parent?.as(ExprSyntax.self), Self.base(of: parent)?.id == current.id { current = parent }
        if current.parent?.is(InOutExprSyntax.self) == true { return true }
        guard let list = current.parent?.as(ExprListSyntax.self) else { return false }
        let elements = Array(list)
        guard elements.count > 1, elements[0].id == current.id else { return false }
        if elements[1].is(AssignmentExprSyntax.self) { return true }
        guard let symbol = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text else { return false }
        return symbol.hasSuffix("=") && Self.complements[symbol] == nil
    }

    /// Whether the value of an expression statement is certainly unused.
    func isDiscarded(_ expression: ExprSyntax) -> Bool {
        guard let item = expression.parent?.as(CodeBlockItemSyntax.self),
              let list = item.parent?.as(CodeBlockItemListSyntax.self) else { return false }
        return list.count > 1
    }

    func isDirectResult(_ expression: ExprSyntax) -> Bool {
        if expression.parent?.is(ReturnStmtSyntax.self) == true { return true }
        guard let list = expression.parent?.as(CodeBlockItemSyntax.self)?.parent?.as(CodeBlockItemListSyntax.self),
              list.count == 1 else { return false }
        if list.parent?.is(AccessorBlockSyntax.self) == true { return true }
        guard let owner = list.parent?.as(CodeBlockSyntax.self)?.parent else { return false }
        return owner.is(FunctionDeclSyntax.self) || owner.is(AccessorDeclSyntax.self)
    }

    func isEmptyCheck(_ expression: ExprSyntax) -> Bool {
        guard let member = expression.as(MemberAccessExprSyntax.self) else { return false }
        return member.declName.baseName.text == "isEmpty" && member.base != nil
    }

    /// An `isEmpty` that no other rule negates already.
    func isStandaloneEmptyCheck(_ node: MemberAccessExprSyntax) -> Bool {
        guard isEmptyCheck(ExprSyntax(node)), !isOptionalChain(ExprSyntax(node)), let parent = node.parent else { return false }
        if parent.is(ConditionElementSyntax.self) || parent.is(PrefixOperatorExprSyntax.self) { return false }
        if let outer = parent.as(ExprSyntax.self), Self.base(of: outer)?.id == node.id { return false }
        guard !isAssigned(ExprSyntax(node)) else { return false }
        if let list = parent.as(ExprListSyntax.self) {
            let elements = Array(list)
            guard let index = elements.firstIndex(where: { $0.id == node.id }) else { return false }
            for neighbor in [index - 1, index + 1] where elements.indices.contains(neighbor) {
                if let symbol = elements[neighbor].as(BinaryOperatorExprSyntax.self)?.operator.text,
                   Self.complements[symbol] != nil { return false }
            }
        }
        return true
    }

    /// A condition that neither a comparison, a logical operator, `!`, nor a literal rule changes.
    func isPlainCondition(_ expression: ExprSyntax) -> Bool {
        if expression.is(BooleanLiteralExprSyntax.self) { return false }
        if expression.as(PrefixOperatorExprSyntax.self)?.operator.text == "!" { return false }
        if let sequence = expression.as(SequenceExprSyntax.self) {
            return !sequence.elements.contains {
                guard let symbol = $0.as(BinaryOperatorExprSyntax.self)?.operator.text else { return false }
                return Self.complements[symbol] != nil || symbol == "&&" || symbol == "||"
            }
        }
        return true
    }

    func isOnlyGuardCondition(_ node: ConditionElementSyntax) -> Bool {
        guard let list = node.parent?.as(ConditionElementListSyntax.self) else { return false }
        return list.count == 1 && list.parent?.is(GuardStmtSyntax.self) == true
    }

    func leavesEarly(_ node: ConditionElementSyntax) -> Bool {
        guard let owner = node.parent?.parent else { return false }
        return owner.is(GuardStmtSyntax.self) || owner.as(IfExprSyntax.self).map(leavesEarly) == true
    }

    /// `if bad { return }` with statements after it. Without them, an empty body would end the same way.
    func leavesEarly(_ node: IfExprSyntax) -> Bool {
        guard node.elseBody == nil, let last = node.body.statements.last?.item,
              last.is(ReturnStmtSyntax.self) || last.is(ThrowStmtSyntax.self) || last.is(BreakStmtSyntax.self) ||
                last.is(ContinueStmtSyntax.self) else { return false }
        let statement = node.parent?.is(ExpressionStmtSyntax.self) == true ? node.parent?.parent : node.parent
        guard let item = statement?.as(CodeBlockItemSyntax.self),
              let list = item.parent?.as(CodeBlockItemListSyntax.self) else { return false }
        return list.last?.id != item.id
    }

    // MARK: Calls

    /// `min(a, b)` and `Swift.max(a, b)`.
    func extremeCall(_ call: FunctionCallExprSyntax) {
        guard let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName,
              let other = ["min": "max", "max": "min"][name.text], call.arguments.count >= 2 else { return }
        append(name, rule: "extreme-swap", after: other, schema: extremeSite(call, name: name.text, isQualified: false),
               suggestion: "Choose arguments that differ. Assert the exact result.", targeted: true)
    }

    private func extremeSite(_ call: FunctionCallExprSyntax, name: String, isQualified: Bool) -> SchemaSite? {
        let arguments = Array(call.arguments)
        let isStandard = call.trailingClosure == nil && (2...3).contains(arguments.count) &&
            arguments.allSatisfy { $0.label == nil } && (isQualified || declaredNames.isDisjoint(with: ["min", "max"]))
        guard isStandard else { return choiceSite(range(call), context: Syntax(call)) }
        return switchedSite(.extreme, range(call), symbol: name, operands: arguments.map { range($0.expression) }, context: Syntax(call))
    }

    /// `sorted()`, `sorted(by: f)`, `sorted { ... }`, and the same with `sort`.
    func sortedCall(_ call: FunctionCallExprSyntax) {
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.base != nil,
              ["sorted", "sort"].contains(member.declName.baseName.text),
              call.additionalTrailingClosures.isEmpty else { return }
        let order: ExprSyntax?
        if let closure = call.trailingClosure {
            guard call.arguments.isEmpty else { return }
            order = ExprSyntax(closure)
        } else if let argument = call.arguments.first {
            guard call.arguments.count == 1, argument.label?.text == "by", !argument.expression.is(KeyPathExprSyntax.self) else { return }
            order = argument.expression
        } else {
            guard call.leftParen != nil else { return }
            order = nil
        }
        let reversed: String
        switch order?.trimmedDescription {
        case nil, "<": reversed = ">"
        case ">": reversed = "<"
        case let text?:
            // A reference to a function does not show whether it throws. The `try` in front of the call allows it to.
            let isClosure = order?.is(ClosureExprSyntax.self) == true
            let marker = isCoveredByTry(call) && (!isClosure || order.map(mentionsErrors) == true) ? "try " : ""
            // Reading the order can run code: a call, a getter, or the capture list of a closure. It runs once, before the sort.
            if let closure = order?.as(ClosureExprSyntax.self), let captures = closure.signature?.capture {
                reversed = "{ \(map.text(range(captures))) in \(marker)(\(withoutCaptures(closure)))($1, $0) }"
            } else if let order, isClosure || isFunctionOrParameter(order) || containsBareClosure(order) {
                reversed = "{ \(marker)(\(text))($1, $0) }"
            } else {
                reversed = "[\(text)].map { order in { \(marker)order($1, $0) } }[0]"
            }
        }
        let name = member.declName.baseName
        let root = postfixRoot(ExprSyntax(call))
        add(range(name).lowerBound..<range(call).upperBound, rule: "sort-order", after: "\(name.text)(by: \(reversed))",
            schema: choiceSite(range(root), discards: isDiscarded(root), context: Syntax(call)),
            suggestion: "Use at least two elements that are out of order. Assert the exact order.",
            targeted: true, context: Syntax(call))
    }

    private func mentionsErrors(_ expression: ExprSyntax) -> Bool {
        expression.tokens(viewMode: .sourceAccurate).contains {
            [.keyword(.try), .keyword(.throw), .keyword(.throws)].contains($0.tokenKind)
        }
    }

    /// The text of the closure without its capture list.
    private func withoutCaptures(_ closure: ClosureExprSyntax) -> String {
        guard let signature = closure.signature, let captures = signature.capture else { return map.text(range(closure)) }
        let isNeeded = !signature.attributes.isEmpty || signature.parameterClause != nil ||
            signature.effectSpecifiers != nil || signature.returnClause != nil
        let whole = range(closure)
        let removed = isNeeded ? range(captures) : range(signature)
        return map.text(whole.lowerBound..<removed.lowerBound) + map.text(removed.upperBound..<whole.upperBound)
    }

    /// Whether the expression is the bare name of a function or parameter around it. Reading one has no effects, and one that
    /// must not escape cannot be stored.
    private func isFunctionOrParameter(_ expression: ExprSyntax) -> Bool {
        guard let name = expression.as(DeclReferenceExprSyntax.self)?.baseName.text else { return false }
        func declares(_ clause: FunctionParameterClauseSyntax) -> Bool {
            clause.parameters.contains { ($0.secondName ?? $0.firstName).text == name }
        }
        var current = expression.parent
        while let node = current {
            let isFound = if let function = node.as(FunctionDeclSyntax.self) { declares(function.signature.parameterClause) }
                else if let initializer = node.as(InitializerDeclSyntax.self) { declares(initializer.signature.parameterClause) }
                else if let list = node.as(SubscriptDeclSyntax.self) { declares(list.parameterClause) }
                else if let clause = node.as(ClosureExprSyntax.self)?.signature?.parameterClause {
                    switch clause {
                    case .simpleInput(let names): names.contains { $0.name.text == name }
                    case .parameterClause(let list): list.parameters.contains { ($0.secondName ?? $0.firstName).text == name }
                    }
                } else if let items = node.as(CodeBlockItemListSyntax.self) {
                    items.contains { $0.item.as(FunctionDeclSyntax.self)?.name.text == name }
                } else if let members = node.as(MemberBlockItemListSyntax.self) {
                    members.contains { $0.decl.as(FunctionDeclSyntax.self)?.name.text == name }
                } else { false }
            if isFound { return true }
            current = node.parent
        }
        return false
    }

    /// Whether a closure outside of a call is part of the expression. It gets its type only from the place it is used in.
    private func containsBareClosure(_ expression: ExprSyntax) -> Bool {
        let finder = BareClosureFinder(viewMode: .sourceAccurate)
        finder.walk(expression)
        return finder.found
    }

    /// Whether a `try` before the expression also marks what is inside it.
    private func isCoveredByTry(_ expression: some ExprSyntaxProtocol) -> Bool {
        var current = Syntax(expression)
        while let parent = current.parent, !parent.is(ClosureExprSyntax.self), !parent.is(CodeBlockItemSyntax.self),
              !parent.is(MemberBlockItemSyntax.self) {
            if parent.is(TryExprSyntax.self) { return true }
            // In `try a + b`, the `try` is part of the first operand only until the operators are folded.
            if let operands = parent.as(ExprListSyntax.self), operands.contains(where: { $0.position < current.position && $0.is(TryExprSyntax.self) }) {
                return true
            }
            current = parent
        }
        return false
    }

    /// Exchanges `min`/`max`, the ends of a sequence, and the quantifiers. Returns whether a rule took the member.
    func memberExchange(_ node: MemberAccessExprSyntax) -> Bool {
        guard let base = node.base else { return false }
        let name = node.declName.baseName
        let call = calledExpression(of: node)
        let arguments = call.map { Array($0.arguments) } ?? []
        let closure = call?.trailingClosure
        let root = postfixRoot(call.map(ExprSyntax.init) ?? ExprSyntax(node))
        func site() -> SchemaSite? {
            choiceSite(range(root), discards: isDiscarded(root), context: Syntax(node))
        }
        switch name.text {
        case "min", "max":
            guard let call else { return false }
            let other = name.text == "min" ? "max" : "min"
            let isFree = base.as(DeclReferenceExprSyntax.self)?.baseName.text == "Swift"
            append(name, rule: "extreme-swap", after: other, schema: isFree ? extremeSite(call, name: name.text, isQualified: true) : site(),
                   suggestion: "Use at least two different values. Assert the exact result.",
                   targeted: true, formerRule: "method-alternative")
        case "first", "last":
            guard !isAssigned(root) else { return false }
            append(name, rule: "sequence-end", after: name.text == "first" ? "last" : "first", schema: site(),
                   suggestion: "Use a sequence whose first and last matching elements differ. Assert the exact element.",
                   targeted: true, formerRule: "method-alternative")
        case "prefix", "suffix", "dropFirst", "dropLast":
            guard call != nil, closure == nil, arguments.count <= 1, arguments.allSatisfy({ $0.label == nil }) else { return false }
            let other = ["prefix": "suffix", "suffix": "prefix", "dropFirst": "dropLast", "dropLast": "dropFirst"][name.text]!
            append(name, rule: "sequence-end", after: other, schema: site(),
                   suggestion: "Use different elements at both ends of the sequence. Assert the exact elements.",
                   targeted: true, formerRule: "method-alternative")
        case "removeFirst", "removeLast":
            guard call != nil, closure == nil, arguments.count <= 1, arguments.allSatisfy({ $0.label == nil }) else { return false }
            append(name, rule: "sequence-end", after: name.text == "removeFirst" ? "removeLast" : "removeFirst", schema: site(),
                   suggestion: "Use different elements at both ends of the collection. Assert the elements that remain.", targeted: true)
        case "allSatisfy", "contains":
            guard let call else { return false }
            let isAll = name.text == "allSatisfy"
            let hint = TestGuidance.alternative(node, replacing: "contains")
            if closure != nil, arguments.isEmpty {
                append(name, rule: "quantifier-swap", after: isAll ? "contains" : "allSatisfy", schema: site(), suggestion: hint,
                       targeted: true, formerRule: isAll ? "method-alternative" : nil)
            } else if arguments.count == 1, closure == nil, let argument = arguments.first,
                      argument.label?.text == (isAll ? nil : "where") {
                add(range(name).lowerBound..<range(argument.expression).lowerBound, rule: "quantifier-swap",
                    after: isAll ? "contains(where: " : "allSatisfy(", schema: site(), suggestion: hint,
                    targeted: true, context: Syntax(call))
            } else { return false }
        default: return false
        }
        return true
    }
}

/// Everything that can take the place of a global function in a call: functions, but also variables and parameters.
private final class DeclaredNames: SyntaxVisitor {
    var names: Set<String> = []

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { insert(node.name) }
    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind { insert(node.identifier) }
    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind { insert(node.secondName ?? node.firstName) }
    override func visit(_ node: ClosureParameterSyntax) -> SyntaxVisitorContinueKind { insert(node.secondName ?? node.firstName) }
    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind { insert(node.name) }
    override func visit(_ node: EnumCaseElementSyntax) -> SyntaxVisitorContinueKind { insert(node.name) }

    private func insert(_ token: TokenSyntax) -> SyntaxVisitorContinueKind {
        names.insert(token.text.trimmingCharacters(in: ["`"]))
        return .visitChildren
    }
}

private final class BareClosureFinder: SyntaxVisitor {
    var found = false
    override func visit(_ node: FunctionCallExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: SubscriptCallExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { found = true; return .skipChildren }
}

/// Finds the names that are strings or arrays wherever the file declares them.
private final class JoinedNameCollector: SyntaxVisitor {
    private var joined: Set<String> = []
    private var others: Set<String> = []
    var names: Set<String> { joined.subtracting(others) }

    private func record(_ name: String, _ isJoined: Bool) {
        if isJoined { joined.insert(name) } else { others.insert(name) }
    }

    private static func isJoined(_ type: TypeSyntax) -> Bool {
        type.is(ArrayTypeSyntax.self) || ["String", "Substring", "Swift.String"].contains(type.trimmedDescription)
    }

    override func visit(_ node: PatternBindingSyntax) -> SyntaxVisitorContinueKind {
        guard let name = node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text else { return .visitChildren }
        if let type = node.typeAnnotation?.type {
            record(name, Self.isJoined(type))
        } else {
            let value = node.initializer?.value
            record(name, value?.is(StringLiteralExprSyntax.self) == true || value?.is(ArrayExprSyntax.self) == true)
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionParameterSyntax) -> SyntaxVisitorContinueKind {
        record((node.secondName ?? node.firstName).text, Self.isJoined(node.type))
        return .visitChildren
    }

    override func visit(_ node: ClosureShorthandParameterSyntax) -> SyntaxVisitorContinueKind {
        record(node.name.text, false)
        return .visitChildren
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        if node.parent?.is(PatternBindingSyntax.self) != true { record(node.identifier.text, false) }
        return .visitChildren
    }
}

private final class ClosureSafetyChecker: SyntaxVisitor {
    var safe = true

    override func visit(_ node: TryExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
    override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
    override func visit(_ node: InOutExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
    override func visit(_ node: SuperExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
    override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { safe = false; return .skipChildren }
}

private final class ImpureBindingChecker: SyntaxVisitor {
    let name: String
    var foundImpure = false

    init(name: String) {
        self.name = name
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        for binding in node.bindings {
            if binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name,
               node.bindingSpecifier.text != "let" || binding.accessorBlock != nil {
                foundImpure = true
                return .skipChildren
            }
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

private final class FoldedComparisonMatcher: SyntaxVisitor {
    let offset: Int
    let operatorRange: Range<Int>
    let rightRange: Range<Int>
    var matched = false

    init(offset: Int, operatorRange: Range<Int>, rightRange: Range<Int>) {
        self.offset = offset
        self.operatorRange = operatorRange
        self.rightRange = rightRange
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard !matched else { return .skipChildren }
        if let op = node.operator.as(BinaryOperatorExprSyntax.self) {
            let opStart = op.operator.positionAfterSkippingLeadingTrivia.utf8Offset + offset
            let opEnd = op.operator.endPositionBeforeTrailingTrivia.utf8Offset + offset
            if opStart..<opEnd == operatorRange {
                let rhsStart = node.rightOperand.positionAfterSkippingLeadingTrivia.utf8Offset + offset
                let rhsEnd = node.rightOperand.endPositionBeforeTrailingTrivia.utf8Offset + offset
                if rhsStart..<rhsEnd == rightRange {
                    matched = true
                    return .skipChildren
                }
            }
        }
        return .visitChildren
    }
}

private final class FoldedComparisonExpressionFinder: SyntaxVisitor {
    let offset: Int
    let operatorRange: Range<Int>
    var leftText: String?
    var rightText: String?
    var exprRange: Range<Int>?

    init(offset: Int, operatorRange: Range<Int>) {
        self.offset = offset
        self.operatorRange = operatorRange
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
        guard leftText == nil else { return .skipChildren }
        if let op = node.operator.as(BinaryOperatorExprSyntax.self) {
            let opStart = op.operator.positionAfterSkippingLeadingTrivia.utf8Offset + offset
            let opEnd = op.operator.endPositionBeforeTrailingTrivia.utf8Offset + offset
            if opStart..<opEnd == operatorRange {
                leftText = node.leftOperand.trimmedDescription
                rightText = node.rightOperand.trimmedDescription
                let start = node.leftOperand.positionAfterSkippingLeadingTrivia.utf8Offset + offset
                let end = node.rightOperand.endPositionBeforeTrailingTrivia.utf8Offset + offset
                exprRange = start..<max(start, end)
                return .skipChildren
            }
        }
        return .visitChildren
    }
}

private final class StandardIntegerShadowChecker: SyntaxVisitor {
    let names: Set<String>
    var shadowed = false

    init(names: Set<String>) {
        self.names = names
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: TypeAliasDeclSyntax) -> SyntaxVisitorContinueKind {
        if names.contains(node.name.text) { shadowed = true; return .skipChildren }
        return .visitChildren
    }
    override func visit(_ node: StructDeclSyntax) -> SyntaxVisitorContinueKind {
        if names.contains(node.name.text) { shadowed = true; return .skipChildren }
        return .visitChildren
    }
    override func visit(_ node: ClassDeclSyntax) -> SyntaxVisitorContinueKind {
        if names.contains(node.name.text) { shadowed = true; return .skipChildren }
        return .visitChildren
    }
    override func visit(_ node: EnumDeclSyntax) -> SyntaxVisitorContinueKind {
        if names.contains(node.name.text) { shadowed = true; return .skipChildren }
        return .visitChildren
    }
    override func visit(_ node: ActorDeclSyntax) -> SyntaxVisitorContinueKind {
        if names.contains(node.name.text) { shadowed = true; return .skipChildren }
        return .visitChildren
    }
}

private final class NestedNameShadowChecker: SyntaxVisitor {
    let name: String
    let topLevelIDs: Set<SyntaxIdentifier>
    var shadowed = false

    init(name: String, topLevelStatements: CodeBlockItemListSyntax) {
        self.name = name
        self.topLevelIDs = Set(topLevelStatements.map(\.item.id))
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: VariableDeclSyntax) -> SyntaxVisitorContinueKind {
        if !topLevelIDs.contains(node.id) {
            for binding in node.bindings {
                if binding.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name {
                    shadowed = true
                    return .skipChildren
                }
            }
        }
        return .visitChildren
    }

    override func visit(_ node: OptionalBindingConditionSyntax) -> SyntaxVisitorContinueKind {
        if node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name {
            shadowed = true
            return .skipChildren
        }
        return .visitChildren
    }

    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind {
        if node.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name {
            shadowed = true
            return .skipChildren
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}

private final class BindingPositionCollector: SyntaxVisitor {
    let name: String
    var positions: [AbsolutePosition] = []

    init(name: String) {
        self.name = name
        super.init(viewMode: .sourceAccurate)
    }

    override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
        if node.identifier.text == name {
            positions.append(node.position)
        }
        return .visitChildren
    }

    override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
}
