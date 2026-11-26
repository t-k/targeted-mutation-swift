import Dispatch
import Foundation

public struct Configuration: Sendable {
    public var project: URL
    public var workspace: URL?
    public var swift: String
    public var xcode: XcodeConfiguration?
    public var swiftBuildSystem: String?
    public var full = false
    public var sourceOnly = false
    public var deterministic = false
    public var assumeStandardIntegerOperators = false
    public var audit = false
    public var includes: [String] = []
    public var excludes: [String] = []
    public var rules: [String] = []
    public var selectedIDs: Set<String> = []
    public var filter: String?
    public var since: String?
    public var undoChanges = false
    public var shardIndex = 0
    public var shardCount = 1
    public var jobs = min(4, max(1, ProcessInfo.processInfo.activeProcessorCount))
    public var timeout: Double = 120
    public var buildTimeout: Double = 600
    public var baselineIDs: Set<String> = []
    public var checkpoint: URL?
    public var resume = false

    public init(project: URL, swift: String) {
        self.project = project
        self.swift = swift
    }
}

public enum Campaign {
    public static func preview(_ config: Configuration) throws -> [Candidate] {
        try plan(config, checkout: config.project.resolvingSymlinksInPath().standardizedFileURL).candidates
    }

    public static func run(_ config: Configuration) throws -> Report {
        let started = ContinuousClock.now
        let workspace = try Workspace(project: config.project, workspace: config.workspace ?? config.project, excluding: config.checkpoint)
        do {
            let result = try evaluate(config, workspace: workspace, started: started)
            try workspace.cleanup()
            return result
        } catch {
            try? workspace.cleanup()
            throw error
        }
    }

    private struct Plan {
        let sources: [String: SourceFile]
        let candidates: [Candidate]
    }

    private static func plan(_ config: Configuration, checkout: URL) throws -> Plan {
        let inventory = config.xcode == nil ? try SwiftPMInventory.load(driver: config.swift, project: checkout) : nil
        let sources = try SourceFile.discover(project: checkout, include: config.includes,
            exclude: config.excludes, swiftPM: config.xcode == nil,
            allowed: inventory?.paths(includeTestTargets: !config.includes.isEmpty))
        let scope = try config.since.map { try Scope.changes(since: $0, project: config.project, sources: sources, undo: config.undoChanges) }
        var candidates: [Candidate] = []
        for source in sources {
            let scanned = try Scanner.scan(file: source.path, source: source.text, full: config.full || config.sourceOnly)
            candidates += scanned.filter { scope?.contains($0) ?? true }
        }
        candidates += scope?.reverts ?? []
        let ids = Set(candidates.map(\.id))
        if !config.selectedIDs.isSubset(of: ids) {
            throw TMTError("Unknown candidate IDs: \(config.selectedIDs.subtracting(ids).sorted().joined(separator: ", "))")
        }
        if !config.selectedIDs.isEmpty { candidates = candidates.filter { config.selectedIDs.contains($0.id) } }
        if !config.rules.isEmpty { candidates = candidates.filter { config.rules.contains($0.rule) } }
        guard config.shardCount > 0, (0..<config.shardCount).contains(config.shardIndex) else { throw TMTError("Invalid shard") }
        if config.shardCount > 1 {
            candidates = candidates.filter {
                let value = UInt64($0.id.prefix(16), radix: 16) ?? 0
                return value % UInt64(config.shardCount) == UInt64(config.shardIndex)
            }
        }
        return Plan(sources: Dictionary(uniqueKeysWithValues: sources.map { ($0.path, $0) }), candidates: candidates)
    }

    private static func evaluate(_ config: Configuration, workspace: Workspace, started: ContinuousClock.Instant) throws -> Report {
        let project = workspace.projectPath.isEmpty ? workspace.seed : workspace.seed.appendingPathComponent(workspace.projectPath)
        let selection = try plan(config, checkout: project)
        var byID: [String: Finding] = [:]
        var stats = RunStats()
        let journal: Journal?
        if let path = config.checkpoint {
            let key = try Journal.identity(workspace: workspace, configuration: config, candidates: selection.candidates)
            journal = try Journal(url: path, key: key, resume: config.resume)
        } else { journal = nil }
        var pending: [Candidate] = []
        for item in selection.candidates {
            if let reason = item.suppression {
                byID[item.id] = Finding(item, .suppressed, "directive", reason)
            } else if let restored = journal?.restored[item.id] {
                byID[item.id] = restored
                stats.resumed += 1
            } else {
                pending.append(item)
            }
        }

        let backend = Backend(swift: config.swift, xcode: config.xcode, filter: config.filter, buildTimeout: config.buildTimeout,
                              testTimeout: config.timeout, buildJobs: max(1, min(config.jobs, 8)), swiftBuildSystem: config.swiftBuildSystem)
        var normalInventory: [String] = []
        var reusableLane: Lane?
        if !pending.isEmpty {
            let control = try workspace.makeLane("baseline")
            reusableLane = control
            if config.xcode == nil {
                let build = try backend.build(control)
                stats.builds += 1
                guard build.success else { throw TMTError("Baseline build failed: \(build.brief)") }
            } else { stats.builds += 1 }
            let suite = try backend.test(control)
            guard suite.state == .passed else { throw TMTError("Baseline tests did not pass or no tests executed: \(suite.detail)") }
            normalInventory = suite.inventory
            if config.xcode != nil {
                let compiled = backend.compiledXcodeFiles(control)
                pending = pending.filter { candidate in
                    if compiled.contains(candidate.file) { return true }
                    byID[candidate.id] = Finding(candidate, .error, "xcode-build-inventory",
                        "The selected scheme did not list this source file in its compiled inputs.")
                    return false
                }
            }

            if config.xcode == nil, !config.sourceOnly, pending.contains(where: { $0.schema != nil }) {
                let shared = control
                let variants = try Instrumentation.apply(candidates: pending, sources: selection.sources, to: shared)
                if !variants.isEmpty {
                    let build = try backend.build(shared)
                    stats.builds += 1
                    if build.success {
                        let trace = try traceDirectory(in: shared)
                        let run = try backend.test(shared, environment: ["TMT_SWIFT_RUN_TRACE": trace.path])
                        if run.state == .passed, run.inventory == normalInventory {
                            let observations = Observations(path: trace)
                            let direct = try? DirectSwiftTests.validated(backend: backend, lane: shared, expected: normalInventory)
                            var fallback: [Candidate] = []
                            for item in pending {
                                guard !Interruptions.requested, let variant = variants[item.id] else {
                                    fallback.append(item); continue
                                }
                                let finding: Finding?
                                let operands = observations.integer(variant.site)
                                let bucket = Observation.distinguishingBucket(for: item)
                                let certified = config.assumeStandardIntegerOperators && !operands.isEmpty && bucket != nil
                                if config.deterministic, certified, let bucket, !operands.contains(bucket) {
                                    finding = Finding(item, .inputGap, "observed", "No test exercised the distinguishing integer input.")
                                } else if config.deterministic, !observations.events.isEmpty, !observations.reached(variant.site) {
                                    finding = Finding(item, .unreached, "observed", "No test reached this comparison.")
                                } else {
                                    let active = try traceDirectory(in: shared)
                                    defer { try? FileManager.default.removeItem(at: active) }
                                    let environment = ["TMT_SWIFT_RUN_TRACE": active.path,
                                                       "TMT_SWIFT_RUN_VARIANT": String(variant.selector),
                                                       "TMT_SWIFT_RUN_SITE": variant.site]
                                    stats.mutationReplays += 1
                                    let result: TestResult
                                    if let direct {
                                        stats.directReplays += 1
                                        result = try direct.test(environment: environment)
                                    } else { result = try backend.test(shared, environment: environment) }
                                    let evidence = Observations(path: active)
                                    let reached = observations.reached(variant.site)
                                    let activated = evidence.activated(variant.selector)
                                    if let verdict = Assessment.shared(result, baseline: normalInventory, activated: activated, reached: reached || !config.deterministic || observations.events.isEmpty) {
                                        var status = verdict
                                        if status == .survivor {
                                            if certified, let bucket, !operands.contains(bucket) { status = .inputGap }
                                            else if !observations.results(variant.site).isEmpty, !evidence.results(variant.site).isEmpty,
                                                    observations.results(variant.site) != evidence.results(variant.site) {
                                                status = .assertionGap
                                            }
                                        }
                                        let detail = status == .assertionGap ? "Observed comparison results changed. Add an assertion for the affected output." :
                                            status == .inputGap ? "No baseline test exercised the distinguishing integer input." :
                                            status.incomplete ? result.detail : nil
                                        finding = Finding(item, status, "replayed", detail, failedTests: result.failedTests)
                                    } else { finding = nil }
                                }
                                if let finding {
                                    byID[item.id] = finding
                                    if config.audit { fallback.append(item) }
                                    else { try journal?.record(finding) }
                                } else { fallback.append(item) }
                            }
                            pending = fallback
                        }
                    }
                    if !pending.isEmpty {
                        for path in Set(variants.values.map { $0.candidate.file }) {
                            guard let source = selection.sources[path] else { throw TMTError("Missing source: \(path)") }
                            try source.text.write(to: shared.source(path), atomically: true, encoding: .utf8)
                        }
                    }
                }
            }
        }

        if !pending.isEmpty {
            let workerCount = config.xcode == nil ? min(max(config.jobs, 1), pending.count) : 1
            var lanes = reusableLane.map { [$0] } ?? []
            for index in lanes.count..<workerCount { lanes.append(try workspace.makeLane("source-\(index)")) }
            let output = WorkResults(pending)
            let inventory = normalInventory
            let workers = lanes
            let preliminary = byID
            let oracleBackend = Backend(swift: backend.swift, xcode: backend.xcode, filter: backend.filter,
                                        buildTimeout: backend.buildTimeout, testTimeout: backend.testTimeout,
                                        buildJobs: max(1, config.jobs / workerCount), swiftBuildSystem: backend.swiftBuildSystem)
            DispatchQueue.concurrentPerform(iterations: workers.count) { worker in
                while let item = output.next() {
                    guard !Interruptions.requested, let source = selection.sources[item.file] else {
                        output.append(Finding(item, .error, "source-replay", "Interrupted or source snapshot missing"), ran: false)
                        continue
                    }
                    let finding = sourceEdit(item, source: source, backend: oracleBackend,
                                             lane: workers[worker], inventory: inventory)
                    let final = config.audit ? reconcile(finding, shared: preliminary[item.id]) : finding
                    do { try journal?.record(final) }
                    catch { output.recordError(String(describing: error)) }
                    output.append(final, ran: true)
                    if finding.status == .error && finding.evidence == "restore-failed" { break }
                }
            }
            stats.sourceRuns += output.runs
            stats.builds += output.runs
            if let journalError = output.journalError { throw TMTError("Checkpoint write failed: \(journalError)") }
            for finding in output.findings { byID[finding.candidate.id] = finding }
        }
        let findings = selection.candidates.map { item -> Finding in
            var finding = byID[item.id] ?? Finding(item, .error, "campaign", "Candidate was not evaluated")
            if config.baselineIDs.contains(item.id), finding.status.gap {
                finding = Finding(item, .suppressed, "baseline", finding.status.rawValue)
            }
            return finding
        }
        let elapsed = started.duration(to: .now).components
        return Report(findings: findings, stats: stats,
                      elapsedSeconds: Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18)
    }

    private static func reconcile(_ source: Finding, shared: Finding?) -> Finding {
        guard let shared else { return source }
        if source.status.incomplete || shared.status.incomplete || source.status == .nonViable ||
            shared.status.distinguishing != source.status.distinguishing {
            return Finding(source.candidate, .auditDisagreement, "audit",
                           "Shared result \(shared.status.rawValue), source result \(source.status.rawValue)")
        }
        return Finding(shared.candidate, shared.status, shared.evidence + "+source-audit",
                       shared.detail, failedTests: shared.failedTests)
    }

    private static func traceDirectory(in lane: Lane) throws -> URL {
        let url = lane.root.appendingPathComponent("trace-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private static func sourceEdit(_ item: Candidate, source: SourceFile, backend: Backend, lane: Lane,
                                   inventory: [String]) -> Finding {
        let file = lane.source(item.file)
        let result: Finding
        do {
            let current = try String(contentsOf: file, encoding: .utf8)
            guard current == source.text else { throw TMTError("Source checkout changed between mutants") }
            let mutated = try item.applying(to: source.text)
            try mutated.write(to: file, atomically: true, encoding: .utf8)
            let build = backend.xcode == nil ? try backend.build(lane) : nil
            if let build, !build.success {
                result = Finding(item, BuildClassifier.verdict(build, file: item.file), "source-build", build.brief)
            } else {
                let suite = try backend.test(lane)
                let verdict = Assessment.source(suite, baseline: inventory)
                result = Finding(item, verdict, "source-replay", verdict.incomplete ? suite.detail : nil,
                                 failedTests: suite.failedTests)
            }
        } catch {
            result = Finding(item, .error, "source-replay", String(describing: error))
        }
        do { try source.text.write(to: file, atomically: true, encoding: .utf8) }
        catch { return Finding(item, .error, "restore-failed", String(describing: error)) }
        return result
    }
}

private final class WorkResults: @unchecked Sendable {
    private let lock = NSLock()
    private let items: [Candidate]
    private var index = 0
    private(set) var findings: [Finding] = []
    private(set) var runs = 0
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

    func append(_ finding: Finding, ran: Bool) {
        lock.lock()
        defer { lock.unlock() }
        findings.append(finding)
        if ran { runs += 1 }
    }
}
