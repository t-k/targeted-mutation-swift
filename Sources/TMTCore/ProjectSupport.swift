import Foundation

public enum ProjectSupport {
    private static let skippedNestedDirectories: Set<String> = Workspace.excluded.union([
        "node_modules", "target", "Pods", "Carthage", "build"
    ])
    private static let maxNestedSearchDepth = 2
    private static let maxScannedDirectories = 200
    private static let maxListedSuggestions = 3

    #if os(macOS)
    public static let defaultSupportsXcode = true
    #else
    public static let defaultSupportsXcode = false
    #endif

    /// Validates that `project` is an existing directory containing `Package.swift`.
    public static func requireSwiftPackageManifest(
        at project: URL,
        supportsXcode: Bool = defaultSupportsXcode
    ) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: project.path, isDirectory: &isDirectory) else {
            throw TMTError(
                "Project directory does not exist at \(project.path). " +
                "targeted-mutation-swift analyzes Swift sources in SwiftPM packages and Xcode projects or workspaces."
            )
        }
        guard isDirectory.boolValue else {
            var message = "Project path is not a directory: \(project.path). " +
                "Pass a directory containing Package.swift or an Xcode project or workspace."
            if let ancestor = findAncestorSwiftPackage(from: project.deletingLastPathComponent(), includeSelf: true),
               let rel = Workspace.relative(Workspace.canonical(project), to: Workspace.canonical(ancestor)),
               !rel.isEmpty {
                let parentArg = quoteForShell(ancestor.path)
                let relArg = quoteForShell(rel)
                if project.pathExtension == "swift" {
                    message += " This file is inside a Swift package at \(ancestor.path); run:\n  targeted-mutation-swift analyze \(parentArg) --lines \(relArg)"
                } else {
                    message += " This path is inside a Swift package at \(ancestor.path); run:\n  targeted-mutation-swift analyze \(parentArg)"
                }
            }
            throw TMTError(message)
        }
        let manifestURL = project.appendingPathComponent("Package.swift")
        if isRegularFile(at: manifestURL) {
            return
        }
        throw TMTError(missingManifestDiagnostic(at: project, supportsXcode: supportsXcode))
    }

    public static func missingManifestDiagnostic(
        at project: URL,
        supportsXcode: Bool = defaultSupportsXcode
    ) -> String {
        let xcodeContainers = findXcodeContainers(in: project)
        let nestedPackages = findNestedSwiftPackages(in: project)
        let ancestorPackage = findAncestorSwiftPackage(from: project)

        var sentences: [String] = [
            "No Package.swift at \(project.path).",
            "targeted-mutation-swift analyzes Swift sources in SwiftPM packages and Xcode projects or workspaces."
        ]

        if let ancestor = ancestorPackage,
           let rel = Workspace.relative(Workspace.canonical(project), to: Workspace.canonical(ancestor)),
           !rel.isEmpty {
            let parentArg = quoteForShell(ancestor.path)
            let globArg = quoteForShell("\(rel)/**/*.swift")
            sentences.append("This directory is inside a Swift package at \(ancestor.path); run:\n  targeted-mutation-swift analyze \(parentArg) --include \(globArg)")
        }

        if let first = xcodeContainers.first {
            if supportsXcode {
                if xcodeContainers.count == 1 {
                    let arg = quoteForShell(first)
                    sentences.append("Found \(first); pass --xcode \(arg) --scheme <SCHEME>.")
                } else {
                    let preview = formatPreview(xcodeContainers)
                    sentences.append("Found Xcode projects/workspaces (\(preview)); pass --xcode <PATH> --scheme <SCHEME>.")
                }
            } else if xcodeContainers.count == 1 {
                sentences.append("Found \(first), but Xcode analysis requires macOS.")
            } else {
                let preview = formatPreview(xcodeContainers)
                sentences.append("Found Xcode projects/workspaces (\(preview)), but Xcode analysis requires macOS.")
            }
        }

        if nestedPackages.isEmpty {
            sentences.append("If this is a monorepo, pass a Swift package subdirectory containing Package.swift.")
        } else {
            let preview = formatPreview(nestedPackages)
            sentences.append("If this is a monorepo, pass a Swift package subdirectory containing Package.swift (found nearby: \(preview)).")
        }

        return sentences.joined(separator: " ")
    }

    static func findAncestorSwiftPackage(from directory: URL, includeSelf: Bool = false, maxAscent: Int = 10) -> URL? {
        var current = Workspace.canonical(directory)
        if includeSelf, isRegularFile(at: current.appendingPathComponent("Package.swift")) {
            return current
        }
        for _ in 0..<maxAscent {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
            if isRegularFile(at: current.appendingPathComponent("Package.swift")) {
                return current
            }
        }
        return nil
    }

    static func findXcodeContainers(in project: URL) -> [String] {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: project,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var workspaces: [String] = []
        var projects: [String] = []
        for entry in entries {
            let name = entry.lastPathComponent
            guard !Workspace.excluded.contains(name) else { continue }
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: entry.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                continue
            }
            if name.hasSuffix(".xcworkspace") {
                if isRegularFile(at: entry.appendingPathComponent("contents.xcworkspacedata")) {
                    workspaces.append(name)
                }
            } else if name.hasSuffix(".xcodeproj") {
                if isRegularFile(at: entry.appendingPathComponent("project.pbxproj")) {
                    projects.append(name)
                }
            }
        }
        return workspaces.sorted() + projects.sorted()
    }

    static func findNestedSwiftPackages(in project: URL) -> [String] {
        let fm = FileManager.default
        let resourceKeys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        var queue: [(url: URL, relativePath: String, depth: Int)] = [(project, "", 0)]
        var head = 0
        var scannedDirectories = 0
        var found: [String] = []

        while head < queue.count, scannedDirectories < maxScannedDirectories {
            let current = queue[head]
            head += 1
            guard current.depth < maxNestedSearchDepth else { continue }
            guard let entries = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: Array(resourceKeys),
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }
            let sorted = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
            for entry in sorted {
                guard scannedDirectories < maxScannedDirectories else { break }
                let name = entry.lastPathComponent
                guard !name.hasPrefix("."),
                      !skippedNestedDirectories.contains(name),
                      !name.hasSuffix(".xcodeproj"),
                      !name.hasSuffix(".xcworkspace") else {
                    continue
                }
                guard let values = try? entry.resourceValues(forKeys: resourceKeys),
                      values.isSymbolicLink != true,
                      values.isDirectory == true else {
                    continue
                }
                scannedDirectories += 1
                let relative = current.relativePath.isEmpty ? name : "\(current.relativePath)/\(name)"
                if isRegularFile(at: entry.appendingPathComponent("Package.swift")) {
                    found.append(relative)
                }
                if current.depth + 1 < maxNestedSearchDepth {
                    queue.append((entry, relative, current.depth + 1))
                }
            }
        }

        return found.sorted()
    }

    static func quoteForShell(_ value: String) -> String {
        guard !value.isEmpty else { return "''" }
        let isSafe = value.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 0x30 && scalar.value <= 0x39) || // 0-9
            (scalar.value >= 0x41 && scalar.value <= 0x5A) || // A-Z
            (scalar.value >= 0x61 && scalar.value <= 0x7A) || // a-z
            scalar == "." || scalar == "_" || scalar == "-" || scalar == "/"
        }
        if isSafe { return value }
        return "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func isRegularFile(at url: URL) -> Bool {
        let resolved = url.resolvingSymlinksInPath()
        return (try? resolved.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
    }

    private static func formatPreview(_ items: [String]) -> String {
        if items.count <= maxListedSuggestions {
            return items.joined(separator: ", ")
        }
        return items.prefix(maxListedSuggestions).joined(separator: ", ") + ", ..."
    }
}
