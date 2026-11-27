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
        sink("Selected \(count) candidates, \(resumed) resumed")
    }

    func complete(_ finding: Finding, since started: ContinuousClock.Instant? = nil) {
        guard let sink else { return }
        let now = ContinuousClock.now
        lock.lock()
        defer { lock.unlock() }
        guard completed.insert(finding.candidate.id).inserted else { return }
        if completed.count < total, let lastMessage, lastMessage.duration(to: now) < .seconds(1) { return }
        lastMessage = now
        let candidate = finding.candidate
        let duration = started.map { String(format: " in %.3fs", Self.seconds($0.duration(to: now))) } ?? ""
        sink("Completed \(completed.count)/\(total) \(finding.status.rawValue) \(candidate.file):\(candidate.line) [\(candidate.id)]\(duration)")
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
