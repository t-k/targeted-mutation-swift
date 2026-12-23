import Foundation

struct SimulatorDevice: Equatable, Sendable {
    let udid: String
    let name: String
    let state: String
    let isAvailable: Bool
    let runtime: String
}

protocol SimulatorClient: Sendable {
    func listDevices() throws -> [SimulatorDevice]
    func cloneDevice(udid: String, name: String) throws -> String
    @discardableResult
    func shutdownDevice(udid: String) -> Bool
    @discardableResult
    func deleteDevice(udid: String) -> Bool
}

struct ParsedDestination: Equatable, Sendable {
    struct Part: Equatable, Sendable {
        let key: String
        let value: String
    }
    let raw: String
    let parts: [Part]

    init(_ raw: String) {
        self.raw = raw
        self.parts = raw.split(separator: ",").map { piece in
            let kv = piece.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(kv[0]).trimmingCharacters(in: .whitespaces)
            let value = kv.count == 2 ? String(kv[1]).trimmingCharacters(in: .whitespaces) : ""
            return Part(key: key, value: value)
        }
    }

    func value(for key: String) -> String? {
        parts.first { $0.key == key }?.value
    }

    var platform: String? { value(for: "platform") }
    var id: String? { value(for: "id") }
    var name: String? { value(for: "name") }
    var os: String? { value(for: "OS") }

    var isSimulator: Bool {
        guard let platform else { return false }
        return platform.contains("Simulator")
    }

    var isMacOS: Bool {
        platform == "macOS"
    }

    var expectedRuntimePlatformToken: String? {
        guard let platform else { return nil }
        if platform.hasPrefix("iOS") { return "iOS" }
        if platform.hasPrefix("tvOS") { return "tvOS" }
        if platform.hasPrefix("watchOS") { return "watchOS" }
        if platform.hasPrefix("visionOS") { return "xrOS" }
        return nil
    }

    func withDeviceID(_ udid: String) -> String {
        var rebuilt: [String] = []
        var sawID = false
        for part in parts {
            if part.key == "name" || part.key == "OS" { continue }
            if part.key == "id" {
                rebuilt.append("id=\(udid)")
                sawID = true
            } else if part.value.isEmpty {
                rebuilt.append(part.key)
            } else {
                rebuilt.append("\(part.key)=\(part.value)")
            }
        }
        if !sawID {
            rebuilt.append("id=\(udid)")
        }
        return rebuilt.joined(separator: ",")
    }
}

final class XCrunSimulatorClient: SimulatorClient, @unchecked Sendable {
    let xcrun: String

    init(xcrun: String = "/usr/bin/xcrun") {
        self.xcrun = xcrun
    }

    /// Runs a simctl command without consulting `Interruptions.requested` and writes stdout/stderr
    /// to temporary files so large outputs (e.g. `simctl list devices -j`) never deadlock a pipe buffer.
    private func runUninterruptible(_ args: [String], timeout: Double) -> (code: Int32, stdout: String, stderr: String) {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory
        let outURL = tmpDir.appendingPathComponent("tmt-simctl-out-\(UUID().uuidString)")
        let errURL = tmpDir.appendingPathComponent("tmt-simctl-err-\(UUID().uuidString)")
        _ = fm.createFile(atPath: outURL.path, contents: nil)
        _ = fm.createFile(atPath: errURL.path, contents: nil)
        defer {
            try? fm.removeItem(at: outURL)
            try? fm.removeItem(at: errURL)
        }
        guard let outHandle = try? FileHandle(forWritingTo: outURL),
              let errHandle = try? FileHandle(forWritingTo: errURL) else {
            return (-1, "", "Could not create temporary files for simctl output")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: xcrun)
        process.arguments = args
        process.standardOutput = outHandle
        process.standardError = errHandle
        do {
            try process.run()
        } catch {
            try? outHandle.close()
            try? errHandle.close()
            return (-1, "", String(describing: error))
        }
        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        if process.isRunning {
            process.terminate()
            let grace = Date().addingTimeInterval(2.0)
            while process.isRunning && Date() < grace {
                Thread.sleep(forTimeInterval: 0.05)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
            }
            process.waitUntilExit()
            try? outHandle.close()
            try? errHandle.close()
            return (-1, "", "timed out")
        }
        try? outHandle.close()
        try? errHandle.close()
        let outData = (try? Data(contentsOf: outURL)) ?? Data()
        let errData = (try? Data(contentsOf: errURL)) ?? Data()
        return (process.terminationStatus,
                String(decoding: outData, as: UTF8.self),
                String(decoding: errData, as: UTF8.self))
    }

    func listDevices() throws -> [SimulatorDevice] {
        let res = runUninterruptible(["simctl", "list", "devices", "-j"], timeout: 30)
        guard res.code == 0, let data = res.stdout.data(using: .utf8) else {
            let detail = res.stderr.isEmpty ? res.stdout : res.stderr
            throw TMTError("Could not list simulators via simctl: \(detail.prefix(200))")
        }
        return try Self.parseDeviceListJSON(data)
    }

    static func parseDeviceListJSON(_ data: Data) throws -> [SimulatorDevice] {
        struct Payload: Decodable {
            struct Entry: Decodable {
                let udid: String
                let name: String
                let state: String?
                let isAvailable: Bool?
            }
            let devices: [String: [Entry]]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        var result: [SimulatorDevice] = []
        for (runtime, entries) in payload.devices {
            for entry in entries {
                result.append(SimulatorDevice(
                    udid: entry.udid,
                    name: entry.name,
                    state: entry.state ?? "Unknown",
                    isAvailable: entry.isAvailable ?? true,
                    runtime: runtime
                ))
            }
        }
        return result
    }

    func cloneDevice(udid: String, name: String) throws -> String {
        let res = runUninterruptible(["simctl", "clone", udid, name], timeout: 120)
        let lines = res.stdout.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let clonedUDID = lines.last ?? ""
        guard res.code == 0, UUID(uuidString: clonedUDID) != nil else {
            let detail = res.stderr.isEmpty ? res.stdout : res.stderr
            throw TMTError("Could not clone simulator \(udid): \(detail.prefix(300))")
        }
        return clonedUDID
    }

    @discardableResult
    func shutdownDevice(udid: String) -> Bool {
        let res = runUninterruptible(["simctl", "shutdown", udid], timeout: 30)
        return res.code == 0
    }

    @discardableResult
    func deleteDevice(udid: String) -> Bool {
        let res = runUninterruptible(["simctl", "delete", udid], timeout: 30)
        return res.code == 0
    }
}

/// Manages cloned simulator destinations for parallel Xcode execution with guaranteed cleanup.
final class SimulatorPool: @unchecked Sendable {
    let destinations: [String]
    let baseUDID: String?
    let runPrefix: String?
    private let client: (any SimulatorClient)?
    private let lock = NSLock()
    private var clonedUDIDs: [String] = []
    private var owned = true

    private init(destinations: [String], baseUDID: String?, runPrefix: String?,
                 clonedUDIDs: [String], client: (any SimulatorClient)?) {
        self.destinations = destinations
        self.baseUDID = baseUDID
        self.runPrefix = runPrefix
        self.clonedUDIDs = clonedUDIDs
        self.client = client
    }

    deinit {
        _ = cleanup()
    }

    static func prepare(destination: String, workers: Int, xcrun: String = "/usr/bin/xcrun",
                        client: (any SimulatorClient)? = nil,
                        runID: String? = nil) throws -> SimulatorPool {
        let count = max(1, workers)
        let parsed = ParsedDestination(destination)
        if count <= 1 {
            return SimulatorPool(destinations: [destination],
                                 baseUDID: nil, runPrefix: nil, clonedUDIDs: [], client: nil)
        }
        if parsed.isMacOS {
            return SimulatorPool(destinations: Array(repeating: destination, count: count),
                                 baseUDID: nil, runPrefix: nil, clonedUDIDs: [], client: nil)
        }
        guard parsed.isSimulator else {
            throw TMTError("Parallel --workers (\(count)) is only supported for Simulator or macOS destinations, not '\(destination)'.")
        }
        let simClient = client ?? XCrunSimulatorClient(xcrun: xcrun)
        let devices = try simClient.listDevices()
        guard let base = resolveBaseDevice(parsed: parsed, devices: devices) else {
            throw TMTError("Could not resolve simulator destination '\(destination)' for parallel workers.")
        }
        let prefix = "tmt-worker-\(runID ?? String(UUID().uuidString.prefix(8)))"
        let pool = SimulatorPool(destinations: [parsed.withDeviceID(base.udid)],
                                 baseUDID: base.udid, runPrefix: prefix,
                                 clonedUDIDs: [], client: simClient)
        var allDestinations = [parsed.withDeviceID(base.udid)]
        var seenUDIDs: Set<String> = [base.udid.uppercased()]
        do {
            for index in 1..<count {
                if Interruptions.requested {
                    _ = pool.cleanup()
                    throw TMTError("Interrupted while cloning simulator workers")
                }
                let cloneName = "\(prefix)-\(index)"
                let clonedUDID = try simClient.cloneDevice(udid: base.udid, name: cloneName)
                guard seenUDIDs.insert(clonedUDID.uppercased()).inserted else {
                    throw TMTError("simctl clone returned a duplicate or base UDID: \(clonedUDID)")
                }
                pool.registerClone(clonedUDID)
                allDestinations.append(parsed.withDeviceID(clonedUDID))
            }
        } catch {
            _ = pool.cleanup()
            throw error
        }
        let transferred = pool.takeClones()
        return SimulatorPool(destinations: allDestinations, baseUDID: base.udid,
                             runPrefix: prefix, clonedUDIDs: transferred, client: simClient)
    }

    static func parseRuntimeInfo(_ runtime: String) -> (platform: String, version: [Int])? {
        // e.g. "com.apple.CoreSimulator.SimRuntime.iOS-18-10" or "iOS 18.10"
        let suffix = runtime.split(separator: ".").last.map(String.init) ?? runtime
        let parts = suffix.split(whereSeparator: { $0 == "-" || $0 == " " }).map(String.init)
        guard parts.count >= 2 else { return nil }
        let platform = parts[0]
        let versionParts = parts.dropFirst().compactMap { Int($0) }
        guard versionParts.count == parts.count - 1 else { return nil }
        return (platform, versionParts)
    }

    static func parseOSVersion(_ os: String) -> [Int]? {
        let parts = os.split(separator: ".").map(String.init)
        guard !parts.isEmpty else { return nil }
        let nums = parts.compactMap { Int($0) }
        guard nums.count == parts.count else { return nil }
        return nums
    }

    private static func compareVersions(_ lhs: [Int], _ rhs: [Int]) -> Int {
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let a = i < lhs.count ? lhs[i] : 0
            let b = i < rhs.count ? rhs[i] : 0
            if a != b { return a < b ? -1 : 1 }
        }
        return 0
    }

    private static func matchesOSVersion(runtime: [Int], requested: [Int]) -> Bool {
        guard requested.count <= runtime.count else { return false }
        for i in 0..<requested.count {
            if runtime[i] != requested[i] { return false }
        }
        // If requested has fewer components (e.g. "18.1" vs "18.1.0"), remaining components must be 0.
        for i in requested.count..<runtime.count {
            if runtime[i] != 0 { return false }
        }
        return true
    }

    static func resolveBaseDevice(parsed: ParsedDestination, devices: [SimulatorDevice]) -> SimulatorDevice? {
        let available = devices.filter(\.isAvailable)
        if let id = parsed.id, !id.isEmpty {
            return available.first { $0.udid.caseInsensitiveCompare(id) == .orderedSame }
                ?? devices.first { $0.udid.caseInsensitiveCompare(id) == .orderedSame }
        }
        if let name = parsed.name, !name.isEmpty {
            var matching = available.filter { $0.name == name }
            if let expectedPlatform = parsed.expectedRuntimePlatformToken {
                let platformFiltered = matching.filter { device in
                    guard let info = parseRuntimeInfo(device.runtime) else { return false }
                    if expectedPlatform == "xrOS" {
                        return info.platform == "xrOS" || info.platform == "visionOS"
                    }
                    return info.platform == expectedPlatform
                }
                if !platformFiltered.isEmpty || matching.contains(where: { parseRuntimeInfo($0.runtime) != nil }) {
                    matching = platformFiltered
                }
            }
            if let os = parsed.os, !os.isEmpty, os.lowercased() != "latest" {
                guard let requestedVersion = parseOSVersion(os) else { return nil }
                let exact = matching.filter { device in
                    guard let info = parseRuntimeInfo(device.runtime) else { return false }
                    return matchesOSVersion(runtime: info.version, requested: requestedVersion)
                }
                if let booted = exact.first(where: { $0.state == "Booted" }) {
                    return booted
                }
                return exact.first
            }
            if let booted = matching.first(where: { $0.state == "Booted" }) {
                return booted
            }
            return matching.sorted { a, b in
                let va = parseRuntimeInfo(a.runtime)?.version ?? []
                let vb = parseRuntimeInfo(b.runtime)?.version ?? []
                let cmp = compareVersions(va, vb)
                if cmp != 0 { return cmp > 0 }
                return a.udid < b.udid
            }.first
        }
        return nil
    }

    private func registerClone(_ udid: String) {
        lock.lock()
        if udid != baseUDID, !clonedUDIDs.contains(udid) {
            clonedUDIDs.append(udid)
        }
        lock.unlock()
    }

    private func takeClones() -> [String] {
        lock.lock()
        let taken = clonedUDIDs
        clonedUDIDs = []
        owned = false
        lock.unlock()
        return taken
    }

    /// Shuts down and deletes all cloned simulators (retaining any that fail to delete so
    /// subsequent cleanup attempts or warnings can surface them). Never deletes `baseUDID`.
    @discardableResult
    func cleanup() -> [String] {
        lock.lock()
        guard owned, let client else {
            lock.unlock()
            return []
        }
        var targets = Set(clonedUDIDs)
        lock.unlock()

        if let runPrefix, let devices = try? client.listDevices() {
            for device in devices where device.name.hasPrefix("\(runPrefix)-") {
                targets.insert(device.udid)
            }
        }
        if let baseUDID {
            targets.remove(baseUDID)
        }
        guard !targets.isEmpty else {
            lock.lock()
            clonedUDIDs = []
            owned = false
            lock.unlock()
            return []
        }

        var remaining: [String] = []
        for udid in targets.sorted() {
            var deleted = false
            for attempt in 0..<2 {
                _ = client.shutdownDevice(udid: udid)
                if client.deleteDevice(udid: udid) {
                    deleted = true
                    break
                }
                if attempt == 0 { Thread.sleep(forTimeInterval: 0.2) }
            }
            if !deleted {
                remaining.append(udid)
            }
        }

        lock.lock()
        clonedUDIDs = remaining
        if remaining.isEmpty {
            owned = false
        }
        lock.unlock()
        return remaining
    }
}
