import Foundation
internal import SwiftParser
internal import SwiftSyntax
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum OutputFormat: String, Sendable {
    case text, json, jsonl, sarif, markdown, html
}

extension Finding {
    /// A sibling skip has a suppression label but no verdict that can retire a baseline entry.
    var lacksVerdict: Bool { status.incomplete || isSiblingSkip }
}

public enum Reporting {
    public static func report(_ report: Report, as format: OutputFormat, verbose: Bool = false, markdownSummary: Bool = false) throws -> Data {
        switch format {
        case .json: return try json(report, pretty: true)
        case .jsonl:
            var output = try json(JSONLHeader(schema: report.schema, evaluation: report.evaluation,
                                             capabilities: report.capabilities,
                                             candidates: report.candidates, exitCode: report.exitCode,
                                             remainingGaps: report.remainingGaps,
                                             mutationScore: report.mutationScore, minScore: report.minScore,
                                             ignoreLikelyEquivalent: report.ignoreLikelyEquivalent,
                                             failOnGaps: report.failOnGaps,
                                             failOnUnreached: report.failOnUnreached ? true : nil,
                                             stats: report.stats, elapsedSeconds: report.elapsedSeconds, counts: report.counts))
            for item in report.findings { output.append(try json(item)) }
            return output
        case .sarif: return try sarif(report)
        case .markdown: return markdown(report, summary: markdownSummary)
        case .html: return html(report)
        case .text:
            var lines: [String] = []
            let byFile = Dictionary(grouping: report.findings, by: \.candidate.file)
            let aggregatedUnreachedFiles: Set<String>
            if !verbose {
                aggregatedUnreachedFiles = Set(byFile.compactMap { file, items in
                    (items.count >= 2 && items.allSatisfy { $0.status == .unreached }) ? file : nil
                })
            } else {
                aggregatedUnreachedFiles = []
            }
            var emittedAggregated: Set<String> = []
            for finding in report.findings {
                let item = finding.candidate
                if aggregatedUnreachedFiles.contains(item.file) {
                    if emittedAggregated.insert(item.file).inserted {
                        let count = byFile[item.file]?.count ?? 0
                        lines.append("Unreached file: \(safe(item.file)) (\(count) unreached edits; consider --exclude)")
                    }
                    continue
                }
                guard finding.status.undetected || finding.status.incomplete || (verbose && finding.status == .suppressed) else {
                    continue
                }
                lines.append("\(safe(item.file)):\(item.line):\(item.column) \(finding.status.rawValue) [\(finding.evidence)] \(item.rule) \(snippet(item.before)) → \(snippet(item.after)) [\(item.id)]")
                if let expr = item.expression, !expr.isEmpty {
                    lines.append("  Expression  \(safe(expr))")
                }
                if let route = finding.routeReason {
                    if route == "no-shared-schema", let reason = item.schemaIneligibleReason, !reason.isEmpty {
                        lines.append("  Source route  \(safe(route)) (\(safe(reason)))")
                    } else {
                        lines.append("  Source route  \(safe(route))")
                    }
                }
                if let detail = finding.detail, !detail.isEmpty { lines.append("  \(safe(String(detail.prefix(500))))") }
                if let reached = finding.reachedTests, !reached.isEmpty {
                    let sample = reached.prefix(10).map(safe).joined(separator: ", ")
                    let more = reached.count > 10 ? " (+\(reached.count - 10) more)" : ""
                    lines.append("  Reached by  \(sample)\(more)")
                }
                if finding.status.undetected, let equiv = item.likelyEquivalent, !equiv.isEmpty {
                    lines.append("  Likely equivalent  \(safe(equiv))")
                    if let hint = item.ignoreComment() {
                        lines.append("  Ignore hint  \(safe(hint))")
                    }
                } else if finding.status.undetected, let suggestion = item.suggestion {
                    lines.append("  Suggested test  \(safe(suggestion))")
                }
            }
            if byFile.count >= 2 {
                lines.append("Per-file summary:")
                for file in byFile.keys.sorted() {
                    let items = byFile[file] ?? []
                    let killed = items.count { $0.status == .killed }
                    let gaps = items.count { $0.status.gap }
                    let incomplete = items.count { $0.status.incomplete }
                    let suppressed = items.count { $0.status == .suppressed }
                    let unreached = items.count { $0.status == .unreached }
                    lines.append("  \(safe(file))  total=\(items.count) killed=\(killed) gaps=\(gaps) incomplete=\(incomplete) suppressed=\(suppressed) unreached=\(unreached)")
                }
            }
            let counts = report.counts.keys.sorted().map { "\($0)=\(report.counts[$0, default: 0])" }.joined(separator: " ")
            var summaryLine = "\(report.candidates) candidates in \(String(format: "%.3f", report.elapsedSeconds))s  \(counts)"
            if report.likelyEquivalentGaps > 0 {
                summaryLine += " (\(report.likelyEquivalentGaps) likely-equivalent)"
            }
            if report.mutationScore != nil || !scoreQualifiers(report).isEmpty {
                let incomplete = report.findings.count { $0.status.incomplete }
                summaryLine += "  score " + scoreSummary(report, incomplete: incomplete)
            }
            lines.append(summaryLine)
            lines.append(remainingGapsLine(report))
            if report.judgedNothing {
                let advice = report.findings.contains { $0.status == .unreached }
                    ? "Check the test filter and the test command."
                    : "The compiler rejected every evaluated edit, so no test ran against one. Select a scope or rules with edits that compile."
                lines.append("Nothing judged: \(judgedNothingReason). \(advice)")
            }
            if report.candidates == 0, let reason = report.stats.emptyScopeReason {
                lines.append("No candidates selected: \(safe(reason))")
            }
            if let stale = report.stats.staleReplayIDs, !stale.isEmpty {
                lines.append("Skipped stale replay candidates \(stale.count)")
            }
            if let skipReason = report.stats.baselineSkippedReason {
                lines.append("Baseline skipped (\(safe(skipReason)))")
            }
            lines.append("Builds \(report.stats.builds), binary replays \(report.stats.mutationReplays), source runs \(report.stats.sourceRuns), resumed \(report.stats.resumed)")
            if let narrowed = report.stats.narrowedReplays, narrowed > 0 { lines.append("Narrowed test replays \(narrowed)") }
            if let reused = report.stats.reusedEdits { lines.append("Identical edits reused \(reused)") }
            if let cache = report.stats.buildCache {
                let suffix = report.stats.buildCacheDetail.map { " (\(safe($0)))" } ?? ""
                lines.append("Baseline build cache \(cache)\(suffix)")
            }
            if let timing = report.stats.timing, !timing.isEmpty {
                let phases = timing.sorted(by: { $0.key < $1.key }).map {
                    "\($0.key) \(String(format: "%.3f", $0.value.seconds))s (\($0.value.invocations))"
                }
                lines.append("Accumulated phase time  " + phases.joined(separator: "  "))
            }
            if let routes = report.stats.sourceRoutes, !routes.isEmpty {
                let reasons = routes.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
                lines.append("Source routes  " + reasons.joined(separator: " "))
            }
            if let ineligible = report.stats.schemaIneligibleReasons, !ineligible.isEmpty {
                let reasons = ineligible.sorted(by: { $0.key < $1.key }).map { "\($0.key)=\($0.value)" }
                lines.append("Schema ineligible  " + reasons.joined(separator: " "))
            }
            if let skipped = report.stats.siblingSkipped, skipped > 0 {
                lines.append("Sibling skipped \(skipped) (partial evaluation)")
            }
            if let failure = report.stats.baselineFailure {
                lines.append("Baseline failed: \(safe(failure))")
            }
            if report.stats.killGraceExited > 0 {
                lines.append("Kill-grace exits \(report.stats.killGraceExited)")
            }
            if report.stats.killGraceEscalations > 0 {
                lines.append("Kill-grace SIGKILL escalations \(report.stats.killGraceEscalations)")
            }
            if let hookRuns = report.stats.afterAbnormalExitRuns, hookRuns > 0 {
                lines.append("After-abnormal-exit hook runs \(hookRuns)")
            }
            if let failedHookRuns = report.stats.afterFailedTrialRuns, failedHookRuns > 0 {
                lines.append("After-failed-trial hook runs \(failedHookRuns)")
            }
            if report.stats.interrupted == true || (report.stats.unevaluated ?? 0) > 0 {
                let uneval = report.stats.unevaluated ?? 0
                let label = report.stats.interrupted == true ? "Interrupted" : "Incomplete checkpoint report"
                lines.append("\(label): \(uneval) candidate(s) unevaluated")
            }
            if let warnings = report.stats.warnings, !warnings.isEmpty {
                for warning in warnings {
                    lines.append("Warning: \(safe(warning))")
                }
            }
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        }
    }

    public static func candidates(_ candidates: [Candidate], as format: OutputFormat) throws -> Data {
        switch format {
        case .text:
            let entries = candidates.map { "\(safe($0.file)):\($0.line):\($0.column) \($0.rule) \(snippet($0.before)) → \(snippet($0.after)) [\($0.id)]" }
            return Data((entries.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")).utf8)
        case .json: return try json(candidates, pretty: true)
        case .jsonl:
            var output = Data()
            for item in candidates { output.append(try json(item)) }
            return output
        case .markdown:
            var lines: [String] = ["# Mutation Candidates (\(candidates.count))", ""]
            if candidates.isEmpty {
                lines.append("No mutation candidates selected.")
            } else {
                lines.append("| Location | Rule | Edit | Expression | ID |")
                lines.append("| --- | --- | --- | --- | --- |")
                for c in candidates {
                    let loc = mdCode("\(c.file):\(c.line):\(c.column)")
                    let edit = "\(mdCode(snippet(c.before))) → \(mdCode(snippet(c.after)))"
                    let expr = c.expression.map { mdCode($0) } ?? ""
                    lines.append("| \(loc) | \(mdCode(c.rule)) | \(edit) | \(expr) | \(mdCode(c.id)) |")
                }
            }
            return Data((lines.joined(separator: "\n") + "\n").utf8)
        case .sarif, .html: throw TMTError("\(format.rawValue.uppercased()) requires evaluated findings")
        }
    }

    static func snippet(_ text: String, maxChars: Int = 80) -> String {
        let cleaned = safe(text).trimmingCharacters(in: .whitespaces)
        guard cleaned.count > maxChars else { return cleaned }
        let limit = max(1, maxChars - 3)
        return String(cleaned.prefix(limit)) + "..."
    }

    public static func replayIDs(_ data: Data) throws -> Set<String> {
        Set(try replayCandidates(data).map(\.id))
    }

    public static func replayCandidates(_ data: Data) throws -> [ReplayCandidateSummary] {
        let decoder = JSONDecoder()
        let entries: [ReplayEntry]
        if let report = try? decoder.decode(ReplayReport.self, from: data) {
            guard report.schema == 1 else { throw TMTError("Unsupported mutation report schema") }
            guard report.evaluation != "baseline-failed" else {
                throw TMTError("Previous mutation report failed baseline validation (baseline-failed) and cannot be replayed")
            }
            guard report.candidates == report.findings.count else {
                throw TMTError("Previous mutation report has an inconsistent candidate count")
            }
            entries = report.findings
        } else {
            let lines = data.split(separator: 10).filter { $0.contains { ![9, 13, 32].contains($0) } }
            guard let first = lines.first,
                  let header = try? decoder.decode(ReplayHeader.self, from: Data(first)),
                  header.schema == 1 else {
                throw TMTError("Expected a complete schema 1 JSON or JSONL mutation report")
            }
            guard header.evaluation != "baseline-failed", header.exitCode != 1 else {
                throw TMTError("Previous mutation report failed baseline validation (baseline-failed) and cannot be replayed")
            }
            guard header.candidates == lines.count - 1 else {
                throw TMTError("Expected a complete schema 1 JSON or JSONL mutation report")
            }
            do { entries = try lines.dropFirst().map { try decoder.decode(ReplayEntry.self, from: Data($0)) } }
            catch { throw TMTError("Invalid finding in previous mutation report") }
        }
        var ids: Set<String> = []
        var gaps: [ReplayCandidateSummary] = []
        for entry in entries {
            guard !entry.candidate.id.isEmpty, ids.insert(entry.candidate.id).inserted else {
                throw TMTError("Previous mutation report contains empty or duplicate IDs")
            }
            if entry.status.undetected {
                let c = entry.candidate
                gaps.append(ReplayCandidateSummary(id: c.id, file: c.file, line: c.line,
                                                   rule: c.rule, before: c.before, after: c.after))
            }
        }
        return gaps
    }

    private static let judgedNothingReason = "no edit was killed and none is a gap"

    /// The gate values that qualify the reported score.
    private static func scoreQualifiers(_ report: Report) -> [String] {
        var qualifiers: [String] = []
        if report.ignoreLikelyEquivalent == true, report.likelyEquivalentGaps > 0 || report.minScore != nil {
            qualifiers.append("gate " + (report.gatedMutationScore.map { String(format: "%.1f%%", $0) } ?? "N/A"))
        }
        if let minScore = report.minScore { qualifiers.append(String(format: "min %.1f%%", minScore)) }
        return qualifiers
    }

    private static func scoreSummary(_ report: Report, incomplete: Int = 0) -> String {
        let score = report.mutationScore.map { String(format: "%.1f%%", $0) } ?? "N/A"
        let qualifiers = scoreQualifiers(report) + (incomplete > 0 ? ["\(incomplete) incomplete"] : [])
        return qualifiers.isEmpty ? score : "\(score) (\(qualifiers.joined(separator: ", ")))"
    }

    private static func acceptingOptions(_ report: Report) -> String? {
        let options = report.gapAcceptingOptions
        guard let last = options.last else { return nil }
        return options.count == 1 ? last : options.dropLast().joined(separator: ", ") + " and " + last
    }

    /// States the result of the gates and what decided it, for reports that are read without the exit code.
    private static func gateSummary(_ report: Report) -> String {
        switch report.exitCode {
        case 0: "passed (exit 0)" + (acceptingOptions(report).map { ": gaps accepted by \($0)" } ?? "")
        case 1: "baseline failed (exit 1)"
        case 2: "failed (exit 2): " + report.failedGates.joined(separator: ", ")
        default: "incomplete (exit 3)" + (report.judgedNothing ? ": \(judgedNothingReason)" : "")
        }
    }

    /// Always printed, so a passing gate never hides what is still undetected.
    private static func remainingGapsLine(_ report: Report) -> String {
        var line = "Remaining gaps \(report.remainingGaps)"
        if let options = acceptingOptions(report) { line += " (accepted by \(options))" }
        let unreached = report.findings.count { $0.status == .unreached }
        if unreached > 0 {
            line += ", unreached \(unreached)"
            if report.exitCode == 0 { line += " (accepted without --fail-on-unreached)" }
        }
        return line
    }

    private struct JSONLHeader: Encodable {
        let schema: Int
        let evaluation: String
        let capabilities: ReportCapabilities?
        let candidates: Int
        let exitCode: Int32
        let remainingGaps: Int
        let mutationScore: Double?
        let minScore: Double?
        let ignoreLikelyEquivalent: Bool?
        let failOnGaps: Bool?
        let failOnUnreached: Bool?
        let stats: RunStats
        let elapsedSeconds: Double
        let counts: [String: Int]
    }

    private struct ReplayReport: Decodable {
        let schema: Int
        let evaluation: String?
        let candidates: Int
        let findings: [ReplayEntry]
    }

    private struct ReplayHeader: Decodable {
        let schema: Int
        let evaluation: String?
        let candidates: Int
        let exitCode: Int32
        private enum CodingKeys: String, CodingKey { case schema, evaluation, candidates, exitCode, findings }

        init(from decoder: any Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            guard !keys.contains(.findings) else {
                throw TMTError("JSONL header must not contain findings")
            }
            schema = try keys.decode(Int.self, forKey: .schema)
            evaluation = try keys.decodeIfPresent(String.self, forKey: .evaluation)
            candidates = try keys.decode(Int.self, forKey: .candidates)
            exitCode = try keys.decode(Int32.self, forKey: .exitCode)
        }
    }

    private struct ReplayEntry: Decodable {
        struct Identity: Decodable {
            let id: String
            let file: String?
            let line: Int?
            let rule: String?
            let before: String?
            let after: String?
        }
        let candidate: Identity
        let status: Verdict
    }

    public static func baseline(from url: URL) throws -> Set<String> {
        Set(try baselineReasons(from: url).keys)
    }

    public static func baselineReasons(from url: URL) throws -> [String: String] {
        let content = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([String].self, from: content) {
            var map: [String: String] = [:]
            for id in list {
                guard !id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                map[id] = ""
            }
            return map
        }
        if let doc = try? decoder.decode(BaselineDocumentInput.self, from: content) {
            guard doc.schema == 1 else { throw TMTError("Unsupported baseline schema: \(doc.schema)") }
            var map: [String: String] = [:]
            for entry in doc.entries {
                guard !entry.id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                let reason = (entry.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if map[entry.id]?.isEmpty ?? true { map[entry.id] = reason }
            }
            return map
        }
        if let entries = try? decoder.decode([BaselineEntryInput].self, from: content) {
            var map: [String: String] = [:]
            for entry in entries {
                guard !entry.id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                let reason = (entry.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if map[entry.id]?.isEmpty ?? true { map[entry.id] = reason }
            }
            return map
        }
        let decoded = try decoder.decode(Report.self, from: content)
        var map: [String: String] = [:]
        for finding in decoded.findings where finding.status.undetected || finding.evidence == "baseline" {
            map[finding.candidate.id] = ""
        }
        return map
    }

    private struct BaselineDocumentEntryInput: Decodable {
        let id: String
        let file: String
        let line: Int
        let rule: String
        let before: String
        let after: String
        let reason: String?
        let comparison: String?
    }

    private struct BaselineDocumentInput: Decodable {
        let schema: Int
        let entries: [BaselineDocumentEntryInput]
    }

    private struct BaselineEntryInput: Decodable {
        let id: String
        let file: String?
        let line: Int?
        let rule: String?
        let before: String?
        let after: String?
        let reason: String?
        let comparison: String?
    }

    public struct BaselineWriteResult: Sendable {
        public let data: Data
        public let total: Int
        public let preservedOutOfScope: Int
        public let added: Int
        public let removed: Int
    }

    public static func baselineEntries(from url: URL) throws -> [BaselineEntry] {
        let content = try Data(contentsOf: url)
        let decoder = JSONDecoder()
        if let list = try? decoder.decode([String].self, from: content) {
            var seen: Set<String> = []
            var entries: [BaselineEntry] = []
            for id in list {
                guard !id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                if seen.insert(id).inserted {
                    entries.append(BaselineEntry(id: id, file: "", line: 0, rule: "", before: "", after: "",
                                                 reason: "", comparison: nil, metadataFields: nil))
                }
            }
            return entries
        }
        if let doc = try? decoder.decode(BaselineDocumentInput.self, from: content) {
            guard doc.schema == 1 else { throw TMTError("Unsupported baseline schema: \(doc.schema)") }
            var byID: [String: BaselineEntry] = [:]
            for entry in doc.entries {
                guard !entry.id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                let reason = (entry.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if byID[entry.id] == nil || (byID[entry.id]?.reason.isEmpty == true && !reason.isEmpty) {
                    let fields = BaselineEntry.inferredMetadataFields(
                        file: entry.file, rule: entry.rule, before: entry.before,
                        after: entry.after, comparison: entry.comparison
                    )
                    byID[entry.id] = BaselineEntry(id: entry.id, file: entry.file, line: entry.line,
                                                   rule: entry.rule, before: entry.before, after: entry.after,
                                                   reason: reason, comparison: entry.comparison, metadataFields: fields)
                }
            }
            return byID.values.sorted { ($0.file, $0.line, $0.rule, $0.id) < ($1.file, $1.line, $1.rule, $1.id) }
        }
        if let entries = try? decoder.decode([BaselineEntryInput].self, from: content) {
            var byID: [String: BaselineEntry] = [:]
            for entry in entries {
                guard !entry.id.isEmpty else { throw TMTError("Baseline contains an empty candidate ID") }
                let reason = (entry.reason ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if byID[entry.id] == nil || (byID[entry.id]?.reason.isEmpty == true && !reason.isEmpty) {
                    var fields: Set<String> = []
                    if entry.file != nil { fields.insert("file") }
                    if entry.rule != nil { fields.insert("rule") }
                    if entry.before != nil { fields.insert("before") }
                    if entry.after != nil { fields.insert("after") }
                    if entry.comparison != nil { fields.insert("comparison") }
                    byID[entry.id] = BaselineEntry(id: entry.id,
                                                   file: entry.file ?? "",
                                                   line: entry.line ?? 0,
                                                   rule: entry.rule ?? "",
                                                   before: entry.before ?? "",
                                                   after: entry.after ?? "",
                                                   reason: reason,
                                                   comparison: entry.comparison,
                                                   metadataFields: fields.isEmpty ? nil : fields)
                }
            }
            return byID.values.sorted { ($0.file, $0.line, $0.rule, $0.id) < ($1.file, $1.line, $1.rule, $1.id) }
        }
        let decoded = try decoder.decode(Report.self, from: content)
        var byID: [String: BaselineEntry] = [:]
        for finding in decoded.findings where finding.status.undetected || finding.evidence == "baseline" {
            let c = finding.candidate
            var fields: Set<String> = ["file", "rule", "before", "after"]
            if c.expression != nil { fields.insert("comparison") }
            byID[c.id] = BaselineEntry(id: c.id, file: c.file, line: c.line, rule: c.rule,
                                       before: c.before, after: c.after, reason: "",
                                       comparison: c.expression.map(normalizeComparisonExpression),
                                       metadataFields: fields)
        }
        return byID.values.sorted { ($0.file, $0.line, $0.rule, $0.id) < ($1.file, $1.line, $1.rule, $1.id) }
    }

    public static func mergedBaseline(_ report: Report,
                                      existingEntries: [BaselineEntry],
                                      preservingReasons existingReasons: [String: String] = [:],
                                      preservingEntries: [String: BaselineEntry] = [:],
                                      isScoped: Bool,
                                      defaultProfileOnly: Bool = false,
                                      replace: Bool = false) throws -> BaselineWriteResult {
        if !replace && !isScoped && report.candidates == 0 && !existingEntries.isEmpty {
            throw TMTError("Refusing to clear \(existingEntries.count) existing baseline entries from a 0-candidate run. Pass --replace-baseline to replace the baseline.")
        }
        var reasons = existingReasons
        for entry in existingEntries where !entry.reason.isEmpty {
            reasons[entry.id] = entry.reason
        }
        let existingByID = Dictionary(existingEntries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let referenceEntries = preservingEntries.merging(existingByID) { _, latest in latest }
        var completedIDs: Set<String> = []
        var incompleteIDs: Set<String> = []
        var migratedLegacyIDs: Set<String> = []
        for finding in report.findings {
            if finding.lacksVerdict {
                incompleteIDs.insert(finding.candidate.id)
                if let legacy = finding.candidate.legacyID { incompleteIDs.insert(legacy) }
                continue
            }
            completedIDs.insert(finding.candidate.id)
            let c = finding.candidate
            if let legacyID = c.legacyID,
               let legacyEntry = referenceEntries[legacyID],
               Campaign.legacyBaselineMigrationError(candidate: c, entry: legacyEntry) == nil {
                migratedLegacyIDs.insert(legacyID)
            }
        }
        let existingIDs = Set(existingEntries.map(\.id))
        var byID: [String: BaselineEntry] = [:]
        var preservedOutOfScope = 0
        if !replace {
            for entry in existingEntries {
                if migratedLegacyIDs.contains(entry.id) { continue }
                let keepIncomplete = incompleteIDs.contains(entry.id)
                let keepScoped = isScoped && !completedIDs.contains(entry.id)
                // A default run does not list every edit of a partly targeted rule, so an entry it did not judge may still be a gap under `--full`.
                let judgedByDefaultProfile = Scanner.defaultRules.contains(entry.rule) && !Scanner.partlyDefaultRules.contains(entry.rule)
                let keepOtherProfile = defaultProfileOnly && !judgedByDefaultProfile && !completedIDs.contains(entry.id)
                if keepIncomplete || keepScoped || keepOtherProfile {
                    let reason = reasons[entry.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? entry.reason
                    byID[entry.id] = BaselineEntry(id: entry.id, file: entry.file, line: entry.line,
                                                   rule: entry.rule, before: entry.before, after: entry.after,
                                                   reason: reason, comparison: entry.comparison,
                                                   metadataFields: entry.metadataFields)
                    preservedOutOfScope += 1
                }
            }
        }
        for finding in report.findings where finding.status.undetected || finding.evidence == "baseline" {
            let c = finding.candidate
            let reason: String
            if let referenceEntry = referenceEntries[c.id],
               Campaign.baselineMetadataMismatch(candidate: c, entry: referenceEntry) != nil {
                reason = ""
            } else if let direct = reasons[c.id]?.trimmingCharacters(in: .whitespacesAndNewlines), !direct.isEmpty {
                reason = direct
            } else if let legacyID = c.legacyID,
                      let legacyEntry = referenceEntries[legacyID],
                      Campaign.legacyBaselineMigrationError(candidate: c, entry: legacyEntry) == nil {
                reason = (reasons[legacyID] ?? legacyEntry.reason).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                reason = ""
            }
            byID[c.id] = BaselineEntry(id: c.id, file: c.file, line: c.line, rule: c.rule,
                                       before: c.before, after: c.after, reason: reason,
                                       comparison: c.expression.map(normalizeComparisonExpression))
        }
        let sorted = byID.values.sorted { ($0.file, $0.line, $0.rule, $0.id) < ($1.file, $1.line, $1.rule, $1.id) }
        let finalIDs = Set(sorted.map(\.id))
        let added = finalIDs.subtracting(existingIDs).count
        let removed = existingIDs.subtracting(finalIDs).count
        let data = try json(BaselineDocument(schema: 1, entries: sorted), pretty: true)
        return BaselineWriteResult(data: data, total: sorted.count,
                                   preservedOutOfScope: preservedOutOfScope, added: added, removed: removed)
    }

    public static func baseline(_ report: Report, preservingReasons existing: [String: String] = [:]) throws -> Data {
        let entries = report.findings
            .filter { $0.status.undetected || $0.evidence == "baseline" }
            .sorted {
                let a = $0.candidate, b = $1.candidate
                return (a.file, a.line, a.rule, a.id) < (b.file, b.line, b.rule, b.id)
            }
            .map { finding in
                let c = finding.candidate
                let reason = existing[c.id]?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                return BaselineEntry(id: c.id, file: c.file, line: c.line, rule: c.rule,
                                     before: c.before, after: c.after, reason: reason,
                                     comparison: c.expression.map(normalizeComparisonExpression))
            }
        return try json(BaselineDocument(schema: 1, entries: entries), pretty: true)
    }

    /// Normalizes whitespace outside Swift string and regex literals using SwiftParser
    /// while preserving literal contents (including raw/multiline strings, interpolations, and regexes) verbatim.
    public static func normalizeComparisonExpression(_ input: String) -> String {
        let tree = Parser.parse(source: input)
        var out = ""
        out.reserveCapacity(input.count)
        var pendingSpace = false
        var pendingNewline = false

        func flushSeparator() {
            if pendingNewline && !out.isEmpty {
                out.append("\n")
            } else if pendingSpace && !out.isEmpty {
                out.append(" ")
            }
            pendingSpace = false
            pendingNewline = false
        }

        func processTrivia(_ trivia: Trivia, preserveRaw: Bool = false) {
            if preserveRaw {
                out.append(trivia.description)
                return
            }
            for piece in trivia {
                switch piece {
                case .spaces, .tabs, .verticalTabs, .formfeeds:
                    pendingSpace = true
                case .newlines, .carriageReturns, .carriageReturnLineFeeds:
                    pendingSpace = true
                case .lineComment(let text), .docLineComment(let text):
                    flushSeparator()
                    out.append(text)
                    pendingNewline = true
                case .blockComment(let text), .docBlockComment(let text):
                    flushSeparator()
                    out.append(text)
                case .unexpectedText(let text):
                    flushSeparator()
                    out.append(text)
                default:
                    break
                }
            }
        }

        for token in tree.tokens(viewMode: .sourceAccurate) {
            var preserveLeading = false
            var preserveTrailing = false
            switch token.tokenKind {
            case .stringSegment:
                preserveLeading = true
                preserveTrailing = true
            case .multilineStringQuote:
                if let literal = token.parent?.as(StringLiteralExprSyntax.self) {
                    if token == literal.openingQuote {
                        preserveTrailing = true
                    } else if token == literal.closingQuote {
                        preserveLeading = true
                    }
                }
            default:
                break
            }
            processTrivia(token.leadingTrivia, preserveRaw: preserveLeading)
            if !token.text.isEmpty {
                flushSeparator()
                out.append(token.text)
            }
            processTrivia(token.trailingTrivia, preserveRaw: preserveTrailing)
        }
        return out
    }

    public static func safe(_ input: String) -> String {
        let stripped = input.replacingOccurrences(of: #"(?:\u001B\[|\u009B)[0-?]*[ -/]*[@-~]|(?:\u001B\]|\u009D)[^\u0007\u001B]*(?:\u0007|\u001B\\)|\u001B[@-_]"#,
                                                 with: "", options: .regularExpression)
        let runes = stripped.unicodeScalars.map { scalar -> String in
            switch scalar.value {
            case 0...31, 127...159, 0x2028...0x202E, 0x2066...0x2069: " "
            default: String(scalar)
            }
        }
        return runes.joined()
    }

    private static func json(_ value: some Encodable, pretty: Bool = false) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = pretty ? [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes] : [.sortedKeys, .withoutEscapingSlashes]
        var output = try encoder.encode(value)
        output.append(10)
        return output
    }

    static func sarifRelativeURI(_ rawPath: String) -> String? {
        let utf8 = Array(rawPath.utf8)
        guard !utf8.isEmpty else { return nil }
        guard !utf8.contains(0) else { return nil }
        guard utf8[0] != UInt8(ascii: "/") else { return nil }
        guard !utf8.contains(UInt8(ascii: "\\")) else { return nil }
        if utf8.count >= 2, utf8[1] == UInt8(ascii: ":"),
           ((utf8[0] >= UInt8(ascii: "A") && utf8[0] <= UInt8(ascii: "Z")) ||
            (utf8[0] >= UInt8(ascii: "a") && utf8[0] <= UInt8(ascii: "z"))) {
            return nil
        }
        let segments = utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        var encoded: [String] = []
        encoded.reserveCapacity(segments.count)
        for seg in segments {
            guard !seg.isEmpty else { return nil }
            if seg.count == 1 && seg[seg.startIndex] == UInt8(ascii: ".") { return nil }
            if seg.count == 2 && seg[seg.startIndex] == UInt8(ascii: ".") && seg[seg.index(after: seg.startIndex)] == UInt8(ascii: ".") {
                return nil
            }
            var out = ""
            out.reserveCapacity(seg.count)
            for byte in seg {
                let isUnencoded: Bool =
                    (byte >= 0x41 && byte <= 0x5A) || // A-Z
                    (byte >= 0x61 && byte <= 0x7A) || // a-z
                    (byte >= 0x30 && byte <= 0x39) || // 0-9
                    byte == 0x2D || byte == 0x2E || byte == 0x5F || byte == 0x7E || // - . _ ~
                    byte == 0x21 || byte == 0x27 || byte == 0x28 || byte == 0x29 || byte == 0x2A // ! ' ( ) *
                if isUnencoded {
                    out.append(Character(UnicodeScalar(byte)))
                } else {
                    out += String(format: "%%%02X", byte)
                }
            }
            encoded.append(out)
        }
        return encoded.joined(separator: "/")
    }

    private static func sarif(_ report: Report) throws -> Data {
        let items = report.findings.filter { $0.status.undetected || $0.status.incomplete }
        let rules = Set(items.map(\.candidate.rule)).sorted().map { ["id": $0, "shortDescription": ["text": $0]] as [String: Any] }
        let results: [[String: Any]] = items.map { result in
            let item = result.candidate
            var messageLines: [String] = [result.status.rawValue + "  " + item.before + " → " + item.after]
            if let expr = item.expression, !expr.isEmpty {
                messageLines.append("Expression: \(expr)")
            }
            if let detail = result.detail, !detail.isEmpty {
                messageLines.append(detail)
            }
            if let reached = result.reachedTests, !reached.isEmpty {
                let sample = reached.prefix(10).joined(separator: ", ")
                let more = reached.count > 10 ? " (+\(reached.count - 10) more)" : ""
                messageLines.append("Reached by: \(sample)\(more)")
            }
            if result.status.undetected, let equiv = item.likelyEquivalent, !equiv.isEmpty {
                messageLines.append("Likely equivalent: \(equiv)")
                if let hint = item.ignoreComment() {
                    messageLines.append("Ignore hint: \(hint)")
                }
            } else if let suggestion = item.suggestion, !suggestion.isEmpty {
                messageLines.append(suggestion)
            }
            var properties: [String: Any] = [
                "findingId": item.id,
                "status": result.status.rawValue,
                "evidence": result.evidence,
                "rule": item.rule,
                "before": item.before,
                "after": item.after
            ]
            if let expr = item.expression, !expr.isEmpty { properties["expression"] = expr }
            if let suggestion = item.suggestion, !suggestion.isEmpty { properties["suggestion"] = suggestion }
            if let equiv = item.likelyEquivalent, !equiv.isEmpty {
                properties["likelyEquivalent"] = equiv
                if result.status.undetected, let hint = item.ignoreComment() {
                    properties["ignoreHint"] = hint
                }
            }
            if let reached = result.reachedTests { properties["reachedTests"] = reached }
            if !result.failedTests.isEmpty { properties["failedTests"] = result.failedTests }
            if let route = result.routeReason, !route.isEmpty { properties["routeReason"] = route }
            if let owner = result.reusedFrom, !owner.isEmpty { properties["reusedFrom"] = owner }

            var entry: [String: Any] = [
                "ruleId": item.rule,
                "level": result.status.incomplete ? "error" : result.status == .unreached ? "note" : "warning",
                "message": ["text": messageLines.joined(separator: "\n")],
                "partialFingerprints": ["targetedMutationId/v1": item.id],
                "properties": properties
            ]
            if let uri = sarifRelativeURI(item.file) {
                var location: [String: Any] = [
                    "artifactLocation": ["uri": uri, "uriBaseId": "%SRCROOT%"]
                ]
                if item.line >= 1 {
                    var region: [String: Any] = ["startLine": item.line]
                    if item.utf16Column >= 1 { region["startColumn"] = item.utf16Column }
                    let hasValidEndLine = item.endLine >= item.line
                    if hasValidEndLine {
                        let validRange: Bool
                        if item.endLine > item.line {
                            validRange = true
                        } else if item.utf16Column >= 1 && item.endUTF16Column >= 1 {
                            validRange = item.endUTF16Column >= item.utf16Column
                        } else {
                            validRange = true
                        }
                        if validRange {
                            region["endLine"] = item.endLine
                            if item.endUTF16Column >= 1 && (item.endLine > item.line || item.utf16Column < 1 || item.endUTF16Column >= item.utf16Column) {
                                region["endColumn"] = item.endUTF16Column
                            }
                        }
                    }
                    location["region"] = region
                }
                entry["locations"] = [["physicalLocation": location]]
            }
            return entry
        }
        var invocation: [String: Any] = ["executionSuccessful": [0, 2].contains(report.exitCode),
                                         "exitCode": Int(report.exitCode), "exitCodeDescription": gateSummary(report)]
        var notifications: [[String: Any]] = []
        if let failure = report.stats.baselineFailure {
            notifications.append([
                "level": "error",
                "message": ["text": "Baseline failed: \(failure)"]
            ])
        }
        if let warnings = report.stats.warnings {
            for warning in warnings {
                notifications.append([
                    "level": "warning",
                    "message": ["text": safe(warning)]
                ])
            }
        }
        if !notifications.isEmpty {
            invocation["toolExecutionNotifications"] = notifications
        }
        let run: [String: Any] = [
            "tool": ["driver": ["name": "targeted-mutation-swift", "version": TMTVersion.current, "rules": rules]],
            "originalUriBaseIds": ["%SRCROOT%": ["description": ["text": "Project root"]]],
            "columnKind": "utf16CodeUnits", "results": results,
            "invocations": [invocation],
            "properties": ["evaluation": report.evaluation, "remainingGaps": report.remainingGaps]
        ]
        var data = try JSONSerialization.data(withJSONObject: ["version": "2.1.0",
            "$schema": "https://json.schemastore.org/sarif-2.1.0.json", "runs": [run]],
            options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        data.append(10)
        return data
    }

    private static func mdCell(_ text: String) -> String {
        var out = ""
        for ch in safe(text) {
            switch ch {
            case "\\": out += "\\\\"
            case "|": out += "\\|"
            case "`": out += "'"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "[": out += "\\["
            case "]": out += "\\]"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func mdCode(_ text: String) -> String {
        let cleaned = safe(text).replacingOccurrences(of: "|", with: "\\|")
        var maxRun = 0
        var currentRun = 0
        for ch in cleaned {
            if ch == "`" {
                currentRun += 1
                if currentRun > maxRun { maxRun = currentRun }
            } else {
                currentRun = 0
            }
        }
        let fence = String(repeating: "`", count: maxRun + 1)
        let needsSpace = cleaned.hasPrefix("`") || cleaned.hasSuffix("`") ||
            (cleaned.hasPrefix(" ") && cleaned.hasSuffix(" ") && !cleaned.trimmingCharacters(in: .whitespaces).isEmpty)
        return needsSpace ? "\(fence) \(cleaned) \(fence)" : "\(fence)\(cleaned)\(fence)"
    }

    private static func markdown(_ report: Report, summary: Bool = false) -> Data {
        var lines: [String] = ["# Targeted Mutation Testing Report", ""]
        lines.append("| Metric | Value |")
        lines.append("| --- | --- |")
        lines.append("| Evaluation | `\(mdCell(report.evaluation))` |")
        lines.append("| Gate | \(gateSummary(report)) |")
        lines.append("| Mutation score | \(scoreSummary(report)) |")
        lines.append("| Remaining gaps | \(report.remainingGaps) |")
        lines.append("| Candidates | \(report.candidates) |")
        lines.append("| Elapsed | \(String(format: "%.3f", report.elapsedSeconds))s |")
        if let skipReason = report.stats.baselineSkippedReason {
            lines.append("| Baseline | skipped (`\(mdCell(skipReason))`) |")
        }
        if report.stats.resumed > 0 {
            lines.append("| Resumed | \(report.stats.resumed) |")
        }
        lines.append("| Builds / Shared replays / Source runs | \(report.stats.builds) / \(report.stats.mutationReplays) / \(report.stats.sourceRuns) |")
        if report.likelyEquivalentGaps > 0 {
            lines.append("| Likely-equivalent gaps | \(report.likelyEquivalentGaps) |")
        }
        for key in report.counts.keys.sorted() {
            lines.append("| `\(key)` | \(report.counts[key, default: 0]) |")
        }
        if report.candidates == 0, let reason = report.stats.emptyScopeReason {
            lines.append("")
            lines.append("No candidates selected: \(mdCell(reason))")
        }
        if let stale = report.stats.staleReplayIDs, !stale.isEmpty {
            lines.append("")
            lines.append("Skipped stale replay candidates: \(stale.count)")
        }
        if report.stats.interrupted == true || (report.stats.unevaluated ?? 0) > 0 {
            let uneval = report.stats.unevaluated ?? 0
            let label = report.stats.interrupted == true ? "Interrupted" : "Incomplete checkpoint report"
            lines.append("")
            lines.append("> **\(label):** \(uneval) candidate(s) unevaluated.")
        }
        let byFile = Dictionary(grouping: report.findings, by: \.candidate.file)
        if byFile.count >= 2 {
            lines.append("")
            if summary {
                lines.append("<details>")
                lines.append("<summary>Per-File Summary (\(byFile.count) files)</summary>")
                lines.append("")
            } else {
                lines.append("## Per-File Summary")
                lines.append("")
            }
            lines.append("| File | Total | Killed | Gaps | Incomplete | Suppressed | Unreached |")
            lines.append("| --- | ---: | ---: | ---: | ---: | ---: | ---: |")
            for file in byFile.keys.sorted() {
                let items = byFile[file] ?? []
                let killed = items.count { $0.status == .killed }
                let gaps = items.count { $0.status.gap }
                let incomplete = items.count { $0.status.incomplete }
                let suppressed = items.count { $0.status == .suppressed }
                let unreached = items.count { $0.status == .unreached }
                lines.append("| `\(mdCell(file))` | \(items.count) | \(killed) | \(gaps) | \(incomplete) | \(suppressed) | \(unreached) |")
            }
            if summary {
                lines.append("")
                lines.append("</details>")
            }
        }
        let actionable = report.findings.filter { $0.status.undetected || $0.status.incomplete }
        lines.append("")
        if let failure = report.stats.baselineFailure {
            lines.append("## Baseline Failed")
            lines.append("")
            lines.append(mdCell(String(failure.prefix(500))))
        } else if actionable.isEmpty {
            if report.candidates == 0 {
                if report.stats.emptyScopeReason == nil {
                    lines.append("No mutation candidates were evaluated.")
                }
            } else if report.evaluation == "incomplete" {
                lines.append("Evaluation incomplete; see warnings or checkpoint details.")
            } else {
                lines.append("No unsuppressed test gaps or incomplete verdicts.")
            }
        } else {
            if summary {
                lines.append("<details>")
                lines.append("<summary>Findings (\(actionable.count))</summary>")
                lines.append("")
            } else {
                lines.append("## Findings (\(actionable.count))")
                lines.append("")
            }
            lines.append("| Location | Status | Rule | Edit | ID | Guidance / Detail |")
            lines.append("| --- | --- | --- | --- | --- | --- |")
            for f in actionable {
                let c = f.candidate
                let loc = mdCode("\(c.file):\(c.line):\(c.column)")
                let edit = "\(mdCode(snippet(c.before))) → \(mdCode(snippet(c.after)))"
                var notes: [String] = []
                if let expr = c.expression, !expr.isEmpty { notes.append("Expr: \(mdCode(expr))") }
                if let detail = f.detail, !detail.isEmpty { notes.append(mdCell(String(detail.prefix(200)))) }
                if let reached = f.reachedTests, !reached.isEmpty {
                    let sample = reached.prefix(3).map(mdCode).joined(separator: ", ")
                    let more = reached.count > 3 ? " (+\(reached.count - 3) more)" : ""
                    notes.append("Reached by: \(sample)\(more)")
                }
                if f.status.undetected, let equiv = c.likelyEquivalent, !equiv.isEmpty {
                    if let hint = c.ignoreComment() {
                        notes.append("Likely equivalent: \(mdCell(equiv)) (\(mdCode(hint)))")
                    } else {
                        notes.append("Likely equivalent: \(mdCell(equiv))")
                    }
                } else if f.status.undetected, let suggestion = c.suggestion {
                    notes.append(mdCell(suggestion))
                }
                lines.append("| \(loc) | `\(f.status.rawValue)` | \(mdCode(c.rule)) | \(edit) | \(mdCode(c.id)) | \(notes.joined(separator: " — ")) |")
            }
            if summary {
                lines.append("")
                lines.append("</details>")
            }
        }
        if let warnings = report.stats.warnings, !warnings.isEmpty {
            lines.append("")
            lines.append("## Warnings")
            lines.append("")
            for warning in warnings {
                lines.append("- \(mdCell(warning))")
            }
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    public static func decodeReport(_ data: Data) throws -> Report {
        let decoder = JSONDecoder()
        let report: Report
        if let full = try? decoder.decode(Report.self, from: data) {
            guard full.schema == 1 else {
                throw TMTError("Unsupported mutation report schema: \(full.schema)")
            }
            guard full.candidates == full.findings.count else {
                throw TMTError("Mutation report has an inconsistent candidate count (declared \(full.candidates), found \(full.findings.count))")
            }
            report = full
        } else {
            let lines = data.split(separator: 10).filter { $0.contains { ![9, 13, 32].contains($0) } }
            guard let first = lines.first,
                  let header = try? decoder.decode(JSONLHeaderInput.self, from: Data(first)),
                  header.schema == 1 else {
                throw TMTError("Expected a complete schema 1 JSON or JSONL mutation report")
            }
            guard header.candidates == lines.count - 1 else {
                throw TMTError("Mutation report JSONL is truncated or inconsistent (declared \(header.candidates), found \(lines.count - 1))")
            }
            let findings = try lines.dropFirst().map { try decoder.decode(Finding.self, from: Data($0)) }
            report = Report(findings: findings, stats: header.stats, elapsedSeconds: header.elapsedSeconds,
                            minScore: header.minScore, evaluation: header.evaluation,
                            ignoreLikelyEquivalent: header.ignoreLikelyEquivalent == true,
                            failOnGaps: header.failOnGaps, failOnUnreached: header.failOnUnreached ?? false,
                            capabilities: header.capabilities)
        }
        var seenIDs: Set<String> = []
        for finding in report.findings {
            guard !finding.candidate.id.isEmpty, seenIDs.insert(finding.candidate.id).inserted else {
                throw TMTError("Mutation report contains empty or duplicate candidate IDs")
            }
        }
        return report
    }

    public static func decodeExplainReport(_ data: Data) throws -> Report {
        do {
            return try decodeReport(data)
        } catch let reportError {
            let decoder = JSONDecoder()
            if let single = try? decoder.decode(Finding.self, from: data),
               !single.candidate.id.isEmpty {
                return Report(findings: [single], stats: RunStats(), elapsedSeconds: 0)
            }
            let lines = data.split(separator: 10).filter { $0.contains { ![9, 13, 32].contains($0) } }
            guard !lines.isEmpty else { throw reportError }
            var findings: [Finding] = []
            var seenIDs: Set<String> = []
            for line in lines {
                guard let finding = try? decoder.decode(Finding.self, from: Data(line)),
                      !finding.candidate.id.isEmpty,
                      seenIDs.insert(finding.candidate.id).inserted else {
                    throw reportError
                }
                findings.append(finding)
            }
            return Report(findings: findings, stats: RunStats(), elapsedSeconds: 0)
        }
    }

    private struct JSONLHeaderInput: Decodable {
        let schema: Int
        let evaluation: String?
        let capabilities: ReportCapabilities?
        let candidates: Int
        let minScore: Double?
        let ignoreLikelyEquivalent: Bool?
        let failOnGaps: Bool?
        let failOnUnreached: Bool?
        let stats: RunStats
        let elapsedSeconds: Double

        private enum CodingKeys: String, CodingKey {
            case schema, evaluation, capabilities, candidates, minScore, ignoreLikelyEquivalent, failOnGaps, failOnUnreached, stats, elapsedSeconds, findings
        }

        init(from decoder: any Decoder) throws {
            let keys = try decoder.container(keyedBy: CodingKeys.self)
            guard !keys.contains(.findings) else {
                throw TMTError("JSONL header must not contain findings")
            }
            schema = try keys.decode(Int.self, forKey: .schema)
            evaluation = try keys.decodeIfPresent(String.self, forKey: .evaluation)
            capabilities = try keys.decodeIfPresent(ReportCapabilities.self, forKey: .capabilities)
            candidates = try keys.decode(Int.self, forKey: .candidates)
            minScore = try keys.decodeIfPresent(Double.self, forKey: .minScore)
            ignoreLikelyEquivalent = try keys.decodeIfPresent(Bool.self, forKey: .ignoreLikelyEquivalent)
            failOnGaps = try keys.decodeIfPresent(Bool.self, forKey: .failOnGaps)
            failOnUnreached = try keys.decodeIfPresent(Bool.self, forKey: .failOnUnreached)
            stats = try keys.decode(RunStats.self, forKey: .stats)
            elapsedSeconds = try keys.decode(Double.self, forKey: .elapsedSeconds)
        }
    }

    private static func normalizeExplainPath(_ path: String) -> String {
        var normalized = path.replacingOccurrences(of: "\\", with: "/")
        while normalized.hasPrefix("./") {
            normalized.removeFirst(2)
        }
        return normalized
    }

    public static func explain(query: String, in report: Report) throws -> Data {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TMTError("explain requires a finding ID or file:line[:col] selector") }
        let normalizedQuery = normalizeExplainPath(trimmed)
        let matched: Finding
        if let exactID = report.findings.first(where: { $0.candidate.id == trimmed }) {
            matched = exactID
        } else {
            let rawExactSite = report.findings.filter {
                "\($0.candidate.file):\($0.candidate.line):\($0.candidate.column)" == trimmed
            }
            let exactSite = rawExactSite.isEmpty ? report.findings.filter {
                "\(normalizeExplainPath($0.candidate.file)):\($0.candidate.line):\($0.candidate.column)" == normalizedQuery
            } : rawExactSite
            if exactSite.count == 1 {
                matched = exactSite[0]
            } else if exactSite.count > 1 {
                let sample = exactSite.prefix(5).map { "\($0.candidate.id) (\($0.candidate.rule) \($0.candidate.before) → \($0.candidate.after))" }.joined(separator: ", ")
                throw TMTError("Multiple findings matched '\(trimmed)': \(sample). Specify the full finding ID.")
            } else {
                let rawLineMatches = report.findings.filter {
                    "\($0.candidate.file):\($0.candidate.line)" == trimmed
                }
                let lineMatches = rawLineMatches.isEmpty ? report.findings.filter {
                    "\(normalizeExplainPath($0.candidate.file)):\($0.candidate.line)" == normalizedQuery
                } : rawLineMatches
                if lineMatches.count == 1 {
                    matched = lineMatches[0]
                } else if lineMatches.count > 1 {
                    let sample = lineMatches.prefix(5).map { "\($0.candidate.id) (\($0.candidate.file):\($0.candidate.line):\($0.candidate.column) \($0.candidate.rule))" }.joined(separator: ", ")
                    throw TMTError("Multiple findings matched '\(trimmed)': \(sample). Specify file:line:col or finding ID.")
                } else {
                    let prefixMatches = report.findings.filter { $0.candidate.id.hasPrefix(trimmed) }
                    if prefixMatches.count == 1 {
                        matched = prefixMatches[0]
                    } else if prefixMatches.count > 1 {
                        let sample = prefixMatches.prefix(5).map(\.candidate.id).joined(separator: ", ")
                        throw TMTError("Ambiguous ID prefix '\(trimmed)' matched \(prefixMatches.count) findings: \(sample)")
                    } else {
                        throw TMTError("No finding matched '\(trimmed)' in report (\(report.findings.count) finding(s))")
                    }
                }
            }
        }
        let c = matched.candidate
        var lines: [String] = [
            "Finding \(safe(c.id))",
            "  Location: \(safe(c.file)):\(c.line):\(c.column)",
            "  Status: \(matched.status.rawValue) [\(safe(matched.evidence))]",
            "  Rule: \(safe(c.rule))",
            "  Edit: \(snippet(c.before, maxChars: 120)) → \(snippet(c.after, maxChars: 120))"
        ]
        if let expr = c.expression, !expr.isEmpty {
            lines.append("  Expression: \(safe(expr))")
        }
        if let route = matched.routeReason, !route.isEmpty {
            lines.append("  Source route: \(safe(route))")
        }
        if let owner = matched.reusedFrom, !owner.isEmpty {
            lines.append("  Reused from: \(safe(owner))")
        }
        if let detail = matched.detail, !detail.isEmpty {
            lines.append("  Detail: \(safe(detail))")
        }
        if let reached = matched.reachedTests, !reached.isEmpty {
            let sample = reached.prefix(10).map(safe).joined(separator: ", ")
            let more = reached.count > 10 ? " (+\(reached.count - 10) more)" : ""
            lines.append("  Reached tests (\(reached.count)): \(sample)\(more)")
        }
        if !matched.failedTests.isEmpty {
            let sample = matched.failedTests.prefix(10).map(safe).joined(separator: ", ")
            let more = matched.failedTests.count > 10 ? " (+\(matched.failedTests.count - 10) more)" : ""
            lines.append("  Failed tests (\(matched.failedTests.count)): \(sample)\(more)")
        }
        if let equiv = c.likelyEquivalent, !equiv.isEmpty {
            lines.append("  Likely equivalent: \(safe(equiv))")
        } else if let suggestion = c.suggestion, !suggestion.isEmpty {
            lines.append("  Suggested test: \(safe(suggestion))")
        }
        // An incomplete verdict is no evidence of equivalence, so it must not suggest silencing the candidate.
        if !matched.status.incomplete, let hint = c.ignoreComment() {
            lines.append("  Ignore hint: \(safe(hint))")
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }

    public static func emitTodos(from report: Report, to destination: URL) throws -> Int {
        let gaps = report.findings.filter { $0.status.undetected }
        guard !gaps.isEmpty else { return 0 }
        var linkInfo = stat()
        if lstat(destination.path, &linkInfo) == 0 {
            throw TMTError("Refusing to overwrite existing path for --emit-todos: \(destination.path)")
        }
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let fileStem = destination.deletingPathExtension().lastPathComponent
        let sanitizedFileStem = String(fileStem.map { $0.isLetter || $0.isNumber ? $0 : "_" })
        let classSuffix = sanitizedFileStem.isEmpty ? "Todos" : sanitizedFileStem
        let className = "TMTGeneratedTodoTests_\(classSuffix)"
        var lines: [String] = [
            "// Generated by targeted-mutation-swift --emit-todos",
            "import XCTest",
            "",
            "final class \(className): XCTestCase {"
        ]
        for (idx, finding) in gaps.enumerated() {
            let c = finding.candidate
            let num = String(format: "%03d", idx + 1)
            let stem = URL(fileURLWithPath: c.file).deletingPathExtension().lastPathComponent
            let sanitizedStem = String(stem.map { $0.isLetter || $0.isNumber ? $0 : "_" })
            let sanitizedRule = String(c.rule.map { $0.isLetter || $0.isNumber ? $0 : "_" })
            lines.append("    func testGap\(num)_\(sanitizedStem)_L\(c.line)_\(sanitizedRule)() throws {")
            lines.append("        // \(safe(c.file)):\(c.line):\(c.column) \(finding.status.rawValue) \(safe(c.rule)) \(snippet(c.before)) -> \(snippet(c.after)) [\(safe(c.id))]")
            if let expr = c.expression, !expr.isEmpty {
                lines.append("        // Expression: \(safe(expr))")
            }
            if let reached = finding.reachedTests, !reached.isEmpty {
                let sample = reached.prefix(10).map(safe).joined(separator: ", ")
                let more = reached.count > 10 ? " (+\(reached.count - 10) more)" : ""
                lines.append("        // Reached tests: \(sample)\(more)")
            }
            if let equiv = c.likelyEquivalent, !equiv.isEmpty {
                lines.append("        // Likely equivalent: \(safe(equiv))")
                if let hint = c.ignoreComment() {
                    lines.append("        // \(safe(hint))")
                }
            } else if let suggestion = c.suggestion, !suggestion.isEmpty {
                lines.append("        // Suggested test: \(safe(suggestion))")
            }
            let skipMessage = "TODO: cover \(safe(c.rule)) at \(safe(c.file)):\(c.line):\(c.column) [\(safe(c.id))]"
                .replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "\"", with: "\\\"")
            lines.append("        throw XCTSkip(\"\(skipMessage)\")")
            lines.append("    }")
            if idx + 1 < gaps.count { lines.append("") }
        }
        lines.append("}")
        let payload = Data((lines.joined(separator: "\n") + "\n").utf8)
        let bytes = Array(payload)
        // Write completely to a private temp file first, then publish via link() so partial writes never leave a file at destination
        // and existing files/symlinks are never overwritten.
        let tempURL = parent.appendingPathComponent(".tmt-todos-\(UUID().uuidString).tmp")
        let fd = open(tempURL.path, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW | O_CLOEXEC, 0o644)
        guard fd >= 0 else {
            throw TMTError("Could not create temporary file for --emit-todos in \(parent.path)")
        }
        defer { _ = unlink(tempURL.path) }
        var written = 0
        while written < bytes.count {
            let n = bytes.withUnsafeBytes { raw in
                write(fd, raw.baseAddress!.advanced(by: written), bytes.count - written)
            }
            if n < 0 {
                if errno == EINTR { continue }
                close(fd)
                throw TMTError("Failed writing --emit-todos file: \(destination.path)")
            }
            written += n
        }
        guard close(fd) == 0 else {
            throw TMTError("Failed closing temporary --emit-todos file: \(destination.path)")
        }
        if link(tempURL.path, destination.path) != 0 {
            if errno == EEXIST {
                throw TMTError("Refusing to overwrite existing path for --emit-todos: \(destination.path)")
            }
            throw TMTError("Could not publish --emit-todos file: \(destination.path)")
        }
        return gaps.count
    }

    private static func htmlEscape(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        for ch in text {
            switch ch {
            case "&": out += "&amp;"
            case "<": out += "&lt;"
            case ">": out += "&gt;"
            case "\"": out += "&quot;"
            case "'": out += "&#39;"
            default: out.append(ch)
            }
        }
        return out
    }

    private static func html(_ report: Report) -> Data {
        var rows = ""
        var unreachedCount = 0
        var incompleteCount = 0
        var killedCount = 0
        var otherCount = 0
        for f in report.findings {
            let c = f.candidate
            let status = f.status.rawValue
            let cls: String
            if f.status == .killed { cls = "killed"; killedCount += 1 }
            else if f.status.gap { cls = "gap" }
            else if f.status == .unreached { cls = "unreached"; unreachedCount += 1 }
            else if f.status.incomplete { cls = "incomplete"; incompleteCount += 1 }
            else { cls = "other"; otherCount += 1 }
            var noteParts: [String] = []
            if let detail = f.detail, !detail.isEmpty { noteParts.append(String(detail.prefix(300))) }
            if f.status.undetected, let equiv = c.likelyEquivalent, !equiv.isEmpty {
                if let hint = c.ignoreComment() {
                    noteParts.append("Likely equivalent: \(equiv) (\(hint))")
                } else {
                    noteParts.append("Likely equivalent: \(equiv)")
                }
            } else if f.status.undetected, let suggestion = c.suggestion, !suggestion.isEmpty {
                noteParts.append(suggestion)
            }
            let note = noteParts.joined(separator: " — ")
            rows += "<tr data-id=\"\(htmlEscape(c.id))\" data-status=\"\(htmlEscape(status))\" class=\"\(cls)\">" +
                "<td><code>\(htmlEscape(c.file)):\(c.line):\(c.column)</code><div class=\"id\"><code>\(htmlEscape(c.id))</code></div></td>" +
                "<td><span class=\"badge \(cls)\">\(htmlEscape(status))</span></td>" +
                "<td><code>\(htmlEscape(c.rule))</code></td>" +
                "<td><code>\(htmlEscape(c.before))</code> &rarr; <code>\(htmlEscape(c.after))</code></td>" +
                "<td>\(htmlEscape(note))</td></tr>\n"
        }
        let emptyDisplay = report.findings.isEmpty && report.stats.baselineFailure == nil ? "" : " style=\"display:none\""
        let otherOption = otherCount > 0 ? "\n        <option value=\"other\">Suppressed / Other (\(otherCount))</option>" : ""
        let unreachedOption = unreachedCount > 0 ? "\n        <option value=\"unreached\">Unreached only (\(unreachedCount))</option>" : ""
        let failureBanner: String
        if let failure = report.stats.baselineFailure {
            failureBanner = "<div class=\"banner-error\" role=\"alert\"><strong>Baseline failed:</strong> \(htmlEscape(String(failure.prefix(1000))))</div>\n"
        } else {
            failureBanner = ""
        }
        var extraCards = ""
        if let skipReason = report.stats.baselineSkippedReason {
            extraCards += "\n        <div class=\"card\"><h3>Baseline</h3><p>skipped (\(htmlEscape(skipReason)))</p></div>"
        }
        if report.stats.resumed > 0 {
            extraCards += "\n        <div class=\"card\"><h3>Resumed</h3><p>\(report.stats.resumed)</p></div>"
        }
        if report.likelyEquivalentGaps > 0 {
            extraCards += "\n        <div class=\"card\"><h3>Likely Equivalent</h3><p>\(report.likelyEquivalentGaps)</p></div>"
        }
        let doc = """
        <!DOCTYPE html>
        <html lang="en"><head><meta charset="utf-8"><title>targeted-mutation-swift report</title>
        <style>
        body{font-family:-apple-system,BlinkMacSystemFont,sans-serif;margin:24px;color:#1f2328;background:#fff}
        .cards{display:flex;gap:12px;flex-wrap:wrap;margin:16px 0}
        .card{border:1px solid #d0d7de;border-radius:8px;padding:12px 16px;min-width:140px}
        .card h3{margin:0 0 4px;font-size:12px;color:#57606a;text-transform:uppercase}
        .card p{margin:0;font-size:20px;font-weight:600}
        .banner-error{border:1px solid #cf222e;background:#ffebe9;color:#cf222e;border-radius:8px;padding:12px 16px;margin:16px 0;white-space:pre-wrap}
        table{border-collapse:collapse;width:100%;margin-top:16px;font-size:13px}
        th,td{border:1px solid #d0d7de;padding:8px;text-align:left;vertical-align:top}
        th{background:#f6f8fa}
        .badge{padding:2px 8px;border-radius:12px;font-weight:600;font-size:12px}
        .badge.killed{background:#dafbe1;color:#116329}
        .badge.gap{background:#fff8c5;color:#9a6700}
        .badge.unreached{background:#ddf4ff;color:#0969da}
        .badge.incomplete{background:#ffebe9;color:#cf222e}
        .badge.other{background:#eaeef2;color:#57606a}
        .id{margin-top:4px;font-size:11px;color:#57606a}
        .empty{text-align:center;color:#57606a;padding:24px 8px}
        </style></head><body>
        <h1>targeted-mutation-swift</h1>
        \(failureBanner)<div class="cards">
        <div class="card"><h3>Evaluation</h3><p>\(htmlEscape(report.evaluation))</p></div>
        <div class="card"><h3>Gate</h3><p>\(htmlEscape(gateSummary(report)))</p></div>
        <div class="card"><h3>Mutation Score</h3><p>\(htmlEscape(scoreSummary(report)))</p></div>
        <div class="card"><h3>Remaining Gaps</h3><p>\(report.remainingGaps)</p></div>
        <div class="card"><h3>Candidates</h3><p>\(report.candidates)</p></div>
        <div class="card"><h3>Elapsed</h3><p>\(String(format: "%.3f", report.elapsedSeconds))s</p></div>
        <div class="card"><h3>Builds / Replays / Source</h3><p>\(report.stats.builds) / \(report.stats.mutationReplays) / \(report.stats.sourceRuns)</p></div>\(extraCards)
        </div>
        <label>Filter: <select onchange="let n=0;for(const r of document.querySelectorAll('tbody tr[data-id]')){const v=!this.value||r.className===this.value;r.style.display=v?'':'none';if(v)n++}document.getElementById('tmt-empty-row').style.display=n?'none':''">
        <option value="">All (\(report.findings.count))</option>
        <option value="gap">Gaps only (\(report.remainingGaps))</option>\(unreachedOption)
        <option value="incomplete">Incomplete only (\(incompleteCount))</option>
        <option value="killed">Killed only (\(killedCount))</option>\(otherOption)
        </select></label>
        <table><thead><tr><th>Location</th><th>Status</th><th>Rule</th><th>Edit</th><th>Detail / Guidance</th></tr></thead>
        <tbody>
        \(rows)<tr id="tmt-empty-row"\(emptyDisplay)><td colspan="5" class="empty">No candidates match the selected filter.</td></tr>
        </tbody></table></body></html>
        """
        return Data((doc + "\n").utf8)
    }
}
