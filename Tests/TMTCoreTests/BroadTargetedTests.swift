import Foundation
import Testing
@testable import TMTCore

// The default profile: which edits it holds, that they switch at run time in one build, and that a switched edit behaves
// exactly like the same edit written into the source.

#if os(macOS)
private let broadDriver = "/usr/bin/swiftc"
private let broadSwift = "/usr/bin/swift"
#else
private let broadDriver = "/usr/bin/env"
private let broadSwift = "swift"
#endif

private func broadScan(_ source: String, full: Bool = false) throws -> [Candidate] {
    try Scanner.scan(file: "Subject.swift", source: source, full: full)
}

private func edits(_ candidates: [Candidate], _ rule: String) -> [String] {
    candidates.filter { $0.rule == rule }.map { "\($0.before) -> \($0.after)" }
}

private func temporaryFolder() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-broad-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func execute(_ tool: String, _ arguments: [String], at directory: URL, environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: tool)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.environment = ProcessInfo.processInfo.environment.filter { !$0.key.hasPrefix("TMT_SWIFT_RUN_") }
        .merging(environment) { _, new in new }
    let log = directory.appendingPathComponent("log-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: log.path, contents: nil)
    let handle = try FileHandle(forWritingTo: log)
    process.standardOutput = handle
    process.standardError = handle
    try process.run()
    // An edit can make a program run forever. The limit leaves room for a compiler on a busy machine.
    let deadline = Date(timeIntervalSinceNow: 300)
    while process.isRunning, Date() < deadline { Thread.sleep(forTimeInterval: 0.005) }
    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    process.waitUntilExit()
    try handle.close()
    let status = process.terminationReason == .uncaughtSignal ? -process.terminationStatus : process.terminationStatus
    return (status, String(decoding: try Data(contentsOf: log), as: UTF8.self))
}

/// Compiles the subject once with every edit switched at run time and once with a copy of the subject for every edit written
/// into its source. Both programs then print what each edit makes of the same calls.
private struct ParityFixture {
    let folder: URL
    let candidates: [Candidate]
    let result: InstrumentationResult
    /// The edits that `compareAll` found to have another type in the source.
    let retyped = Retyped()

    final class Retyped: @unchecked Sendable {
        private(set) var candidates: [Candidate] = []
        func record(_ candidate: Candidate) { candidates.append(candidate) }
    }

    /// - Parameters:
    ///   - subject: Source of `enum Subject`. Its functions are the code under test.
    ///   - calls: Statements that print results of `Subject`, whose name is replaced for each copy.
    ///   - step: Compares only every `step`th edit. All of them are in the switched program.
    ///   - compiles: Leaves out edits that do not compile in the source.
    init(subject: String, calls: String, step: Int = 1, compiles: (Candidate) -> Bool = { _ in true }) throws {
        folder = try temporaryFolder()
        let all = try Scanner.scan(file: "Subject.swift", source: subject, full: false).filter(compiles)
        candidates = all.enumerated().filter { $0.offset % step == 0 }.map(\.element)
        let lane = Lane(root: folder, checkout: folder, project: folder, build: folder.appendingPathComponent("build"))
        try subject.write(to: folder.appendingPathComponent("Subject.swift"), atomically: true, encoding: .utf8)
        result = try Instrumentation.applyDetailed(candidates: all,
            sources: ["Subject.swift": SourceFile(path: "Subject.swift", text: subject)], to: lane)
        try "@main struct Main { static func main() async {\n\(calls)\n} }\n"
            .write(to: folder.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)

        let ordered = candidates.filter { result.variants[$0.id] != nil }
        var copies = "import Foundation\n"
        var runs = ""
        for (index, candidate) in ordered.enumerated() {
            let mutated = try candidate.applying(to: subject).replacingOccurrences(of: "import Foundation", with: "")
            copies += mutated.replacingOccurrences(of: "Subject", with: "Subject\(index)") + "\n"
            runs += "case \"\(candidate.id)\":\n\(calls.replacingOccurrences(of: "Subject", with: "Subject\(index)"))\n"
        }
        let copied = folder.appendingPathComponent("copies", isDirectory: true)
        try FileManager.default.createDirectory(at: copied, withIntermediateDirectories: true)
        try copies.write(to: copied.appendingPathComponent("Copies.swift"), atomically: true, encoding: .utf8)
        try "@main struct Main { static func main() async {\nswitch CommandLine.arguments[1] {\n\(runs)default: break\n}\n} }\n"
            .write(to: copied.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)
    }

    func build() async throws {
        async let switched = compile(folder)
        async let written = compile(folder.appendingPathComponent("copies"))
        _ = try await (switched, written)
    }

    private func compile(_ directory: URL) async throws {
        let sources = try FileManager.default.contentsOfDirectory(atPath: directory.path).filter { $0.hasSuffix(".swift") }.sorted()
        let output = try execute(broadDriver, (broadDriver == "/usr/bin/env" ? ["swiftc"] : []) + ["-swift-version", "6", "-parse-as-library", "-Onone"] + sources + ["-o", "program"], at: directory)
        guard output.status == 0 else { throw TMTError("\(directory.lastPathComponent) does not compile:\n\(output.output)") }
    }

    func baseline(trace: URL) throws -> (status: Int32, output: String) {
        try execute(folder.appendingPathComponent("program").path, [], at: folder, environment: ["TMT_SWIFT_RUN_TRACE": trace.path])
    }

    func switched(_ candidate: Candidate) throws -> (status: Int32, output: String) {
        let variant = try #require(result.variants[candidate.id])
        return try execute(folder.appendingPathComponent("program").path, [], at: folder, environment: [
            "TMT_SWIFT_RUN_VARIANT": String(variant.selector), "TMT_SWIFT_RUN_SITE": variant.site
        ])
    }

    func written(_ candidate: Candidate) throws -> (status: Int32, output: String) {
        let copies = folder.appendingPathComponent("copies")
        return try execute(copies.appendingPathComponent("program").path, [candidate.id], at: copies)
    }

    /// Compares every edit and returns those that no call of the fixture tells from the original.
    func compareAll() throws -> [Candidate] {
        let trace = folder.appendingPathComponent("trace", isDirectory: true)
        try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: true)
        let original = try baseline(trace: trace)
        #expect(original.status == 0, "\(original.output)")
        let compared = candidates.filter { result.variants[$0.id] != nil }
        let outcomes = Outcomes(count: compared.count)
        // Each comparison starts two short programs, so a few of them at a time finish much sooner than one by one.
        DispatchQueue.concurrentPerform(iterations: 6) { worker in
            for index in stride(from: worker, to: compared.count, by: 6) {
                outcomes[index] = Result {
                    (switched: try self.switched(compared[index]), written: try self.written(compared[index]))
                }
            }
        }
        // What the probes conclude from the baseline run alone must never contradict a real run.
        let observations = Observations(path: trace)
        var same: [Candidate] = []
        for (index, candidate) in compared.enumerated() {
            let (switched, written) = try #require(outcomes[index]).get()
            let label = "\(candidate.line):\(candidate.column) \(candidate.rule) \(candidate.before) -> \(candidate.after)"
            let variant = try #require(result.variants[candidate.id])
            let decision = Observation.evaluate(candidate: candidate, siteKey: variant.site, observations: observations,
                                                assumeStandardIntegerOperators: true, probe: variant.probe)
            // The campaign builds these from the source.
            if observations.changesType(candidate, site: variant.site) {
                #expect(decision == .uncertified, "\(label)")
                retyped.record(candidate)
                continue
            }
            var predictsNoDifference = !observations.reached(variant.site)
            if case .inputGap = decision { predictsNoDifference = true }
            if predictsNoDifference { #expect(written.status == 0 && written.output == original.output, "\(label): \(decision)") }
            // A crash prints an address, so only the way it ended is compared.
            #expect((switched.status == 0) == (written.status == 0), "\(label)\n\(switched)\n\(written)")
            if switched.status == 0, written.status == 0 {
                #expect(switched.output == written.output, "\(label)")
                if written.output == original.output { same.append(candidate) }
            }
        }
        return same
    }

    private final class Outcomes: @unchecked Sendable {
        typealias Run = (status: Int32, output: String)
        private let lock = NSLock()
        private var values: [Result<(switched: Run, written: Run), any Error>?]
        init(count: Int) { values = Array(repeating: nil, count: count) }
        subscript(index: Int) -> Result<(switched: Run, written: Run), any Error>? {
            get { lock.withLock { values[index] } }
            set { lock.withLock { values[index] = newValue } }
        }
    }

    func remove() { try? FileManager.default.removeItem(at: folder) }
}

@Test func switchedGettersAndThrowingOperandsRespectEvaluationOrder() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        struct Failure: Error {}
        static var ready: Bool { print("read ready"); return true }
        static var number: Int? { print("read number"); return nil }
        static func fail() throws -> Bool { throw Failure() }
        static func both(_ a: Bool) throws -> Bool { let r = try a && fail(); return r }
        static func either(_ a: Bool) throws -> Bool { let r = try a || fail(); return r }
        static func read(_ b: Bool) -> Bool { let r = Subject.ready && b; return r }
        static func value(_ n: Int) -> Int { let r = number ?? n; return r }
    }
    """, calls: """
    print((try? Subject.both(true)) as Any, (try? Subject.either(false)) as Any)
    print(Subject.read(false), Subject.value(3))
    """)
    defer { fixture.remove() }
    #expect(fixture.result.variants.count == fixture.candidates.count)
    try await fixture.build()
    _ = try fixture.compareAll()
}

@Test func switchedGenericOperationsDoNotCallExtraOperators() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        struct Value: Comparable {
            let n: Int
            static func < (a: Self, b: Self) -> Bool { print("less"); return a.n < b.n }
            static func == (a: Self, b: Self) -> Bool { print("equal"); return a.n == b.n }
        }
        static func least<T: Comparable>(_ a: T, _ b: T) -> T { min(a, b) }
    }
    """, calls: """
    print(Subject.least(Subject.Value(n: 2), Subject.Value(n: 1)).n)
    """)
    defer { fixture.remove() }
    #expect(fixture.result.variants.count == fixture.candidates.count)
    try await fixture.build()
    let trace = fixture.folder.appendingPathComponent("probes")
    try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: true)
    let control = try fixture.baseline(trace: trace)
    #expect(control.output == "less\n1\n")
    _ = try fixture.compareAll()
}

@Test func switchedLogicAndArithmeticMatchTheSameEditsInTheSource() async throws {
    let fixture = try ParityFixture(subject: """
    import Foundation
    enum Subject {
        static func note(_ value: Bool, _ name: String) -> Bool { print("eval", name); return value }
        static func both(_ a: Bool, _ b: Bool) -> Bool { let r = note(a, "a") && note(b, "b"); return r }
        static func either(_ a: Bool, _ b: Bool) -> Bool { let r = note(a, "a") || note(b, "b"); return r }
        static func chain(_ a: Bool, _ b: Bool, _ c: Bool) -> Bool {
            let r = note(a, "a") && note(b, "b") && note(c, "c")
            return r
        }
        static func mixed(_ a: Bool, _ b: Bool, _ c: Bool) -> Bool {
            let r = note(a, "a") || note(b, "b") && note(c, "c") || !a
            return r
        }
        static func inClosure(_ xs: [Int], _ limit: Int) -> [Int] {
            xs.filter { value in
                value > limit && value != 7
            }
        }
        static func sum(_ a: Int, _ b: Int, _ c: Int) -> Int { let r = a + b * c - (a - 1) % 5; return r }
        static func ratio(_ a: Double, _ b: Double) -> Double { let r = (a * 2 + 1) / b; return r }
        static func wrap(_ a: UInt8, _ b: UInt8) -> UInt8 { let r = a &+ b; return r }
        static func width(_ a: CGFloat, _ n: Int) -> CGFloat { let r = a * CGFloat(n - 1); return r }
        static func label(_ name: String, _ n: Int) -> String { "<" + name + ">" + "\\(n + 1)" }
        static func check(_ x: Int?) throws -> Int { if let x { return x }; struct Missing: Error {}; throw Missing() }
        static func throwing(_ x: Int?) throws -> Bool { let r = try check(x) > 3 && check(x) < 9; return r }
        static func multiline(_ a: Int, _ b: Int) -> Bool {
            let r = a > 0 // positive
                && b > 0
            return r
        }
    }
    """, calls: """
    for a in [true, false] { for b in [true, false] {
        print(Subject.both(a, b), Subject.either(a, b), Subject.multiline(a ? 1 : 0, b ? 1 : 0))
        for c in [true, false] { print(Subject.chain(a, b, c), Subject.mixed(a, b, c)) }
    } }
    print(Subject.inClosure([1, 2, 3, 7, 8], 2), Subject.sum(9, 2, 3), Subject.ratio(3, 2), Subject.wrap(250, 10))
    print(Subject.width(2.5, 4), Subject.label("x", 3))
    for x in [nil, 3, 5, 9] as [Int?] { print((try? Subject.throwing(x)) as Any) }
    """)
    defer { fixture.remove() }
    for candidate in fixture.candidates {
        #expect(fixture.result.variants[candidate.id] != nil, "\(candidate.line): \(candidate.rule) \(candidate.before) -> \(candidate.after) \(candidate.schemaIneligibleReason ?? "")")
    }
    try await fixture.build()
    let same = try fixture.compareAll()
    #expect(same.count * 4 < fixture.candidates.count, "The calls tell too few edits apart to prove anything")
}

@Test func switchedOptionalsCollectionsAndGuardsMatchTheSameEditsInTheSource() async throws {
    let fixture = try ParityFixture(subject: """
    import Foundation
    enum Subject {
        struct Item { var name: String?; var size: Int }
        enum Failure: Error { case small(Int), odd }
        static func make(_ x: Int?) -> Int? { print("make"); return x }
        static func fallback(_ x: Int?) -> Int { let r = make(x) ?? make(7) ?? -1; return r }
        static func plain(_ x: Int?, _ y: Int?) -> Int? { let r = x ?? y; return r }
        static func name(_ item: Item?) -> String { let r = item?.name ?? "none"; return r + "!" }
        static func isMissing(_ x: Int?) -> Bool { let r = x == nil; return r }
        static func isPresent(_ x: Int?) -> Bool { let r = x != nil; return r }
        static func smaller(_ a: Int, _ b: Int) -> Int { min(a, b) }
        static func widest(_ a: Double, _ b: Double, _ c: Double) -> Double { Swift.max(a, b, c) }
        static func range(_ xs: [Int]) -> Int { (xs.max() ?? 0) - (xs.min() ?? 0) }
        static func longest(_ xs: [String]) -> String? { xs.max(by: { $0.count < $1.count }) }
        static func ends(_ xs: [Int]?) -> String { "\\(xs?.first?.description ?? "-")\\(xs?.last { $0 > 1 } ?? 0)" }
        static func trimmed(_ xs: [Int]) -> [Int] { Array(xs.dropFirst().prefix(2)) }
        static func queue(_ xs: [Int]) -> [Int] {
            var xs = xs
            guard !xs.isEmpty else { return [] }
            xs.removeFirst()
            let last = xs.isEmpty ? 0 : xs.removeLast()
            xs.sort()
            return xs + [last]
        }
        static func order(_ xs: [Int]) -> [[Int]] {
            [xs.sorted(), xs.sorted(by: >), xs.sorted { $0 % 3 < $1 % 3 }, xs.sorted(by: { a, b in
                let x = a / 2
                return x < b / 2
            })]
        }
        static func quantified(_ xs: [Int]) -> [Bool] {
            [xs.allSatisfy { $0 > 2 }, xs.contains { $0 > 2 }, xs.contains(where: { $0 == 3 }), xs.allSatisfy(positive)]
        }
        static func positive(_ x: Int) -> Bool { x > 0 }
        static func loops(_ n: Int) -> [Int] {
            var out: [Int] = []
            for i in 0..<n { out.append(i * i) }
            for i in 1...max(1, n) where i != 2 { out.append(i) }
            let squares = (0..<n).map { $0 + 1 }
            return out + squares + Array(0..<n)
        }
        static func slice(_ xs: [Int]) -> [Int] { Array(xs[1..<3]) }
        static func absent(_ xs: [Int]) -> Int? {
            if xs.isEmpty { return nil }
            return xs.count
        }
        static func gate(_ xs: [Int], _ on: Bool) -> String {
            guard on else { return "off" }
            guard xs.count > 1, on || xs.isEmpty else { return "short" }
            if xs.count > 3 { return "long" }
            var total = 0
            for x in xs {
                if x == 2 { continue }
                total += x
            }
            return "total \\(total)"
        }
        static func parse(_ x: Int) throws -> Int {
            if x < 0 { throw Failure.small(x) }
            return x
        }
        static func recovered(_ x: Int) throws -> Int {
            do { return try parse(x) } catch { return -1 }
        }
        static func named(_ x: Int) throws -> Int {
            do { return try parse(x) } catch let failure as Failure {
                print("failed", failure)
                return -2
            }
        }
        static func flags(_ x: Int) -> Bool { if x > 3 { return true }; return false }
        static func later(_ x: Int?) async -> Int { await fetch(x) ?? 5 }
        static func fetch(_ x: Int?) async -> Int? { x }
    }
    """, calls: """
    func show(_ value: @autoclosure () throws -> Any) { do { print(try value()) } catch { print("threw") } }
    for x in [nil, 4] as [Int?] {
        show(Subject.fallback(x)); show(Subject.isMissing(x)); show(Subject.isPresent(x)); print(await Subject.later(x))
        show(Subject.plain(x, 9) as Any); show(Subject.plain(x, nil) as Any)
    }
    show(Subject.name(nil)); show(Subject.name(.init(name: "a", size: 1)))
    show(Subject.smaller(2, 5)); show(Subject.widest(1, 3, 2)); show(Subject.longest(["a", "bcd", "ef"]) as Any)
    show(Subject.ends([3, 1, 2])); show(Subject.ends(nil))
    for xs in [[], [5], [4, 9, 2], [1, 2, 3, 8, 5]] as [[Int]] {
        show(Subject.range(xs)); show(Subject.trimmed(xs)); show(Subject.queue(xs)); show(Subject.order(xs))
        show(Subject.quantified(xs)); show(Subject.absent(xs) as Any); show(Subject.gate(xs, true)); show(Subject.gate(xs, false))
    }
    show(Subject.loops(3)); show(Subject.slice([1, 2, 3, 4]))
    for x in [-1, 4] { show(try Subject.recovered(x)); show(try Subject.named(x)); show(Subject.flags(x)) }
    """)
    defer { fixture.remove() }
    for candidate in fixture.candidates {
        #expect(fixture.result.variants[candidate.id] != nil, "\(candidate.line): \(candidate.rule) \(candidate.before) -> \(candidate.after) \(candidate.schemaIneligibleReason ?? "")")
    }
    try await fixture.build()
    let same = try fixture.compareAll()
    #expect(same.count * 4 < fixture.candidates.count, "The calls tell too few edits apart to prove anything")
}

/// Pairwise combinations (PICT) of operator, operand type, effect and its side, place, grouping, and layout.
private let switchingRows = """
    and Int none left binding alone oneLine
    and Int call right condition chain multiLine
    or Int throws right returned chain oneLine
    coalesce Int call right returned chain oneLine
    coalesce Int async left binding alone oneLine
    plus UInt8 none left returned alone oneLine
    plus Double call right closure grouped multiLine
    less Int none left condition alone oneLine
    extreme Double throws right argument chain oneLine
    times UInt8 call left argument alone multiLine
    coalesce Int throws left argument grouped multiLine
    plus Double async left argument chain multiLine
    times UInt8 throws right closure grouped oneLine
    or Int throws right argument alone multiLine
    extreme Double none left closure alone multiLine
    and Int throws right returned grouped multiLine
    times UInt8 async right returned chain oneLine
    remainder UInt8 call right binding grouped multiLine
    plus Double throws right binding chain oneLine
    extreme UInt8 async left returned grouped multiLine
    extreme Int call left binding grouped oneLine
    less Double throws right closure grouped multiLine
    less UInt8 none left returned grouped multiLine
    coalesce Int none left closure chain oneLine
    or Int none left binding grouped multiLine
    less Int call right argument grouped oneLine
    or Int throws left condition grouped multiLine
    or Int call left closure chain multiLine
    remainder Int none left closure chain oneLine
    remainder UInt8 async right argument alone oneLine
    less UInt8 async left condition grouped oneLine
    and Int none left argument chain multiLine
    remainder Int throws right returned grouped oneLine
    or Int async left condition chain oneLine
    less Int throws right binding alone oneLine
    plus Int throws right closure grouped oneLine
    less Double async left condition alone multiLine
    times Int none left binding alone oneLine
    and Int call right closure alone multiLine
    and Int async left returned chain multiLine
    times Double throws left returned grouped oneLine
    """

/// Writes one function and its calls for a row of `switchingRows`.
private func switchingCase(_ index: Int, _ row: [String]) -> (function: String, calls: String) {
    let (operation, type, effect, side, place, shape, layout) = (row[0], row[1], row[2], row[3], row[4], row[5], row[6])
    let isLogical = ["and", "or"].contains(operation)
    let isOptional = operation == "coalesce"
    let result = isLogical || operation == "less" ? "Bool" : type
    let helper = ["none": "", "call": "log", "throws": "may", "async": "later"][effect]!
    let prefix = ["throws": "try ", "async": "await "][effect] ?? ""
    let last = shape == "alone" && !isOptional ? "b" : "c"
    func operand(_ name: String) -> String {
        !helper.isEmpty && name == (side == "left" ? "a" : last) ? "\(helper)(\(name))" : name
    }
    let (a, b, c) = (operand("a"), operand("b"), operand("c"))
    let gap = layout == "multiLine" ? " // note\n            " : " "
    let expression: String
    if operation == "extreme" {
        expression = ["alone": "min(\(a),\(gap)\(b))", "chain": "min(\(a), \(b),\(gap)\(c))", "grouped": "min(\(a),\(gap)max(\(b), \(c)))"][shape]!
    } else {
        let sign = ["and": "&&", "or": "||", "less": "<", "plus": "+", "times": "*", "remainder": "%", "coalesce": "??"][operation]!
        let join = "\(gap)\(sign) "
        switch (shape, operation) {
        case ("alone", "coalesce"): expression = a + join + c
        case ("alone", _): expression = a + join + b
        case ("chain", _): expression = a + join + b + join + c
        case ("grouped", "less"): expression = "(\(a)\(join)\(b)) == (b < \(c))"
        case ("grouped", "coalesce"): expression = "(\(a)\(join)\(b)) ?? \(c)"
        default: expression = "\(a)\(join)(\(b) \(sign) \(c))"
        }
    }
    let body = switch place {
    case "binding": "let r = \(prefix)\(expression)\n        return r"
    case "returned": "return \(prefix)\(expression)"
    case "argument": "return \(prefix)same(\(expression))"
    case "closure": "return \(prefix)[0].map { _ in \(prefix)\(expression) }[0]"
    default: "if \(prefix)\(expression) { return true }\n        return false"
    }
    let input = isLogical ? "Bool" : isOptional ? "Int?" : type
    let effects = ["throws": " throws", "async": " async"][effect] ?? ""
    let function = """
        static func r\(index)(_ a: \(input), _ b: \(input), _ c: \(isOptional ? "Int" : input))\(effects) -> \(result) {
            \(body)
        }

    """
    let values = isLogical ? "[(true, true, true), (true, true, false), (true, false, true), (false, true, true), (false, true, false), (false, false, true), (false, false, false)] as [(Bool, Bool, Bool)]"
        : isOptional ? "[(1, 2, 3), (nil, 2, 3), (nil, nil, 3), (1, nil, 3)] as [(Int?, Int?, Int)]"
        : operation == "remainder" ? "[(11, 7, 4), (9, 8, 5)] as [(\(type), \(type), \(type))]"
        : "[(9, 3, 2), (8, 2, 1)\(operation == "less" || operation == "extreme" ? ", (1, 2, 3), (4, 4, 4), (2, 5, 1)" : "")] as [(\(type), \(type), \(type))]"
    let call = "Subject.r\(index)(a, b, c)"
    let shown = effect == "throws" ? "do { print(\(index), try \(call)) } catch { print(\(index), \"threw\") }"
        : "print(\(index), \(effect == "async" ? "await " : "")\(call))"
    return (function, "for (a, b, c) in \(values) { \(shown) }\n")
}

// The copies for the comparison grow with the square of the rows, so the rows are spread over several programs.
@Test(arguments: 0..<7) func switchingMatrixMatchesTheSameEditsInTheSource(part: Int) async throws {
    let all = switchingRows.split(separator: "\n").map { $0.split(separator: " ").map(String.init) }
    #expect(all.count == 41 && all.allSatisfy { $0.count == 7 })
    let rows = stride(from: part, to: all.count, by: 7).map { all[$0] }
    let cases = rows.enumerated().map { switchingCase($0.offset, $0.element) }
    let subject = """
    enum Subject {
        struct Stop: Error {}
        static func log<T>(_ value: T) -> T { print("eval", value); return value }
        static func may<T>(_ value: T) throws -> T { print("may", value); if "\\(value)" == "5" { throw Stop() }; return value }
        static func later<T: Sendable>(_ value: T) async -> T { print("later", value); return value }
        static func same<T>(_ value: T) -> T { value }
    \(cases.map(\.function).joined())
    }
    """
    let fixture = try ParityFixture(subject: subject, calls: cases.map(\.calls).joined())
    defer { fixture.remove() }
    let lines = subject.split(separator: "\n", omittingEmptySubsequences: false)
    for (index, row) in rows.enumerated() {
        let start = try #require(lines.firstIndex { $0.contains("static func r\(index)(") }) + 1
        let end = lines[start...].firstIndex { $0.hasPrefix("    }") || $0 == "        }" }.map { $0 + 1 } ?? lines.count
        let rule = ["and": "logical-operator", "or": "logical-operator", "less": "comparison-boundary", "extreme": "extreme-swap",
                    "coalesce": "null-fallback"][row[0]] ?? "arithmetic-operator"
        let own = fixture.candidates.filter { (start...end).contains($0.line) && $0.rule == rule }
        // The unwrapped value of `let r = await x ?? y` has no written type and cannot be compared in a synchronous closure.
        let needsSource = row[0] == "coalesce" && row[2] == "async" && row[4] == "binding"
        let missing = own.filter { fixture.result.variants[$0.id] == nil }
        #expect(!own.isEmpty && missing.count == (needsSource ? 1 : 0), "\(row)")
        #expect(missing.allSatisfy { $0.after.contains("!") }, "\(row) \(missing.map(\.after))")
    }
    try await fixture.build()
    let same = try fixture.compareAll()
    print("switching matrix \(part): \(fixture.result.variants.count) of \(fixture.candidates.count) edits switched, \(same.count) without a difference")
    #expect(same.count * 2 < fixture.candidates.count)
}

@Test func defaultProfileCoversEveryRequiredGroup() throws {
    let candidates = try broadScan("""
    func logic(_ a: Bool, _ b: Bool) -> Bool { a && !b }
    func math(_ a: Int, _ b: Int) -> Int { a + b * 3 - a / 2 % 5 }
    func extremes(_ xs: [Int]) -> Int { max(xs.min() ?? 0, 3) }
    func order(_ xs: [Int]) -> [Int] { xs.sorted() }
    func all(_ xs: [Int]) -> Bool { xs.allSatisfy { $0 > 0 } }
    func end(_ xs: [Int]) -> Int? { return xs.first }
    func present(_ x: Int?) -> Bool { x == nil }
    func gate(_ on: Bool) -> Bool {
        guard on else { return false }
        return true
    }
    func recover() throws -> Int {
        do { return try load() } catch { return 0 }
    }
    """)
    #expect(edits(candidates, "logical-operator") == ["&& -> ||"])
    #expect(edits(candidates, "logical-operand") == ["a && !b -> (!b)", "a && !b -> (a)"])
    #expect(edits(candidates, "remove-not") == ["!b -> (b)"])
    #expect(edits(candidates, "arithmetic-operator") == ["+ -> -", "* -> /", "- -> +", "/ -> *", "% -> /"])
    #expect(edits(candidates, "extreme-swap") == ["max -> min", "min -> max"])
    #expect(edits(candidates, "null-fallback") == ["xs.min() ?? 0 -> (0)", "xs.min() ?? 0 -> (xs.min())!"])
    #expect(edits(candidates, "sort-order") == ["sorted() -> sorted(by: >)"])
    #expect(edits(candidates, "quantifier-swap") == ["allSatisfy -> contains"])
    #expect(edits(candidates, "sequence-end") == ["first -> last"])
    #expect(edits(candidates, "optional-empty") == ["xs.first -> nil"])
    #expect(edits(candidates, "comparison-negation") == ["> -> <=", "== -> !="])
    #expect(edits(candidates, "guard-outcome") == ["on -> true"])
    #expect(edits(candidates, "condition-negation") == ["on -> !(on)"])
    #expect(edits(candidates, "boolean-literal") == ["false -> true", "true -> false"])
    #expect(edits(candidates, "catch-path") == ["{ return 0 } -> { throw error }"])
    #expect(candidates.allSatisfy { $0.schema != nil })
}

@Test func defaultProfileIsPartOfFullWithTheSameIDs() throws {
    let source = try String(contentsOf: URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/TMTCore/Selection.swift"), encoding: .utf8)
    let targeted = try broadScan(source)
    let full = try broadScan(source, full: true)
    #expect(!targeted.isEmpty && targeted.count < full.count)
    #expect(Set(targeted.map(\.id)).isSubset(of: Set(full.map(\.id))))
    #expect(Set(full.map(\.id)).count == full.count)
    #expect(Set(targeted.map(\.rule)).isSubset(of: Scanner.defaultRules))
}

@Test func arithmeticLeavesOutNeutralOperandsAndJoinedText() throws {
    let source = """
    func f(_ x: Int, _ name: String, _ xs: [Int], _ y: Double) -> Any {
        let title = "a"
        return [x + 0, x - 0, x * 1, x / 1, y * 1.0, name + "b", title + name, xs + [1], String(x) + name, x + 2, 0 * x, y + 0.0, y - 0, 0 * y]
    }
    """
    // `-0.0 + 0.0` is `0.0`, and `0 / 0` stops the program or is not a number.
    #expect(try broadScan(source).filter { $0.rule == "arithmetic-operator" }.map { map(source, $0) } == ["x + 2", "0 * x", "y + 0.0", "y - 0", "0 * y"])
    #expect(try broadScan("func + (a: Int, b: Int) -> Int { 7 }\nfunc f(_ x: Int) -> Int { x + 0 }").contains { $0.rule == "arithmetic-operator" })
    let mixed = try broadScan(#"func mixed(_ a: Int, _ b: Int, label: String) -> Bool { a + b > 0 && label != "" }"#)
    #expect(edits(mixed, "arithmetic-operator") == ["+ -> -"])
    // The full profile still has them.
    #expect(try broadScan(source, full: true).filter { $0.rule == "arithmetic-operator" }.count == 28)
}

/// The operand, the operator, and the operand of an arithmetic edit in a list of short expressions.
private func map(_ source: String, _ candidate: Candidate) -> String {
    let bytes = Array(source.utf8)
    let start = bytes[..<candidate.start].lastIndex { $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: ",") }! + 1
    let end = bytes[candidate.end...].firstIndex { $0 == UInt8(ascii: "]") || $0 == UInt8(ascii: ",") }!
    return String(decoding: bytes[start..<end], as: UTF8.self).trimmingCharacters(in: .whitespaces)
}

@Test func placesWithoutARuntimeKeepNoSwitch() throws {
    let candidates = try broadScan("""
    @inlinable public func open(_ a: Int, _ b: Int) -> Int { let r = a + b; return r }
    func defaults(_ a: Int = 1 + 2) -> Int { a }
    func matches(_ a: Int, _ b: Int) -> Bool { switch a { case b - 1 where b > 3: return true; default: return false } }
    """)
    func schema(_ line: Int, _ rule: String) throws -> SchemaSite? {
        try #require(candidates.first { $0.line == line && $0.rule == rule }).schema
    }
    #expect(try schema(1, "arithmetic-operator") == nil)
    #expect(try schema(2, "arithmetic-operator") == nil)
    #expect(try schema(3, "arithmetic-operator") == nil)
    #expect(try schema(3, "comparison-boundary") != nil)
}

@Test func conditionalCompilationConditionsHaveNoEdits() throws {
    let candidates = try broadScan("""
    #if canImport(Unknown) && !SOME_FLAG
    func a(_ x: Int, _ y: Int) -> Int { x + y }
    #endif
    """, full: true)
    #expect(!candidates.isEmpty)
    #expect(candidates.allSatisfy { $0.line == 2 })
}

@Test func guardEditsNeedAWayOn() throws {
    let candidates = try broadScan("""
    func f(_ x: Int?, _ bad: Bool) -> Int {
        guard let x else { return 0 }
        guard x > 0, !bad else { return 1 }
        guard x < 100 else { fatalError() }
        if bad { return 2 }
        if x == 5 { print(x) }
        for _ in 0..<x { if bad { break } }
        return 3
    }
    """)
    let outcomes = candidates.filter { $0.rule == "guard-outcome" }
    #expect(outcomes.map(\.line) == [3, 5])
    #expect(outcomes.map(\.before) == ["x > 0, !bad", "{ return 2 }"])
    #expect(outcomes.map(\.after) == ["true", "{}"])
}

@Test func catchEditsNeedAThrowingFunction() throws {
    let candidates = try broadScan("""
    enum E: Error { case a }
    func plain() { do { try g() } catch { print(error) } }
    func typed() throws(E) { do { try g() } catch { print(error) } }
    func open() throws { do { try g() } catch E.a { print(1) } catch let e as E { print(e) } catch { print(error) } }
    func again() throws { do { try g() } catch { print(1); throw error } }
    func nested() throws { run { do { try g() } catch { print(1) } } }
    """)
    #expect(edits(candidates, "catch-path") == ["{ print(e) } -> { throw e }", "{ print(error) } -> { throw error }"])
}

@Test func formerRuleNamesStillSelectAndSuppress() throws {
    let source = """
    func a(_ x: Int?) -> Int {
        // tmt:ignore[nil-coalescing-fallback] covered elsewhere
        x ?? 1
    }
    func b(_ xs: [Int]) -> Int? { return xs.first } // tmt:ignore[method-alternative:last]
    """
    let candidates = try broadScan(source)
    let fallback = try #require(candidates.first { $0.rule == "null-fallback" && $0.after == "(1)" })
    #expect(fallback.suppression == "covered elsewhere")
    #expect(fallback.belongs(toRule: "nil-coalescing-fallback") && fallback.belongs(toRule: "null-fallback"))
    #expect(fallback.legacyID != nil && fallback.legacyID != fallback.id)
    let force = try #require(candidates.first { $0.rule == "null-fallback" && $0.after == "(x)!" })
    #expect(force.suppression == nil)
    #expect(try #require(candidates.first { $0.rule == "sequence-end" }).suppression != nil)

    let entry = BaselineEntry(id: fallback.legacyID!, file: "Subject.swift", line: 3, rule: "nil-coalescing-fallback",
                              before: fallback.before, after: fallback.after, reason: "known")
    var config = Configuration(project: URL(fileURLWithPath: "/tmp"), swift: broadDriver)
    config.baselineEntries = [entry.id: entry]
    let result = Campaign.applyBaselineWithWarning(Finding(fallback, .survivor, "replayed", nil), config: config)
    #expect(result.finding.status == .suppressed && result.warning == nil)
}

@Test func ruleListingNamesEveryRuleOnce() {
    let lines = RuleCatalogue.listing.split(separator: "\n")
    let names = lines.compactMap { $0.split(separator: " ").first.map(String.init) }
    #expect(names.count == lines.count)
    #expect(Set(names).count == names.count)
    #expect(Set(names).union(["nil-coalescing-fallback"]) == Scanner.knownRules)
    for rule in ["comparison-boundary", "integer-threshold", "comparison-margin", "comparison-negation", "logical-operator",
                 "logical-operand", "arithmetic-operator", "extreme-swap", "sort-order", "quantifier-swap", "sequence-end",
                 "null-fallback", "optional-empty", "catch-path", "guard-outcome"] {
        #expect(Scanner.defaultRules.contains(rule), "\(rule)")
    }
    #expect(Scanner.comparisonRules.isSubset(of: Scanner.defaultRules))
}

@Test func compilerErrorsNarrowThePlanToTheSmallestPart() throws {
    let source = """
    func join(_ a: Text, _ b: Text, _ n: Int) -> Text { let r = a + b; return n + 1 > 3 ? r : a }
    """
    let candidates = try broadScan(source)
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let lane = Lane(root: folder, checkout: folder, project: folder, build: folder)
    try source.write(to: folder.appendingPathComponent("Subject.swift"), atomically: true, encoding: .utf8)
    let sources = ["Subject.swift": SourceFile(path: "Subject.swift", text: source)]
    let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
    let join = try #require(candidates.first { $0.rule == "arithmetic-operator" })

    func diagnostic(_ file: EmittedFile, at offset: Int, _ message: String) -> CompilerDiagnostic {
        let place = file.map.location(offset)
        return CompilerDiagnostic(file: "Subject.swift", line: place.line, column: place.byte, message: message)
    }
    var plan = SwitchingPlan()
    let first = try Instrumentation.applyDetailed(candidates: candidates, sources: sources, to: lane, plan: plan)
    let file = try #require(first.files["Subject.swift"])
    let site = try #require(file.sites.first { $0.site == join.schema })

    // 1. The operands do not fit the generic function: the site changes its form and keeps its edit.
    let unfit = diagnostic(file, at: site.range.lowerBound + 20, "static method 'additive' requires that 'Text' conform to 'AdditiveArithmetic'")
    let changed1 = plan.absorb([unfit], emitted: first.files, candidates: byID)
    #expect(changed1)
    #expect(plan.writtenSites["Subject.swift"] == [site.site])
    let second = try Instrumentation.applyDetailed(candidates: candidates, sources: sources, to: lane, plan: plan)
    #expect(second.variants[join.id] != nil)

    // 2. The replacement does not fit next to the original expression. That can be the type they share, so the next build checks
    // the replacement on its own, and the edit is not switched meanwhile.
    let alternative = try #require(second.files["Subject.swift"]?.alternatives.first { $0.id == join.id })
    let missing = diagnostic(second.files["Subject.swift"]!, at: alternative.range.lowerBound + 2,
                             "binary operator '-' cannot be applied to two 'Text' operands")
    let changed2 = plan.absorb([missing], emitted: second.files, candidates: byID)
    #expect(changed2)
    #expect(plan.nonViable.isEmpty && plan.probedIDs == [join.id] && plan.excludedSites.isEmpty && plan.droppedIDs.isEmpty)
    let third = try Instrumentation.applyDetailed(candidates: candidates, sources: sources, to: lane, plan: plan)
    #expect(third.variants[join.id] == nil)
    let probe = try #require(third.files["Subject.swift"]?.probes.first { $0.id == join.id })

    // 3. The same errors again change nothing, so the caller stops retrying.
    let changed3 = plan.absorb([missing], emitted: second.files, candidates: byID)
    #expect(!changed3)

    // 4. On its own the replacement is rejected as well: only this edit goes, with the verdict of the compiler.
    var other = plan
    let rejected = diagnostic(third.files["Subject.swift"]!, at: probe.range.lowerBound + 2, missing.message)
    let changed4 = plan.absorb([rejected], emitted: third.files, candidates: byID)
    #expect(changed4)
    #expect(plan.nonViable[join.id] != nil && plan.excludedSites.isEmpty && plan.droppedIDs.isEmpty)
    let fourth = try Instrumentation.applyDetailed(candidates: candidates, sources: sources, to: lane, plan: plan)
    #expect(Set(fourth.variants.keys) == Set(first.variants.keys).subtracting([join.id]))
    #expect(fourth.files["Subject.swift"]?.probes.isEmpty == true)
    // Any other error in the probe is no verdict.
    let changed5 = other.absorb([diagnostic(third.files["Subject.swift"]!, at: probe.range.lowerBound + 2, "ambiguous use of operator '-'")],
                                emitted: third.files, candidates: byID)
    #expect(changed5 && other.nonViable.isEmpty && other.droppedIDs == [join.id])

    // The compiler has a second wording for the same fact.
    #expect(SwitchingPlan.rejects(join, message: "referencing operator function '-' on 'FloatingPoint' requires that 'Text' conform to 'FloatingPoint'"))
    let end = try #require(try broadScan("func f(_ xs: [Int]) -> Int? { xs.first }").first { $0.rule == "sequence-end" })
    #expect(SwitchingPlan.rejects(end, message: "referencing property 'last' on 'Slice' requires that 'Text' conform to 'BidirectionalCollection'"))
    #expect(!SwitchingPlan.rejects(join, message: "referencing operator function '+' on 'FloatingPoint' requires that 'Text' conform to 'FloatingPoint'"))

    // 5. No type is an exception. Another module can declare `-` for strings.
    for type in ["String", "[Double]"] {
        var direct = SwitchingPlan()
        let text = diagnostic(file, at: site.range.lowerBound + 20, "static method 'additive' requires that '\(type)' conform to 'AdditiveArithmetic'")
        let changed = direct.absorb([text], emitted: first.files, candidates: byID)
        #expect(changed && direct.nonViable.isEmpty && direct.writtenSites["Subject.swift"] == [site.site])
    }
}

@Test func obviousTypeMismatchesAreSettledBeforeTheFirstBuild() throws {
    let candidates = try broadScan("""
    func a(_ xs: [String], _ on: Bool) -> [String] { xs.dropLast() + (on ? ["x"] : []) }
    func b(_ key: Any, _ on: Bool) -> String { name(key) + (on ? ":s" : "") }
    func c(_ key: Any, _ x: String?) -> String { name(key) + (x ?? "none") }
    func d(_ n: Int, _ on: Bool, _ x: Int?) -> Int { n + (on ? 2 : 3) + (x ?? 4) }
    func e(_ p: P, _ q: P) -> Bool { let r = (p.x, p.y) < (q.x, q.y); return r }
    """)
    #expect(candidates.filter { $0.rule == "arithmetic-operator" }.map(\.line) == [4, 4])
    let tuple = candidates.filter { $0.line == 5 }
    #expect(!tuple.isEmpty && tuple.allSatisfy { $0.schema?.resolvedKind == .choice })
}

@Test func followingErrorsDoNotCostASite() throws {
    let source = "func f(_ a: Text, _ b: Text) -> Bool { let r = a + b; let q = r.state != .off; return q }\n"
    let candidates = try broadScan(source)
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    try source.write(to: folder.appendingPathComponent("Subject.swift"), atomically: true, encoding: .utf8)
    let applied = try Instrumentation.applyDetailed(candidates: candidates, sources: ["Subject.swift": SourceFile(path: "Subject.swift", text: source)],
        to: Lane(root: folder, checkout: folder, project: folder, build: folder))
    let file = try #require(applied.files["Subject.swift"])
    let byID = Dictionary(uniqueKeysWithValues: candidates.map { ($0.id, $0) })
    let sum = try #require(file.sites.first { $0.site.resolvedKind == .additive })
    let state = try #require(file.sites.first { $0.site.resolvedKind != .additive })
    func diagnostic(_ offset: Int, _ message: String) -> CompilerDiagnostic {
        let place = file.map.location(offset)
        return CompilerDiagnostic(file: "Subject.swift", line: place.line, column: place.byte, message: message)
    }
    let cause = diagnostic(sum.range.lowerBound + 1, "static method 'additive' requires that 'Text' conform to 'AdditiveArithmetic'")
    let effect = diagnostic(state.range.lowerBound + 1, "cannot infer contextual base in reference to member 'off'")
    var plan = SwitchingPlan()
    let changed = plan.absorb([effect, cause], emitted: applied.files, candidates: byID)
    #expect(changed)
    #expect(plan.writtenSites["Subject.swift"] == [sum.site] && plan.excludedSites.isEmpty && plan.droppedIDs.isEmpty)
    // Alone, the message is about this site.
    var alone = SwitchingPlan()
    let changedAlone = alone.absorb([effect], emitted: applied.files, candidates: byID)
    #expect(changedAlone)
    #expect(alone.writtenSites["Subject.swift"] == [state.site])
}

/// A chain of this length needs gigabytes in the type checker when its operators become nested calls.
@Test func longLogicalChainsBecomeStatements() async throws {
    let terms = (0..<20).map { $0 % 2 == 0 ? "c == \($0)" : "(c >= \($0 * 10) && c <= \($0 * 10 + 5))" }
    let fields = 0..<16
    let subject = """
    enum Subject {
        static func known(_ c: Int) -> Bool {
            return \(terms.joined(separator: " // next\n                || "))
        }
        struct Record {
            \(fields.map { "var f\($0) = \($0)" }.joined(separator: "; "))
        }
        static func same(_ a: Record, _ b: Record) -> Bool { let r = \(fields.map { "a.f\($0) == b.f\($0)" }.joined(separator: " && ")); return r }
        static func mixed(_ c: Int) -> Int { if \((0..<14).map { "c == \($0)" }.joined(separator: " || ")) && c != 3 { return 1 }; return 0 }
    }
    """
    // A program with a copy of the subject for every edit would be too large, so a sample is compared.
    let fixture = try ParityFixture(subject: subject, calls: """
    for c in -1...200 { print(Subject.known(c), Subject.mixed(c)) }
    var other = Subject.Record()
    print(Subject.same(.init(), other)); other.f3 = -1; print(Subject.same(.init(), other))
    other = .init(); other.f15 = -1; print(Subject.same(.init(), other))
    """, step: 4)
    defer { fixture.remove() }
    let candidates = try broadScan(subject)
    #expect(fixture.result.variants.count == candidates.count)
    let chain = candidates.filter { $0.rule == "logical-operator" && $0.before == "||" }
    #expect(chain.count == 19 + 13 && chain.allSatisfy { $0.schema?.resolvedKind == .chain })
    #expect(candidates.filter { $0.line == 4 && $0.rule == "logical-operator" && $0.before == "&&" }.allSatisfy { $0.schema?.resolvedKind == .shortCircuit })
    try await fixture.build()
    let same = try fixture.compareAll()
    print("long chains: \(fixture.candidates.count) of \(candidates.count) edits compared, \(same.count) without a difference")
}

private func package(_ name: String, source: String, tests: String, tools: String = "6.0", settings: String = "") throws -> URL {
    let root = try temporaryFolder()
    let fm = FileManager.default
    try fm.createDirectory(at: root.appendingPathComponent("Sources/\(name)"), withIntermediateDirectories: true)
    try fm.createDirectory(at: root.appendingPathComponent("Tests/\(name)Tests"), withIntermediateDirectories: true)
    try """
    // swift-tools-version: \(tools)
    import PackageDescription
    let package = Package(name: "\(name)", targets: [
        .target(name: "\(name)"\(settings.isEmpty ? "" : ", swiftSettings: [\(settings)]")), .testTarget(name: "\(name)Tests", dependencies: ["\(name)"])
    ])
    """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try source.write(to: root.appendingPathComponent("Sources/\(name)/\(name).swift"), atomically: true, encoding: .utf8)
    try tests.write(to: root.appendingPathComponent("Tests/\(name)Tests/\(name)Tests.swift"), atomically: true, encoding: .utf8)
    return root
}

@Test func broadDefaultProfileRunsInOneBuildAndSkipsWhatNoTestReaches() throws {
    let project = try package("Shop", source: """
    public struct Text: Equatable { public var raw: String; public init(_ raw: String) { self.raw = raw } }
    public func + (a: Text, b: Text) -> Text { Text(a.raw + b.raw) }
    public func price(_ net: Int, _ tax: Int?) -> Int { net + (tax ?? 10) }
    public func shipping(_ weights: [Int], member: Bool) -> Int {
        guard !weights.isEmpty else { return 0 }
        if member && weights.allSatisfy({ $0 < 5 }) { return 0 }
        return min(weights.reduce(0) { $0 + $1 } * 2, 50)
    }
    public func join(_ a: Text, _ b: Text) -> Text { let joined = a + b; return joined }
    public func unused(_ a: Int, _ b: Int?) -> Int { max(a, b ?? 1) - 2 }
    """, tests: """
    import XCTest
    import Shop
    final class ShopTests: XCTestCase {
        func testPrice() { XCTAssertEqual(price(100, 5), 105) }
        func testShipping() {
            XCTAssertEqual(shipping([], member: false), 0)
            XCTAssertEqual(shipping([1, 2], member: true), 0)
            XCTAssertEqual(shipping([1, 9], member: true), 20)
            XCTAssertEqual(shipping([1, 2], member: false), 6)
        }
        func testJoin() { XCTAssertEqual(join(Text("a"), Text("b")), Text("ab")) }
    }
    """)
    defer { try? FileManager.default.removeItem(at: project) }
    var config = Configuration(project: project, swift: broadSwift)
    config.jobs = 2
    let report = try Campaign.run(config)
    func finding(_ line: Int, _ rule: String, _ after: String) throws -> Finding {
        try #require(report.findings.first { $0.candidate.line == line && $0.candidate.rule == rule && $0.candidate.after == after }, "\(line) \(rule) \(after)")
    }
    #expect(report.stats.sourceRuns == 0, "\(report.stats.sourceRoutes ?? [:])")
    #expect(try finding(3, "arithmetic-operator", "-").status == .killed)
    #expect(try finding(3, "null-fallback", "(10)").status == .killed)
    // No test passes nil. The probe settles this edit without a replay.
    #expect(try finding(3, "null-fallback", "(tax)!").status == .inputGap)
    #expect(try finding(3, "null-fallback", "(tax)!").evidence == "observed")
    #expect(try finding(5, "guard-outcome", "true").status != .unreached)
    #expect(try finding(6, "logical-operator", "||").status == .killed)
    #expect(try finding(6, "quantifier-swap", "contains(where: ").status == .killed)
    #expect(try finding(7, "extreme-swap", "max").status == .killed)
    // `-` does not exist for this type. The shared build says so, and no build of its own is spent on it.
    let missing = try finding(9, "arithmetic-operator", "-")
    #expect(missing.status == .nonViable && missing.evidence == "shared-build")
    let unused = report.findings.filter { $0.candidate.line == 10 }
    #expect(unused.count == 4)
    #expect(unused.allSatisfy { $0.status == .unreached && $0.evidence == "observed" })
    #expect(report.findings.allSatisfy { !$0.status.incomplete })

    // The same edits, built one by one from the source, end the same way.
    var audited = config
    audited.audit = true
    audited.deterministic = true
    audited.rules = ["arithmetic-operator", "null-fallback", "quantifier-swap", "extreme-swap", "guard-outcome"]
    audited.lines = [try SourceLines("Sources/Shop/Shop.swift:3-7")]
    let audit = try Campaign.run(audited)
    #expect(audit.findings.count >= 8)
    #expect(audit.stats.sourceRuns == audit.findings.count)
    #expect(audit.findings.allSatisfy { $0.status != .auditDisagreement }, "\(audit.findings.compactMap(\.detail))")
    // An audit compares two runs, so it never takes the verdict of the probes.
    #expect(audit.findings.allSatisfy { !$0.evidence.contains("observed") }, "\(audit.findings.map(\.evidence))")
}

@Test func commandLineListsRulesAndNarrowsToComparisons() throws {
    let binary = try builtCLI().path
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let listing = try execute(binary, ["--list-rules"], at: folder)
    #expect(listing.status == 0 && listing.output == RuleCatalogue.listing + "\n")
    let help = try execute(binary, ["--help"], at: folder)
    #expect(help.output.contains("--list-rules"))
    #expect(help.output.contains("unreached") && help.output.contains("input gaps"))

    let project = try package("Tiny", source: "public func f(_ a: Int, _ b: Int) -> Bool { a + b > 3 && !(a == b) }\n", tests: "\n")
    defer { try? FileManager.default.removeItem(at: project) }
    func rules(_ arguments: [String]) throws -> Set<String> {
        let output = try execute(binary, ["list", project.path, "--no-config", "--format", "json"] + arguments, at: folder)
        #expect(output.status == 0, "\(output.output)")
        return Set(output.output.matches(of: /"rule"\s*:\s*"([^"]+)"/).map { String($0.1) })
    }
    #expect(try rules([]) == ["comparison-boundary", "comparison-negation", "integer-threshold", "logical-operator",
                              "logical-operand", "remove-not", "arithmetic-operator"])
    let comparisons = Scanner.comparisonRules.sorted().flatMap { ["--rule", $0] }
    #expect(try rules(comparisons) == ["comparison-boundary", "comparison-negation", "integer-threshold"])
    #expect(try rules(["--exclude-rule", "arithmetic-operator", "--exclude-rule", "remove-not"]).isDisjoint(with: ["arithmetic-operator", "remove-not"]))
}

// MARK: - Places where a switched edit could differ from the edit in the source

/// Compiles instrumented code the way a module with these settings would.
private func typecheck(_ directory: URL, _ file: String, _ options: [String]) throws -> (status: Int32, output: String) {
    try execute(broadDriver, (broadDriver == "/usr/bin/env" ? ["swiftc"] : []) + ["-typecheck", "-parse-as-library"] + options + [file], at: directory)
}

private let isolationModes: [[String]] = {
    var modes = [["-swift-version", "5"], ["-swift-version", "6"]]
    #if compiler(>=6.2)
    modes += modes.map { $0 + ["-default-isolation", "MainActor"] }
    #endif
    return modes
}()

@Test func instrumentedCodeCompilesInEveryIsolationMode() throws {
    let body = """
        let sum = a + b * 2 % 7
        let pick = min(a, b) + max(a, b, 3)
        let name = text ?? "none"
        let same = a == b || !flag
        var total = 0
        for i in 0..<a { total += i }
        guard flag, a > 3 else { return 0 }
        do { total += try load(a) } catch { return -1 }
        return total + sum + pick + name.count + (same ? 1 : 0)
    """
    let names = ["plain", "free", "acting"]
    let subject = """
    nonisolated func load(_ a: Int) throws -> Int { a }
    func plain(_ a: Int, _ b: Int, _ flag: Bool, _ text: String?) throws -> Int {
    \(body)
    }
    nonisolated func free(_ a: Int, _ b: Int, _ flag: Bool, _ text: String?) throws -> Int {
    \(body)
    }
    @MainActor func acting(_ a: Int, _ b: Int, _ flag: Bool, _ text: String?) throws -> Int {
    \(body)
    }
    func later(_ a: Int, _ flag: Bool) async throws -> Bool { try await Task.detached { try load(a) + 1 > 3 && flag }.value }
    actor Counter { var n = 0; func add(_ k: Int) -> Bool { n += k; let r = n * 2 > 7 && k != 0; return r } }
    """
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let candidates = try broadScan(subject)
    let lane = Lane(root: folder, checkout: folder, project: folder, build: folder)
    try subject.write(to: folder.appendingPathComponent("Subject.swift"), atomically: true, encoding: .utf8)
    let result = try Instrumentation.applyDetailed(candidates: candidates,
        sources: ["Subject.swift": SourceFile(path: "Subject.swift", text: subject)], to: lane)
    #expect(result.variants.count > 20 * names.count)
    #expect(Set(result.variants.values.compactMap(\.candidate.schema?.resolvedKind)).isSuperset(of: [
        .ordering, .additive, .multiplicative, .remainder, .shortCircuit, .coalesce, .extreme, .flag, .steps, .guardPass, .rethrow
    ]))
    for mode in isolationModes {
        let output = try typecheck(folder, "Subject.swift", mode)
        #expect(output.status == 0 && !output.output.contains("warning:"), "\(mode)\n\(output.output)")
    }
}

#if compiler(>=6.2)
@Test func mainActorModulesStayInOneSharedBuild() throws {
    let project = try package("Screen", source: """
    public struct Meter {
        public var limit: Int
        public init(limit: Int) { self.limit = limit }
        public func rest(_ used: Int) -> Int { let rest = limit - used; return max(rest, 0) }
        public func total(_ xs: [Int]) -> Int { var sum = 0; for i in 0..<xs.count { sum += xs[i] }; return sum }
        nonisolated public static func half(_ n: Int) -> Int { let r = n / 2; return r }
    }
    """, tests: """
    import XCTest
    import Screen
    @MainActor final class ScreenTests: XCTestCase {
        func testMeter() {
            XCTAssertEqual(Meter(limit: 5).rest(3), 2)
            XCTAssertEqual(Meter(limit: 5).total([1, 2]), 3)
            XCTAssertEqual(Meter.half(8), 4)
        }
    }
    """, tools: "6.2", settings: ".defaultIsolation(MainActor.self)")
    defer { try? FileManager.default.removeItem(at: project) }
    var config = Configuration(project: project, swift: broadSwift)
    config.jobs = 2
    let report = try Campaign.run(config)
    #expect(report.findings.count >= 4)
    #expect(report.stats.sourceRuns == 0 && report.stats.builds == 2, "\(report.stats.sourceRoutes ?? [:])")
    #expect(report.findings.allSatisfy { !$0.status.incomplete && $0.status != .unreached })
}
#endif

/// A module of another package declares operators that the scan cannot see. One of them has another result type than `+`.
@Test func operatorsOfOtherModulesAreNotReportedAsNonViable() throws {
    let project = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: project) }
    func write(_ text: String, _ path: String) throws {
        let url = project.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    try write("""
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Signals", dependencies: [.package(path: "Vendor/Ops")], targets: [
        .target(name: "Signals", dependencies: ["Ops"]), .testTarget(name: "SignalsTests", dependencies: ["Signals"])
    ])
    """, "Package.swift")
    try write("""
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Ops", products: [.library(name: "Ops", targets: ["Ops"])], targets: [.target(name: "Ops")])
    """, "Vendor/Ops/Package.swift")
    try write("""
    public struct Text: Equatable, Sendable { public var raw: String; public init(_ raw: String) { self.raw = raw } }
    public func + (a: Text, b: Text) -> Text { Text(a.raw + b.raw) }
    public func - (a: [Double], b: [Double]) -> [Double] { zip(a, b).map { $0.0 - $0.1 } }
    public func - (a: String, b: String) -> Int { a.count - b.count }
    """, "Vendor/Ops/Sources/Ops/Ops.swift")
    try write("""
    import Ops
    public struct Signal { public var samples: [Double]; public var name: String; public var text = Text("t")
        public init(_ samples: [Double], _ name: String) { self.samples = samples; self.name = name } }
    public func mix(_ a: Signal, _ b: Signal) -> [Double] { let r = a.samples + b.samples; return r }
    public func label(_ a: Signal, _ b: Signal) -> String { let r = a.name + b.name; return "\\(r)" }
    public func text(_ a: Signal, _ b: Signal) -> String { let r = a.text + b.text; return r.raw }
    public func kind(_ x: Double?) -> String { let r = x ?? 0; return "\\(type(of: r))" }
    """, "Sources/Signals/Signals.swift")
    try write("""
    import XCTest
    import Signals
    final class SignalsTests: XCTestCase {
        func testAll() {
            let a = Signal([1, 2], "ab"), b = Signal([3, 4], "c")
            XCTAssertEqual(mix(a, b), [1, 2, 3, 4])
            XCTAssertEqual(label(a, b), "abc")
            XCTAssertEqual(text(a, b), "tt")
            XCTAssertEqual(kind(1.5), "Double")
            XCTAssertEqual(kind(nil), "Double")
        }
    }
    """, "Tests/SignalsTests/SignalsTests.swift")
    var config = Configuration(project: project, swift: broadSwift)
    config.jobs = 2
    config.rules = ["arithmetic-operator", "null-fallback"]
    let report = try Campaign.run(config)
    func finding(_ line: Int, _ after: String) throws -> Finding {
        try #require(report.findings.first { $0.candidate.line == line && $0.candidate.after == after }, "\(line) \(after)")
    }
    let samples = try finding(4, "-"), names = try finding(5, "-"), texts = try finding(6, "-")
    #expect(samples.status == .killed && samples.evidence == "replayed", "\(samples)")
    #expect(names.status == .killed && names.evidence.contains("source"), "\(names)")
    #expect(texts.status == .nonViable && texts.evidence == "shared-build", "\(texts)")
    // `(0)` alone is an `Int`. The shared build would give a `Double` and let the edit survive.
    let fallback = try finding(7, "(0)")
    #expect(fallback.status == .killed && fallback.routeReason == "inferred-type-differs", "\(fallback)")
    #expect(try finding(7, "(x)!").status == .killed)
}

@Test func missingEventsProveNothingWithoutAWorkingTrace() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    func observations(_ name: String, _ events: [String]) throws -> Observations {
        let trace = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: true)
        for event in events { FileManager.default.createFile(atPath: trace.appendingPathComponent(event).path, contents: nil) }
        return Observations(path: trace)
    }
    let none = try observations("none", [])
    let armed = try observations("armed", [Observations.readyMarker])
    let reached = try observations("reached", [Observations.readyMarker, "r-0_1"])
    #expect(!none.hasReachEvents && !armed.hasReachEvents && reached.hasReachEvents)
    #expect(!none.isUsable && armed.isUsable)

    var standard = Configuration(project: folder, swift: broadSwift)
    var deterministic = standard, conventional = standard, audited = standard
    deterministic.deterministic = true
    conventional.probePruning = false
    audited.audit = true
    audited.deterministic = true
    func skips(_ config: Configuration, _ seen: Observations, bridged: Bool = false, lost: Bool = false) -> Bool {
        TraceCoverage(config: config, observations: seen, isBridged: bridged, lostBridge: lost, coversTargets: true).skipsUnreached
    }
    #expect(skips(standard, reached) && !skips(standard, armed) && !skips(standard, none))
    #expect(!skips(standard, reached, bridged: true))
    #expect(!TraceCoverage(config: standard, observations: reached, isBridged: false, lostBridge: false, coversTargets: false).skipsUnreached)
    #expect(!skips(conventional, reached) && !skips(audited, reached))
    // --deterministic declares that child processes inherit the trace. It says nothing about a bridge that did not compile.
    #expect(skips(deterministic, reached, bridged: true) && skips(deterministic, armed) && !skips(deterministic, none))
    for config in [standard, deterministic] { #expect(!skips(config, reached, lost: true) && !skips(config, reached, bridged: true, lost: true)) }
    standard.jobs = 1
    #expect(TraceCoverage(config: standard, observations: armed, isBridged: false, lostBridge: false, coversTargets: true).warning?.contains("child processes") == true)
    #expect(TraceCoverage(config: standard, observations: reached, isBridged: true, lostBridge: true, coversTargets: true).warning?.contains("UI test") == true)
    #expect(TraceCoverage(config: deterministic, observations: armed, isBridged: false, lostBridge: false, coversTargets: true).warning?.contains("--deterministic") == true)
    #expect(TraceCoverage(config: standard, observations: reached, isBridged: false, lostBridge: false, coversTargets: true).warning == nil)
    #expect(TraceCoverage(config: conventional, observations: armed, isBridged: false, lostBridge: false, coversTargets: true).warning == nil)
}

@Test(arguments: ["child-only", "default", "conventional"]) func codeInAChildProcessWithoutTheTraceIsNotUnreached(mode: String) throws {
    let partial = mode != "child-only"
    let project = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: project) }
    for (path, text) in [
        ("Package.swift", """
        // swift-tools-version: 6.0
        import PackageDescription
        let package = Package(name: "Tool", targets: [
            .target(name: "Library"), .executableTarget(name: "tool", dependencies: ["Library"]),
            .testTarget(name: "ToolTests", dependencies: ["tool", "Library"])
        ])
        """),
        ("Sources/Library/Cost.swift", """
        public func cost(_ net: Int) -> Int { net + 1 }
        public func unused(_ net: Int) -> Int { net + 2 }
        public func parentOnly(_ net: Int) -> Int { net + 3 }
        public func compared(_ net: Int) -> Int { net + 4 }
        """),
        ("Sources/tool/main.swift", """
        import Library
        func price(_ net: Int) -> Int { let r = net + 10; return r }
        print(price(5), cost(5), compared(5))
        """),
        ("Tests/ToolTests/ToolTests.swift", """
        import XCTest
        import Library
        final class ToolTests: XCTestCase {
            func testPrice() throws {
                \(partial ? "_ = cost(1); XCTAssertEqual(parentOnly(1), 4)" : "")
                #if os(macOS)
                let products = Bundle(for: ToolTests.self).bundleURL.deletingLastPathComponent()
                #else
                let products = Bundle.main.bundleURL
                #endif
                let process = Process(), output = Pipe()
                process.executableURL = products.appendingPathComponent("tool")
                process.environment = [:]
                process.standardOutput = output
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                XCTAssertEqual(String(decoding: data, as: UTF8.self), "15 6 \\(compared(5))\\n")
            }
        }
        """)
    ] {
        let url = project.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    var config = Configuration(project: project, swift: broadSwift)
    config.jobs = 2
    let checkpoint = project.deletingLastPathComponent().appendingPathComponent("\(project.lastPathComponent).jsonl")
    defer { try? FileManager.default.removeItem(at: checkpoint) }
    if !partial { config.includes = ["Sources/tool/main.swift"] }
    config.probePruning = mode != "conventional"
    config.checkpoint = checkpoint
    let report = try Campaign.run(config)
    #expect(report.findings.count == (partial ? 5 : 1))
    if partial {
        let library = report.findings.filter { $0.candidate.file.contains("Library") }
        // Both processes call cost, but only the child checks its result.
        #expect(library.contains { $0.candidate.line == 1 && $0.status == .killed && $0.evidence == "source-replay" })
        #expect(library.contains { $0.candidate.line == 3 && $0.status == .killed && $0.evidence == "source-replay" })
        // The shared mutation changes only the parent. Both sides change under a source edit.
        let compared = try #require(library.first { $0.candidate.line == 4 })
        #expect(compared.status == .survivor && compared.routeReason == "partial-trace-observed")
        #expect(compared.failedTests.isEmpty)
        #expect(report.stats.mutationReplays == 0)
        for reportOnly in [false, true] {
            config.resume = !reportOnly
            config.reportOnly = reportOnly
            let restored = try Campaign.run(config)
            #expect(restored.stats.resumed == 5)
            #expect(restored.findings.contains { $0.candidate.id == compared.candidate.id && $0.status == .survivor })
        }
        let unused = try #require(library.first { $0.candidate.line == 2 })
        #expect(unused.status == .survivor && unused.detail?.contains("control run did not observe") == true)
        #expect(report.stats.sourceRoutes?["partial-trace"] == 2)
        #expect(report.stats.sourceRoutes?["partial-trace-observed"] == 3)
        #expect(report.stats.warnings?.contains { $0.contains("5 edit") && $0.contains("--deterministic") } == true)
    }
    let child = report.findings.filter { $0.candidate.file.contains("tool/") }
    #expect(child.count == 1)
    #expect(child.allSatisfy { $0.status == .killed && $0.evidence.contains("source") }, "\(report.findings)")
    #expect(report.stats.warnings?.contains { $0.contains("child processes") } == true, "\(report.stats.warnings ?? [])")
}

@Test func fallbackEditsWithAnotherTypeLeaveTheSharedBuild() async throws {
    let subject = """
    import Foundation
    enum Subject {
        class Base { var name: String { "base" } }
        final class Derived: Base { override var name: String { "derived" } }
        static func show<T>(_ value: T) -> String { value is Base ? "\\(T.self)" : "\\(T.self) \\(value)" }
        static func wide(_ x: Double?) -> String { let r = x ?? 0; return show(r) }
        static func same(_ x: Int?) -> String { let r = x ?? 0; return show(r) }
        static func text(_ x: String?) -> String { show(x ?? "none") }
        static func both(_ x: Int?, _ y: Int?) -> String { let r = x ?? y; return show(r) }
        static func base(_ x: Base?) -> String { let r = x ?? Derived(); return "\\(show(r is Derived)) \\(show(r))" }
        static func boxed(_ x: Any?) -> String { let r = x ?? 1; return show(r) }
        static func fixed(_ x: Double?) -> Double { x ?? 0 }
        static func annotated(_ x: Double?) -> String { let r: Double = x ?? 0; return show(r) }
        static func maybe(_ x: Int?, _ y: Int?) -> Int? { return x ?? y }
        static func empty(_ x: [Int]?) -> String { show(x ?? []) }
        static func thrown(_ x: Int?) throws -> String { let r = try load(x) ?? load(7) ?? 3; return show(r) }
        static func load(_ x: Int?) throws -> Int? { x }
        static func generic<T: ExpressibleByIntegerLiteral>(_ x: T?) -> String { let r = x ?? 0; return show(r) }
        static func text(_ xs: [Int]) -> String { show(xs.last { $0 > 1 } ?? 0) }
    }
    """
    let fixture = try ParityFixture(subject: subject, calls: """
    for x in [nil, 1.5] as [Double?] { print(Subject.wide(x), Subject.fixed(x), Subject.annotated(x)) }
    for x in [nil, 4] as [Int?] {
        print(Subject.same(x), Subject.both(x, 5), Subject.both(x, nil), Subject.boxed(x), Subject.maybe(x, 6) as Any)
        print((try? Subject.thrown(x)) as Any, Subject.generic(x), Subject.generic(x.map(Double.init)))
    }
    print(Subject.text("a"), Subject.text(nil), Subject.base(nil), Subject.empty(nil), Subject.empty([1]), Subject.text([1, 2, 3]), Subject.text([]))
    """)
    defer { fixture.remove() }
    // `[]` has no type of its own.
    #expect(fixture.candidates.filter { fixture.result.variants[$0.id] == nil }.map(\.after) == ["([])"])
    try await fixture.build()
    _ = try fixture.compareAll()
    let lines = subject.split(separator: "\n").map(String.init)
    let retyped = Set(fixture.retyped.candidates.map { candidate in
        "\(lines[candidate.line - 1].split(separator: " ")[2].prefix { $0 != "(" && $0 != "<" }) \(candidate.after)"
    })
    #expect(retyped == ["wide (0)", "both (x)!", "base (Derived())", "boxed (1)", "generic (0)"], "\(retyped)")
    let wide = try #require(fixture.candidates.first { $0.line == 6 && $0.after == "(0)" })
    #expect(try fixture.written(wide).output != fixture.switched(wide).output)
}

@Test func overloadedNamesKeepTheirMeaning() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        struct Token { let on: Bool
            static prefix func ! (_ value: Token) -> Bool { print("evaluated"); return value.on } }
        static func both(_ token: Token, _ b: Bool) -> Bool { let r = !token && b; return r }
        static func either(_ token: Token, _ b: Bool) -> Bool { let r = b || !token; return r }
        static func taken(max: (Int, Int) -> Int) -> Int { min(1, 1) }
        static func local(_ a: Int) -> Int { let min: (Int, Int) -> Int = { $0 * 10 + $1 }; return max(a, a) + min(a, a) }
        static func bound(_ pick: ((Int, Int) -> Int)?) -> Int { if let max = pick { return max(2, 2) + Swift.min(3, 4) }; return 0 }
        static func closed(_ a: Int) -> Int { let run = { (min: (Int, Int) -> Int) -> Int in max(a, 4) + min(1, 2) }; return run { $0 - $1 } }
    }
    """, calls: """
    for on in [true, false] { for b in [true, false] { print(Subject.both(.init(on: on), b), Subject.either(.init(on: on), b)) } }
    print(Subject.taken(max: { _, _ in 42 }), Subject.local(3), Subject.bound { $0 * 7 + $1 }, Subject.bound(nil), Subject.closed(9))
    """, compiles: { $0.rule != "remove-not" })
    defer { fixture.remove() }
    let logic = fixture.candidates.compactMap { $0.rule == "logical-operand" ? $0.schema : nil }
    #expect(!logic.isEmpty && logic.contains { $0.leftHasEffects == true } && logic.allSatisfy { $0.pureLeft != true || $0.pureRight != true })
    // Only a qualified call certainly means the function of the standard library here.
    #expect(fixture.candidates.filter { $0.schema?.resolvedKind == .extreme }.map(\.line) == [8])
    try await fixture.build()
    let same = try fixture.compareAll()
    #expect(!same.contains { $0.line == 6 })
}

@Test func overloadsOfOtherFilesChangeTheSwitch() throws {
    #expect(Scanner.declaredOverloads(in: """
    extension Token { static func == (a: Self, b: Self) -> Bool { false } }
    prefix func !(_ a: Token) -> Bool { true }
    func +<T>(a: T, b: T) -> T { a }
    func <<T>(a: T, b: T) -> Bool { true }
    func <<<T>(a: T, b: T) -> T { a }
    static prefix func - (a: Token) -> Token { a }
    struct Limits { let low, max: Int; var min = 0 }
    func other() { print("a && b") }
    """) == ["==", "!", "+", "<", "-", "min", "max"])
    #expect(Scanner.declaredOverloads(in: "func f(_ a: Int) -> Bool { !(a + 1 > min(a, 3)) && a ?? 2 == 4 }").isEmpty)

    let source = """
    func f(_ a: Token, _ b: Token, _ on: Bool) -> Bool { let r = !on && a == b; return r }
    func g(_ a: Int, _ b: Int) -> Int { max(a, b) - 1 }
    """
    func kinds(_ names: Set<String>) throws -> [String: SiteKind] {
        let found = try Scanner.scanWithDiagnostics(file: "Subject.swift", source: source, full: false, projectOverloads: names).candidates
        return Dictionary(found.compactMap { item in item.schema.map { (item.rule, $0.resolvedKind) } }, uniquingKeysWith: { first, _ in first })
    }
    let plain = try kinds([])
    #expect(plain["comparison-negation"] == .flag && plain["remove-not"] == .flag && plain["extreme-swap"] == .extreme && plain["arithmetic-operator"] == .additive)
    let careful = try kinds(["!=", "!", "min", "+"])
    #expect(careful["comparison-negation"] == .choice && careful["remove-not"] == .choice && careful["extreme-swap"] == .choice && careful["arithmetic-operator"] == .choice)

    // --include leaves the file with the operator out of the selection, but not out of sight.
    let project = try package("Tokens", source: "public func same(_ a: Token, _ b: Token) -> Bool { let r = a == b; return r }\n", tests: "\n")
    defer { try? FileManager.default.removeItem(at: project) }
    try """
    public struct Token: Sendable { public static func == (a: Self, b: Self) -> Bool { false }; public static func != (a: Self, b: Self) -> Bool { false } }
    """.write(to: project.appendingPathComponent("Sources/Tokens/Token.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: project, swift: broadSwift)
    config.includes = ["Sources/Tokens/Tokens.swift"]
    let listed = try Campaign.preview(config)
    #expect(listed.count == 1 && listed.allSatisfy { $0.schema?.resolvedKind == .choice }, "\(listed)")
}

@Test func targetedRulesHaveOnlyTargetedEdits() throws {
    let whole = Set(RuleCatalogue.all.filter { $0.profile == .targeted }.map(\.name))
    let full = Set(RuleCatalogue.all.filter { $0.profile == .full }.map(\.name))
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Sources/TMTCore")
    var candidates = try broadScan("func f(_ x: Int) -> Int { guard x > 0 else { fatalError() }; return 0 }", full: true)
    #expect(candidates.contains { $0.rule == "guard-outcome" && !$0.isTargeted })
    for file in try FileManager.default.contentsOfDirectory(atPath: sources.path) where file.hasSuffix(".swift") {
        candidates += try broadScan(String(contentsOf: sources.appendingPathComponent(file), encoding: .utf8), full: true)
    }
    #expect(Set(candidates.filter { !$0.isTargeted }.map(\.rule)).isDisjoint(with: whole))
    #expect(Set(candidates.filter(\.isTargeted).map(\.rule)).isDisjoint(with: full))
    #expect(Scanner.partlyDefaultRules.contains("guard-outcome"))
}

@Test func reversedOrdersKeepErrorsAndMakeTheOrderOnce() async throws {
    let source = """
    enum Subject {
        struct Odd: Error {}
        static func make() -> (Int, Int) -> Bool { print("make"); return { $0 < $1 } }
        static func makeStrict() -> (Int, Int) throws -> Bool { print("strict"); return { a, b in if a == 9 || b == 9 { throw Odd() }; return a < b } }
        static func strict(_ a: Int, _ b: Int) throws -> Bool { if a == 9 || b == 9 { throw Odd() }; return a < b }
        static func plain(_ a: Int, _ b: Int) -> Bool { a % 10 < b % 10 }
        static func made(_ xs: [Int]) -> [Int] { xs.sorted(by: make()) }
        static func madeStrict(_ xs: [Int]) throws -> [Int] { try xs.sorted(by: makeStrict()) }
        static func named(_ xs: [Int]) throws -> [Int] { try xs.sorted(by: strict) }
        static func joined(_ xs: [Int]) throws -> [Int] { let r = try [0] + xs.sorted(by: strict); return r }
        static func easy(_ xs: [Int]) -> [Int] { xs.sorted(by: plain) }
        static func given(_ xs: [Int], _ order: (Int, Int) throws -> Bool) rethrows -> [Int] { try xs.sorted(by: order) }
        static func inline(_ xs: [Int]) throws -> [Int] { try xs.sorted { try strict($0, $1) } }
        static func quiet(_ xs: [Int]) throws -> [Int] { try xs.filter { try strict(0, $0) }.sorted { $0 < $1 } }
    }
    """
    let fixture = try ParityFixture(subject: source, calls: """
    for xs in [[], [4], [3, 1, 2], [3, 9, 1], [12, 2, 31]] as [[Int]] {
        print(Subject.made(xs), (try? Subject.madeStrict(xs)) as Any, (try? Subject.named(xs)) as Any, (try? Subject.joined(xs)) as Any)
        print(Subject.easy(xs), Subject.given(xs) { $0 < $1 }, (try? Subject.inline(xs)) as Any, (try? Subject.quiet(xs)) as Any)
    }
    """)
    defer { fixture.remove() }
    let orders = fixture.candidates.filter { $0.rule == "sort-order" }
    #expect(orders.map(\.after) == [
        "sorted(by: [make()].map { order in { order($1, $0) } }[0])",
        "sorted(by: [makeStrict()].map { order in { try order($1, $0) } }[0])",
        "sorted(by: { try (strict)($1, $0) })", "sorted(by: { try (strict)($1, $0) })", "sorted(by: { (plain)($1, $0) })",
        "sorted(by: { try (order)($1, $0) })", "sorted(by: { try ({ try strict($0, $1) })($1, $0) })", "sorted(by: { ({ $0 < $1 })($1, $0) })"
    ])
    #expect(orders.allSatisfy { fixture.result.variants[$0.id] != nil })
    try await fixture.build()
    let same = try fixture.compareAll()
    #expect(!same.contains { $0.rule == "sort-order" })
    let made = try fixture.written(orders[0]).output
    #expect(made.components(separatedBy: "make\n").count == 6)
}

@Test func signedZeroAndTrapsTellArithmeticEditsApart() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        static func plus(_ x: Double) -> Double { let r = x + 0.0; return r }
        static func minus(_ x: Double) -> Double { let r = x - 0.0; return r }
        static func scaled(_ x: Double) -> Double { let r = 0.0 * x; return r }
        static func once(_ x: Double) -> Double { let r = x * 1.0; return r }
        static func none(_ x: Int) -> Int { let r = 0 * x; return r }
    }
    """, calls: """
    for x in [-0.0, 0.0, 2, .infinity, .nan] { print(Subject.plus(x), Subject.minus(x), Subject.scaled(x), Subject.once(x)) }
    print(Subject.none(3), Subject.none(0))
    """)
    defer { fixture.remove() }
    #expect(fixture.candidates.filter { $0.rule == "arithmetic-operator" }.map(\.line) == [2, 3, 4, 6])
    #expect(fixture.candidates.allSatisfy { fixture.result.variants[$0.id] != nil })
    try await fixture.build()
    #expect(try fixture.compareAll().isEmpty)
}

@Test func equalResultsOfExchangedOperatorsAreKnownExactly() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    // An edit makes the same result when both values are equal or both stop the program.
    try (Instrumentation.runtime(prefix: "Probe", siteNames: []) + """
    func check<T: FixedWidthInteger>(_ type: T.Type) -> Int {
        func value(_ result: (partialValue: T, overflow: Bool)) -> T? { result.overflow ? nil : result.partialValue }
        var wrong = 0
        for a in T.min...T.max { for b in T.min...T.max {
            let product = value(a.multipliedReportingOverflow(by: b))
            let quotient = value(a.dividedReportingOverflow(by: b))
            let rest = value(a.remainderReportingOverflow(dividingBy: b))
            // An original that stops the program ends the control run, so the probes say nothing about it.
            if product != nil || quotient != nil, Probe.sameProduct(a, b) != (product == quotient) { wrong += 1 }
            if rest != nil, Probe.sameRemainder(a, b) != (rest == quotient) { wrong += 1 }
        } }
        return wrong
    }
    @main struct Main { static func main() { print(check(Int8.self), check(UInt8.self)) } }
    """).write(to: folder.appendingPathComponent("Main.swift"), atomically: true, encoding: .utf8)
    let built = try execute(broadDriver, (broadDriver == "/usr/bin/env" ? ["swiftc"] : []) + ["-swift-version", "6", "-parse-as-library", "Main.swift", "-o", "program"], at: folder)
    #expect(built.status == 0, "\(built.output)")
    #expect(try execute(folder.appendingPathComponent("program").path, [], at: folder).output == "0 0\n")
}

@Test func alternativeLimitsAndCustomRangesRunLikeTheSource() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        struct Level: Comparable, ExpressibleByIntegerLiteral {
            let n: Int
            init(integerLiteral value: Int) { print("literal", value); n = value }
            static func < (a: Self, b: Self) -> Bool { a.n < b.n }
        }
        struct Day: Strideable {
            let n: Int
            func distance(to other: Self) -> Int { n.distance(to: other.n) }
            func advanced(by k: Int) -> Self { print("advance", n); return Day(n: n.advanced(by: k)) }
        }
        static func high(_ x: Level) -> Bool { let r = x >= 5; return r }
        static func days(_ a: Int, _ b: Int) -> [Int] {
            var out: [Int] = []
            for day in Day(n: a)..<Day(n: b) { if day.n == 6 { break }; out.append(day.n) }
            for day in Day(n: a)...Day(n: b) { out.append(day.n) }
            return out
        }
        static func last(_ a: Int) -> Int { var n = 0; for i in a...Int.max { n += i > 0 ? 1 : 0 }; return n }
    }
    """, calls: """
    print(Subject.high(4), Subject.high(5))
    print(Subject.days(1, 1), Subject.days(1, 3), Subject.days(5, 8), Subject.last(Int.max - 2))
    """)
    defer { fixture.remove() }
    #expect(fixture.candidates.filter { $0.rule == "integer-threshold" || $0.rule == "range-boundary" }.allSatisfy { fixture.result.variants[$0.id] != nil })
    try await fixture.build()
    let trace = fixture.folder.appendingPathComponent("control")
    try FileManager.default.createDirectory(at: trace, withIntermediateDirectories: true)
    #expect(try fixture.baseline(trace: trace).output.hasPrefix("literal 4\nliteral 5\nliteral 5\nliteral 5\nfalse true\n"))
    _ = try fixture.compareAll()
}

@Test(arguments: [true, false]) func fallbacksAfterACallKeepTheTypeOfTheSource(withForce: Bool) async throws {
    // The left operand can have effects, so the edit that drops it is written out. It can also be the only edit of its site.
    let fixture = try ParityFixture(subject: """
    enum Subject {
        static func load(_ x: Double?) -> Double? { print("load"); return x }
        static func count(_ x: Int?) throws -> Int? { print("count"); return x }
        static func show<T>(_ value: T) -> String { "\\(T.self) \\(value)" }
        static func wide(_ x: Double?) -> String { let r = load(x) ?? 0; return show(r) }
        static func nested(_ x: Double?) -> String { let r = load(x) ?? load(x) ?? 0; return show(r) }
        static func whole(_ x: Int?) throws -> String { let r = try count(x) ?? 0; return show(r) }
        static func fixed(_ x: Double?) -> Double { load(x) ?? 0 }
    }
    """, calls: """
    for x in [nil, 1.5] as [Double?] { print(Subject.wide(x), Subject.nested(x), Subject.fixed(x)) }
    for x in [nil, 4] as [Int?] { print((try? Subject.whole(x)) as Any) }
    """, compiles: { withForce || !$0.after.hasSuffix(")!") })
    defer { fixture.remove() }
    #expect(fixture.candidates.allSatisfy { fixture.result.variants[$0.id] != nil })
    try await fixture.build()
    _ = try fixture.compareAll()
    #expect(fixture.retyped.candidates.map { "\($0.line) \($0.after)" } == ["5 (0)", "6 (0)"])
}

@Test func guardsWithACustomNegationRunItOnce() async throws {
    let fixture = try ParityFixture(subject: """
    enum Subject {
        final class Token {
            var calls = 0
            static prefix func ! (_ token: Token) -> Bool { token.calls += 1; return true }
        }
        static func check(_ token: Token) -> Int { guard !token else { return -1 }; return token.calls }
        static func leave(_ token: Token) -> Int { if !token { return token.calls }; return -1 }
    }
    """, calls: "print(Subject.check(.init()), Subject.leave(.init()))", compiles: { $0.rule != "remove-not" })
    defer { fixture.remove() }
    let guarded = fixture.candidates.filter { $0.rule == "guard-outcome" }
    #expect(guarded.map(\.line) == [6, 7] && guarded.allSatisfy { $0.schema?.pureLeft != true })
    try await fixture.build()
    #expect(try fixture.compareAll().isEmpty)
}

@Test func reversedOrdersReadTheOrderOnce() async throws {
    let fixture = try ParityFixture(subject: """
    struct Subject {
        var items: [Int]
        var order: (Int, Int) -> Bool { print("read"); return { $0 < $1 } }
        static func next() -> Int { print("next"); return 1 }
        func bare() -> [Int] { items.sorted(by: order) }
        func member() -> [Int] { items.sorted(by: self.order) }
        mutating func inPlace() -> [Int] { items.sort(by: order); return items }
        func captured() -> [Int] { items.sorted { [n = Subject.next()] in $0 * n < $1 } }
        func named() -> [Int] { items.sorted(by: { [n = Subject.next()] a, b in let x = a * n; return x < b }) }
        func given(_ less: (Int, Int) -> Bool) -> [Int] { items.sorted(by: less) }
        func local(_ less: (Int, Int) -> Bool) -> [Int] { func swapped(_ a: Int, _ b: Int) -> Bool { less(b, a) }; return items.sorted(by: swapped) }
        func chosen(_ up: Bool) -> [Int] { items.sorted(by: up ? { $0 < $1 } : { $0 > $1 }) }
        func generic() -> [Int] { items.sorted(by: Order.less) }
        enum Order { static func less<T: Comparable>(_ a: T, _ b: T) -> Bool { a < b } }
        init(items: [Int]) { self.items = items }
        init(_ items: [Int], by less: (Int, Int) -> Bool) { self.items = items.sorted(by: less) }
    }
    """, calls: """
    for xs in [[], [4], [3, 1, 2, 5]] as [[Int]] {
        var subject = Subject(items: xs)
        print(subject.bare(), subject.member(), subject.captured(), subject.named(), subject.given { $0 < $1 }, subject.local { $0 < $1 })
        print(subject.chosen(true), subject.generic(), Subject(xs) { $0 < $1 }.items, subject.inPlace())
    }
    """, compiles: { $0.rule == "sort-order" })
    defer { fixture.remove() }
    let orders = fixture.candidates.filter { $0.rule == "sort-order" }
    #expect(orders.count == 10 && orders.allSatisfy { fixture.result.variants[$0.id] != nil })
    try await fixture.build()
    #expect(try !fixture.compareAll().contains { $0.rule == "sort-order" })
    for order in orders {
        let output = try fixture.written(order).output
        #expect(output.components(separatedBy: "read\n").count == 10, "\(order.after)")
        #expect(output.components(separatedBy: "next\n").count == 7, "\(order.after)")
    }
}

@Test func commentsDoNotHideOverloadsOfOtherFiles() throws {
    #expect(Scanner.declaredOverloads(in: """
    func /* custom /* nested */ */ max(_ a: Int, _ b: Int) -> Int { a }
    func // note
        `min`(_ a: Int, _ b: Int) -> Int { a }
    prefix func /* not */ ! (_ a: Token) -> Bool { true }
    """) == ["max", "min", "!"])
    #expect(Scanner.declaredOverloads(in: """
    // func max(_ a: Int, _ b: Int) -> Int { a }
    /* func == (a: Token, b: Token) -> Bool { true } */
    let text = "func min("
    """).isEmpty)

    let project = try package("Hidden", source: "public func low(_ a: Int, _ b: Int) -> Int { min(a, b) }\n", tests: "\n")
    defer { try? FileManager.default.removeItem(at: project) }
    try "func /* custom */ max(_ a: Int, _ b: Int) -> Int { a }\n"
        .write(to: project.appendingPathComponent("Sources/Hidden/Max.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: project, swift: broadSwift)
    config.rules = ["extreme-swap"]
    let swap = try #require(Campaign.preview(config).first { $0.file.hasSuffix("Hidden.swift") })
    #expect(swap.schema?.resolvedKind == .choice)
}

@Test func ruleWarningsAgreeWithTheMatches() throws {
    let project = try package("Names", source: """
    public func f(_ xs: [Int], _ on: Bool) -> Int? {
        guard on else { return nil }
        if xs.isEmpty { return nil }
        return xs.first
    }
    """, tests: "\n")
    defer { try? FileManager.default.removeItem(at: project) }
    func preview(_ rule: String, full: Bool = false) throws -> (count: Int, warns: Bool) {
        var config = Configuration(project: project, swift: broadSwift)
        config.rules = [rule]
        config.full = full
        let result = try Campaign.previewWithWarnings(config)
        return (result.candidates.count, result.warnings.contains { $0.contains("Rule '\(rule)' requires --full") })
    }
    for rule in ["method-alternative", "return-value", "condition-constant", "empty-block", "sequence-end"] {
        let result = try preview(rule)
        #expect(result.count > 0 && !result.warns, "\(rule): \(result)")
    }
    for rule in ["remove-call", "integer-literal"] {
        let result = try preview(rule)
        #expect(result.count == 0 && result.warns, "\(rule): \(result)")
        #expect(try !preview(rule, full: true).warns)
    }
}

@Test func uiTestFilesWithoutTheBridgeKeepEveryEdit() throws {
    let folder = try temporaryFolder()
    defer { try? FileManager.default.removeItem(at: folder) }
    let lane = Lane(root: folder, checkout: folder, project: folder, build: folder.appendingPathComponent("build"))
    let files = [
        "Launch.swift": "import XCTest\nfunc a() { XCUIApplication().launch() }\n",
        "Optional.swift": "import XCTest\nfunc b(_ app: XCUIApplication?) { app?.launch() }\n",
        "Activate.swift": "import XCTest\nfunc c() { XCUIApplication().activate() }\n",
        "Unit.swift": "import XCTest\nfunc d() {}\n"
    ]
    for (path, text) in files { try text.write(to: lane.source(path), atomically: true, encoding: .utf8) }
    let compiled = Set(files.keys)
    let originals = try XCUIBridge.apply(in: lane, compiledFiles: compiled)
    #expect(Set(originals.keys) == ["Launch.swift"])
    #expect(XCUIBridge.unbridged(in: lane, compiledFiles: compiled, bridged: Set(originals.keys)) == ["Activate.swift", "Optional.swift"])
    #expect(XCUIBridge.unbridged(in: lane, compiledFiles: ["Launch.swift", "Unit.swift"], bridged: ["Launch.swift"]).isEmpty)
}
