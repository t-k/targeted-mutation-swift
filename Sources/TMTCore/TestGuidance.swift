internal import SwiftSyntax

enum TestGuidance {
    static func logical(_ symbol: String, left: ExprSyntax?, right: ExprSyntax?) -> String {
        if let left, let right,
           let not = left.as(PrefixOperatorExprSyntax.self), not.operator.text == "!",
           let empty = not.expression.as(MemberAccessExprSyntax.self), empty.declName.baseName.text == "isEmpty",
           let collection = empty.base?.trimmedDescription,
           let call = right.as(FunctionCallExprSyntax.self),
           let predicate = call.calledExpression.as(MemberAccessExprSyntax.self),
           predicate.declName.baseName.text == "allSatisfy", predicate.base?.trimmedDescription == collection {
            return "Use an empty `\(collection)`. The nonempty check is false and allSatisfy is true on an empty collection. Assert the original \(symbol == "&&" ? "false" : "true") outcome."
        }
        let operands = left.flatMap { lhs in right.map { rhs in "`\(lhs.trimmedDescription)` and `\(rhs.trimmedDescription)`" } }
        return "Choose an input for which exactly one of \(operands ?? "the two Boolean conditions") is true. Assert the observable outcome of the original \(symbol == "&&" ? "false" : "true") result."
    }

    static func ternary(condition: ExprSyntax, then: ExprSyntax, otherwise: ExprSyntax) -> String {
        "Choose an input where `\(condition.trimmedDescription)` is true and the branches differ. Assert the result of `\(then.trimmedDescription)`; the swapped expression selects `\(otherwise.trimmedDescription)`."
    }

    static func ternaryBranch(condition: ExprSyntax, originalAlternative: ExprSyntax, alwaysThen: Bool) -> String {
        "Choose an input where `\(condition.trimmedDescription)` is \(alwaysThen ? "false" : "true"). Assert the result of the original `\(originalAlternative.trimmedDescription)` branch."
    }

    static func condition(_ expression: String, replacedWith value: String) -> String {
        "Choose an input that makes `\(expression)` \(value == "true" ? "false" : "true"). Assert the original path's return value, error, or visible effect."
    }

    static func nilFallback(left: String, right: String) -> String {
        "Give `\(left)` a non-nil value different from `\(right)`. Assert that the original non-nil value is retained."
    }

    static func alternative(_ member: MemberAccessExprSyntax, replacing name: String) -> String? {
        guard member.declName.baseName.text == "allSatisfy", name == "contains", let collection = member.base else {
            return nil
        }
        return "Give `\(collection.trimmedDescription)` one element that satisfies the predicate and one that fails it. Assert the original false result."
    }

    static func earlyExit(_ condition: String) -> String {
        "Choose an input that makes `\(condition)` true. Assert the result or the missing side effect of leaving early."
    }

    static func guardFailure(_ condition: String) -> String {
        "Choose an input that makes `\(condition)` false. Assert the result, error, or missing side effect of the guard."
    }

    static func caughtError() -> String {
        "Make the `do` block throw. Assert the fallback that the `catch` block provides."
    }
}
