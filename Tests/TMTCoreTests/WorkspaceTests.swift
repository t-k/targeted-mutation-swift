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
