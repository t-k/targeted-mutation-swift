import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct Configuration: Sendable {
    public var project: URL
    public var workspace: URL?
    public var swift: String
    public var xcode: XcodeConfiguration?
    public var swiftBuildSystem: String?
    public var full = false
    public var sourceOnly = false
    public var deterministic = false
    /// Report edits that the instrumented baseline run did not reach as unreached, without a replay.
    public var probePruning = true
    public var perTestReachability = false
    public var assumeStandardIntegerOperators = false
    public var audit = false
    public var auditIgnores = false
    public var includes: [String] = []
    public var excludes: [String] = []
    public var rules: [String] = []
    public var excludedRules: [String] = []
    public var selectedIDs: Set<String> = []
    public var replayIDs: Set<String>?
    public var replaySummaries: [String: ReplayCandidateSummary] = [:]
    public var allowStaleSurvivors = false
    public var failOnEmpty = false
    public var lines: [SourceLines] = []
    public var filters: [String] = []
    public var skipFilters: [String] = []
    public var filter: String? {
        get { filters.first }
        set { filters = newValue.map { [$0] } ?? [] }
    }
    public var since: String?
    public var undoChanges = false
    public var shardIndex = 0
    public var shardCount = 1
    public var jobs = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
    public var workers: Int? = nil
    public var skipSiblings: SiblingSkipMode = .off
    public var timeout: Double? = nil
    public var timeoutAsKilled = false
    public var buildTimeout: Double = 600
    public var killGrace: Double = 0
    public var afterAbnormalExit: String? = nil
    public var afterFailedTrial: String? = nil
    public var buildCache: URL?
    public var buildLog: URL? = nil
    public var baselineIDs: Set<String> = []
    public var baselineReasons: [String: String] = [:]
    public var baselineEntries: [String: BaselineEntry] = [:]
    public var checkpoint: URL?
    public var resume = false
    public var checkpointResetOnMismatch = false
    public var reportOnly = false
    public var minScore: Double? = nil
    public var ignoreLikelyEquivalent = false
    /// `nil` applies the default: on, unless `minScore` is set.
    public var failOnGaps: Bool?
    public var failOnUnreached = false
    public var excludedOutputPaths: [URL] = []
    public var initialWarnings: [String] = []
    var xcrun: String = "/usr/bin/xcrun"
    var buildProgressInterval: Double = 15.0

    public init(project: URL, swift: String) {
        self.project = project
        self.swift = swift
    }

    public var isScoped: Bool {
        !lines.isEmpty || !includes.isEmpty || !excludes.isEmpty || !rules.isEmpty || !excludedRules.isEmpty ||
            since != nil || !selectedIDs.isEmpty || replayIDs != nil || shardCount > 1 ||
            !filters.isEmpty || !skipFilters.isEmpty
    }
}

/// What a missing event of the control run says. It proves nothing when the code may have run in a process without the trace
/// settings: an app that a UI test starts, or a child process with an environment of its own.
struct TraceCoverage {
    /// Estimated from observed events and local process and environment operations.
    let isComplete: Bool
    let partialTrace: Bool
    /// Whether an edit without an event ends as unreached, without a replay.
    let skipsUnreached: Bool
    let warning: String?

    /// - Parameters:
    ///   - isBridged: A UI test file passes the trace settings on to the app it starts.
    ///   - lostBridge: A UI test file can start its app without the settings, because the change does not cover it or did not
    ///     compile.
    init(config: Configuration, observations: Observations, isBridged: Bool, lostBridge: Bool, coversTargets: Bool) {
        // With --deterministic the caller vouches for the processes of the tests, but not for a missing bridge.
        isComplete = !lostBridge && ((coversTargets && observations.hasReachEvents) || (config.deterministic && observations.isUsable))
        partialTrace = !isComplete && !config.audit
        let wantsToSkip = !config.audit && (config.deterministic || config.probePruning)
        skipsUnreached = wantsToSkip && isComplete && (config.deterministic || !isBridged)
        if !wantsToSkip {
            warning = nil
        } else if lostBridge {
            warning = "A UI test file can start its app without the trace settings, so no edit is skipped as unreached."
        } else if observations.hasReachEvents {
            // Report partial coverage only if it actually sends edits to source evaluation.
            warning = nil
        } else if skipsUnreached {
            warning = "The control run reached none of the edits. They count as unreached because --deterministic declares that child processes inherit TMT_SWIFT_RUN_*."
        } else {
            warning = "The control run reached none of the edits. The tests may start child processes that do not inherit TMT_SWIFT_RUN_*, so every edit is run."
        }
    }
}

public enum Campaign {
    public static func preview(_ config: Configuration) throws -> [Candidate] {
        try previewWithWarnings(config).candidates
    }

    public static func previewWithWarnings(_ config: Configuration) throws -> (candidates: [Candidate], warnings: [String]) {
        let detailed = try previewDetails(config)
        return (detailed.candidates, detailed.warnings)
    }

    private static func validateTestFilters(_ config: Configuration) throws {
        for filter in config.filters {
            if filter.isEmpty {
                throw TMTError("Test filter cannot be empty")
            }
            if filter.utf8.contains(0) {
                throw TMTError("Test filter cannot contain a NUL character")
            }
        }
        for skip in config.skipFilters {
            if skip.isEmpty {
                throw TMTError("Skip filter cannot be empty")
            }
            if skip.utf8.contains(0) {
                throw TMTError("Skip filter cannot contain a NUL character")
            }
        }
        if config.skipSiblings != .off, config.minScore != nil {
            throw TMTError("--skip-siblings cannot be combined with --min-score because skipped siblings produce a partial evaluation")
        }
        if config.skipSiblings != .off, config.audit {
            throw TMTError("--skip-siblings cannot be combined with --audit")
        }
        if let workers = config.workers, !(1...16).contains(workers) {
            throw TMTError("Set --workers between 1 and 16")
        }
    }

    public static func previewDetails(_ config: Configuration) throws -> (candidates: [Candidate], warnings: [String], emptyScopeReason: String?) {
        try validateTestFilters(config)
        let planned = try plan(config, checkout: config.project.resolvingSymlinksInPath().standardizedFileURL)
        return (planned.candidates, planned.warnings, planned.emptyScopeReason)
    }

    static func formatLimitSeconds(_ seconds: Double) -> String {
        let clampedMs = Int64((min(max(seconds, 0.001), 86_400) * 1000).rounded(.up))
        let whole = clampedMs / 1000
        let frac = clampedMs % 1000
        if frac == 0 {
            return "\(whole)s"
        }
        var fracText = String(format: "%03lld", frac)
        while fracText.hasSuffix("0") {
            fracText.removeLast()
        }
        return "\(whole).\(fracText)s"
    }

    static func formatElapsedSeconds(_ seconds: Double) -> String {
        let safe = max(0.0, seconds)
        if safe < 0.1 {
            let ms = Int64((safe * 1000).rounded())
            if ms == 0 { return "0s" }
            var fracText = String(format: "%03lld", ms)
            while fracText.hasSuffix("0") {
                fracText.removeLast()
            }
            return "0.\(fracText)s"
        }
        let tenths = Int64((safe * 10).rounded())
        let whole = tenths / 10
        let frac = tenths % 10
        return frac == 0 ? "\(whole)s" : "\(whole).\(frac)s"
    }

    enum TimeoutKind: Sendable {
        case test
        case build
    }

    static func formatTimeoutDetail(kind: TimeoutKind, elapsed: Double?, limit: Double,
                                    isAdaptive: Bool, detail: String) -> String {
        let elapsedPart = elapsed.map { " after \(formatElapsedSeconds($0))" } ?? ""
        let header: String
        switch kind {
        case .test:
            let limitLabel = isAdaptive ? "adaptive timeout limit" : "timeout limit"
            header = "Test timed out\(elapsedPart) (\(limitLabel): \(formatLimitSeconds(limit)); pass --timeout <SECONDS> to increase)"
        case .build:
            header = "Build timed out\(elapsedPart) (build timeout limit: \(formatLimitSeconds(limit)); pass --build-timeout <SECONDS> to increase)"
        }
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? header : header + "\n" + trimmed
    }

    public static func run(_ config: Configuration, progress: (@Sendable (String) -> Void)? = nil) throws -> Report {
        try validateTestFilters(config)
        let started = ContinuousClock.now
        let telemetry = Telemetry(progress)
        telemetry.phase("Creating workspace snapshot")
        let workspace = try telemetry.measure("snapshot") {
            let excluded = (config.checkpoint.map { [$0] } ?? []) + (config.buildLog.map { [$0] } ?? []) + config.excludedOutputPaths
            return try Workspace(project: config.project, workspace: config.workspace ?? config.project, excludingPaths: excluded)
        }
        do {
            let result = try evaluate(config, workspace: workspace, started: started, telemetry: telemetry)
            return finish(result, root: workspace.root, cleanup: workspace.cleanup)
        } catch {
            try? workspace.cleanup()
            throw error
        }
    }

    /// Removes the temporary workspace without ever losing a finished report. A process that outlived an interrupted run
    /// can still be writing into the workspace, so removal is retried before it is reported as a warning.
    static func finish(_ report: Report, root: URL, attempts: Int = 3, retryDelay: TimeInterval = 0.2,
                       cleanup: () throws -> Void) -> Report {
        var failure = ""
        for attempt in 1...max(1, attempts) {
            do {
                try cleanup()
                return report
            } catch {
                if !FileManager.default.fileExists(atPath: root.path) { return report }
                failure = String(describing: error)
                if attempt < attempts { Thread.sleep(forTimeInterval: retryDelay) }
            }
        }
        let warning = "Could not remove the temporary workspace \(root.path): \(failure)"
        try? FileHandle.standardError.write(contentsOf: Data("targeted-mutation-swift: Warning: \(Reporting.safe(warning))\n".utf8))
        var stats = report.stats
        stats.warnings = (stats.warnings ?? []) + [warning]
        return Report(findings: report.findings, stats: stats, elapsedSeconds: report.elapsedSeconds,
                      minScore: report.minScore, evaluation: report.evaluation,
                      ignoreLikelyEquivalent: report.ignoreLikelyEquivalent == true,
                      failOnGaps: report.failOnGaps, failOnUnreached: report.failOnUnreached,
                      capabilities: report.capabilities)
    }

    private struct Plan {
        let inventory: SwiftPMInventory?
        let sources: [String: SourceFile]
        let candidates: [Candidate]
        let staleReplayIDs: [String]
        let emptyScopeReason: String?
        let warnings: [String]
    }

    private static func plan(_ config: Configuration, checkout: URL) throws -> Plan {
        guard config.shardCount > 0, (0..<config.shardCount).contains(config.shardIndex) else { throw TMTError("Invalid shard") }
        try Scanner.validateRules(config.rules, allowExcludeOnly: false)
        try Scanner.validateRules(config.excludedRules, allowExcludeOnly: true)
        var lineCountsByFile: [String: Int] = [:]
        let canonicalCheckout = Workspace.canonical(checkout)
        for lineSpec in config.lines {
            let path = lineSpec.file
            let file = checkout.appendingPathComponent(path)
            if lineCountsByFile[path] == nil {
                guard file.pathExtension == "swift" else {
                    throw TMTError("Unknown Swift source in --lines: \(path)")
                }
                var linkInfo = stat()
                guard lstat(file.path, &linkInfo) == 0, (linkInfo.st_mode & S_IFMT) == S_IFREG else {
                    throw TMTError("Unknown Swift source in --lines: \(path)")
                }
                guard Workspace.relative(Workspace.canonical(file), to: canonicalCheckout) != nil else {
                    throw TMTError("Unknown Swift source in --lines: \(path)")
                }
                if lineSpec.lines != nil {
                    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else { throw TMTError("Unknown Swift source in --lines: \(path)") }
                    defer { close(fd) }
                    var fdInfo = stat()
                    guard fstat(fd, &fdInfo) == 0, (fdInfo.st_mode & S_IFMT) == S_IFREG else {
                        throw TMTError("Unknown Swift source in --lines: \(path)")
                    }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    let data = try handle.readToEnd() ?? Data()
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw TMTError("Source file in --lines is not valid UTF-8: \(path)")
                    }
                    let map = SourceMap(text)
                    let physicalCount = text.isEmpty ? 0 : (text.utf8.last == 10 ? max(1, map.starts.count - 1) : map.starts.count)
                    let count = config.undoChanges ? max(physicalCount, map.starts.count) : physicalCount
                    lineCountsByFile[path] = count
                }
            }
            if let range = lineSpec.lines {
                if lineCountsByFile[path] == nil {
                    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
                    guard fd >= 0 else { throw TMTError("Unknown Swift source in --lines: \(path)") }
                    defer { close(fd) }
                    var fdInfo = stat()
                    guard fstat(fd, &fdInfo) == 0, (fdInfo.st_mode & S_IFMT) == S_IFREG else {
                        throw TMTError("Unknown Swift source in --lines: \(path)")
                    }
                    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
                    let data = try handle.readToEnd() ?? Data()
                    guard let text = String(data: data, encoding: .utf8) else {
                        throw TMTError("Source file in --lines is not valid UTF-8: \(path)")
                    }
                    let map = SourceMap(text)
                    let physicalCount = text.isEmpty ? 0 : (text.utf8.last == 10 ? max(1, map.starts.count - 1) : map.starts.count)
                    let count = config.undoChanges ? max(physicalCount, map.starts.count) : physicalCount
                    lineCountsByFile[path] = count
                }
                let effectiveLineCount = lineCountsByFile[path] ?? 0
                if range.lowerBound > effectiveLineCount || range.upperBound > effectiveLineCount {
                    let label = range.lowerBound == range.upperBound ? "\(range.lowerBound)" : "\(range.lowerBound)-\(range.upperBound)"
                    throw TMTError("Line range \(label) is out of range for \(path) (file has \(effectiveLineCount) line(s))")
                }
            }
        }
        if config.replayIDs?.isEmpty == true, config.selectedIDs.isEmpty {
            var emptyReplayWarnings: [String] = []
            if !config.lines.isEmpty || !config.includes.isEmpty {
                let inventory = config.xcode == nil ? try SwiftPMInventory.load(driver: config.swift, project: checkout) : nil
                let discovered = try SourceFile.discoverWithDiagnostics(project: checkout, include: config.includes,
                    exclude: config.excludes, swiftPM: config.xcode == nil,
                    allowed: inventory?.paths(includeTestTargets: !config.includes.isEmpty))
                if !config.includes.isEmpty, discovered.files.isEmpty, !discovered.matchedAnyIncludeBeforeExclude {
                    let patterns = config.includes.map { "'\($0)'" }.joined(separator: ", ")
                    throw TMTError("--include matched no Swift source files in scope: \(patterns) (check path, glob, or SwiftPM targets).")
                }
                let discoveredPaths = Set(discovered.files.map(\.path))
                for lineSpec in config.lines {
                    guard discoveredPaths.contains(lineSpec.file) else {
                        throw TMTError("Source file in --lines is outside discovered mutation scope (check target, --include, or --exclude): \(lineSpec.file)")
                    }
                }
                let unmatchedForWarnings = discovered.files.isEmpty ? discovered.unmatchedIncludesBeforeExclude : discovered.unmatchedIncludes
                var seen: Set<String> = []
                for pattern in unmatchedForWarnings {
                    let message = "--include pattern '\(pattern)' matched no source files."
                    if seen.insert(message).inserted {
                        emptyReplayWarnings.append(message)
                    }
                }
            }
            let reason = "previous report contained 0 surviving gaps to replay"
            if config.failOnEmpty { throw TMTError("No mutation candidates selected (\(reason)).") }
            return Plan(inventory: nil, sources: [:], candidates: [], staleReplayIDs: [], emptyScopeReason: reason, warnings: emptyReplayWarnings)
        }
        let inventory = config.xcode == nil ? try SwiftPMInventory.load(driver: config.swift, project: checkout) : nil
        let discovered = try SourceFile.discoverWithDiagnostics(project: checkout, include: config.includes,
            exclude: config.excludes, swiftPM: config.xcode == nil,
            allowed: inventory?.paths(includeTestTargets: !config.includes.isEmpty))
        if !config.includes.isEmpty, discovered.files.isEmpty, !discovered.matchedAnyIncludeBeforeExclude {
            let patterns = config.includes.map { "'\($0)'" }.joined(separator: ", ")
            throw TMTError("--include matched no Swift source files in scope: \(patterns) (check path, glob, or SwiftPM targets).")
        }
        let sources = discovered.files
        let discoveredPaths = Set(sources.map(\.path))
        for lineSpec in config.lines {
            guard discoveredPaths.contains(lineSpec.file) else {
                throw TMTError("Source file in --lines is outside discovered mutation scope (check target, --include, or --exclude): \(lineSpec.file)")
            }
        }
        let scope = try config.since.map { try Scope.changes(since: $0, project: config.project, sources: sources, undo: config.undoChanges) }
        var candidates: [Candidate] = []
        var warnings: [String] = []
        var seenWarnings: Set<String> = []
        func recordWarning(_ message: String) {
            if seenWarnings.insert(message).inserted {
                warnings.append(message)
            }
        }
        let unmatchedForWarnings = sources.isEmpty ? discovered.unmatchedIncludesBeforeExclude : discovered.unmatchedIncludes
        for pattern in unmatchedForWarnings {
            recordWarning("--include pattern '\(pattern)' matched no source files.")
        }
        let fullActive = config.full || config.sourceOnly || config.replayIDs != nil
        for rule in config.rules {
            if rule == "pr-revert" && (!config.undoChanges || config.since == nil) {
                recordWarning("Rule 'pr-revert' requires --since and --undo-changes and will not match without them.")
            }
        }
        let requested = config.selectedIDs.union(config.replayIDs ?? [])
        var available: Set<String> = []
        var scannedTotal = 0
        // A former name such as `method-alternative` still selects the default edits that left the rule.
        var unmatchedRules = fullActive ? [] : config.rules.filter { $0 != "pr-revert" && !Scanner.selectsDefaultRule($0) }
        func lineMatches(_ candidate: Candidate) -> Bool {
            config.lines.isEmpty || config.lines.contains { $0.contains(candidate) }
        }
        let environment = sources.contains { $0.text.contains("#if") }
            ? conditionalCompilationEnvironment(config, checkout: checkout) : .host
        // A file outside the selection can still declare an operator that the selected files use. When the files cannot be
        // read, every name counts as declared.
        let isNarrowed = !config.includes.isEmpty || !config.excludes.isEmpty
        let neighbors = !isNarrowed ? sources : try? SourceFile.discoverWithDiagnostics(project: checkout, include: [], exclude: [],
            swiftPM: config.xcode == nil, allowed: inventory?.paths(includeTestTargets: true)).files
        let projectOverloads = (neighbors.map { $0 + sources })?.reduce(into: Set<String>()) {
            $0.formUnion(Scanner.declaredOverloads(in: $1.text))
        } ?? Scanner.overloadableNames
        for source in sources {
            let named = config.lines.contains { $0.file == source.path }
            if requested.isEmpty, !config.lines.isEmpty, !named { continue }
            let scannedResult = try Scanner.scanWithDiagnostics(file: source.path, source: source.text,
                full: config.full || config.sourceOnly || config.replayIDs != nil, named: named,
                projectOverloads: projectOverloads, environment: environment)
            let scanned = scannedResult.candidates
            for w in scannedResult.warnings where seenWarnings.insert(w).inserted {
                warnings.append(w)
            }
            scannedTotal += scanned.count
            unmatchedRules.removeAll { rule in scanned.contains { $0.belongs(toRule: rule) } }
            if !requested.isEmpty { available.formUnion(scanned.lazy.flatMap(\.selectableIDs).filter { requested.contains($0) }) }
            candidates += scanned.filter { scope?.contains($0, restricting: config.lines) ?? lineMatches($0) }
        }
        if let reverts = scope?.reverts {
            scannedTotal += reverts.count
            if !requested.isEmpty { available.formUnion(reverts.lazy.map(\.id).filter { requested.contains($0) }) }
            candidates += reverts.filter(lineMatches)
        }
        for rule in unmatchedRules {
            recordWarning("Rule '\(rule)' requires --full (or --source-only) and will not match in the default profile.")
        }
        let afterScopeCount = candidates.count
        var staleReplayIDs: [String] = []
        if let replay = config.replayIDs {
            staleReplayIDs = replay.subtracting(available).sorted()
            candidates = candidates.filter { $0.selectableIDs.contains(where: replay.contains) }
        }
        if !config.selectedIDs.isSubset(of: available) {
            throw TMTError("Unknown candidate IDs: \(config.selectedIDs.subtracting(available).sorted().joined(separator: ", "))")
        }
        if !config.selectedIDs.isEmpty { candidates = candidates.filter { $0.selectableIDs.contains(where: config.selectedIDs.contains) } }
        let afterReplayCount = candidates.count
        if !config.rules.isEmpty { candidates = candidates.filter { item in config.rules.contains(where: item.belongs(toRule:)) } }
        if !config.excludedRules.isEmpty {
            let excludeMessageStrings = config.excludedRules.contains("string-empty:messages")
            candidates = candidates.filter { item in
                !config.excludedRules.contains(where: item.belongs(toRule:)) && !(excludeMessageStrings && item.isMessageString)
            }
        }
        let afterRuleCount = candidates.count
        guard config.shardCount > 0, (0..<config.shardCount).contains(config.shardIndex) else { throw TMTError("Invalid shard") }
        if config.shardCount > 1 {
            candidates = candidates.filter {
                let value = UInt64($0.id.prefix(16), radix: 16) ?? 0
                return value % UInt64(config.shardCount) == UInt64(config.shardIndex)
            }
        }
        if !staleReplayIDs.isEmpty, !config.allowStaleSurvivors {
            let details = staleReplayIDs.prefix(5).map { id in
                config.replaySummaries[id]?.briefDescription ?? id
            }.joined(separator: "; ")
            let more = staleReplayIDs.count > 5 ? " (+\(staleReplayIDs.count - 5) more)" : ""
            let remaining = candidates.count
            let hint = remaining > 0
                ? " Pass --allow-stale-survivors to evaluate the remaining \(remaining) valid candidate(s)."
                : " List current candidates or check the source selection."
            throw TMTError("Previous report contains \(staleReplayIDs.count) stale or unavailable candidate IDs: \(details)\(more).\(hint)")
        }
        let emptyReason: String?
        if candidates.isEmpty {
            if sources.isEmpty {
                emptyReason = (!config.includes.isEmpty || !config.excludes.isEmpty)
                    ? "no source files matched --include/--exclude"
                    : "no Swift source files discovered"
            } else if scannedTotal == 0 {
                emptyReason = "no mutation sites found in selected source files"
            } else if afterScopeCount == 0 {
                if config.since != nil && !config.lines.isEmpty {
                    emptyReason = "no candidates matched --since and --lines"
                } else if config.since != nil {
                    emptyReason = "no candidates matched --since"
                } else {
                    emptyReason = "no candidates matched --lines"
                }
            } else if afterReplayCount == 0 {
                if !staleReplayIDs.isEmpty, let replayCount = config.replayIDs?.count, staleReplayIDs.count == replayCount {
                    emptyReason = "all \(staleReplayIDs.count) replay candidate(s) were stale"
                } else if !staleReplayIDs.isEmpty {
                    emptyReason = "no remaining valid replay candidates matched the current selection"
                } else {
                    emptyReason = "no candidates matched --replay-survivors/--candidate"
                }
            } else if afterRuleCount == 0 {
                emptyReason = "no candidates matched --rule/--exclude-rule"
            } else {
                emptyReason = "no candidates assigned to shard \(config.shardIndex)/\(config.shardCount)"
            }
        } else {
            emptyReason = nil
        }
        if config.failOnEmpty, candidates.isEmpty {
            throw TMTError("No mutation candidates selected (\(emptyReason ?? "empty scope")).")
        }
        return Plan(inventory: inventory, sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.path, $0) }),
                    candidates: candidates, staleReplayIDs: staleReplayIDs, emptyScopeReason: emptyReason,
                    warnings: warnings)
    }

    /// Describes the build that will compile the sources. Unverifiable toolchain properties stay unknown (nil)
    /// so active `#if` clauses are never dropped due to a failed or partial `--version` query.
    static func conditionalCompilationEnvironment(_ config: Configuration, checkout: URL) -> ConditionalCompilationEnvironment {
        let (tool, arguments) = config.xcode == nil ? (config.swift, ["--version"]) : (config.xcrun, ["swiftc", "--version"])
        let version = try? ProcessRunner().run(tool, arguments, at: checkout, timeout: 30)
        var environment = version.flatMap { $0.success ? ConditionalCompilationEnvironment(swiftVersionOutput: $0.output) : nil } ?? .unknown
        if let xcode = config.xcode {
            // The compiler reports its default target; the destination decides the real one and may build several architectures.
            environment.os = ConditionalCompilationEnvironment.os(forXcodeDestination: xcode.destination)
            environment.arch = nil
        }
        return environment
    }

    private static func evaluate(_ config: Configuration, workspace: Workspace, started: ContinuousClock.Instant,
                                 telemetry: Telemetry) throws -> Report {
        let cacheLocation = try config.buildCache.map { try BaselineBuildCache.location($0, outside: workspace.original) }
        let project = workspace.projectPath.isEmpty ? workspace.seed : workspace.seed.appendingPathComponent(workspace.projectPath)
        telemetry.phase("Discovering mutations")
        let selection = try telemetry.measure("discovery") { try plan(config, checkout: project) }
        var byID: [String: Finding] = [:]
        var stats = RunStats()
        if !selection.staleReplayIDs.isEmpty {
            stats.staleReplayIDs = selection.staleReplayIDs
            telemetry.phase("Skipping \(selection.staleReplayIDs.count) stale replay candidate(s)")
        }
        stats.emptyScopeReason = selection.emptyScopeReason
        let initialWarnings = config.initialWarnings + selection.warnings
        if !initialWarnings.isEmpty {
            stats.warnings = initialWarnings
            for warning in initialWarnings {
                telemetry.phase("Warning: \(warning)")
            }
        }
        if config.reportOnly {
            guard let path = config.checkpoint else {
                throw TMTError("--report-only requires --checkpoint")
            }
            let key = try Journal.identity(workspace: workspace, configuration: config, candidates: selection.candidates)
            let restored = try Journal.loadReadOnly(url: path, key: key)
            let tracker = SiblingTracker(mode: config.skipSiblings, config: config)
            let items = Dictionary(uniqueKeysWithValues: selection.candidates.map { ($0.id, $0) })
            // Several survivors can coexist after a resume with different baseline settings.
            // Match the exact recorded explanation against every currently eligible owner.
            var validReasons: [String: SiblingKey] = [:]
            for item in selection.candidates where config.skipSiblings != .off {
                if let saved = restored[item.id], let owner = tracker.owner(for: saved.restored(for: item)) {
                    validReasons[owner.reason] = owner.key
                }
            }
            var rawByID: [String: Finding] = [:]
            for item in selection.candidates {
                if let reason = item.suppression, !config.auditIgnores {
                    rawByID[item.id] = Finding(item, .suppressed, "directive", reason)
                } else if let saved = restored[item.id], saved.isSiblingSkip {
                    // An alias shares the skipped edit's group, which can differ from its own rule.
                    if !(config.auditIgnores && item.suppression != nil),
                       let skipped = items[saved.reusedFrom ?? item.id],
                       let reason = saved.detail, let key = validReasons[reason],
                       SiblingKey.make(for: skipped, mode: config.skipSiblings) == key {
                        if saved.reusedFrom == nil { stats.siblingSkipped = (stats.siblingSkipped ?? 0) + 1 }
                        rawByID[item.id] = saved.restored(for: item)
                    } else {
                        let detail = (saved.detail ?? "Skipped sibling") + ". The checkpoint no longer justifies this skip. Use --resume to evaluate it."
                        rawByID[item.id] = Finding(item, .error, "checkpoint-report", detail)
                    }
                } else if let saved = restored[item.id] {
                    stats.resumed += 1
                    rawByID[item.id] = saved.restored(for: item)
                } else {
                    rawByID[item.id] = Finding(item, .error, "checkpoint-report", "Candidate was not evaluated in checkpoint")
                }
            }
            let finalized = Self.finalizeFindings(
                candidates: selection.candidates,
                byID: rawByID,
                config: config,
                interrupted: false,
                telemetry: telemetry
            )
            if finalized.unevaluatedCount > 0 { stats.unevaluated = finalized.unevaluatedCount }
            for warning in finalized.auditWarnings {
                if stats.warnings == nil { stats.warnings = [] }
                if stats.warnings?.contains(warning) == false {
                    stats.warnings?.append(warning)
                }
                telemetry.phase("Warning: \(warning)")
            }
            stats.baselineSkippedReason = "report-only"
            stats.timing = telemetry.snapshot()
            let elapsed = started.duration(to: .now).components
            return Report(findings: finalized.findings, stats: stats,
                          elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                          minScore: config.minScore, ignoreLikelyEquivalent: config.ignoreLikelyEquivalent,
                          failOnGaps: config.failOnGaps, failOnUnreached: config.failOnUnreached,
                          capabilities: Self.capabilities(for: config))
        }
        let journal: Journal?
        if let path = config.checkpoint {
            let key = try Journal.identity(workspace: workspace, configuration: config, candidates: selection.candidates)
            let opened = try Journal(url: path, key: key, resume: config.resume, resetOnMismatch: config.checkpointResetOnMismatch)
            if opened.resetOccurred {
                telemetry.phase("Checkpoint fingerprint mismatch; resetting checkpoint and starting fresh")
            }
            journal = opened
        } else { journal = nil }
        defer { journal?.closeJournal() }
        let buildLogWriter = try config.buildLog.map { try BuildLogWriter(url: $0) }
        defer { buildLogWriter?.closeLog() }
        var pending: [Candidate] = []
        for item in selection.candidates {
            if let reason = item.suppression, !config.auditIgnores {
                byID[item.id] = Finding(item, .suppressed, "directive", reason)
            } else if let restored = journal?.restored[item.id] {
                byID[item.id] = restored.restored(for: item)
                stats.resumed += 1
            } else {
                pending.append(item)
            }
        }

        telemetry.selected(selection.candidates.count, resumed: stats.resumed)
        for item in selection.candidates {
            if let finding = byID[item.id] {
                telemetry.complete(progressFinding(finding, config: config), countedForETA: false)
            }
        }
        let sharesBinary = !config.sourceOnly
        var owners: [ReplayEdit: String] = [:]
        var aliases: [(candidate: Candidate, owner: String)] = []
        var aliasesByOwner: [String: [Candidate]] = [:]
        // Prefer richer non-.expression schemas (comparison/logical/booleanCondition/scalarInt/ternary/nilCoalescing)
        // over .expression schemas over nil so deduplication preserves operand/boolean observation semantics.
        let orderedPending = sharesBinary
            ? (pending.filter { $0.schema != nil && $0.schema?.resolvedKind != .expression }
                + pending.filter { $0.schema?.resolvedKind == .expression }
                + pending.filter { $0.schema == nil })
            : pending
        pending = orderedPending.filter { candidate in
            let key = ReplayEdit(candidate, usesSchema: sharesBinary, observesIntegers: config.assumeStandardIntegerOperators)
            if let owner = owners[key] {
                aliases.append((candidate, owner))
                aliasesByOwner[owner, default: []].append(candidate)
                return false
            }
            owners[key] = candidate.id
            return true
        }
        var reusedEdits = 0
        var siblingSkipped = 0
        let siblingTracker = SiblingTracker(mode: config.skipSiblings, config: config)
        for (_, finding) in byID {
            siblingTracker.recordIfSurviving(finding)
        }
        var sharedEvidence: [String: Finding] = [:]
        var sourceReasons: [String: String] = [:]
        for item in pending {
            sourceReasons[item.id] = config.sourceOnly ? "source-only-requested" :
                item.schema == nil ? "no-shared-schema" : "shared-variant-not-emitted"
        }

        let initialTimeout = config.timeout ?? 120
        let escalations = EscalationCounter()
        let abnormalExitHook = config.afterAbnormalExit.map { AbnormalExitHookRunner(command: $0, timeout: min(60.0, max(10.0, initialTimeout))) }
        let failedTrialHook = config.afterFailedTrial.map { FailedTrialHookRunner(command: $0, timeout: min(60.0, max(10.0, initialTimeout))) }
        func appendWarning(_ message: String) {
            if stats.warnings == nil { stats.warnings = [] }
            if stats.warnings?.contains(message) == false {
                stats.warnings?.append(message)
            }
            telemetry.phase("Warning: \(message)")
        }
        func syncProcessStats() {
            stats.killGraceExited = escalations.exitedCount
            stats.killGraceEscalations = escalations.count
            if let abnormalExitHook {
                if abnormalExitHook.runs > 0 {
                    stats.afterAbnormalExitRuns = abnormalExitHook.runs
                }
                for w in abnormalExitHook.warnings {
                    appendWarning(w)
                }
            }
            if let failedTrialHook {
                if failedTrialHook.runs > 0 {
                    stats.afterFailedTrialRuns = failedTrialHook.runs
                }
                for w in failedTrialHook.warnings {
                    appendWarning(w)
                }
            }
        }
        func makeBaselineFailure(_ message: String) -> TMTError {
            syncProcessStats()
            stats.baselineFailure = message
            stats.timing = telemetry.snapshot()
            let elapsed = started.duration(to: .now).components
            let report = Report(findings: [], stats: stats,
                                elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                                minScore: config.minScore, evaluation: "baseline-failed",
                                ignoreLikelyEquivalent: config.ignoreLikelyEquivalent,
                                failOnGaps: config.failOnGaps, failOnUnreached: config.failOnUnreached,
                                capabilities: Self.capabilities(for: config))
            return TMTError(message, report: report)
        }
        var backend = Backend(swift: config.swift, xcode: config.xcode, filters: config.filters, skipFilters: config.skipFilters,
                              buildTimeout: config.buildTimeout,
                              testTimeout: initialTimeout, killGrace: config.killGrace,
                              buildJobs: max(1, min(config.jobs, 8)), swiftBuildSystem: config.swiftBuildSystem,
                              xcrun: config.xcrun, buildLog: buildLogWriter, heartbeatInterval: config.buildProgressInterval,
                              escalations: escalations, abnormalExitHook: abnormalExitHook, failedTrialHook: failedTrialHook)
        var normalInventory: [String] = []
        var reusableLane: Lane?
        var cache: BaselineBuildCache?
        let sourceWorkers = max(1, config.workers ?? (config.xcode == nil ? config.jobs : 1))
        var lastBaselineBuildSeconds: Double = 0
        var lastBaselineTestSeconds: Double = 0
        var simPool: SimulatorPool? = nil
        func cleanupSimulatorPool() {
            guard let pool = simPool else { return }
            let remaining = pool.cleanup()
            if !remaining.isEmpty {
                appendWarning("Could not delete cloned simulator(s): \(remaining.joined(separator: ", "))")
            }
            simPool = nil
        }
        defer {
            cleanupSimulatorPool()
            withExtendedLifetime(cache) {}
        }
        if !pending.isEmpty && !Interruptions.requested {
            do {
            var cachedLane: Lane?
            var cacheKey: String?
            var cacheMetadata: [String: String] = [:]
            if let cacheLocation {
                do {
                    cache = try BaselineBuildCache(location: cacheLocation, workspace: workspace, xcode: config.xcode)
                    if let cache {
                        let prepared = try telemetry.measure("baseline-cache-prepare") {
                            let computed = try BaselineBuildCache.keyAndMetadata(workspace: workspace, config: config)
                            cacheKey = computed.key
                            cacheMetadata = computed.metadata
                            return try cache.prepare(workspace, key: computed.key, metadata: computed.metadata)
                        }
                        cachedLane = prepared.lane
                        stats.buildCache = prepared.hit ? "hit" : "miss"
                        stats.buildCacheDetail = prepared.missReason
                    } else { stats.buildCache = "busy" }
                } catch {
                    cache = nil
                    stats.buildCache = "unavailable"
                    stats.buildCacheDetail = String(describing: error)
                    telemetry.phase("Build cache unavailable: \(error)")
                }
            }
            let control = try cachedLane ?? workspace.makeLane("baseline")
            reusableLane = control
            var staged = false
            func buildBaseline() throws -> CommandResult {
                telemetry.phase("Building baseline")
                stats.builds += 1
                let buildStart = ContinuousClock.now
                let res: CommandResult
                do {
                    res = try telemetry.measure("baseline-build") { try backend.build(control, phase: "Building baseline", telemetry: telemetry) }
                } catch {
                    if Interruptions.requested { throw error }
                    if let existing = error as? TMTError, existing.report != nil { throw existing }
                    throw makeBaselineFailure("Baseline build failed: \(error)")
                }
                let d = buildStart.duration(to: .now).components
                lastBaselineBuildSeconds = Double(d.seconds) + Double(d.attoseconds) / 1e18
                return res
            }
            func useColdArtifacts(reason: String) throws {
                cache?.discardImage()
                let manager = FileManager.default
                if manager.fileExists(atPath: control.build.path) { try manager.removeItem(at: control.build) }
                stats.buildCache = "miss"
                stats.buildCacheDetail = reason
            }
            func stageBaseline() {
                guard let cache, let cacheKey, stats.buildCache == "miss" else { return }
                do {
                    try telemetry.measure("baseline-cache-save") { try cache.stage(control, key: cacheKey, metadata: cacheMetadata) }
                    staged = true
                } catch { telemetry.phase("Could not stage baseline build artifacts: \(error)") }
            }
            func testBaseline() throws -> TestResult {
                telemetry.phase(config.xcode == nil ? "Running baseline tests" : "Running Xcode baseline tests")
                let testStart = ContinuousClock.now
                let res: TestResult
                do {
                    res = try telemetry.measure(config.xcode == nil ? "baseline-test" : "baseline-xcode") {
                        try backend.test(control)
                    }
                } catch {
                    if Interruptions.requested { throw error }
                    if let existing = error as? TMTError, existing.report != nil { throw existing }
                    throw makeBaselineFailure("Baseline tests failed: \(error)")
                }
                let d = testStart.duration(to: .now).components
                lastBaselineTestSeconds = Double(d.seconds) + Double(d.attoseconds) / 1e18
                return res
            }
            var build = try buildBaseline()
            if !build.success, !build.timedOut, !Interruptions.requested, stats.buildCache == "hit" {
                try useColdArtifacts(reason: "build-failed")
                build = try buildBaseline()
            }
            guard build.success else {
                if Interruptions.requested { throw TMTError("Interrupted during baseline build") }
                if build.timedOut {
                    throw makeBaselineFailure("Baseline build timed out after \(formatLimitSeconds(config.buildTimeout)) (pass --build-timeout <SECONDS> to increase): \(build.brief)")
                }
                throw makeBaselineFailure("Baseline build failed: \(build.brief)")
            }
            stageBaseline()
            var suite = try testBaseline()
            if suite.state != .passed, stats.buildCache == "hit" {
                cache?.discardImage()
                if suite.state == .unconfirmed, !Interruptions.requested {
                    try useColdArtifacts(reason: "test-unconfirmed")
                    let build = try buildBaseline()
                    guard build.success else {
                        if Interruptions.requested { throw TMTError("Interrupted during baseline build") }
                        if build.timedOut {
                            throw makeBaselineFailure("Baseline build timed out after \(formatLimitSeconds(config.buildTimeout)) (pass --build-timeout <SECONDS> to increase): \(build.brief)")
                        }
                        throw makeBaselineFailure("Baseline build failed: \(build.brief)")
                    }
                    stageBaseline()
                    suite = try testBaseline()
                }
            }
            guard suite.state == .passed else {
                if Interruptions.requested { throw TMTError("Interrupted during baseline tests") }
                if suite.state == .timedOut {
                    throw makeBaselineFailure("Baseline tests timed out after \(formatLimitSeconds(initialTimeout)) (pass --timeout <SECONDS> to increase): \(suite.detail)")
                }
                throw makeBaselineFailure("Baseline tests did not pass or no tests executed: \(suite.detail)")
            }
            if config.timeout == nil {
                let adaptive = max(10.0, min(120.0, 5.0 + 5.0 * lastBaselineTestSeconds))
                backend = Backend(swift: backend.swift, xcode: backend.xcode, filters: backend.filters, skipFilters: backend.skipFilters,
                                  buildTimeout: backend.buildTimeout, testTimeout: adaptive,
                                  isAdaptiveTimeout: true, killGrace: backend.killGrace,
                                  buildJobs: backend.buildJobs, swiftBuildSystem: backend.swiftBuildSystem,
                                  xcrun: backend.xcrun, buildLog: backend.buildLog, heartbeatInterval: backend.heartbeatInterval,
                                  escalations: escalations, abnormalExitHook: abnormalExitHook, failedTrialHook: failedTrialHook)
            }
            if staged {
                do { try cache?.publish() }
                catch { telemetry.phase("Could not publish baseline build artifacts: \(error)") }
            }
            normalInventory = suite.inventory
            var compiledXcodeSources: Set<String> = []
            if config.xcode != nil {
                let compiled = backend.compiledXcodeFiles(control)
                compiledXcodeSources = compiled
                pending = pending.filter { candidate in
                    if compiled.contains(candidate.file) { return true }
                    let finding = Finding(candidate, .error, "xcode-build-inventory",
                        "The selected scheme did not list this source file in its compiled inputs.")
                    byID[candidate.id] = finding
                    telemetry.complete(finding)
                    return false
                }
            }

            func ensureSimulatorPool(workers requestedCount: Int) throws -> SimulatorPool? {
                guard let xcode = config.xcode, requestedCount > 1 else { return nil }
                if let existing = simPool, existing.destinations.count >= requestedCount {
                    return existing
                }
                cleanupSimulatorPool()
                telemetry.phase("Preparing \(requestedCount) Xcode worker destination(s)")
                let created = try telemetry.measure("simulator-pool-prepare") {
                    try SimulatorPool.prepare(destination: xcode.destination, workers: requestedCount, xcrun: config.xcrun)
                }
                simPool = created
                return created
            }

            if !config.sourceOnly, pending.contains(where: { $0.schema != nil }) {
                let shared = control
                telemetry.phase("Preparing shared test bundle")
                var applied = try telemetry.measure("shared-prepare") {
                    try Instrumentation.applyDetailed(candidates: pending, sources: selection.sources, to: shared)
                }
                var variants = applied.variants
                for id in applied.overlappingIDs {
                    sourceReasons[id] = "overlapping-site"
                }
                var xcuiOriginals: [String: String] = [:]
                // A UI test file without its bridge starts the app without the trace settings.
                var lostBridge = false
                if config.xcode != nil, !variants.isEmpty {
                    let excluded = Set(variants.values.map { $0.candidate.file })
                    let uiCandidates = compiledXcodeSources.subtracting(excluded)
                    xcuiOriginals = try XCUIBridge.apply(in: shared, compiledFiles: uiCandidates)
                    lostBridge = !XCUIBridge.unbridged(in: shared, compiledFiles: compiledXcodeSources,
                                                       bridged: Set(xcuiOriginals.keys)).isEmpty
                }
                let traceServer: TraceServer? = (config.xcode != nil && !variants.isEmpty) ? try TraceServer() : nil
                defer {
                    traceServer?.stop()
                    for (path, original) in xcuiOriginals {
                        try? FileTimes.write(original, to: shared.source(path))
                    }
                }
                func traceEnvironment(for directory: URL, extra: [String: String] = [:]) -> [String: String] {
                    var env = traceServer?.beginRun(traceDirectory: directory) ?? ["TMT_SWIFT_RUN_TRACE": directory.path]
                    for (k, v) in extra { env[k] = v }
                    return env
                }
                @discardableResult
                func finishTraceRun() -> Bool {
                    traceServer?.endRun() ?? false
                }
                if !variants.isEmpty {
                    telemetry.phase("Building shared test bundle")
                    stats.builds += 1
                    var build = try telemetry.measure("shared-build") { try backend.build(shared, phase: "Building shared test bundle", telemetry: telemetry) }
                    var instrumentedFiles = Set(variants.values.map { $0.candidate.file })
                    if !Interruptions.requested, !xcuiOriginals.isEmpty, BuildClassifier.canDiagnose(build) {
                        let failingUI = BuildClassifier.failedFiles(in: build.output, projectRoot: shared.project, candidates: Set(xcuiOriginals.keys))
                        if !failingUI.isEmpty {
                            lostBridge = true
                            for path in failingUI {
                                if let original = xcuiOriginals.removeValue(forKey: path) {
                                    try FileTimes.write(original, to: shared.source(path))
                                }
                            }
                            telemetry.phase("Retrying shared test bundle without XCUI bridge on \(failingUI.count) file(s)")
                            stats.builds += 1
                            build = try telemetry.measure("shared-build") { try backend.build(shared, phase: "Retrying shared test bundle", telemetry: telemetry) }
                        }
                    }
                    var plan = SwitchingPlan()
                    var sharedCandidatesForWorkers = pending
                    let candidatesByID = Dictionary(pending.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    func reinstrument() throws {
                        for path in instrumentedFiles {
                            guard let source = selection.sources[path] else { throw TMTError("Missing source: \(path)") }
                            try FileTimes.write(source.text, to: shared.source(path))
                        }
                        let before = Set(variants.keys)
                        applied = try telemetry.measure("shared-prepare") {
                            try Instrumentation.applyDetailed(candidates: sharedCandidatesForWorkers, sources: selection.sources, to: shared, plan: plan)
                        }
                        variants = applied.variants
                        for id in before where variants[id] == nil { sourceReasons[id] = "shared-build-failed" }
                        for id in applied.overlappingIDs { sourceReasons[id] = "overlapping-site" }
                        instrumentedFiles = Set(applied.files.keys)
                    }
                    // Narrow the shared bundle to what compiles: the diagnostics name an edit, the operands of a site, or
                    // the place of a site. Everything else of the file stays in the bundle.
                    var rounds = 0
                    while !Interruptions.requested, !applied.files.isEmpty, rounds < Self.repairLimit, BuildClassifier.canDiagnose(build) {
                        let diagnostics = BuildClassifier.diagnostics(in: build.output, projectRoot: shared.project, candidates: instrumentedFiles)
                        guard plan.absorb(diagnostics, emitted: applied.files, candidates: candidatesByID) else { break }
                        rounds += 1
                        try reinstrument()
                        if !applied.files.isEmpty {
                            telemetry.phase("Retrying shared test bundle after excluding \(plan.rejectedSiteCount) failing site(s) and \(plan.droppedIDs.count + plan.nonViable.count) edit(s)")
                            stats.builds += 1
                            build = try telemetry.measure("shared-build") { try backend.build(shared, phase: "Retrying shared test bundle", telemetry: telemetry) }
                        }
                    }
                    // Removing an upstream error can expose a different module's diagnostics on the next build.
                    var fileRounds = 0
                    while !Interruptions.requested, instrumentedFiles.count > 1, fileRounds < Self.repairLimit, BuildClassifier.canDiagnose(build) {
                        let failing = BuildClassifier.failedFiles(in: build.output, projectRoot: shared.project, candidates: instrumentedFiles)
                        guard !failing.isEmpty, failing.count < instrumentedFiles.count else { break }
                        fileRounds += 1
                        sharedCandidatesForWorkers.removeAll { failing.contains($0.file) }
                        try reinstrument()
                        guard !variants.isEmpty else { break }
                        telemetry.phase("Retrying shared test bundle after excluding \(failing.count) file(s)")
                        stats.builds += 1
                        build = try telemetry.measure("shared-build") { try backend.build(shared, phase: "Retrying shared test bundle", telemetry: telemetry) }
                    }
                    for id in variants.keys {
                        sourceReasons[id] = build.success ? "shared-control-mismatch" : "shared-build-failed"
                    }
                    // The type checker has rejected these edits by name, apart from the expression they replace. A build of their
                    // own could only repeat its message.
                    if build.success, !config.audit, !plan.nonViable.isEmpty {
                        pending = try pending.filter { item in
                            guard let message = plan.nonViable[item.id] else { return true }
                            for candidate in [item] + (aliasesByOwner[item.id] ?? []) {
                                let finding = Finding(candidate, .nonViable, "shared-build", message)
                                byID[candidate.id] = finding
                                try journal?.record(finding)
                                telemetry.complete(progressFinding(finding, config: config))
                            }
                            return false
                        }
                    }
                    if build.success, !variants.isEmpty {
                        let trace = try traceDirectory(in: shared)
                        defer { try? FileManager.default.removeItem(at: trace) }
                        let activeTests = normalInventory.filter { !$0.hasSuffix(":skipped") }
                        let xcodeFilterMap: [String: String] = (config.xcode != nil && config.perTestReachability && activeTests.count > 1)
                            ? backend.xcodeFilterMap(for: shared, inventory: activeTests) : [:]
                        var reachedBySite: [String: [String]]? = nil
                        var controlCoverage: TraceCoverage?
                        var observations = Observations(path: trace)

                        // Xcode forwards the trace settings through the test runner, and an app launched by a UI test may not
                        // inherit them. An empty trace there requires source evaluation.
                        if config.xcode == nil { try Observations.arm(trace) }
                        telemetry.phase("Validating shared test bundle")
                        var controlWriteError = false
                        let controlStart = ContinuousClock.now
                        let run = try telemetry.measure("shared-control-test") {
                            let env = traceEnvironment(for: trace)
                            defer { controlWriteError = finishTraceRun() }
                            return try backend.test(shared, environment: env)
                        }
                        let controlDuration = controlStart.duration(to: .now).components
                        let controlElapsed = Double(controlDuration.seconds) + Double(controlDuration.attoseconds) / 1e18
                        // A child process can fail to write its trace without failing the test that started it.
                        if run.detail.contains("Could not write targeted-mutation-swift trace") { controlWriteError = true }
                        if !controlWriteError, run.state == .passed, run.inventory == normalInventory {
                            observations = Observations(path: trace)
                            let coversTargets = !config.deterministic && observations.coversTargets(
                                selection.inventory, project: project, variants: variants, compiledXcodeSources: compiledXcodeSources, swift: config.swift)
                            let coverage = TraceCoverage(config: config, observations: observations,
                                                         isBridged: !xcuiOriginals.isEmpty, lostBridge: lostBridge,
                                                         coversTargets: coversTargets)
                            controlCoverage = coverage
                            if coverage.isComplete, activeTests.count == 1 {
                                var singleMap: [String: [String]] = [:]
                                for event in observations.events where event.hasPrefix("r-") {
                                    singleMap[String(event.dropFirst(2))] = activeTests
                                }
                                reachedBySite = singleMap
                            } else if coverage.isComplete, config.perTestReachability, activeTests.count > 1,
                                      TestFilter.canFilterIndividually(activeTests, xcode: config.xcode != nil, xcodeFilterMap: xcodeFilterMap) {
                                telemetry.phase("Probing per-test reachability (\(activeTests.count) tests)")
                                var probeDirs: [URL] = []
                                var siteMap: [String: [String]] = [:]
                                var probeOK = true
                                defer { for dir in probeDirs { try? FileManager.default.removeItem(at: dir) } }
                                for testID in activeTests {
                                    if Interruptions.requested { probeOK = false; break }
                                    let probeDir = try traceDirectory(in: shared)
                                    probeDirs.append(probeDir)
                                    let probeRun: TestResult
                                    var probeWriteError = false
                                    let probeStart = ContinuousClock.now
                                    do {
                                        probeRun = try telemetry.measure("shared-reachability-probe") {
                                            let env = traceEnvironment(for: probeDir)
                                            defer { probeWriteError = finishTraceRun() }
                                            return try backend.test(shared, environment: env,
                                                                    onlyTests: [testID], xcodeFilterMap: xcodeFilterMap)
                                        }
                                    } catch {
                                        if Interruptions.requested { probeOK = false; break }
                                        throw error
                                    }
                                    let probeDuration = probeStart.duration(to: .now).components
                                    let probeElapsed = Double(probeDuration.seconds) + Double(probeDuration.attoseconds) / 1e18
                                    guard !probeWriteError, probeRun.state == .passed, probeRun.inventory == [testID] else {
                                        probeOK = false
                                        if !Interruptions.requested {
                                            let reason = Self.describeControlMismatch(
                                                prefix: "Per-test reachability probe for \(testID)",
                                                run: probeRun, expectedInventory: [testID], writeError: probeWriteError,
                                                elapsedSeconds: probeElapsed, timeoutSeconds: backend.testTimeout,
                                                isAdaptiveTimeout: backend.isAdaptiveTimeout
                                            )
                                            appendWarning("\(reason); disabling narrowed replays.")
                                        }
                                        break
                                    }
                                    let probeObs = Observations(path: probeDir)
                                    for event in probeObs.events where event.hasPrefix("r-") {
                                        let site = String(event.dropFirst(2))
                                        siteMap[site, default: []].append(testID)
                                    }
                                }
                                if probeOK {
                                    // Keep narrowed reachability only for sites where individual probes observed reachability
                                    // consistent with the full suite control run.
                                    var validatedMap: [String: [String]] = [:]
                                    for (site, tests) in siteMap where observations.reached(site) {
                                        validatedMap[site] = tests.sorted()
                                    }
                                    reachedBySite = validatedMap
                                }
                            }
                        } else if !Interruptions.requested {
                            let reason = Self.describeControlMismatch(
                                prefix: "Shared control run",
                                run: run, expectedInventory: normalInventory, writeError: controlWriteError,
                                elapsedSeconds: controlElapsed, timeoutSeconds: backend.testTimeout,
                                isAdaptiveTimeout: backend.isAdaptiveTimeout
                            )
                            appendWarning("\(reason); falling back to isolated source edits.")
                        }

                        if let coverage = controlCoverage {
                            let direct: DirectSwiftTests? = !coverage.partialTrace && config.xcode == nil ? (try? telemetry.measure("direct-validation") {
                                try DirectSwiftTests.validated(backend: backend, lane: shared, expected: normalInventory)
                            }) : nil
                            // `x ?? 0` with a `Double?` is a `Double`, and `(0)` alone is an `Int`. The shared build has only one type.
                            let retyped = Set(pending.filter { item in
                                variants[item.id].map { observations.changesType(item, site: $0.site) } == true
                            }.map(\.id))
                            for id in retyped { sourceReasons[id] = "inferred-type-differs" }
                            let tracesEveryProcess = coverage.isComplete
                            let skipsUnreached = coverage.skipsUnreached
                            var sourceIDs = retyped
                            // A parent-only activation cannot settle any verdict. Avoid building extra replay lanes.
                            if coverage.partialTrace {
                                for (id, variant) in variants where !retyped.contains(id) {
                                    sourceIDs.insert(id)
                                    sourceReasons[id] = observations.reached(variant.site) ? "partial-trace-observed" : "partial-trace"
                                }
                            }
                            let sharedItems = pending.filter { variants[$0.id] != nil && !sourceIDs.contains($0.id) }
                            let nonSharedItems = pending.filter { variants[$0.id] == nil || sourceIDs.contains($0.id) }
                            if let warning = coverage.warning { appendWarning(warning) }
                            let sharedCount = sharedItems.count
                            let sharedWorkerCount: Int
                            if !config.audit, let requested = config.workers, requested > 1, sharedCount > 1 {
                                sharedWorkerCount = min(requested, sharedCount)
                            } else {
                                sharedWorkerCount = 1
                            }
                            let sharedPool = sharedWorkerCount > 1 ? try ensureSimulatorPool(workers: sharedWorkerCount) : nil
                            let sharedPerCandidate = controlElapsed > 0 ? controlElapsed : lastBaselineTestSeconds
                            let frozenObservations = observations
                            let frozenVariants = variants
                            let frozenReachedBySite = reachedBySite
                            let frozenActiveTests = activeTests
                            let frozenNormalInventory = normalInventory
                            let frozenXcodeFilterMap = xcodeFilterMap
                            let frozenAliasesByOwner = aliasesByOwner
                            let classifySurvivor: @Sendable (Candidate, Variant, Observations, [String], [String]?) -> Finding = { item, variant, evidence, inventory, reachedTests in
                                // Audits still compare both routes, but partial operands cannot establish a gap.
                                guard tracesEveryProcess else { return Finding(item, .survivor, "replayed", nil) }
                                var status: Verdict = .survivor
                                var replayGapDetail: String?
                                let replayDecision = Observation.evaluate(
                                    candidate: item, siteKey: variant.site, observations: frozenObservations,
                                    assumeStandardIntegerOperators: config.assumeStandardIntegerOperators,
                                    replayFallback: true, probe: variant.probe
                                )
                                if case .inputGap(let gapDetail) = replayDecision {
                                    status = .inputGap
                                    replayGapDetail = gapDetail
                                } else if evidence.diverged(variant.site) ||
                                          (!frozenObservations.results(variant.site).isEmpty && !evidence.results(variant.site).isEmpty &&
                                           frozenObservations.results(variant.site) != evidence.results(variant.site)) {
                                    status = .assertionGap
                                }
                                let detail: String?
                                if status == .assertionGap {
                                    detail = assertionDetail(baseline: frozenObservations.results(variant.site),
                                                             mutated: evidence.results(variant.site),
                                                             diverged: evidence.diverged(variant.site),
                                                             inventory: inventory,
                                                             reachedTests: reachedTests,
                                                             omitAssertionAdvice: item.likelyEquivalent != nil)
                                } else if status == .inputGap {
                                    detail = replayGapDetail ?? "No baseline test exercised the distinguishing input."
                                } else {
                                    detail = nil
                                }
                                return Finding(item, status, "replayed", detail, reachedTests: reachedTests)
                            }
                            let sharedState = SharedReplayState(initialFallback: nonSharedItems)
                            var workerLanes: [Lane] = [shared]
                            var workerBackends: [Backend] = [backend]
                            var workerTraceServers: [TraceServer?] = [traceServer]
                            var workerDirects: [DirectSwiftTests?] = [direct]
                            var extraTraceServers: [TraceServer] = []
                            defer { for server in extraTraceServers { server.stop() } }
                            if sharedWorkerCount > 1 {
                                let baseBackend0: Backend
                                if let xc = config.xcode {
                                    let dest0 = sharedPool?.destinations[0] ?? xc.destination
                                    let xc0 = XcodeConfiguration(container: xc.container, scheme: xc.scheme, destination: dest0)
                                    baseBackend0 = Backend(swift: backend.swift, xcode: xc0, filters: backend.filters, skipFilters: backend.skipFilters,
                                                           buildTimeout: backend.buildTimeout, testTimeout: backend.testTimeout,
                                                           isAdaptiveTimeout: backend.isAdaptiveTimeout, killGrace: backend.killGrace,
                                                           buildJobs: max(1, config.jobs / sharedWorkerCount), swiftBuildSystem: backend.swiftBuildSystem,
                                                           xcrun: backend.xcrun, buildLog: backend.buildLog, heartbeatInterval: backend.heartbeatInterval,
                                                           escalations: escalations, abnormalExitHook: abnormalExitHook, failedTrialHook: failedTrialHook)
                                } else {
                                    baseBackend0 = backend
                                }
                                workerBackends = [baseBackend0]
                                let activeXCUIFiles = Set(xcuiOriginals.keys)
                                for w in 1..<sharedWorkerCount {
                                    if Interruptions.requested { break }
                                    let workerLane = try workspace.makeLane("shared-\(w)")
                                    _ = try Instrumentation.applyDetailed(candidates: sharedCandidatesForWorkers, sources: selection.sources, to: workerLane, plan: plan)
                                    if config.xcode != nil, !activeXCUIFiles.isEmpty {
                                        _ = try XCUIBridge.apply(in: workerLane, compiledFiles: activeXCUIFiles)
                                    }
                                    let workerXcode = config.xcode.map { xc in
                                        let dest = sharedPool?.destinations[w] ?? xc.destination
                                        return XcodeConfiguration(container: xc.container, scheme: xc.scheme, destination: dest)
                                    }
                                    let wb = Backend(swift: backend.swift, xcode: workerXcode, filters: backend.filters, skipFilters: backend.skipFilters,
                                                     buildTimeout: backend.buildTimeout, testTimeout: backend.testTimeout,
                                                     isAdaptiveTimeout: backend.isAdaptiveTimeout, killGrace: backend.killGrace,
                                                     buildJobs: max(1, config.jobs / sharedWorkerCount), swiftBuildSystem: backend.swiftBuildSystem,
                                                     xcrun: backend.xcrun, buildLog: backend.buildLog, heartbeatInterval: backend.heartbeatInterval,
                                                     escalations: escalations, abnormalExitHook: abnormalExitHook, failedTrialHook: failedTrialHook)
                                    stats.builds += 1
                                    let workerBuild = try telemetry.measure("shared-build") {
                                        try wb.build(workerLane, phase: "Building shared test bundle (worker \(w + 1))", telemetry: telemetry)
                                    }
                                    guard workerBuild.success else { continue }
                                    let wDirect: DirectSwiftTests? = config.xcode == nil ? (try? telemetry.measure("direct-validation") {
                                        try DirectSwiftTests.validated(backend: wb, lane: workerLane, expected: normalInventory)
                                    }) : nil
                                    let wts: TraceServer? = config.xcode != nil ? try TraceServer() : nil
                                    if let wts { extraTraceServers.append(wts) }
                                    workerLanes.append(workerLane)
                                    workerBackends.append(wb)
                                    workerTraceServers.append(wts)
                                    workerDirects.append(wDirect)
                                }
                            }
                            let effectiveSharedWorkers = workerLanes.count
                            let sourceEstimate = Telemetry.SourceEstimate(
                                candidates: nonSharedItems.count, perCandidateSeconds: lastBaselineBuildSeconds + lastBaselineTestSeconds,
                                parallelism: min(sourceWorkers, config.jobs))
                            telemetry.beginEvaluation(mode: "shared", candidates: sharedCount, perCandidateSeconds: sharedPerCandidate,
                                                      parallelism: effectiveSharedWorkers, source: sourceEstimate)
                            let sharedQueue = SiblingGroupQueue(items: sharedItems, mode: config.skipSiblings)
                            let immutableWorkerLanes = workerLanes
                            let immutableWorkBackends = workerBackends
                            let immutableWorkTraceServers = workerTraceServers
                            let immutableWorkerDirects = workerDirects
                            DispatchQueue.concurrentPerform(iterations: effectiveSharedWorkers) { worker in
                                defer { telemetry.workerFinished() }
                                let wLane = immutableWorkerLanes[worker]
                                let wBackend = immutableWorkBackends[worker]
                                let wTraceServer = immutableWorkTraceServers[worker]
                                let wDirect = immutableWorkerDirects[worker]
                                func wTraceEnv(for directory: URL, extra: [String: String]) -> [String: String] {
                                    var env = wTraceServer?.beginRun(traceDirectory: directory) ?? ["TMT_SWIFT_RUN_TRACE": directory.path]
                                    for (k, v) in extra { env[k] = v }
                                    return env
                                }
                                @discardableResult
                                func wFinishTrace() -> Bool {
                                    wTraceServer?.endRun() ?? false
                                }
                                while let group = sharedQueue.nextGroup() {
                                    for item in group {
                                        if sharedState.hasError { break }
                                        guard !Interruptions.requested, let variant = frozenVariants[item.id] else {
                                            sharedState.appendFallback(item)
                                            continue
                                        }
                                        let candidateStarted = ContinuousClock.now
                                        if let skipped = siblingTracker.skippedFinding(for: item, aliases: frozenAliasesByOwner[item.id]) {
                                            sharedState.recordSkipped(
                                                item: item, skipped: skipped,
                                                aliases: frozenAliasesByOwner[item.id],
                                                journal: journal, telemetry: telemetry,
                                                config: config, started: candidateStarted
                                            )
                                            continue
                                        }
                                        let finding: Finding?
                                        let siteReachedTests = frozenReachedBySite?[variant.site]
                                        let canonical: CanonicalComparison?
                                        if config.deterministic, tracesEveryProcess, !config.audit, config.assumeStandardIntegerOperators,
                                           item.schema?.staticIntComparison == true,
                                           !frozenObservations.integer(variant.site).isEmpty, !frozenObservations.hasNonInt(variant.site) {
                                            canonical = Observation.canonicalComparison(for: item, siteKey: variant.site)
                                        } else {
                                            canonical = nil
                                        }
                                        let decision = Observation.evaluate(
                                            candidate: item, siteKey: variant.site, observations: frozenObservations,
                                            assumeStandardIntegerOperators: config.assumeStandardIntegerOperators, probe: variant.probe
                                        )
                                        if let canonical, let cached = sharedState.cachedSemantic(canonical) {
                                            finding = Finding(item, cached.finding.status, cached.finding.evidence, cached.finding.detail,
                                                              failedTests: cached.finding.failedTests, reachedTests: siteReachedTests,
                                                              routeReason: cached.finding.routeReason, reusedFrom: cached.ownerID)
                                            sharedState.incrementSemanticReused()
                                        } else if skipsUnreached, config.deterministic || item.isTargeted,
                                                  case .inputGap(let detail) = decision {
                                            finding = Finding(item, .inputGap, "observed", detail, reachedTests: siteReachedTests)
                                        } else if skipsUnreached, !frozenObservations.reached(variant.site) {
                                            let isComparison = item.schema?.resolvedKind == .comparison || item.schema?.resolvedKind == .ordering
                                            let target = isComparison ? "comparison" : "expression"
                                            finding = Finding(item, .unreached, "observed",
                                                              "The control trace recorded no hit for this \(target) (observed only; not replayed). Use --conventional to disable pruning. If child processes may lose the trace settings, verify with --source-only or --audit.",
                                                              reachedTests: [])
                                        } else {
                                            var resolved: Finding? = nil
                                            var threwError: Error? = nil
                                            if !config.audit, let reachedList = siteReachedTests, !reachedList.isEmpty, reachedList.count < frozenActiveTests.count {
                                                do {
                                                    let narrowTrace = try traceDirectory(in: wLane)
                                                    defer { try? FileManager.default.removeItem(at: narrowTrace) }
                                                    let narrowEnv = wTraceEnv(for: narrowTrace, extra: [
                                                        "TMT_SWIFT_RUN_VARIANT": String(variant.selector),
                                                        "TMT_SWIFT_RUN_SITE": variant.site
                                                    ])
                                                    sharedState.incrementReplay(narrowed: true, direct: false)
                                                    var narrowWriteError = false
                                                    let narrowResult = try telemetry.measure("shared-narrow-replay") {
                                                        defer { narrowWriteError = wFinishTrace() }
                                                        return try wBackend.test(wLane, environment: narrowEnv, onlyTests: reachedList,
                                                                                 xcodeFilterMap: frozenXcodeFilterMap)
                                                    }
                                                    let narrowEvidence = Observations(path: narrowTrace)
                                                    let narrowActivated = narrowEvidence.activated(variant.selector)
                                                    if !narrowWriteError,
                                                       let narrowVerdict = Assessment.shared(narrowResult, baseline: reachedList,
                                                                                             activated: narrowActivated, reached: true) {
                                                        if narrowVerdict == .killed {
                                                            resolved = Finding(item, .killed, "replayed", nil,
                                                                               failedTests: narrowResult.failedTests,
                                                                               reachedTests: reachedList)
                                                        } else if narrowVerdict == .timeout {
                                                            let detail = Self.formatTimeoutDetail(
                                                                kind: .test,
                                                                elapsed: narrowResult.elapsedSeconds,
                                                                limit: wBackend.testTimeout,
                                                                isAdaptive: wBackend.isAdaptiveTimeout,
                                                                detail: narrowResult.detail
                                                            )
                                                            if config.timeoutAsKilled {
                                                                resolved = Finding(item, .killed, "replayed", detail,
                                                                                   failedTests: ["timeout"],
                                                                                   reachedTests: reachedList)
                                                            } else {
                                                                resolved = Finding(item, .timeout, "replayed", detail,
                                                                                   reachedTests: reachedList)
                                                            }
                                                        } else if narrowVerdict == .survivor, config.deterministic, tracesEveryProcess {
                                                            resolved = classifySurvivor(item, variant, narrowEvidence,
                                                                                        narrowResult.inventory, reachedList)
                                                        }
                                                    }
                                                } catch {
                                                    if Interruptions.requested {
                                                        sharedState.appendFallback(item)
                                                        continue
                                                    }
                                                    threwError = error
                                                }
                                            }
                                            if let threwError {
                                                sharedState.recordError(threwError)
                                                break
                                            }
                                            if let resolved {
                                                finding = resolved
                                            } else {
                                                do {
                                                    let active = try traceDirectory(in: wLane)
                                                    defer { try? FileManager.default.removeItem(at: active) }
                                                    let environment = wTraceEnv(for: active, extra: [
                                                        "TMT_SWIFT_RUN_VARIANT": String(variant.selector),
                                                        "TMT_SWIFT_RUN_SITE": variant.site
                                                    ])
                                                    sharedState.incrementReplay(narrowed: false, direct: wDirect != nil)
                                                    var replayWriteError = false
                                                    let result: TestResult
                                                    if let wDirect {
                                                        result = try telemetry.measure("shared-replay") {
                                                            defer { replayWriteError = wFinishTrace() }
                                                            return try wDirect.test(environment: environment)
                                                        }
                                                    } else {
                                                        result = try telemetry.measure("shared-replay") {
                                                            defer { replayWriteError = wFinishTrace() }
                                                            return try wBackend.test(wLane, environment: environment)
                                                        }
                                                    }
                                                    let evidence = Observations(path: active)
                                                    let reached = frozenObservations.reached(variant.site)
                                                    let activated = evidence.activated(variant.selector)
                                                    if !replayWriteError,
                                                       let verdict = Assessment.shared(result, baseline: frozenNormalInventory, activated: activated,
                                                                                       reached: reached || !config.deterministic || !tracesEveryProcess) {
                                                        if verdict == .survivor {
                                                            finding = classifySurvivor(item, variant, evidence,
                                                                                       result.inventory, siteReachedTests)
                                                        } else if verdict == .timeout {
                                                            let detail = Self.formatTimeoutDetail(
                                                                kind: .test,
                                                                elapsed: result.elapsedSeconds,
                                                                limit: wBackend.testTimeout,
                                                                isAdaptive: wBackend.isAdaptiveTimeout,
                                                                detail: result.detail
                                                            )
                                                            if config.timeoutAsKilled {
                                                                finding = Finding(item, .killed, "replayed", detail,
                                                                                  failedTests: ["timeout"],
                                                                                  reachedTests: siteReachedTests)
                                                            } else {
                                                                finding = Finding(item, .timeout, "replayed", detail,
                                                                                  reachedTests: siteReachedTests)
                                                            }
                                                        } else {
                                                            let detail: String? = verdict.incomplete ? result.detail : nil
                                                            finding = Finding(item, verdict, "replayed", detail,
                                                                              failedTests: result.failedTests,
                                                                              reachedTests: siteReachedTests)
                                                        }
                                                    } else {
                                                        let reason = result.state == .timedOut ? "shared-replay-timeout" :
                                                            (result.state == .passed || result.state == .failed ? "activation-unconfirmed" : "shared-replay-unconfirmed")
                                                        sharedState.setSourceReason(item.id, reason)
                                                        finding = nil
                                                    }
                                                } catch {
                                                    if Interruptions.requested {
                                                        sharedState.appendFallback(item)
                                                        continue
                                                    }
                                                    sharedState.recordError(error)
                                                    break
                                                }
                                            }
                                        }
                                        if let finding {
                                            siblingTracker.recordIfSurviving(finding)
                                            sharedState.recordCompleted(
                                                item: item, finding: finding, canonical: canonical,
                                                aliases: frozenAliasesByOwner[item.id],
                                                journal: journal, telemetry: telemetry,
                                                config: config, started: candidateStarted
                                            )
                                        } else {
                                            sharedState.appendFallback(item, telemetry: telemetry, started: candidateStarted)
                                        }
                                    }
                                }
                            }
                            if let sharedError = sharedState.firstError { throw sharedError }
                            stats.mutationReplays += sharedState.mutationReplays
                            stats.directReplays += sharedState.directReplays
                            if sharedState.narrowedReplays > 0 {
                                stats.narrowedReplays = (stats.narrowedReplays ?? 0) + sharedState.narrowedReplays
                            }
                            for (id, reason) in sharedState.sourceReasons { sourceReasons[id] = reason }
                            for (id, finding) in sharedState.byID { byID[id] = finding }
                            reusedEdits += sharedState.reusedEdits
                            siblingSkipped += sharedState.siblingSkipped
                            if sharedState.semanticReused > 0 {
                                stats.reusedEdits = (stats.reusedEdits ?? 0) + sharedState.semanticReused
                            }
                            sharedEvidence = sharedState.provisional
                            pending = sharedState.fallback
                        }
                    }
                    if !pending.isEmpty {
                        for path in instrumentedFiles {
                            guard let source = selection.sources[path] else { throw TMTError("Missing source: \(path)") }
                            try FileTimes.write(source.text, to: shared.source(path))
                        }
                        for (path, original) in xcuiOriginals {
                            try FileTimes.write(original, to: shared.source(path))
                        }
                        xcuiOriginals.removeAll()
                    }
                }
            }
            } catch {
                if !Interruptions.requested { throw error }
            }
        } else {
            if pending.isEmpty {
                if selection.candidates.isEmpty {
                    stats.baselineSkippedReason = "no-candidates"
                } else {
                    let hasResumed = stats.resumed > 0
                    let hasSuppressed = byID.values.contains { $0.status == .suppressed }
                    if hasResumed && hasSuppressed {
                        stats.baselineSkippedReason = "checkpoint+suppressed"
                    } else if hasResumed {
                        stats.baselineSkippedReason = "checkpoint"
                    } else if hasSuppressed {
                        stats.baselineSkippedReason = "suppressed"
                    }
                }
            } else if Interruptions.requested {
                stats.baselineSkippedReason = "interrupted"
            }
        }

        if !pending.isEmpty && !Interruptions.requested {
            let workerCount = min(sourceWorkers, pending.count)
            let sourcePool: SimulatorPool?
            if let xcode = config.xcode, workerCount > 1 {
                if let existing = simPool, existing.destinations.count >= workerCount {
                    sourcePool = existing
                } else {
                    cleanupSimulatorPool()
                    telemetry.phase("Preparing \(workerCount) Xcode worker destination(s)")
                    let created = try telemetry.measure("simulator-pool-prepare") {
                        try SimulatorPool.prepare(destination: xcode.destination, workers: workerCount, xcrun: config.xcrun)
                    }
                    simPool = created
                    sourcePool = created
                }
            } else {
                sourcePool = nil
            }
            let sourcePerCandidate = lastBaselineBuildSeconds + lastBaselineTestSeconds
            telemetry.beginEvaluation(mode: "source", candidates: pending.count,
                                      perCandidateSeconds: sourcePerCandidate, parallelism: workerCount, buildJobs: config.jobs)
            var lanes = reusableLane.map { [$0] } ?? []
            for index in lanes.count..<workerCount { lanes.append(try workspace.makeLane("source-\(index)")) }
            let sourceQueue = SiblingGroupQueue(items: pending, mode: config.skipSiblings)
            let output = WorkResults(pending)
            let inventory = normalInventory
            let workers = lanes
            let preliminary = sharedEvidence
            let reasons = sourceReasons
            let ownerAliases = aliasesByOwner
            // Baseline and shared builds are serialized. Only the source lanes build concurrently.
            let jobsPerBuild = max(1, config.jobs / workerCount)
            let buildSlots = DispatchSemaphore(value: max(1, config.jobs / jobsPerBuild))
            let workerBackends: [Backend] = (0..<workerCount).map { w in
                let workerXcode = backend.xcode.map { xc in
                    let dest = sourcePool?.destinations[w] ?? xc.destination
                    return XcodeConfiguration(container: xc.container, scheme: xc.scheme, destination: dest)
                }
                return Backend(swift: backend.swift, xcode: workerXcode, filters: backend.filters, skipFilters: backend.skipFilters,
                               buildTimeout: backend.buildTimeout, testTimeout: backend.testTimeout,
                               isAdaptiveTimeout: backend.isAdaptiveTimeout,
                               killGrace: backend.killGrace,
                               buildJobs: jobsPerBuild, swiftBuildSystem: backend.swiftBuildSystem,
                               xcrun: backend.xcrun, buildLog: backend.buildLog, heartbeatInterval: backend.heartbeatInterval,
                               escalations: escalations, abnormalExitHook: abnormalExitHook, failedTrialHook: failedTrialHook)
            }
            DispatchQueue.concurrentPerform(iterations: workers.count) { worker in
                defer { telemetry.workerFinished() }
                let oracleBackend = workerBackends[worker]
                while let group = sourceQueue.nextGroup() {
                    var restoreFailed = false
                    for item in group {
                        if Interruptions.requested {
                            output.append(Finding(item, .error, "interrupted", "Interrupted before evaluation"), ran: false)
                            continue
                        }
                        let candidateStarted = ContinuousClock.now
                        if let skipped = siblingTracker.skippedFinding(for: item, aliases: ownerAliases[item.id]) {
                            output.append(skipped, ran: false, siblingSkipped: true)
                            do {
                                try journal?.record(skipped)
                                telemetry.complete(progressFinding(skipped, config: config), since: candidateStarted)
                                if let ownedAliases = ownerAliases[item.id] {
                                    for alias in ownedAliases {
                                        let replay = Finding(alias, skipped.status, skipped.evidence, skipped.detail,
                                                             reusedFrom: item.id)
                                        output.appendAlias(replay)
                                        try journal?.record(replay)
                                        telemetry.complete(progressFinding(replay, config: config), isAlias: true)
                                    }
                                }
                            } catch {
                                output.recordError(String(describing: error))
                                restoreFailed = true
                                break
                            }
                            continue
                        }
                        guard let source = selection.sources[item.file] else {
                            output.append(Finding(item, .error, "source-replay", "Source snapshot missing"), ran: false)
                            continue
                        }
                        let (result, built) = sourceEdit(item, source: source, backend: oracleBackend, buildSlots: buildSlots,
                                                lane: workers[worker], inventory: inventory,
                                                timeoutAsKilled: config.timeoutAsKilled, telemetry: telemetry)
                        let finding: Finding
                        if config.audit && result.evidence != "interrupted" {
                            finding = reconcile(result, shared: preliminary[item.id])
                        } else {
                            finding = result
                        }
                        let route = built ? reasons[item.id] : nil
                        let detail = route == "partial-trace" && finding.status == .survivor
                            ? "The control run did not observe this site. The source edit passed, but the tests may never have reached it."
                            : finding.detail
                        let final = Finding(item, finding.status, finding.evidence, detail,
                                            failedTests: finding.failedTests, reachedTests: finding.reachedTests,
                                            routeReason: route)
                        siblingTracker.recordIfSurviving(final)
                        output.append(final, ran: built)
                        do {
                            try journal?.record(final)
                            if !isUnevaluated(final) {
                                telemetry.complete(progressFinding(final, config: config), since: candidateStarted)
                            }
                            if let ownedAliases = ownerAliases[item.id] {
                                for alias in ownedAliases {
                                    let replay = Finding(alias, final.status, final.evidence, final.detail,
                                                         failedTests: final.failedTests, reachedTests: final.reachedTests,
                                                         routeReason: final.routeReason, reusedFrom: item.id)
                                    output.appendAlias(replay)
                                    try journal?.record(replay)
                                    if !isUnevaluated(replay) {
                                        telemetry.complete(progressFinding(replay, config: config), isAlias: true)
                                    }
                                }
                            }
                        } catch {
                            output.recordError(String(describing: error))
                            restoreFailed = true
                            break
                        }
                        if finding.status == .error && finding.evidence == "restore-failed" {
                            restoreFailed = true
                            break
                        }
                    }
                    if restoreFailed { break }
                }
            }
            stats.sourceRuns += output.runs
            stats.builds += output.runs
            siblingSkipped += output.siblingSkippedCount
            if let journalError = output.journalError { throw TMTError("Checkpoint write failed: \(journalError)") }
            let routes = Dictionary(grouping: output.findings.compactMap(\.routeReason), by: { $0 }).mapValues(\.count)
            stats.sourceRoutes = routes.isEmpty ? nil : routes
            let missing = routes["partial-trace", default: 0]
            let observed = routes["partial-trace-observed", default: 0]
            if missing + observed > 0 {
                appendWarning("The trace may miss child processes or environment changes. Evaluated \(missing + observed) edit(s) from source (\(missing) unobserved, \(observed) observed). Use --deterministic only if all processes inherit TMT_SWIFT_RUN_* and execution is deterministic.")
            }
            let ineligible = Dictionary(grouping: output.findings.compactMap { finding -> String? in
                guard finding.routeReason == "no-shared-schema" else { return nil }
                return finding.candidate.schemaIneligibleReason ?? "unknown"
            }, by: { $0 }).mapValues(\.count)
            stats.schemaIneligibleReasons = ineligible.isEmpty ? nil : ineligible
            for finding in output.findings { byID[finding.candidate.id] = finding }
            for aliasFinding in output.aliasFindings {
                byID[aliasFinding.candidate.id] = aliasFinding
                reusedEdits += 1
            }
        } else if !pending.isEmpty && Interruptions.requested {
            for item in pending {
                byID[item.id] = Finding(item, .error, "interrupted", "Interrupted before evaluation")
            }
        }
        if siblingSkipped > 0 { stats.siblingSkipped = siblingSkipped }
        for (candidate, owner) in aliases where byID[candidate.id] == nil {
            guard let result = byID[owner] else { continue }
            let replay = Finding(candidate, result.status, result.evidence, result.detail, failedTests: result.failedTests,
                                 reachedTests: result.reachedTests, routeReason: result.routeReason, reusedFrom: owner)
            byID[candidate.id] = replay
            if !Interruptions.requested { try journal?.record(replay) }
            reusedEdits += 1
        }
        if reusedEdits > 0 { stats.reusedEdits = (stats.reusedEdits ?? 0) + reusedEdits }
        if Interruptions.requested {
            let sigLabel = Interruptions.signalName ?? "interrupt signal"
            telemetry.phase("Received \(sigLabel), flushing partial results")
        }
        let finalized = Self.finalizeFindings(
            candidates: selection.candidates,
            byID: byID,
            config: config,
            interrupted: Interruptions.requested,
            telemetry: telemetry
        )
        for warning in finalized.auditWarnings {
            appendWarning(warning)
        }
        if Interruptions.requested {
            stats.interrupted = true
            let total = selection.candidates.count
            telemetry.phase("Interrupted: \(total - finalized.unevaluatedCount)/\(total) candidates evaluated, \(finalized.unevaluatedCount) unevaluated")
        }
        if finalized.unevaluatedCount > 0 { stats.unevaluated = finalized.unevaluatedCount }
        syncProcessStats()
        stats.timing = telemetry.snapshot()
        let elapsed = started.duration(to: .now).components
        return Report(findings: finalized.findings, stats: stats,
                      elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18,
                      minScore: config.minScore, ignoreLikelyEquivalent: config.ignoreLikelyEquivalent,
                      failOnGaps: config.failOnGaps, failOnUnreached: config.failOnUnreached,
                      capabilities: Self.capabilities(for: config))
    }

    static func capabilities(for config: Configuration) -> ReportCapabilities {
        let reachability: String
        if config.sourceOnly {
            reachability = "none"
        } else if config.perTestReachability {
            reachability = "per-test"
        } else if config.deterministic || config.probePruning {
            reachability = "site"
        } else {
            reachability = "none"
        }
        return ReportCapabilities(
            toolVersion: TMTVersion.current,
            runner: config.xcode != nil ? "xcode" : "swiftpm",
            profile: (config.full || config.sourceOnly || config.replayIDs != nil) ? "full" : "default",
            sharedSchema: !config.sourceOnly,
            operandRecording: !config.sourceOnly,
            thresholdSynthesis: !config.sourceOnly && config.assumeStandardIntegerOperators,
            reachability: reachability,
            audit: config.audit,
            auditIgnores: config.auditIgnores,
            timeoutAsKilled: config.timeoutAsKilled
        )
    }

    private struct FinalizedFindings {
        let findings: [Finding]
        let unevaluatedCount: Int
        let auditWarnings: [String]
    }

    /// Placeholder findings for candidates that never got a verdict. Progress must not count them as completed.
    private static func isUnevaluated(_ finding: Finding) -> Bool {
        finding.status == .error && ["interrupted", "campaign", "checkpoint-report"].contains(finding.evidence)
    }

    private static func finalizeFindings(candidates: [Candidate],
                                         byID: [String: Finding],
                                         config: Configuration,
                                         interrupted: Bool,
                                         telemetry: Telemetry) -> FinalizedFindings {
        var unevaluatedCount = 0
        struct DirectiveSite: Hashable {
            let file: String
            let line: Int
        }
        var auditedKillableByDirective: [DirectiveSite: [(candidate: Candidate, status: Verdict)]] = [:]
        var baselineWarnings: [String] = []
        var seenBaselineWarnings: Set<String> = []
        let findings = candidates.map { item in
            let raw: Finding
            if let existing = byID[item.id] {
                raw = existing
            } else if interrupted {
                raw = Finding(item, .error, "interrupted", "Interrupted before evaluation")
            } else {
                raw = Finding(item, .error, "campaign", "Candidate was not evaluated")
            }
            let unevaluated = isUnevaluated(raw)
            if unevaluated { unevaluatedCount += 1 }
            if config.auditIgnores, let reason = item.suppression {
                if raw.lacksVerdict {
                    let (finding, warning) = applyBaselineWithWarning(raw, config: config)
                    if let warning, seenBaselineWarnings.insert(warning).inserted {
                        baselineWarnings.append(warning)
                    }
                    if !unevaluated { telemetry.complete(finding, countedForETA: false) }
                    return finding
                }
                if raw.status.distinguishing {
                    let site = DirectiveSite(file: item.file, line: item.suppressionLine ?? item.line)
                    auditedKillableByDirective[site, default: []].append((item, raw.status))
                }
                let suppressed = Finding(item, .suppressed, "directive", reason,
                                         failedTests: raw.failedTests, reachedTests: raw.reachedTests,
                                         routeReason: raw.routeReason, reusedFrom: raw.reusedFrom)
                telemetry.complete(suppressed, countedForETA: false)
                return suppressed
            }
            let (finding, warning) = applyBaselineWithWarning(raw, config: config)
            if let warning, seenBaselineWarnings.insert(warning).inserted {
                baselineWarnings.append(warning)
            }
            if !unevaluated { telemetry.complete(finding, countedForETA: false) }
            return finding
        }
        var auditWarnings: [String] = baselineWarnings
        if config.auditIgnores, !auditedKillableByDirective.isEmpty {
            let sortedSites = auditedKillableByDirective.keys.sorted { ($0.file, $0.line) < ($1.file, $1.line) }
            for site in sortedSites {
                guard let matched = auditedKillableByDirective[site], !matched.isEmpty else { continue }
                let allKilled = matched.allSatisfy { $0.status == .killed }
                let allNonViable = matched.allSatisfy { $0.status == .nonViable }
                let label = allKilled ? "killed" : (allNonViable ? "non-viable" : "distinguished")
                let sample = matched.prefix(3).map { "\($0.candidate.rule) \($0.candidate.before) -> \($0.candidate.after)" }.joined(separator: ", ")
                let more = matched.count > 3 ? ", +\(matched.count - 3) more" : ""
                auditWarnings.append("tmt:ignore at \(site.file):\(site.line) also matched \(matched.count) \(label) mutation(s) (\(sample)\(more)); consider narrowing with [rule@col:after].")
            }
        }
        return FinalizedFindings(findings: findings, unevaluatedCount: unevaluatedCount, auditWarnings: auditWarnings)
    }

    static func describeControlMismatch(prefix: String, run: TestResult, expectedInventory: [String], writeError: Bool,
                                        elapsedSeconds: Double? = nil, timeoutSeconds: Double? = nil,
                                        isAdaptiveTimeout: Bool = false) -> String {
        if writeError {
            return "\(prefix) encountered a trace write error"
        }
        if run.state == .timedOut {
            var timingParts: [String] = []
            if let elapsedSeconds {
                timingParts.append("after \(formatElapsedSeconds(elapsedSeconds))")
            }
            if let timeoutSeconds {
                let limitLabel = isAdaptiveTimeout ? "adaptive limit" : "limit"
                timingParts.append("\(limitLabel) \(formatLimitSeconds(timeoutSeconds))")
            }
            let timing = timingParts.isEmpty ? "" : " " + timingParts.joined(separator: ", ")
            var extra = ""
            if !run.detail.isEmpty {
                let firstLine = run.detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? run.detail
                extra = ": \(String(Reporting.safe(firstLine).prefix(160)))"
            }
            return "\(prefix) timed out\(timing) (pass --timeout <SECONDS> to increase)\(extra)"
        }
        if run.state != .passed {
            var details: [String] = ["state=\(run.state)"]
            if !run.failedTests.isEmpty {
                let sample = run.failedTests.prefix(5).map { Reporting.safe($0) }.joined(separator: ", ")
                let more = run.failedTests.count > 5 ? " (+\(run.failedTests.count - 5) more)" : ""
                details.append("failed tests: \(sample)\(more)")
            } else if !run.detail.isEmpty {
                let firstLine = run.detail.split(whereSeparator: \.isNewline).first.map(String.init) ?? run.detail
                details.append(String(Reporting.safe(firstLine).prefix(160)))
            }
            return "\(prefix) did not pass (\(details.joined(separator: "; ")))"
        }
        let expectedSet = Set(expectedInventory)
        let actualSet = Set(run.inventory)
        let missing = expectedSet.subtracting(actualSet).sorted()
        let extra = actualSet.subtracting(expectedSet).sorted()
        var diffs: [String] = ["expected \(expectedInventory.count), got \(run.inventory.count)"]
        if !missing.isEmpty {
            let sample = missing.prefix(3).map { Reporting.safe($0) }.joined(separator: ", ")
            let more = missing.count > 3 ? " (+\(missing.count - 3) more)" : ""
            diffs.append("missing: \(sample)\(more)")
        }
        if !extra.isEmpty {
            let sample = extra.prefix(3).map { Reporting.safe($0) }.joined(separator: ", ")
            let more = extra.count > 3 ? " (+\(extra.count - 3) more)" : ""
            diffs.append("extra: \(sample)\(more)")
        }
        if !missing.isEmpty && !extra.isEmpty,
           let detected = Self.detectRunSpecificTestNamePattern(missing: Array(missing.prefix(3)), extra: Array(extra.prefix(3)))
               ?? Self.detectRunSpecificTestNamePattern(missing: missing, extra: extra) {
            let kindsText = detected.kinds.joined(separator: "/")
            let safeExample = Self.abbreviateMaskedExample(Reporting.safe(detected.example), limit: 160)
            diffs.append("test names appear to contain run-specific values (\(kindsText)); use deterministic test display names (e.g. \(safeExample))")
        }
        return "\(prefix) inventory mismatch (\(diffs.joined(separator: "; ")))"
    }

    private static func abbreviateMaskedExample(_ safeText: String, limit: Int) -> String {
        guard safeText.count > limit else { return safeText }
        let placeholders = ["<UUID>", "<TIMESTAMP>", "<HEX>", "<NUM>"]
        let allRanges: [Range<Int>] = placeholders.flatMap { token -> [Range<Int>] in
            var ranges: [Range<Int>] = []
            var searchStart = safeText.startIndex
            while let r = safeText.range(of: token, range: searchStart..<safeText.endIndex) {
                let lo = safeText.distance(from: safeText.startIndex, to: r.lowerBound)
                let hi = safeText.distance(from: safeText.startIndex, to: r.upperBound)
                ranges.append(lo..<hi)
                searchStart = r.upperBound
            }
            return ranges
        }.sorted { $0.lowerBound < $1.lowerBound }

        func snapEndOutOfPlaceholder(_ endOffset: Int, minStart: Int) -> Int {
            var end = endOffset
            for range in allRanges where range.lowerBound < end && end < range.upperBound {
                if range.lowerBound > minStart {
                    end = range.lowerBound
                }
            }
            return end
        }

        func snapStartOutOfPlaceholder(_ startOffset: Int, maxEnd: Int) -> Int {
            var start = startOffset
            for range in allRanges where range.lowerBound < start && start < range.upperBound {
                if range.upperBound < maxEnd {
                    start = range.upperBound
                }
            }
            return start
        }

        let prefixBudget = max(1, limit - 3)
        let prefixEnd = snapEndOutOfPlaceholder(prefixBudget, minStart: 0)
        if allRanges.contains(where: { $0.upperBound <= prefixEnd }) {
            let endIdx = safeText.index(safeText.startIndex, offsetBy: prefixEnd)
            return String(safeText[..<endIdx]) + "..."
        }
        guard let first = allRanges.first else {
            let endIdx = safeText.index(safeText.startIndex, offsetBy: prefixBudget)
            return String(safeText[..<endIdx]) + "..."
        }
        let bodyBudget = max(20, limit - 6)
        var endOffset = min(safeText.count, max(first.upperBound + 16, bodyBudget))
        var startOffset = max(0, min(first.lowerBound, endOffset - bodyBudget))
        startOffset = snapStartOutOfPlaceholder(startOffset, maxEnd: first.lowerBound)
        let trailingReserve = endOffset < safeText.count ? 3 : 0
        let leadingReserve = startOffset > 0 ? 3 : 0
        let maxSlice = max(1, limit - leadingReserve - trailingReserve)
        if endOffset - startOffset > maxSlice {
            endOffset = startOffset + maxSlice
        }
        endOffset = snapEndOutOfPlaceholder(endOffset, minStart: first.upperBound)
        let startIdx = safeText.index(safeText.startIndex, offsetBy: startOffset)
        let endIdx = safeText.index(safeText.startIndex, offsetBy: endOffset)
        let leading = startOffset > 0 ? "..." : ""
        let trailing = endOffset < safeText.count ? "..." : ""
        return leading + String(safeText[startIdx..<endIdx]) + trailing
    }

    private static let runSpecificTokenPatterns: [(regex: NSRegularExpression, placeholder: String, label: String)] = {
        let specs: [(String, String, String)] = [
            (#"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}"#, "<UUID>", "UUID"),
            (#"\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?"#, "<TIMESTAMP>", "timestamp"),
            (#"(?<![A-Za-z0-9_])(?:0x[0-9a-fA-F]{4,}|[0-9a-fA-F]{16,}|(?=[0-9a-fA-F]*[0-9])(?=[0-9a-fA-F]*[a-fA-F])[0-9a-fA-F]{8,})(?![A-Za-z0-9_])"#, "<HEX>", "hex"),
            (#"(?<!\d)\d{4,}(?!\d)"#, "<NUM>", "numeric ID")
        ]
        return specs.compactMap { pattern, placeholder, label in
            (try? NSRegularExpression(pattern: pattern)).map { ($0, placeholder, label) }
        }
    }()

    private static func normalizeRunSpecificTokens(_ name: String) -> (normalized: String, kinds: [String]) {
        var current = Reporting.safe(name)
        var kinds: [String] = []
        for (regex, placeholder, label) in runSpecificTokenPatterns {
            let range = NSRange(current.startIndex..., in: current)
            let matches = regex.numberOfMatches(in: current, range: range)
            if matches > 0 {
                kinds.append(label)
                current = regex.stringByReplacingMatches(in: current, range: range, withTemplate: placeholder)
            }
        }
        return (current, kinds)
    }

    private static func detectRunSpecificTestNamePattern(missing: [String], extra: [String]) -> (kinds: [String], example: String)? {
        var normalizedMissing: [String: [String]] = [:]
        for name in missing {
            let res = normalizeRunSpecificTokens(name)
            if !res.kinds.isEmpty, normalizedMissing[res.normalized] == nil {
                normalizedMissing[res.normalized] = res.kinds
            }
        }
        guard !normalizedMissing.isEmpty else { return nil }
        for name in extra {
            let res = normalizeRunSpecificTokens(name)
            if !res.kinds.isEmpty, let missingKinds = normalizedMissing[res.normalized] {
                var mergedKinds = missingKinds
                for kind in res.kinds where !mergedKinds.contains(kind) {
                    mergedKinds.append(kind)
                }
                return (mergedKinds, res.normalized)
            }
        }
        return nil
    }

    private static func assertionDetail(baseline: Set<Bool>, mutated: Set<Bool>, diverged: Bool,
                                        inventory: [String], reachedTests: [String]? = nil,
                                        omitAssertionAdvice: Bool = false) -> String {
        let targets = (reachedTests?.isEmpty == false ? reachedTests! : inventory)
        let scope: String
        if omitAssertionAdvice {
            scope = ""
        } else if targets.count == 1 {
            scope = " In \(targets[0]), assert the affected output."
        } else if let reachedTests, !reachedTests.isEmpty, reachedTests.count <= 3 {
            scope = " In \(reachedTests.joined(separator: ", ")), assert the affected output."
        } else {
            scope = " Assert the affected output in the selected suite."
        }
        if baseline.count == 1, mutated.count == 1, let original = baseline.first, let replacement = mutated.first, original != replacement {
            return "The instrumented comparison observed only \(original) on the baseline and only \(replacement) after mutation." + scope
        }
        if diverged {
            return "The mutated comparison diverged from the original result during execution while all tests still passed." + scope
        }
        return "The set of observed comparison results changed." + scope
    }

    fileprivate static func progressFinding(_ finding: Finding, config: Configuration) -> Finding {
        if config.auditIgnores, let reason = finding.candidate.suppression, !finding.lacksVerdict {
            return Finding(finding.candidate, .suppressed, "directive", reason,
                           failedTests: finding.failedTests, reachedTests: finding.reachedTests,
                           routeReason: finding.routeReason, reusedFrom: finding.reusedFrom)
        }
        return applyBaseline(finding, config: config)
    }

    private static func applyBaseline(_ finding: Finding, config: Configuration) -> Finding {
        applyBaselineWithWarning(finding, config: config).finding
    }

    static func baselineMetadataMismatch(candidate: Candidate, entry: BaselineEntry) -> String? {
        guard let fields = entry.metadataFields, !fields.isEmpty else { return nil }
        if fields.contains("file"), entry.file != candidate.file {
            return "file mismatch (baseline: \(entry.file), finding: \(candidate.file))"
        }
        if fields.contains("rule"), !candidate.belongs(toRule: entry.rule) {
            return "rule mismatch (baseline: \(entry.rule), finding: \(candidate.rule))"
        }
        if fields.contains("before"), entry.before != candidate.before {
            return "before mismatch (baseline: \(entry.before), finding: \(candidate.before))"
        }
        if fields.contains("after"), entry.after != candidate.after {
            return "after mismatch (baseline: \(entry.after), finding: \(candidate.after))"
        }
        if fields.contains("comparison"), let rawEntryComparison = entry.comparison {
            let expectedComparison = Reporting.normalizeComparisonExpression(rawEntryComparison)
            if !expectedComparison.isEmpty {
                let actualComparison = candidate.expression.map(Reporting.normalizeComparisonExpression) ?? ""
                if actualComparison != expectedComparison {
                    let shownActual = actualComparison.isEmpty ? "<none>" : actualComparison
                    return "comparison mismatch (baseline: \(expectedComparison), finding: \(shownActual))"
                }
            }
        }
        return nil
    }

    static func legacyBaselineMigrationError(candidate: Candidate, entry: BaselineEntry) -> String? {
        // A renamed rule kept its edits, and the old ID was as precise as the new one.
        if candidate.formerRule != nil { return baselineMetadataMismatch(candidate: candidate, entry: entry) }
        guard let fields = entry.metadataFields, fields.contains("comparison"),
              let rawComparison = entry.comparison,
              !Reporting.normalizeComparisonExpression(rawComparison).isEmpty else {
            return "missing non-empty comparison metadata required for legacy multiline migration"
        }
        return baselineMetadataMismatch(candidate: candidate, entry: entry)
    }

    static func applyBaselineWithWarning(_ finding: Finding, config: Configuration) -> (finding: Finding, warning: String?) {
        guard finding.status.undetected else { return (finding, nil) }
        let id = finding.candidate.id
        if let entry = config.baselineEntries[id] {
            if let mismatch = baselineMetadataMismatch(candidate: finding.candidate, entry: entry) {
                let warning = "Baseline entry \(id) at \(finding.candidate.file):\(finding.candidate.line) did not match finding metadata (\(mismatch)); finding was not suppressed."
                return (finding, warning)
            }
            let rawReason = config.baselineReasons[id] ?? entry.reason
            let reason = rawReason.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = reason.isEmpty ? finding.status.rawValue : "\(finding.status.rawValue): \(reason)"
            let suppressed = Finding(finding.candidate, .suppressed, "baseline", detail,
                                     reachedTests: finding.reachedTests, routeReason: finding.routeReason, reusedFrom: finding.reusedFrom)
            return (suppressed, nil)
        }
        if config.baselineIDs.contains(id) || config.baselineReasons[id] != nil {
            let rawReason = config.baselineReasons[id] ?? ""
            let reason = rawReason.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = reason.isEmpty ? finding.status.rawValue : "\(finding.status.rawValue): \(reason)"
            let suppressed = Finding(finding.candidate, .suppressed, "baseline", detail,
                                     reachedTests: finding.reachedTests, routeReason: finding.routeReason, reusedFrom: finding.reusedFrom)
            return (suppressed, nil)
        }
        // Safe legacy migration for multiline comparisons: require non-empty `comparison`
        // metadata and full metadata agreement before migrating a pre-v0.9.3 ID.
        if let legacyID = finding.candidate.legacyID,
           let legacyEntry = config.baselineEntries[legacyID] {
            if let error = legacyBaselineMigrationError(candidate: finding.candidate, entry: legacyEntry) {
                if legacyEntry.metadataFields != nil {
                    let warning = "Legacy baseline entry \(legacyID) at \(finding.candidate.file):\(finding.candidate.line) could not be migrated (\(error)); finding was not suppressed."
                    return (finding, warning)
                }
                return (finding, nil)
            }
            let rawReason = config.baselineReasons[legacyID] ?? legacyEntry.reason
            let reason = rawReason.trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = reason.isEmpty ? finding.status.rawValue : "\(finding.status.rawValue): \(reason)"
            let suppressed = Finding(finding.candidate, .suppressed, "baseline", detail,
                                     reachedTests: finding.reachedTests, routeReason: finding.routeReason, reusedFrom: finding.reusedFrom)
            return (suppressed, nil)
        }
        return (finding, nil)
    }

    /// Every round settles at least one edit or changes the form of a site. A build of its own for each edit would cost more.
    static let repairLimit = 20

    private static func reconcile(_ source: Finding, shared: Finding?) -> Finding {
        guard let shared else { return source }
        if shared.status == .timeout, source.status == .timeout, source.evidence == "source-replay" {
            return Finding(shared.candidate, .timeout, shared.evidence + "+source-audit",
                           shared.detail ?? source.detail, failedTests: shared.failedTests,
                           reachedTests: shared.reachedTests)
        }
        if source.status.incomplete || shared.status.incomplete || source.status == .nonViable ||
            shared.status.distinguishing != source.status.distinguishing {
            return Finding(source.candidate, .auditDisagreement, "audit",
                           "Shared result \(shared.status.rawValue), source result \(source.status.rawValue)",
                           reachedTests: shared.reachedTests)
        }
        if shared.status == .killed, source.status == .killed, shared.failedTests != source.failedTests {
            return Finding(source.candidate, .auditDisagreement, "audit",
                           "Shared failed tests \(shared.failedTests.joined(separator: ", ")), source failed tests \(source.failedTests.joined(separator: ", "))",
                           reachedTests: shared.reachedTests)
        }
        return Finding(shared.candidate, shared.status, shared.evidence + "+source-audit",
                       shared.detail, failedTests: shared.failedTests, reachedTests: shared.reachedTests)
    }

    private static func traceDirectory(in lane: Lane) throws -> URL {
        let url = lane.root.appendingPathComponent("trace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private static func sourceEdit(_ item: Candidate, source: SourceFile, backend: Backend, buildSlots: DispatchSemaphore, lane: Lane,
                                   inventory: [String], timeoutAsKilled: Bool, telemetry: Telemetry) -> (finding: Finding, built: Bool) {
        let file = lane.source(item.file)
        var built = false
        let result: Finding
        do {
            let current = try String(contentsOf: file, encoding: .utf8)
            guard current == source.text else { throw TMTError("Source checkout changed between mutants") }
            let mutated = try item.applying(to: source.text)
            try FileTimes.write(mutated, to: file)
            let build: CommandResult
            let buildStart: ContinuousClock.Instant
            do {
                buildSlots.wait()
                defer { buildSlots.signal() }
                guard !Interruptions.requested else { throw CancellationError() }
                buildStart = .now
                built = true
                build = try telemetry.measure("source-build") {
                    try backend.build(lane, phase: "Building source mutant \(item.file):\(item.line)", telemetry: telemetry)
                }
            }
            let buildDuration = buildStart.duration(to: .now).components
            let buildElapsed = Double(buildDuration.seconds) + Double(buildDuration.attoseconds) / 1e18
            if !build.success {
                let buildVerdict = BuildClassifier.verdict(build, file: item.file, projectRoot: lane.project)
                let buildDetail = buildVerdict == .timeout
                    ? Self.formatTimeoutDetail(kind: .build, elapsed: buildElapsed, limit: backend.buildTimeout, isAdaptive: false, detail: build.brief)
                    : build.brief
                result = Finding(item, buildVerdict, "source-build", buildDetail)
            } else {
                let suite = try telemetry.measure(backend.xcode == nil ? "source-test" : "source-xcode") {
                    try backend.test(lane, editedFile: item.file)
                }
                let verdict = Assessment.source(suite, baseline: inventory)
                if verdict == .timeout {
                    let detail = Self.formatTimeoutDetail(
                        kind: .test,
                        elapsed: suite.elapsedSeconds,
                        limit: backend.testTimeout,
                        isAdaptive: backend.isAdaptiveTimeout,
                        detail: suite.detail
                    )
                    if timeoutAsKilled {
                        result = Finding(item, .killed, "source-replay", detail, failedTests: ["timeout"])
                    } else {
                        result = Finding(item, .timeout, "source-replay", detail, failedTests: suite.failedTests)
                    }
                } else {
                    let detail: String? = verdict.incomplete ? suite.detail : nil
                    result = Finding(item, verdict, "source-replay", detail,
                                     failedTests: suite.failedTests)
                }
            }
        } catch {
            if Interruptions.requested {
                result = Finding(item, .error, "interrupted", "Interrupted before evaluation")
            } else {
                result = Finding(item, .error, "source-replay", String(describing: error))
            }
        }
        do { try FileTimes.write(source.text, to: file) }
        catch { return (Finding(item, .error, "restore-failed", String(describing: error)), built) }
        return (result, built)
    }
}

private struct ReplayEdit: Hashable {
    let file: String
    let range: Range<Int>
    let before: Data
    let after: Data
    let distinguishingBuckets: Set<String>?

    init(_ candidate: Candidate, usesSchema: Bool, observesIntegers: Bool) {
        file = candidate.file
        range = candidate.start..<candidate.end
        before = Data(candidate.before.utf8)
        after = Data(candidate.after.utf8)
        distinguishingBuckets = usesSchema && observesIntegers ? Observation.distinguishingBuckets(for: candidate) : nil
    }
}

private final class WorkResults: @unchecked Sendable {
    private let lock = NSLock()
    private let items: [Candidate]
    private var index = 0
    private(set) var findings: [Finding] = []
    private(set) var aliasFindings: [Finding] = []
    private(set) var runs = 0
    private(set) var siblingSkippedCount = 0
    private(set) var journalError: String?

    init(_ items: [Candidate]) { self.items = items }

    func next() -> Candidate? {
        lock.lock()
        defer { lock.unlock() }
        guard index < items.count else { return nil }
        defer { index += 1 }
        return items[index]
    }

    func recordError(_ description: String) {
        lock.lock()
        defer { lock.unlock() }
        if journalError == nil { journalError = description }
    }

    func append(_ finding: Finding, ran: Bool, siblingSkipped: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        findings.append(finding)
        if ran { runs += 1 }
        if siblingSkipped { siblingSkippedCount += 1 }
    }

    func appendAlias(_ finding: Finding) {
        lock.lock()
        defer { lock.unlock() }
        aliasFindings.append(finding)
    }
}

private struct SiblingKey: Hashable, Sendable {
    let file: String
    let start: Int
    let end: Int
    let rule: String

    static func make(for candidate: Candidate, mode: SiblingSkipMode) -> SiblingKey? {
        switch mode {
        case .off:
            return nil
        case .expression:
            return SiblingKey(file: candidate.file, start: candidate.start, end: candidate.end, rule: candidate.rule)
        case .statement:
            let s = candidate.statementStart ?? candidate.start
            let e = candidate.statementEnd ?? candidate.end
            return SiblingKey(file: candidate.file, start: s, end: e, rule: candidate.rule)
        }
    }
}

private final class SiblingTracker: @unchecked Sendable {
    private let mode: SiblingSkipMode
    private let config: Configuration
    private let lock = NSLock()
    private var survivors: [SiblingKey: (id: String, reason: String)] = [:]

    init(mode: SiblingSkipMode, config: Configuration) {
        self.mode = mode
        self.config = config
    }

    func owner(for finding: Finding) -> (key: SiblingKey, reason: String)? {
        let item = finding.candidate
        guard mode != .off, finding.status.gap, finding.reusedFrom == nil, item.suppression == nil,
              !config.ignoreLikelyEquivalent || item.likelyEquivalent == nil,
              Campaign.progressFinding(finding, config: config).status.gap,
              let key = SiblingKey.make(for: item, mode: mode) else { return nil }
        return (key, "Skipped because sibling candidate \(item.id) survived (\(finding.status.rawValue))")
    }

    func recordIfSurviving(_ finding: Finding) {
        guard let owner = owner(for: finding) else { return }
        lock.lock()
        if survivors[owner.key] == nil {
            survivors[owner.key] = (finding.candidate.id, owner.reason)
        }
        lock.unlock()
    }

    func skippedFinding(for item: Candidate, aliases: [Candidate]?) -> Finding? {
        guard mode != .off else { return nil }
        if config.auditIgnores, item.suppression != nil || aliases?.contains(where: { $0.suppression != nil }) == true {
            return nil
        }
        guard let key = SiblingKey.make(for: item, mode: mode) else { return nil }
        lock.lock()
        let owner = survivors[key]
        lock.unlock()
        guard let owner, owner.id != item.id else { return nil }
        return Finding(item, .suppressed, "sibling-survivor", owner.reason)
    }
}

private final class SiblingGroupQueue: @unchecked Sendable {
    private let lock = NSLock()
    private let groups: [[Candidate]]
    private var index = 0

    init(items: [Candidate], mode: SiblingSkipMode) {
        if mode == .off {
            self.groups = items.map { [$0] }
        } else {
            var order: [SiblingKey] = []
            var grouped: [SiblingKey: [Candidate]] = [:]
            var ungrouped: [[Candidate]] = []
            for item in items {
                if let key = SiblingKey.make(for: item, mode: mode) {
                    if grouped[key] == nil { order.append(key) }
                    grouped[key, default: []].append(item)
                } else {
                    ungrouped.append([item])
                }
            }
            self.groups = order.compactMap { grouped[$0] } + ungrouped
        }
    }

    func nextGroup() -> [Candidate]? {
        lock.lock()
        defer { lock.unlock() }
        guard index < groups.count else { return nil }
        defer { index += 1 }
        return groups[index]
    }
}

private final class SharedReplayState: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var fallback: [Candidate]
    private(set) var byID: [String: Finding] = [:]
    private(set) var provisional: [String: Finding] = [:]
    private(set) var sourceReasons: [String: String] = [:]
    private var semanticCache: [CanonicalComparison: (ownerID: String, finding: Finding)] = [:]
    private(set) var semanticReused = 0
    private(set) var reusedEdits = 0
    private(set) var siblingSkipped = 0
    private(set) var mutationReplays = 0
    private(set) var directReplays = 0
    private(set) var narrowedReplays = 0
    private(set) var firstError: Error? = nil

    init(initialFallback: [Candidate]) {
        self.fallback = initialFallback
    }

    var hasError: Bool {
        lock.lock()
        defer { lock.unlock() }
        return firstError != nil
    }

    func recordError(_ error: Error) {
        lock.lock()
        if firstError == nil { firstError = error }
        lock.unlock()
    }

    func appendFallback(_ item: Candidate, telemetry: Telemetry? = nil, started: ContinuousClock.Instant? = nil) {
        lock.lock()
        defer { lock.unlock() }
        fallback.append(item)
        if let started { telemetry?.moveToSource(since: started) }
    }

    func setSourceReason(_ id: String, _ reason: String) {
        lock.lock()
        sourceReasons[id] = reason
        lock.unlock()
    }

    func cachedSemantic(_ canonical: CanonicalComparison) -> (ownerID: String, finding: Finding)? {
        lock.lock()
        defer { lock.unlock() }
        return semanticCache[canonical]
    }

    func incrementSemanticReused() {
        lock.lock()
        semanticReused += 1
        lock.unlock()
    }

    func incrementReplay(narrowed: Bool, direct: Bool) {
        lock.lock()
        mutationReplays += 1
        if narrowed { narrowedReplays += 1 }
        if direct { directReplays += 1 }
        lock.unlock()
    }

    func recordSkipped(item: Candidate, skipped: Finding, aliases: [Candidate]?,
                       journal: Journal?, telemetry: Telemetry, config: Configuration,
                       started: ContinuousClock.Instant) {
        lock.lock()
        defer { lock.unlock() }
        byID[item.id] = skipped
        siblingSkipped += 1
        do {
            try journal?.record(skipped)
            telemetry.complete(Campaign.progressFinding(skipped, config: config), since: started)
            if let aliases {
                for alias in aliases {
                    let replay = Finding(alias, skipped.status, skipped.evidence, skipped.detail,
                                         reusedFrom: item.id)
                    byID[alias.id] = replay
                    try journal?.record(replay)
                    telemetry.complete(Campaign.progressFinding(replay, config: config), isAlias: true)
                    reusedEdits += 1
                }
            }
        } catch {
            if firstError == nil { firstError = error }
        }
    }

    func recordCompleted(item: Candidate, finding: Finding, canonical: CanonicalComparison?,
                         aliases: [Candidate]?, journal: Journal?, telemetry: Telemetry,
                         config: Configuration, started: ContinuousClock.Instant) {
        lock.lock()
        defer { lock.unlock() }
        if let canonical, !finding.status.incomplete, semanticCache[canonical] == nil {
            semanticCache[canonical] = (item.id, finding)
        }
        if config.audit {
            provisional[item.id] = finding
            sourceReasons[item.id] = "source-audit"
            fallback.append(item)
            telemetry.moveToSource(since: started)
        } else {
            byID[item.id] = finding
            do {
                try journal?.record(finding)
                telemetry.complete(Campaign.progressFinding(finding, config: config), since: started,
                                   countedForETA: finding.evidence != "observed")
                if let aliases {
                    for alias in aliases {
                        let replay = Finding(alias, finding.status, finding.evidence, finding.detail,
                                             failedTests: finding.failedTests, reachedTests: finding.reachedTests,
                                             routeReason: finding.routeReason, reusedFrom: item.id)
                        byID[alias.id] = replay
                        try journal?.record(replay)
                        telemetry.complete(Campaign.progressFinding(replay, config: config), isAlias: true)
                        reusedEdits += 1
                    }
                }
            } catch {
                if firstError == nil { firstError = error }
            }
        }
    }
}
