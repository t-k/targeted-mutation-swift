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
