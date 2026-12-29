import CTMTProcess
import Foundation
#if canImport(Darwin)
import Darwin
import MachO
#else
import Glibc
#endif

public struct SourceLines: Sendable {
    let file: String
    let lines: ClosedRange<Int>?

    public init(_ input: String) throws {
        let parts = input.split(separator: ":", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count), let path = parts.first, !path.hasPrefix("/") else {
            throw TMTError("Expected a project-relative --lines FILE[:LINE[-LINE]]")
        }
        let components = path.split(separator: "/").filter { $0 != "." }
        guard !components.isEmpty, !components.contains("..") else {
            throw TMTError("Expected a project-relative --lines file")
        }
        file = components.joined(separator: "/")
        if parts.count == 1 {
            lines = nil
        } else {
            let interval = parts[1].split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(interval.count),
                  interval.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
                  let lower = Int(interval[0]), let upper = Int(interval[interval.count - 1]),
                  lower > 0, lower <= upper else {
                throw TMTError("Invalid --lines range: \(parts[1])")
            }
            lines = lower...upper
        }
    }

    func contains(_ candidate: Candidate) -> Bool {
        candidate.file == file && (lines?.overlaps(candidate.editedLines) ?? true)
    }
}

private extension Candidate {
    var editedLines: ClosedRange<Int> {
        let inclusiveEnd = endUTF16Column == 1 ? endLine - 1 : endLine
        return line...max(line, inclusiveEnd)
    }
}

struct Scope {
    let lines: [String: [Range<Int>]]
    let reverts: [Candidate]

    func contains(_ candidate: Candidate) -> Bool { contains(candidate, restricting: []) }

    func contains(_ candidate: Candidate, restricting selection: [SourceLines]) -> Bool {
        let spans = selection.filter { $0.file == candidate.file }
        guard selection.isEmpty || !spans.isEmpty else { return false }
        return lines[candidate.file, default: []].contains { changed in
            guard !changed.isEmpty else { return false }
            let relevant = changed.lowerBound...(changed.upperBound - 1)
            let edited = candidate.editedLines
            let lower = max(relevant.lowerBound, edited.lowerBound)
            let upper = min(relevant.upperBound, edited.upperBound)
            guard lower <= upper else { return false }
            return selection.isEmpty || spans.contains { $0.lines?.overlaps(lower...upper) ?? true }
        }
    }

    static func changes(since revision: String, project: URL, sources: [SourceFile], undo: Bool) throws -> Scope {
        let runner = ProcessRunner()
        func git(_ args: [String], allowFailure: Bool = false) throws -> String {
            let result = try runner.run("git", args, at: project, timeout: 30)
            if !result.success && !allowFailure { throw TMTError("git \(args.first ?? ""): \(result.brief)") }
            return result.success ? result.output : ""
        }
        let ref = try git(["rev-parse", "--verify", "--end-of-options", revision + "^{commit}"])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ref.isEmpty, ref.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw TMTError("Invalid Git commit")
        }
        let prefix = try git(["rev-parse", "--show-prefix"]).trimmingCharacters(in: .newlines)
        let tracked = try git(["diff", "--name-only", "--no-renames", "-z", ref, "--", "."])
        let untracked = try git(["ls-files", "--others", "--exclude-standard", "-z", "--", "."])
        let changed = Set(tracked.split(separator: "\0").map {
            $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : String($0)
        })
        let untrackedPaths = Set(untracked.split(separator: "\0").map(String.init))
        let hunk = try NSRegularExpression(pattern: #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#)
        var lines: [String: [Range<Int>]] = [:]
        var reverts: [Candidate] = []
        for source in sources {
            if untrackedPaths.contains(source.path) {
                lines[source.path] = [1..<(SourceMap(source.text).starts.count + 1)]
                continue
            }
            guard changed.contains(source.path) else { continue }
            let diff = try git(["--literal-pathspecs", "diff", "--text", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--unified=0", ref, "--", source.path])
            let map = SourceMap(source.text)
            let directives = undo ? Scanner.ignoreDirectives(in: source.text, file: source.path) : [:]
            let before = undo ? SourceMap(try git(["show", "\(ref):\(prefix)\(source.path)"], allowFailure: true)) : nil
            var sawHunk = false
            var sawBinaryOrContentDiff = false
            for rawBytes in diff.utf8.split(separator: 10) {
                let trimmed = rawBytes.last == 13 ? rawBytes.dropLast() : rawBytes
                let line = String(decoding: trimmed, as: UTF8.self)
                if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                    throw TMTError("Git diff treated Swift source as binary and could not determine changed lines: \(source.path)")
                }
                if line.hasPrefix("--- ") || line.hasPrefix("+++ ") {
                    sawBinaryOrContentDiff = true
                }
                guard let match = hunk.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
                      let oldLine = int(match.range(at: 1), line),
                      let newLine = int(match.range(at: 3), line) else { continue }
                sawHunk = true
                let oldCount = int(match.range(at: 2), line) ?? 1
                let newCount = int(match.range(at: 4), line) ?? 1
                if newCount > 0 { lines[source.path, default: []].append(newLine..<(newLine + newCount)) }
                guard let before,
                      let oldRange = lineSpan(before, first: oldLine, count: oldCount),
                      let newRange = lineSpan(map, first: newLine, count: newCount) else { continue }
                let old = before.text(oldRange)
                let new = map.text(newRange)
                let start = map.location(newRange.lowerBound)
                let end = map.location(newRange.upperBound)
                let matched = Scanner.suppressionMatch(atLine: start.line, column: start.byte,
                                                       rule: "pr-revert", before: new, after: old, directives: directives)
                let revertSuggestion = old.isEmpty
                    ? "Add a regression test that fails when this newly added hunk is removed."
                    : "Add a regression test that fails with this hunk restored to its reference-commit state."
                reverts.append(Candidate(id: fingerprint([source.path, "pr-revert", String(newLine), new, old]),
                    file: source.path, line: start.line, column: start.byte, utf16Column: start.utf16,
                    endLine: end.line, endUTF16Column: end.utf16, rule: "pr-revert", before: new, after: old,
                    suggestion: revertSuggestion,
                    suppression: matched?.reason, expression: nil, likelyEquivalent: nil,
                    start: newRange.lowerBound, end: newRange.upperBound, schema: nil,
                    suppressionLine: matched?.line))
            }
            if sawBinaryOrContentDiff && !sawHunk {
                throw TMTError("Git diff could not determine changed line hunks for \(source.path)")
            }
        }
        return Scope(lines: lines, reverts: reverts)
    }

    private static func int(_ range: NSRange, _ line: String) -> Int? {
        Range(range, in: line).flatMap { Int(line[$0]) }
    }

    private static func lineSpan(_ map: SourceMap, first: Int, count: Int) -> Range<Int>? {
        let startingIndex = count == 0 ? first : first - 1
        guard startingIndex >= 0, startingIndex <= map.starts.count else { return nil }
        let endIndex = startingIndex + count
        guard endIndex <= map.starts.count else { return nil }
        let lower = startingIndex < map.starts.count ? map.starts[startingIndex] : map.bytes.count
        let upper = endIndex < map.starts.count ? map.starts[endIndex] : map.bytes.count
        return lower..<upper
    }
}

extension Finding {
    var isSiblingSkip: Bool { evidence == "sibling-survivor" }

    /// Statement bounds and legacy IDs come from the current scan, not the serialized candidate.
    func restored(for item: Candidate) -> Finding {
        Finding(item, status, evidence, detail, failedTests: failedTests, reachedTests: reachedTests,
                routeReason: routeReason, reusedFrom: reusedFrom)
    }
}

final class Journal: @unchecked Sendable {
    private let handle: FileHandle
    private let lock = NSLock()
    private var isClosed = false
    let restored: [String: Finding]
    let resetOccurred: Bool

    init(url: URL, key: String, resume: Bool, resetOnMismatch: Bool = false) throws {
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw TMTError("Could not open checkpoint: \(url.path)") }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            close(descriptor)
            throw TMTError("Checkpoint must be a regular file owned by the current user: \(url.path)")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 else {
            try handle.close()
            throw TMTError("Checkpoint is already in use: \(url.path)")
        }
        self.handle = handle
        var initialized = false
        defer {
            if !initialized {
                _ = flock(handle.fileDescriptor, LOCK_UN)
                try? handle.close()
            }
        }
        let bytes = try handle.readToEnd() ?? Data()
        let header = Data(("tmt-swift-v1 " + key + "\n").utf8)
        if resume, !bytes.isEmpty {
            if bytes.starts(with: header) {
                let end = (bytes.lastIndex(of: 10) ?? 0) + 1
                let decoded = try bytes[header.count..<end].split(separator: 10).map {
                    try JSONDecoder().decode(Finding.self, from: Data($0))
                }
                let latest = Dictionary(decoded.filter { !$0.status.incomplete }.map { ($0.candidate.id, $0) },
                                           uniquingKeysWith: { _, last in last })
                // The latest record can invalidate a previous decision. Only report-only needs the skips.
                self.restored = latest.filter { !$0.value.isSiblingSkip }
                self.resetOccurred = false
                try handle.truncate(atOffset: UInt64(end))
                try handle.seek(toOffset: UInt64(end))
            } else if resetOnMismatch {
                guard info.st_nlink == 1 else {
                    throw TMTError("Refusing to reset hard-linked checkpoint file: \(url.path)")
                }
                guard Self.hasValidCheckpointHeader(bytes) else {
                    throw TMTError("Refusing to reset file that does not have a valid checkpoint header: \(url.path)")
                }
                self.restored = [:]
                self.resetOccurred = true
                try handle.truncate(atOffset: 0)
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: header)
                try handle.synchronize()
            } else {
                throw TMTError("Checkpoint does not match the workspace, toolchain, or options (pass --checkpoint-reset-on-mismatch to start fresh)")
            }
        } else {
            guard bytes.isEmpty else { throw TMTError("Checkpoint exists. Pass --resume or use a new file.") }
            self.restored = [:]
            self.resetOccurred = false
            try handle.write(contentsOf: header)
            try handle.synchronize()
        }
        initialized = true
    }

    static func loadReadOnly(url: URL, key: String) throws -> [String: Finding] {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else {
            throw TMTError("Could not open checkpoint for --report-only: \(url.path)")
        }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
            close(descriptor)
            throw TMTError("Checkpoint must be a regular file owned by the current user: \(url.path)")
        }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(handle.fileDescriptor, LOCK_SH | LOCK_NB) == 0 else {
            try? handle.close()
            throw TMTError("Checkpoint is currently being written by another process: \(url.path)")
        }
        defer { _ = flock(handle.fileDescriptor, LOCK_UN); try? handle.close() }
        let bytes = try handle.readToEnd() ?? Data()
        let header = Data(("tmt-swift-v1 " + key + "\n").utf8)
        guard !bytes.isEmpty else {
            throw TMTError("Checkpoint file is empty: \(url.path)")
        }
        guard bytes.starts(with: header) else {
            throw TMTError("Checkpoint does not match the workspace, toolchain, or options: \(url.path)")
        }
        let end = (bytes.lastIndex(of: 10) ?? 0) + 1
        let decoded = try bytes[header.count..<end].split(separator: 10).map {
            try JSONDecoder().decode(Finding.self, from: Data($0))
        }
        return Dictionary(decoded.filter { !$0.status.incomplete }.map { ($0.candidate.id, $0) },
                          uniquingKeysWith: { _, last in last })
    }

    private static func hasValidCheckpointHeader(_ bytes: Data) -> Bool {
        guard let newline = bytes.firstIndex(of: 10),
              let firstLine = String(data: bytes[..<newline], encoding: .utf8) else {
            return false
        }
        let prefix = "tmt-swift-v1 "
        guard firstLine.hasPrefix(prefix) else { return false }
        let key = firstLine.dropFirst(prefix.count)
        return key.count == 32 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func closeJournal() {
        lock.lock()
        defer { lock.unlock() }
        guard !isClosed else { return }
        isClosed = true
        _ = flock(handle.fileDescriptor, LOCK_UN)
        try? handle.close()
    }

    deinit {
        closeJournal()
    }

    func record(_ finding: Finding) throws {
        guard !finding.status.incomplete else { return }
        var bytes = try JSONEncoder().encode(finding)
        bytes.append(10)
        lock.lock()
        defer { lock.unlock() }
        try handle.write(contentsOf: bytes)
        try handle.synchronize()
    }

    static func identity(workspace: Workspace, configuration: Configuration, candidates: [Candidate],
                         includeTestFilter: Bool = true, includeXcodeSDKs: Bool = false) throws -> String {
        try identityWithMetadata(workspace: workspace, configuration: configuration, candidates: candidates,
                                 includeTestFilter: includeTestFilter, includeXcodeSDKs: includeXcodeSDKs).key
    }

    static func identityWithMetadata(workspace: Workspace, configuration: Configuration, candidates: [Candidate],
                                     includeTestFilter: Bool = true, includeXcodeSDKs: Bool = false) throws -> (key: String, metadata: [String: String]) {
        let fm = FileManager.default
        guard let files = fm.enumerator(at: workspace.seed, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            throw TMTError("Could not fingerprint checkpoint inputs")
        }
        var inputs: [(String, URL, Bool)] = []
        for case let file as URL in files {
            let props = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if props.isRegularFile == true || props.isSymbolicLink == true,
               let relative = Workspace.relative(file, to: workspace.seed) {
                inputs.append((relative, file, props.isSymbolicLink == true))
            }
        }
        let environment = ProcessInfo.processInfo.environment.sorted(by: { $0.key < $1.key })
            .filter { !$0.key.hasPrefix("TMT_SWIFT_RUN_") && !["SHLVL", "_", "PWD", "OLDPWD"].contains($0.key) }
            .map { "\($0.key)=\($0.value)" }
        let evaluator = try currentExecutableURL()
        let executableHash = try fileFingerprint(at: evaluator)
        var optionHashes = [configuration.project.path, String(reflecting: configuration.xcode), configuration.swift,
                            configuration.swiftBuildSystem ?? ""]
        if includeTestFilter {
            let filterKey = "filters:\(configuration.filters.count):" +
                configuration.filters.map { "\($0.utf8.count):\($0)" }.joined(separator: ",")
            let skipFilterKey = "skip_filters:\(configuration.skipFilters.count):" +
                configuration.skipFilters.map { "\($0.utf8.count):\($0)" }.joined(separator: ",")
            optionHashes += [filterKey, skipFilterKey, String(configuration.sourceOnly), String(configuration.audit),
                             String(configuration.auditIgnores),
                             configuration.afterAbnormalExit ?? "", configuration.afterFailedTrial ?? "",
                             String(configuration.deterministic), String(configuration.perTestReachability),
                             String(configuration.assumeStandardIntegerOperators),
                             "probe_pruning:\(configuration.probePruning)",
                             configuration.timeout.map { "explicit:\($0)" } ?? "adaptive",
                             String(configuration.timeoutAsKilled),
                             String(configuration.buildTimeout),
                             "skip_siblings:\(configuration.skipSiblings.rawValue)"]
        }
        var hashes = [executableHash] + optionHashes
        var toolchainHashes: [String] = []
        if configuration.xcode == nil {
            let version = try ProcessRunner().run(configuration.swift, ["--version"], at: configuration.project, timeout: 30)
            guard version.success else { throw TMTError("Could not fingerprint Swift toolchain: \(version.brief)") }
            hashes.append(version.output)
            toolchainHashes.append(version.output)
        } else {
            let version = try ProcessRunner().run(configuration.xcrun, ["xcodebuild", "-version"], at: configuration.project, timeout: 30)
            guard version.success else { throw TMTError("Could not fingerprint Xcode: \(version.brief)") }
            hashes.append(version.output)
            toolchainHashes.append(version.output)
            if includeXcodeSDKs {
                let xcodebuildPath = try ProcessRunner().run(configuration.xcrun, ["--find", "xcodebuild"], at: configuration.project, timeout: 30)
                let resolvedXcodebuild = xcodebuildPath.output.trimmingCharacters(in: .whitespacesAndNewlines)
                guard xcodebuildPath.success, !resolvedXcodebuild.isEmpty else {
                    throw TMTError("Could not locate xcodebuild: \(xcodebuildPath.brief)")
                }
                hashes.append(resolvedXcodebuild)
                toolchainHashes.append(resolvedXcodebuild)
                let sdks = try ProcessRunner().run(configuration.xcrun, ["xcodebuild", "-showsdks"], at: configuration.project, timeout: 30)
                guard sdks.success else { throw TMTError("Could not fingerprint Xcode SDKs: \(sdks.brief)") }
                hashes.append(sdks.output)
                toolchainHashes.append(sdks.output)
            }
        }
        var contentHashes: [String] = []
        for (path, url, symbolic) in inputs.sorted(by: { $0.0 < $1.0 }) {
            hashes.append(path)
            contentHashes.append(path)
            if symbolic {
                let dest = try fm.destinationOfSymbolicLink(atPath: url.path)
                hashes.append(dest)
                contentHashes.append(dest)
            } else {
                let mode = (try fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0
                hashes.append("mode:\(mode)")
                let fp = try fileFingerprint(at: url)
                hashes.append(fp)
                contentHashes.append(fp)
            }
        }
        hashes += candidates.map(\.id)
        let metadata: [String: String] = [
            "executable": executableHash,
            "options": fingerprint(optionHashes),
            "toolchain": fingerprint(toolchainHashes),
            "sources": fingerprint(contentHashes),
            "environment": fingerprint(environment)
        ]
        return (fingerprint(hashes + environment), metadata)
    }
    static func fileFingerprint(at url: URL) throws -> String {
        let fd = open(url.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            throw TMTError("Could not read file for fingerprinting: \(url.path) (\(String(cString: strerror(errno))))")
        }
        defer { close(fd) }
        var value: UInt64 = 0xcbf29ce484222325
        var totalBytes: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return read(fd, base, raw.count)
            }
            if count > 0 {
                totalBytes += UInt64(count)
                value = tmt_fnv1a64(value, buffer, count)
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw TMTError("Could not read file for fingerprinting: \(url.path) (\(String(cString: strerror(errno))))")
            }
        }
        return "\(totalBytes):\(value)"
    }

    private static func dataFingerprint(_ data: Data) -> String {
        var value: UInt64 = 0xcbf29ce484222325
        for byte in data { value = (value ^ UInt64(byte)) &* 0x100000001b3 }
        return "\(data.count):\(value)"
    }

    static func currentExecutableURL() throws -> URL {
        #if os(macOS)
        var size: UInt32 = 0
        _ = _NSGetExecutablePath(nil, &size)
        if size > 0 {
            var buffer = [CChar](repeating: 0, count: Int(size))
            if _NSGetExecutablePath(&buffer, &size) == 0 {
                let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
                let raw = String(decoding: bytes, as: UTF8.self)
                if !raw.isEmpty {
                    let resolved = Workspace.canonical(URL(fileURLWithPath: raw))
                    if isRegularReadableFile(resolved) {
                        return resolved
                    }
                }
            }
        }
        #elseif os(Linux)
        let procExe = URL(fileURLWithPath: "/proc/self/exe")
        if isRegularReadableFile(procExe) {
            return procExe
        }
        #endif
        if let bundleExe = Bundle.main.executableURL {
            let resolved = Workspace.canonical(bundleExe)
            if isRegularReadableFile(resolved) {
                return resolved
            }
        }
        return try resolveExecutableFromArgv0(CommandLine.arguments.first ?? "",
                                              pathEnv: ProcessInfo.processInfo.environment["PATH"])
    }

    static func resolveExecutableFromArgv0(_ argv0: String, pathEnv: String?) throws -> URL {
        guard !argv0.isEmpty else {
            throw TMTError("Could not resolve current executable path")
        }
        let fm = FileManager.default
        if argv0.contains("/") {
            let candidate = Workspace.canonical(URL(fileURLWithPath: argv0))
            if isRegularReadableFile(candidate) { return candidate }
            throw TMTError("Could not locate current executable at \(argv0)")
        }
        if let pathEnv {
            for entry in pathEnv.split(separator: ":", omittingEmptySubsequences: false) {
                let dir = entry.isEmpty ? "." : String(entry)
                let candidate = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(argv0)
                if fm.isExecutableFile(atPath: candidate.path), isRegularReadableFile(candidate) {
                    return Workspace.canonical(candidate)
                }
            }
        }
        throw TMTError("Could not locate current executable '\(argv0)' in PATH")
    }

    private static func isRegularReadableFile(_ url: URL) -> Bool {
        var info = stat()
        guard stat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        return FileManager.default.isReadableFile(atPath: url.path)
    }
}
