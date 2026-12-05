import Foundation
import Testing
@testable import TMTCore

private struct TSReviewMatrixRow {
    let dirDepth: String
    let dirKind: String
    let patternKind: String
    let mode: String
}

private let tsReviewPICTMatrix: [TSReviewMatrixRow] = [
    // Generated from docs.local/coverage-ledger/ts-review-cross-check.tsv (20 rows, 10 seeds)
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "vendor", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "vendor", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "docs_local", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "docs_local", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "tmt", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "tmt", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "normal", patternKind: "literal_metachar_file", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "normal", patternKind: "literal_metachar_file", mode: "include"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "normal", patternKind: "literal_metachar_dir", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "normal", patternKind: "glob_wildcard", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "normal", patternKind: "none", mode: "default_xcode"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "docs_local", patternKind: "glob_wildcard", mode: "include"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "tmt", patternKind: "glob_wildcard", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "vendor", patternKind: "literal_metachar_file", mode: "include"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "vendor", patternKind: "literal_metachar_dir", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "docs_local", patternKind: "literal_metachar_dir", mode: "exclude"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "tmt", patternKind: "literal_metachar_dir", mode: "include"),
    TSReviewMatrixRow(dirDepth: "nested", dirKind: "tmt", patternKind: "literal_metachar_file", mode: "include"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "docs_local", patternKind: "literal_metachar_file", mode: "include"),
    TSReviewMatrixRow(dirDepth: "root", dirKind: "vendor", patternKind: "glob_wildcard", mode: "include"),
]

@Test func tsReviewCrossCheckDirectoryAndPathPatternPICTMatrix() throws {
    let fm = FileManager.default
    for (idx, row) in tsReviewPICTMatrix.enumerated() {
        let project = fm.temporaryDirectory.appendingPathComponent("tmt-ts-review-\(idx)-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: project) }
        try fm.createDirectory(at: project, withIntermediateDirectories: true)

        let dirName: String
        switch row.dirKind {
        case "docs_local": dirName = "docs.local"
        case "vendor": dirName = "vendor"
        case "tmt": dirName = ".tmt"
        default: dirName = "App"
        }

        let relDir = row.dirDepth == "root" ? dirName : "Sources/\(dirName)"
        let targetDir = project.appendingPathComponent(relDir, isDirectory: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        let swiftBody = "public func f(_ x: Int) -> Bool { x > 0 }\n"
        try swiftBody.write(to: targetDir.appendingPathComponent("Rules?.swift"), atomically: true, encoding: .utf8)
        try swiftBody.write(to: targetDir.appendingPathComponent("RulesA.swift"), atomically: true, encoding: .utf8)

        let metaDir = targetDir.appendingPathComponent("Sub?", isDirectory: true)
        let siblingDir = targetDir.appendingPathComponent("SubX", isDirectory: true)
        try fm.createDirectory(at: metaDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        try swiftBody.write(to: metaDir.appendingPathComponent("M.swift"), atomically: true, encoding: .utf8)
        try swiftBody.write(to: siblingDir.appendingPathComponent("S.swift"), atomically: true, encoding: .utf8)

        let workspace = try Workspace(project: project, workspace: project)
        defer { try? workspace.cleanup() }

        let copiedInSeed = fm.fileExists(atPath: workspace.seed.appendingPathComponent("\(relDir)/RulesA.swift").path)
        let expectedCopied = !(row.dirDepth == "root" && (row.dirKind == "docs_local" || row.dirKind == "tmt"))
        #expect(copiedInSeed == expectedCopied, "Row \(idx): \(row)")

        let pattern: String
        switch row.patternKind {
        case "literal_metachar_file": pattern = "\(relDir)/Rules?.swift"
        case "literal_metachar_dir": pattern = "\(relDir)/Sub?"
        case "glob_wildcard": pattern = "\(relDir)/Rules*.swift"
        default: pattern = ""
        }

        let include = row.mode == "include" ? [pattern] : []
        let exclude = row.mode == "exclude" ? [pattern] : []
        let discovered = try SourceFile.discover(
            project: workspace.seed, include: include, exclude: exclude, swiftPM: false, allowed: nil
        ).map(\.path)

        let rootExcludedInDiscovery = (row.dirDepth == "root" && (row.dirKind == "docs_local" || row.dirKind == "tmt"))
        let rootVendorExcludedByDefault = (row.dirDepth == "root" && row.dirKind == "vendor" && row.mode != "include")

        if rootExcludedInDiscovery || rootVendorExcludedByDefault {
            #expect(discovered.isEmpty, "Row \(idx) should be empty: \(row), got \(discovered)")
            continue
        }

        switch (row.mode, row.patternKind) {
        case ("default_xcode", "none"):
            #expect(discovered.contains("\(relDir)/RulesA.swift"), "Row \(idx): \(row)")
            #expect(discovered.contains("\(relDir)/Rules?.swift"), "Row \(idx): \(row)")
        case ("exclude", "literal_metachar_file"):
            #expect(!discovered.contains("\(relDir)/Rules?.swift"), "Row \(idx): \(row)")
            #expect(discovered.contains("\(relDir)/RulesA.swift"), "Row \(idx): \(row)")
        case ("include", "literal_metachar_file"):
            #expect(discovered == ["\(relDir)/Rules?.swift"], "Row \(idx): \(row), got \(discovered)")
        case ("exclude", "literal_metachar_dir"):
            #expect(!discovered.contains("\(relDir)/Sub?/M.swift"), "Row \(idx): \(row)")
            #expect(discovered.contains("\(relDir)/SubX/S.swift"), "Row \(idx): \(row)")
        case ("include", "literal_metachar_dir"):
            #expect(discovered == ["\(relDir)/Sub?/M.swift"], "Row \(idx): \(row), got \(discovered)")
        case ("exclude", "glob_wildcard"):
            #expect(!discovered.contains("\(relDir)/Rules?.swift"), "Row \(idx): \(row)")
            #expect(!discovered.contains("\(relDir)/RulesA.swift"), "Row \(idx): \(row)")
            #expect(discovered.contains("\(relDir)/SubX/S.swift"), "Row \(idx): \(row)")
        case ("include", "glob_wildcard"):
            #expect(discovered == ["\(relDir)/Rules?.swift", "\(relDir)/RulesA.swift"].sorted(), "Row \(idx): \(row)")
        default:
            Issue.record("Unhandled row \(idx): \(row)")
        }
    }
}

@Test func nestedDocsLocalFixtureInvalidatesCheckpointAndBuildCacheKeyWhileRootDocsLocalStaysExcluded() throws {
    let fm = FileManager.default
    let project = fm.temporaryDirectory.appendingPathComponent("tmt-nested-fixture-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: project) }
    try fm.createDirectory(at: project.appendingPathComponent("Sources/App"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Fixtures/docs.local"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("docs.local"), withIntermediateDirectories: true)

    try "public func f(_ x: Int) -> Bool { x > 0 }\n".write(
        to: project.appendingPathComponent("Sources/App/F.swift"), atomically: true, encoding: .utf8
    )
    let nestedFixture = project.appendingPathComponent("Fixtures/docs.local/cases.json")
    try "{\"v\":1}\n".write(to: nestedFixture, atomically: true, encoding: .utf8)
    let rootNote = project.appendingPathComponent("docs.local/note.md")
    try "v1\n".write(to: rootNote, atomically: true, encoding: .utf8)

    let fakeSwift = project.deletingLastPathComponent().appendingPathComponent("fake-swift-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: fakeSwift) }
    try "#!/bin/sh\necho 'swift fixture compiler'\n".write(to: fakeSwift, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeSwift.path)

    let config = Configuration(project: project, swift: fakeSwift.path)

    let ws1 = try Workspace(project: project, workspace: project)
    defer { try? ws1.cleanup() }
    let key1 = try Journal.identity(workspace: ws1, configuration: config, candidates: [])
    let cacheKey1 = try BaselineBuildCache.key(workspace: ws1, config: config)

    // Editing root docs.local should NOT invalidate checkpoint or build cache.
    try "v2\n".write(to: rootNote, atomically: true, encoding: .utf8)
    let ws2 = try Workspace(project: project, workspace: project)
    defer { try? ws2.cleanup() }
    let key2 = try Journal.identity(workspace: ws2, configuration: config, candidates: [])
    let cacheKey2 = try BaselineBuildCache.key(workspace: ws2, config: config)
    #expect(key1 == key2)
    #expect(cacheKey1 == cacheKey2)

    // Editing nested Fixtures/docs.local/cases.json MUST invalidate checkpoint and build cache.
    try "{\"v\":2}\n".write(to: nestedFixture, atomically: true, encoding: .utf8)
    let ws3 = try Workspace(project: project, workspace: project)
    defer { try? ws3.cleanup() }
    let key3 = try Journal.identity(workspace: ws3, configuration: config, candidates: [])
    let cacheKey3 = try BaselineBuildCache.key(workspace: ws3, config: config)
    #expect(key3 != key2)
    #expect(cacheKey3 != cacheKey2)
}

@Test func literalExistingMetacharacterPathWithDotSlashPrefixDoesNotExpandAsGlob() throws {
    let fm = FileManager.default
    let project = fm.temporaryDirectory.appendingPathComponent("tmt-literal-glob-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: project) }
    try fm.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "public func a() -> Bool { true }\n".write(to: project.appendingPathComponent("Sources/Rules?.swift"), atomically: true, encoding: .utf8)
    try "public func b() -> Bool { true }\n".write(to: project.appendingPathComponent("Sources/RulesA.swift"), atomically: true, encoding: .utf8)

    let afterExclude = try SourceFile.discover(
        project: project, include: [], exclude: ["./Sources/Rules?.swift"], swiftPM: true
    ).map(\.path)
    #expect(afterExclude == ["Sources/RulesA.swift"])

    let afterInclude = try SourceFile.discover(
        project: project, include: ["./Sources/Rules?.swift"], exclude: [], swiftPM: true
    ).map(\.path)
    #expect(afterInclude == ["Sources/Rules?.swift"])

    let includeDot = try SourceFile.discover(project: project, include: ["."], exclude: [], swiftPM: true).map(\.path)
    let includeDotSlash = try SourceFile.discover(project: project, include: ["./"], exclude: [], swiftPM: true).map(\.path)
    let includeDirTrailingSlash = try SourceFile.discover(project: project, include: ["./Sources/"], exclude: [], swiftPM: true).map(\.path)
    let includeDoubleStar = try SourceFile.discover(project: project, include: ["Sources/**/*.swift"], exclude: [], swiftPM: true).map(\.path)
    let includeDoubleStarTail = try SourceFile.discover(project: project, include: ["Sources/**"], exclude: [], swiftPM: true).map(\.path)
    let includeLeadingSlash = try SourceFile.discover(project: project, include: ["/"], exclude: [], swiftPM: true).map(\.path)
    #expect(includeDot == ["Sources/Rules?.swift", "Sources/RulesA.swift"])
    #expect(includeDotSlash == includeDot)
    #expect(includeDirTrailingSlash == includeDot)
    #expect(includeDoubleStar == includeDot)
    #expect(includeDoubleStarTail == includeDot)
    #expect(includeLeadingSlash.isEmpty)

    // Hidden .swift files are skipped by default, but included if explicitly listed in SwiftPM inventory (allowed).
    try "public func hidden() -> Bool { true }\n".write(to: project.appendingPathComponent("Sources/.Hidden.swift"), atomically: true, encoding: .utf8)
    let withoutAllowed = try SourceFile.discover(project: project, include: [], exclude: [], swiftPM: true).map(\.path)
    #expect(!withoutAllowed.contains("Sources/.Hidden.swift"))
    let withAllowed = try SourceFile.discover(project: project, include: [], exclude: [], swiftPM: true, allowed: Set(["Sources/.Hidden.swift", "Sources/RulesA.swift"])).map(\.path)
    #expect(withAllowed == ["Sources/.Hidden.swift", "Sources/RulesA.swift"])
}

@Test func defaultXcodeDiscoveryIncludesNestedTestsDirAndSkipsRootTestsDir() throws {
    let fm = FileManager.default
    let project = fm.temporaryDirectory.appendingPathComponent("tmt-nested-tests-dir-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: project) }
    try fm.createDirectory(at: project.appendingPathComponent("Sources/Tests"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("MyAppTests"), withIntermediateDirectories: true)
    try "public func a() -> Bool { true }\n".write(to: project.appendingPathComponent("Sources/Tests/Rules.swift"), atomically: true, encoding: .utf8)
    try "public func b() -> Bool { true }\n".write(to: project.appendingPathComponent("MyAppTests/AppTests.swift"), atomically: true, encoding: .utf8)

    let discovered = try SourceFile.discover(project: project, include: [], exclude: [], swiftPM: false).map(\.path)
    #expect(discovered == ["Sources/Tests/Rules.swift"])
}

#if os(macOS)
@Test func gracePeriodWithLeaderExitAndDetachedChildEscalatesSafely() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-grace-detached-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let pidFile = dir.appendingPathComponent("detached.pid")

    // Leader spawns a direct child that detaches into a new session/process group (via setsid),
    // then leader exits immediately upon SIGTERM while the detached child keeps sleeping.
    let script = """
    python3 -c '
    import os, time
    os.setsid()
    with open("\(pidFile.path)", "w") as f:
        f.write(str(os.getpid()))
    time.sleep(30)
    ' &
    while [ ! -f "\(pidFile.path)" ]; do sleep 0.02; done
    trap 'exit 0' TERM
    while true; do sleep 0.05; done
    """
    let runner = ProcessRunner()
    let result = try runner.run("/bin/sh", ["-c", script], at: dir, timeout: 0.4, killGrace: 0.3)
    #expect(result.timedOut)
    #expect(!result.exitedDuringGrace)
    #expect(result.sigkillEscalated)

    // Detached child must have been terminated by cleanup.
    let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let detachedPid = try #require(Int32(pidText))
    defer { _ = kill(detachedPid, SIGKILL) }
    var stillAlive = false
    for _ in 0..<20 {
        if kill(detachedPid, 0) != 0 && errno == ESRCH {
            stillAlive = false
            break
        }
        stillAlive = true
        usleep(25_000)
    }
    #expect(!stillAlive, "Detached child \(detachedPid) should have been terminated")
}
#endif

private func isProcessAliveNonZombie(_ pid: Int32) -> Bool {
    if kill(pid, 0) != 0 && errno == ESRCH {
        return false
    }
    #if os(Linux)
    if let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
       let rparen = stat.lastIndex(of: ")") {
        let after = stat.index(after: rparen)
        if after < stat.endIndex {
            let stateStart = stat.index(after: after)
            if stateStart < stat.endIndex {
                let state = stat[stateStart]
                if state == "Z" || state == "X" { return false }
            }
        }
    }
    #endif
    return true
}

@Test func gracePeriodWithLeaderExitAndSameGroupChildEscalatesAndCleansUp() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-grace-samegroup-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    let pidFile = dir.appendingPathComponent("child.pid")

    // Leader exits immediately on SIGTERM while a same-group child ignores SIGTERM and sleeps.
    let script = """
    /bin/sh -c 'trap "" TERM; echo $$ > "\(pidFile.path)"; sleep 30' &
    while [ ! -f "\(pidFile.path)" ]; do sleep 0.02; done
    trap 'exit 0' TERM
    while true; do sleep 0.05; done
    """
    let runner = ProcessRunner()
    let result = try runner.run("/bin/sh", ["-c", script], at: dir, timeout: 0.4, killGrace: 0.3)
    #expect(result.timedOut)
    #expect(!result.exitedDuringGrace)
    #expect(result.sigkillEscalated)

    let pidText = try String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
    let childPid = try #require(Int32(pidText))
    defer { _ = kill(childPid, SIGKILL) }
    var stillAlive = false
    for _ in 0..<20 {
        if !isProcessAliveNonZombie(childPid) {
            stillAlive = false
            break
        }
        stillAlive = true
        usleep(25_000)
    }
    #expect(!stillAlive, "Same-group child \(childPid) should have been terminated by SIGKILL")
}

@Test func workspaceRootExcludesProjectLevelWorktreesAndKeepsNestedFixtures() throws {
    let fm = FileManager.default
    let workspaceRoot = fm.temporaryDirectory.appendingPathComponent("tmt-ws-root-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: workspaceRoot) }
    let project = workspaceRoot.appendingPathComponent("App", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent(".worktree/branchA"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Fixtures/docs.local"), withIntermediateDirectories: true)
    try "public func a() -> Bool { true }\n".write(to: project.appendingPathComponent("Sources/A.swift"), atomically: true, encoding: .utf8)
    try "ignored\n".write(to: project.appendingPathComponent(".worktree/branchA/X.swift"), atomically: true, encoding: .utf8)
    try "{\"k\":1}\n".write(to: project.appendingPathComponent("Fixtures/docs.local/data.json"), atomically: true, encoding: .utf8)

    let ws = try Workspace(project: project, workspace: workspaceRoot)
    defer { try? ws.cleanup() }
    #expect(!fm.fileExists(atPath: ws.seed.appendingPathComponent("App/.worktree/branchA/X.swift").path))
    #expect(fm.fileExists(atPath: ws.seed.appendingPathComponent("App/Fixtures/docs.local/data.json").path))
}

@Test func gracePeriodWhenLeaderAndSameGroupChildExitCleanlySetsExitedDuringGrace() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tmt-grace-clean-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: dir) }
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)

    let script = """
    sleep 30 &
    child=$!
    trap 'kill $child 2>/dev/null; wait $child 2>/dev/null; exit 0' TERM
    while true; do sleep 0.05; done
    """
    let runner = ProcessRunner()
    let result = try runner.run("/bin/sh", ["-c", script], at: dir, timeout: 0.3, killGrace: 2.0)
    #expect(result.timedOut)
    #expect(result.exitedDuringGrace)
    #expect(!result.sigkillEscalated)
}

@Test func xcodebuildSignalAbortProducesIncompleteAndExit3NotKilled() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-xcode-sigabrt-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("App", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Demo.xcodeproj"), withIntermediateDirectories: true)
    try "public func ok(_ x: Int) -> Bool { x > 0 }\n".write(
        to: project.appendingPathComponent("Sources/Rules.swift"), atomically: true, encoding: .utf8
    )

    let fakeXcrun = root.appendingPathComponent("xcrun")
    let script = #"""
    #!/bin/sh
    if [ "$1" = "xcodebuild" ] && [ "$2" = "-version" ]; then
      echo "Xcode 16.0"
      exit 0
    fi
    if [ "$1" = "xcodebuild" ] && [ "$2" = "build-for-testing" ]; then
      derived=""
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "-derivedDataPath" ]; then derived="$2"; shift; fi
        shift
      done
      mkdir -p "$derived/Build/Intermediates.noindex"
      printf '%s\n' "$PWD/Sources/Rules.swift" > "$derived/Build/Intermediates.noindex/App.SwiftFileList"
      exit 0
    fi
    if [ "$1" = "xcodebuild" ] && [ "$2" = "test-without-building" ]; then
      if grep -q "x > 0" Sources/Rules.swift; then
        echo "Test Suite 'All tests' started."
        echo "Test Case '-[DemoTests testOk]' passed (0.001 seconds)."
        exit 0
      else
        echo "Test Suite 'All tests' started."
        kill -ABRT $$
      fi
    fi
    if [ "$1" = "xcresulttool" ] && [ "$3" = "test-results" ] && [ "$4" = "summary" ]; then
      printf '{"passedTests":1,"failedTests":0,"skippedTests":0,"testFailures":[]}\n'
      exit 0
    fi
    if [ "$1" = "xcresulttool" ] && [ "$3" = "test-results" ] && [ "$4" = "tests" ]; then
      printf '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"DemoTests/testOk","result":"Passed"}]}\n'
      exit 0
    fi
    exit 1
    """#
    try script.write(to: fakeXcrun, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeXcrun.path)

    var config = Configuration(project: project, swift: fakeXcrun.path)
    config.xcrun = fakeXcrun.path
    config.xcode = XcodeConfiguration(container: "Demo.xcodeproj", scheme: "Demo", destination: "platform=macOS")
    config.sourceOnly = true
    config.jobs = 1

    let report = try Campaign.run(config)
    #expect(report.candidates >= 1)
    #expect(report.findings.allSatisfy { $0.status == .error }, "findings: \(report.findings.map { ($0.status.rawValue, $0.detail) })")
    #expect(report.findings.allSatisfy { ($0.detail ?? "").contains("SIGABRT") }, "findings: \(report.findings.map { ($0.status.rawValue, $0.detail) })")
    #expect(report.evaluation == "incomplete")
    #expect(report.exitCode == 3)
}

@Test func xcodebuildTestHostFatalErrorStillCountsAsKilled() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-xcode-fatal-\(UUID().uuidString)", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let project = root.appendingPathComponent("App", isDirectory: true)
    try fm.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try fm.createDirectory(at: project.appendingPathComponent("Demo.xcodeproj"), withIntermediateDirectories: true)
    try "public func ok(_ x: Int) -> Bool { x > 0 }\n".write(
        to: project.appendingPathComponent("Sources/Rules.swift"), atomically: true, encoding: .utf8
    )

    let fakeXcrun = root.appendingPathComponent("xcrun")
    let script = #"""
    #!/bin/sh
    if [ "$1" = "xcodebuild" ] && [ "$2" = "-version" ]; then
      echo "Xcode 16.0"
      exit 0
    fi
    if [ "$1" = "xcodebuild" ] && [ "$2" = "build-for-testing" ]; then
      derived=""
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "-derivedDataPath" ]; then derived="$2"; shift; fi
        shift
      done
      mkdir -p "$derived/Build/Intermediates.noindex"
      printf '%s\n' "$PWD/Sources/Rules.swift" > "$derived/Build/Intermediates.noindex/App.SwiftFileList"
      exit 0
    fi
    if [ "$1" = "xcodebuild" ] && [ "$2" = "test-without-building" ]; then
      if grep -q "x > 0" Sources/Rules.swift; then
        echo "Test Suite 'All tests' started."
        echo "Test Case '-[DemoTests testOk]' passed (0.001 seconds)."
        exit 0
      else
        echo "Test Suite 'All tests' started."
        echo "Fatal error: Index out of range"
        exit 65
      fi
    fi
    if [ "$1" = "xcresulttool" ] && [ "$3" = "test-results" ] && [ "$4" = "summary" ]; then
      printf '{"passedTests":1,"failedTests":0,"skippedTests":0,"testFailures":[]}\n'
      exit 0
    fi
    if [ "$1" = "xcresulttool" ] && [ "$3" = "test-results" ] && [ "$4" = "tests" ]; then
      printf '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"DemoTests/testOk","result":"Passed"}]}\n'
      exit 0
    fi
    exit 1
    """#
    try script.write(to: fakeXcrun, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fakeXcrun.path)

    var config = Configuration(project: project, swift: fakeXcrun.path)
    config.xcrun = fakeXcrun.path
    config.xcode = XcodeConfiguration(container: "Demo.xcodeproj", scheme: "Demo", destination: "platform=macOS")
    config.sourceOnly = true
    config.jobs = 1

    let report = try Campaign.run(config)
    #expect(report.candidates >= 1)
    #expect(report.findings.allSatisfy { $0.status == .killed }, "findings: \(report.findings.map { ($0.status.rawValue, $0.detail) })")
    #expect(report.evaluation == "complete")
    #expect(report.exitCode == 0)
}
