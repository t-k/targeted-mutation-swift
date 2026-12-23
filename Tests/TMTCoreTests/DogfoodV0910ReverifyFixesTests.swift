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

private func withTemporaryDirectory<T>(_ label: String, _ body: (URL) throws -> T) throws -> T {
    let root = Workspace.canonical(FileManager.default.temporaryDirectory)
        .appendingPathComponent("tmt-reverify-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    return try body(root)
}

private func write(_ text: String, to url: URL, executable: Bool = false) throws {
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try text.write(to: url, atomically: true, encoding: .utf8)
    if executable { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path) }
}

// MARK: - N-1 modification times in whole seconds

@Test func editsWithinOneSecondAdvanceTheWholeSecond() throws {
    try withTemporaryDirectory("mtime") { root in
        let file = root.appendingPathComponent("A.swift")
        try write("original", to: file)
        var previous = try #require(FileTimes.modification(of: file)).tv_sec
        for text in ["mutated", "restored", "mutated again"] {
            try FileTimes.write(text, to: file)
            let current = try #require(FileTimes.modification(of: file)).tv_sec
            #expect(current > previous)
            #expect(try String(contentsOf: file, encoding: .utf8) == text)
            previous = current
        }
    }
}

@Test func anEditOfAnOldFileKeepsTheCurrentTime() throws {
    try withTemporaryDirectory("mtime-old") { root in
        let file = root.appendingPathComponent("A.swift")
        try write("original", to: file)
        let old = timespec(tv_sec: 1_600_000_000, tv_nsec: 5)
        try #require(utimensat(AT_FDCWD, file.path, [old, old], AT_SYMLINK_NOFOLLOW) == 0)
        try FileTimes.write("mutated", to: file)
        let current = try #require(FileTimes.modification(of: file))
        #expect(current.tv_sec > 1_600_000_001)
    }
}

// MARK: - N-2 unparsable files named by --lines

private let goodFile = "Sources/Demo/Good.swift"
private let badFile = "Sources/Demo/Bad.swift"

/// A package with one good file and one whose first syntax error is on line 3.
private func makePackage(in root: URL) throws -> Configuration {
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    let driver = root.appendingPathComponent("fake-swift")
    try write("// swift-tools-version: 6.0\n", to: project.appendingPathComponent("Package.swift"))
    try write("func good(_ x: Int) -> Bool { x > 1 }\n", to: project.appendingPathComponent(goodFile))
    try write("func ok(_ x: Int) -> Bool { x > 1 }\n\nfunc broken( {\n", to: project.appendingPathComponent(badFile))
    try write("""
    #!/bin/sh
    case "$1" in
      package) echo '{"targets":[{"path":"Sources/Demo","sources":["Good.swift","Bad.swift"],"type":"library"}]}' ;;
      --version) printf 'Swift version 6.1.3\\nTarget: aarch64-unknown-linux-gnu\\n' ;;
      *) exit 1 ;;
    esac
    """, to: driver, executable: true)
    return Configuration(project: project, swift: driver.path)
}

@Test(arguments: [
    [badFile], ["\(badFile):1"], [goodFile, badFile]
])
func unparsableFileNamedByLinesFails(lines: [String]) throws {
    try withTemporaryDirectory("lines") { root in
        var config = try makePackage(in: root)
        config.lines = try lines.map { try SourceLines($0) }
        for operation in [{ _ = try Campaign.preview(config) }, { _ = try Campaign.run(config) }] {
            let error = #expect(throws: TMTError.self) { try operation() }
            #expect(error?.description.contains(badFile) == true)
            #expect(error?.description.contains("first error at line 3") == true)
        }
    }
}

@Test func unparsableFileNotNamedByLinesIsStillSkipped() throws {
    try withTemporaryDirectory("scan") { root in
        var config = try makePackage(in: root)
        let all = try Campaign.previewDetails(config)
        #expect(!all.candidates.isEmpty)
        #expect(all.candidates.allSatisfy { $0.file == goodFile })
        #expect(all.warnings.contains { $0.hasPrefix("Skipped \(badFile): ") && $0.contains("line 3") })
        config.lines = [try SourceLines(goodFile)]
        #expect(try Campaign.preview(config).map(\.id) == all.candidates.map(\.id))
    }
}

// MARK: - N-3 event stream in direct replays

private let sameNameTests = ["swift-testing:DemoTests.A/same()/T.swift:4:20", "swift-testing:DemoTests.B/same()/T.swift:5:20"]

/// Behaves like a Linux test bundle: each framework needs its own launch, and only the event stream has full names.
private func fakeBundle(in root: URL, failing: Bool = false) throws -> URL {
    let bundle = root.appendingPathComponent("DemoPackageTests.xctest")
    let symbol = failing ? "fail" : "pass"
    try write("""
    #!/bin/sh
    printf '%s\\n' "$*" >> "\(root.path)/launches"
    printf '%s\\n' "$SWIFT_BACKTRACE" >> "\(root.path)/backtrace"
    if [ $# -eq 0 ]; then
      echo "Test Suite 'All tests' started at 2026-12-23 00:00:00.000"
      echo "Test Case 'X.testX' started at 2026-12-23 00:00:00.000"
      echo "Test Case 'X.testX' passed (0.0 seconds)"
      echo "Test Suite 'All tests' passed at 2026-12-23 00:00:00.000"
      echo "	 Executed 1 test, with 0 failures (0 unexpected) in 0.0 (0.0) seconds"
      exit 0
    fi
    [ "$1 $2 $3" = "--testing-library swift-testing --event-stream-output-path" ] || exit 64
    cat > "$4" <<'EOF'
    {"kind":"test","payload":{"id":"DemoTests.A/same()/T.swift:4:20","kind":"function","name":"same()"},"version":0}
    {"kind":"test","payload":{"id":"DemoTests.B/same()/T.swift:5:20","kind":"function","name":"same()"},"version":0}
    {"kind":"event","payload":{"kind":"testEnded","messages":[{"symbol":"pass","text":"."}],"testID":"DemoTests.A/same()/T.swift:4:20"},"version":0}
    {"kind":"event","payload":{"kind":"testEnded","messages":[{"symbol":"\(symbol)","text":"."}],"testID":"DemoTests.B/same()/T.swift:5:20"},"version":0}
    {"kind":"event","payload":{"kind":"runEnded","messages":[{"symbol":"\(symbol)","text":"."}]},"version":0}
    EOF
    echo "◇ Test run started."
    echo "✔ Test same() passed after 0.001 seconds."
    echo "✔ Test same() passed after 0.001 seconds."
    echo "✔ Test run with 2 tests passed after 0.001 seconds."
    exit \(failing ? 1 : 0)
    """, to: bundle, executable: true)
    return bundle
}

private func directTests(_ bundle: URL, expected: [String], in root: URL) throws -> DirectSwiftTests {
    let checkout = root.appendingPathComponent("checkout", isDirectory: true)
    try write("", to: checkout.appendingPathComponent("Package.swift"))
    let lane = Lane(root: root, checkout: checkout, project: checkout, build: root.appendingPathComponent("build"))
    return DirectSwiftTests(invocations: DirectSwiftTests.executableBundleInvocations([bundle], expected: expected),
                            lane: lane, timeout: 30, killGrace: 0, escalations: EscalationCounter(),
                            abnormalExitHook: nil, failedTrialHook: nil)
}

@Test func onlySwiftTestingLaunchesWriteAnEventStream() {
    let bundle = URL(fileURLWithPath: "/build/DemoPackageTests.xctest")
    func launches(_ expected: [String]) -> [[String]] {
        DirectSwiftTests.executableBundleInvocations([bundle], expected: expected).map {
            #expect($0.executable == bundle.path)
            return $0.arguments + ($0.writesEventStream ? ["events"] : [])
        }
    }
    let swiftTesting = ["--testing-library", "swift-testing", "events"]
    #expect(launches(["xctest:X.testX"]) == [[]])
    #expect(launches(sameNameTests) == [swiftTesting])
    #expect(launches(sameNameTests + ["xctest:X.testX"]) == [[], swiftTesting])
}

@Test(arguments: [sameNameTests, sameNameTests + ["xctest:X.testX"]])
func directReplayReportsFullSwiftTestingNames(expected: [String]) throws {
    try withTemporaryDirectory("direct") { root in
        let direct = try directTests(fakeBundle(in: root), expected: expected, in: root)
        let result = try direct.test(environment: [:])
        #expect(result.state == .passed)
        // `DirectSwiftTests.validated` accepts direct replay only when these are equal.
        #expect(result.inventory == expected)
        let launches = try String(contentsOf: root.appendingPathComponent("launches"), encoding: .utf8)
        #expect(launches.contains("--event-stream-output-path \(root.path)/events-"))
        let files = try FileManager.default.contentsOfDirectory(atPath: root.path)
        #expect(!files.contains { $0.hasPrefix("events-") })
    }
}

@Test func directReplayReportsFullNamesOfFailedTests() throws {
    try withTemporaryDirectory("direct-fail") { root in
        let direct = try directTests(fakeBundle(in: root, failing: true), expected: sameNameTests, in: root)
        let result = try direct.test(environment: [:])
        #expect(result.state == .failed)
        #expect(result.failedTests == [sameNameTests[1]])
    }
}

@Test func missingEventStreamIsNotAnError() throws {
    try withTemporaryDirectory("no-stream") { root in
        let stream = try EventStream.read(root.appendingPathComponent("absent.jsonl"))
        #expect(stream == nil)
    }
}

// MARK: - N-4 canImport of platform modules

private func environment(_ os: String?, compiler: [Int]? = [6, 1, 3]) -> ConditionalCompilationEnvironment {
    ConditionalCompilationEnvironment(os: os, arch: "arm64", compilerVersion: compiler)
}

/// Which clauses of `#if condition ... #else ... #endif` keep their candidates.
private func activeClauses(_ condition: String, _ environment: ConditionalCompilationEnvironment) throws -> [String] {
    let source = "#if \(condition)\nfunc a(_ x: Int) -> Bool { x > 1 }\n#else\nfunc b(_ x: Int) -> Bool { x > 1 }\n#endif\n"
    let lines = Set(try Scanner.scan(file: "A.swift", source: source, full: false, environment: environment).map(\.line))
    return (lines.contains(2) ? ["if"] : []) + (lines.contains(4) ? ["else"] : [])
}

private let applePlatforms = ["macOS", "iOS", "tvOS", "watchOS", "visionOS"]
private let otherPlatforms = ["Linux", "Windows", "Android", "FreeBSD", "OpenBSD", "WASI"]

@Test(arguments: [
    (["Darwin", "Darwin.C", "UIKit", "AppKit", "SwiftUI", "WatchKit", "ObjectiveC", "MachO", "Security", "Combine"], otherPlatforms),
    (["Glibc", "Musl"], applePlatforms + ["Windows", "WASI"]),
    (["WinSDK", "ucrt"], applePlatforms + ["Linux", "Android", "FreeBSD", "OpenBSD", "WASI"]),
    (["WASILibc"], applePlatforms + ["Linux", "Windows", "Android", "FreeBSD", "OpenBSD"]),
    (["Android"], applePlatforms + ["Linux", "Windows", "FreeBSD", "OpenBSD", "WASI"])
])
func platformModulesAreAbsentOnlyWhereTheyCannotExist(modules: [String], absentOn: [String]) throws {
    for module in modules {
        for os in applePlatforms + otherPlatforms {
            let absent = absentOn.contains(os)
            #expect(try activeClauses("canImport(\(module))", environment(os)) == (absent ? ["else"] : ["if", "else"]), "\(module) on \(os)")
            #expect(try activeClauses("!canImport(\(module))", environment(os)) == (absent ? ["if"] : ["if", "else"]), "\(module) on \(os)")
        }
        for os in [nil, "Haiku"] {
            #expect(try activeClauses("canImport(\(module))", environment(os)) == ["if", "else"], "\(module) on \(os ?? "nil")")
        }
    }
}

@Test func otherModulesStayUnknownOnEveryPlatform() throws {
    // Linux toolchains ship CoreFoundation, so excluding its clause would drop code that is really compiled.
    let conditions = ["Foundation", "FoundationEssentials", "CoreFoundation", "MyCustomLib", "Darwin.Mach"].map { "canImport(\($0))" }
        + ["canImport(Darwin, _version: 1)"]
    for condition in conditions {
        for os in applePlatforms + otherPlatforms + [nil] {
            #expect(try activeClauses(condition, environment(os)) == ["if", "else"], "\(condition) on \(os ?? "nil")")
        }
    }
}

@Test func coreFoundationWithoutFoundationEssentialsIsImpossibleOnLinuxSinceSwift6() throws {
    let condition = "!canImport(FoundationEssentials) && canImport(CoreFoundation)"
    let reversed = "canImport(CoreFoundation) && DEBUG && !canImport(FoundationEssentials)"
    for text in [condition, reversed] {
        #expect(try activeClauses(text, environment("Linux")) == ["else"])
        // Swift 5 toolchains have no FoundationEssentials, so the clause is compiled there.
        for other in [environment("Linux", compiler: [5, 10]), environment("Linux", compiler: nil), environment("macOS"), environment(nil)] {
            #expect(try activeClauses(text, other) == ["if", "else"], "\(text) \(other)")
        }
    }
    for text in ["!canImport(FoundationEssentials) || canImport(CoreFoundation)", "canImport(FoundationEssentials) && canImport(CoreFoundation)",
                 "!canImport(FoundationEssentials) && DEBUG || canImport(CoreFoundation) && DEBUG", "\(condition) || DEBUG"] {
        #expect(try activeClauses(text, environment("Linux")) == ["if", "else"], "\(text)")
    }
}

// MARK: - N-5 backtraces in test runs

@Test func backtracesAreDisabledUnlessTheUserConfiguredThem() {
    #expect(TestEnvironment.withDefaults(["A": "1"], inherited: [:]) == ["A": "1", "SWIFT_BACKTRACE": "enable=no"])
    #expect(TestEnvironment.withDefaults(["SWIFT_BACKTRACE": "enable=yes"], inherited: [:]) == ["SWIFT_BACKTRACE": "enable=yes"])
    // Left out of the additions, so the inherited value reaches the tests unchanged.
    #expect(TestEnvironment.withDefaults(["A": "1"], inherited: ["SWIFT_BACKTRACE": "enable=yes"]) == ["A": "1"])
    #expect(TestEnvironment.withDefaults([:], inherited: ["SWIFT_BACKTRACE": ""]) == [:])
}

@Test func swiftPMAndDirectTestRunsReceiveTheBacktraceDefault() throws {
    let expected = ProcessInfo.processInfo.environment["SWIFT_BACKTRACE"] ?? "enable=no"
    try withTemporaryDirectory("backtrace") { root in
        func recorded() throws -> [String] {
            let text = try String(contentsOf: root.appendingPathComponent("backtrace"), encoding: .utf8)
            let trimmed = text.hasSuffix("\n") ? String(text.dropLast()) : text
            return trimmed.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        }
        let direct = try directTests(fakeBundle(in: root), expected: sameNameTests, in: root)
        _ = try direct.test(environment: [:])
        _ = try direct.test(environment: ["SWIFT_BACKTRACE": "enable=yes"])
        #expect(try recorded() == [expected, "enable=yes"])

        let driver = root.appendingPathComponent("fake-swift")
        try write("#!/bin/sh\nprintf '%s\\n' \"$SWIFT_BACKTRACE\" >> \"\(root.path)/backtrace\"\n", to: driver, executable: true)
        let backend = Backend(swift: driver.path, xcode: nil, buildTimeout: 30, testTimeout: 30, buildJobs: 1, swiftBuildSystem: nil)
        _ = try backend.test(direct.lane)
        _ = try backend.test(direct.lane, environment: ["SWIFT_BACKTRACE": "enable=yes"])
        #expect(try recorded() == [expected, "enable=yes", expected, "enable=yes"])
    }
}
