internal import SwiftOperators
internal import SwiftSyntax

struct ParityEdit {
    let bytes: Range<Int>
    let rule: String
    let replacement: String
    let suggestion: String?

    init(bytes: Range<Int>, rule: String, replacement: String, suggestion: String? = nil) {
        self.bytes = bytes
        self.rule = rule
        self.replacement = replacement
        self.suggestion = suggestion
    }

    init(_ node: some SyntaxProtocol, _ rule: String, _ replacement: String, offset: Int = 0,
         suggestion: String? = nil) {
        let range = Self.range(node)
        self.init(bytes: (range.lowerBound + offset)..<(range.upperBound + offset), rule: rule, replacement: replacement, suggestion: suggestion)
    }

    static func range(_ node: some SyntaxProtocol) -> Range<Int> {
        node.positionAfterSkippingLeadingTrivia.utf8Offset..<node.endPositionBeforeTrailingTrivia.utf8Offset
    }
}

enum ParityEdits {
    private static let comparisons: Set<String> = ["<", "<=", ">", ">=", "==", "!="]
    private static let continuations: Set<String> = [
        "withCheckedContinuation", "withCheckedThrowingContinuation", "withUnsafeContinuation", "withUnsafeThrowingContinuation"
    ]

    static func sequence(_ node: SequenceExprSyntax, elements: [ExprSyntax]) -> [ParityEdit] {
        let isStatement = node.parent?.is(CodeBlockItemSyntax.self) == true
        let inferredBoolean = node.parent?.as(InitializerClauseSyntax.self)?.parent?
            .as(PatternBindingSyntax.self).map { $0.typeAnnotation == nil } == true
        if elements.count == 3 {
            // Simple ternaries and ordinary ?? edits already come from the original scanner.
            guard let op = elements[1].as(BinaryOperatorExprSyntax.self)?.operator.text else { return [] }
            if op == "??" {
                guard let call = peeled(elements[0]).as(FunctionCallExprSyntax.self),
                      call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text == "decodeIfPresent"
                else { return [] }
            }
            let standardComparison = comparisons.contains(op) && !isStatement
            let logicalInitializer = inferredBoolean && ["&&", "||", "===", "!=="].contains(op)
            if standardComparison || logicalInitializer,
               !elements[0].is(TryExprSyntax.self), !elements[0].is(AwaitExprSyntax.self) {
                let rule = standardComparison ? "comparison-constant" : "boolean-value"
                return ["true", "false"].map { ParityEdit(node, rule, $0,
                    suggestion: TestGuidance.condition(node.trimmedDescription, replacedWith: $0)) }
            }
            if op != "??" && !standardComparison && !logicalInitializer { return [] }
        }

        let relevant = elements.contains {
            $0.is(UnresolvedTernaryExprSyntax.self) ||
                $0.as(BinaryOperatorExprSyntax.self).map {
                    $0.operator.text == "??" || comparisons.contains($0.operator.text) ||
                        (inferredBoolean && ["&&", "||", "===", "!=="].contains($0.operator.text))
                } == true
        }
        guard relevant, let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description else { return [] }
        let offset = node.position.utf8Offset - folded.position.utf8Offset
        let collector = FoldedEdits(offset: offset, complex: elements.count > 3, isStatement: isStatement)
        collector.walk(folded)
        let root = peeled(folded)
        let logical = root.as(InfixOperatorExprSyntax.self)?.operator.as(BinaryOperatorExprSyntax.self)?.operator.text
        if inferredBoolean, let logical, ["&&", "||", "===", "!=="].contains(logical) {
            collector.edits += ["true", "false"].map { ParityEdit(root, "boolean-value", $0, offset: offset) }
        }
        return collector.edits
    }

    static func neutralValues(_ type: TypeSyntax) -> [String] {
        let name = type.as(IdentifierTypeSyntax.self)?.name.text ??
            type.as(MemberTypeSyntax.self).flatMap { $0.baseType.trimmedDescription == "Swift" ? $0.name.text : nil }
        switch name {
        case "Bool": return ["true", "false"]
        case "String": return ["\"\""]
        case "Int", "Int8", "Int16", "Int32", "Int64", "Int128", "Double", "Float", "Float16": return ["0", "1", "-1"]
        case "UInt", "UInt8", "UInt16", "UInt32", "UInt64", "UInt128": return ["0", "1"]
        case "Optional": return ["nil"]
        case "Array", "Set": return ["[]"]
        case "Dictionary": return ["[:]"]
        default:
            if type.is(OptionalTypeSyntax.self) || type.is(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return ["nil"] }
            if type.is(ArrayTypeSyntax.self) { return ["[]"] }
            if type.is(DictionaryTypeSyntax.self) { return ["[:]"] }
            return []
        }
    }

    static func returnType(at node: Syntax) -> TypeSyntax? {
        var cursor = node.parent
        while let owner = cursor {
            if let function = owner.as(FunctionDeclSyntax.self) { return function.signature.returnClause?.type }
            if let closure = owner.as(ClosureExprSyntax.self) {
                if let type = closure.signature?.returnClause?.type { return type }
                return closure.parent?.as(InitializerClauseSyntax.self)?.parent?.as(PatternBindingSyntax.self)?
                    .typeAnnotation?.type.as(FunctionTypeSyntax.self)?.returnClause.type
            }
            if let accessor = owner.as(AccessorDeclSyntax.self), accessor.accessorSpecifier.text != "get" { return nil }
            if let block = owner.as(AccessorBlockSyntax.self) {
                if let binding = block.parent?.as(PatternBindingSyntax.self) { return binding.typeAnnotation?.type }
                return block.parent?.as(SubscriptDeclSyntax.self)?.returnClause.type
            }
            if owner.is(InitializerDeclSyntax.self) || owner.is(DeinitializerDeclSyntax.self) { return nil }
            cursor = owner.parent
        }
        return nil
    }

    static func binding(_ binding: PatternBindingSyntax) -> [ParityEdit] {
        guard let value = binding.initializer?.value else { return [] }
        let explicitBool = binding.typeAnnotation.map { neutralValues($0.type) == ["true", "false"] } == true
        let inferredBool = binding.typeAnnotation == nil && value.as(PrefixOperatorExprSyntax.self)?.operator.text == "!"
        return explicitBool || inferredBool ? ["true", "false"].map { ParityEdit(value, "boolean-value", $0) } : []
    }

    static func statement(_ statement: CodeBlockItemSyntax) -> [ParityEdit] {
        if let guardStmt = statement.item.as(GuardStmtSyntax.self) {
            return cancellationGuard(guardStmt, statement: statement)
        }
        guard let expression = statement.item.as(ExprSyntax.self),
              let list = statement.parent?.as(CodeBlockItemListSyntax.self) else { return [] }
        var edits: [ParityEdit] = []
        let isImplicitReturn = list.count == 1 && (list.parent?.is(ClosureExprSyntax.self) == true ||
            list.parent?.is(AccessorBlockSyntax.self) == true ||
            list.parent?.as(CodeBlockSyntax.self)?.parent.map {
                $0.is(FunctionDeclSyntax.self) || $0.is(AccessorDeclSyntax.self)
            } == true)
        let result = isImplicitReturn ? returnType(at: Syntax(statement)) : nil
        if let result {
            edits += neutralValues(result).map { ParityEdit(expression, "return-value", $0) }
        }
        if let sequence = peeled(expression).as(SequenceExprSyntax.self) {
            let elements = Array(sequence.elements)
            if elements.count == 3, elements[0].is(DiscardAssignmentExprSyntax.self), elements[1].is(AssignmentExprSyntax.self) {
                let discard = peeled(elements[2])
                if discard.is(MemberAccessExprSyntax.self) || discard.is(SubscriptCallExprSyntax.self) ||
                    discard.is(DeclReferenceExprSyntax.self) ||
                    discard.as(FunctionCallExprSyntax.self).map(canRemoveCall) == true {
                    if list.count == 1, list.parent?.is(SwitchCaseSyntax.self) == true {
                        edits.append(ParityEdit(expression, "remove-call", "()"))
                    } else {
                        edits.append(ParityEdit(statement, "remove-call", ""))
                    }
                }
            }
        } else if let call = peeled(expression).as(FunctionCallExprSyntax.self) {
            if let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "resume" {
                if canRemoveResume(call, receiver: member.base, list: list) {
                    edits.append(ParityEdit(expression, "apple-continuation-resume-removal", "()"))
                }
            } else if canRemoveCall(call), list.parent?.is(SourceFileSyntax.self) != true,
                      result.map({ ["Void", "Swift.Void", "()"].contains($0.trimmedDescription) }) ?? true {
                if call.id == expression.id, statement.semicolon == nil {
                    edits.append(ParityEdit(call, "remove-call", "()"))
                } else if statement.semicolon != nil, list.count > 1 {
                    edits.append(ParityEdit(statement, "remove-call", ""))
                } else if !(isImplicitReturn && result == nil && list.parent?.is(ClosureExprSyntax.self) == true) {
                    edits.append(ParityEdit(expression, "remove-call", "()"))
                }
            }
        }
        return edits
    }

    private static func canRemoveCall(_ call: FunctionCallExprSyntax) -> Bool {
        let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ??
            call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        guard let name else { return false }
        return !["fatalError", "preconditionFailure", "exit", "abort", "resume"].contains(name)
    }

    private static func peeled(_ expression: ExprSyntax) -> ExprSyntax {
        if let wrapper = expression.as(TryExprSyntax.self) { return peeled(wrapper.expression) }
        if let wrapper = expression.as(AwaitExprSyntax.self) { return peeled(wrapper.expression) }
        return expression
    }

    static func member(_ node: MemberAccessExprSyntax) -> [ParityEdit] {
        guard node.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "UIApplication" else { return [] }
        let name = node.declName.baseName
        switch name.text {
        case "didBecomeActiveNotification": return [ParityEdit(name, "apple-foreground-event-replacement", "willEnterForegroundNotification")]
        case "willEnterForegroundNotification": return [ParityEdit(name, "apple-foreground-event-replacement", "didBecomeActiveNotification")]
        default: return []
        }
    }

    static func call(_ node: FunctionCallExprSyntax) -> [ParityEdit] {
        guard let member = node.calledExpression.as(MemberAccessExprSyntax.self), let base = member.base else { return [] }
        switch member.declName.baseName.text {
        case "accessibilityLabel" where node.arguments.count == 1 && node.trailingClosure == nil &&
            !base.is(OptionalChainingExprSyntax.self):
            let bytes = member.period.positionAfterSkippingLeadingTrivia.utf8Offset..<node.endPositionBeforeTrailingTrivia.utf8Offset
            return [ParityEdit(bytes: bytes, rule: "apple-accessibility-label-removal", replacement: "")]
        case "contentShape":
            guard !base.is(OptionalChainingExprSyntax.self),
                  node.arguments.count == 1, let arg = node.arguments.first, arg.label == nil,
                  let rectangle = arg.expression.as(FunctionCallExprSyntax.self), rectangle.arguments.isEmpty,
                  rectangle.trailingClosure == nil,
                  rectangle.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Rectangle",
                  inButtonLabel(node) else { return [] }
            return [ParityEdit(node, "apple-hit-area-shape-removal", base.trimmedDescription)]
        case "task":
            guard let first = node.arguments.first, first.label?.text == "id" else { return [] }
            if let second = node.arguments.dropFirst().first {
                let bytes = first.positionAfterSkippingLeadingTrivia.utf8Offset..<second.positionAfterSkippingLeadingTrivia.utf8Offset
                return [ParityEdit(bytes: bytes, rule: "apple-task-id-removal", replacement: "")]
            }
            guard node.trailingClosure != nil, let left = node.leftParen, let right = node.rightParen else { return [] }
            let bytes = left.positionAfterSkippingLeadingTrivia.utf8Offset..<right.endPositionBeforeTrailingTrivia.utf8Offset
            return [ParityEdit(bytes: bytes, rule: "apple-task-id-removal", replacement: "")]
        default: return []
        }
    }

    private static func inButtonLabel(_ node: FunctionCallExprSyntax) -> Bool {
        var current = node.parent
        while let item = current {
            if let closure = item.as(ClosureExprSyntax.self) {
                if let argument = closure.parent?.as(MultipleTrailingClosureElementSyntax.self) {
                    return argument.label.text == "label" && isButton(argument.parent?.parent)
                }
                if let argument = closure.parent?.as(LabeledExprSyntax.self) {
                    return argument.label?.text == "label" && isButton(argument.parent?.parent)
                }
                if let call = closure.parent?.as(FunctionCallExprSyntax.self) {
                    return isButton(Syntax(call)) && call.arguments.contains { $0.label?.text == "action" }
                }
                return false
            }
            current = item.parent
        }
        return false
    }

    private static func isButton(_ node: Syntax?) -> Bool {
        node?.as(FunctionCallExprSyntax.self)?.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text == "Button"
    }

    private static func cancellationGuard(_ node: GuardStmtSyntax, statement: CodeBlockItemSyntax) -> [ParityEdit] {
        guard node.conditions.count == 1, let not = node.conditions.first?.condition.as(PrefixOperatorExprSyntax.self),
              not.operator.text == "!", let member = not.expression.as(MemberAccessExprSyntax.self),
              member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "Task",
              member.declName.baseName.text == "isCancelled",
              node.body.statements.count == 1,
              let exit = node.body.statements.first?.item.as(ReturnStmtSyntax.self), exit.expression == nil,
              let siblings = statement.parent?.as(CodeBlockItemListSyntax.self),
              let index = siblings.firstIndex(where: { $0.id == statement.id }), index != siblings.startIndex else { return [] }
        let visitor = AwaitVisitor(viewMode: .sourceAccurate)
        visitor.walk(siblings[siblings.index(before: index)])
        return visitor.found ? [ParityEdit(node, "apple-post-await-cancellation-guard-removal", "()")] : []
    }

    private static func canRemoveResume(_ node: FunctionCallExprSyntax, receiver: ExprSyntax?,
                                        list: CodeBlockItemListSyntax) -> Bool {
        guard let name = receiver?.as(DeclReferenceExprSyntax.self)?.baseName.text,
              node.arguments.count <= 1,
              node.arguments.allSatisfy({ ["returning", "throwing", "with"].contains($0.label?.text ?? "") }) else { return false }
        if list.count == 1, list.parent?.is(SwitchCaseSyntax.self) == true ||
            list.parent?.as(ClosureExprSyntax.self).map({ $0.signature == nil }) == true { return false }
        var cursor = node.parent
        while let item = cursor {
            if let closure = item.as(ClosureExprSyntax.self) {
                let parent = closure.parent
                let owner = parent?.as(FunctionCallExprSyntax.self) ?? parent?.parent?.parent?.as(FunctionCallExprSyntax.self)
                guard let owner, let constructor = callName(owner), continuations.contains(constructor) else {
                    cursor = item.parent
                    continue
                }
                let parameter = closure.signature?.parameterClause?.tokens(viewMode: .sourceAccurate)
                    .first { if case .identifier = $0.tokenKind { return true }; return false }?.text ?? "$0"
                guard name == parameter else { return false }
                let siblings = Array(list)
                guard let i = siblings.firstIndex(where: {
                    $0.item.as(ExprSyntax.self).map(peeled)?.id == node.id
                }) else { return false }
                return [i - 1, i + 1].contains { index in
                    guard siblings.indices.contains(index),
                          let other = siblings[index].item.as(FunctionCallExprSyntax.self),
                          let member = other.calledExpression.as(MemberAccessExprSyntax.self) else { return false }
                    return member.declName.baseName.text == "resume" &&
                        member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == parameter
                }
            }
            if let function = item.as(FunctionDeclSyntax.self) {
                return function.signature.parameterClause.parameters.contains {
                    let type = $0.type.trimmedDescription
                    return ($0.secondName ?? $0.firstName).text == name &&
                        ["CheckedContinuation<", "UnsafeContinuation<", "Swift.CheckedContinuation<",
                         "Swift.UnsafeContinuation<"].contains { type.hasPrefix($0) }
                }
            }
            cursor = item.parent
        }
        return false
    }

    private static func callName(_ call: FunctionCallExprSyntax) -> String? {
        if let name = call.calledExpression.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
        if let name = call.calledExpression.as(MemberAccessExprSyntax.self),
           name.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "Swift" { return name.declName.baseName.text }
        return nil
    }

    private final class AwaitVisitor: SyntaxVisitor {
        var found = false
        override func visit(_ node: AwaitExprSyntax) -> SyntaxVisitorContinueKind {
            found = true
            return .skipChildren
        }
        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
    }

    private final class FoldedEdits: SyntaxVisitor {
        let offset: Int
        let complex: Bool
        let isStatement: Bool
        var edits: [ParityEdit] = []

        init(offset: Int, complex: Bool, isStatement: Bool) {
            self.offset = offset
            self.complex = complex
            self.isStatement = isStatement
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: MacroExpansionExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: MacroExpansionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }

        override func visit(_ node: InfixOperatorExprSyntax) -> SyntaxVisitorContinueKind {
            let symbol = node.operator.as(BinaryOperatorExprSyntax.self)?.operator.text
            if symbol == "??" {
                if complex {
                    edits.append(ParityEdit(node, "nil-coalescing-fallback", "(\(node.rightOperand.trimmedDescription))", offset: offset,
                                             suggestion: TestGuidance.nilFallback(left: node.leftOperand, right: node.rightOperand)))
                }
                if let call = peeled(node.leftOperand).as(FunctionCallExprSyntax.self),
                   let method = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName,
                   method.text == "decodeIfPresent", call.arguments.count == 2,
                   call.arguments.last?.label?.text == "forKey",
                   let required = replacingToken(method, in: node.leftOperand, with: "decode") {
                    edits.append(ParityEdit(node, "apple-required-decode-introduction", required, offset: offset))
                }
            }
            if let symbol, comparisons.contains(symbol), !isStatement || node.parent != nil {
                for constant in ["true", "false"] {
                    edits.append(ParityEdit(node, "comparison-constant", constant, offset: offset,
                        suggestion: TestGuidance.condition(node.trimmedDescription, replacedWith: constant)))
                }
            }
            return .visitChildren
        }

        override func visit(_ node: TernaryExprSyntax) -> SyntaxVisitorContinueKind {
            guard complex, node.thenExpression.trimmedDescription != node.elseExpression.trimmedDescription else {
                return .visitChildren
            }
            let old = node.trimmedDescription
            let base = ParityEdit.range(node).lowerBound
            let first = ParityEdit.range(node.thenExpression)
            let second = ParityEdit.range(node.elseExpression)
            if let tail = try? replacing(in: old, range: (second.lowerBound - base)..<(second.upperBound - base),
                                         expected: node.elseExpression.trimmedDescription, with: "(\(node.thenExpression.trimmedDescription))"),
               let swap = try? replacing(in: tail, range: (first.lowerBound - base)..<(first.upperBound - base),
                                         expected: node.thenExpression.trimmedDescription, with: "(\(node.elseExpression.trimmedDescription))") {
                edits.append(ParityEdit(node, "ternary-swap", "(\(swap))", offset: offset,
                                         suggestion: TestGuidance.ternary(condition: node.condition,
                                             then: node.thenExpression, otherwise: node.elseExpression)))
            }
            return .visitChildren
        }

        private func replacingToken(_ token: TokenSyntax, in node: ExprSyntax, with replacement: String) -> String? {
            let base = ParityEdit.range(node).lowerBound
            let bytes = ParityEdit.range(token)
            return try? replacing(in: node.trimmedDescription, range: (bytes.lowerBound - base)..<(bytes.upperBound - base),
                                  expected: token.text, with: replacement)
        }
    }
}
