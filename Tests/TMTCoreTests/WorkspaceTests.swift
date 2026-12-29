import Foundation
import Testing
@testable import TMTCore

@Test func snapshotInventoriesRegularSourceFiles() throws {
    let manager = FileManager.default
    let project = manager.temporaryDirectory.appendingPathComponent("snapshot-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: project) }
    try manager.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "func answer(_ n: Int) -> Bool { n > 0 }".write(to: project.appendingPathComponent("Sources/F.swift"),
        atomically: true, encoding: .utf8)
    let workspace = try Workspace(project: project, workspace: project)
    defer { try? workspace.cleanup() }
    let files = try SourceFile.discover(project: workspace.seed, include: [], exclude: [], swiftPM: true)
    #expect(workspace.projectPath.isEmpty)
    let entries = try manager.subpathsOfDirectory(atPath: workspace.seed.path)
    #expect(files.map(\.path) == ["Sources/F.swift"],
        Comment(rawValue: "\(workspace.seed.path) / \(entries)"))
    let lane = try workspace.makeLane("unit")
    try "changed".write(to: lane.source("Sources/F.swift"), atomically: true, encoding: .utf8)
    #expect(try String(contentsOf: project.appendingPathComponent("Sources/F.swift"), encoding: .utf8) == files.first?.text)
}

@Test func everyTestInvocationStartsWithTheSameCheckoutBytes() throws {
    let manager = FileManager.default
    let project = manager.temporaryDirectory.appendingPathComponent("snapshot-test-\(UUID().uuidString)", isDirectory: true)
    defer { try? manager.removeItem(at: project) }
    try manager.createDirectory(at: project, withIntermediateDirectories: false)
    let source = project.appendingPathComponent("source.txt")
    try "original".write(to: source, atomically: true, encoding: .utf8)
    let workspace = try Workspace(project: project, workspace: project)
    defer { try? workspace.cleanup() }
    let lane = try workspace.makeLane("unit")
    for _ in 0..<2 {
        try lane.withRestoredCheckout {
            #expect(!manager.fileExists(atPath: lane.source("state").path))
            #expect(try String(contentsOf: lane.source("source.txt"), encoding: .utf8) == "original")
            try "marker".write(to: lane.source("state"), atomically: true, encoding: .utf8)
            try "changed".write(to: lane.source("source.txt"), atomically: true, encoding: .utf8)
        }
    }
    #expect(try String(contentsOf: source, encoding: .utf8) == "original")
}

@Test func optInBuildCacheUsesOnlyPristineArtifactsAndRevalidatesEqualSizeChanges() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-cache-test-\(UUID())", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    let project = root.appendingPathComponent("Build", isDirectory: true)
    let sources = project.appendingPathComponent("Sources/Rules", isDirectory: true)
    try manager.createDirectory(at: sources, withIntermediateDirectories: true)
    let source = sources.appendingPathComponent("Rules.swift")
    let original = "public func value() -> Bool { return true  }\n"
    let broken = "public func value() -> Bool { return false }\n"
    try original.write(to: source, atomically: true, encoding: .utf8)
    let driver = root.appendingPathComponent("swift")
    let script = #"""
    #!/bin/sh
    case "$1" in
      --version) echo 'swift fixture compiler' ;;
      package) printf '%s\n' '{"targets":[{"path":"Sources/Rules","sources":["Rules.swift"],"type":"library"}]}' ;;
      build|test)
        command="$1"
        shift
        while [ "$#" -gt 0 ]; do
          case "$1" in
            --package-path) project="$2"; shift ;;
            --scratch-path) scratch="$2"; shift ;;
          esac
          shift
        done
        if [ -e "$scratch/faulty" ]; then
          if [ "$command" = build ]; then exit 0; fi
          echo 'Broken test executable'
          exit 1
        fi
        if [ "$command" = build ]; then
          mkdir -p "$scratch"
          case "$(cat "$project/Sources/Rules/Rules.swift")" in
            *'return true'*) echo pass > "$scratch/compiled" ;;
            *) echo fail > "$scratch/compiled" ;;
          esac
        else
          if [ "$(cat "$scratch/compiled")" = pass ]; then
            echo "Test Case '-[RulesTests testValue]' passed (0.001 seconds)."
            echo "Test Suite 'All tests' passed at 2026-11-26."
            echo 'Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds'
          else
            echo "Test Case '-[RulesTests testValue]' failed (0.001 seconds)."
            echo "Test Suite 'All tests' failed at 2026-11-26."
            echo 'Executed 1 test, with 1 failure (0 unexpected) in 0.001 seconds'
            exit 1
          fi
        fi ;;
    esac
    """#
    try script.write(to: driver, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: project, swift: driver.path)
    config.full = true
    config.sourceOnly = true
    config.jobs = 1
    config.buildCache = root.appendingPathComponent("Cache")
    let cold = try Campaign.run(config)
    #expect(cold.stats.buildCache == "miss")
    let warm = try Campaign.run(config)
    #expect(warm.stats.buildCache == "hit")
    #expect(cold.counts == warm.counts && warm.counts == ["killed": 2])
    let cacheRoot = try #require(config.buildCache)
    let slot = try #require(try manager.contentsOfDirectory(at: cacheRoot, includingPropertiesForKeys: nil).first)
    let image = slot.appendingPathComponent("baseline/build", isDirectory: true)
    #expect(!manager.fileExists(atPath: image.appendingPathComponent("Sources").path))
    try "broken".write(to: image.appendingPathComponent("faulty"), atomically: true, encoding: .utf8)
    let recovered = try Campaign.run(config)
    #expect(recovered.stats.buildCache == "miss")
    #expect(recovered.counts == warm.counts)
    let date = try #require(try manager.attributesOfItem(atPath: source.path)[.modificationDate] as? Date)
    #expect(original.utf8.count == broken.utf8.count)
    let changed = original.replacingOccurrences(of: "value", with: "other")
    try changed.write(to: source, atomically: true, encoding: .utf8)
    try manager.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
    #expect(try Campaign.run(config).stats.buildCache == "miss")
    try broken.write(to: source, atomically: true, encoding: .utf8)
    try manager.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
    #expect(throws: TMTError.self) { try Campaign.run(config) }
    #expect(try String(contentsOf: source, encoding: .utf8) == broken)
    config.buildCache = project.appendingPathComponent("inside")
    #expect(throws: TMTError.self) { try Campaign.run(config) }
    #expect(!manager.fileExists(atPath: try #require(config.buildCache).path))
}

@Test func danglingRelativeSymlinkEscapingWorkspaceIsRejected() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-symlink-\(UUID())", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    let project = root.appendingPathComponent("App", isDirectory: true)
    try manager.createDirectory(at: project, withIntermediateDirectories: true)
    try manager.createSymbolicLink(atPath: project.appendingPathComponent("escape").path,
                                   withDestinationPath: "../../../nonexistent-outside-target")
    #expect(throws: TMTError.self) {
        _ = try Workspace(project: project, workspace: project)
    }
}

@Test func checkpointIdentityChangesWhenFilePermissionsChange() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-perm-\(UUID())", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    try manager.createDirectory(at: root, withIntermediateDirectories: true)
    let helper = root.appendingPathComponent("helper.sh")
    try "#!/bin/sh\necho ok\n".write(to: helper, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
    let driver = manager.temporaryDirectory.appendingPathComponent("tmt-swift-driver-\(UUID())")
    defer { try? manager.removeItem(at: driver) }
    try "#!/bin/sh\necho 'swift fixture compiler'\n".write(to: driver, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: root, swift: driver.path)
    config.xcode = nil
    let ws1 = try Workspace(project: root, workspace: root)
    defer { try? ws1.cleanup() }
    let id1 = try Journal.identity(workspace: ws1, configuration: config, candidates: [])
    try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: helper.path)
    let ws2 = try Workspace(project: root, workspace: root)
    defer { try? ws2.cleanup() }
    let id2 = try Journal.identity(workspace: ws2, configuration: config, candidates: [])
    #expect(id1 != id2)
}

@Test func currentExecutableAndPathResolutionFindCanonicalBinary() throws {
    let exe = try Journal.currentExecutableURL()
    #expect(FileManager.default.isReadableFile(atPath: exe.path))
    #expect(exe.path.hasPrefix("/"))

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-exe-resolve-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    let binDir = root.appendingPathComponent("bin", isDirectory: true)
    let linkDir = root.appendingPathComponent("links", isDirectory: true)
    try fm.createDirectory(at: binDir, withIntermediateDirectories: true)
    try fm.createDirectory(at: linkDir, withIntermediateDirectories: true)
    let realBin = binDir.appendingPathComponent("targeted-mutation-swift")
    try "#!/bin/sh\necho ok\n".write(to: realBin, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: realBin.path)
    let symlink = linkDir.appendingPathComponent("tmt-link")
    try fm.createSymbolicLink(at: symlink, withDestinationURL: realBin)

    let canonicalReal = Workspace.canonical(realBin)
    // A same-named directory earlier in PATH must be skipped in favor of the regular executable file.
    let shadowDir = root.appendingPathComponent("shadow", isDirectory: true)
    try fm.createDirectory(at: shadowDir.appendingPathComponent("targeted-mutation-swift"), withIntermediateDirectories: true)
    #expect(try Journal.resolveExecutableFromArgv0("targeted-mutation-swift", pathEnv: "\(shadowDir.path):\(binDir.path)") == canonicalReal)
    #expect(try Journal.resolveExecutableFromArgv0("targeted-mutation-swift", pathEnv: binDir.path) == canonicalReal)
    #expect(try Journal.resolveExecutableFromArgv0("tmt-link", pathEnv: linkDir.path) == canonicalReal)
    #expect(try Journal.resolveExecutableFromArgv0(realBin.path, pathEnv: nil) == canonicalReal)
    #expect(try Journal.resolveExecutableFromArgv0(symlink.path, pathEnv: nil) == canonicalReal)
    #expect(throws: TMTError.self) {
        _ = try Journal.resolveExecutableFromArgv0("nonexistent-tmt-binary", pathEnv: binDir.path)
    }
}

#if os(macOS)
@Test func xcodeBaselineBuildCacheReusesArtifactsInvalidatesOnChangesAndGuidesFilter() throws {
    let manager = FileManager.default
    let root = manager.temporaryDirectory.appendingPathComponent("tmt-xcode-cache-\(UUID())", isDirectory: true)
    defer { try? manager.removeItem(at: root) }
    let project = root.appendingPathComponent("App", isDirectory: true)
    let sources = project.appendingPathComponent("Sources", isDirectory: true)
    try manager.createDirectory(at: sources, withIntermediateDirectories: true)
    try manager.createDirectory(at: project.appendingPathComponent("App.xcodeproj"), withIntermediateDirectories: true)
    let source = sources.appendingPathComponent("Rules.swift")
    try "public func isValid(_ n: Int) -> Bool { return n >= 10 }\n".write(to: source, atomically: true, encoding: .utf8)

    let sdkState = root.appendingPathComponent("sdk.txt")
    try "iOS 27.2 -sdk iphoneos27.2\n".write(to: sdkState, atomically: true, encoding: .utf8)
    let toolchainState = root.appendingPathComponent("toolchain.txt")
    try "/Applications/Xcode-27.2.app/Contents/Developer/usr/bin/xcodebuild\n".write(to: toolchainState, atomically: true, encoding: .utf8)
    let buildCountFile = root.appendingPathComponent("build-count.txt")
    try "0".write(to: buildCountFile, atomically: true, encoding: .utf8)

    let mockXcrun = root.appendingPathComponent("xcrun")
    let script = """
    #!/bin/sh
    if [ "$1" = "--find" ] && [ "$2" = "xcodebuild" ]; then
      cat "\(toolchainState.path)"
      exit 0
    fi
    tool="$1"
    shift
    if [ "$tool" = "xcresulttool" ]; then
      sub="$3"
      while [ "$#" -gt 0 ]; do
        if [ "$1" = "--path" ]; then bundle="$2"; shift; fi
        shift
      done
      if [ "$sub" = "summary" ]; then
        cat "$bundle/summary.json"
      else
        cat "$bundle/tests.json"
      fi
      exit 0
    fi
    if [ "$1" = "-version" ]; then
      echo "Xcode 27.2"
      echo "Build version 27B52"
      exit 0
    fi
    if [ "$1" = "-showsdks" ]; then
      cat "\(sdkState.path)"
      exit 0
    fi
    action="$1"
    shift
    derived=""
    bundle=""
    only=""
    enumerate=0
    while [ "$#" -gt 0 ]; do
      case "$1" in
        -derivedDataPath) derived="$2"; shift ;;
        -resultBundlePath) bundle="$2"; shift ;;
        -only-testing:*) only="${1#-only-testing:}" ;;
        -enumerate-tests) enumerate=1 ;;
      esac
      shift
    done
    if [ "$action" = "build-for-testing" ]; then
      count=$(cat "\(buildCountFile.path)")
      echo $((count + 1)) > "\(buildCountFile.path)"
      echo "CompileSwift normal arm64 Rules.swift"
      mkdir -p "$derived/Build/Intermediates.noindex"
      printf '%s\\n' "$PWD/Sources/Rules.swift" > "$derived/Build/Intermediates.noindex/App.SwiftFileList"
      if [ -e "$derived/corrupt" ]; then
        echo "corrupt derived data"
        exit 65
      fi
      if grep -q 'n >= 10' "$PWD/Sources/Rules.swift"; then
        echo "pass" > "$derived/state"
      else
        echo "fail" > "$derived/state"
      fi
      exit 0
    fi
    if [ "$action" = "test-without-building" ]; then
      if [ "$enumerate" = "1" ]; then
        printf '%s\\n' '{"values":[{"tests":[{"identifier":"AppTests/RulesTests/validBoundary()"},{"identifier":"AppTests/RulesTests/otherTest()"}]}]}'
        exit 0
      fi
      mkdir -p "$bundle"
      if [ "$only" = "AppTests/RulesTests/badDest" ]; then
        rm -rf "$bundle"
        echo "xcodebuild: error: Unable to find a destination matching the provided destination specifier"
        exit 70
      fi
      if [ "$only" = "AppTests/RulesTests/validBoundary" ]; then
        printf '%s\\n' '{"passedTests":0,"failedTests":0,"skippedTests":0,"testFailures":[]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[]}' > "$bundle/tests.json"
        exit 0
      fi
      if [ "$(cat "$derived/state")" = "pass" ]; then
        printf '%s\\n' '{"passedTests":1,"failedTests":0,"skippedTests":0,"testFailures":[]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"AppTests/RulesTests/validBoundary()","result":"Passed"}]}' > "$bundle/tests.json"
        exit 0
      else
        echo "error: Exited with unexpected signal code 9"
        printf '%s\\n' '{"passedTests":0,"failedTests":1,"skippedTests":0,"testFailures":[{"testIdentifierString":"AppTests/RulesTests/validBoundary()"}]}' > "$bundle/summary.json"
        printf '%s\\n' '{"testNodes":[{"nodeType":"Test Case","nodeIdentifier":"AppTests/RulesTests/validBoundary()","result":"Failed"}]}' > "$bundle/tests.json"
        exit 1
      fi
    fi
    exit 1
    """
    try script.write(to: mockXcrun, atomically: true, encoding: .utf8)
    try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mockXcrun.path)

    let cacheDir = root.appendingPathComponent("Cache", isDirectory: true)
    let buildLog = root.appendingPathComponent("build.log")

    var config = Configuration(project: project, swift: "/unused")
    config.xcode = XcodeConfiguration(container: "App.xcodeproj", scheme: "App", destination: "platform=iOS Simulator,name=iPhone 17 Pro")
    config.sourceOnly = true
    config.jobs = 1
    config.rules = ["comparison-boundary"]
    config.filter = "AppTests/RulesTests/validBoundary()"
    config.buildCache = cacheDir
    config.buildLog = buildLog
    config.xcrun = mockXcrun.path

    // 1. Cold run populates cache and writes build log.
    let cold = try Campaign.run(config)
    #expect(cold.stats.buildCache == "miss")
    #expect(cold.counts == ["killed": 1])
    let logContents = try String(contentsOf: buildLog, encoding: .utf8)
    #expect(logContents.contains("=== [Building baseline]"))
    #expect(logContents.contains("CompileSwift normal arm64 Rules.swift"))

    // 2. Warm run hits cache and matches candidate ID, status, and failedTests.
    let warm = try Campaign.run(config)
    #expect(warm.stats.buildCache == "hit")
    #expect(warm.findings.map(\.candidate.id) == cold.findings.map(\.candidate.id))
    #expect(warm.findings.map(\.status) == cold.findings.map(\.status))
    #expect(warm.findings.map(\.failedTests) == cold.findings.map(\.failedTests))

    // 3. Changing --filter still reuses the baseline build cache (baseline tests still execute).
    var otherFilter = config
    otherFilter.filter = "AppTests/RulesTests"
    let filterWarm = try Campaign.run(otherFilter)
    #expect(filterWarm.stats.buildCache == "hit")

    // 4. Corrupting cached DerivedData falls back cleanly to a cold rebuild.
    let slot = try #require(try manager.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil).first)
    #expect(slot.lastPathComponent.hasPrefix("tmt-xcode-v1-"))
    try "bad".write(to: slot.appendingPathComponent("baseline/build/corrupt"), atomically: true, encoding: .utf8)
    let recovered = try Campaign.run(config)
    #expect(recovered.stats.buildCache == "miss")
    #expect(recovered.findings.map(\.status) == cold.findings.map(\.status))

    // 5. SDK change invalidates cache; toolchain path change also invalidates cache.
    try "iOS 28.0 -sdk iphoneos28.0\n".write(to: sdkState, atomically: true, encoding: .utf8)
    let afterSDKChange = try Campaign.run(config)
    #expect(afterSDKChange.stats.buildCache == "miss")

    try "/Applications/Xcode-27.2-alt.app/Contents/Developer/usr/bin/xcodebuild\n".write(to: toolchainState, atomically: true, encoding: .utf8)
    let afterToolchainChange = try Campaign.run(config)
    #expect(afterToolchainChange.stats.buildCache == "miss")

    // 5b. Public API buildLog inside project directory is excluded from snapshot and keeps cache hit.
    var inProjectLog = config
    inProjectLog.buildLog = project.appendingPathComponent("inside-build.log")
    let warmWithInProjectLog = try Campaign.run(inProjectLog)
    #expect(warmWithInProjectLog.stats.buildCache == "hit")

    // 6. Filter missing Swift Testing parentheses surfaces actionable guidance and enumerated tests.
    var badFilter = config
    badFilter.buildCache = nil
    badFilter.filter = "AppTests/RulesTests/validBoundary"
    do {
        _ = try Campaign.run(badFilter)
        Issue.record("Expected baseline test failure for 0-test filter")
    } catch {
        let desc = String(describing: error)
        #expect(desc.contains("Filter 'AppTests/RulesTests/validBoundary' matched 0 tests."))
        #expect(desc.contains("AppTests/RulesTests/validBoundary()"))
        #expect(desc.contains("Available test identifiers:"))
    }

    // 7. Launch/destination error where xcresulttool fails does NOT misdiagnose as 0-test filter match.
    var launchErr = config
    launchErr.buildCache = nil
    launchErr.filter = "AppTests/RulesTests/badDest"
    do {
        _ = try Campaign.run(launchErr)
        Issue.record("Expected baseline test failure for launch error")
    } catch {
        let desc = String(describing: error)
        #expect(!desc.contains("matched 0 tests."))
        #expect(desc.contains("Unable to find a destination"))
    }

    // 8. Hard-linked checkpoint and buildLog conflict fails without truncating the checkpoint.
    let cp = root.appendingPathComponent("checkpoint.jsonl")
    let cpLink = root.appendingPathComponent("checkpoint-link.log")
    try "existing-checkpoint-content\n".write(to: cp, atomically: true, encoding: .utf8)
    try manager.linkItem(at: cp, to: cpLink)
    var conflictCfg = config
    conflictCfg.buildCache = nil
    conflictCfg.checkpoint = cp
    conflictCfg.buildLog = cpLink
    #expect(throws: TMTError.self) { _ = try Campaign.run(conflictCfg) }
    #expect(try String(contentsOf: cp, encoding: .utf8) == "existing-checkpoint-content\n")

    // 9. Empty/failing --find xcodebuild falls back to unavailable cache instead of reusing stale artifacts.
    try "".write(to: toolchainState, atomically: true, encoding: .utf8)
    let fallbackRun = try Campaign.run(config)
    #expect(fallbackRun.stats.buildCache == "unavailable")
    #expect(fallbackRun.counts == ["killed": 1])
}
#endif

@Test func snapshotExcludesWorktreesAndClaudeWorktreesFromFingerprint() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-wt-excl-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "func f(_ x: Int) -> Bool { x >= 1 }\n".write(to: root.appendingPathComponent("Sources/F.swift"), atomically: true, encoding: .utf8)
    let driver = fm.temporaryDirectory.appendingPathComponent("tmt-swift-driver-\(UUID())")
    defer { try? fm.removeItem(at: driver) }
    try "#!/bin/sh\necho 'swift fixture compiler'\n".write(to: driver, atomically: true, encoding: .utf8)
    try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)

    let config = Configuration(project: root, swift: driver.path)
    let ws1 = try Workspace(project: root, workspace: root)
    defer { try? ws1.cleanup() }
    let id1 = try Journal.identity(workspace: ws1, configuration: config, candidates: [])

    try fm.createDirectory(at: root.appendingPathComponent(".worktrees/peer"), withIntermediateDirectories: true)
    try "peer".write(to: root.appendingPathComponent(".worktrees/peer/A.swift"), atomically: true, encoding: .utf8)
    try fm.createDirectory(at: root.appendingPathComponent(".claude/worktrees/agent1"), withIntermediateDirectories: true)
    try "agent".write(to: root.appendingPathComponent(".claude/worktrees/agent1/B.swift"), atomically: true, encoding: .utf8)

    let ws2 = try Workspace(project: root, workspace: root)
    defer { try? ws2.cleanup() }
    #expect(!fm.fileExists(atPath: ws2.seed.appendingPathComponent(".worktrees").path))
    #expect(!fm.fileExists(atPath: ws2.seed.appendingPathComponent(".claude/worktrees").path))
    let id2 = try Journal.identity(workspace: ws2, configuration: config, candidates: [])
    #expect(id1 == id2)

    // Explicit project inside .claude/worktrees is preserved across seed, makeLane, and withRestoredCheckout while sibling worktrees stay excluded.
    let targetWorktree = root.appendingPathComponent(".claude/worktrees/target", isDirectory: true)
    try fm.createDirectory(at: targetWorktree.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try "func target(_ x: Int) -> Bool { x >= 2 }\n".write(to: targetWorktree.appendingPathComponent("Sources/T.swift"), atomically: true, encoding: .utf8)
    let wsNested = try Workspace(project: targetWorktree, workspace: root)
    defer { try? wsNested.cleanup() }
    #expect(fm.fileExists(atPath: wsNested.seed.appendingPathComponent(".claude/worktrees/target/Sources/T.swift").path))
    #expect(!fm.fileExists(atPath: wsNested.seed.appendingPathComponent(".claude/worktrees/agent1").path))
    #expect(!fm.fileExists(atPath: wsNested.seed.appendingPathComponent(".worktrees").path))

    let lane = try wsNested.makeLane("worktree-lane")
    #expect(fm.fileExists(atPath: lane.source("Sources/T.swift").path))
    #expect(!fm.fileExists(atPath: lane.checkout.appendingPathComponent(".claude/worktrees/agent1").path))
    try lane.withRestoredCheckout {
        try "mutated".write(to: lane.source("Sources/T.swift"), atomically: true, encoding: .utf8)
    }
    #expect(try String(contentsOf: lane.source("Sources/T.swift"), encoding: .utf8) == "func target(_ x: Int) -> Bool { x >= 2 }\n")
}

@Test func checkpointResetOnMismatchClearsStaleJournalAndContinues() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("tmt-cp-reset-\(UUID())", isDirectory: true)
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    let cp = root.appendingPathComponent("checkpoint.jsonl")
    let candidate = try #require(Scanner.scan(file: "A.swift", source: "func f(_ x: Int) -> Bool { x >= 1 }", full: false).first)
    let key1 = String(repeating: "a", count: 32)
    let key2 = String(repeating: "b", count: 32)
    let key3 = String(repeating: "c", count: 32)

    do {
        let j1 = try Journal(url: cp, key: key1, resume: false)
        defer { j1.closeJournal() }
        #expect(j1.resetOccurred == false)
        try j1.record(Finding(candidate, .killed, "replayed"))
    }

    // Mismatch without reset fails.
    #expect(throws: TMTError.self) {
        _ = try Journal(url: cp, key: key2, resume: true, resetOnMismatch: false)
    }

    // Mismatch with reset truncates, writes new header, and records fresh verdicts.
    do {
        let j2 = try Journal(url: cp, key: key2, resume: true, resetOnMismatch: true)
        defer { j2.closeJournal() }
        #expect(j2.resetOccurred == true)
        #expect(j2.restored.isEmpty)
        try j2.record(Finding(candidate, .inputGap, "observed"))
    }

    // Subsequent resume with matching new key restores the new verdict.
    do {
        let j3 = try Journal(url: cp, key: key2, resume: true, resetOnMismatch: true)
        defer { j3.closeJournal() }
        #expect(j3.resetOccurred == false)
        #expect(j3.restored[candidate.id]?.status == .inputGap)
    }

    // Non-checkpoint file must never be truncated on mismatch.
    let unrelated = root.appendingPathComponent("notes.txt")
    try "important user data\n".write(to: unrelated, atomically: true, encoding: .utf8)
    #expect(throws: TMTError.self) {
        _ = try Journal(url: unrelated, key: key2, resume: true, resetOnMismatch: true)
    }
    #expect(try String(contentsOf: unrelated, encoding: .utf8) == "important user data\n")

    // Hard-linked checkpoint file must not be truncated on mismatch.
    let linked = root.appendingPathComponent("checkpoint-hardlink.jsonl")
    try fm.linkItem(at: cp, to: linked)
    let beforeLinkReset = try String(contentsOf: cp, encoding: .utf8)
    #expect(throws: TMTError.self) {
        _ = try Journal(url: cp, key: key3, resume: true, resetOnMismatch: true)
    }
    #expect(try String(contentsOf: cp, encoding: .utf8) == beforeLinkReset)
}
