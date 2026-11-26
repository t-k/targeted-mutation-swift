import Foundation

struct Variant: Sendable {
    let candidate: Candidate
    let selector: Int
    let site: String
}

struct Observations: Sendable {
    let events: Set<String>

    init(path: URL) {
        events = Set((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? [])
    }

    func reached(_ site: String) -> Bool { events.contains("r-\(site)") }
    func activated(_ selector: Int) -> Bool { events.contains("a-\(selector)") }
    func results(_ site: String) -> Set<Bool> {
        Set([false, true].filter { events.contains("v-\(site)-\($0 ? 1 : 0)") })
    }
    func integer(_ site: String) -> Set<String> {
        Set(["below", "left", "equal", "right", "above"].filter { events.contains("i-\(site)-\($0)") })
    }
}

enum Observation {
    static func distinguishingBucket(for candidate: Candidate) -> String? {
        guard let site = candidate.schema, let rhs = site.threshold else { return nil }
        if candidate.rule == "comparison-boundary" { return "equal" }
        guard candidate.rule == "integer-threshold",
              let value = Int64(rhs.replacingOccurrences(of: "_", with: "")), let alternative = Int64(candidate.after) else {
            return nil
        }
        switch site.comparisonOperator {
        case "<", ">=": return alternative < value ? "left" : "equal"
        case "<=", ">": return alternative < value ? "equal" : "right"
        default: return nil
        }
    }
}

enum Instrumentation {
    static func apply(candidates: [Candidate], sources: [String: SourceFile], to lane: Lane) throws -> [String: Variant] {
        var variants: [String: Variant] = [:]
        var counter = 1
        let files = Dictionary(grouping: candidates.filter { $0.schema != nil }, by: \.file)
        for (index, file) in files.keys.sorted().enumerated() {
            guard let source = sources[file]?.text, let choices = files[file] else { continue }
            let groups = Dictionary(grouping: choices, by: { $0.schema! }).sorted { $0.key.start < $1.key.start }
            let prefix = "__tmt_\(fingerprint([file, source]).prefix(12))"
            guard !source.contains(prefix) else { continue }
            let map = SourceMap(source)
            var output: [UInt8] = []
            output.reserveCapacity(map.bytes.count + 512 * groups.count)
            var cursor = 0
            for (site, options) in groups where site.start >= cursor {
                let original = map.text(site.start..<site.end)
                guard !original.contains(where: \.isNewline), !original.contains("//"), !original.contains("/*") else { continue }
                let key = "\(index)_\(site.start)"
                let first = counter
                var cases = ""
                let type = site.integerResult == true ? "Int" : "Bool"
                let record = site.integerResult == true ? "recordInteger" : "record"
                for option in options {
                    let new = try replacing(in: original, range: (option.start - site.start)..<(option.end - site.start),
                                            expected: option.before, with: option.after)
                    let variant = Variant(candidate: option, selector: counter, site: key)
                    cases += "case \(counter): return \(prefix).\(record)(\"\(key)\", (\(new))); "
                    variants[option.id] = variant
                    counter += 1
                }
                let observe: String
                if let lhs = site.integerParameter, let rhs = site.threshold {
                    observe = "if \(prefix).tracksOperands { \(prefix).observe(\"\(key)\", (\(lhs)), (\(rhs))) }; "
                } else { observe = "" }
                let start = "({ () -> Swift.\(type) in switch \(prefix).pick(\"\(key)\", \(first), \(counter)) { "
                let end = "default: \(observe)return \(prefix).\(record)(\"\(key)\", (\(original))) } }())"
                output += map.bytes[cursor..<site.start]
                output += (start + cases + end).utf8
                cursor = site.end
            }
            if cursor > 0 {
                output += map.bytes[cursor...]
                output += runtime.replacingOccurrences(of: "__PREFIX__", with: prefix).utf8
                try Data(output).write(to: lane.source(file), options: .atomic)
            }
        }
        return variants
    }

    private static let runtime = #"""

    import Foundation

    private enum __PREFIX__ {
        private static let environment = Foundation.ProcessInfo.processInfo.environment
        private static let active = environment["TMT_SWIFT_RUN_VARIANT"].flatMap(Swift.Int.init) ?? 0
        private static let directory = environment["TMT_SWIFT_RUN_TRACE"]
        private static let state = State()
        private static let watching = environment["TMT_SWIFT_RUN_SITE"]
        static var tracksOperands: Swift.Bool { active == 0 && directory != nil }

        private final class State: @unchecked Sendable {
            private let lock = Foundation.NSLock()
            private var emitted: Swift.Set<Swift.String> = []

            func emit(_ event: Swift.String, in directory: Swift.String) {
                lock.lock()
                defer { lock.unlock() }
                if emitted.insert(event).inserted {
                    let path = directory + "/" + event
                    if !Foundation.FileManager.default.createFile(atPath: path, contents: nil) {
                        Swift.fatalError("Could not write targeted-mutation-swift trace")
                    }
                }
            }
        }

        static func pick(_ site: Swift.String, _ lower: Swift.Int, _ upper: Swift.Int) -> Swift.Int {
            if active >= lower && active < upper {
                if let directory { state.emit("a-" + Swift.String(active), in: directory) }
                return active
            }
            return 0
        }

        static func record(_ site: Swift.String, _ value: Swift.Bool) -> Swift.Bool {
            if let directory, active == 0 || watching == site {
                if active == 0 { state.emit("r-" + site, in: directory) }
                state.emit("v-" + site + (value ? "-1" : "-0"), in: directory)
            }
            return value
        }

        static func recordInteger(_ site: Swift.String, _ value: Swift.Int) -> Swift.Int {
            if active == 0, let directory { state.emit("r-" + site, in: directory) }
            return value
        }

        static func observe<T, U>(_ site: Swift.String, _ left: T, _ right: U) {
            guard let directory, let left = left as? Swift.Int, let right = right as? Swift.Int else { return }
            let (lower, minOverflow) = right.subtractingReportingOverflow(1)
            let (upper, maxOverflow) = right.addingReportingOverflow(1)
            let bucket: Swift.String
            if left == right { bucket = "equal" }
            else if !minOverflow && left == lower { bucket = "left" }
            else if !maxOverflow && left == upper { bucket = "right" }
            else if left < right { bucket = "below" }
            else { bucket = "above" }
            state.emit("i-" + site + "-" + bucket, in: directory)
        }
    }

    """#
}

enum Assessment {
    static func source(_ result: TestResult, baseline: [String]) -> Verdict {
        switch result.state {
        case .passed: result.inventory == baseline ? .survivor : .unstable
        case .failed: !result.failedTests.isEmpty && result.failedTests.allSatisfy { baseline.contains($0) } ? .killed : .error
        case .timedOut: .timeout
        case .unconfirmed: .error
        }
    }

    static func shared(_ result: TestResult, baseline: [String], activated: Bool, reached: Bool) -> Verdict? {
        switch result.state {
        case .passed:
            guard result.inventory == baseline else { return .unstable }
            if activated { return .survivor }
            return reached ? nil : .unreached
        case .failed:
            return activated ? source(result, baseline: baseline) : nil
        case .timedOut, .unconfirmed:
            return nil
        }
    }
}
