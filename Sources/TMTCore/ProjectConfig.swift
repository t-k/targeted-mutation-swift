import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public struct ProjectConfig: Sendable, Equatable {
    public var full: Bool?
    public var sourceOnly: Bool?
    public var deterministic: Bool?
    public var perTestReachability: Bool?
    public var assumeStandardIntegerOperators: Bool?
    public var audit: Bool?
    public var auditIgnores: Bool?
    public var includes: [String]?
    public var excludes: [String]?
    public var rules: [String]?
    public var excludedRules: [String]?
    public var filters: [String]?
    public var skipFilters: [String]?
    public var filter: String? {
        get { filters?.first }
        set { filters = newValue.map { [$0] } }
    }
    public var swift: String?
    public var swiftBuildSystem: String?
    public var workspaceRoot: String?
    public var xcode: String?
    public var scheme: String?
    public var destination: String?
    public var jobs: Int?
    public var workers: Int?
    public var skipSiblings: SiblingSkipMode?
    public var timeout: Double?
    public var timeoutAsKilled: Bool?
    public var buildTimeout: Double?
    public var killGrace: Double?
    public var afterAbnormalExit: String?
    public var afterFailedTrial: String?
    public var buildCache: String?
    public var baseline: String?
    public var checkpointResetOnMismatch: Bool?
    public var format: String?
    public var progress: Bool?
    public var minScore: Double?
    public var ignoreLikelyEquivalent: Bool?
    public var markdownSummary: Bool?
    public var failOnEmpty: Bool?
    public var swiftpmSection: ProjectConfig? {
        get { _swiftpmSection?.value }
        set { _swiftpmSection = newValue.map(Box.init) }
    }
    public var xcodeSection: ProjectConfig? {
        get { _xcodeSection?.value }
        set { _xcodeSection = newValue.map(Box.init) }
    }
    private var _swiftpmSection: Box<ProjectConfig>?
    private var _xcodeSection: Box<ProjectConfig>?
    public var baseDirectory: URL

    private final class Box<T: Sendable & Equatable>: Sendable, Equatable {
        let value: T
        init(_ value: T) { self.value = value }
        static func == (lhs: Box<T>, rhs: Box<T>) -> Bool { lhs.value == rhs.value }
    }

    public init(baseDirectory: URL) {
        self.baseDirectory = baseDirectory
    }

    public func resolved(forXcode: Bool) -> ProjectConfig {
        guard let overlay = forXcode ? xcodeSection : swiftpmSection else { return self }
        var merged = self
        merged.swiftpmSection = nil
        merged.xcodeSection = nil
        if let v = overlay.full { merged.full = v }
        if let v = overlay.sourceOnly { merged.sourceOnly = v }
        if let v = overlay.deterministic { merged.deterministic = v }
        if let v = overlay.perTestReachability { merged.perTestReachability = v }
        if let v = overlay.assumeStandardIntegerOperators { merged.assumeStandardIntegerOperators = v }
        if let v = overlay.audit { merged.audit = v }
        if let v = overlay.auditIgnores { merged.auditIgnores = v }
        if let v = overlay.includes { merged.includes = v }
        if let v = overlay.excludes { merged.excludes = v }
        if let v = overlay.rules { merged.rules = v }
        if let v = overlay.excludedRules { merged.excludedRules = v }
        if let v = overlay.filters { merged.filters = v }
        if let v = overlay.skipFilters { merged.skipFilters = v }
        if let v = overlay.swift { merged.swift = v }
        if let v = overlay.swiftBuildSystem { merged.swiftBuildSystem = v }
        if let v = overlay.workspaceRoot { merged.workspaceRoot = v }
        if let v = overlay.xcode { merged.xcode = v }
        if let v = overlay.scheme { merged.scheme = v }
        if let v = overlay.destination { merged.destination = v }
        if let v = overlay.jobs { merged.jobs = v }
        if let v = overlay.workers { merged.workers = v }
        if let v = overlay.skipSiblings { merged.skipSiblings = v }
        if let v = overlay.timeout { merged.timeout = v }
        if let v = overlay.timeoutAsKilled { merged.timeoutAsKilled = v }
        if let v = overlay.buildTimeout { merged.buildTimeout = v }
        if let v = overlay.killGrace { merged.killGrace = v }
        if let v = overlay.afterAbnormalExit { merged.afterAbnormalExit = v }
        if let v = overlay.afterFailedTrial { merged.afterFailedTrial = v }
        if let v = overlay.buildCache { merged.buildCache = v }
        if let v = overlay.baseline { merged.baseline = v }
        if let v = overlay.checkpointResetOnMismatch { merged.checkpointResetOnMismatch = v }
        if let v = overlay.format { merged.format = v }
        if let v = overlay.progress { merged.progress = v }
        if let v = overlay.minScore { merged.minScore = v }
        if let v = overlay.ignoreLikelyEquivalent { merged.ignoreLikelyEquivalent = v }
        if let v = overlay.markdownSummary { merged.markdownSummary = v }
        if let v = overlay.failOnEmpty { merged.failOnEmpty = v }
        return merged
    }

    private static let maxBytes = 1_048_576
    private static let maxStringLength = 4096
    private static let autoCandidates = ["tmt.toml", ".config/tmt.toml", "tmt.json", ".config/tmt.json"]

    public static func discover(in project: URL) throws -> ProjectConfig? {
        let root = Workspace.canonical(project)
        let fm = FileManager.default
        let found = autoCandidates.compactMap { rel -> (String, URL)? in
            let url = root.appendingPathComponent(rel)
            return fm.fileExists(atPath: url.path) ? (rel, url) : nil
        }
        guard !found.isEmpty else { return nil }
        guard found.count == 1 else {
            let names = found.map(\.0).joined(separator: ", ")
            throw TMTError("Multiple configuration files found (\(names)). Keep one or pass --config.")
        }
        let (_, url) = found[0]
        guard Workspace.relative(Workspace.canonical(url), to: root) != nil else {
            throw TMTError("Configuration file escapes project directory: \(url.path)")
        }
        return try load(from: url, baseDirectory: root)
    }

    public static func load(from url: URL, baseDirectory: URL? = nil) throws -> ProjectConfig {
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { throw TMTError("Could not open configuration file: \(url.path)") }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw TMTError("Configuration file must be a regular file: \(url.path)")
        }
        guard info.st_size <= maxBytes else {
            throw TMTError("Configuration file exceeds 1 MiB limit: \(url.path)")
        }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 8192)
        while true {
            let count = read(descriptor, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                throw TMTError("Could not read configuration file: \(url.path)")
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[..<count])
            if data.count > maxBytes {
                throw TMTError("Configuration file exceeds 1 MiB limit: \(url.path)")
            }
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw TMTError("Configuration file must be valid UTF-8: \(url.path)")
        }
        let base = baseDirectory ?? url.deletingLastPathComponent().standardizedFileURL
        if url.pathExtension.lowercased() == "json" {
            let rawMap = try parseJSON(data, path: url.path)
            return try decode(rawMap, baseDirectory: base)
        } else if url.pathExtension.lowercased() == "toml" {
            let parsed = try parseTOML(text, path: url.path)
            return try decode(parsed.top, sections: parsed.sections, baseDirectory: base)
        } else {
            throw TMTError("Unsupported configuration extension (expected .toml or .json): \(url.path)")
        }
    }

    private static func validateString(_ value: String, key: String) throws -> String {
        guard value.utf8.count <= maxStringLength else {
            throw TMTError("Config value for '\(key)' exceeds \(maxStringLength) bytes")
        }
        for scalar in value.unicodeScalars {
            switch scalar.value {
            case 0...31, 127...159, 0x202A...0x202E, 0x2066...0x2069:
                throw TMTError("Config value for '\(key)' contains forbidden control or BiDi character")
            default:
                break
            }
        }
        return value
    }

    private static func decode(_ raw: [String: Any], sections: [String: [String: Any]] = [:],
                               baseDirectory: URL, section: String? = nil) throws -> ProjectConfig {
        let allowSections = (section == nil)
        var config = ProjectConfig(baseDirectory: baseDirectory)
        func bool(_ val: Any, _ key: String) throws -> Bool {
            if let num = val as? NSNumber, type(of: num) == type(of: NSNumber(value: true)) {
                return num.boolValue
            }
            if let b = val as? Bool { return b }
            throw TMTError("Config key '\(key)' expects a Boolean")
        }
        func isJSONBool(_ val: Any) -> Bool {
            if let num = val as? NSNumber { return type(of: num) == type(of: NSNumber(value: true)) }
            return val is Bool
        }
        func string(_ val: Any, _ key: String) throws -> String {
            guard let s = val as? String else { throw TMTError("Config key '\(key)' expects a string") }
            return try validateString(s, key: key)
        }
        func stringArray(_ val: Any, _ key: String) throws -> [String] {
            guard let arr = val as? [Any] else { throw TMTError("Config key '\(key)' expects an array of strings") }
            return try arr.map { try string($0, key) }
        }
        func nonEmptyStringOrArray(_ val: Any, _ key: String) throws -> [String] {
            if let s = val as? String {
                let checked = try validateString(s, key: key)
                guard !checked.isEmpty else { throw TMTError("Config key '\(key)' cannot be empty") }
                return [checked]
            }
            if let arr = val as? [Any] {
                return try arr.map { item in
                    let checked = try string(item, key)
                    guard !checked.isEmpty else { throw TMTError("Config key '\(key)' cannot contain an empty string") }
                    return checked
                }
            }
            throw TMTError("Config key '\(key)' expects a string or an array of strings")
        }
        func intVal(_ val: Any, _ key: String) throws -> Int {
            guard !isJSONBool(val) else { throw TMTError("Config key '\(key)' expects an integer") }
            if let n = val as? Int { return n }
            if let num = val as? NSNumber {
                if let exact = Int(exactly: num.doubleValue) { return exact }
            }
            throw TMTError("Config key '\(key)' expects an integer")
        }
        func doubleVal(_ val: Any, _ key: String) throws -> Double {
            guard !isJSONBool(val) else { throw TMTError("Config key '\(key)' expects a number") }
            if let d = val as? Double { return d }
            if let i = val as? Int { return Double(i) }
            if let num = val as? NSNumber { return num.doubleValue }
            throw TMTError("Config key '\(key)' expects a number")
        }

        for (key, value) in raw {
            switch key {
            case "full": config.full = try bool(value, key)
            case "source_only": config.sourceOnly = try bool(value, key)
            case "deterministic": config.deterministic = try bool(value, key)
            case "per_test_reachability": config.perTestReachability = try bool(value, key)
            case "assume_standard_integer_operators": config.assumeStandardIntegerOperators = try bool(value, key)
            case "audit": config.audit = try bool(value, key)
            case "audit_ignores": config.auditIgnores = try bool(value, key)
            case "include": config.includes = try stringArray(value, key)
            case "exclude": config.excludes = try stringArray(value, key)
            case "rule":
                let rules = try stringArray(value, key)
                try Scanner.validateRules(rules, allowExcludeOnly: false)
                config.rules = rules
            case "exclude_rule":
                let excluded = try stringArray(value, key)
                try Scanner.validateRules(excluded, allowExcludeOnly: true)
                config.excludedRules = excluded
            case "filter": config.filters = try nonEmptyStringOrArray(value, key)
            case "skip_filter": config.skipFilters = try nonEmptyStringOrArray(value, key)
            case "swift":
                guard section != "xcode" else {
                    throw TMTError("Config key 'swift' is not valid inside [xcode]")
                }
                config.swift = try string(value, key)
            case "swift_build_system":
                guard section != "xcode" else {
                    throw TMTError("Config key 'swift_build_system' is not valid inside [xcode]")
                }
                let s = try string(value, key)
                guard ["native", "swiftbuild"].contains(s) else {
                    throw TMTError("Config key 'swift_build_system' expects native or swiftbuild")
                }
                config.swiftBuildSystem = s
            case "workspace_root": config.workspaceRoot = try string(value, key)
            case "xcode":
                if allowSections, let sectionDict = value as? [String: Any] {
                    config.xcodeSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "xcode")
                } else if allowSections {
                    config.xcode = try string(value, key)
                } else {
                    throw TMTError("Config key 'xcode' must be set at the top level or via --xcode, not inside [\(section ?? "")]")
                }
            case "swiftpm" where allowSections:
                guard let sectionDict = value as? [String: Any] else {
                    throw TMTError("Config section 'swiftpm' expects an object")
                }
                config.swiftpmSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "swiftpm")
            case "scheme":
                guard section != "swiftpm" else {
                    throw TMTError("Config key 'scheme' is not valid inside [swiftpm]")
                }
                config.scheme = try string(value, key)
            case "destination":
                guard section != "swiftpm" else {
                    throw TMTError("Config key 'destination' is not valid inside [swiftpm]")
                }
                config.destination = try string(value, key)
            case "jobs":
                let n = try intVal(value, key)
                guard (1...64).contains(n) else { throw TMTError("Config key 'jobs' must be between 1 and 64") }
                config.jobs = n
            case "workers":
                let n = try intVal(value, key)
                guard (1...16).contains(n) else { throw TMTError("Config key 'workers' must be between 1 and 16") }
                config.workers = n
            case "skip_siblings":
                let raw = try string(value, key)
                guard let parsed = SiblingSkipMode(rawValue: raw) else {
                    throw TMTError("Config key 'skip_siblings' expects off, expression, or statement")
                }
                config.skipSiblings = parsed
            case "timeout":
                let t = try doubleVal(value, key)
                guard t.isFinite, t > 0, t <= 86_400 else { throw TMTError("Config key 'timeout' expects seconds in (0, 86400]") }
                config.timeout = t
            case "timeout_as_killed": config.timeoutAsKilled = try bool(value, key)
            case "build_timeout":
                let t = try doubleVal(value, key)
                guard t.isFinite, t > 0, t <= 86_400 else { throw TMTError("Config key 'build_timeout' expects seconds in (0, 86400]") }
                config.buildTimeout = t
            case "kill_grace":
                let t = try doubleVal(value, key)
                guard t.isFinite, t >= 0, t <= 300 else { throw TMTError("Config key 'kill_grace' expects seconds in [0, 300]") }
                config.killGrace = t
            case "after_abnormal_exit": config.afterAbnormalExit = try string(value, key)
            case "after_failed_trial": config.afterFailedTrial = try string(value, key)
            case "build_cache": config.buildCache = try string(value, key)
            case "baseline": config.baseline = try string(value, key)
            case "checkpoint_reset_on_mismatch": config.checkpointResetOnMismatch = try bool(value, key)
            case "format":
                let f = try string(value, key)
                guard OutputFormat(rawValue: f) != nil else { throw TMTError("Unknown output format in config: \(f)") }
                config.format = f
            case "progress": config.progress = try bool(value, key)
            case "min_score":
                let s = try doubleVal(value, key)
                guard s.isFinite, s >= 0, s <= 100 else { throw TMTError("Config key 'min_score' expects a number in [0, 100]") }
                config.minScore = s
            case "ignore_likely_equivalent": config.ignoreLikelyEquivalent = try bool(value, key)
            case "markdown_summary": config.markdownSummary = try bool(value, key)
            case "fail_on_empty": config.failOnEmpty = try bool(value, key)
            default:
                throw TMTError("Unknown configuration key: '\(key)' (targeted-mutation-swift \(TMTVersion.current))")
            }
        }
        if allowSections {
            for (sectionName, sectionDict) in sections {
                switch sectionName {
                case "swiftpm":
                    config.swiftpmSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "swiftpm")
                case "xcode":
                    config.xcodeSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "xcode")
                default:
                    throw TMTError("Unknown configuration section: '[\(sectionName)]' (supported: [swiftpm], [xcode])")
                }
            }
        }
        return config
    }

    private static func parseJSON(_ data: Data, path: String) throws -> [String: Any] {
        let obj: Any
        do { obj = try JSONSerialization.jsonObject(with: data, options: []) }
        catch { throw TMTError("Invalid JSON configuration in \(path): \(error)") }
        guard let dict = obj as? [String: Any] else {
            throw TMTError("Configuration root must be a JSON object: \(path)")
        }
        return dict
    }

    private static func parseTOML(_ text: String, path: String) throws -> (top: [String: Any], sections: [String: [String: Any]]) {
        var result: [String: Any] = [:]
        var sections: [String: [String: Any]] = [:]
        var currentSection: String? = nil
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        let chars = Array(normalized)
        var i = 0
        func skipWSAndComments(newlines: Bool) {
            while i < chars.count {
                let c = chars[i]
                if c == " " || c == "\t" || (newlines && (c == "\n" || c == "\r")) {
                    i += 1
                } else if c == "#" {
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                } else {
                    break
                }
            }
        }
        func parseString(quote: Character) throws -> String {
            i += 1
            var out = ""
            while i < chars.count {
                let c = chars[i]
                if c == quote { i += 1; return out }
                if c == "\n" || c == "\r" { throw TMTError("Unterminated string in \(path)") }
                if quote == "\"", c == "\\" {
                    i += 1
                    guard i < chars.count else { throw TMTError("Unterminated escape in \(path)") }
                    switch chars[i] {
                    case "\"": out.append("\"")
                    case "\\": out.append("\\")
                    case "n": out.append("\n")
                    case "t": out.append("\t")
                    case "r": out.append("\r")
                    default: throw TMTError("Unsupported TOML escape '\\\(chars[i])' in \(path)")
                    }
                    i += 1
                } else {
                    out.append(c)
                    i += 1
                }
            }
            throw TMTError("Unterminated string in \(path)")
        }
        func parseValue() throws -> Any {
            skipWSAndComments(newlines: false)
            guard i < chars.count else { throw TMTError("Missing value in \(path)") }
            let c = chars[i]
            if c == "\"" || c == "'" { return try parseString(quote: c) }
            if c == "[" {
                i += 1
                var arr: [Any] = []
                while true {
                    skipWSAndComments(newlines: true)
                    guard i < chars.count else { throw TMTError("Unterminated array in \(path)") }
                    if chars[i] == "]" { i += 1; return arr }
                    arr.append(try parseValue())
                    skipWSAndComments(newlines: true)
                    guard i < chars.count else { throw TMTError("Unterminated array in \(path)") }
                    if chars[i] == "," { i += 1; continue }
                    if chars[i] == "]" { i += 1; return arr }
                    throw TMTError("Expected ',' or ']' in array in \(path)")
                }
            }
            let start = i
            while i < chars.count && ![" ", "\t", "\n", "\r", "#", ",", "]"].contains(chars[i]) { i += 1 }
            let token = String(chars[start..<i])
            if token == "true" { return true }
            if token == "false" { return false }
            let clean = token.replacingOccurrences(of: "_", with: "")
            if let iv = Int(clean) { return iv }
            if let dv = Double(clean), dv.isFinite { return dv }
            throw TMTError("Invalid TOML value '\(token)' in \(path)")
        }

        while true {
            skipWSAndComments(newlines: true)
            if i >= chars.count { break }
            if chars[i] == "[" {
                i += 1
                skipWSAndComments(newlines: false)
                let nameStart = i
                while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-") { i += 1 }
                let name = String(chars[nameStart..<i])
                skipWSAndComments(newlines: false)
                guard !name.isEmpty, i < chars.count, chars[i] == "]" else {
                    throw TMTError("Invalid TOML table header in \(path)")
                }
                i += 1
                skipWSAndComments(newlines: false)
                if i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                    throw TMTError("Unexpected trailing tokens after '[\(name)]' in \(path)")
                }
                guard sections[name] == nil else {
                    throw TMTError("Duplicate configuration section '[\(name)]' in \(path)")
                }
                sections[name] = [:]
                currentSection = name
                continue
            }
            let keyStart = i
            while i < chars.count && (chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-") { i += 1 }
            let key = String(chars[keyStart..<i])
            guard !key.isEmpty else { throw TMTError("Expected key in \(path)") }
            skipWSAndComments(newlines: false)
            guard i < chars.count && chars[i] == "=" else { throw TMTError("Expected '=' after '\(key)' in \(path)") }
            i += 1
            let value = try parseValue()
            if let section = currentSection {
                guard sections[section]?[key] == nil else {
                    throw TMTError("Duplicate configuration key '\(key)' in '[\(section)]' in \(path)")
                }
                sections[section]?[key] = value
            } else {
                guard result[key] == nil else { throw TMTError("Duplicate configuration key '\(key)' in \(path)") }
                result[key] = value
            }
            skipWSAndComments(newlines: false)
            if i < chars.count && chars[i] != "\n" && chars[i] != "\r" {
                throw TMTError("Unexpected trailing tokens after '\(key)' in \(path)")
            }
        }
        return (result, sections)
    }
}
