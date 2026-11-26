import Foundation

struct Variant: Sendable {
    let candidate: Candidate
    let selector: Int
    let site: String
}

struct Observations: Sendable {
    let root: URL
    let events: Set<String>

    init(path: URL) {
        root = path
        events = Set((try? FileManager.default.contentsOfDirectory(atPath: path.path)) ?? [])
    }

    func reached(_ site: String) -> Bool { events.contains("r-\(site)") }
    func activated(_ selector: Int) -> Bool { events.contains("a-\(selector)") }
    func diverged(_ site: String) -> Bool { events.contains("d-\(site)") }
    func results(_ site: String) -> Set<Bool> {
        Set([false, true].filter { events.contains("v-\(site)-\($0 ? 1 : 0)") })
    }
    func integer(_ site: String) -> Set<String> {
        Set(["below", "left", "equal", "right", "above"].filter { events.contains("i-\(site)-\($0)") })
    }
    func marginOverflows(_ site: String, lowered: Bool) -> Bool {
        events.contains(lowered ? "i-\(site)-ovf-lo" : "i-\(site)-ovf-hi")
    }
    func nearestSummary(_ site: String, relative: Bool) -> String? {
        guard events.contains("m-\(site)"),
              let raw = try? String(contentsOf: root.appendingPathComponent("m-\(site)"), encoding: .utf8) else {
            return nil
        }
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return nil }
        var values: [String] = []
        if !parts[0].isEmpty { values.append(String(parts[0])) }
        if parts[1] == "1" { values.append(relative ? "0" : "equal") }
        if !parts[2].isEmpty { values.append(String(parts[2])) }
        guard !values.isEmpty else { return nil }
        let label = relative ? "nearest observed lhs - rhs" : "nearest observed values"
        return "\(label): \(values.joined(separator: ", "))"
    }
}

enum Observation {
    static func distinguishingBucket(for candidate: Candidate) -> String? {
        guard let site = candidate.schema, site.threshold != nil || site.rightOperand != nil else { return nil }
        if candidate.rule == "comparison-boundary" { return "equal" }
        if candidate.rule == "comparison-margin" {
            let lowered = candidate.after.hasSuffix(" - 1)")
            let raised = candidate.after.hasSuffix(" + 1)")
            guard lowered || raised else { return nil }
            switch site.comparisonOperator {
            case "<", ">=": return lowered ? "left" : "equal"
            case "<=", ">": return lowered ? "equal" : "right"
            default: return nil
            }
        }
        guard candidate.rule == "integer-threshold", let rhs = site.threshold,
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
                let trackDivergence = site.integerResult != true &&
                    site.integerParameter != nil &&
                    !["&&", "||"].contains(site.comparisonOperator)
                for option in options {
                    let new = try replacing(in: original, range: (option.start - site.start)..<(option.end - site.start),
                                            expected: option.before, with: option.after)
                    let variant = Variant(candidate: option, selector: counter, site: key)
                    if trackDivergence {
                        cases += "case \(counter): return \(prefix).recordMutant(\"\(key)\", original: (\(original)), mutated: (\(new))); "
                    } else {
                        cases += "case \(counter): return \(prefix).\(record)(\"\(key)\", (\(new))); "
                    }
                    variants[option.id] = variant
                    counter += 1
                }
                let observe: String
                if let lhs = site.integerParameter, let rhs = site.threshold {
                    observe = "if \(prefix).tracksOperands { \(prefix).observe(\"\(key)\", (\(lhs)), (\(rhs)), relative: false) }; "
                } else if let lhs = site.integerParameter, let rhs = site.rightOperand {
                    observe = "if \(prefix).tracksOperands { \(prefix).observe(\"\(key)\", (\(lhs)), (\(rhs)), relative: true) }; "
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
            private var nearest: [Swift.String: (below: Swift.Int?, equal: Swift.Bool, above: Swift.Int?)] = [:]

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

            func updateNearest(_ site: Swift.String, below: Swift.Int?, equal: Swift.Bool, above: Swift.Int?, in directory: Swift.String) {
                lock.lock()
                defer { lock.unlock() }
                var entry = nearest[site] ?? (nil, false, nil)
                var changed = false
                if let below, entry.below.map({ below > $0 }) ?? true { entry.below = below; changed = true }
                if equal, !entry.equal { entry.equal = true; changed = true }
                if let above, entry.above.map({ above < $0 }) ?? true { entry.above = above; changed = true }
                guard changed else { return }
                nearest[site] = entry
                let lo = entry.below.map(Swift.String.init) ?? ""
                let eq = entry.equal ? "1" : "0"
                let hi = entry.above.map(Swift.String.init) ?? ""
                let payload = (lo + "|" + eq + "|" + hi).data(using: .utf8)
                let path = directory + "/m-" + site
                if !Foundation.FileManager.default.createFile(atPath: path, contents: payload) {
                    Swift.fatalError("Could not write targeted-mutation-swift trace")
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

        static func recordMutant(_ site: Swift.String, original: Swift.Bool, mutated: Swift.Bool) -> Swift.Bool {
            if let directory, watching == site {
                state.emit("v-" + site + (mutated ? "-1" : "-0"), in: directory)
                if original != mutated { state.emit("d-" + site, in: directory) }
            }
            return mutated
        }

        static func recordInteger(_ site: Swift.String, _ value: Swift.Int) -> Swift.Int {
            if active == 0, let directory { state.emit("r-" + site, in: directory) }
            return value
        }

        static func observe<T, U>(_ site: Swift.String, _ left: T, _ right: U, relative: Swift.Bool) {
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
            if minOverflow { state.emit("i-" + site + "-ovf-lo", in: directory) }
            if maxOverflow { state.emit("i-" + site + "-ovf-hi", in: directory) }
            if relative {
                let (diff, overflow) = left.subtractingReportingOverflow(right)
                if !overflow {
                    state.updateNearest(site, below: diff < 0 ? diff : nil, equal: diff == 0, above: diff > 0 ? diff : nil, in: directory)
                }
            } else {
                state.updateNearest(site, below: left < right ? left : nil, equal: left == right, above: left > right ? left : nil, in: directory)
            }
        }
    }

    """#
}

enum Assessment {
    static func source(_ result: TestResult, baseline: [String]) -> Verdict {
        switch result.state {
        case .passed: return result.inventory == baseline ? .survivor : .unstable
        case .failed:
            guard !result.failedTests.isEmpty,
                  result.failedTests.allSatisfy({ baseline.contains($0) }),
                  result.inventory == baseline else { return .error }
            return .killed
        case .crashed: return .killed
        case .nonViable: return .nonViable
        case .timedOut: return .timeout
        case .unconfirmed: return .error
        }
    }

    static func shared(_ result: TestResult, baseline: [String], activated: Bool, reached: Bool) -> Verdict? {
        switch result.state {
        case .passed:
            guard result.inventory == baseline else { return .unstable }
            if activated { return .survivor }
            return reached ? nil : .unreached
        case .failed, .crashed:
            return activated ? source(result, baseline: baseline) : nil
        case .nonViable, .timedOut, .unconfirmed:
            return nil
        }
    }
}
