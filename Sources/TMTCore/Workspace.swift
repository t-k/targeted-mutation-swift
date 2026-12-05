import CTMTProcess
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

struct Lane: Sendable {
    let root: URL
    let checkout: URL
    let project: URL
    let build: URL

    func source(_ path: String) -> URL { project.appendingPathComponent(path) }
    func withRestoredCheckout<T>(_ operation: () throws -> T) throws -> T {
        let saved = root.appendingPathComponent("checkout-backup-\(UUID().uuidString)", isDirectory: true)
        let manager = FileManager.default
        try Workspace.copy(from: checkout, to: saved, snapshotRoot: checkout, applyExclusions: false)
        let result = Result { try operation() }
        try manager.removeItem(at: checkout)
        try manager.moveItem(at: saved, to: checkout)
        return try result.get()
    }

}

struct Workspace {
    static let excluded = Set([".build", ".git", ".worktree", ".worktrees", ".DS_Store", "docs.local", "DerivedData", ".tmt"])
    let original: URL
    let root: URL
    let seed: URL
    let projectPath: String

    init(project: URL, workspace: URL, excluding: URL? = nil) throws {
        try self.init(project: project, workspace: workspace, excludingPaths: excluding.map { [$0] } ?? [])
    }

    init(project: URL, workspace: URL, excludingPaths: [URL]) throws {
        original = Self.canonical(workspace)
        let project = Self.canonical(project)
        guard let path = Self.relative(project, to: original) else {
            throw TMTError("The project must be contained in --workspace-root")
        }
        projectPath = path
        root = Self.canonical(FileManager.default.temporaryDirectory).appendingPathComponent("tmt-swift-\(UUID().uuidString)", isDirectory: true)
        guard Self.relative(root, to: original) == nil else { throw TMTError("Workspace contains the tool's temporary directory") }
        seed = root.appendingPathComponent("seed", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        let excludedSet = Set(excludingPaths.map { Self.canonical($0).path })
        var requiredAncestors: Set<String> = []
        if !path.isEmpty {
            var current = original
            for component in path.split(separator: "/") {
                current = current.appendingPathComponent(String(component))
                requiredAncestors.insert(current.path)
            }
        }
        do {
            try Self.copy(from: original, to: seed, snapshotRoot: original,
                          excluding: excludedSet, requiredAncestors: requiredAncestors)
        }
        catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func cleanup() throws { try FileManager.default.removeItem(at: root) }

    func makeLane(_ name: String) throws -> Lane {
        try makeLane(at: root.appendingPathComponent(name, isDirectory: true))
    }

    func makeLane(at subdir: URL) throws -> Lane {
        try FileManager.default.createDirectory(at: subdir, withIntermediateDirectories: false)
        let sourceRoot = subdir.appendingPathComponent("source", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceRoot, withIntermediateDirectories: false)
        let checkout = sourceRoot.appendingPathComponent(original.lastPathComponent, isDirectory: true)
        try Self.copy(from: seed, to: checkout, snapshotRoot: seed, applyExclusions: false)
        let project = projectPath.isEmpty ? checkout : checkout.appendingPathComponent(projectPath, isDirectory: true)
        return Lane(root: subdir, checkout: checkout, project: project, build: subdir.appendingPathComponent("build"))
    }

    static func relative(_ url: URL, to root: URL) -> String? {
        func under(_ path: String, _ root: String) -> String? {
            if path == root { return "" }
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : nil
        }
        return under(url.path, root.path) ?? under(canonical(url).path, canonical(root).path)
    }

    static func canonical(_ url: URL) -> URL {
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    static func copy(from source: URL, to destination: URL, snapshotRoot: URL,
                     excluding: Set<String> = [], requiredAncestors: Set<String> = [],
                     applyExclusions: Bool = true) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let entries = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys))
        for entry in entries where !excluding.contains(entry.path) {
            let name = entry.lastPathComponent
            if applyExclusions {
                let isRequiredPath = requiredAncestors.contains(entry.path)
                if !isRequiredPath {
                    if excluded.contains(name) { continue }
                    if source.lastPathComponent == ".claude" && name == "worktrees" { continue }
                    if (source.lastPathComponent == ".worktree" || source.lastPathComponent == ".worktrees" ||
                        (source.deletingLastPathComponent().lastPathComponent == ".claude" && source.lastPathComponent == "worktrees")) {
                        continue
                    }
                }
            }
            let output = destination.appendingPathComponent(name)
            let properties = try entry.resourceValues(forKeys: keys)
            if properties.isSymbolicLink == true {
                let target = try fm.destinationOfSymbolicLink(atPath: entry.path)
                guard !target.hasPrefix("/") else {
                    throw TMTError("Snapshot symlink escapes the workspace: \(entry.path)")
                }
                let parentCanonical = canonical(entry.deletingLastPathComponent())
                let lexicalTarget = URL(fileURLWithPath: target, relativeTo: parentCanonical).standardizedFileURL
                guard relative(lexicalTarget, to: snapshotRoot) != nil else {
                    throw TMTError("Snapshot symlink escapes the workspace: \(entry.path)")
                }
                if let resolved = realpath(entry.path, nil) {
                    defer { free(resolved) }
                    let resolvedURL = URL(fileURLWithPath: String(cString: resolved))
                    guard relative(resolvedURL, to: snapshotRoot) != nil else {
                        throw TMTError("Snapshot symlink escapes the workspace: \(entry.path)")
                    }
                }
                try fm.createSymbolicLink(atPath: output.path, withDestinationPath: target)
            } else if properties.isDirectory == true {
                try copy(from: entry, to: output, snapshotRoot: snapshotRoot,
                         excluding: excluding, requiredAncestors: requiredAncestors,
                         applyExclusions: applyExclusions)
            } else if properties.isRegularFile == true {
                if tmt_clone_file(entry.path, output.path) != 0 { try fm.copyItem(at: entry, to: output) }
            }
        }
    }
}

struct SwiftPMInventory: Decodable {
    struct Target: Decodable {
        let path: String
        let sources: [String]
        let type: String
    }

    let targets: [Target]

    static func load(driver: String, project: URL) throws -> SwiftPMInventory {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("tmt-swiftpm-describe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: scratch) }
        let result = try ProcessRunner().run(driver,
            ["package", "--package-path", project.path, "--scratch-path", scratch.path, "describe", "--type", "json"],
            at: project, timeout: 60)
        guard result.success else { throw TMTError("SwiftPM target discovery failed: \(result.brief)") }
        // SwiftPM can emit a warning around the JSON for an empty or unusual target.
        guard let start = result.output.firstIndex(of: "{"), let end = result.output.lastIndex(of: "}") else {
            throw TMTError("SwiftPM returned no target inventory: \(result.brief)")
        }
        return try JSONDecoder().decode(Self.self, from: Data(result.output[start...end].utf8))
    }

    func paths(includeTestTargets: Bool) -> Set<String> {
        let sourceTypes = Set(["library", "executable", "snippet", "macro"])
        return Set(targets.flatMap { target -> [String] in
            guard sourceTypes.contains(target.type) || (includeTestTargets && target.type == "test") else { return [] }
            return target.sources.map {
                let relative = (target.path as NSString).appendingPathComponent($0)
                return relative.hasPrefix("./") ? String(relative.dropFirst(2)) : relative
            }
        })
    }
}

struct SourceFile: Sendable {
    let path: String
    let text: String

    static func discover(project: URL, include: [String], exclude: [String],
                         swiftPM: Bool, allowed: Set<String>? = nil) throws -> [SourceFile] {
        try discoverWithDiagnostics(project: project, include: include, exclude: exclude,
                                    swiftPM: swiftPM, allowed: allowed).files
    }

    static func discoverWithDiagnostics(project: URL, include: [String], exclude: [String],
                                        swiftPM: Bool, allowed: Set<String>? = nil) throws -> (files: [SourceFile], unmatchedIncludes: [String], unmatchedIncludesBeforeExclude: [String], matchedAnyIncludeBeforeExclude: Bool) {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        var problem: (any Error)?
        guard let enumerator = FileManager.default.enumerator(at: project, includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles], errorHandler: { _, error in problem = error; return false }) else {
            throw TMTError("Could not enumerate source files")
        }
        let filters = try include.map { (raw: $0, pattern: try PathPattern($0)) }
        let exclusions = try exclude.map(PathPattern.init)
        var matchedIncludeIndices: Set<Int> = []
        var matchedIncludeIndicesBeforeExclude: Set<Int> = []
        var files: [SourceFile] = []
        for case let file as URL in enumerator {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            if values.isDirectory == true {
                if Workspace.excluded.contains(file.lastPathComponent) ||
                    ["Pods", "Carthage", "Vendor", "vendor", "node_modules", "Tests", "UITests", "Specs"].contains(file.lastPathComponent) && filters.isEmpty && allowed == nil {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, file.pathExtension == "swift",
                  file.lastPathComponent != "Package.swift", let path = Workspace.relative(file, to: project),
                  allowed?.contains(path) ?? true else { continue }
            var matchedBeforeExclude = false
            if !filters.isEmpty {
                for (index, item) in filters.enumerated() where item.pattern.matches(path) {
                    matchedIncludeIndicesBeforeExclude.insert(index)
                    matchedBeforeExclude = true
                }
            }
            guard !exclusions.contains(where: { $0.matches(path) }) else { continue }
            if !filters.isEmpty {
                guard matchedBeforeExclude else { continue }
                for (index, item) in filters.enumerated() where item.pattern.matches(path) {
                    matchedIncludeIndices.insert(index)
                }
            } else if swiftPM {
                guard allowed != nil || path.hasPrefix("Sources/") else { continue }
            } else if file.deletingLastPathComponent().pathComponents.contains(where: { $0.hasSuffix("Tests") }) {
                continue
            }
            files.append(SourceFile(path: path, text: try String(contentsOf: file, encoding: .utf8)))
        }
        if let problem { throw problem }
        let unmatchedIncludes = filters.enumerated().compactMap { index, item in
            matchedIncludeIndices.contains(index) ? nil : item.raw
        }
        let unmatchedIncludesBeforeExclude = filters.enumerated().compactMap { index, item in
            matchedIncludeIndicesBeforeExclude.contains(index) ? nil : item.raw
        }
        return (files.sorted { $0.path < $1.path }, unmatchedIncludes, unmatchedIncludesBeforeExclude, !matchedIncludeIndicesBeforeExclude.isEmpty)
    }
}

private struct PathPattern {
    let regex: NSRegularExpression

    init(_ pattern: String) throws {
        var regex = "^"
        var i = pattern.startIndex
        while i < pattern.endIndex {
            let next = pattern.index(after: i)
            switch pattern[i] {
            case "*" where next < pattern.endIndex && pattern[next] == "*":
                let after = pattern.index(after: next)
                if after < pattern.endIndex, pattern[after] == "/" {
                    regex += "(?:.*/)?"
                    i = after
                } else {
                    regex += ".*"
                    i = next
                }
            case "*": regex += "[^/]*"
            case "?": regex += "[^/]"
            default: regex += NSRegularExpression.escapedPattern(for: String(pattern[i]))
            }
            i = pattern.index(after: i)
        }
        self.regex = try NSRegularExpression(pattern: regex + "$")
    }

    func matches(_ path: String) -> Bool {
        regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
    }
}
