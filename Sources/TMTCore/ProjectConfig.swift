import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// A name in the tables of another tool. It records only how the name was defined, which decides whether it may be defined again.
private final class TOMLName {
    enum Kind { case value, impliedTable, table, dottedTable, arrayOfTables }

    private var kind: Kind
    private var names: [String: TOMLName] = [:]

    init(_ kind: Kind) { self.kind = kind }

    private func add(_ name: String, _ kind: Kind) -> TOMLName {
        let added = TOMLName(kind)
        names[name] = added
        return added
    }

    /// Defines a key such as `a.b` in this table. Returns false when TOML does not allow it.
    func define(_ path: [String]) -> Bool {
        var table = self
        for name in path.dropLast() {
            if let next = table.names[name] {
                // A header such as `[a.b.c]` only implied this table, so a dotted key may still define it.
                if next.kind == .impliedTable { next.kind = .dottedTable }
                guard next.kind == .dottedTable else { return false }
                table = next
            } else {
                table = table.add(name, .dottedTable)
            }
        }
        guard let last = path.last, table.names[last] == nil else { return false }
        _ = table.add(last, .value)
        return true
    }

    /// Opens the table of a `[path]` or `[[path]]` header below this root. Returns nil when TOML does not allow it.
    func open(_ path: [String], isArray: Bool) -> TOMLName? {
        var table = self
        for name in path.dropLast() {
            let next = table.names[name] ?? table.add(name, .impliedTable)
            guard next.kind != .value else { return nil }
            table = next
        }
        guard let last = path.last else { return nil }
        guard let existing = table.names[last] else { return table.add(last, isArray ? .arrayOfTables : .table) }
        guard existing.kind == (isArray ? .arrayOfTables : .impliedTable) else { return nil }
        // Every element of an array of tables starts empty.
        if isArray { existing.names = [:] } else { existing.kind = .table }
        return existing
    }
}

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
    public var failOnGaps: Bool?
    public var failOnUnreached: Bool?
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
        merged.apply(overlay)
        return merged
    }

    private mutating func apply(_ overlay: ProjectConfig) {
        if let v = overlay.full { full = v }
        if let v = overlay.sourceOnly { sourceOnly = v }
        if let v = overlay.deterministic { deterministic = v }
        if let v = overlay.perTestReachability { perTestReachability = v }
        if let v = overlay.assumeStandardIntegerOperators { assumeStandardIntegerOperators = v }
        if let v = overlay.audit { audit = v }
        if let v = overlay.auditIgnores { auditIgnores = v }
        if let v = overlay.includes { includes = v }
        if let v = overlay.excludes { excludes = v }
        if let v = overlay.rules { rules = v }
        if let v = overlay.excludedRules { excludedRules = v }
        if let v = overlay.filters { filters = v }
        if let v = overlay.skipFilters { skipFilters = v }
        if let v = overlay.swift { swift = v }
        if let v = overlay.swiftBuildSystem { swiftBuildSystem = v }
        if let v = overlay.workspaceRoot { workspaceRoot = v }
        if let v = overlay.xcode { xcode = v }
        if let v = overlay.scheme { scheme = v }
        if let v = overlay.destination { destination = v }
        if let v = overlay.jobs { jobs = v }
        if let v = overlay.workers { workers = v }
        if let v = overlay.skipSiblings { skipSiblings = v }
        if let v = overlay.timeout { timeout = v }
        if let v = overlay.timeoutAsKilled { timeoutAsKilled = v }
        if let v = overlay.buildTimeout { buildTimeout = v }
        if let v = overlay.killGrace { killGrace = v }
        if let v = overlay.afterAbnormalExit { afterAbnormalExit = v }
        if let v = overlay.afterFailedTrial { afterFailedTrial = v }
        if let v = overlay.buildCache { buildCache = v }
        if let v = overlay.baseline { baseline = v }
        if let v = overlay.checkpointResetOnMismatch { checkpointResetOnMismatch = v }
        if let v = overlay.format { format = v }
        if let v = overlay.progress { progress = v }
        if let v = overlay.minScore { minScore = v }
        if let v = overlay.ignoreLikelyEquivalent { ignoreLikelyEquivalent = v }
        if let v = overlay.markdownSummary { markdownSummary = v }
        if let v = overlay.failOnEmpty { failOnEmpty = v }
        if let v = overlay.failOnGaps { failOnGaps = v }
        if let v = overlay.failOnUnreached { failOnUnreached = v }
    }

    private static let maxBytes = 1_048_576
    private static let maxStringLength = 4096
    /// Sections of the other TMT tools, so one shared `tmt.toml` can configure every language in a repository.
    private static let siblingSections: Set<String> = ["rust", "c", "go", "kotlin", "python", "ts", "fstar"]
    private static let autoCandidates = ["tmt.toml", ".config/tmt.toml", "tmt.json", ".config/tmt.json"]

    public static func discover(in project: URL) throws -> ProjectConfig? {
        try discoverWithPath(in: project)?.config
    }

    package static func discoverWithPath(in project: URL) throws -> (config: ProjectConfig, path: URL)? {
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
        return (try load(from: url, baseDirectory: root), url)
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
        // The whole file is checked, because a comment or a sibling section can mislead a reader just as well.
        guard !text.unicodeScalars.contains(where: { isForbidden($0) && !["\t", "\n", "\r"].contains($0) }) else {
            throw forbiddenCharacter(url.path)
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
        guard !value.unicodeScalars.contains(where: isForbidden) else {
            throw TMTError("Config value for '\(key)' contains forbidden control or BiDi character")
        }
        return value
    }

    private static func forbiddenCharacter(_ path: String) -> TMTError {
        TMTError("Configuration file contains a forbidden control or BiDi character: \(path)")
    }

    /// Checks a name after its escapes are decoded. The message must not repeat it.
    private static func requireAllowedName(_ name: String, path: String) throws {
        guard !name.unicodeScalars.contains(where: isForbidden) else { throw forbiddenCharacter(path) }
    }

    /// Checks a decoded value of another tool. Like the file itself, it may contain tabs and line breaks.
    private static func requireAllowedValue(_ value: String, path: String) throws {
        guard !value.unicodeScalars.contains(where: { isForbidden($0) && !["\t", "\n", "\r"].contains($0) }) else {
            throw forbiddenCharacter(path)
        }
    }

    private static func isForbidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0...31, 127...159, 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: true
        default: false
        }
    }

    private static func decode(_ raw: [String: Any], sections: [String: [String: Any]] = [:],
                               baseDirectory: URL, section: String? = nil) throws -> ProjectConfig {
        let allowSections = (section == nil)
        // `[swift]` may hold the backend sections too: the other TMT tools reject `[swiftpm]` and `[xcode]` as unknown.
        let allowBackends = allowSections || section == "swift"
        var swiftSection: [String: Any]?
        var config = ProjectConfig(baseDirectory: baseDirectory)
        /// `as? Bool` also converts the JSON numbers 0 and 1, so the stored type decides.
        func isJSONBool(_ val: Any) -> Bool {
            if type(of: val) == Bool.self { return true }
            return (val as? NSNumber).map { String(cString: $0.objCType) == "c" } ?? false
        }
        func bool(_ val: Any, _ key: String) throws -> Bool {
            guard isJSONBool(val), let flag = val as? Bool else { throw TMTError("Config key '\(key)' expects a Boolean") }
            return flag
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
            case let name where allowSections && siblingSections.contains(name) && value is [String: Any]:
                continue
            case "swift" where allowSections && value is [String: Any]:
                swiftSection = value as? [String: Any]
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
                if allowBackends, let sectionDict = value as? [String: Any] {
                    config.xcodeSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "xcode")
                } else if allowBackends {
                    config.xcode = try string(value, key)
                } else {
                    throw TMTError("Config key 'xcode' must be set at the top level or via --xcode, not inside [\(section ?? "")]")
                }
            case "swiftpm" where allowBackends:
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
            case "fail_on_gaps": config.failOnGaps = try bool(value, key)
            case "fail_on_unreached": config.failOnUnreached = try bool(value, key)
            default:
                throw TMTError("Unknown configuration key: '\(key)' (targeted-mutation-swift \(TMTVersion.current))")
            }
        }
        if allowSections {
            for (sectionName, sectionDict) in sections {
                switch sectionName {
                case "swift":
                    swiftSection = sectionDict
                case "swiftpm":
                    config.swiftpmSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "swiftpm")
                case "xcode":
                    config.xcodeSection = try decode(sectionDict, baseDirectory: baseDirectory, section: "xcode")
                default:
                    throw unknownSection(sectionName)
                }
            }
        }
        if let swiftSection {
            let own = try decode(swiftSection, baseDirectory: baseDirectory, section: "swift")
            config.apply(own)
            config.swiftpmSection = merge(config.swiftpmSection, own.swiftpmSection)
            config.xcodeSection = merge(config.xcodeSection, own.xcodeSection)
        }
        return config
    }

    private static func merge(_ base: ProjectConfig?, _ overlay: ProjectConfig?) -> ProjectConfig? {
        guard var merged = base, let overlay else { return overlay ?? base }
        merged.apply(overlay)
        return merged
    }

    private static func unknownSection(_ name: String) -> TMTError {
        TMTError("Unknown configuration section: '[\(name)]' (supported: [swift], [swiftpm], [xcode], [swift.swiftpm], [swift.xcode])")
    }

    private static func parseJSON(_ data: Data, path: String) throws -> [String: Any] {
        let obj: Any
        do { obj = try JSONSerialization.jsonObject(with: data, options: []) }
        catch { throw TMTError("Invalid JSON configuration in \(path): \(error)") }
        guard let dict = obj as? [String: Any] else {
            throw TMTError("Configuration root must be a JSON object: \(path)")
        }
        /// `decode` checks the values it reads, so only those of other tools are checked here, but every name is.
        func check(_ value: Any, isSibling: Bool) throws {
            if let string = value as? String {
                if isSibling { try requireAllowedValue(string, path: path) }
            } else if let array = value as? [Any] {
                for element in array { try check(element, isSibling: isSibling) }
            } else if let object = value as? [String: Any] {
                for (name, member) in object {
                    try requireAllowedName(name, path: path)
                    try check(member, isSibling: isSibling)
                }
            }
        }
        for (name, value) in dict { try check([name: value], isSibling: siblingSections.contains(name)) }
        return dict
    }

    /// Far above any real configuration, and low enough for the 512 KiB stack of a secondary thread.
    private static let maxNesting = 32

    private static func matches(_ token: String, _ pattern: String) -> Bool {
        token.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }

    /// Whether the token is a finite TOML number. Swift's own conversions also take forms such as `01`, `.5`, and `0x1p3`.
    private static func isTOMLNumber(_ token: String) -> Bool {
        let digits = "[0-9](?:_?[0-9])*+"
        return matches(token, "[+-]?(?:0|[1-9](?:_?[0-9])*+)(?:\\.\(digits))?(?:[eE][+-]?\(digits))?")
            || matches(token, "0x[0-9a-fA-F](?:_?[0-9a-fA-F])*+|0o[0-7](?:_?[0-7])*+|0b[01](?:_?[01])*+")
    }

    private static let datePattern = "[0-9]{4}-(?:0[1-9]|1[0-2])-(?:0[1-9]|[12][0-9]|3[01])"

    /// Whether the month of a token that starts with `datePattern` has that many days.
    private static func isCalendarDate(_ token: String) -> Bool {
        let parts = token.prefix(10).split(separator: "-").compactMap { Int($0) }
        let (year, month, day) = (parts[0], parts[1], parts[2])
        let isLeapYear = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
        return day <= [31, isLeapYear ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][month - 1]
    }

    /// Whether the token is any TOML value other than a string, an array, or an inline table.
    private static func isTOMLScalar(_ token: String) -> Bool {
        let minutes = "(?:[01][0-9]|2[0-3]):[0-5][0-9]"
        let time = "\(minutes)(?::(?:[0-5][0-9]|60)(?:\\.[0-9]++)?)?"
        return isTOMLNumber(token) || matches(token, "true|false|[+-]?(?:inf|nan)|\(time)")
            || matches(token, "\(datePattern)(?:[Tt ]\(time)(?:[Zz]|[+-]\(minutes))?)?") && isCalendarDate(token)
    }

    private static func parseTOML(_ text: String, path: String) throws -> (top: [String: Any], sections: [String: [String: Any]]) {
        var result: [String: Any] = [:]
        var sections: [String: [String: Any]] = [:]
        /// The path of the current table header: empty at the top level, otherwise one that `parseTOML` accepts below.
        var current: [String] = []
        var declared: Set<[String]> = []
        let siblingRoot = TOMLName(.table)
        /// The table that the current header opens, when it belongs to another tool.
        var siblingTable: TOMLName?
        // One character per scalar, because a combining mark must not hide the delimiter before it.
        let chars = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.map(Character.init)
        // TOML does not end a line here, but editors do, so a comment could hide the `[swift]` table shown below it.
        guard !chars.contains("\r") else { throw TMTError("A carriage return must be followed by a line feed in \(path)") }
        var i = 0
        func skipWSAndComments(newlines: Bool) {
            while i < chars.count {
                let c = chars[i]
                if c == " " || c == "\t" || (newlines && c == "\n") {
                    i += 1
                } else if c == "#" {
                    while i < chars.count && chars[i] != "\n" { i += 1 }
                } else {
                    break
                }
            }
        }
        func parseEscape() throws -> Unicode.Scalar {
            i += 1
            guard i < chars.count else { throw TMTError("Unterminated escape in \(path)") }
            let kind = chars[i]
            i += 1
            switch kind {
            case "\"", "\\": return kind.unicodeScalars.first!
            case "n": return "\n"
            case "t": return "\t"
            case "r": return "\r"
            case "b": return "\u{8}"
            case "f": return "\u{c}"
            case "e": return "\u{1b}"
            case "x", "u", "U":
                let length = kind == "x" ? 2 : kind == "u" ? 4 : 8
                let digits = chars[i...].prefix(length)
                guard digits.count == length, digits.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                      let value = UInt32(String(digits), radix: 16), let scalar = Unicode.Scalar(value) else {
                    throw TMTError("Invalid Unicode escape in \(path)")
                }
                i += length
                return scalar
            default:
                // Only visible ASCII is repeated, because a line break or a tab would garble the message.
                let scalar = kind.unicodeScalars.first!
                let shown = ("!"..."~").contains(scalar) ? "'\\\(scalar)'" : String(format: "U+%04X", scalar.value)
                throw TMTError("Unsupported TOML escape \(shown) in \(path)")
            }
        }
        func parseString(quote: Character) throws -> String {
            i += 1
            var out = ""
            while i < chars.count {
                let c = chars[i]
                if c == quote { i += 1; return out }
                if c == "\n" { throw TMTError("Unterminated string in \(path)") }
                if quote == "\"", c == "\\" {
                    out.unicodeScalars.append(try parseEscape())
                } else {
                    out.append(c)
                    i += 1
                }
            }
            throw TMTError("Unterminated string in \(path)")
        }
        /// Checks an array or an inline table that has `depth` others around it.
        func requireNesting(_ depth: Int) throws {
            guard depth < maxNesting else { throw TMTError("Value is nested too deeply in \(path)") }
        }
        func parseValue(depth: Int) throws -> Any {
            skipWSAndComments(newlines: false)
            guard i < chars.count else { throw TMTError("Missing value in \(path)") }
            let c = chars[i]
            if c == "\"" || c == "'" { return try parseString(quote: c) }
            if c == "[" {
                try requireNesting(depth)
                i += 1
                var arr: [Any] = []
                while true {
                    skipWSAndComments(newlines: true)
                    guard i < chars.count else { throw TMTError("Unterminated array in \(path)") }
                    if chars[i] == "]" { i += 1; return arr }
                    arr.append(try parseValue(depth: depth + 1))
                    skipWSAndComments(newlines: true)
                    guard i < chars.count else { throw TMTError("Unterminated array in \(path)") }
                    if chars[i] == "," { i += 1; continue }
                    if chars[i] == "]" { i += 1; return arr }
                    throw TMTError("Expected ',' or ']' in array in \(path)")
                }
            }
            let start = i
            while i < chars.count && ![" ", "\t", "\n", "#", ",", "]"].contains(chars[i]) { i += 1 }
            let token = String(chars[start..<i])
            if token == "true" { return true }
            if token == "false" { return false }
            if isTOMLNumber(token) {
                let clean = token.replacingOccurrences(of: "_", with: "")
                if let iv = Int(clean) { return iv }
                if let dv = Double(clean), dv.isFinite { return dv }
            }
            throw TMTError("Invalid TOML value '\(token)' in \(path)")
        }

        func atLineEnd() -> Bool { i >= chars.count || chars[i] == "\n" }
        func requireLineEnd(after token: String) throws {
            skipWSAndComments(newlines: false)
            guard atLineEnd() else { throw TMTError("Unexpected trailing tokens after '\(token)' in \(path)") }
        }
        func consume(_ character: Character) -> Bool {
            guard i < chars.count, chars[i] == character else { return false }
            i += 1
            return true
        }
        /// Parses a key such as `a`, `"a b"`, or `a."b.c"` into its parts.
        func parseKeyPath() throws -> [String] {
            var parts: [String] = []
            repeat {
                skipWSAndComments(newlines: false)
                if i < chars.count, chars[i] == "\"" || chars[i] == "'" {
                    parts.append(try parseString(quote: chars[i]))
                } else {
                    let start = i
                    while i < chars.count, chars[i].isASCII, chars[i].isLetter || chars[i].isNumber || chars[i] == "_" || chars[i] == "-" { i += 1 }
                    guard i > start else { throw TMTError("Expected key in \(path)") }
                    parts.append(String(chars[start..<i]))
                }
                skipWSAndComments(newlines: false)
                guard parts.count <= maxNesting else { throw TMTError("Key is nested too deeply in \(path)") }
            } while consume(".")
            for part in parts { try requireAllowedName(part, path: path) }
            return parts
        }
        func parseHeader() throws -> (path: [String], isArray: Bool) {
            i += 1
            let isArray = consume("[")
            let name = try parseKeyPath()
            guard consume("]"), !isArray || consume("]") else { throw TMTError("Invalid TOML table header in \(path)") }
            try requireLineEnd(after: "[\(name.joined(separator: "."))]")
            return (name, isArray)
        }
        func skipSiblingString() throws {
            let quote = chars[i]
            let delimiter = [quote, quote, quote]
            guard chars[i...].starts(with: delimiter) else {
                return try requireAllowedValue(parseString(quote: quote), path: path)
            }
            i += 3
            while i < chars.count {
                if chars[i...].starts(with: delimiter) {
                    i += 3
                    // The string may end with up to two quotes of its own before the delimiter.
                    for _ in 0..<2 { _ = consume(quote) }
                    return
                }
                guard quote == "\"", chars[i] == "\\" else { i += 1; continue }
                // A backslash at the end of a line continues the string on the next one.
                let rest = chars[(i + 1)...].drop { $0 == " " || $0 == "\t" }
                if rest.first == "\n" { i = rest.startIndex } else { try requireAllowedValue(String(parseEscape()), path: path) }
            }
            throw TMTError("Unterminated string in \(path)")
        }
        func skipSiblingScalar() throws {
            func scan() -> String {
                let start = i
                while !atLineEnd(), ![" ", "\t", "#", ",", "=", "[", "]", "{", "}", "\"", "'"].contains(chars[i]) { i += 1 }
                return String(chars[start..<i])
            }
            var token = scan()
            // One space may separate a date from its time.
            if matches(token, datePattern), chars[i...].first == " ", chars[(i + 1)...].first?.isNumber == true {
                i += 1
                token += " " + scan()
            }
            guard isTOMLScalar(token) else { throw TMTError("Invalid TOML value '\(token)' in \(path)") }
        }
        /// Skips the elements of an array or an inline table up to its closing bracket. The inline tables of TOML 1.1 may
        /// also contain line breaks and a trailing comma, as arrays may.
        func skipSiblingElements(until closer: Character, depth: Int, _ skipElement: () throws -> Void) throws {
            try requireNesting(depth)
            i += 1
            while true {
                skipWSAndComments(newlines: true)
                if consume(closer) { return }
                guard i < chars.count else { break }
                try skipElement()
                skipWSAndComments(newlines: true)
                if consume(",") { continue }
                if consume(closer) { return }
                guard i >= chars.count else { throw TMTError("Expected ',' or '\(closer)' in \(path)") }
                break
            }
            throw TMTError("Unterminated array or table in \(path)")
        }
        func skipSiblingValue(depth: Int) throws {
            switch chars[i] {
            case "\"", "'": try skipSiblingString()
            case "[": try skipSiblingElements(until: "]", depth: depth) { try skipSiblingValue(depth: depth + 1) }
            case "{":
                let table = TOMLName(.table)
                try skipSiblingElements(until: "}", depth: depth) { _ = try skipSiblingAssignment(in: table, depth: depth + 1) }
            default: try skipSiblingScalar()
            }
        }
        /// Skips one `key = value` of another tool. Those tools may use values that this reader does not support, so the value
        /// is not kept, but its syntax is checked: a mistake there could otherwise swallow the `[swift]` table and its gates.
        func skipSiblingAssignment(in table: TOMLName, depth: Int) throws -> String {
            let keyPath = try parseKeyPath()
            let key = keyPath.joined(separator: ".")
            guard consume("=") else { throw TMTError("Expected '=' after '\(key)' in \(path)") }
            guard table.define(keyPath) else { throw TMTError("Duplicate configuration key '\(key)' in \(path)") }
            skipWSAndComments(newlines: false)
            guard !atLineEnd() else { throw TMTError("Missing value for '\(key)' in \(path)") }
            try skipSiblingValue(depth: depth)
            return key
        }

        while true {
            skipWSAndComments(newlines: true)
            if i >= chars.count { break }
            if chars[i] == "[" {
                let header = try parseHeader()
                let name = header.path.joined(separator: ".")
                let isSibling = siblingSections.contains(header.path[0])
                let isBackend = header.path.count == 2 && header.path[0] == "swift" && ["swiftpm", "xcode"].contains(header.path[1])
                let isOwn = header.path.count == 1 && ["swift", "swiftpm", "xcode"].contains(name)
                guard isSibling || (isOwn || isBackend) && !header.isArray else {
                    throw unknownSection(header.isArray ? "[\(name)]" : name)
                }
                current = header.path
                siblingTable = isSibling ? siblingRoot.open(current, isArray: header.isArray) : nil
                guard isSibling ? siblingTable != nil : declared.insert(current).inserted else {
                    throw TMTError("Duplicate configuration section '[\(name)]' in \(path)")
                }
                if isSibling { continue }
                guard result[current[0]] == nil else {
                    throw TMTError("Duplicate definition: '\(current[0])' is both a key and a table in \(path); move the key into [swift]")
                }
                if isBackend {
                    guard sections["swift"]?[current[1]] == nil else {
                        throw TMTError("'\(current[1])' is both a key and a table of [swift] in \(path); pass the project with --xcode instead")
                    }
                    sections["swift", default: [:]][current[1]] = [String: Any]()
                } else if sections[name] == nil {
                    sections[name] = [:]
                }
                continue
            }
            if let siblingTable {
                try requireLineEnd(after: skipSiblingAssignment(in: siblingTable, depth: 0))
                continue
            }
            let keyPath = try parseKeyPath()
            let key = keyPath.joined(separator: ".")
            guard keyPath.count == 1 else { throw TMTError("Dotted key '\(key)' is not supported in \(path); use a table header") }
            guard consume("=") else { throw TMTError("Expected '=' after '\(key)' in \(path)") }
            let value = try parseValue(depth: 0)
            var table = current.isEmpty ? result : sections[current[0]] ?? [:]
            if current.count == 2 { table = table[current[1]] as? [String: Any] ?? [:] }
            guard table.updateValue(value, forKey: key) == nil else {
                let place = current.isEmpty ? "" : " in '[\(current.joined(separator: "."))]'"
                throw TMTError("Duplicate configuration key '\(key)'\(place) in \(path)")
            }
            switch current.count {
            case 0: result = table
            case 1: sections[current[0]] = table
            default: sections[current[0]]?[current[1]] = table
            }
            try requireLineEnd(after: key)
        }
        return (result, sections)
    }
}
