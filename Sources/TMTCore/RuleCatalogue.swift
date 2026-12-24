/// The rules with their group and profile, as `--list-rules` prints them.
public enum RuleCatalogue {
    public enum Profile: Sendable {
        /// Every edit of the rule is in the default profile.
        case targeted
        /// The default profile has the edits that usually show a real gap. `--full` adds the others.
        case partlyTargeted
        /// The rule needs `--full`.
        case full
    }

    public struct Rule: Sendable {
        public let name: String
        public let group: String
        public let profile: Profile
        public let summary: String
    }

    public static let all: [Rule] = [
        Rule(name: "comparison-boundary", group: "comparison", profile: .targeted, summary: "a < b -> a <= b"),
        Rule(name: "comparison-negation", group: "comparison", profile: .targeted, summary: "a < b -> a >= b, a == nil -> a != nil"),
        Rule(name: "integer-threshold", group: "comparison", profile: .targeted, summary: "age >= 18 -> age >= 17, age >= 19"),
        Rule(name: "comparison-margin", group: "comparison", profile: .targeted, summary: "i < n -> i < (n - 1), i < (n + 1)"),
        Rule(name: "logical-operator", group: "logical", profile: .targeted, summary: "a && b -> a || b"),
        Rule(name: "logical-operand", group: "logical", profile: .targeted, summary: "a && b -> a, b"),
        Rule(name: "remove-not", group: "logical", profile: .targeted, summary: "!a -> a"),
        Rule(name: "condition-negation", group: "logical", profile: .partlyTargeted,
             summary: "guard ready -> guard !ready, xs.isEmpty -> !xs.isEmpty; other conditions with --full"),
        Rule(name: "boolean-literal", group: "logical", profile: .partlyTargeted,
             summary: "return true -> return false; other literals with --full"),
        Rule(name: "arithmetic-operator", group: "arithmetic", profile: .partlyTargeted,
             summary: "a + b -> a - b, a * b -> a / b, a % b -> a / b; other exchanges with --full"),
        Rule(name: "extreme-swap", group: "order", profile: .targeted, summary: "min(a, b) -> max(a, b), xs.max() -> xs.min()"),
        Rule(name: "sort-order", group: "order", profile: .targeted, summary: "xs.sorted() -> xs.sorted(by: >)"),
        Rule(name: "quantifier-swap", group: "collection", profile: .targeted, summary: "xs.allSatisfy(f) -> xs.contains(where: f)"),
        Rule(name: "sequence-end", group: "collection", profile: .targeted, summary: "xs.first -> xs.last, xs.prefix(n) -> xs.suffix(n)"),
        Rule(name: "range-boundary", group: "collection", profile: .partlyTargeted,
             summary: "for i in 0..<n -> for i in 0...n, xs[a..<b] -> xs[a...b]; other ranges with --full"),
        Rule(name: "null-fallback", group: "optional", profile: .targeted, summary: "a ?? b -> b, a!"),
        Rule(name: "optional-empty", group: "optional", profile: .targeted, summary: "return x -> return nil"),
        Rule(name: "guard-outcome", group: "guard", profile: .partlyTargeted,
             summary: "guard ok else { return } -> guard true, if bad { return } -> if bad {}; guards that stop the program with --full"),
        Rule(name: "catch-path", group: "error", profile: .targeted, summary: "catch { return d } -> catch { throw error }"),

        Rule(name: "comparison-operator", group: "comparison", profile: .full, summary: "a < b -> a == b, a > b"),
        Rule(name: "comparison-constant", group: "comparison", profile: .full, summary: "a < b -> true, false"),
        Rule(name: "condition-constant", group: "logical", profile: .full, summary: "if ready -> if true, if false"),
        Rule(name: "boolean-value", group: "logical", profile: .full, summary: "let ok = a && b -> let ok = true"),
        Rule(name: "compound-assignment", group: "arithmetic", profile: .full, summary: "a += b -> a -= b, a = b"),
        Rule(name: "unary-sign", group: "arithmetic", profile: .full, summary: "-a -> +a"),
        Rule(name: "remove-bitwise-not", group: "arithmetic", profile: .full, summary: "~a -> a"),
        Rule(name: "nil-coalescing", group: "optional", profile: .full, summary: "a ?? b -> a"),
        Rule(name: "optional-force", group: "optional", profile: .full, summary: "a?.b -> a!.b"),
        Rule(name: "remove-force-unwrap", group: "optional", profile: .full, summary: "a! -> a"),
        Rule(name: "ternary-branch", group: "control-flow", profile: .full, summary: "c ? a : b -> a, b"),
        Rule(name: "ternary-swap", group: "control-flow", profile: .full, summary: "c ? a : b -> c ? b : a"),
        Rule(name: "integer-literal", group: "literal", profile: .full, summary: "5 -> 0, 1"),
        Rule(name: "float-literal", group: "literal", profile: .full, summary: "0.5 -> 0.0, 1.0"),
        Rule(name: "string-empty", group: "literal", profile: .full, summary: "\"ok\" -> \"\""),
        Rule(name: "empty-array", group: "literal", profile: .full, summary: "[a, b] -> []"),
        Rule(name: "remove-array-element", group: "literal", profile: .full, summary: "[a, b] -> [b]"),
        Rule(name: "empty-dictionary", group: "literal", profile: .full, summary: "[k: v] -> [:]"),
        Rule(name: "return-value", group: "control-flow", profile: .full, summary: "return n -> return 0"),
        Rule(name: "method-alternative", group: "collection", profile: .full, summary: "hasPrefix -> hasSuffix, floor -> ceil, filter -> map"),
        Rule(name: "remove-call", group: "control-flow", profile: .full, summary: "save(x) -> ()"),
        Rule(name: "empty-block", group: "control-flow", profile: .full, summary: "while c { f() } -> while c {}"),
        Rule(name: "remove-else", group: "control-flow", profile: .full, summary: "if c { a } else { b } -> if c { a }"),
        Rule(name: "loop-control", group: "control-flow", profile: .full, summary: "break -> continue"),
        Rule(name: "apple-continuation-resume-removal", group: "apple", profile: .full, summary: "Remove one continuation resume"),
        Rule(name: "apple-post-await-cancellation-guard-removal", group: "apple", profile: .full, summary: "Remove a cancellation guard after await"),
        Rule(name: "apple-required-decode-introduction", group: "apple", profile: .full, summary: "decodeIfPresent -> decode"),
        Rule(name: "apple-foreground-event-replacement", group: "apple", profile: .full, summary: "Exchange app foreground notifications"),
        Rule(name: "apple-task-id-removal", group: "apple", profile: .full, summary: ".task(id: x) -> .task"),
        Rule(name: "apple-accessibility-label-removal", group: "apple", profile: .full, summary: "Remove .accessibilityLabel"),
        Rule(name: "apple-hit-area-shape-removal", group: "apple", profile: .full, summary: "Remove .contentShape(Rectangle())"),
        Rule(name: "pr-revert", group: "diff", profile: .full, summary: "Put one changed hunk back; needs --since and --undo-changes")
    ]

    /// One line per rule. Each line starts with the rule name.
    public static var listing: String {
        let nameWidth = all.map(\.name.count).max() ?? 0
        let groupWidth = all.map(\.group.count).max() ?? 0
        return all.map { rule in
            let profile = switch rule.profile {
            case .targeted: "default"
            case .partlyTargeted: "default+"
            case .full: rule.name == "pr-revert" ? "diff" : "full"
            }
            return "\(pad(rule.name, nameWidth))  \(pad(profile, 8))  \(pad(rule.group, groupWidth))  \(rule.summary)"
        }.joined(separator: "\n")
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        text + String(repeating: " ", count: max(0, width - text.count))
    }
}
