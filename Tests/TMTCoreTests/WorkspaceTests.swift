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
