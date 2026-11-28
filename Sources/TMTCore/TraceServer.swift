import Dispatch
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// Loopback-only HTTP trace collector for sandboxed/Simulator test processes (e.g., iOS XCUITest).
final class TraceServer: @unchecked Sendable {
    private struct ActiveRun {
        let token: String
        let directory: URL
        var hadWriteError: Bool = false
    }

    let port: UInt16
    var url: String { "http://127.0.0.1:\(port)" }

    private let listenFD: Int32
    private let lock = NSLock()
    private let ioLock = NSLock()
    private var activeRun: ActiveRun?
    private var activeClientFD: Int32 = -1
    private var stopped = false
    private let finished = DispatchSemaphore(value: 0)
    private let queue = DispatchQueue(label: "tmt.trace-server.accept", qos: .userInitiated)

    private static let maxRequestBytes = 16 * 1024
    private static let connectionDeadlineSeconds: Double = 2.0

    var currentToken: String? {
        lock.lock()
        defer { lock.unlock() }
        return activeRun?.token
    }

    init(targetDirectory: URL? = nil) throws {
        if let targetDirectory {
            self.activeRun = ActiveRun(token: Self.makeToken(), directory: targetDirectory)
        }

        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let fd = socket(AF_INET, streamType, 0)
        guard fd >= 0 else {
            throw TMTError("Could not create trace server socket: \(String(cString: strerror(errno)))")
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)

        var addr = sockaddr_in()
        #if canImport(Darwin)
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        #endif
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let err = errno
            close(fd)
            throw TMTError("Could not bind trace server socket: \(String(cString: strerror(err)))")
        }

        var bound = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &boundLen)
            }
        }
        guard nameResult == 0 else {
            let err = errno
            close(fd)
            throw TMTError("Could not inspect trace server port: \(String(cString: strerror(err)))")
        }
        let assignedPort = UInt16(bigEndian: bound.sin_port)
        guard assignedPort > 0 else {
            close(fd)
            throw TMTError("Trace server received invalid ephemeral port")
        }
        guard listen(fd, 64) == 0 else {
            let err = errno
            close(fd)
            throw TMTError("Could not listen on trace server socket: \(String(cString: strerror(err)))")
        }

        self.listenFD = fd
        self.port = assignedPort
        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    deinit {
        stop()
    }

    private static func makeToken() -> String {
        var rng = SystemRandomNumberGenerator()
        let hi = rng.next()
        let lo = rng.next()
        return String(format: "%016llx%016llx", hi, lo)
    }

    /// Starts a new isolated run with a fresh per-run token and waits for any prior write to settle.
    func beginRun(traceDirectory: URL) -> [String: String] {
        ioLock.lock()
        lock.lock()
        let token = Self.makeToken()
        activeRun = ActiveRun(token: token, directory: traceDirectory)
        lock.unlock()
        ioLock.unlock()
        return [
            "TMT_SWIFT_RUN_TRACE": traceDirectory.path,
            "TMT_SWIFT_RUN_TRACE_URL": url,
            "TMT_SWIFT_RUN_TRACE_TOKEN": token
        ]
    }

    /// Revokes the active run token, drains any in-flight write, and returns whether any trace write failed.
    @discardableResult
    func endRun() -> Bool {
        ioLock.lock()
        lock.lock()
        let failed = activeRun?.hadWriteError ?? false
        activeRun = nil
        lock.unlock()
        ioLock.unlock()
        return failed
    }

    func stop() {
        lock.lock()
        if stopped {
            lock.unlock()
            return
        }
        stopped = true
        activeRun = nil
        if activeClientFD >= 0 {
            _ = shutdown(activeClientFD, Int32(SHUT_RDWR))
        }
        lock.unlock()

        _ = shutdown(listenFD, Int32(SHUT_RDWR))
        _ = close(listenFD)
        #if os(Linux)
        let streamType = Int32(SOCK_STREAM.rawValue)
        #else
        let streamType = SOCK_STREAM
        #endif
        let wake = socket(AF_INET, streamType, 0)
        if wake >= 0 {
            var addr = sockaddr_in()
            #if canImport(Darwin)
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            #endif
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = port.bigEndian
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            _ = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(wake, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            _ = close(wake)
        }
        _ = finished.wait(timeout: .now() + .seconds(2))
    }

    private func isStopped() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func registerClient(_ fd: Int32) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if stopped { return false }
        activeClientFD = fd
        return true
    }

    private func unregisterAndCloseClient(_ fd: Int32) {
        lock.lock()
        if activeClientFD == fd { activeClientFD = -1 }
        _ = close(fd)
        lock.unlock()
    }

    private func acceptLoop() {
        defer { finished.signal() }
        while !isStopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 {
                if errno == EINTR { continue }
                if isStopped() { break }
                continue
            }
            guard registerClient(clientFD) else {
                _ = close(clientFD)
                break
            }
            handleClient(clientFD)
            unregisterAndCloseClient(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        #if canImport(Darwin)
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        #endif

        let deadline = ContinuousClock.now + .seconds(Self.connectionDeadlineSeconds)
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        var headerEnd: Int?
        var expectedBodyLength: Int?

        while true {
            if isStopped() { return }
            let remaining = ContinuousClock.now.duration(to: deadline).components
            let remainingSeconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
            if remainingSeconds <= 0 {
                sendResponse(fd, status: "408 Request Timeout")
                return
            }
            let sec = Int(remainingSeconds.rounded(.down))
            let usec = max(10_000, Int((remainingSeconds - Double(sec)) * 1_000_000))
            var tv = timeval(tv_sec: sec, tv_usec: suseconds_t(min(usec, 999_999)))
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let count = recv(fd, &chunk, chunk.count, 0)
            if count < 0 {
                if errno == EINTR { continue }
                return
            }
            if count == 0 { break }
            buffer.append(contentsOf: chunk[..<count])
            if buffer.count > Self.maxRequestBytes {
                sendResponse(fd, status: "413 Payload Too Large")
                return
            }
            if headerEnd == nil, let range = buffer.range(of: Data([13, 10, 13, 10])) {
                let endOffset = range.upperBound
                headerEnd = endOffset
                let headerText = String(decoding: buffer[..<range.lowerBound], as: UTF8.self)
                switch parseContentLength(headerText) {
                case .valid(let len):
                    if len > Self.maxRequestBytes - endOffset {
                        sendResponse(fd, status: "413 Payload Too Large")
                        return
                    }
                    expectedBodyLength = len
                case .missing:
                    expectedBodyLength = 0
                case .invalid:
                    sendResponse(fd, status: "400 Bad Request")
                    return
                }
            }
            if let end = headerEnd, let bodyLen = expectedBodyLength, buffer.count - end >= bodyLen {
                break
            }
        }

        guard let end = headerEnd, let bodyLen = expectedBodyLength else {
            sendResponse(fd, status: "400 Bad Request")
            return
        }
        guard bodyLen >= 0, buffer.count - end >= bodyLen else {
            sendResponse(fd, status: "400 Bad Request")
            return
        }
        let headerBytes = buffer[..<(end - 4)]
        let headerText = String(decoding: headerBytes, as: UTF8.self)
        let lines = headerText.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let requestLine = lines.first else {
            sendResponse(fd, status: "400 Bad Request")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendResponse(fd, status: "400 Bad Request")
            return
        }
        let method = parts[0]
        let path = parts[1]
        guard method == "POST" else {
            sendResponse(fd, status: "405 Method Not Allowed")
            return
        }
        guard path == "/trace" else {
            sendResponse(fd, status: "404 Not Found")
            return
        }

        var suppliedToken: String?
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "x-tmt-token" {
                suppliedToken = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
        }
        guard let suppliedToken else {
            sendResponse(fd, status: "403 Forbidden")
            return
        }

        let body = String(decoding: buffer[end..<(end + bodyLen)], as: UTF8.self)
        let status = recordAuthorized(token: suppliedToken, body: body)
        sendResponse(fd, status: status)
    }

    private enum ContentLengthResult {
        case valid(Int)
        case missing
        case invalid
    }

    private func parseContentLength(_ headerText: String) -> ContentLengthResult {
        var found: Int?
        for line in headerText.split(separator: "\r\n") {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            if name == "content-length" {
                let raw = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                guard !raw.isEmpty, raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }), let len = Int(raw), len >= 0 else {
                    return .invalid
                }
                if let existing = found, existing != len { return .invalid }
                found = len
            }
        }
        return found.map(ContentLengthResult.valid) ?? .missing
    }

    private func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8)
        let b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    private func recordAuthorized(token suppliedToken: String, body: String) -> String {
        ioLock.lock()
        defer { ioLock.unlock() }
        lock.lock()
        let current = activeRun
        lock.unlock()
        guard let current, constantTimeEqual(suppliedToken, current.token) else {
            return "403 Forbidden"
        }
        let lines = body.split(whereSeparator: \.isNewline)
        guard !lines.isEmpty else { return "400 Bad Request" }
        for rawLine in lines {
            let line = String(rawLine)
            if line.hasPrefix("E ") {
                let event = String(line.dropFirst(2))
                guard Self.isValidEventName(event) else { return "400 Bad Request" }
                let path = current.directory.appendingPathComponent(event).path
                if !FileManager.default.createFile(atPath: path, contents: nil) {
                    lock.lock(); activeRun?.hadWriteError = true; lock.unlock()
                    return "500 Internal Server Error"
                }
            } else if line.hasPrefix("M ") {
                let parts = line.dropFirst(2).split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
                guard parts.count == 3 else { return "400 Bad Request" }
                let site = String(parts[0])
                let pid = String(parts[1])
                let payload = String(parts[2])
                guard Self.isValidSiteName(site), Self.isValidPID(pid), Self.isValidNearestPayload(payload) else {
                    return "400 Bad Request"
                }
                let fileURL = current.directory.appendingPathComponent("m-\(site)-\(pid)")
                do {
                    try Data(payload.utf8).write(to: fileURL, options: .atomic)
                } catch {
                    lock.lock(); activeRun?.hadWriteError = true; lock.unlock()
                    return "500 Internal Server Error"
                }
            } else {
                return "400 Bad Request"
            }
        }
        return "204 No Content"
    }

    private func sendResponse(_ fd: Int32, status: String) {
        let text = "HTTP/1.1 \(status)\r\nConnection: close\r\nContent-Length: 0\r\n\r\n"
        let bytes = Array(text.utf8)
        #if os(Linux)
        let flags = Int32(MSG_NOSIGNAL)
        #else
        let flags: Int32 = 0
        #endif
        _ = bytes.withUnsafeBytes { ptr in
            send(fd, ptr.baseAddress, ptr.count, flags)
        }
    }

    static func isValidEventName(_ name: String) -> Bool {
        guard !name.isEmpty, name.utf8.count <= 128, name != ".", name != ".." else { return false }
        return name.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 45 || b == 95
        }
    }

    static func isValidSiteName(_ site: String) -> Bool {
        guard !site.isEmpty, site.utf8.count <= 64 else { return false }
        return site.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 95
        }
    }

    static func isValidPID(_ pid: String) -> Bool {
        guard !pid.isEmpty, pid.utf8.count <= 16 else { return false }
        return pid.utf8.allSatisfy { $0 >= 48 && $0 <= 57 }
    }

    static func isValidNearestPayload(_ payload: String) -> Bool {
        guard !payload.isEmpty, payload.utf8.count <= 64 else { return false }
        let parts = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 3 else { return false }
        if !parts[0].isEmpty && Int(parts[0]) == nil { return false }
        if parts[1] != "0" && parts[1] != "1" { return false }
        if !parts[2].isEmpty && Int(parts[2]) == nil { return false }
        return true
    }
}
