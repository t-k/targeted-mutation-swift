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
    let fallbacks = changes.filter { $0.rule == "nil-coalescing-fallback" }
    #expect(Set(fallbacks.map(\.before)) == ["a ?? b ?? c", "b ?? c"])
    #expect(Set(fallbacks.map(\.after)) == ["(b ?? c)", "(c)"])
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
    #expect(try scan(source).allSatisfy { !$0.rule.hasPrefix("apple-") })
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
