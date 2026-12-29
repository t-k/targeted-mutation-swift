import Foundation
import TMTCore
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

@main
struct SwiftTMT {
    static let version = "0.11.0"

    static func main() {
        Interruptions.install()
        do {
            let result = try invoke(Array(CommandLine.arguments.dropFirst()))
            exit(Interruptions.requested ? Interruptions.exitCode : result)
        } catch {
            let message = "targeted-mutation-swift: \(Reporting.safe(String(describing: error)))\n"
            try? FileHandle.standardError.write(contentsOf: Data(message.utf8))
            exit(Interruptions.requested ? Interruptions.exitCode : 1)
        }
    }

    static func invoke(_ input: [String]) throws -> Int32 {
        if input.contains("--help") || input.contains("-h") {
            try FileHandle.standardOutput.write(contentsOf: Data((help + "\n").utf8))
            return 0
        }
        if input == ["--version"] || input == ["version"] {
            try FileHandle.standardOutput.write(contentsOf: Data("targeted-mutation-swift \(version)\n".utf8))
            return 0
        }
        if input.contains("--list-rules") {
            try FileHandle.standardOutput.write(contentsOf: Data((RuleCatalogue.listing + "\n").utf8))
            return 0
        }
        var args = input[...]
        if args.first == "explain" {
            args.removeFirst()
            return try invokeExplain(Array(args))
        }
        var isList = false
        var hasSubcommand = true
        if args.first == "analyze" { args.removeFirst() }
        else if args.first == "list" { args.removeFirst(); isList = true }
        else { hasSubcommand = false }
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        #if os(macOS)
        let swift = "/usr/bin/swift"
        #else
        let swift = "swift"
        #endif
        var config = Configuration(project: cwd, swift: ProcessInfo.processInfo.environment["TMT_SWIFT_DRIVER"] ?? swift)
        var format: OutputFormat?
        var verbose = false
        var markdownSummary: Bool?
        var project: String?
        var output: URL?
        var emitTodos: URL?
        var extraOutputs: [(format: OutputFormat, path: URL)] = []
        var baseline: URL?
        var writeBaseline: URL?
        var replaceBaseline = false
        var replayReport: URL?
        var configPath: URL?
        var noConfig = false
        var showProgress: Bool?
        var xcode: String?
        var scheme: String?
        var destination: String?
        var cliSet: Set<String> = []
        var endOptions = false

        func location(_ value: String) -> URL {
            URL(fileURLWithPath: value, relativeTo: cwd).standardizedFileURL
        }

        while let word = args.popFirst() {
            if word == "--", !endOptions { endOptions = true; continue }
            if !word.hasPrefix("-") || endOptions {
                if let first = project {
                    let message = "Exactly one project path is accepted"
                    guard !hasSubcommand, !FileManager.default.fileExists(atPath: location(first).path),
                          let suggestion = closestOption(to: first, in: ["analyze", "list", "explain"]) else { throw TMTError(message) }
                    throw TMTError("\(message), and '\(first)' is not a known command. Did you mean '\(suggestion)'?")
                }
                project = word
                continue
            }
            let pieces = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = String(pieces[0])
            func value() throws -> String {
                let value = pieces.count == 2 ? String(pieces[1]) : args.popFirst()
                guard let value, !value.isEmpty else { throw TMTError("Missing value for \(option)") }
                return value
            }
            func flag() throws {
                if pieces.count != 1 { throw TMTError("\(option) does not take a value") }
            }
            func interval() throws -> Double {
                let input = try value()
                guard let time = Double(input), time.isFinite, time > 0, time <= 86_400 else {
                    throw TMTError("\(option) expects seconds in (0, 86400]")
                }
                return time
            }
            switch option {
            case "--list": try flag(); isList = true
            case "--config": configPath = location(try value())
            case "--no-config": try flag(); noConfig = true
            case "--full": try flag(); config.full = true; cliSet.insert("full")
            case "--source-only": try flag(); config.sourceOnly = true; cliSet.insert("source_only")
            case "--conventional": try flag(); config.deterministic = false; config.probePruning = false; cliSet.formUnion(["deterministic", "--conventional"])
            case "--deterministic": try flag(); config.deterministic = true; cliSet.formUnion(["deterministic", "--deterministic"])
            case "--per-test-reachability": try flag(); config.perTestReachability = true; cliSet.insert("per_test_reachability")
            case "--assume-standard-integer-operators": try flag(); config.assumeStandardIntegerOperators = true; cliSet.insert("assume_standard_integer_operators")
            case "--audit": try flag(); config.audit = true; cliSet.insert("audit")
            case "--audit-ignores": try flag(); config.auditIgnores = true; cliSet.insert("audit_ignores")
            case "--resume": try flag(); config.resume = true
            case "--report-only": try flag(); config.reportOnly = true
            case "--checkpoint-reset-on-mismatch": try flag(); config.checkpointResetOnMismatch = true; cliSet.insert("checkpoint_reset_on_mismatch")
            case "--since": config.since = try value()
            case "--undo-changes": try flag(); config.undoChanges = true
            case "--include": config.includes.append(try value()); cliSet.insert("include")
            case "--exclude": config.excludes.append(try value()); cliSet.insert("exclude")
            case "--rule": config.rules.append(try value()); cliSet.insert("rule")
            case "--exclude-rule": config.excludedRules.append(try value()); cliSet.insert("exclude_rule")
            case "--candidate": config.selectedIDs.insert(try value())
            case "--lines": config.lines.append(try SourceLines(value()))
            case "--replay-survivors":
                guard replayReport == nil else { throw TMTError("--replay-survivors accepts one report") }
                replayReport = location(try value())
            case "--allow-stale-survivors": try flag(); config.allowStaleSurvivors = true
            case "--fail-on-empty": try flag(); config.failOnEmpty = true; cliSet.insert("fail_on_empty")
            case "--fail-on-gaps": try flag(); config.failOnGaps = true; cliSet.formUnion(["fail_on_gaps", "--fail-on-gaps"])
            case "--no-fail-on-gaps": try flag(); config.failOnGaps = false; cliSet.formUnion(["fail_on_gaps", "--no-fail-on-gaps"])
            case "--fail-on-unreached": try flag(); config.failOnUnreached = true; cliSet.insert("fail_on_unreached")
            case "--progress": try flag(); showProgress = true
            case "--filter", "--test":
                config.filters.append(try value()); cliSet.insert("filter")
            case "--skip-filter":
                config.skipFilters.append(try value()); cliSet.insert("skip_filter")
            case "--swift": config.swift = try value(); cliSet.insert("swift")
            case "--swift-build-system":
                let selected = try value()
                guard ["native", "swiftbuild"].contains(selected) else {
                    throw TMTError("--swift-build-system expects native or swiftbuild")
                }
                config.swiftBuildSystem = selected; cliSet.insert("swift_build_system")
            case "--workspace-root": config.workspace = location(try value()); cliSet.insert("workspace_root")
            case "--checkpoint": config.checkpoint = location(try value())
            case "--baseline": baseline = location(try value()); cliSet.insert("baseline")
            case "--write-baseline": writeBaseline = location(try value())
            case "--replace-baseline": try flag(); replaceBaseline = true
            case "--format":
                let name = try value()
                guard let selected = OutputFormat(rawValue: name) else { throw TMTError("Unknown output format: \(name)") }
                format = selected
            case "--out": output = location(try value())
            case "--emit-todos": emitTodos = location(try value())
            case "--verbose", "-v": try flag(); verbose = true
            case "--markdown-summary": try flag(); markdownSummary = true; cliSet.insert("markdown_summary")
            case "--ignore-likely-equivalent": try flag(); config.ignoreLikelyEquivalent = true; cliSet.insert("ignore_likely_equivalent")
            case "--text-out": extraOutputs.append((.text, location(try value())))
            case "--json-out": extraOutputs.append((.json, location(try value())))
            case "--jsonl-out": extraOutputs.append((.jsonl, location(try value())))
            case "--sarif-out": extraOutputs.append((.sarif, location(try value())))
            case "--markdown-out": extraOutputs.append((.markdown, location(try value())))
            case "--html-out": extraOutputs.append((.html, location(try value())))
            case "--jobs", "-j":
                guard let n = Int(try value()), (1...64).contains(n) else { throw TMTError("Set --jobs between 1 and 64") }
                config.jobs = n; cliSet.insert("jobs")
            case "--workers", "-w":
                guard let n = Int(try value()), (1...16).contains(n) else { throw TMTError("Set --workers between 1 and 16") }
                config.workers = n; cliSet.insert("workers")
            case "--skip-siblings":
                let raw = try value()
                guard let mode = SiblingSkipMode(rawValue: raw) else {
                    throw TMTError("--skip-siblings expects off, expression, or statement")
                }
                config.skipSiblings = mode; cliSet.insert("skip_siblings")
            case "--timeout": config.timeout = try interval(); cliSet.insert("timeout")
            case "--timeout-as-killed": try flag(); config.timeoutAsKilled = true; cliSet.insert("timeout_as_killed")
            case "--build-timeout": config.buildTimeout = try interval(); cliSet.insert("build_timeout")
            case "--kill-grace":
                let raw = try value()
                guard let grace = Double(raw), grace.isFinite, grace >= 0, grace <= 300 else {
                    throw TMTError("--kill-grace expects seconds in [0, 300]")
                }
                config.killGrace = grace; cliSet.insert("kill_grace")
            case "--after-abnormal-exit":
                config.afterAbnormalExit = try value(); cliSet.insert("after_abnormal_exit")
            case "--after-failed-trial":
                config.afterFailedTrial = try value(); cliSet.insert("after_failed_trial")
            case "--min-score":
                let raw = try value()
                guard let score = Double(raw), score.isFinite, score >= 0, score <= 100 else {
                    throw TMTError("--min-score expects a number in [0, 100]")
                }
                config.minScore = score; cliSet.insert("min_score")
            case "--build-cache": config.buildCache = location(try value()); cliSet.insert("build_cache")
            case "--build-log": config.buildLog = location(try value())
            case "--shard":
                let parts = try value().split(separator: "/", omittingEmptySubsequences: false)
                guard parts.count == 2, let i = Int(parts[0]), let n = Int(parts[1]), n > 0,
                      (0..<n).contains(i) else { throw TMTError("Expected zero-based --shard INDEX/TOTAL") }
                config.shardIndex = i
                config.shardCount = n
            case "--xcode": xcode = try value(); cliSet.insert("xcode")
            case "--scheme": scheme = try value(); cliSet.insert("scheme")
            case "--destination": destination = try value(); cliSet.insert("destination")
            default:
                if let suggestion = closestOption(to: option) {
                    throw TMTError("Unknown option: \(option). Did you mean '\(suggestion)'?")
                }
                throw TMTError("Unknown option: \(option)")
            }
        }
        if cliSet.isSuperset(of: ["--deterministic", "--conventional"]) {
            throw TMTError("--deterministic and --conventional cannot be combined")
        }
        if cliSet.isSuperset(of: ["--fail-on-gaps", "--no-fail-on-gaps"]) {
            throw TMTError("--fail-on-gaps and --no-fail-on-gaps cannot be combined")
        }
        if let project { config.project = location(project) }
        if configPath != nil && noConfig { throw TMTError("--config and --no-config cannot be combined") }
        let fileConfig: ProjectConfig?
        if let configPath { fileConfig = try ProjectConfig.load(from: configPath) }
        else if !noConfig {
            let discovered = try ProjectConfig.discoverWithPath(in: config.project)
            fileConfig = discovered?.config
            configPath = discovered?.path
        }
        else { fileConfig = nil }
        if let rawFileConfig = fileConfig {
            let isXcode = (xcode != nil) || (!cliSet.contains("xcode") && rawFileConfig.xcode != nil)
            let fc = rawFileConfig.resolved(forXcode: isXcode)
            func resolveRel(_ path: String) -> URL {
                URL(fileURLWithPath: path, relativeTo: fc.baseDirectory).standardizedFileURL
            }
            if !cliSet.contains("full"), let v = fc.full { config.full = v }
            if !cliSet.contains("source_only"), let v = fc.sourceOnly { config.sourceOnly = v }
            if !cliSet.contains("deterministic"), let v = fc.deterministic { config.deterministic = v }
            if !cliSet.contains("per_test_reachability"), let v = fc.perTestReachability { config.perTestReachability = v }
            if !cliSet.contains("assume_standard_integer_operators"), let v = fc.assumeStandardIntegerOperators { config.assumeStandardIntegerOperators = v }
            if !cliSet.contains("audit"), let v = fc.audit { config.audit = v }
            if !cliSet.contains("audit_ignores"), let v = fc.auditIgnores { config.auditIgnores = v }
            if !cliSet.contains("include"), let v = fc.includes { config.includes = v }
            if !cliSet.contains("exclude"), let v = fc.excludes { config.excludes = v }
            if !cliSet.contains("rule"), let v = fc.rules { config.rules = v }
            if !cliSet.contains("exclude_rule"), let v = fc.excludedRules { config.excludedRules = v }
            if !cliSet.contains("filter"), let v = fc.filters { config.filters = v }
            if !cliSet.contains("skip_filter"), let v = fc.skipFilters { config.skipFilters = v }
            if !cliSet.contains("swift"), let v = fc.swift { config.swift = v }
            if !cliSet.contains("swift_build_system"), let v = fc.swiftBuildSystem {
                if isXcode {
                    config.initialWarnings.append("Ignoring config key 'swift_build_system' because Xcode mode is active; move SwiftPM-specific defaults under [swift.swiftpm].")
                } else {
                    config.swiftBuildSystem = v
                }
            }
            if !cliSet.contains("workspace_root"), let v = fc.workspaceRoot { config.workspace = resolveRel(v) }
            if !cliSet.contains("jobs"), let v = fc.jobs { config.jobs = v }
            if !cliSet.contains("workers"), let v = fc.workers { config.workers = v }
            if !cliSet.contains("skip_siblings"), let v = fc.skipSiblings { config.skipSiblings = v }
            if !cliSet.contains("timeout"), let v = fc.timeout { config.timeout = v }
            if !cliSet.contains("timeout_as_killed"), let v = fc.timeoutAsKilled { config.timeoutAsKilled = v }
            if !cliSet.contains("build_timeout"), let v = fc.buildTimeout { config.buildTimeout = v }
            if !cliSet.contains("kill_grace"), let v = fc.killGrace { config.killGrace = v }
            if !cliSet.contains("after_abnormal_exit"), let v = fc.afterAbnormalExit { config.afterAbnormalExit = v }
            if !cliSet.contains("after_failed_trial"), let v = fc.afterFailedTrial { config.afterFailedTrial = v }
            if !cliSet.contains("build_cache"), !isList, let v = fc.buildCache { config.buildCache = resolveRel(v) }
            if !cliSet.contains("baseline"), let v = fc.baseline { baseline = resolveRel(v) }
            if !cliSet.contains("checkpoint_reset_on_mismatch"), let v = fc.checkpointResetOnMismatch { config.checkpointResetOnMismatch = v }
            if !cliSet.contains("xcode"), let v = fc.xcode { xcode = v }
            if !cliSet.contains("scheme"), let v = fc.scheme {
                if isXcode {
                    scheme = v
                } else {
                    config.initialWarnings.append("Ignoring config key 'scheme' because --xcode is not active; move Xcode-specific defaults under [swift.xcode].")
                }
            }
            if !cliSet.contains("destination"), let v = fc.destination {
                if isXcode {
                    destination = v
                } else {
                    config.initialWarnings.append("Ignoring config key 'destination' because --xcode is not active; move Xcode-specific defaults under [swift.xcode].")
                }
            }
            if format == nil, let v = fc.format, let parsed = OutputFormat(rawValue: v) { format = parsed }
            if showProgress == nil, let v = fc.progress { showProgress = v }
            if !cliSet.contains("min_score"), let v = fc.minScore { config.minScore = v }
            if !cliSet.contains("ignore_likely_equivalent"), let v = fc.ignoreLikelyEquivalent { config.ignoreLikelyEquivalent = v }
            if !cliSet.contains("markdown_summary"), let v = fc.markdownSummary { markdownSummary = v }
            if !cliSet.contains("fail_on_empty"), let v = fc.failOnEmpty { config.failOnEmpty = v }
            if !cliSet.contains("fail_on_gaps"), let v = fc.failOnGaps { config.failOnGaps = v }
            if !cliSet.contains("fail_on_unreached"), let v = fc.failOnUnreached { config.failOnUnreached = v }
            if cliSet.contains("source_only"), config.sourceOnly, !cliSet.contains("audit"), config.audit {
                config.audit = false
                config.initialWarnings.append("Ignoring config key 'audit' because --source-only was passed on the command line.")
            } else if cliSet.contains("audit"), config.audit, !cliSet.contains("source_only"), config.sourceOnly {
                config.sourceOnly = false
                config.initialWarnings.append("Ignoring config key 'source_only' because --audit was passed on the command line.")
            }
        }
        let resolvedFormat = format ?? .text
        let resolvedMarkdownSummary = markdownSummary ?? false
        let resolvedProgress = showProgress ?? false
        let resolvedDestination = destination ?? "platform=macOS"
        if isList {
            // Rendering an empty list rejects formats that need evaluated findings before any source is scanned.
            for selected in [resolvedFormat] + extraOutputs.map(\.format) { _ = try Reporting.candidates([], as: selected) }
        }
        if let output { try requireWritableDestination(output, option: "--out") }
        for extra in extraOutputs { try requireWritableDestination(extra.path, option: "--\(extra.format.rawValue)-out") }
        if let xcode {
            #if !os(macOS)
            _ = xcode
            throw TMTError("Xcode analysis requires macOS")
            #else
            guard !xcode.hasPrefix("/"), !xcode.split(separator: "/").contains(".."),
                  (xcode.hasSuffix(".xcodeproj") || xcode.hasSuffix(".xcworkspace")),
                  let scheme, !scheme.hasPrefix("-"),
                  FileManager.default.fileExists(atPath: config.project.appendingPathComponent(xcode).path) else {
                throw TMTError("--xcode requires a project-relative .xcodeproj or .xcworkspace and --scheme")
            }
            config.xcode = XcodeConfiguration(container: xcode, scheme: scheme, destination: resolvedDestination)
            #endif
        } else if scheme != nil || resolvedDestination != "platform=macOS" {
            throw TMTError("--scheme and --destination require --xcode")
        } else {
            try ProjectSupport.requireSwiftPackageManifest(at: config.project)
        }
        if config.resume, config.checkpoint == nil { throw TMTError("--resume requires --checkpoint") }
        if config.reportOnly, config.checkpoint == nil { throw TMTError("--report-only requires --checkpoint") }
        if config.reportOnly, isList { throw TMTError("--report-only is not supported with list") }
        if config.reportOnly, cliSet.contains("checkpoint_reset_on_mismatch") {
            throw TMTError("--report-only cannot be combined with --checkpoint-reset-on-mismatch")
        }
        if config.reportOnly, writeBaseline != nil {
            throw TMTError("--report-only cannot be combined with --write-baseline")
        }
        if cliSet.contains("checkpoint_reset_on_mismatch"), !config.resume {
            throw TMTError("--checkpoint-reset-on-mismatch requires --resume")
        }
        if config.undoChanges, config.since == nil { throw TMTError("--undo-changes requires --since") }
        if config.audit, config.sourceOnly { throw TMTError("--audit requires the shared execution route") }
        if config.skipSiblings != .off, config.minScore != nil {
            throw TMTError("--skip-siblings cannot be combined with --min-score because skipped siblings produce a partial evaluation")
        }
        if config.skipSiblings != .off, config.audit {
            throw TMTError("--skip-siblings cannot be combined with --audit")
        }
        if config.buildCache != nil, isList { throw TMTError("--build-cache is not supported with list") }
        if emitTodos != nil, isList { throw TMTError("--emit-todos is not supported with list") }
        if replaceBaseline, writeBaseline == nil { throw TMTError("--replace-baseline requires --write-baseline") }
        if config.allowStaleSurvivors, replayReport == nil { throw TMTError("--allow-stale-survivors requires --replay-survivors") }
        func resolvedPath(_ url: URL) -> String {
            // The cache and its parents may not exist yet. Resolve aliases up to the nearest existing directory.
            var parent = url.deletingLastPathComponent()
            var suffix = [url.lastPathComponent]
            while parent.path != "/", !FileManager.default.fileExists(atPath: parent.path) {
                suffix.append(parent.lastPathComponent)
                parent.deleteLastPathComponent()
            }
            parent = parent.resolvingSymlinksInPath().standardizedFileURL
            let full = parent.appendingPathComponent(suffix.reversed().joined(separator: "/")).path
            #if os(macOS)
            let caseSensitive = (try? parent.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) ?? true
            return caseSensitive ? full : full.lowercased()
            #else
            return full
            #endif
        }
        var claimedOutputs: [(label: String, url: URL)] = []
        func fileInode(_ url: URL) -> String? {
            var info = stat()
            guard stat(url.path, &info) == 0 else { return nil }
            return "\(info.st_dev):\(info.st_ino)"
        }
        if let checkpoint = config.checkpoint { claimedOutputs.append(("--checkpoint", checkpoint)) }
        if let output { claimedOutputs.append(("--out", output)) }
        if let emitTodos { claimedOutputs.append(("--emit-todos", emitTodos)) }
        if let writeBaseline { claimedOutputs.append(("--write-baseline", writeBaseline)) }
        if let buildLog = config.buildLog { claimedOutputs.append(("--build-log", buildLog)) }
        for extra in extraOutputs {
            claimedOutputs.append(("--\(extra.format.rawValue)-out", extra.path))
        }
        let workspace = (config.workspace ?? config.project).resolvingSymlinksInPath()
        let workspacePath = resolvedPath(workspace)
        func isSwiftSource(_ url: URL, inode: String) -> Bool {
            let target = url.resolvingSymlinksInPath()
            for file in [url, target] where file.pathExtension.lowercased() == "swift" {
                if resolvedPath(file).hasPrefix(workspacePath + "/") { return true }
            }
            // Only a multiply linked output can hide a Swift source behind a different file name.
            var info = stat()
            guard stat(url.path, &info) == 0, info.st_nlink > 1, (info.st_mode & S_IFMT) == S_IFREG,
                  let entries = FileManager.default.enumerator(at: workspace, includingPropertiesForKeys: nil) else { return false }
            for case let file as URL in entries where file.pathExtension.lowercased() == "swift" {
                if fileInode(file) == inode { return true }
            }
            return false
        }
        let cachePath = config.buildCache.map { resolvedPath($0.resolvingSymlinksInPath()) }
        let cacheInode = config.buildCache.flatMap(fileInode)
        var seenPaths: [String: String] = [:]
        var seenInodes: [String: String] = [:]
        for (label, url) in claimedOutputs {
            let path = resolvedPath(url)
            let inode = fileInode(url)
            if let existing = seenPaths[path] ?? inode.flatMap({ seenInodes[$0] }) {
                throw TMTError("\(existing) and \(label) must be different files")
            }
            if let inode, isSwiftSource(url, inode: inode) {
                throw TMTError("Refusing to overwrite an existing Swift source with \(label): \(url.path)")
            }
            if let cachePath {
                func overlapsCache(_ path: String) -> Bool {
                    path == cachePath || path.hasPrefix(cachePath + "/") || cachePath.hasPrefix(path + "/")
                }
                if overlapsCache(path) || overlapsCache(resolvedPath(url.resolvingSymlinksInPath())) || (inode != nil && inode == cacheInode) {
                    throw TMTError("\(label) and --build-cache must use separate paths: \(url.path)")
                }
            }
            seenPaths[path] = label
            if let inode { seenInodes[inode] = label }
        }
        for (label, url) in [("--baseline", baseline), ("--config", configPath), ("--replay-survivors", replayReport)] {
            guard let url else { continue }
            let path = resolvedPath(url)
            let samePath = seenPaths[path]
            guard let output = samePath ?? fileInode(url).flatMap({ seenInodes[$0] }) else { continue }
            if label == "--baseline", samePath == "--write-baseline" { continue }
            throw TMTError("\(label) and \(output) must be different files")
        }
        if let emitTodos {
            var info = stat()
            if lstat(emitTodos.path, &info) == 0 {
                throw TMTError("Refusing to overwrite existing path for --emit-todos: \(emitTodos.path)")
            }
        }
        // A baseline inside the project is configuration, not a build input: editing it must keep the build cache valid.
        config.excludedOutputPaths = ([output, baseline, writeBaseline, config.buildLog].compactMap { $0 }) + extraOutputs.map(\.path)
        if let baseline {
            let entries = try Reporting.baselineEntries(from: baseline)
            var reasons: [String: String] = [:]
            var byID: [String: BaselineEntry] = [:]
            for entry in entries {
                reasons[entry.id] = entry.reason
                byID[entry.id] = entry
            }
            config.baselineEntries = byID
            config.baselineReasons = reasons
            config.baselineIDs = Set(byID.keys)
        }
        if !isList, let writeBaseline, FileManager.default.fileExists(atPath: writeBaseline.path) {
            // Validate existing destination upfront before running builds.
            _ = try Reporting.baselineEntries(from: writeBaseline)
        }
        if let replayReport {
            let summaries = try Reporting.replayCandidates(Data(contentsOf: replayReport))
            config.replayIDs = Set(summaries.map(\.id))
            config.replaySummaries = Dictionary(uniqueKeysWithValues: summaries.map { ($0.id, $0) })
        }
        let result: Data
        let code: Int32
        if isList {
            let listed = try Campaign.previewDetails(config)
            for warning in config.initialWarnings + listed.warnings {
                writeProgress("Warning: \(warning)")
            }
            if listed.candidates.isEmpty, let reason = listed.emptyScopeReason {
                writeProgress("No candidates selected: \(reason)")
            }
            result = try Reporting.candidates(listed.candidates, as: resolvedFormat)
            for extra in extraOutputs {
                try Reporting.candidates(listed.candidates, as: extra.format).write(to: extra.path, options: .atomic)
            }
            code = 0
        } else {
            do {
                let report = try Campaign.run(config, progress: resolvedProgress ? writeProgress : nil)
                result = try Reporting.report(report, as: resolvedFormat, verbose: verbose, markdownSummary: resolvedMarkdownSummary)
                for extra in extraOutputs {
                    try Reporting.report(report, as: extra.format, verbose: verbose, markdownSummary: resolvedMarkdownSummary).write(to: extra.path, options: .atomic)
                }
                if let emitTodos, !Interruptions.requested {
                    let count = try Reporting.emitTodos(from: report, to: emitTodos)
                    if count == 0 {
                        writeProgress("Skipped --emit-todos \(emitTodos.path): 0 unsuppressed gaps or unreached edits")
                    } else {
                        writeProgress("Wrote \(count) todo stub(s) to \(emitTodos.path)")
                    }
                }
                if let writeBaseline, !Interruptions.requested {
                    if let written = try writeBaselineWithLock(
                        to: writeBaseline,
                        report: report,
                        preservingReasons: config.baselineReasons,
                        preservingEntries: config.baselineEntries,
                        isScoped: config.isScoped,
                        defaultProfileOnly: !config.full && !config.sourceOnly,
                        replace: replaceBaseline
                    ) {
                        let summary = "Updated baseline \(writeBaseline.path): \(written.total) entries (\(written.preservedOutOfScope) out-of-scope preserved, \(written.added) added, \(written.removed) removed)"
                        writeProgress(summary)
                    }
                }
                code = report.exitCode
            } catch let failure as TMTError where failure.report != nil {
                let failureReport = failure.report!
                writeProgress(failure.description)
                for extra in extraOutputs {
                    try Reporting.report(failureReport, as: extra.format, markdownSummary: resolvedMarkdownSummary).write(to: extra.path, options: .atomic)
                }
                if let output {
                    try Reporting.report(failureReport, as: resolvedFormat, markdownSummary: resolvedMarkdownSummary).write(to: output, options: .atomic)
                } else if resolvedFormat != .text {
                    let rendered = try Reporting.report(failureReport, as: resolvedFormat, markdownSummary: resolvedMarkdownSummary)
                    try FileHandle.standardOutput.write(contentsOf: rendered)
                }
                return 1
            }
        }
        if let output { try result.write(to: output, options: .atomic) }
        else { try FileHandle.standardOutput.write(contentsOf: result) }
        return code
    }

    private static func invokeExplain(_ input: [String]) throws -> Int32 {
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        var args = input[...]
        var query: String?
        var fromPath: String?
        var endOptions = false
        while let word = args.popFirst() {
            if word == "--", !endOptions { endOptions = true; continue }
            if !word.hasPrefix("-") || endOptions || word == "-" {
                guard query == nil else { throw TMTError("explain accepts one finding ID or selector") }
                query = word
                continue
            }
            let pieces = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let option = String(pieces[0])
            switch option {
            case "--from":
                let val = pieces.count == 2 ? String(pieces[1]) : args.popFirst()
                guard let val, !val.isEmpty else { throw TMTError("Missing value for --from") }
                fromPath = val
            default:
                if let suggestion = closestOption(to: option, in: ["--from", "--help", "-h"]) {
                    throw TMTError("Unknown option for explain: \(option). Did you mean '\(suggestion)'?")
                }
                throw TMTError("Unknown option for explain: \(option)")
            }
        }
        guard let query else {
            throw TMTError("Usage: targeted-mutation-swift explain <ID|FILE:LINE[:COL]> [--from FILE]")
        }
        let data: Data
        if let fromPath, fromPath != "-" {
            let url = URL(fileURLWithPath: fromPath, relativeTo: cwd).standardizedFileURL
            data = try Data(contentsOf: url)
        } else {
            guard isatty(STDIN_FILENO) == 0 else {
                throw TMTError("explain requires --from FILE or a JSON/JSONL report piped on stdin")
            }
            data = try FileHandle.standardInput.readToEnd() ?? Data()
            guard data.contains(where: { ![9, 10, 13, 32].contains($0) }) else {
                throw TMTError("explain received no report on stdin; pass --from <PATH> with a JSON or JSONL report")
            }
        }
        let report = try Reporting.decodeExplainReport(data)
        let explanation = try Reporting.explain(query: query, in: report)
        try FileHandle.standardOutput.write(contentsOf: explanation)
        return 0
    }

    private static let knownOptions: [String] = [
        "--help", "-h", "--version", "--list", "--list-rules", "--config", "--no-config", "--full", "--source-only",
        "--conventional", "--deterministic", "--per-test-reachability", "--assume-standard-integer-operators",
        "--audit", "--audit-ignores", "--resume", "--report-only", "--checkpoint-reset-on-mismatch",
        "--since", "--undo-changes", "--include", "--exclude", "--rule", "--exclude-rule", "--candidate",
        "--lines", "--replay-survivors", "--allow-stale-survivors", "--fail-on-empty", "--fail-on-gaps", "--no-fail-on-gaps", "--fail-on-unreached", "--progress",
        "--filter", "--test", "--skip-filter", "--swift", "--swift-build-system", "--workspace-root", "--checkpoint",
        "--baseline", "--write-baseline", "--replace-baseline", "--format", "--out", "--emit-todos",
        "--verbose", "-v", "--markdown-summary", "--ignore-likely-equivalent", "--text-out", "--json-out", "--jsonl-out", "--sarif-out", "--markdown-out",
        "--html-out", "--jobs", "-j", "--workers", "-w", "--skip-siblings", "--timeout", "--timeout-as-killed", "--build-timeout", "--kill-grace",
        "--after-abnormal-exit", "--after-failed-trial", "--min-score", "--build-cache", "--build-log",
        "--shard", "--xcode", "--scheme", "--destination"
    ]

    private static func closestOption(to target: String, in pool: [String] = knownOptions) -> String? {
        guard !target.isEmpty else { return nil }
        let limit = max(2, target.count / 3)
        var best: (name: String, distance: Int)?
        for candidate in pool {
            let dist = levenshtein(target, candidate)
            if dist <= limit {
                if best == nil || dist < best!.distance {
                    best = (candidate, dist)
                }
            }
        }
        return best?.name
    }

    private static func levenshtein(_ lhs: String, _ rhs: String) -> Int {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    /// Reports are written after the whole run, so an unusable destination has to be rejected before it starts.
    private static func requireWritableDestination(_ url: URL, option: String) throws {
        let manager = FileManager.default
        let parent = url.deletingLastPathComponent().path
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: parent, isDirectory: &isDirectory) else {
            throw TMTError("Output directory for \(option) does not exist: \(parent)")
        }
        guard isDirectory.boolValue else { throw TMTError("Output location for \(option) is not a directory: \(parent)") }
        guard access(parent, W_OK | X_OK) == 0 else { throw TMTError("Output directory for \(option) is not writable: \(parent)") }
        if manager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            throw TMTError("Output path for \(option) is a directory: \(url.path)")
        }
    }

    private static func writeProgress(_ message: String) {
        try? FileHandle.standardError.write(contentsOf: Data(("targeted-mutation-swift: " + Reporting.safe(message) + "\n").utf8))
    }

    private static func writeBaselineWithLock(to destination: URL,
                                              report: Report,
                                              preservingReasons: [String: String],
                                              preservingEntries: [String: BaselineEntry],
                                              isScoped: Bool,
                                              defaultProfileOnly: Bool,
                                              replace: Bool) throws -> Reporting.BaselineWriteResult? {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let dirFD = open(parent.path, O_RDONLY | O_CLOEXEC)
        guard dirFD >= 0 else { throw TMTError("Could not open baseline directory for locking: \(parent.path)") }
        defer { close(dirFD) }
        guard flock(dirFD, LOCK_EX) == 0 else {
            throw TMTError("Could not lock baseline directory: \(parent.path)")
        }
        defer { _ = flock(dirFD, LOCK_UN) }
        guard !Interruptions.requested else { return nil }
        let latestExisting: [BaselineEntry]
        if FileManager.default.fileExists(atPath: destination.path) {
            latestExisting = try Reporting.baselineEntries(from: destination)
        } else {
            latestExisting = []
        }
        let written = try Reporting.mergedBaseline(
            report,
            existingEntries: latestExisting,
            preservingReasons: preservingReasons,
            preservingEntries: preservingEntries,
            isScoped: isScoped,
            defaultProfileOnly: defaultProfileOnly,
            replace: replace
        )
        guard !Interruptions.requested else { return nil }
        try written.data.write(to: destination, options: .atomic)
        return written
    }

    static let help = """
    targeted-mutation-swift \(version)

    USAGE
      targeted-mutation-swift [analyze|list] [PROJECT] [OPTIONS]
      targeted-mutation-swift explain <ID|FILE:LINE[:COL]> [--from FILE]

    ANALYSIS
      --list                           Preview selected candidates without building or running tests
      --list-rules                     Print every rule with its profile, group, and an example, then exit
      --full                           Use the full syntax mutation catalogue
                                       (default: the targeted profile with comparison, logical, arithmetic,
                                       min/max, order, collection, optional, guard, and catch rules)
      --source-only                    Build each full-catalogue edit in isolation
      --rule RULE                      Keep only this rule (repeatable). For comparisons only, pass
                                       --rule comparison-boundary --rule comparison-negation
                                       --rule integer-threshold --rule comparison-margin
      --exclude-rule RULE              Exclude this rule (repeatable; supports string-empty:messages)
      --candidate ID                   Replay a candidate from list or a report (repeatable)
      --lines FILE[:LINE[-LINE]]       Restrict edits to project-relative lines (repeatable)
      --replay-survivors PATH          Reevaluate survivors from a JSON or JSONL report
      --allow-stale-survivors          Skip stale replay IDs and evaluate remaining valid candidates
      --fail-on-empty                  Exit 1 when no mutation candidates are selected
      --config PATH                    Load defaults from a .toml or .json file
      --no-config                      Disable automatic tmt.toml / tmt.json discovery
      --progress                       Print campaign progress and ETA to stderr

    EXECUTION (the default skips unreached sites and proven input gaps,
               then replays remaining variants in one instrumented build)
      --deterministic                  Extend input-gap pruning to eligible full-profile edits
      --conventional                   Disable pruning and confirm partial traces with source edits
      --per-test-reachability          Probe per-test reachability and narrow replays to reached tests
      --assume-standard-integer-operators
                                      Enable fixed-width Int boundary suggestions from observations
      --audit                          Cross-check shared results with exact source mutants
      --audit-ignores                  Evaluate tmt:ignore-suppressed mutations and warn on killable ones
      --filter PATTERN, --test PATTERN SwiftPM regex or Xcode test identifier (repeatable)
                                       Xcode examples: Target/Suite/testMethod() (Swift Testing),
                                       Target/Suite/testMethod(_:) (parameterized),
                                       Target/TestCase/testMethod (XCTest)
      --skip-filter PATTERN            Exclude matching tests (repeatable; SwiftPM --skip / Xcode -skip-testing:)
      --include PATH / --exclude PATH  Select source paths relative to PROJECT (existing files/dirs match literally; otherwise glob)
      --workspace-root PATH            Snapshot this root for workspace-local dependencies
      --xcode PATH --scheme NAME       Use a project-relative .xcodeproj or .xcworkspace
      --destination DESTINATION        Xcode destination (default platform=macOS)
      --swift PATH                     SwiftPM driver (or TMT_SWIFT_DRIVER)
      --swift-build-system SYSTEM      SwiftPM build system override
      --jobs N, -j N                   Total build concurrency (1..64)
      --workers N, -w N                Parallel candidate evaluation workers (1..16; clones Xcode Simulators automatically)
      --skip-siblings MODE             Skip remaining siblings after a survivor: off|expression|statement (incompatible with --min-score)
      --timeout SECONDS                Test timeout (baseline default 120s; mutant replays default adaptive 5s + 5x baseline, capped at 120s)
      --timeout-as-killed              Count mutant test timeouts as killed instead of incomplete (build/baseline timeouts stay unaffected)
      --build-timeout SECONDS          Build timeout (default 600)
      --kill-grace SECONDS             SIGTERM grace period before SIGKILL on timeout/interrupt (default 0, range 0..300)
      --after-abnormal-exit CMD        Shell command to run after a test process times out, crashes, or exits by signal
      --after-failed-trial CMD         Shell command to run after any non-passing test trial (receives TMT_TRIAL_OUTCOME)
      --build-cache PATH               Reuse isolated SwiftPM or Xcode baseline build artifacts
      --build-log PATH                 Save build command output to PATH

    CI
      --since REV                      Analyze added and modified lines
      --undo-changes                   Add inverse edits for changed Git hunks
      --shard INDEX/TOTAL              Take one deterministic zero-based shard
      --baseline PATH                  Suppress findings from a prior JSON baseline
      --write-baseline PATH            Write observed survivors (merges out-of-scope entries when scoped)
      --replace-baseline               Replace an existing --write-baseline file instead of merging
      --checkpoint PATH [--resume]     Persist completed verdicts for identical inputs
      --checkpoint-reset-on-mismatch   Reset checkpoint and start fresh when fingerprint mismatches
      --report-only                    Render a report from an existing --checkpoint without building or running tests
      --format text|json|jsonl|sarif|markdown|html
                                       Select the primary report format
      --fail-on-gaps / --no-fail-on-gaps
                                       Exit 2 when unsuppressed gaps remain (default on without --min-score;
                                       an explicit choice also applies together with --min-score)
      --fail-on-unreached              Also exit 2 when unreached edits remain (they are not gaps by default)
      --min-score PERCENT              Require killed / (killed + gaps) >= PERCENT (0..100)
      --ignore-likely-equivalent       Exclude likely-equivalent gaps from exit code gating (keeps score & tally;
                                       unreached edits still count for --fail-on-unreached)
      --markdown-summary               Collapse Markdown per-file and findings tables in <details> blocks
      --out PATH                       Write the primary report atomically
      --emit-todos PATH                Write XCTest todo stubs for gaps and unreached edits (refuses overwrite; skips if none)
      --verbose, -v                    Include suppressed findings and expand unreached files in text output
      --<format>-out PATH              Also write text|json|jsonl|sarif|markdown|html to PATH
                                       (e.g. --json-out report.json --html-out report.html)
      --version                        Print the tool version

    EXIT  0 complete, 1 invalid invocation or baseline failure,
          2 complete but a gate failed (gaps, unreached edits, or score),
          3 incomplete, or no edit was killed and none is a gap.
    """
}
