import Foundation
import Testing
@testable import TMTCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private let linux = ConditionalCompilationEnvironment(os: "Linux", arch: "arm64", compilerVersion: [6, 1, 3])

private func withTemporaryDirectory<T>(_ label: String, _ body: (URL) throws -> T) throws -> T {
    let root = Workspace.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent("tmt-batch2-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

private func write(_ text: String, to url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
}

private final class BundleMarker {}

private func builtCLI() throws -> URL {
    // The test bundle sits next to the CLI, wherever the build directory is.
    var directories = [Bundle(for: BundleMarker.self).bundleURL.deletingLastPathComponent()]
    var directory = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
    for _ in 0..<5 {
        directories.append(directory)
        directory = directory.deletingLastPathComponent()
    }
    let package = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    directories += [".build/out/Products/Debug", ".build/debug"].map { package.appendingPathComponent($0) }
    return try #require(directories.map { $0.appendingPathComponent("targeted-mutation-swift") }
        .first { FileManager.default.isExecutableFile(atPath: $0.path) }, "Build the CLI before running this test")
}

private struct CLIResult {
    let code: Int32
    let output: String
    let error: String
}

private func runCLI(_ arguments: [String], in directory: URL, input: String = "") throws -> CLIResult {
    let files = try ["stdin", "stdout", "stderr"].map { name in
        let url = directory.appendingPathComponent(".cli-\(name)-\(UUID().uuidString)")
        try write(name == "stdin" ? input : "", to: url)
        return url
    }
    defer { files.forEach { try? FileManager.default.removeItem(at: $0) } }
    let process = Process()
    process.executableURL = try builtCLI()
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardInput = try FileHandle(forReadingFrom: files[0])
    process.standardOutput = try FileHandle(forWritingTo: files[1])
    process.standardError = try FileHandle(forWritingTo: files[2])
    try process.run()
    process.waitUntilExit()
    return CLIResult(code: process.terminationStatus, output: try String(contentsOf: files[1], encoding: .utf8),
                     error: try String(contentsOf: files[2], encoding: .utf8))
}

/// A package whose driver leaves a marker when it is used, which proves whether any discovery or build was started.
private func makePackage(in root: URL, sources: [String: String] = ["A.swift": "public func f(_ x: Int) -> Bool { x > 1 }\n"],
                         version: String = "Swift version 6.1.3 (swift-6.1.3-RELEASE)\nTarget: aarch64-unknown-linux-gnu") throws -> (project: URL, driver: URL, marker: URL) {
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let marker = root.appendingPathComponent("driver-used")
    let driver = root.appendingPathComponent("fake-swift")
    try write("// swift-tools-version: 6.0\n", to: project.appendingPathComponent("Package.swift"))
    for (name, text) in sources { try write(text, to: project.appendingPathComponent("Sources/Demo/\(name)")) }
    let names = sources.keys.sorted().map { "\"\($0)\"" }.joined(separator: ",")
    try write("""
    #!/bin/sh
    : > "\(marker.path)"
    case "$1" in
      package) printf '%s\\n' '{"targets":[{"path":"Sources/Demo","sources":[\(names)],"type":"library"}]}' ;;
      --version) printf '%s\\n' '\(version)' ;;
      *) exit 1 ;;
    esac
    """, to: driver, executable: true)
    return (project, driver, marker)
}

private func candidate(_ id: String, likelyEquivalent: String? = nil) -> Candidate {
    Candidate(id: id, file: "Sources/Demo/A.swift", line: 3, column: 5, utf16Column: 5, endLine: 3, endUTF16Column: 6,
              rule: "comparison-boundary", before: ">", after: ">=", suggestion: nil, suppression: nil, expression: nil,
              likelyEquivalent: likelyEquivalent, start: 0, end: 1, schema: nil)
}

private func report(_ statuses: [Verdict], minScore: Double? = nil, ignoreLikelyEquivalent: Bool = false) -> Report {
    Report(findings: statuses.enumerated().map { Finding(candidate("id-\($0.offset)"), $0.element, "replayed") },
           stats: RunStats(), elapsedSeconds: 1, minScore: minScore, ignoreLikelyEquivalent: ignoreLikelyEquivalent)
}

private func text(_ report: Report) throws -> String {
    String(decoding: try Reporting.report(report, as: .text), as: UTF8.self)
}

// MARK: - F-05 inactive #if clauses

/// Names of the functions that still have a candidate. Every function in the fixtures contains one comparison.
private func activeFunctions(_ source: String, _ environment: ConditionalCompilationEnvironment = linux) throws -> [String] {
    let lines = source.split(separator: "\n", omittingEmptySubsequences: false)
    let found = try Scanner.scan(file: "A.swift", source: source, full: false, environment: environment).map { item in
        String(lines[item.line - 1].split(separator: "(")[0].split(separator: " ").last ?? "")
    }
    return Set(found).sorted()
}

private func function(_ name: String) -> String { "func \(name)(_ x: Int) -> Bool { x > 1 }" }

@Test(arguments: [
    // (condition, whether the #if clause stays, whether the #else clause stays)
    ("os(Windows)", false, true), ("os(Linux)", true, false), ("os(macOS)", false, true), ("os(Unheard)", true, true),
    ("arch(arm64)", true, false), ("arch(x86_64)", false, true), ("arch(unheard)", true, true),
    ("compiler(>=99)", false, true), ("compiler(>=6.1)", true, false), ("compiler(>=6.1.3)", true, false),
    ("compiler(>=6.1.4)", false, true), ("compiler(>=6.10)", false, true), ("compiler(>=5.9)", true, false),
    ("compiler(<6.1.3)", false, true), ("compiler(<6.2)", true, false), ("compiler(==6.1)", true, true),
    ("swift(>=99)", false, true), ("swift(<99)", true, false), ("swift(>=4)", true, false), ("swift(<4)", false, true),
    // The language mode of the target is not known: compiler 6.1 also builds Swift 5 targets.
    ("swift(>=6.0)", true, true), ("swift(<6.0)", true, true),
    ("true", true, false), ("false", false, true), ("!true", false, true), ("(false)", false, true),
    ("!os(Windows)", true, false), ("!(os(Windows) || os(Linux))", false, true),
    ("os(Windows) || os(Linux)", true, false), ("os(Windows) || os(macOS)", false, true),
    ("os(Linux) && compiler(>=6.2)", false, true), ("os(Linux) && arch(arm64)", true, false),
    ("true || false && false", true, false), ("false && false || true", true, false),
    ("CUSTOM_FLAG", true, true), ("!CUSTOM_FLAG", true, true), ("DEBUG && os(Windows)", false, true),
    ("os(Windows) && DEBUG", false, true), ("DEBUG && os(Linux)", true, true), ("DEBUG || os(Linux)", true, false),
    ("DEBUG || os(Windows)", true, true), ("canImport(Darwin)", false, true), ("hasFeature(Embedded)", true, true),
    ("targetEnvironment(simulator)", true, true)
])
func ifConfigConditionSelectsClauses(condition: String, keepsIf: Bool, keepsElse: Bool) throws {
    let source = "#if \(condition)\n\(function("inIf"))\n#else\n\(function("inElse"))\n#endif\n\(function("outside"))"
    let expected = (keepsElse ? ["inElse"] : []) + (keepsIf ? ["inIf"] : []) + ["outside"]
    #expect(try activeFunctions(source) == expected)
}

@Test func laterClausesAreInactiveOnlyAfterACertainMatch() throws {
    func chain(_ first: String, _ second: String) -> String {
        "#if \(first)\n\(function("a"))\n#elseif \(second)\n\(function("b"))\n#else\n\(function("c"))\n#endif"
    }
    #expect(try activeFunctions(chain("os(Linux)", "CUSTOM_FLAG")) == ["a"])
    #expect(try activeFunctions(chain("CUSTOM_FLAG", "os(Linux)")) == ["a", "b"])
    #expect(try activeFunctions(chain("os(Windows)", "CUSTOM_FLAG")) == ["b", "c"])
    #expect(try activeFunctions(chain("os(Windows)", "os(macOS)")) == ["c"])
}

@Test func nestedClausesFollowTheirOuterClause() throws {
    let source = """
    #if os(Windows)
    #if CUSTOM_FLAG
    \(function("a"))
    #endif
    #else
    #if compiler(>=99)
    \(function("b"))
    #else
    \(function("c"))
    #endif
    #if CUSTOM_FLAG
    \(function("d"))
    #endif
    #endif
    """
    #expect(try activeFunctions(source) == ["c", "d"])
}

@Test func unknownEnvironmentKeepsEveryClause() throws {
    let unknown = ConditionalCompilationEnvironment(os: nil, arch: nil, compilerVersion: nil)
    for condition in ["os(Windows)", "arch(i386)", "compiler(>=99)", "swift(>=99)"] {
        let source = "#if \(condition)\n\(function("a"))\n#else\n\(function("b"))\n#endif"
        #expect(try activeFunctions(source, unknown) == ["a", "b"], "\(condition)")
    }
    // "6.4" does not say which patch release it is.
    let minorOnly = ConditionalCompilationEnvironment(os: nil, arch: nil, compilerVersion: [6, 4])
    for (condition, expected) in [("compiler(>=6.4.1)", ["a", "b"]), ("compiler(>=6.4.0)", ["a"]), ("compiler(>=6.4)", ["a"])] {
        let source = "#if \(condition)\n\(function("a"))\n#else\n\(function("b"))\n#endif"
        #expect(try activeFunctions(source, minorOnly) == expected, "\(condition)")
    }
}

@Test func inactiveClausesInsideBodiesAndPostfixChainsAreExcluded() throws {
    let source = """
    func f(_ x: Int, _ values: [Int]) -> Bool {
        #if os(Windows)
        if x > 1 { return true }
        #else
        if x > 2 { return true }
        #endif
        return values
            #if os(Windows)
            .filter { $0 > 3 }
            #else
            .filter { $0 > 4 }
            #endif
            .isEmpty
    }
    """
    let lines = Set(try Scanner.scan(file: "A.swift", source: source, full: true, environment: linux).map(\.line))
    #expect(lines.isDisjoint(with: [3, 9]))
    #expect(lines.isSuperset(of: [5, 11]))
}

@Test func candidateIDsAndIgnoreWarningsDoNotDependOnThePlatform() throws {
    let source = """
    func f(_ x: Int) -> Bool {
        #if os(Windows)
        // tmt:ignore[comparison-boundary] Windows only
        return x > 1
        #else
        return x > 1
        #endif
    }
    """
    let unknown = ConditionalCompilationEnvironment(os: nil, arch: nil, compilerVersion: nil)
    let all = try Scanner.scanWithDiagnostics(file: "A.swift", source: source, full: true, environment: unknown)
    let active = try Scanner.scanWithDiagnostics(file: "A.swift", source: source, full: true, environment: linux)
    #expect(!active.candidates.isEmpty)
    #expect(active.candidates.map(\.id) == all.candidates.filter { $0.line == 6 }.map(\.id))
    #expect(active.warnings.isEmpty)
}

@Test func environmentIsReadFromTheSwiftDriver() {
    let mac = ConditionalCompilationEnvironment(swiftVersionOutput: """
    swift-driver version: 1.168.6 Apple Swift version 6.4.4 (swiftlang-6.4.4.3.6 clang-2100.5.3.3)
    Target: arm64-apple-macosx27.2.0
    """)
    #expect(mac == .init(os: "macOS", arch: "arm64", compilerVersion: [6, 4, 4]))
    let intel = ConditionalCompilationEnvironment(swiftVersionOutput: "Swift version 6.2-dev\nTarget: x86_64-unknown-linux-gnu\n")
    #expect(intel == .init(os: "Linux", arch: "x86_64", compilerVersion: [6, 2]))
    #expect(ConditionalCompilationEnvironment(swiftVersionOutput: "Target: aarch64-unknown-linux-android28").os == "Android")
    #expect(ConditionalCompilationEnvironment(swiftVersionOutput: "Target: x86_64-apple-macos14.0").os == "macOS")
    let odd = ConditionalCompilationEnvironment(swiftVersionOutput: "Swift version 6.1\nTarget: mystery-unknown-none")
    #expect(odd == .init(os: nil, arch: nil, compilerVersion: [6, 1]))
    let short = ConditionalCompilationEnvironment(swiftVersionOutput: "Swift version 6.1\nTarget: wasm32-wasi")
    #expect(short == .init(os: nil, arch: "wasm32", compilerVersion: [6, 1]))
    #expect(ConditionalCompilationEnvironment(swiftVersionOutput: "fixture compiler") == .unknown)
}

@Test(arguments: [
    ("platform=macOS", "macOS"), ("platform=iOS Simulator,name=iPhone 17", "iOS"), ("generic/platform=tvOS", "tvOS"),
    ("platform=macOS,variant=Mac Catalyst", "iOS"), ("platform=macOS,variant=Designed for iPad", "iOS"),
    ("platform=macOS,variant=Other", nil), ("id=ABC", nil), ("platform=DriverKit", nil)
] as [(String, String?)])
func xcodeDestinationSelectsThePlatform(destination: String, expected: String?) {
    #expect(ConditionalCompilationEnvironment.os(forXcodeDestination: destination) == expected)
}

@Test func xcodeEnvironmentComesFromTheDestinationNotTheDefaultTarget() throws {
    try withTemporaryDirectory("xcode-env") { root in
        let xcrun = root.appendingPathComponent("xcrun")
        try write("""
        #!/bin/sh
        [ "$*" = "swiftc --version" ] || exit 1
        echo "Apple Swift version 6.3.1"
        echo "Target: arm64-apple-macosx26.0"
        """, to: xcrun, executable: true)
        var config = Configuration(project: root, swift: "/unused")
        config.xcrun = xcrun.path
        config.xcode = XcodeConfiguration(container: "A.xcodeproj", scheme: "A", destination: "platform=iOS Simulator,name=X")
        #expect(Campaign.conditionalCompilationEnvironment(config, checkout: root)
            == .init(os: "iOS", arch: nil, compilerVersion: [6, 3, 1]))
    }
}

@Test func previewUsesTheConfiguredDriverForConditions() throws {
    try withTemporaryDirectory("preview-if") { root in
        let source = "#if compiler(>=6.2)\n\(function("a"))\n#else\n\(function("b"))\n#endif\n"
        let package = try makePackage(in: root, sources: ["A.swift": source])
        let config = Configuration(project: package.project, swift: package.driver.path)
        let lines = Set(try Campaign.preview(config).map(\.line))
        #expect(lines == [4])
    }
}

// MARK: - F-06 unparsable files

@Test func unparsableFileIsSkippedWithTheFirstErrorLine() throws {
    let source = "func ok(_ x: Int) -> Bool { x > 1 }\n\nfunc broken( {\n"
    let result = try Scanner.scanWithDiagnostics(file: "Bad.swift", source: source, full: true)
    #expect(result.candidates.isEmpty)
    #expect(result.warnings == ["Skipped Bad.swift: SwiftSyntax could not parse file (first error at line 3)"])
    let stray = try Scanner.scanWithDiagnostics(file: "Bad.swift", source: "let a = 1\nlet b = 2\n}\nlet c = 3\n", full: true)
    #expect(stray.warnings == ["Skipped Bad.swift: SwiftSyntax could not parse file (first error at line 3)"])
    #expect(throws: TMTError.self) { try Scanner.scan(file: "Bad.swift", source: source, full: true) }
}

@Test func unparsableFileDoesNotStopTheOtherFiles() throws {
    try withTemporaryDirectory("parse") { root in
        let package = try makePackage(in: root, sources: ["Bad.swift": "func broken( {\n", "Good.swift": function("good") + "\n"])
        let listed = try Campaign.previewDetails(Configuration(project: package.project, swift: package.driver.path))
        #expect(!listed.candidates.isEmpty)
        #expect(listed.candidates.allSatisfy { $0.file == "Sources/Demo/Good.swift" })
        #expect(listed.warnings.contains { $0.hasPrefix("Skipped Sources/Demo/Bad.swift: ") && $0.contains("line 1") })
    }
}

// MARK: - F-09, F-10, F-11 checks before any work

@Test func unusableOutputDestinationsFailBeforeAnyWork() throws {
    try withTemporaryDirectory("outputs") { root in
        let package = try makePackage(in: root)
        try write("", to: root.appendingPathComponent("file"))
        let locked = root.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        var cases = [
            ("--out", "/nonexistent-dir/out.json", "does not exist: /nonexistent-dir"),
            ("--sarif-out", "/nonexistent-dir/out.sarif", "does not exist: /nonexistent-dir"),
            ("--json-out", root.appendingPathComponent("file/out.json").path, "is not a directory"),
            ("--out", root.path, "is a directory")
        ]
        // Permissions do not restrict root, which is the usual user in a Linux container.
        if geteuid() != 0 { cases.append(("--html-out", locked.appendingPathComponent("o.html").path, "is not writable")) }
        for (option, path, message) in cases {
            let result = try runCLI(["analyze", package.project.path, "--swift", package.driver.path, option, path], in: root)
            #expect(result.code == 1, "\(option) \(path)")
            #expect(result.error.contains(option) && result.error.contains(message), "\(result.error)")
            #expect(!result.error.contains("NSCocoaErrorDomain"))
        }
        let list = try runCLI(["list", package.project.path, "--swift", package.driver.path, "--out", "/nonexistent-dir/o"], in: root)
        #expect(list.code == 1 && list.error.contains("--out"))
        #expect(!FileManager.default.fileExists(atPath: package.marker.path))

        let valid = try runCLI(["list", package.project.path, "--swift", package.driver.path, "--out", "list.txt"], in: root)
        #expect(valid.code == 0, "\(valid.error)")
        #expect(try String(contentsOf: root.appendingPathComponent("list.txt"), encoding: .utf8).contains("comparison-boundary"))
    }
}

@Test func contradictoryReachabilityFlagsAreRejected() throws {
    try withTemporaryDirectory("flags") { root in
        let package = try makePackage(in: root)
        let base = ["list", package.project.path, "--swift", package.driver.path]
        for flags in [["--deterministic", "--conventional"], ["--conventional", "--deterministic"]] {
            let result = try runCLI(base + flags, in: root)
            #expect(result.code == 1)
            #expect(result.error.contains("--deterministic and --conventional cannot be combined"))
        }
        #expect(!FileManager.default.fileExists(atPath: package.marker.path))
        // A command-line flag still overrides the configuration file.
        try write("deterministic = true\n", to: package.project.appendingPathComponent("tmt.toml"))
        #expect(try runCLI(base + ["--conventional"], in: root).code == 0)
    }
}

@Test func listRejectsReportOnlyFormatsBeforeScanning() throws {
    try withTemporaryDirectory("formats") { root in
        let package = try makePackage(in: root)
        let base = ["list", package.project.path, "--swift", package.driver.path]
        for arguments in [["--format", "sarif"], ["--format", "html"], ["--sarif-out", "o.sarif"], ["--html-out", "o.html"]] {
            let result = try runCLI(base + arguments, in: root)
            #expect(result.code == 1, "\(arguments)")
            #expect(result.error.contains("requires evaluated findings"), "\(result.error)")
        }
        #expect(!FileManager.default.fileExists(atPath: package.marker.path))
        #expect(try runCLI(base + ["--format", "json"], in: root).code == 0)
    }
}

// MARK: - F-13 incomplete verdicts

@Test func scoreShowsHowManyVerdictsAreIncomplete() throws {
    #expect(try text(report([.killed, .inputGap, .error, .timeout])).contains("  score 50.0% (2 incomplete)\n"))
    for status in [Verdict.error, .timeout, .unstable, .buildError, .auditDisagreement] {
        #expect(try text(report([.killed, status])).contains("  score 100.0% (1 incomplete)\n"), "\(status)")
    }
    #expect(try text(report([.killed, .inputGap])).contains("  score 50.0%\n"))
    let gated = report([.killed, .inputGap, .error], minScore: 40, ignoreLikelyEquivalent: true)
    #expect(try text(gated).contains("score 50.0% (gate 50.0%, min 40.0%, 1 incomplete)"))
    let nothingToScore = report([.nonViable], minScore: 40, ignoreLikelyEquivalent: true)
    #expect(try text(nothingToScore).contains("score N/A (gate N/A, min 40.0%)\n"))
    let unscored = report([.error], minScore: 40, ignoreLikelyEquivalent: true)
    #expect(try text(unscored).contains("score N/A (gate N/A, min 40.0%, 1 incomplete)"))
}

@Test func interruptedRunDoesNotReportUnevaluatedCandidatesAsCompleted() throws {
    try withTemporaryDirectory("interrupt") { root in
        let started = root.appendingPathComponent("test-started")
        let package = try makePackage(in: root)
        // The baseline test blocks, so the signal always arrives before any candidate was evaluated.
        let script = try String(contentsOf: package.driver, encoding: .utf8)
            .replacingOccurrences(of: "  *) exit 1 ;;", with: "  build) exit 0 ;;\n  test) : > \"\(started.path)\"; sleep 30 ;;")
        try write(script, to: package.driver, executable: true)
        let errors = root.appendingPathComponent("stderr")
        try write("", to: errors)
        let process = Process()
        process.executableURL = try builtCLI()
        process.arguments = ["analyze", package.project.path, "--swift", package.driver.path, "--progress"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
        let deadline = Date().addingTimeInterval(20)
        while !FileManager.default.fileExists(atPath: started.path), process.isRunning, Date() < deadline { usleep(20_000) }
        kill(process.processIdentifier, SIGINT)
        process.waitUntilExit()
        let log = try String(contentsOf: errors, encoding: .utf8)
        #expect(process.terminationStatus == 130, "\(log)")
        #expect(!log.contains("Completed "), "\(log)")
        #expect(log.range(of: #"Interrupted: 0/([0-9]+) candidates evaluated, \1 unevaluated"#, options: .regularExpression) != nil, "\(log)")
    }
}

// MARK: - F-14 explain and command suggestions

@Test func explainDoesNotSuggestIgnoringIncompleteVerdicts() throws {
    func explain(_ status: Verdict) throws -> String {
        String(decoding: try Reporting.explain(query: "id-0", in: report([status])), as: UTF8.self)
    }
    for status in [Verdict.error, .timeout, .unstable, .buildError, .auditDisagreement] {
        #expect(!(try explain(status).contains("tmt:ignore")), "\(status)")
    }
    #expect(try explain(.inputGap).contains("Ignore hint: // tmt:ignore[comparison-boundary@5:>=] equivalent"))
}

@Test func explainWithoutAReportPointsToFrom() throws {
    try withTemporaryDirectory("explain") { root in
        for input in ["", " \n\t\r\n"] {
            let result = try runCLI(["explain", "id-0"], in: root, input: input)
            #expect(result.code == 1)
            #expect(result.error.contains("--from <PATH>"), "\(result.error)")
        }
        let json = String(decoding: try Reporting.report(report([.killed]), as: .json), as: UTF8.self)
        #expect(try runCLI(["explain", "id-0"], in: root, input: json).code == 0)
    }
}

@Test func misspelledCommandIsSuggested() throws {
    try withTemporaryDirectory("commands") { root in
        for (word, command) in [("analyse", "analyze"), ("lst", "list"), ("explian", "explain")] {
            let result = try runCLI([word, "."], in: root)
            #expect(result.code == 1)
            #expect(result.error.contains("Did you mean '\(command)'?"), "\(result.error)")
        }
        // An existing directory, an unrelated word, or an explicit command means a surplus path, not a typo.
        try FileManager.default.createDirectory(at: root.appendingPathComponent("lists"), withIntermediateDirectories: true)
        for arguments in [["lists", "."], ["Frameworks", "."], ["analyze", "lst", "."]] {
            let result = try runCLI(arguments, in: root)
            #expect(result.code == 1)
            #expect(result.error.contains("Exactly one project path is accepted"))
            #expect(!result.error.contains("Did you mean"), "\(arguments)")
        }
    }
}

// MARK: - F-15 attributes that keep shared execution

@Test(arguments: [
    ("@usableFromInline", nil), ("@inline(never)", nil), ("@inline(__always)", nil), ("@usableFromInline @inline(never)", nil),
    ("@inlinable", "inlinable"), ("@usableFromInline @inlinable", "inlinable"), ("@inlinable @inline(__always)", "inlinable"),
    ("@_alwaysEmitIntoClient", "attribute")
] as [(String, String?)])
func declarationAttributesDecideSharedEligibility(attributes: String, reason: String?) throws {
    let source = "\(attributes) func f(_ x: Int) -> Bool { return x >= 18 }"
    let boundary = try #require(try Scanner.scan(file: "A.swift", source: source, full: false).first { $0.rule == "comparison-boundary" })
    #expect((boundary.schema != nil) == (reason == nil))
    #expect(boundary.schemaIneligibleReason == reason)
}

// MARK: - F-16 baseline inside the project

@Test func cliExcludesTheSelectedBaselineFromTheBuildInputs() throws {
    try withTemporaryDirectory("baseline") { root in
        let package = try makePackage(in: root)
        // The driver records whether the baseline reached the snapshot it was asked to build.
        let seen = root.appendingPathComponent("baseline-seen")
        let built = root.appendingPathComponent("built")
        let script = try String(contentsOf: package.driver, encoding: .utf8)
            .replacingOccurrences(of: "  *) exit 1 ;;", with: """
              *) : > "\(built.path)"; if [ -e accepted.json ]; then : > "\(seen.path)"; fi; exit 1 ;;
            """)
        try write(script, to: package.driver, executable: true)
        try write("{\"schema\":1,\"entries\":[]}\n", to: package.project.appendingPathComponent("accepted.json"))
        let arguments = ["analyze", package.project.path, "--swift", package.driver.path]
        _ = try runCLI(arguments + ["--baseline", package.project.appendingPathComponent("accepted.json").path], in: root)
        #expect(FileManager.default.fileExists(atPath: built.path))
        #expect(!FileManager.default.fileExists(atPath: seen.path))
        _ = try runCLI(arguments, in: root)
        #expect(FileManager.default.fileExists(atPath: seen.path))
    }
}
