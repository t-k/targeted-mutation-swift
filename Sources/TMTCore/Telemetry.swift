import Foundation

public struct PhaseTiming: Codable, Sendable {
    public let seconds: Double
    public let invocations: Int
}

final class Telemetry: @unchecked Sendable {
    private let sink: (@Sendable (String) -> Void)?
    private let lock = NSLock()
    private var timings: [String: PhaseTiming] = [:]
    private var completed: Set<String> = []
    private var total = 0
    private var evaluatedCount = 0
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
        evaluatedCount = 0
        selectionStarted = ContinuousClock.now
        evaluationStarted = nil
        sink("Selected \(count) candidates, \(resumed) resumed")
    }

    func beginEvaluation() {
        lock.lock()
        defer { lock.unlock() }
        if evaluationStarted == nil {
            evaluationStarted = ContinuousClock.now
        }
    }

    func complete(_ finding: Finding, since started: ContinuousClock.Instant? = nil, countedForETA: Bool = true) {
        guard let sink else { return }
        let now = ContinuousClock.now
        lock.lock()
        defer { lock.unlock() }
        guard completed.insert(finding.candidate.id).inserted else { return }
        if countedForETA { evaluatedCount += 1 }
        if completed.count < total, let lastMessage, lastMessage.duration(to: now) < .seconds(1) { return }
        lastMessage = now
        let candidate = finding.candidate
        let duration = started.map { String(format: " in %.3fs", Self.seconds($0.duration(to: now))) } ?? ""
        var etaText = ""
        let remaining = max(0, total - completed.count)
        if remaining > 0, evaluatedCount > 0, let origin = evaluationStarted ?? selectionStarted {
            let elapsed = Self.seconds(origin.duration(to: now))
            if elapsed >= 0.05 {
                let eta = (elapsed / Double(evaluatedCount)) * Double(remaining)
                etaText = " ETA \(Self.formatETA(eta))"
            }
        }
        sink("Completed \(completed.count)/\(total) \(finding.status.rawValue) \(candidate.file):\(candidate.line) [\(candidate.id)]\(duration)\(etaText)")
    }

    private static func formatETA(_ seconds: Double) -> String {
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
