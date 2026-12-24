import Foundation

public enum TMTVersion {
    public static let current = "0.10.0"
}

public enum SiblingSkipMode: String, Codable, Hashable, Sendable {
    case off
    case expression
    case statement
}

public struct TMTError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public let report: Report?
    public init(_ description: String, report: Report? = nil) {
        self.description = description
        self.report = report
    }
}

/// The build configuration used to decide which `#if` clauses the compiler really sees.
/// A `nil` property is unknown: conditions that depend on it are never treated as inactive.
public struct ConditionalCompilationEnvironment: Equatable, Sendable {
    /// Platform name as written in `os(...)`, for example `macOS` or `Linux`.
    public var os: String?
    /// Architecture name as written in `arch(...)`, for example `arm64`.
    public var arch: String?
    public var compilerVersion: [Int]?

    public init(os: String?, arch: String?, compilerVersion: [Int]?) {
        self.os = os
        self.arch = arch
        self.compilerVersion = compilerVersion
    }

    /// The platform and compiler this tool was built with.
    public static let host = ConditionalCompilationEnvironment(os: hostOS, arch: hostArch, compilerVersion: hostCompilerVersion)

    /// An unknown build environment where every `#if` condition stays active.
    public static let unknown = ConditionalCompilationEnvironment(os: nil, arch: nil, compilerVersion: nil)

    /// Reads the output of `swift --version`. Whatever the output does not mention stays `nil` (unknown).
    init(swiftVersionOutput output: String) {
        self = .unknown
        if let match = output.range(of: #"Swift version [0-9]+(\.[0-9]+)*"#, options: .regularExpression) {
            let numbers = output[match].dropFirst("Swift version ".count).split(separator: ".").map { Int($0) }
            compilerVersion = numbers.contains(nil) ? nil : numbers.compactMap { $0 }
        }
        if let match = output.range(of: #"(?m)^Target: \S+"#, options: .regularExpression) {
            let triple = output[match].dropFirst("Target: ".count).split(separator: "-").map(String.init)
            arch = triple.first.flatMap(Self.archName(inTriple:))
            os = triple.count >= 3 ? Self.osName(inTriple: triple[2], abi: triple.count > 3 ? triple[3] : "") : nil
        }
    }

    /// Platform selected by an `xcodebuild -destination` value, or `nil` when it does not name one.
    static func os(forXcodeDestination destination: String) -> String? {
        var platform: String?
        var variant: String?
        for field in destination.split(separator: ",") {
            let pair = field.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard pair.count == 2 else { continue }
            if pair[0] == "platform" || pair[0] == "generic/platform" { platform = pair[1] }
            if pair[0] == "variant" { variant = pair[1] }
        }
        guard var name = platform else { return nil }
        if name.hasSuffix(" Simulator") { name.removeLast(" Simulator".count) }
        guard ["macOS", "iOS", "tvOS", "watchOS", "visionOS"].contains(name) else { return nil }
        guard name == "macOS", let variant else { return name }
        // Mac Catalyst and iPad apps on a Mac are compiled for iOS.
        return variant.contains("Catalyst") || variant.hasPrefix("Designed for") ? "iOS" : nil
    }

    private static func archName(inTriple name: String) -> String? {
        switch name {
        case "arm64", "aarch64": return "arm64"
        case "x86_64", "amd64": return "x86_64"
        case "i386", "i486", "i586", "i686": return "i386"
        case "arm", "armv6", "armv7", "armv7a": return "arm"
        case "powerpc64le", "s390x", "riscv64", "wasm32": return name
        default: return nil
        }
    }

    private static func osName(inTriple name: String, abi: String) -> String? {
        if abi == "macabi" { return "iOS" }
        if name.hasPrefix("linux") { return abi.hasPrefix("android") ? "Android" : "Linux" }
        let names = [("macos", "macOS"), ("ios", "iOS"), ("tvos", "tvOS"), ("watchos", "watchOS"), ("xros", "visionOS"),
                     ("windows", "Windows"), ("freebsd", "FreeBSD"), ("openbsd", "OpenBSD"), ("wasi", "WASI")]
        return names.first { name.hasPrefix($0.0) }?.1
    }

    private static var hostOS: String? {
        #if os(macOS)
        return "macOS"
        #elseif os(Linux)
        return "Linux"
        #elseif os(Windows)
        return "Windows"
        #else
        return nil
        #endif
    }

    private static var hostArch: String? {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return nil
        #endif
    }

    private static var hostCompilerVersion: [Int]? {
        // A newer compiler than this list knows is unknown rather than misreported.
        #if compiler(>=6.6)
        return nil
        #elseif compiler(>=6.5)
        return [6, 5]
        #elseif compiler(>=6.4)
        return [6, 4]
        #elseif compiler(>=6.3)
        return [6, 3]
        #elseif compiler(>=6.2)
        return [6, 2]
        #elseif compiler(>=6.1)
        return [6, 1]
        #else
        return [6, 0]
        #endif
    }
}

struct SourceMap {
    let bytes: [UInt8]
    let starts: [Int]

    init(_ source: String) {
        let bytes = Array(source.utf8)
        self.bytes = bytes
        starts = [0] + bytes.indices.compactMap { bytes[$0] == 10 ? $0 + 1 : nil }
    }

    func location(_ offset: Int) -> (line: Int, byte: Int, utf16: Int) {
        var lo = 0
        var hi = starts.count
        while hi - lo > 1 {
            let mid = (lo + hi) / 2
            if starts[mid] <= offset { lo = mid } else { hi = mid }
        }
        return (lo + 1, offset - starts[lo] + 1,
                String(decoding: bytes[starts[lo]..<offset], as: UTF8.self).utf16.count + 1)
    }

    func line(_ number: Int) -> String {
        let lower = starts[number - 1]
        let upper = number < starts.count ? starts[number] - 1 : bytes.count
        return String(decoding: bytes[lower..<upper], as: UTF8.self)
    }

    func text(_ range: Range<Int>) -> String {
        String(decoding: bytes[range], as: UTF8.self)
    }
}

func fingerprint(_ pieces: [String]) -> String {
    var a: UInt64 = 0xcbf29ce484222325
    var b: UInt64 = 0x84222325cbf29ce4
    for piece in pieces {
        for byte in "\(piece.utf8.count):".utf8 {
            a = (a ^ UInt64(byte)) &* 0x100000001b3
            b = (b ^ UInt64(byte)) &* 0x9e3779b185ebca87
        }
        for byte in piece.utf8 {
            a = (a ^ UInt64(byte)) &* 0x100000001b3
            b = (b ^ UInt64(byte)) &* 0x9e3779b185ebca87
        }
    }
    return String(format: "%016llx%016llx", a, b)
}

public struct Candidate: Codable, Hashable, Sendable {
    public let id: String
    public let file: String
    public let line: Int
    public let column: Int
    public let utf16Column: Int
    public let endLine: Int
    public let endUTF16Column: Int
    public let rule: String
    public let before: String
    public let after: String
    public let suggestion: String?
    public let suppression: String?
    public let expression: String?
    public let likelyEquivalent: String?
    let start: Int
    let end: Int
    let schema: SchemaSite?
    public let schemaIneligibleReason: String?
    var isMessageString: Bool = false
    var suppressionLine: Int? = nil
    var legacyID: String? = nil
    /// The name an earlier version gave to the same edit. Selectors, baselines, and reports written with it still apply.
    var formerRule: String? = nil
    /// Whether the edit belongs to the default `targeted` profile. The other edits need `--full`.
    var isTargeted: Bool = true
    var statementStart: Int? = nil
    var statementEnd: Int? = nil

    private enum CodingKeys: String, CodingKey {
        case id, file, line, column, utf16Column, endLine, endUTF16Column, rule, before, after, suggestion, suppression, expression, likelyEquivalent, start, end, schema, schemaIneligibleReason
    }

    init(id: String, file: String, line: Int, column: Int, utf16Column: Int,
         endLine: Int, endUTF16Column: Int, rule: String, before: String, after: String,
         suggestion: String?, suppression: String?, expression: String?,
         likelyEquivalent: String?, start: Int, end: Int, schema: SchemaSite?,
         schemaIneligibleReason: String? = nil,
         isMessageString: Bool = false, suppressionLine: Int? = nil, legacyID: String? = nil,
         formerRule: String? = nil, isTargeted: Bool = true,
         statementStart: Int? = nil, statementEnd: Int? = nil) {
        self.id = id
        self.file = file
        self.line = line
        self.column = column
        self.utf16Column = utf16Column
        self.endLine = endLine
        self.endUTF16Column = endUTF16Column
        self.rule = rule
        self.before = before
        self.after = after
        self.suggestion = suggestion
        self.suppression = suppression
        self.expression = expression
        self.likelyEquivalent = likelyEquivalent
        self.start = start
        self.end = end
        self.schema = schema
        self.schemaIneligibleReason = schemaIneligibleReason
        self.isMessageString = isMessageString
        self.suppressionLine = suppressionLine
        self.legacyID = legacyID
        self.formerRule = formerRule
        self.isTargeted = isTargeted
        self.statementStart = statementStart
        self.statementEnd = statementEnd
    }

    public static func == (lhs: Candidate, rhs: Candidate) -> Bool {
        lhs.id == rhs.id && lhs.file == rhs.file && lhs.line == rhs.line && lhs.column == rhs.column &&
        lhs.utf16Column == rhs.utf16Column && lhs.endLine == rhs.endLine && lhs.endUTF16Column == rhs.endUTF16Column &&
        lhs.rule == rhs.rule && lhs.before == rhs.before && lhs.after == rhs.after &&
        lhs.suggestion == rhs.suggestion && lhs.suppression == rhs.suppression &&
        lhs.expression == rhs.expression && lhs.likelyEquivalent == rhs.likelyEquivalent &&
        lhs.start == rhs.start && lhs.end == rhs.end && lhs.schema == rhs.schema &&
        lhs.schemaIneligibleReason == rhs.schemaIneligibleReason
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(id)
        hasher.combine(file)
        hasher.combine(line)
        hasher.combine(column)
        hasher.combine(utf16Column)
        hasher.combine(endLine)
        hasher.combine(endUTF16Column)
        hasher.combine(rule)
        hasher.combine(before)
        hasher.combine(after)
        hasher.combine(suggestion)
        hasher.combine(suppression)
        hasher.combine(expression)
        hasher.combine(likelyEquivalent)
        hasher.combine(start)
        hasher.combine(end)
        hasher.combine(schema)
        hasher.combine(schemaIneligibleReason)
    }

    public func applying(to source: String) throws -> String {
        try replacing(in: source, range: start..<end, expected: before, with: after)
    }

    /// Whether a rule name given by the user means this edit, including the name used before a rule was split.
    func belongs(toRule name: String) -> Bool { rule == name || formerRule == name }

    /// The IDs that select this edit: its own, and the one it had under its former rule name.
    var selectableIDs: [String] {
        guard formerRule != nil, let legacyID else { return [id] }
        return [id, legacyID]
    }

    public func ignoreComment(reason: String? = nil) -> String? {
        guard Self.isSafeSelectorAfter(after) else { return nil }
        let rawNote = (reason ?? likelyEquivalent ?? "equivalent")
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        let suffix = rawNote.isEmpty ? "" : " \(rawNote)"
        return "// tmt:ignore[\(rule)@\(column):\(after)]\(suffix)"
    }

    private static func isSafeSelectorAfter(_ text: String) -> Bool {
        guard !text.isEmpty, !text.contains(where: \.isNewline) else { return false }
        var bracketDepth = 0
        var parenDepth = 0
        var braceDepth = 0
        for ch in text {
            switch ch {
            case "[": bracketDepth += 1
            case "]":
                bracketDepth -= 1
                if bracketDepth < 0 { return false }
            case "(": parenDepth += 1
            case ")":
                parenDepth -= 1
                if parenDepth < 0 { return false }
            case "{": braceDepth += 1
            case "}":
                braceDepth -= 1
                if braceDepth < 0 { return false }
            case ",":
                if bracketDepth == 0 && parenDepth == 0 && braceDepth == 0 { return false }
            default: break
            }
        }
        return bracketDepth == 0 && parenDepth == 0 && braceDepth == 0
    }

    func changingSuppression(_ reason: String?, line: Int? = nil) -> Candidate {
        Candidate(id: id, file: file, line: self.line, column: column, utf16Column: utf16Column,
                  endLine: endLine, endUTF16Column: endUTF16Column, rule: rule, before: before,
                  after: after, suggestion: suggestion, suppression: reason, expression: expression,
                  likelyEquivalent: likelyEquivalent, start: start, end: end,
                  schema: schema, schemaIneligibleReason: schemaIneligibleReason,
                  isMessageString: isMessageString, suppressionLine: line, legacyID: legacyID,
                  formerRule: formerRule, isTargeted: isTargeted,
                  statementStart: statementStart, statementEnd: statementEnd)
    }
}

enum SiteKind: String, Codable, Hashable, Sendable {
    case comparison
    case logical
    case booleanCondition
    case scalarInt
    case ternary
    case nilCoalescing
    case expression

    // Switched sites. They take each operand by value or as an autoclosure exactly once, so they can contain other sites,
    // `try`, `await`, and closures, and they need no known type. See `SwitchedSite`.
    case ordering
    case additive
    case multiplicative
    case remainder
    case shortCircuit
    case coalesce
    case extreme
    case flag
    case choice
    case guardPass
    case earlyExit
    case rethrow
    case steps
    case chain

    var isSwitched: Bool {
        switch self {
        case .comparison, .logical, .booleanCondition, .scalarInt, .ternary, .nilCoalescing, .expression: false
        default: true
        }
    }

    /// Order of sites with the same range, outermost first.
    var nestingRank: Int {
        switch self {
        case .earlyExit: 0
        case .guardPass: 1
        case .choice, .chain: 2
        case .comparison, .logical, .booleanCondition, .scalarInt, .ternary, .nilCoalescing: 3
        case .flag: 5
        case .expression: 6
        default: 4
        }
    }
}

/// Byte offsets of one operand of a site.
struct SourceSpan: Codable, Hashable, Sendable {
    let start: Int
    let end: Int

    init(_ range: Range<Int>) {
        start = range.lowerBound
        end = range.upperBound
    }

    var range: Range<Int> { start..<end }
}

struct SchemaSite: Codable, Hashable, Sendable {
    let start: Int
    let end: Int
    let comparisonOperator: String
    let integerParameter: String?
    let threshold: String?
    var rightOperand: String? = nil
    var integerResult: Bool? = nil
    var kind: SiteKind? = nil
    var pureLeft: Bool? = nil
    var pureRight: Bool? = nil
    var conditionText: String? = nil
    var leftText: String? = nil
    var rightText: String? = nil
    var staticIntComparison: Bool? = nil
    /// Where the operands are, so that sites inside them can be instrumented too.
    var operands: [SourceSpan]? = nil
    /// Whether evaluating the left operand can have an effect, so that dropping it must not evaluate it.
    var leftHasEffects: Bool? = nil
    /// Whether the context gives the expression its type, so that an edit cannot change it.
    var typeIsFixed: Bool? = nil

    var resolvedKind: SiteKind {
        if let kind { return kind }
        if integerResult == true { return .scalarInt }
        if comparisonOperator == "&&" || comparisonOperator == "||" { return .logical }
        if comparisonOperator == "!" || comparisonOperator == "bool" { return .booleanCondition }
        return .comparison
    }
}

func replacing(in source: String, range: Range<Int>, expected: String, with replacement: String) throws -> String {
    let bytes = Array(source.utf8)
    guard range.lowerBound >= 0, range.upperBound <= bytes.count,
          bytes[range].elementsEqual(expected.utf8) else {
        throw TMTError("The edit does not match the source snapshot")
    }
    var result = bytes
    result.replaceSubrange(range, with: replacement.utf8)
    guard let text = String(bytes: result, encoding: .utf8) else { throw TMTError("Edit split a UTF-8 scalar") }
    return text
}

public enum Verdict: String, Codable, Sendable {
    case killed
    case inputGap = "input-gap"
    case assertionGap = "assertion-gap"
    case survivor = "source-survivor"
    case unreached
    case nonViable = "non-viable"
    case suppressed
    case timeout
    case unstable
    case buildError = "build-error"
    case error
    case auditDisagreement = "audit-disagreement"

    public var incomplete: Bool {
        switch self {
        case .timeout, .unstable, .buildError, .error, .auditDisagreement: true
        default: false
        }
    }

    public var gap: Bool {
        switch self {
        case .inputGap, .assertionGap, .survivor: true
        default: false
        }
    }

    /// Edits that no test distinguished: gaps, plus unreached edits, which only `--fail-on-unreached` gates.
    /// Reports, baselines, and survivor replay cover all of them.
    public var undetected: Bool { gap || self == .unreached }

    var distinguishing: Bool { self == .killed || self == .nonViable }
}

public struct Finding: Codable, Sendable {
    public let candidate: Candidate
    public let status: Verdict
    public let evidence: String
    public let detail: String?
    public let failedTests: [String]
    public let reachedTests: [String]?
    public let routeReason: String?
    public let reusedFrom: String?

    /// A suppression by a baseline file keeps the original verdict at the start of `detail`.
    var isBaselinedGap: Bool {
        guard status == .suppressed, evidence == "baseline", let detail,
              let original = Verdict(rawValue: String(detail.prefix { $0 != ":" })) else { return false }
        return original.gap
    }

    init(_ candidate: Candidate, _ status: Verdict, _ evidence: String,
         _ detail: String? = nil, failedTests: [String] = [], reachedTests: [String]? = nil,
         routeReason: String? = nil, reusedFrom: String? = nil) {
        self.candidate = candidate
        self.status = status
        self.evidence = evidence
        self.detail = detail
        self.failedTests = failedTests
        self.reachedTests = reachedTests
        self.routeReason = routeReason
        self.reusedFrom = reusedFrom
    }
}

public struct RunStats: Codable, Sendable {
    public internal(set) var builds = 0
    public internal(set) var mutationReplays = 0
    public internal(set) var directReplays = 0
    public internal(set) var narrowedReplays: Int?
    public internal(set) var sourceRuns = 0
    public internal(set) var resumed = 0
    public internal(set) var timing: [String: PhaseTiming]?
    public internal(set) var sourceRoutes: [String: Int]?
    public internal(set) var schemaIneligibleReasons: [String: Int]?
    public internal(set) var siblingSkipped: Int?
    public internal(set) var reusedEdits: Int?
    public internal(set) var buildCache: String?
    public internal(set) var buildCacheDetail: String?
    public internal(set) var staleReplayIDs: [String]?
    public internal(set) var emptyScopeReason: String?
    public internal(set) var warnings: [String]?
    public internal(set) var interrupted: Bool?
    public internal(set) var unevaluated: Int?
    public internal(set) var killGraceExited = 0
    public internal(set) var killGraceEscalations = 0
    public internal(set) var afterAbnormalExitRuns: Int?
    public internal(set) var afterFailedTrialRuns: Int?
    public internal(set) var baselineFailure: String?
    public internal(set) var baselineSkippedReason: String?

    public init() {}

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        builds = try c.decodeIfPresent(Int.self, forKey: .builds) ?? 0
        mutationReplays = try c.decodeIfPresent(Int.self, forKey: .mutationReplays) ?? 0
        directReplays = try c.decodeIfPresent(Int.self, forKey: .directReplays) ?? 0
        narrowedReplays = try c.decodeIfPresent(Int.self, forKey: .narrowedReplays)
        sourceRuns = try c.decodeIfPresent(Int.self, forKey: .sourceRuns) ?? 0
        resumed = try c.decodeIfPresent(Int.self, forKey: .resumed) ?? 0
        timing = try c.decodeIfPresent([String: PhaseTiming].self, forKey: .timing)
        sourceRoutes = try c.decodeIfPresent([String: Int].self, forKey: .sourceRoutes)
        schemaIneligibleReasons = try c.decodeIfPresent([String: Int].self, forKey: .schemaIneligibleReasons)
        siblingSkipped = try c.decodeIfPresent(Int.self, forKey: .siblingSkipped)
        reusedEdits = try c.decodeIfPresent(Int.self, forKey: .reusedEdits)
        buildCache = try c.decodeIfPresent(String.self, forKey: .buildCache)
        buildCacheDetail = try c.decodeIfPresent(String.self, forKey: .buildCacheDetail)
        staleReplayIDs = try c.decodeIfPresent([String].self, forKey: .staleReplayIDs)
        emptyScopeReason = try c.decodeIfPresent(String.self, forKey: .emptyScopeReason)
        warnings = try c.decodeIfPresent([String].self, forKey: .warnings)
        interrupted = try c.decodeIfPresent(Bool.self, forKey: .interrupted)
        unevaluated = try c.decodeIfPresent(Int.self, forKey: .unevaluated)
        killGraceExited = try c.decodeIfPresent(Int.self, forKey: .killGraceExited) ?? 0
        killGraceEscalations = try c.decodeIfPresent(Int.self, forKey: .killGraceEscalations) ?? 0
        afterAbnormalExitRuns = try c.decodeIfPresent(Int.self, forKey: .afterAbnormalExitRuns)
        afterFailedTrialRuns = try c.decodeIfPresent(Int.self, forKey: .afterFailedTrialRuns)
        baselineFailure = try c.decodeIfPresent(String.self, forKey: .baselineFailure)
        baselineSkippedReason = try c.decodeIfPresent(String.self, forKey: .baselineSkippedReason)
    }
}

public struct ReplayCandidateSummary: Equatable, Sendable {
    public let id: String
    public let file: String?
    public let line: Int?
    public let rule: String?
    public let before: String?
    public let after: String?

    public init(id: String, file: String? = nil, line: Int? = nil, rule: String? = nil, before: String? = nil, after: String? = nil) {
        self.id = id
        self.file = file
        self.line = line
        self.rule = rule
        self.before = before
        self.after = after
    }

    public var briefDescription: String {
        if let file, let line, let rule, let before, let after {
            return "\(file):\(line) \(rule) \(before) → \(after) [\(id)]"
        }
        return id
    }
}

public struct ReportCapabilities: Codable, Equatable, Sendable {
    public let toolVersion: String
    public let runner: String
    public let profile: String?
    public let sharedSchema: Bool
    public let operandRecording: Bool
    public let thresholdSynthesis: Bool
    public let reachability: String
    public let audit: Bool
    public let auditIgnores: Bool
    public let timeoutAsKilled: Bool?

    public init(toolVersion: String = TMTVersion.current,
                runner: String,
                profile: String? = nil,
                sharedSchema: Bool,
                operandRecording: Bool,
                thresholdSynthesis: Bool,
                reachability: String,
                audit: Bool,
                auditIgnores: Bool,
                timeoutAsKilled: Bool? = nil) {
        self.toolVersion = toolVersion
        self.runner = runner
        self.profile = profile
        self.sharedSchema = sharedSchema
        self.operandRecording = operandRecording
        self.thresholdSynthesis = thresholdSynthesis
        self.reachability = reachability
        self.audit = audit
        self.auditIgnores = auditIgnores
        self.timeoutAsKilled = timeoutAsKilled
    }
}

public struct Report: Codable, Sendable {
    public let schema: Int
    public let evaluation: String
    public let capabilities: ReportCapabilities?
    public let candidates: Int
    public let counts: [String: Int]
    public let mutationScore: Double?
    public let minScore: Double?
    public let ignoreLikelyEquivalent: Bool?
    /// `nil` when no option or key chose, so that `minScore` may replace the default gate.
    public let failOnGaps: Bool?
    public let failOnUnreached: Bool
    public let stats: RunStats
    public let findings: [Finding]
    public let elapsedSeconds: Double

    init(findings: [Finding], stats: RunStats, elapsedSeconds: Double, minScore: Double? = nil,
         evaluation: String? = nil, ignoreLikelyEquivalent: Bool = false,
         failOnGaps: Bool? = nil, failOnUnreached: Bool = false,
         capabilities: ReportCapabilities? = nil) {
        self.init(schema: 1, declaredCandidates: findings.count, findings: findings, stats: stats,
                  elapsedSeconds: elapsedSeconds, minScore: minScore, evaluation: evaluation,
                  ignoreLikelyEquivalent: ignoreLikelyEquivalent, failOnGaps: failOnGaps,
                  failOnUnreached: failOnUnreached, capabilities: capabilities)
    }

    /// Every total is computed from `findings`, for new runs and for reports read back. Older reports counted unreached
    /// edits as gaps, so their stored totals would contradict the gate, and JSON would disagree with JSONL.
    private init(schema: Int, declaredCandidates: Int, findings: [Finding], stats: RunStats, elapsedSeconds: Double,
                 minScore: Double?, evaluation: String?, ignoreLikelyEquivalent: Bool, failOnGaps: Bool?,
                 failOnUnreached: Bool, capabilities: ReportCapabilities?) {
        self.schema = schema
        self.capabilities = capabilities
        candidates = declaredCandidates
        counts = Dictionary(grouping: findings, by: { $0.status.rawValue }).mapValues(\.count)
        mutationScore = Self.score(killed: findings.count { $0.status == .killed }, gaps: findings.count { $0.status.gap })
        self.minScore = minScore
        self.ignoreLikelyEquivalent = ignoreLikelyEquivalent ? true : nil
        self.failOnGaps = failOnGaps
        self.failOnUnreached = failOnUnreached
        self.stats = stats
        self.findings = findings
        self.elapsedSeconds = elapsedSeconds
        let incomplete = stats.interrupted == true || findings.contains { $0.status.incomplete } || Self.judgedNothing(findings)
        if stats.baselineFailure != nil, evaluation == nil {
            self.evaluation = "baseline-failed"
        } else if incomplete, evaluation == nil || evaluation == "complete" {
            self.evaluation = "incomplete"
        } else {
            self.evaluation = evaluation ?? "complete"
        }
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(schema: try c.decodeIfPresent(Int.self, forKey: .schema) ?? 1,
                  declaredCandidates: try c.decode(Int.self, forKey: .candidates),
                  findings: try c.decode([Finding].self, forKey: .findings),
                  stats: try c.decode(RunStats.self, forKey: .stats),
                  elapsedSeconds: try c.decode(Double.self, forKey: .elapsedSeconds),
                  minScore: try c.decodeIfPresent(Double.self, forKey: .minScore),
                  evaluation: try c.decodeIfPresent(String.self, forKey: .evaluation),
                  ignoreLikelyEquivalent: try c.decodeIfPresent(Bool.self, forKey: .ignoreLikelyEquivalent) ?? false,
                  failOnGaps: try c.decodeIfPresent(Bool.self, forKey: .failOnGaps),
                  failOnUnreached: try c.decodeIfPresent(Bool.self, forKey: .failOnUnreached) ?? false,
                  capabilities: try c.decodeIfPresent(ReportCapabilities.self, forKey: .capabilities))
    }

    /// Multiplies before dividing, so that a score such as 29 of 100 is exactly 29 and meets a threshold of 29.
    private static func score(killed: Int, gaps: Int) -> Double? {
        let judged = killed + gaps
        return judged > 0 ? Double(killed) * 100.0 / Double(judged) : nil
    }

    /// Some edit is not suppressed, but none was killed and none is a gap. That shows nothing about the tests and often
    /// means that the test filter or command is wrong. A gap that a baseline accepts still shows that the tests ran.
    private static func judgedNothing(_ findings: [Finding]) -> Bool {
        findings.contains { $0.status != .suppressed } &&
            !findings.contains { $0.status == .killed || $0.status.gap || $0.isBaselinedGap }
    }

    /// Whether the run is incomplete only because no edit was killed and none is a gap.
    var judgedNothing: Bool {
        exitCode == 3 && stats.interrupted != true && !findings.contains { $0.status.incomplete }
    }

    /// Unsuppressed gaps left after the run, whether or not they affect the exit code.
    public var remainingGaps: Int { findings.count { $0.status.gap } }

    public var likelyEquivalentGaps: Int {
        findings.count { finding in
            finding.status.gap && (finding.candidate.likelyEquivalent?.isEmpty == false)
        }
    }

    private func exemptFromGate(_ finding: Finding) -> Bool {
        ignoreLikelyEquivalent == true && finding.candidate.likelyEquivalent?.isEmpty == false
    }

    public var gatedMutationScore: Double? {
        Self.score(killed: findings.count { $0.status == .killed },
                   gaps: findings.count { $0.status.gap && !exemptFromGate($0) })
    }

    /// `minScore` replaces only the default gate, never an explicit choice.
    private var gatesGaps: Bool { failOnGaps ?? (minScore == nil) }

    /// The gates that fail. They are independent, and decide only when the run is complete.
    var failedGates: [String] {
        var failed: [String] = []
        if gatesGaps, findings.contains(where: { $0.status.gap && !exemptFromGate($0) }) { failed.append("remaining gaps") }
        if failOnUnreached, findings.contains(where: { $0.status == .unreached }) { failed.append("unreached edits") }
        if let minScore, let score = gatedMutationScore, score < minScore { failed.append("score below --min-score") }
        return failed
    }

    /// The options that make the gates accept the remaining gaps.
    var gapAcceptingOptions: [String] {
        guard exitCode == 0, remainingGaps > 0 else { return [] }
        var options: [String] = []
        if failOnGaps == false { options.append("--no-fail-on-gaps") }
        if let minScore, failOnGaps != true { options.append(String(format: "--min-score %.1f%%", minScore)) }
        let scoreNeedsExemption = if let minScore, let mutationScore { mutationScore < minScore } else { false }
        if gatesGaps || scoreNeedsExemption { options.append("--ignore-likely-equivalent") }
        return options
    }

    public var exitCode: Int32 {
        if evaluation == "baseline-failed" || stats.baselineFailure != nil { return 1 }
        if stats.interrupted == true || findings.contains(where: { $0.status.incomplete }) || Self.judgedNothing(findings) { return 3 }
        return failedGates.isEmpty ? 0 : 2
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(schema, forKey: .schema)
        try c.encode(evaluation, forKey: .evaluation)
        try c.encodeIfPresent(capabilities, forKey: .capabilities)
        try c.encode(candidates, forKey: .candidates)
        try c.encode(exitCode, forKey: .exitCode)
        try c.encode(counts, forKey: .counts)
        try c.encode(remainingGaps, forKey: .remainingGaps)
        try c.encodeIfPresent(mutationScore, forKey: .mutationScore)
        try c.encodeIfPresent(minScore, forKey: .minScore)
        try c.encodeIfPresent(ignoreLikelyEquivalent, forKey: .ignoreLikelyEquivalent)
        try c.encodeIfPresent(failOnGaps, forKey: .failOnGaps)
        if failOnUnreached { try c.encode(true, forKey: .failOnUnreached) }
        try c.encode(stats, forKey: .stats)
        try c.encode(findings, forKey: .findings)
        try c.encode(elapsedSeconds, forKey: .elapsedSeconds)
    }

    enum CodingKeys: String, CodingKey {
        case schema, evaluation, capabilities, candidates, exitCode, counts, remainingGaps, mutationScore, minScore, ignoreLikelyEquivalent, failOnGaps, failOnUnreached, stats, findings, elapsedSeconds
    }
}

public struct BaselineEntry: Codable, Equatable, Sendable {
    public let id: String
    public let file: String
    public let line: Int
    public let rule: String
    public let before: String
    public let after: String
    public let reason: String
    public let comparison: String?
    /// Non-encoded set of metadata field names present in the source baseline entry.
    /// `nil` indicates a legacy ID-only entry without structured metadata.
    var metadataFields: Set<String>? = nil

    private enum CodingKeys: String, CodingKey {
        case id, file, line, rule, before, after, reason, comparison
    }

    static func inferredMetadataFields(file: String, rule: String, before: String, after: String, comparison: String?) -> Set<String>? {
        var fields: Set<String> = []
        if !file.isEmpty { fields.insert("file") }
        if !rule.isEmpty { fields.insert("rule") }
        // A complete structured entry has both `file` and `rule`, in which case empty `before`/`after`
        // (e.g., deletion/insertion edits) are valid explicit values that must be verified.
        if !file.isEmpty && !rule.isEmpty {
            fields.insert("before")
            fields.insert("after")
        } else {
            if !before.isEmpty { fields.insert("before") }
            if !after.isEmpty { fields.insert("after") }
        }
        if comparison != nil { fields.insert("comparison") }
        return fields.isEmpty ? nil : fields
    }

    public init(id: String, file: String, line: Int, rule: String, before: String, after: String, reason: String = "", comparison: String? = nil) {
        self.id = id
        self.file = file
        self.line = line
        self.rule = rule
        self.before = before
        self.after = after
        self.reason = reason
        self.comparison = comparison
        self.metadataFields = Self.inferredMetadataFields(file: file, rule: rule, before: before, after: after, comparison: comparison)
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        file = try c.decode(String.self, forKey: .file)
        line = try c.decode(Int.self, forKey: .line)
        rule = try c.decode(String.self, forKey: .rule)
        before = try c.decode(String.self, forKey: .before)
        after = try c.decode(String.self, forKey: .after)
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        comparison = try c.decodeIfPresent(String.self, forKey: .comparison)
        metadataFields = Self.inferredMetadataFields(file: file, rule: rule, before: before, after: after, comparison: comparison)
    }

    init(id: String, file: String, line: Int, rule: String, before: String, after: String,
         reason: String = "", comparison: String? = nil, metadataFields: Set<String>?) {
        self.id = id
        self.file = file
        self.line = line
        self.rule = rule
        self.before = before
        self.after = after
        self.reason = reason
        self.comparison = comparison
        self.metadataFields = metadataFields
    }

    public static func == (lhs: BaselineEntry, rhs: BaselineEntry) -> Bool {
        lhs.id == rhs.id && lhs.file == rhs.file && lhs.line == rhs.line &&
        lhs.rule == rhs.rule && lhs.before == rhs.before && lhs.after == rhs.after &&
        lhs.reason == rhs.reason && lhs.comparison == rhs.comparison
    }
}

public struct BaselineDocument: Codable, Equatable, Sendable {
    public let schema: Int
    public let entries: [BaselineEntry]

    public init(schema: Int = 1, entries: [BaselineEntry]) {
        self.schema = schema
        self.entries = entries
    }
}
