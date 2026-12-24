import Testing
@testable import TMTCore

private func scan(_ source: String, full: Bool = true) throws -> [Candidate] {
    try Scanner.scan(file: "Sources/Fixture.swift", source: source, full: full)
}

@Test func competitionComplexExpressionEditsUseExactOperandRanges() throws {
    let source = """
    func ternary(_ x: Int, _ flag: Bool) -> String {
        return x > 0 /* boundary */ ? "yes" : flag ? "maybe" : "no"
    }
    func fallback(_ a: Int?, _ b: Int?, _ c: Int) -> Int {
        return a ?? b ?? c
    }
    func unknown(_ a: Int?, _ b: Int, _ c: Int) -> Int {
        return a ?? b <+> c
    }
    """
    let changes = try scan(source)
    let swaps = changes.filter { $0.rule == "ternary-swap" }
    #expect(swaps.count == 2)
    #expect(swaps.contains { $0.before == "flag ? \"maybe\" : \"no\"" })
    #expect(swaps.contains { $0.after.contains("/* boundary */") && $0.after.contains("(flag ? \"maybe\" : \"no\")") })
    let fallbacks = changes.filter { $0.rule == "null-fallback" }
    #expect(Set(fallbacks.map(\.before)) == ["a ?? b ?? c", "b ?? c"])
    #expect(Set(fallbacks.map(\.after)) == ["(b ?? c)", "(c)", "(a)!", "(b)!"])
    let mutations = try fallbacks.map { try $0.applying(to: source) }
    #expect(mutations.contains { $0.contains("return a ?? (c)") })
    #expect(mutations.contains { $0.contains("return (b ?? c)") })
    #expect(changes.filter { $0.rule == "comparison-boundary" }.map(\.id) ==
            (try scan(source, full: false).filter { $0.rule == "comparison-boundary" }.map(\.id)))
}

@Test func competitionDiscardAndImplicitValueEditsAreSourceOnly() throws {
    let source = """
    struct Item {
        let state: Bool
        var enabled: Bool { state }
        var items: Set<Int> { makeSet() }
        let flag: Bool = ready()
    }
    func discard() async throws {
        _ = try await flush()
        let saved = try await flush()
        _ = saved.status
        _ = 42
        flush(); finish()
    }
    func comparison(_ a: Int, _ b: Int) -> Bool {
        let matches = a == b
        return matches
    }
    let callback = { (x: Int) -> Bool in x.isMultiple(of: 2) }
    """
    let changes = try scan(source)
    let discards = changes.filter { $0.rule == "remove-call" }
    #expect(discards.contains { $0.before == "_ = try await flush()" })
    #expect(discards.contains { $0.before == "_ = saved.status" })
    #expect(discards.contains { $0.before == "flush();" })
    #expect(!discards.contains { $0.before.contains("let saved") || $0.before == "_ = 42" })
    #expect(Set(changes.filter { $0.before == "state" }.map(\.after)) == ["true", "false"])
    #expect(changes.contains { $0.before == "makeSet()" && $0.after == "[]" })
    #expect(Set(changes.filter { $0.before == "ready()" }.map(\.after)) == ["true", "false"])
    #expect(Set(changes.filter { $0.before == "a == b" }.map(\.after)) == ["true", "false"])
    #expect(Set(changes.filter { $0.before == "x.isMultiple(of: 2)" }.map(\.after)) == ["true", "false"])
    #expect(changes.filter { $0.after == "false" || $0.rule == "remove-call" }.allSatisfy { $0.schema == nil })
}

@Test func sevenAppleRulesProduceNarrowSourceEdits() throws {
    let source = """
    func view() -> some View {
        Button(action: run) {
            Text("name").contentShape(Rectangle())
        }
        .task(id: key, priority: .high) { await load() }
        .accessibilityLabel("button")
    }
    func loadValue() async throws {
        let value = await fetch()
        guard !Task.isCancelled else { return }
        save(value)
    }
    func decode() throws -> Int {
        return try decoder.decodeIfPresent(Int.self, forKey: .count) ?? 10
    }
    func resume(_ continuation: CheckedContinuation<Int, Never>) {
        continuation.resume(returning: 1)
        complete()
    }
    let note = UIApplication.didBecomeActiveNotification
    """
    let expected: [String: String] = [
        "apple-hit-area-shape-removal": "Text(\"name\")",
        "apple-task-id-removal": "",
        "apple-accessibility-label-removal": "",
        "apple-post-await-cancellation-guard-removal": "()",
        "apple-required-decode-introduction": "decoder.decode(Int.self, forKey: .count)",
        "apple-continuation-resume-removal": "()",
        "apple-foreground-event-replacement": "willEnterForegroundNotification"
    ]
    let changes = try scan(source).filter { $0.rule.hasPrefix("apple-") }
    #expect(Set(changes.map(\.rule)) == Set(expected.keys))
    for candidate in changes {
        #expect(candidate.schema == nil)
        #expect(candidate.after == expected[candidate.rule])
        let changed = try candidate.applying(to: source)
        #expect((try? scan(changed, full: false)) != nil)
    }
    #expect(try scan(source, full: false).allSatisfy { !$0.rule.hasPrefix("apple-") })
}

@Test func appleMatchersLeaveUnrelatedCallsAndLastContinuationResumeAlone() throws {
    let source = """
    func f() async throws {
        tap.contentShape(Rectangle())
        tap.task(priority: .high) { await load() }
        guard !Task.isCancelled else { return }
        _ = OtherApplication.didBecomeActiveNotification
        await withCheckedContinuation { continuation in
            continuation.resume()
        }
    }
    """
    #expect(try scan(source).allSatisfy { !$0.rule.hasPrefix("apple-") })
}

@Test func continuationAndOptionalReceiverGuardsUseActualSyntax() throws {
    let source = """
    func f(_ urlTask: URLSessionTask, _ view: View?, _ b: Bool) async {
        urlTask.resume()
        _ = view?.accessibilityLabel("x")
        await withCheckedContinuation({ continuation in
            continuation.resume()
        })
        await Swift.withCheckedContinuation { continuation in
            if b { continuation.resume() } else { continuation.resume() }
        }
    }
    """
    let edits = try scan(source).filter { $0.rule.hasPrefix("apple-") }
    #expect(edits.count == 2)
    #expect(edits.allSatisfy { $0.rule == "apple-continuation-resume-removal" && $0.line == 8 })
}

@Test func discardedCallsPreserveCaseBodiesAndContextualClosures() throws {
    let source = """
    func cases(_ x: Int) {
        switch x { case 0: _ = flush(); default: break }
    }
    let thunk: () async throws -> Int = { try await load() }
    """
    let changes = try scan(source)
    let call = try #require(changes.first { $0.before == "_ = flush()" && $0.rule == "remove-call" })
    #expect(call.after == "()")
    #expect(try call.applying(to: source).contains("case 0: (); default: break"))
    #expect(changes.contains { $0.before == "try await load()" && $0.rule == "return-value" && $0.after == "0" })
    #expect(!changes.contains { $0.before == "try await load()" && $0.rule == "remove-call" })
}

@Test func competitionWrittenReturnsAndWrappedBooleanInitializers() throws {
    let source = """
    func part() -> (Swift.Substring) { text.dropFirst() }
    func size() -> CGFloat { return preferredSize() }
    func length() -> (Double) { return preferredLength() }
    let grouped = (left && right)
    let negated = (!left)
    let effectful = (try await first() || second())
    let nullable: Optional<Bool> = (left === right)
    let unrelated: Other = (left && right)
    func optional(_ left: Bool, _ right: Bool) -> Bool? { left && right }
    """
    let changes = try scan(source)
    let returns = changes.filter { $0.rule == "return-value" || $0.rule == "optional-empty" }
    #expect(returns.contains { $0.before == "text.dropFirst()" && $0.after == "\"\"" })
    #expect(returns.contains { $0.before == "preferredSize()" && $0.after == "0" })
    #expect(returns.contains { $0.before == "preferredLength()" && $0.after == "0" })
    #expect(Set(returns.filter { $0.line == 9 }.map(\.after)) == ["nil", "true", "false"])
    let values = changes.filter { $0.rule == "boolean-value" }
    for expression in ["(left && right)", "(!left)", "(try await first() || second())", "(left === right)"] {
        #expect(Set(values.filter { $0.before == expression && $0.line != 8 }.map(\.after)) == ["true", "false"], "\(expression)")
    }
    #expect(values.allSatisfy { $0.line != 8 && $0.schema == nil })
}

@Test func accessibilityLabelRemovalIncludesTheEnabledOverload() throws {
    let source = """
    let labeled = view.accessibilityLabel(Text("Close"), isEnabled: enabled).padding()
    """
    let changes = try scan(source)
    let edit = try #require(changes.first { $0.rule == "apple-accessibility-label-removal" })
    #expect(try edit.applying(to: source) == "let labeled = view.padding()")
}

@Test func hitAreaRemovalFollowsButtonReceiversAndNestedLabels() throws {
    let source = """
    SwiftUI.Button("Open", action: open).padding().contentShape(SwiftUI.Rectangle())
    Button(action: open) { HStack { Text("Open").contentShape(Rectangle()) } }
    Button { Text("Action").contentShape(Rectangle()) } label: { Text("Label") }
    HStack { Text("Outside").contentShape(Rectangle()) }
    Button(action: open) { Text("Open").onAppear { remember(Text("Callback").contentShape(Rectangle())) } }
    """
    let edits = try scan(source).filter { $0.rule == "apple-hit-area-shape-removal" }
    #expect(Set(edits.map(\.line)) == [1, 2])
    #expect(Set(edits.map(\.after)) == ["SwiftUI.Button(\"Open\", action: open).padding()", "Text(\"Open\")"])
}

@Test func discardOfMultipleEffectsAndRequiredDelegation() throws {
    let source = """
    func record(_ f: () -> Int, _ g: () -> Int) {
        _ = (f(), g())
        finish()
    }
    class Derived: Base {
        override init(_ n: Int) { super.init(n) }
        convenience init() { self.init(0) }
    }
    """
    let edits = try scan(source).filter { $0.rule == "remove-call" }
    #expect(edits.contains { $0.before == "_ = (f(), g())" && $0.after.isEmpty })
    #expect(!edits.contains { $0.before.contains(".init(") })
}

@Test func continuationResumesInDistinctBranchesProduceEdits() throws {
    let source = """
    func read(_ ready: Bool) async -> Int {
        await withCheckedContinuation { current in
            if ready { current.resume(returning: 1) } else { current.resume(returning: 2) }
        }
    }
    func sole(_ ready: Bool, _ task: URLSessionTask) async -> Int {
        await withCheckedContinuation { current in
            if ready { current.resume(returning: 3) } else { task.resume() }
        }
    }
    func shadow(_ ready: Bool, _ task: URLSessionTask) async -> Int {
        await withCheckedContinuation { current in
            if ready { current.resume(returning: 4) } else { let current = task; current.resume() }
        }
    }
    """
    let edits = try scan(source).filter { $0.rule == "apple-continuation-resume-removal" }
    #expect(Set(edits.map(\.before)) == ["current.resume(returning: 1)", "current.resume(returning: 2)"])
    #expect(edits.allSatisfy { $0.after == "()" && $0.schema == nil })
}

@Test func optionalReturnKeepsExistingComparisonConstants() throws {
    let source = "func f(_ number: Int) -> Bool? { return number > 4 }"
    let edits = try scan(source).filter { $0.before == "number > 4" }
    #expect(Set(edits.filter { $0.rule == "comparison-constant" }.map(\.after)) == ["true", "false"])
    #expect(edits.filter { $0.rule == "optional-empty" }.map(\.after) == ["nil"])
}

@Test func continuationPeerIgnoresAnImplicitCatchErrorAndUnrelatedShadow() throws {
    let source = """
    func implicitCatch() async -> Int {
        await withCheckedContinuation { error in
            do { try f(); error.resume(returning: 1) } catch { error.resume() }
        }
    }
    func filteredCatch() async -> Int {
        await withCheckedContinuation { error in
            do { try f(); error.resume(returning: 4) } catch where shouldRecover(error) { error.resume() }
        }
    }
    func unrelatedShadow(_ ready: Bool) async -> Int {
        await withCheckedContinuation { current in
            do { let current = 0; inspect(current) }
            if ready { current.resume(returning: 2) } else { current.resume(returning: 3) }
        }
    }
    """
    let edits = try scan(source).filter { $0.rule == "apple-continuation-resume-removal" }
    #expect(Set(edits.map(\.before)) == ["current.resume(returning: 2)", "current.resume(returning: 3)"])
}

@Test func typedContinuationsCanBeResumedFromOptionalParametersLocalsAndProperties() throws {
    let source = """
    struct Reader {
        var current: CheckedContinuation<Int, Never>?
        func property() { self.current?.resume(returning: 1) }
        func parameter(_ c: Swift.Optional<Swift.UnsafeContinuation<Int, Never>>) { c?.resume(returning: 2) }
        func local(_ original: CheckedContinuation<Int, Never>) {
            let c: CheckedContinuation<Int, Never>? = original
            c!.resume(returning: 3)
        }
        func other(_ url: URLSessionTask?) { url?.resume() }
        func shadow(_ current: URLSessionTask?) { current?.resume() }
    }
    """
    let edits = try scan(source).filter { $0.rule == "apple-continuation-resume-removal" }
    #expect(Set(edits.map(\.before)) == ["self.current?.resume(returning: 1)", "c?.resume(returning: 2)", "c!.resume(returning: 3)"])
}

@Test func typedResumeLookupDoesNotCrossInnerBindings() throws {
    let source = """
    func f(_ task: CheckedContinuation<Void, Never>?, _ tasks: [URLSessionTask], _ next: URLSessionTask?) {
        for task in tasks { task.resume() }
        if let task = next { task.resume() }
        tasks.forEach { task in task.resume() }
        do { guard let task = next else { return }; task.resume() }
        task?.resume()
    }
    func g(_ error: CheckedContinuation<Void, Never>) {
        do { try f() } catch where shouldRecover(error) { error.resume() }
    }
    """
    let edits = try scan(source).filter { $0.rule == "apple-continuation-resume-removal" }
    #expect(edits.map(\.before) == ["task?.resume()"])
}
