import CTMTProcess
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Build systems decide what to recompile from modification times, so copies must keep them and edits must change them.
enum FileTimes {
    private static func status(_ path: String) -> stat? {
        var info = stat()
        return lstat(path, &info) == 0 ? info : nil
    }

    static func modification(of url: URL) -> timespec? { status(url.path).map(modification) }

    private static func modification(_ info: stat) -> timespec {
        #if canImport(Darwin)
        info.st_mtimespec
        #else
        info.st_mtim
        #endif
    }

    private static func access(_ info: stat) -> timespec {
        #if canImport(Darwin)
        info.st_atimespec
        #else
        info.st_atim
        #endif
    }

    private static func set(_ path: String, access: timespec, modification: timespec) -> Bool {
        utimensat(AT_FDCWD, path, [access, modification], AT_SYMLINK_NOFOLLOW) == 0
    }

    /// Copies the nanosecond timestamps of one file, which `FileManager.copyItem` drops on Linux.
    /// Best effort: on a file system that rejects it, the copy is still correct and only costs extra compilation.
    static func restore(from source: URL, to destination: URL) {
        guard let info = status(source.path) else { return }
        _ = set(destination.path, access: access(info), modification: modification(info))
    }

    /// Copies the timestamps of a whole tree. Symlinks are not followed.
    static func restoreTree(from source: URL, to destination: URL) {
        if let info = status(source.path), info.st_mode & S_IFMT == S_IFDIR {
            for name in (try? FileManager.default.contentsOfDirectory(atPath: source.path)) ?? [] {
                restoreTree(from: source.appendingPathComponent(name), to: destination.appendingPathComponent(name))
            }
        }
        // A directory comes after its children so that nothing changes its time again.
        restore(from: source, to: destination)
    }

    /// Replaces a file and guarantees a strictly newer modification time, even when both writes fall into one clock tick
    /// or the previous time lies in the future.
    static func write(_ data: Data, to url: URL) throws {
        let previous = modification(of: url)
        try data.write(to: url, options: .atomic)
        guard let previous, let info = status(url.path) else { return }
        let current = modification(info)
        if (current.tv_sec, current.tv_nsec) <= (previous.tv_sec, previous.tv_nsec) {
            // Not best effort: with an unchanged time the build could silently test the previous source.
            guard set(url.path, access: access(info),
                      modification: timespec(tv_sec: previous.tv_sec + 1, tv_nsec: previous.tv_nsec)) else {
                throw TMTError("Could not advance the modification time of \(url.path): \(String(cString: strerror(errno)))")
            }
        }
    }

    static func write(_ text: String, to url: URL) throws { try write(Data(text.utf8), to: url) }
}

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
    static let anyDepthExcluded = Set([".build", ".git", ".DS_Store", "DerivedData"])
    static let rootOnlyExcluded = Set([".worktree", ".worktrees", "docs.local", ".tmt"])
    static let excluded = anyDepthExcluded.union(rootOnlyExcluded)
    let original: URL
    let root: URL
    let seed: URL
    let projectPath: String
    /// Output files left out of the snapshot, relative to the workspace root.
    private(set) var excludedOutputs: Set<String> = []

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
        let rootExclusionBases: Set<String> = [original.path, project.path]
        do {
            try Self.copy(from: original, to: seed, snapshotRoot: original,
                          excluding: excludedSet, requiredAncestors: requiredAncestors,
                          rootExclusionBases: rootExclusionBases)
        }
        catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        excludedOutputs = Set(excludingPaths.compactMap { path in
            // An output that does not exist yet has no canonical path, but its directory usually has one.
            let parent = Self.canonical(path.deletingLastPathComponent())
            return Self.relative(parent.appendingPathComponent(path.lastPathComponent), to: original)
        })
    }

    /// Drops the baseline selected with `--baseline` from the snapshot, as `--write-baseline` already does for its file.
    /// Otherwise writing a baseline inside the project invalidates the build cache of the next run.
    /// Only the parsed entries are configured, so the file is recognized by holding exactly those candidate IDs.
    mutating func excludeBaseline(ids: Set<String>) throws {
        let manager = FileManager.default
        guard !ids.isEmpty,
              let files = manager.enumerator(at: seed, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let file as URL in files where file.pathExtension.lowercased() == "json" {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  let path = Self.relative(file, to: seed),
                  let entries = try? Reporting.baselineEntries(from: file), Set(entries.map(\.id)) == ids else { continue }
            try manager.removeItem(at: file)
            excludedOutputs.insert(path)
        }
    }

    /// Snapshot directories that exist only to hold excluded outputs. Creating one must not look like a source change.
    func outputOnlyDirectories() -> Set<String> {
        var result: Set<String> = []
        for output in excludedOutputs {
            var directory = (output as NSString).deletingLastPathComponent
            while !directory.isEmpty {
                let contents = try? FileManager.default.contentsOfDirectory(atPath: seed.appendingPathComponent(directory).path)
                guard let contents, contents.allSatisfy({ result.contains(directory + "/" + $0) }) else { break }
                result.insert(directory)
                directory = (directory as NSString).deletingLastPathComponent
            }
        }
        return result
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
                     applyExclusions: Bool = true,
                     rootExclusionBases: Set<String>? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let entries = try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: Array(keys))
        let bases = rootExclusionBases ?? [snapshotRoot.path]
        for entry in entries where !excluding.contains(entry.path) {
            let name = entry.lastPathComponent
            if applyExclusions {
                let isRequiredPath = requiredAncestors.contains(entry.path)
                if !isRequiredPath {
                    let isAtBase = bases.contains(source.path)
                    if anyDepthExcluded.contains(name) { continue }
                    if isAtBase && rootOnlyExcluded.contains(name) { continue }
                    let parent = source.deletingLastPathComponent()
                    if bases.contains(parent.path) && source.lastPathComponent == ".claude" && name == "worktrees" { continue }
                    if (bases.contains(parent.path) && (source.lastPathComponent == ".worktree" || source.lastPathComponent == ".worktrees")) ||
                        (bases.contains(parent.deletingLastPathComponent().path) && parent.lastPathComponent == ".claude" && source.lastPathComponent == "worktrees") {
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
                         applyExclusions: applyExclusions, rootExclusionBases: bases)
            } else if properties.isRegularFile == true {
                if tmt_clone_file(entry.path, output.path) != 0 {
                    try fm.copyItem(at: entry, to: output)
                    FileTimes.restore(from: entry, to: output)
                }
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
            options: [], errorHandler: { _, error in problem = error; return false }) else {
            throw TMTError("Could not enumerate source files")
        }
        let filters = try include.map { (raw: $0, pattern: try PathPattern($0, relativeTo: project)) }
        let exclusions = try exclude.map { try PathPattern($0, relativeTo: project) }
        let rootOnlyDiscoveryExcluded = Set(["Pods", "Carthage", "Vendor", "vendor", "node_modules", "Tests", "UITests", "Specs"])
        var matchedIncludeIndices: Set<Int> = []
        var matchedIncludeIndicesBeforeExclude: Set<Int> = []
        var files: [SourceFile] = []
        for case let file as URL in enumerator {
            let values = try file.resourceValues(forKeys: Set(keys))
            if values.isSymbolicLink == true { enumerator.skipDescendants(); continue }
            let name = file.lastPathComponent
            let relativePath = Workspace.relative(file, to: project)
            let isRootChild = relativePath.map { !$0.contains("/") } ?? false
            if values.isDirectory == true {
                if Workspace.anyDepthExcluded.contains(name) ||
                    (isRootChild && (Workspace.rootOnlyExcluded.contains(name) || name.hasPrefix("."))) ||
                    (isRootChild && rootOnlyDiscoveryExcluded.contains(name) && filters.isEmpty && allowed == nil) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true, file.pathExtension == "swift",
                  name != "Package.swift", let path = relativePath,
                  (!name.hasPrefix(".") || allowed?.contains(path) == true),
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
            } else if let topDir = path.split(separator: "/", maxSplits: 1).first,
                      path.contains("/"), topDir.hasSuffix("Tests") {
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
    private enum Matcher {
        case literalFile(String)
        case literalDirectory(String)
        case regex(NSRegularExpression)
    }

    private let matcher: Matcher

    init(_ pattern: String, relativeTo project: URL? = nil) throws {
        let normalized = Self.normalizeRelative(pattern)
        if let project, !normalized.isEmpty,
           !normalized.hasPrefix("../"), !normalized.hasPrefix("/") {
            if normalized == "." {
                self.matcher = .literalDirectory("")
                return
            }
            let candidate = project.appendingPathComponent(normalized)
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
               let relative = Workspace.relative(candidate, to: project),
               relative == normalized {
                self.matcher = isDirectory.boolValue ? .literalDirectory(normalized) : .literalFile(normalized)
                return
            }
        }
        var regex = "^"
        var i = normalized.startIndex
        while i < normalized.endIndex {
            let next = normalized.index(after: i)
            switch normalized[i] {
            case "*" where next < normalized.endIndex && normalized[next] == "*":
                let after = normalized.index(after: next)
                if after < normalized.endIndex, normalized[after] == "/" {
                    regex += "(?:.*/)?"
                    i = after
                } else {
                    regex += ".*"
                    i = next
                }
            case "*": regex += "[^/]*"
            case "?": regex += "[^/]"
            default: regex += NSRegularExpression.escapedPattern(for: String(normalized[i]))
            }
            i = normalized.index(after: i)
        }
        self.matcher = .regex(try NSRegularExpression(pattern: regex + "$"))
    }

    private static func normalizeRelative(_ raw: String) -> String {
        var value = raw
        while value.hasSuffix("/") && value != "/" { value = String(value.dropLast()) }
        while value.hasPrefix("./") {
            value = String(value.dropFirst(2))
            while value.hasSuffix("/") && value != "/" { value = String(value.dropLast()) }
        }
        return value.isEmpty && !raw.isEmpty ? "." : value
    }

    func matches(_ path: String) -> Bool {
        switch matcher {
        case .literalFile(let exact):
            return path == exact
        case .literalDirectory(let dir):
            if dir.isEmpty { return true }
            return path == dir || path.hasPrefix(dir + "/")
        case .regex(let regex):
            return regex.firstMatch(in: path, range: NSRange(path.startIndex..., in: path)) != nil
        }
    }
}
