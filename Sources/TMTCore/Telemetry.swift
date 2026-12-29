import Foundation

public struct PhaseTiming: Codable, Sendable {
    public let seconds: Double
    public let invocations: Int
}

final class Telemetry: @unchecked Sendable {
    struct SourceEstimate {
        var candidates: Int
        let perCandidateSeconds: Double
        let parallelism: Int

        var seconds: Double {
            Telemetry.estimateDuration(candidates: candidates, perCandidateSeconds: perCandidateSeconds,
                                       parallelism: parallelism) ?? 0
        }
    }

    private let sink: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var timings: [String: PhaseTiming] = [:]
    private var completed: Set<String> = []
    private var total = 0
    private var evaluatedCount = 0
    private var mode = "evaluation"
    private var activeWorkers = 1
    private var phaseRemaining = 0
    private var source: SourceEstimate?
    private var averageSeconds: [String: Double] = [:]
    private var timeoutCount = 0
    private var timeoutSeconds: Double = 0
    private var selectionStarted: ContinuousClock.Instant?
    private var evaluationStarted: ContinuousClock.Instant?
    private var lastMessage: ContinuousClock.Instant?

    init(_ sink: (@Sendable (String) -> Void)?) { self.sink = sink }

    var hasSink: Bool { sink != nil }

    func phase(_ message: String) {
        guard let sink else { return }
        lock.lock()
        defer { lock.unlock() }
        sink(message)
    }

    func selected(_ count: Int, resumed: Int) {
        guard let sink else { return }
        lock.lock()
        defer { lock.unlock() }
        total = count
        completed.removeAll()
        averageSeconds.removeAll()
        activeWorkers = 1
        phaseRemaining = count
        source = nil
        lastMessage = nil
        evaluatedCount = 0
        timeoutCount = 0
        timeoutSeconds = 0
        selectionStarted = ContinuousClock.now
        evaluationStarted = nil
        sink("Selected \(count) candidates, \(resumed) resumed")
    }

    func beginEvaluation(mode: String? = nil, candidates: Int = 0, perCandidateSeconds: Double = 0,
                         parallelism: Int = 1, buildJobs: Int? = nil, source: SourceEstimate? = nil) {
        lock.lock()
        evaluationStarted = ContinuousClock.now
        evaluatedCount = 0
        self.mode = mode ?? "evaluation"
        activeWorkers = max(1, min(parallelism, candidates))
        // Only the baseline estimate is build-limited. Live samples include the wait for a slot.
        let workers = max(1, min(activeWorkers, buildJobs ?? activeWorkers))
        phaseRemaining = candidates
        self.source = source
        lastMessage = nil
        let activeSink = sink
        lock.unlock()
        guard let activeSink, let mode, candidates > 0 else { return }
        let candidateLabel = candidates == 1 ? "1 \(mode) candidate" : "\(candidates) \(mode) candidates"
        if let estimated = Self.estimateDuration(candidates: candidates, perCandidateSeconds: perCandidateSeconds, parallelism: workers) {
            let workerLabel = workers == 1 ? "1 worker" : "\(workers) workers"
            activeSink("Evaluating \(candidateLabel) (estimated ~\(Self.formatInitialETA(estimated)) from baseline, \(workerLabel))")
        } else {
            activeSink("Evaluating \(candidateLabel)")
        }
    }

    static func estimateDuration(candidates: Int, perCandidateSeconds: Double, parallelism: Int) -> Double? {
        guard candidates > 0, perCandidateSeconds.isFinite, perCandidateSeconds > 0 else { return nil }
        let workers = max(1, min(parallelism, candidates))
        return (perCandidateSeconds * Double(candidates)) / Double(workers)
    }

    static func formatInitialETA(_ seconds: Double) -> String {
        if seconds > 0, seconds < 1.0 { return "<1s" }
        return formatETA(seconds)
    }

    func workerFinished() {
        lock.lock()
        defer { lock.unlock() }
        activeWorkers = max(0, activeWorkers - 1)
    }

    func complete(_ finding: Finding, since started: ContinuousClock.Instant? = nil, countedForETA: Bool = true,
                  isAlias: Bool = false, now: ContinuousClock.Instant = .now) {
        guard let sink else { return }
        lock.lock()
        defer { lock.unlock() }
        guard completed.insert(finding.candidate.id).inserted else { return }
        // Aliases were removed before the phase began. Semantic cache hits were still queued.
        if !isAlias { phaseRemaining = max(0, phaseRemaining - 1) }
        let elapsedSeconds = started.map { Self.seconds($0.duration(to: now)) }
        if countedForETA, finding.reusedFrom == nil, !finding.isSiblingSkip, finding.evidence != "observed" {
            recordSample(elapsedSeconds)
        }
        let isTimeout = finding.status == .timeout ||
            ((finding.status == .killed || finding.status == .suppressed) && finding.failedTests == ["timeout"])
        if isTimeout && countedForETA && finding.reusedFrom == nil {
            timeoutCount += 1
            if let elapsedSeconds, elapsedSeconds.isFinite, elapsedSeconds >= 0 {
                timeoutSeconds += elapsedSeconds
            }
        }
        if completed.count < total, let lastMessage, lastMessage.duration(to: now) < .seconds(1) { return }
        lastMessage = now
        let candidate = finding.candidate
        let duration = elapsedSeconds.map { String(format: " in %.3fs", $0) } ?? ""
        let etaText = etaText(now: now)
        let timeoutText = timeoutCount > 0 ? " (timeouts: \(timeoutCount), \(Self.formatInitialETA(timeoutSeconds)))" : ""
        sink("Completed \(completed.count)/\(total) \(finding.status.rawValue) \(candidate.file):\(candidate.line) [\(candidate.id)]\(duration)\(etaText)\(timeoutText)")
    }

    /// A replay finished, but the candidate is still pending until its source run finishes.
    func moveToSource(since started: ContinuousClock.Instant, now: ContinuousClock.Instant = .now) {
        guard let sink else { return }
        lock.lock()
        defer { lock.unlock() }
        phaseRemaining = max(0, phaseRemaining - 1)
        source?.candidates += 1
        recordSample(Self.seconds(started.duration(to: now)))
        if phaseRemaining > 0, let lastMessage, lastMessage.duration(to: now) < .seconds(1) { return }
        lastMessage = now
        sink("Shared replays remaining \(phaseRemaining), queued for source evaluation \(source?.candidates ?? 0)\(etaText(now: now))")
    }

    private func recordSample(_ elapsedSeconds: Double?) {
        evaluatedCount += 1
        // Update before throttling output. Each sample is one worker's time on the current route.
        if let sample = elapsedSeconds, sample.isFinite, sample > 0 {
            let previous = averageSeconds[mode] ?? sample
            averageSeconds[mode] = previous + 0.25 * (sample - previous)
        }
    }

    private func etaText(now: ContinuousClock.Instant) -> String {
        let subsequentSeconds = source?.seconds ?? 0
        var etaText = ""
        let remaining = min(phaseRemaining, max(0, total - completed.count))
        if remaining == 0, completed.count < total, subsequentSeconds > 0 {
            etaText = " ETA \(Self.formatETA(subsequentSeconds))"
        } else if remaining > 0, evaluatedCount > 0, activeWorkers > 0 {
            if let average = averageSeconds[mode],
               let eta = Self.estimateDuration(candidates: remaining, perCandidateSeconds: average, parallelism: activeWorkers) {
                etaText = " ETA \(Self.formatETA(eta + subsequentSeconds))"
            } else if let origin = evaluationStarted ?? selectionStarted {
                // Without individual timings the wall-clock rate already includes parallelism.
                let elapsed = Self.seconds(origin.duration(to: now))
                if elapsed >= 0.05 {
                    let eta = elapsed / Double(evaluatedCount) * Double(remaining)
                    etaText = " ETA \(Self.formatETA(eta + subsequentSeconds))"
                }
            }
        }
        return etaText
    }

    static func formatETA(_ seconds: Double) -> String {
        let rounded = max(0, Int(seconds.rounded()))
        if rounded < 60 { return "\(rounded)s" }
        let minutes = rounded / 60
        let secs = rounded % 60
        if minutes < 60 { return "\(minutes)m\(secs)s" }
        let hours = minutes / 60
        let mins = minutes % 60
        return "\(hours)h\(mins)m"
    }

    func measure<T>(_ phase: String, _ operation: () throws -> T) rethrows -> T {
        let start = ContinuousClock.now
        defer {
            let duration = Self.seconds(start.duration(to: .now))
            lock.lock()
            let previous = timings[phase] ?? PhaseTiming(seconds: 0, invocations: 0)
            timings[phase] = PhaseTiming(seconds: previous.seconds + duration, invocations: previous.invocations + 1)
            lock.unlock()
        }
        return try operation()
    }

    func snapshot() -> [String: PhaseTiming] {
        lock.lock()
        defer { lock.unlock() }
        return timings
    }

    private static func seconds(_ duration: Duration) -> Double {
        let components = duration.components
        return Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
