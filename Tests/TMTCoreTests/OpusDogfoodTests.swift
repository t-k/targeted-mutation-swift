import Foundation
import Testing
@testable import TMTCore

private func makeProject(in root: URL) throws -> URL {
    let project = root.appendingPathComponent("Project")
    try FileManager.default.createDirectory(at: project.appendingPathComponent("Sources"), withIntermediateDirectories: true)
    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(name: "Demo", targets: [.target(name: "Demo", path: "Sources")])
    """.write(to: project.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)
    return project
}

@Test(arguments: [false, true]) func opusDownstreamSharedBuildRepair(stale: Bool) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let project = try makeProject(in: root)
    let files = ["Upstream", "Downstream", "Healthy"]
    let healthy = "func reached(_ x: Int) -> Bool { x >= 3 }\nfunc missed(_ x: Int) -> Bool { x >= 4 }"
    for name in files {
        let code = name == "Healthy" ? healthy : "func f\(name)(_ x: Int) -> Bool { x >= 1 }"
        try code.write(to: project.appendingPathComponent("Sources/\(name).swift"), atomically: true, encoding: .utf8)
    }
    let candidates = try Scanner.scan(file: "Sources/Healthy.swift", source: healthy, full: false)
    let site = try #require(candidates.first { $0.rule == "comparison-boundary" && $0.line == 1 }?.schema?.start)
    let driver = root.appendingPathComponent("swift")
    // Each module exposes its file-level diagnostic only after the preceding module compiles.
    try """
    #!/bin/sh
    case "$1" in
      --version) echo 'Swift version 6.0' ;;
      package) echo '{"targets":[{"path":"Sources","sources":["Upstream.swift","Downstream.swift","Healthy.swift"],"type":"library"}]}' ;;
      build)
        for name in Upstream Downstream; do
          if grep -q '__tmt_' "Sources/$name.swift"; then
            if [ "\(stale)" = true ]; then name=Upstream; fi
            echo "$PWD/Sources/$name.swift: error: cannot emit module"
            exit 1
          fi
        done ;;
      test)
        if [ -n "$TMT_SWIFT_RUN_VARIANT" ]; then
          touch "$TMT_SWIFT_RUN_TRACE/a-$TMT_SWIFT_RUN_VARIANT"
        elif [ -n "$TMT_SWIFT_RUN_TRACE" ]; then
          touch "$TMT_SWIFT_RUN_TRACE/r-0_\(site)"
        fi
        echo "Test Case '-[DemoTests testCheck]' passed (0.001 seconds)."
        echo "Test Suite 'All tests' passed at 2026-11-30."
        echo "Executed 1 test, with 0 failures (0 unexpected) in 0.001 seconds" ;;
    esac
    """.write(to: driver, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
    var config = Configuration(project: project, swift: driver.path)
    config.rules = ["comparison-boundary"]
    config.workers = 1
    let report = try Campaign.run(config)
    if stale {
        #expect(report.stats.sourceRuns == 4)
        #expect(report.stats.builds == 7)
        return
    }
    #expect(report.stats.sourceRuns == 2)
    #expect(report.stats.builds == 6) // Baseline, three shared builds and two individual builds.
    #expect(report.stats.mutationReplays == 1)
    let excluded = report.findings.filter { $0.routeReason == "shared-build-failed" }
    #expect(excluded.map(\.candidate.file).sorted() == ["Sources/Downstream.swift", "Sources/Upstream.swift"])
    let remaining = report.findings.filter { $0.candidate.file == "Sources/Healthy.swift" }.sorted { $0.candidate.line < $1.candidate.line }
    #expect(remaining.map(\.evidence) == ["replayed", "observed"])
    #expect(remaining.last?.status == .unreached)
}

@Test func opusOutputPreflight() throws {
    let cli = try builtCLI()
    let manager = FileManager.default
    // Generated from opus-output.pict, plus hard-link and sibling boundaries.
    let rows = """
    source json-out direct
    cache json-out direct
    inside json-out symlink
    ancestor out direct
    source build-log symlink
    cache write-baseline symlink
    cache emit-todos direct
    cache checkpoint direct
    source out symlink
    inside checkpoint symlink
    source emit-todos symlink
    ancestor emit-todos symlink
    source checkpoint direct
    inside emit-todos direct
    inside build-log direct
    ancestor json-out direct
    ancestor build-log direct
    inside write-baseline direct
    cache out direct
    ancestor write-baseline direct
    ancestor checkpoint symlink
    cache build-log symlink
    inside out symlink
    source write-baseline direct
    source json-out hardlink
    sibling json-out direct
    outside json-out direct
    inside json-out cacheLink
    """
    for row in rows.split(separator: "\n") {
        let cells = row.split(separator: " ")
        let root = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let project = try makeProject(in: root)
        let source = project.appendingPathComponent("Sources/Demo.swift")
        let code = "func check(_ x: Int) -> Bool { x >= 1 }"
        try code.write(to: source, atomically: true, encoding: .utf8)
        let driver = root.appendingPathComponent("swift")
        let marker = root.appendingPathComponent("started")
        try "#!/bin/sh\ntouch '\(marker.path)'\nexit 1\n".write(to: driver, atomically: true, encoding: .utf8)
        try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: driver.path)
        var args = ["analyze", project.path, "--swift", driver.path]
        let output: URL
        if cells[0] == "source" {
            output = cells[2] == "direct" ? source : root.appendingPathComponent("alias.json")
            if cells[2] == "symlink" { try manager.createSymbolicLink(at: output, withDestinationURL: source) }
            if cells[2] == "hardlink" { try manager.linkItem(at: source, to: output) }
        } else if cells[0] == "outside" {
            output = root.appendingPathComponent("outside.swift")
            try code.write(to: output, atomically: true, encoding: .utf8)
        } else {
            let alias = root.appendingPathComponent("alias")
            try manager.createSymbolicLink(at: alias, withDestinationURL: root)
            let cache = root.appendingPathComponent(cells[0] == "ancestor" ? "cache/build" : "cache")
            if cells[2] == "cacheLink" {
                let link = root.appendingPathComponent("cacheLink")
                try manager.createSymbolicLink(at: link, withDestinationURL: cache)
                args += ["--build-cache", link.path]
            } else {
                args += ["--build-cache", cache.path]
            }
            let base = cells[2] == "symlink" ? alias : root
            if cells[0] == "inside" {
                try manager.createDirectory(at: cache, withIntermediateDirectories: false)
                output = base.appendingPathComponent("cache/result.json")
            } else {
                output = base.appendingPathComponent(cells[0] == "sibling" ? "cache.json" : "cache")
            }
        }
        let option = "--\(cells[1])"
        let result = try ProcessRunner().run(cli.path, args + [option, output.path], at: root, timeout: 30)
        let started = manager.fileExists(atPath: marker.path)
        if cells[0] == "sibling" || cells[0] == "outside" {
            #expect(started, "\(row): \(result.output)")
        } else {
            let conflict = cells[0] == "source" ? "Swift source" : "--build-cache"
            #expect(!started && result.code == 1 && result.output.contains(option) && result.output.contains(conflict), "\(row): \(result.output)")
        }
        #expect(try String(contentsOf: source, encoding: .utf8) == code, "\(row)")
    }
}
