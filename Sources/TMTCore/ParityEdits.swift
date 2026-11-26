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
    private static let booleanOperators: Set<String> = ["&&", "||", "===", "!=="]
    private static let viewEventModifiers: Set<String> = [
        "onAppear", "onDisappear", "onChange", "onReceive", "onSubmit", "onOpenURL", "onTapGesture",
        "onLongPressGesture", "task"
    ]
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
            let logicalInitializer = inferredBoolean && booleanOperators.contains(op)
            if logicalInitializer || (standardComparison &&
                (inferredBoolean || (!elements[0].is(TryExprSyntax.self) && !elements[0].is(AwaitExprSyntax.self)))) {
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
                        (inferredBoolean && booleanOperators.contains($0.operator.text))
                } == true
        }
        guard relevant, let folded = try? OperatorTable.standardOperators.foldSingle(node),
              folded.description == node.description else { return [] }
        let offset = node.position.utf8Offset - folded.position.utf8Offset
        let collector = FoldedEdits(offset: offset, complex: elements.count > 3, isStatement: isStatement)
        collector.walk(folded)
        let root = peeled(folded)
        let logical = root.as(InfixOperatorExprSyntax.self)?.operator.as(BinaryOperatorExprSyntax.self)?.operator.text
        if inferredBoolean, let logical, booleanOperators.contains(logical) {
            collector.edits += ["true", "false"].map { ParityEdit(root, "boolean-value", $0, offset: offset) }
        }
        return collector.edits
    }

    static func neutralValues(_ type: TypeSyntax) -> [String] {
        let type = ungrouped(type)
        let name = type.as(IdentifierTypeSyntax.self)?.name.text ??
            type.as(MemberTypeSyntax.self).flatMap { $0.baseType.trimmedDescription == "Swift" ? $0.name.text : nil }
        switch name {
        case "Bool": return ["true", "false"]
        case "String", "Substring": return ["\"\""]
        case "Int", "Int8", "Int16", "Int32", "Int64", "Int128", "Double", "Float", "Float16", "CGFloat": return ["0", "1", "-1"]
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

    static func returnValues(_ type: TypeSyntax, expression: ExprSyntax) -> [String] {
        let writtenType = ungrouped(type)
        let replacements = neutralValues(type)
        if type.id != writtenType.id, replacements == ["true", "false"], hasComparisonConstantEdits(expression) {
            return []
        }
        if let wrapped = optionalType(writtenType), neutralValues(wrapped) == ["true", "false"],
           booleanExpression(expression), !hasComparisonConstantEdits(expression) {
            return replacements + ["true", "false"]
        }
        return replacements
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
        if let annotation = binding.typeAnnotation?.type {
            let type = ungrouped(annotation)
            if neutralValues(type) != ["true", "false"] {
                guard let wrapped = optionalType(type), neutralValues(wrapped) == ["true", "false"],
                      booleanExpression(value), !hasComparisonConstantEdits(value) else { return [] }
            } else if annotation.id != type.id, hasComparisonConstantEdits(value) {
                return []
            }
        } else {
            // Direct sequences are already visited by sequence(_:elements:).
            guard !value.is(SequenceExprSyntax.self), booleanExpression(value) else { return [] }
        }
        return ["true", "false"].map { ParityEdit(value, "boolean-value", $0) }
    }

    private static func ungrouped(_ type: TypeSyntax) -> TypeSyntax {
        guard let tuple = type.as(TupleTypeSyntax.self), tuple.elements.count == 1, let item = tuple.elements.first,
              item.firstName == nil, item.secondName == nil, item.inoutKeyword == nil,
              item.ellipsis == nil, item.trailingComma == nil else { return type }
        return ungrouped(item.type)
    }

    private static func optionalType(_ type: TypeSyntax) -> TypeSyntax? {
        if let optional = type.as(OptionalTypeSyntax.self) { return optional.wrappedType }
        if let optional = type.as(ImplicitlyUnwrappedOptionalTypeSyntax.self) { return optional.wrappedType }
        if let named = type.as(IdentifierTypeSyntax.self), named.name.text == "Optional" {
            return named.genericArgumentClause?.arguments.first?.argument.as(TypeSyntax.self)
        }
        if let qualified = type.as(MemberTypeSyntax.self), qualified.name.text == "Optional",
           qualified.baseType.trimmedDescription == "Swift" {
            return qualified.genericArgumentClause?.arguments.first?.argument.as(TypeSyntax.self)
        }
        return nil
    }

    private static func booleanExpression(_ value: ExprSyntax) -> Bool {
        let expression = peeled(value)
        if let tuple = expression.as(TupleExprSyntax.self), tuple.elements.count == 1, let item = tuple.elements.first,
           item.label == nil, item.trailingComma == nil {
            return booleanExpression(item.expression)
        }
        if expression.as(PrefixOperatorExprSyntax.self)?.operator.text == "!" { return true }
        guard let sequence = expression.as(SequenceExprSyntax.self),
              let folded = try? OperatorTable.standardOperators.foldSingle(sequence),
              let root = peeled(folded).as(InfixOperatorExprSyntax.self),
              let symbol = root.operator.as(BinaryOperatorExprSyntax.self)?.operator.text else { return false }
        return comparisons.contains(symbol) || booleanOperators.contains(symbol)
    }

    private static func hasComparisonConstantEdits(_ value: ExprSyntax) -> Bool {
        guard let expression = value.as(SequenceExprSyntax.self) else { return false }
        let range = ParityEdit.range(value)
        return sequence(expression, elements: Array(expression.elements)).contains {
            $0.rule == "comparison-constant" && $0.bytes == range
        }
    }

    static func statement(_ statement: CodeBlockItemSyntax,
                          continuationSites: inout [SyntaxIdentifier: Set<SyntaxIdentifier>]) -> [ParityEdit] {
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
            edits += returnValues(result, expression: expression).map { ParityEdit(expression, "return-value", $0) }
        }
        if let sequence = peeled(expression).as(SequenceExprSyntax.self) {
            let elements = Array(sequence.elements)
            if elements.count == 3, elements[0].is(DiscardAssignmentExprSyntax.self), elements[1].is(AssignmentExprSyntax.self) {
                if canRemoveDiscard(elements[2]) {
                    if list.count == 1, list.parent?.is(SwitchCaseSyntax.self) == true {
                        edits.append(ParityEdit(expression, "remove-call", "()"))
                    } else {
                        edits.append(ParityEdit(statement, "remove-call", ""))
                    }
                }
            }
        } else if let call = peeled(expression).as(FunctionCallExprSyntax.self) {
            if let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "resume" {
                if canRemoveResume(call, receiver: member.base, list: list, continuationSites: &continuationSites) {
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
        if let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "init",
           let receiver = member.base, receiver.is(SuperExprSyntax.self) ||
            receiver.as(DeclReferenceExprSyntax.self)?.baseName.text == "self" { return false }
        let name = call.calledExpression.as(DeclReferenceExprSyntax.self)?.baseName.text ??
            call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text
        guard let name else { return false }
        return !["fatalError", "preconditionFailure", "exit", "abort", "resume"].contains(name)
    }

    private static func canRemoveDiscard(_ value: ExprSyntax) -> Bool {
        let expression = peeled(value)
        if let tuple = expression.as(TupleExprSyntax.self) {
            return tuple.elements.contains { canRemoveDiscard($0.expression) }
        }
        if let sequence = expression.as(SequenceExprSyntax.self) {
            return sequence.elements.contains(where: canRemoveDiscard)
        }
        return expression.is(MemberAccessExprSyntax.self) || expression.is(SubscriptCallExprSyntax.self) ||
            expression.is(DeclReferenceExprSyntax.self) || expression.as(FunctionCallExprSyntax.self).map(canRemoveCall) == true
    }

    private static func peeled(_ expression: ExprSyntax) -> ExprSyntax {
        if let wrapper = expression.as(TryExprSyntax.self) { return peeled(wrapper.expression) }
        if let wrapper = expression.as(AwaitExprSyntax.self) { return peeled(wrapper.expression) }
        if let wrapper = expression.as(UnsafeExprSyntax.self) { return peeled(wrapper.expression) }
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
        case "accessibilityLabel" where acceptsAccessibilityLabel(node) && node.trailingClosure == nil &&
            !base.is(OptionalChainingExprSyntax.self):
            let bytes = member.period.positionAfterSkippingLeadingTrivia.utf8Offset..<node.endPositionBeforeTrailingTrivia.utf8Offset
            return [ParityEdit(bytes: bytes, rule: "apple-accessibility-label-removal", replacement: "")]
        case "contentShape":
            guard !base.is(OptionalChainingExprSyntax.self),
                  node.arguments.count == 1, let arg = node.arguments.first, arg.label == nil,
                  let rectangle = arg.expression.as(FunctionCallExprSyntax.self), rectangle.arguments.isEmpty,
                  rectangle.trailingClosure == nil,
                  swiftUIName(rectangle) == "Rectangle",
                  inButtonLabel(node) || buttonReceiver(base) else { return [] }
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

    private static func acceptsAccessibilityLabel(_ node: FunctionCallExprSyntax) -> Bool {
        node.arguments.count == 1 || (node.arguments.count == 2 && node.arguments.last?.label?.text == "isEnabled")
    }

    private static func inButtonLabel(_ node: FunctionCallExprSyntax) -> Bool {
        var current = node.parent
        while let item = current {
            if let closure = item.as(ClosureExprSyntax.self) {
                let argument = closure.parent?.as(LabeledExprSyntax.self)
                let trailing = closure.parent?.as(MultipleTrailingClosureElementSyntax.self)
                let call = closure.parent?.as(FunctionCallExprSyntax.self) ??
                    argument?.parent?.parent?.as(FunctionCallExprSyntax.self) ??
                    trailing?.parent?.parent?.as(FunctionCallExprSyntax.self)
                if let call {
                    if swiftUIName(call) == "Button" {
                        if let label = argument?.label ?? trailing?.label { return label.text == "label" }
                        return argument == nil && call.additionalTrailingClosures.isEmpty &&
                            call.arguments.contains { $0.label?.text == "action" }
                    }
                    if let name = call.calledExpression.as(MemberAccessExprSyntax.self)?.declName.baseName.text,
                       viewEventModifiers.contains(name) { return false }
                }
            }
            current = item.parent
        }
        return false
    }

    private static func swiftUIName(_ call: FunctionCallExprSyntax) -> String? {
        if let name = call.calledExpression.as(DeclReferenceExprSyntax.self) { return name.baseName.text }
        guard let member = call.calledExpression.as(MemberAccessExprSyntax.self),
              member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "SwiftUI" else { return nil }
        return member.declName.baseName.text
    }

    private static func buttonReceiver(_ expression: ExprSyntax) -> Bool {
        if let member = expression.as(MemberAccessExprSyntax.self), let base = member.base { return buttonReceiver(base) }
        guard let call = expression.as(FunctionCallExprSyntax.self) else { return false }
        return swiftUIName(call) == "Button" || buttonReceiver(call.calledExpression)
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
                                        list: CodeBlockItemListSyntax,
                                        continuationSites: inout [SyntaxIdentifier: Set<SyntaxIdentifier>]) -> Bool {
        guard let receiver, let target = resumeReceiver(receiver),
              node.arguments.count <= 1,
              node.arguments.allSatisfy({ ["returning", "throwing", "with"].contains($0.label?.text ?? "") }) else { return false }
        if list.count == 1, list.parent?.is(SwitchCaseSyntax.self) == true ||
            list.parent?.as(ClosureExprSyntax.self).map({ $0.signature == nil }) == true { return false }
        var child = Syntax(node)
        var cursor = node.parent
        while let item = cursor {
            defer { child = item; cursor = item.parent }
            if target.isProperty {
                if let block = item.as(MemberBlockSyntax.self) {
                    let binding = block.members.lazy.compactMap { namedBinding($0.decl.as(VariableDeclSyntax.self), target.name) }.first
                    return isContinuationType(binding?.typeAnnotation?.type)
                }
                continue
            }
            if shadowsContinuation(item, child: child, named: target.name) { return false }
            if let statements = item.as(CodeBlockItemListSyntax.self),
               let resolved = localContinuation(in: statements, before: child.position, named: target.name) {
                return resolved
            }
            if let closure = item.as(ClosureExprSyntax.self) {
                let parent = closure.parent
                let owner = parent?.as(FunctionCallExprSyntax.self) ?? parent?.parent?.parent?.as(FunctionCallExprSyntax.self)
                guard let owner, let constructor = callName(owner), continuations.contains(constructor) else {
                    if let clause = closure.signature?.parameterClause {
                        switch clause {
                        case .simpleInput(let parameters):
                            if parameters.contains(where: { $0.name.text == target.name }) { return false }
                        case .parameterClause(let parameters):
                            if let parameter = parameters.parameters.first(where: { ($0.secondName ?? $0.firstName).text == target.name }) {
                                return isContinuationType(parameter.type)
                            }
                        @unknown default:
                            return false
                        }
                    }
                    if closure.signature?.capture?.items.contains(where: { $0.name.text == target.name }) == true { return false }
                    continue
                }
                let parameter = closure.signature?.parameterClause?.tokens(viewMode: .sourceAccurate)
                    .first { if case .identifier = $0.tokenKind { return true }; return false }?.text ?? "$0"
                guard target.name == parameter else { return false }
                if continuationSites[closure.id] == nil {
                    let visitor = ContinuationResumes(parameter: parameter)
                    visitor.walk(closure.statements)
                    let calls = visitor.unshadowedCalls()
                    continuationSites[closure.id] = calls.count > 1 ? calls : []
                }
                return continuationSites[closure.id]?.contains(node.id) == true
            }
            if let function = item.as(FunctionDeclSyntax.self) {
                if let parameter = function.signature.parameterClause.parameters.first(where: {
                    ($0.secondName ?? $0.firstName).text == target.name
                }) {
                    return isContinuationType(parameter.type)
                }
            }
        }
        return false
    }

    private static func resumeReceiver(_ expression: ExprSyntax) -> (name: String, isProperty: Bool)? {
        if let name = expression.as(DeclReferenceExprSyntax.self) { return (name.baseName.text, false) }
        if let optional = expression.as(OptionalChainingExprSyntax.self) { return resumeReceiver(optional.expression) }
        if let forced = expression.as(ForceUnwrapExprSyntax.self) { return resumeReceiver(forced.expression) }
        if let member = expression.as(MemberAccessExprSyntax.self),
           member.base?.as(DeclReferenceExprSyntax.self)?.baseName.text == "self" {
            return (member.declName.baseName.text, true)
        }
        return nil
    }

    private static func namedBinding(_ declaration: VariableDeclSyntax?, _ name: String) -> PatternBindingSyntax? {
        declaration?.bindings.first { $0.pattern.as(IdentifierPatternSyntax.self)?.identifier.text == name }
    }

    private static func localContinuation(in statements: CodeBlockItemListSyntax, before position: AbsolutePosition,
                                          named name: String) -> Bool? {
        for statement in statements.prefix(while: { $0.position < position }).reversed() {
            if let declaration = statement.item.as(VariableDeclSyntax.self) {
                if let binding = namedBinding(declaration, name) { return isContinuationType(binding.typeAnnotation?.type) }
                if declaration.bindings.contains(where: { patternBinds(Syntax($0.pattern), name) }) { return false }
            }
            if let guardStmt = statement.item.as(GuardStmtSyntax.self), conditionsBind(guardStmt.conditions, name) { return false }
        }
        return nil
    }

    private static func shadowsContinuation(_ scope: Syntax, child: Syntax, named name: String) -> Bool {
        if let branch = scope.as(IfExprSyntax.self), branch.body.id == child.id { return conditionsBind(branch.conditions, name) }
        if let loop = scope.as(WhileStmtSyntax.self), loop.body.id == child.id { return conditionsBind(loop.conditions, name) }
        if let loop = scope.as(ForStmtSyntax.self), loop.body.id == child.id { return patternBinds(Syntax(loop.pattern), name) }
        if let branch = scope.as(SwitchCaseSyntax.self), branch.statements.id == child.id,
           case .case(let label) = branch.label {
            return label.caseItems.contains { patternBinds(Syntax($0.pattern), name) }
        }
        if let clause = scope.as(CatchClauseSyntax.self), clause.body.id == child.id {
            return (name == "error" && clause.catchItems.isEmpty) || clause.catchItems.contains {
                $0.pattern.map { patternBinds(Syntax($0), name) } ?? (name == "error")
            }
        }
        return false
    }

    private static func conditionsBind(_ conditions: ConditionElementListSyntax, _ name: String) -> Bool {
        conditions.contains { element in
            let pattern = element.condition.as(OptionalBindingConditionSyntax.self)?.pattern ??
                element.condition.as(MatchingPatternConditionSyntax.self)?.pattern
            return pattern.map { patternBinds(Syntax($0), name) } == true
        }
    }

    private static func patternBinds(_ pattern: Syntax, _ name: String) -> Bool {
        if let identifier = pattern.as(IdentifierPatternSyntax.self) { return identifier.identifier.text == name }
        return pattern.children(viewMode: .sourceAccurate).contains { patternBinds($0, name) }
    }

    private static func isContinuationType(_ type: TypeSyntax?) -> Bool {
        guard let type else { return false }
        let written = ungrouped(type)
        if let wrapped = optionalType(written) { return isContinuationType(wrapped) }
        if let named = written.as(IdentifierTypeSyntax.self), named.genericArgumentClause?.arguments.count == 2 {
            return named.name.text == "CheckedContinuation" || named.name.text == "UnsafeContinuation"
        }
        guard let member = written.as(MemberTypeSyntax.self), member.baseType.trimmedDescription == "Swift",
              member.genericArgumentClause?.arguments.count == 2 else { return false }
        return member.name.text == "CheckedContinuation" || member.name.text == "UnsafeContinuation"
    }

    private final class ContinuationResumes: SyntaxVisitor {
        let parameter: String
        private var calls: [FunctionCallExprSyntax] = []
        private var shadows: Set<SyntaxIdentifier> = []

        init(parameter: String) {
            self.parameter = parameter
            super.init(viewMode: .sourceAccurate)
        }

        override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
            if let expression = node.item.as(ExprSyntax.self), let call = peeled(expression).as(FunctionCallExprSyntax.self),
               let member = call.calledExpression.as(MemberAccessExprSyntax.self), member.declName.baseName.text == "resume",
               let base = member.base, let receiver = resumeReceiver(base), !receiver.isProperty, receiver.name == parameter {
                calls.append(call)
            }
            return .visitChildren
        }

        override func visit(_ node: IdentifierPatternSyntax) -> SyntaxVisitorContinueKind {
            if node.identifier.text == parameter, let scope = bindingScope(node) { shadows.insert(scope) }
            return .skipChildren
        }

        override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind {
            if parameter == "error", node.catchItems.isEmpty || node.catchItems.contains(where: { $0.pattern == nil }) {
                shadows.insert(node.body.statements.id)
            }
            return .visitChildren
        }

        private func bindingScope(_ node: IdentifierPatternSyntax) -> SyntaxIdentifier? {
            var cursor = node.parent
            while let item = cursor {
                if item.is(CodeBlockItemListSyntax.self) { return item.id }
                if let branch = item.as(IfExprSyntax.self) { return branch.body.statements.id }
                if let loop = item.as(WhileStmtSyntax.self) { return loop.body.statements.id }
                if let loop = item.as(ForStmtSyntax.self) { return loop.body.statements.id }
                if let clause = item.as(CatchClauseSyntax.self) { return clause.body.statements.id }
                if let branch = item.as(SwitchCaseSyntax.self) { return branch.statements.id }
                cursor = item.parent
            }
            return nil
        }

        func unshadowedCalls() -> Set<SyntaxIdentifier> {
            Set(calls.compactMap { call in
                var cursor = call.parent
                while let item = cursor {
                    if shadows.contains(item.id) { return nil }
                    cursor = item.parent
                }
                return call.id
            })
        }

        override func visit(_ node: ClosureExprSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: FunctionDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
        override func visit(_ node: IfConfigDeclSyntax) -> SyntaxVisitorContinueKind { .skipChildren }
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
