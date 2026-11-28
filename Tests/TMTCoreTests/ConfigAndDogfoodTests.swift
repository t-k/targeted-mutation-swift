import Foundation
import Testing
@testable import TMTCore

@Test func projectConfigDiscoversTomlAndJsonAndRejectsAmbiguityAndInvalidInputs() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-cfg-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)

    #expect(try ProjectConfig.discover(in: root) == nil)

    let toml = root.appendingPathComponent("tmt.toml")
    try """
    # Sample project defaults
    full = true
    deterministic = true
    jobs = 2
    timeout = 30.5
    include = [
      "Sources/Core/**/*.swift",
      "Sources/App.swift",
    ]
    exclude_rule = ["empty-block"]
    format = "json"
    progress = true
    """.write(to: toml, atomically: true, encoding: .utf8)

    let discovered = try ProjectConfig.discover(in: root)
    let loaded = try #require(discovered)
    #expect(loaded.full == true)
    #expect(loaded.deterministic == true)
    #expect(loaded.jobs == 2)
    #expect(loaded.timeout == 30.5)
    #expect(loaded.includes == ["Sources/Core/**/*.swift", "Sources/App.swift"])
    #expect(loaded.excludedRules == ["empty-block"])
    #expect(loaded.format == "json")
    #expect(loaded.progress == true)

    // Ambiguous config files must be rejected.
    let jsonFile = root.appendingPathComponent("tmt.json")
    try #"{"jobs": 4}"#.write(to: jsonFile, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.discover(in: root) }

    // Explicit JSON load works and rejects booleans for integer fields.
    let explicit = try ProjectConfig.load(from: jsonFile)
    #expect(explicit.jobs == 4)

    let badKey = root.appendingPathComponent("bad.json")
    try #"{"unknown_option": true}"#.write(to: badKey, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badKey) }

    let badBidi = root.appendingPathComponent("bidi.json")
    try "{\"filter\": \"ok\u{202E}bad\"}".write(to: badBidi, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badBidi) }

    let badJobs = root.appendingPathComponent("badjobs.toml")
    try "jobs = 999\n".write(to: badJobs, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: badJobs) }

    let boolAsInt = root.appendingPathComponent("boolint.json")
    try #"{"jobs": true}"#.write(to: boolAsInt, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: boolAsInt) }

    let hugeInt = root.appendingPathComponent("huge.json")
    try #"{"jobs": 9223372036854775808}"#.write(to: hugeInt, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) { _ = try ProjectConfig.load(from: hugeInt) }

    let crlfToml = root.appendingPathComponent("crlf.toml")
    try "# comment\r\nfull = true\r\njobs = 3\r\ncheckpoint_reset_on_mismatch = true\r\n".write(to: crlfToml, atomically: true, encoding: .utf8)
    let crlfLoaded = try ProjectConfig.load(from: crlfToml)
    #expect(crlfLoaded.full == true && crlfLoaded.jobs == 3 && crlfLoaded.checkpointResetOnMismatch == true)
}

@Test func excludeRuleStringEmptyMessagesFiltersOnlyMessageStringsInPreview() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-exmsg-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try """
    func ok(_ x: Int) -> String {
        print("log message")
        return "API_OK"
    }
    """.write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: dir, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    config.full = true
    config.excludedRules = ["string-empty:messages"]
    let items = try Campaign.preview(config).filter { $0.rule == "string-empty" }
    #expect(items.map(\.before) == ["\"API_OK\""])

    // Replaying a prior survivor set that includes a message string ID must not fail as stale.
    var unfiltered = config
    unfiltered.excludedRules = []
    let allStringIDs = Set(try Campaign.preview(unfiltered).filter { $0.rule == "string-empty" }.map(\.id))
    #expect(allStringIDs.count == 2)
    var replayConfig = config
    replayConfig.replayIDs = allStringIDs
    let replayed = try Campaign.preview(replayConfig)
    #expect(replayed.map(\.before) == ["\"API_OK\""])
}

@Test func excludeRuleFiltersOutSelectedRules() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-exrule-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    try "func ok(_ x: Int) -> Bool { return x >= 10 }\n".write(to: dir.appendingPathComponent("A.swift"), atomically: true, encoding: .utf8)
    var config = Configuration(project: dir, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "Unused.xcodeproj", scheme: "Unused", destination: "platform=macOS")
    config.excludedRules = ["integer-threshold"]
    let items = try Campaign.preview(config)
    #expect(!items.isEmpty)
    #expect(items.allSatisfy { $0.rule != "integer-threshold" })
}

@Test func sourceMapExactLineStartsFinalLineAndNegativeReplaceRange() throws {
    let text = "abc\ndef\nghi"
    let map = SourceMap(text)
    // Exact line start offsets exercise starts[mid] == offset in binary search.
    #expect(map.location(0).line == 1)
    #expect(map.location(4).line == 2)
    #expect(map.location(4).byte == 1)
    #expect(map.location(8).line == 3)
    #expect(map.location(8).byte == 1)
    // Final line without trailing newline exercises number == starts.count.
    #expect(map.line(1) == "abc")
    #expect(map.line(2) == "def")
    #expect(map.line(3) == "ghi")
    // Negative lowerBound must throw rather than trapping.
    #expect(throws: TMTError.self) {
        _ = try replacing(in: text, range: -1..<0, expected: "", with: "x")
    }
}

@Test func telemetryEmitsFinalCandidateImmediatelyAndAggregatesTiming() throws {
    final class Collector: @unchecked Sendable {
        let lock = NSLock()
        var messages: [String] = []
        func append(_ msg: String) { lock.lock(); messages.append(msg); lock.unlock() }
        func snapshot() -> [String] { lock.lock(); defer { lock.unlock() }; return messages }
    }
    let collector = Collector()
    let telemetry = Telemetry { collector.append($0) }
    let candidates = try Scanner.scan(file: "F.swift", source: "func ok(_ x: Int) -> Bool { return x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    telemetry.selected(2, resumed: 0)
    telemetry.complete(Finding(candidates[0], .killed, "test"))
    // Second completion happens well within 1s, but completed.count == total must flush immediately.
    telemetry.complete(Finding(candidates[1], .killed, "test"))
    let afterTwo = collector.snapshot()
    #expect(afterTwo.contains { $0.contains("Completed 1/2") })
    #expect(afterTwo.contains { $0.contains("Completed 2/2") })

    let countBefore = afterTwo.count
    telemetry.complete(Finding(candidates[1], .killed, "test"))
    #expect(collector.snapshot().count == countBefore)

    telemetry.measure("phase-a") {}
    telemetry.measure("phase-a") {}
    #expect(telemetry.snapshot()["phase-a"]?.invocations == 2)
}

@Test func instrumentationAppliesMultipleFilesAndSkipsUnmatchedFiles() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-inst-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("Pkg", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Pkg"), withIntermediateDirectories: true)
    let srcA = "public func a(_ x: Int) -> Bool { return x >= 10 }\npublic func b(_ y: Int) -> Bool { return y < 5 }\n"
    let srcB = "public func c(_ z: Int) -> Bool { return z == 1 }\n"
    let srcEmpty = "public let constant = 42\n"
    try srcA.write(to: project.appendingPathComponent("Sources/Pkg/A.swift"), atomically: true, encoding: .utf8)
    try srcB.write(to: project.appendingPathComponent("Sources/Pkg/B.swift"), atomically: true, encoding: .utf8)
    try srcEmpty.write(to: project.appendingPathComponent("Sources/Pkg/C.swift"), atomically: true, encoding: .utf8)

    let ws = try Workspace(project: project, workspace: project)
    defer { try? ws.cleanup() }
    let lane = try ws.makeLane("inst")
    let sources = [
        "Sources/Pkg/A.swift": SourceFile(path: "Sources/Pkg/A.swift", text: srcA),
        "Sources/Pkg/B.swift": SourceFile(path: "Sources/Pkg/B.swift", text: srcB),
        "Sources/Pkg/C.swift": SourceFile(path: "Sources/Pkg/C.swift", text: srcEmpty)
    ]
    let candidates = try Scanner.scan(file: "Sources/Pkg/A.swift", source: srcA, full: false) +
        Scanner.scan(file: "Sources/Pkg/B.swift", source: srcB, full: false)
    let variants = try Instrumentation.apply(candidates: candidates, sources: sources, to: lane)
    #expect(variants.count == candidates.count)
    let rewrittenA = try String(contentsOf: lane.source("Sources/Pkg/A.swift"), encoding: .utf8)
    let rewrittenC = try String(contentsOf: lane.source("Sources/Pkg/C.swift"), encoding: .utf8)
    #expect(rewrittenA.contains("recordMutant"))
    #expect(rewrittenA.contains("observe("))
    #expect(rewrittenC == srcEmpty)
}

@Test func runtimeTrapAfterSuiteStartCountsAsKilledWhilePreStartCrashStaysError() {
    let crashAfterStart = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "◇ Test run started.\n◇ Test foo() started.\nSwift/ContiguousArrayBuffer.swift: Fatal error: Index out of range\n"
    )
    let parsedCrash = TestResult.parse(crashAfterStart)
    #expect(parsedCrash.state == .crashed)
    #expect(Assessment.source(parsedCrash, baseline: ["swift-testing:foo()"]) == .killed)

    let crashBeforeStart = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "dyld: Library not loaded\n"
    )
    let parsedPre = TestResult.parse(crashBeforeStart)
    #expect(parsedPre.state == .unconfirmed)
    #expect(Assessment.source(parsedPre, baseline: ["swift-testing:foo()"]) == .error)

    let traceFailure = CommandResult(
        code: 0, signal: 5, timedOut: false,
        output: "◇ Test run started.\n◇ Test foo() started.\nFatal error: Could not write targeted-mutation-swift trace\n"
    )
    #expect(TestResult.parse(traceFailure).state == .unconfirmed)
}

@Test func minScoreGateAndMarkdownHtmlReportsEscapeUntrustedText() throws {
    let candidates = try Scanner.scan(file: "Sources/A<script>.swift", source: "func ok(_ x: Int) -> Bool { return x >= 10 }", full: false)
    try #require(candidates.count >= 2)
    let findings = [
        Finding(candidates[0], .killed, "replayed"),
        Finding(candidates[1], .survivor, "source-replay", "detail <img onerror=alert(1)> | pipe")
    ]
    let passGate = Report(findings: findings, stats: RunStats(), elapsedSeconds: 1.5, minScore: 50.0)
    #expect(passGate.mutationScore == 50.0)
    #expect(passGate.exitCode == 0)

    let failGate = Report(findings: findings, stats: RunStats(), elapsedSeconds: 1.5, minScore: 80.0)
    #expect(failGate.exitCode == 2)

    let incompleteGate = Report(findings: findings + [Finding(candidates[0], .timeout, "source-replay")],
                                stats: RunStats(), elapsedSeconds: 1.5, minScore: 0.0)
    #expect(incompleteGate.exitCode == 3)

    let md = String(decoding: try Reporting.report(failGate, as: .markdown), as: UTF8.self)
    #expect(md.contains("50.0% (min 80.0%)"))
    #expect(md.contains("\\| pipe"))
    #expect(md.contains("&lt;img onerror=alert(1)&gt;"))
    #expect(!md.contains("<img onerror"))

    let html = String(decoding: try Reporting.report(failGate, as: .html), as: UTF8.self)
    #expect(html.contains("&lt;script&gt;"))
    #expect(html.contains("&lt;img onerror=alert(1)&gt;"))
    #expect(!html.contains("<script>"))
    #expect(!html.contains("<img onerror"))
    #expect(html.contains(candidates[0].id))
    #expect(html.contains(candidates[1].id))
}

@Test func memberComparisonsAndConditionBooleansReceiveSharedSchema() throws {
    let source = """
    struct Box {
        let count: Int
        let ready: Bool
        let enabled: Bool
        func check(_ limit: Int) -> Int {
            if self.count >= limit { return 1 }
            if ready && enabled { return 2 }
            if !ready { return 3 }
            return 0
        }
    }
    """
    let items = try Scanner.scan(file: "Box.swift", source: source, full: true)
    let memberCmp = try #require(items.first { $0.line == 6 && $0.rule == "comparison-boundary" })
    #expect(memberCmp.schema != nil)
    #expect(memberCmp.schema?.integerParameter == nil)
    let condLogical = try #require(items.first { $0.line == 7 && $0.rule == "logical-operator" })
    #expect(condLogical.schema != nil)
    let condNot = try #require(items.first { $0.line == 8 && $0.rule == "remove-not" })
    #expect(condNot.schema != nil)
}

@Test func projectSupportDiagnosesUnsupportedNestedAndXcodeDirectories() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-proj-diag-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)

    // 1. Missing path and regular file path.
    let missing = root.appendingPathComponent("does-not-exist", isDirectory: true)
    do {
        try ProjectSupport.requireSwiftPackageManifest(at: missing)
        Issue.record("Expected TMTError for missing directory")
    } catch let error as TMTError {
        #expect(error.description.contains("does not exist"))
        #expect(error.description.contains("SwiftPM packages and Xcode projects or workspaces"))
        #expect(!error.description.contains("--xcode"))
    }

    let plainFile = root.appendingPathComponent("shader.metal")
    try "kernel void f() {}\n".write(to: plainFile, atomically: true, encoding: .utf8)
    do {
        try ProjectSupport.requireSwiftPackageManifest(at: plainFile)
        Issue.record("Expected TMTError for regular file")
    } catch let error as TMTError {
        #expect(error.description.contains("not a directory"))
        #expect(!error.description.contains("--xcode"))
    }

    // 2. Directory with no Swift project at all (e.g. Python/Rust/Metal repo).
    let nonSwift = root.appendingPathComponent("non-swift", isDirectory: true)
    try fm.createDirectory(at: nonSwift, withIntermediateDirectories: true)
    try "fn main() {}\n".write(to: nonSwift.appendingPathComponent("main.rs"), atomically: true, encoding: .utf8)
    try "print('hi')\n".write(to: nonSwift.appendingPathComponent("app.py"), atomically: true, encoding: .utf8)
    // A regular file or empty bundle without pbxproj/xcworkspacedata must not trigger the --xcode hint.
    try "not a bundle".write(to: nonSwift.appendingPathComponent("Fake.xcodeproj"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: nonSwift.appendingPathComponent("Empty.xcodeproj"), withIntermediateDirectories: true)
    try fm.createDirectory(at: nonSwift.appendingPathComponent("Empty.xcworkspace"), withIntermediateDirectories: true)
    do {
        try ProjectSupport.requireSwiftPackageManifest(at: nonSwift, supportsXcode: true)
        Issue.record("Expected TMTError for non-Swift directory")
    } catch let error as TMTError {
        #expect(error.description.contains("No Package.swift at \(nonSwift.path)"))
        #expect(error.description.contains("SwiftPM packages and Xcode projects or workspaces"))
        #expect(error.description.contains("monorepo"))
        #expect(error.description.contains("Swift package subdirectory"))
        #expect(!error.description.contains("--xcode"))
        #expect(!error.description.contains("found nearby:"))
    }

    // 3. Monorepo with a single nested SwiftPM package, plus excluded/hidden/symlink packages below display cap.
    let monoOne = root.appendingPathComponent("mono-one", isDirectory: true)
    let nestedPkg = monoOne.appendingPathComponent("packages/Core", isDirectory: true)
    try fm.createDirectory(at: nestedPkg, withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(
        to: nestedPkg.appendingPathComponent("Package.swift"),
        atomically: true,
        encoding: .utf8
    )
    for ignored in ["node_modules/ignored", ".hidden/ignored"] {
        let dir = monoOne.appendingPathComponent(ignored, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try "// swift-tools-version: 6.0\n".write(
            to: dir.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
    }
    try fm.createSymbolicLink(
        at: monoOne.appendingPathComponent("a-linked-pkg"),
        withDestinationURL: nestedPkg
    )
    #expect(ProjectSupport.findNestedSwiftPackages(in: monoOne) == ["packages/Core"])
    do {
        try ProjectSupport.requireSwiftPackageManifest(at: monoOne, supportsXcode: true)
        Issue.record("Expected TMTError for monorepo root without top-level Package.swift")
    } catch let error as TMTError {
        #expect(error.description.contains("SwiftPM packages and Xcode projects or workspaces"))
        #expect(error.description.contains("found nearby: packages/Core"))
        #expect(!error.description.contains("--xcode"))
    }
    // Pointing directly at the nested SwiftPM package succeeds.
    try ProjectSupport.requireSwiftPackageManifest(at: nestedPkg)

    // 4. Monorepo with >3 nested packages truncates preview with ellipsis.
    let monoMany = root.appendingPathComponent("mono-many", isDirectory: true)
    for name in ["alpha", "beta", "gamma", "delta"] {
        let dir = monoMany.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        try "// swift-tools-version: 6.0\n".write(
            to: dir.appendingPathComponent("Package.swift"),
            atomically: true,
            encoding: .utf8
        )
    }
    let manyMessage = ProjectSupport.missingManifestDiagnostic(at: monoMany, supportsXcode: true)
    #expect(manyMessage.contains("found nearby: alpha, beta, delta, ..."))
    #expect(!manyMessage.contains("--xcode"))

    // 5. Directory with a single valid .xcodeproj containing shell metacharacters is single-quoted safely.
    let xcodeSingle = root.appendingPathComponent("xcode-single", isDirectory: true)
    let trickyName = "My App's $(id);`uname`.xcodeproj"
    let trickyDir = xcodeSingle.appendingPathComponent(trickyName, isDirectory: true)
    try fm.createDirectory(at: trickyDir, withIntermediateDirectories: true)
    try "// pbxproj\n".write(to: trickyDir.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
    let singleMessage = ProjectSupport.missingManifestDiagnostic(at: xcodeSingle, supportsXcode: true)
    #expect(singleMessage.contains("pass --xcode 'My App'\\''s $(id);`uname`.xcodeproj' --scheme <SCHEME>."))

    // 6. On non-macOS (supportsXcode: false), Xcode container is noted without suggesting --xcode, and nested SwiftPM is still shown.
    let linuxNested = xcodeSingle.appendingPathComponent("swift-lib", isDirectory: true)
    try fm.createDirectory(at: linuxNested, withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(
        to: linuxNested.appendingPathComponent("Package.swift"),
        atomically: true,
        encoding: .utf8
    )
    let linuxMessage = ProjectSupport.missingManifestDiagnostic(at: xcodeSingle, supportsXcode: false)
    #expect(linuxMessage.contains("Xcode analysis requires macOS"))
    #expect(!linuxMessage.contains("--xcode"))
    #expect(linuxMessage.contains("found nearby: swift-lib"))

    // 7. Directory with both valid .xcodeproj and .xcworkspace prioritizes .xcworkspace.
    let xcodeBoth = root.appendingPathComponent("xcode-both", isDirectory: true)
    let zebraProj = xcodeBoth.appendingPathComponent("Zebra.xcodeproj", isDirectory: true)
    let appWs = xcodeBoth.appendingPathComponent("App.xcworkspace", isDirectory: true)
    try fm.createDirectory(at: zebraProj, withIntermediateDirectories: true)
    try fm.createDirectory(at: appWs, withIntermediateDirectories: true)
    try "// pbxproj\n".write(to: zebraProj.appendingPathComponent("project.pbxproj"), atomically: true, encoding: .utf8)
    try "<Workspace/>\n".write(to: appWs.appendingPathComponent("contents.xcworkspacedata"), atomically: true, encoding: .utf8)
    let bothMessage = ProjectSupport.missingManifestDiagnostic(at: xcodeBoth, supportsXcode: true)
    #expect(bothMessage.contains("Found Xcode projects/workspaces (App.xcworkspace, Zebra.xcodeproj); pass --xcode <PATH> --scheme <SCHEME>."))
    let bothLinuxMessage = ProjectSupport.missingManifestDiagnostic(at: xcodeBoth, supportsXcode: false)
    #expect(bothLinuxMessage.contains("Found Xcode projects/workspaces (App.xcworkspace, Zebra.xcodeproj), but Xcode analysis requires macOS."))
    #expect(!bothLinuxMessage.contains("--xcode"))

    // 8. Nested SwiftPM package inside another depth-1 SwiftPM package (e.g. SDK/Package.swift and SDK/Examples/Package.swift).
    let nestedInPkg = root.appendingPathComponent("sdk-repo", isDirectory: true)
    let sdkDir = nestedInPkg.appendingPathComponent("SDK", isDirectory: true)
    let examplesDir = sdkDir.appendingPathComponent("Examples", isDirectory: true)
    try fm.createDirectory(at: examplesDir, withIntermediateDirectories: true)
    try "// swift-tools-version: 6.0\n".write(to: sdkDir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    try "// swift-tools-version: 6.0\n".write(to: examplesDir.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    #expect(ProjectSupport.findNestedSwiftPackages(in: nestedInPkg) == ["SDK", "SDK/Examples"])

    // 9. Directory where Package.swift is itself a directory is still rejected.
    let dirManifest = root.appendingPathComponent("dir-manifest", isDirectory: true)
    try fm.createDirectory(at: dirManifest.appendingPathComponent("Package.swift"), withIntermediateDirectories: true)
    #expect(throws: TMTError.self) {
        try ProjectSupport.requireSwiftPackageManifest(at: dirManifest)
    }
}
