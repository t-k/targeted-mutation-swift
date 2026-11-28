import Foundation
import Testing
@testable import TMTCore
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

private func sendRawHTTP(port: UInt16, raw: String) throws -> String {
    #if os(Linux)
    let streamType = Int32(SOCK_STREAM.rawValue)
    #else
    let streamType = SOCK_STREAM
    #endif
    let fd = socket(AF_INET, streamType, 0)
    guard fd >= 0 else { throw TMTError("socket failed") }
    defer { _ = close(fd) }
    var addr = sockaddr_in()
    #if canImport(Darwin)
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    #endif
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    let connected = withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connected == 0 else { throw TMTError("connect failed") }
    let bytes = Array(raw.utf8)
    _ = bytes.withUnsafeBytes { ptr in
        send(fd, ptr.baseAddress, ptr.count, 0)
    }
    var buf = [UInt8](repeating: 0, count: 1024)
    let n = recv(fd, &buf, buf.count, 0)
    guard n > 0 else { return "" }
    return String(decoding: buf[..<n], as: UTF8.self)
}

@Test func traceServerValidatesTokenPathTraversalAndIsolatesRuns() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-tracesrv-\(UUID())", isDirectory: true)
    let dirA = root.appendingPathComponent("runA", isDirectory: true)
    let dirB = root.appendingPathComponent("runB", isDirectory: true)
    try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let server = try TraceServer(targetDirectory: dirA)
    defer { server.stop() }
    #expect(server.port > 0)
    let tokenA = try #require(server.currentToken)
    #expect(tokenA.count == 32)

    func post(_ body: String, token: String = tokenA, method: String = "POST", path: String = "/trace",
              contentLengthOverride: String? = nil) throws -> String {
        let len = contentLengthOverride ?? String(body.utf8.count)
        let req = "\(method) \(path) HTTP/1.1\r\nHost: 127.0.0.1:\(server.port)\r\nX-TMT-Token: \(token)\r\nContent-Length: \(len)\r\nConnection: close\r\n\r\n\(body)"
        return try sendRawHTTP(port: server.port, raw: req)
    }

    // Valid event & nearest write to dirA
    let ok1 = try post("E r-0_10\nE v-0_10-1\nM 0_10 1234 17|0|21\n")
    #expect(ok1.hasPrefix("HTTP/1.1 204"))
    let obsA = Observations(path: dirA)
    #expect(obsA.reached("0_10"))
    #expect(obsA.results("0_10") == [true])
    let boundsA = try #require(obsA.nearestBounds("0_10"))
    #expect(boundsA.below == 17 && boundsA.equal == false && boundsA.above == 21)

    // Invalid token -> 403
    let badToken = try post("E r-0_99\n", token: "00000000000000000000000000000000")
    #expect(badToken.hasPrefix("HTTP/1.1 403"))
    #expect(!Observations(path: dirA).reached("0_99"))

    // Overflow / huge Content-Length -> 413 without crashing
    let overflowLen = try post("E r-0_10\n", contentLengthOverride: String(Int.max))
    #expect(overflowLen.hasPrefix("HTTP/1.1 413"))

    // Path traversal -> 400
    let traversal = try post("E ../escape\n")
    #expect(traversal.hasPrefix("HTTP/1.1 400"))

    // Method not allowed -> 405
    let badMethod = try post("E r-0_10\n", method: "GET")
    #expect(badMethod.hasPrefix("HTTP/1.1 405"))

    // Unknown path -> 404
    let badPath = try post("E r-0_10\n", path: "/other")
    #expect(badPath.hasPrefix("HTTP/1.1 404"))

    // Oversized body -> 413
    let huge = String(repeating: "A", count: 20_000)
    let tooLarge = try post(huge)
    #expect(tooLarge.hasPrefix("HTTP/1.1 413"))

    // Switching runs rotates token so delayed requests from runA are rejected (403)
    let envB = server.beginRun(traceDirectory: dirB)
    let tokenB = try #require(envB["TMT_SWIFT_RUN_TRACE_TOKEN"])
    #expect(tokenB != tokenA)
    let staleFromA = try post("E a-9\n", token: tokenA)
    #expect(staleFromA.hasPrefix("HTTP/1.1 403"))
    #expect(!Observations(path: dirB).activated(9))

    let ok2 = try post("E a-5\n", token: tokenB)
    #expect(ok2.hasPrefix("HTTP/1.1 204"))
    #expect(!Observations(path: dirA).activated(5))
    #expect(Observations(path: dirB).activated(5))
    #expect(!Observations(path: dirB).reached("0_10"))

    // Write failure returns 500 rather than silently returning 204
    let missingDir = root.appendingPathComponent("does-not-exist", isDirectory: true)
    let envMissing = server.beginRun(traceDirectory: missingDir)
    let tokenMissing = try #require(envMissing["TMT_SWIFT_RUN_TRACE_TOKEN"])
    let writeFail = try post("E r-0_10\n", token: tokenMissing)
    #expect(writeFail.hasPrefix("HTTP/1.1 500"))

    // endRun revokes active token and reports the write error
    #expect(server.endRun() == true)
    let afterEnd = try post("E r-0_10\n", token: tokenMissing)
    #expect(afterEnd.hasPrefix("HTTP/1.1 403"))
}

@Test func observationsMergeCombinesEventsAndNearestBounds() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-merge-\(UUID())", isDirectory: true)
    let d1 = root.appendingPathComponent("d1", isDirectory: true)
    let d2 = root.appendingPathComponent("d2", isDirectory: true)
    let merged = root.appendingPathComponent("merged", isDirectory: true)
    try FileManager.default.createDirectory(at: d1, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: d2, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    FileManager.default.createFile(atPath: d1.appendingPathComponent("r-0_1").path, contents: nil)
    try Data("10|0|30".utf8).write(to: d1.appendingPathComponent("m-0_1-100"))
    FileManager.default.createFile(atPath: d2.appendingPathComponent("r-0_2").path, contents: nil)
    try Data("17|1|19".utf8).write(to: d2.appendingPathComponent("m-0_1-100"))

    let obs = try Observations.merge([d1, d2], into: merged)
    #expect(obs.reached("0_1"))
    #expect(obs.reached("0_2"))
    let bounds = try #require(obs.nearestBounds("0_1"))
    #expect(bounds.below == 17)
    #expect(bounds.equal == true)
    #expect(bounds.above == 19)
}

@Test func xcuiBridgeWrapsLaunchCallsSafely() throws {
    let source = """
    import XCTest

    final class AppUITests: XCTestCase {
        @MainActor
        func testFlow() {
            let app = XCUIApplication()
            app.launchEnvironment["CUSTOM"] = "1"
            app.launch()
            XCUIApplication().launch()
            let maybeApp: XCUIApplication? = nil
            maybeApp?.launch()
        }
    }
    """
    let rewritten = try #require(XCUIBridge.instrument(source: source, file: "UITests/AppUITests.swift"))
    #expect(rewritten.contains("private func __tmt_xcui_"))
    #expect(rewritten.contains("(app).launch()"))
    #expect(rewritten.contains("(XCUIApplication()).launch()"))
    // Optional chaining should not be wrapped into invalid syntax
    #expect(rewritten.contains("maybeApp?.launch()"))
    // Idempotent: second call returns nil
    #expect(XCUIBridge.instrument(source: rewritten, file: "UITests/AppUITests.swift") == nil)
}

@Test func testFilterFormatsXcodeAndSwiftPMIdentifiers() {
    #expect(TestFilter.xcodeIdentifiers(for: ["xcode:AppUITests/FlowTests/testA", "xcode:AppUITests/FlowTests/testB"])
            == ["AppUITests/FlowTests/testA", "AppUITests/FlowTests/testB"])
    let enumeratedJSON = """
    {"errors":[],"values":[{"disabledTests":[],"enabledTests":[{"identifier":"DemoAppUITests/DemoAppUITests/testEligibilityFlow()"},{"identifier":"DemoAppUITests/DemoAppUITests/testDiscountFlow()"}],"testPlan":"DemoApp"}]}
    """
    let parsedEnum = XcodeFilterGuidance.parseEnumeratedTests(enumeratedJSON)
    #expect(parsedEnum == ["DemoAppUITests/DemoAppUITests/testDiscountFlow()", "DemoAppUITests/DemoAppUITests/testEligibilityFlow()"])
    let map = TestFilter.buildXcodeFilterMap(
        inventory: ["xcode:DemoAppUITests/testEligibilityFlow()", "xcode:DemoAppUITests/testDiscountFlow()"],
        enumerated: parsedEnum
    )
    #expect(TestFilter.xcodeIdentifiers(for: ["xcode:DemoAppUITests/testEligibilityFlow()"], filterMap: map)
            == ["DemoAppUITests/DemoAppUITests/testEligibilityFlow()"])
    #expect(TestFilter.xcodeIdentifiers(for: ["xcode:AppUITests/FlowTests/testA:skipped"]) == nil)
    #expect(TestFilter.xcodeIdentifiers(for: ["xctest:-[M.C m]"]) == nil)

    #expect(TestFilter.swiftPMRegex(for: ["xctest:-[DemoTests.MathTests testA]"])
            == "^DemoTests\\.MathTests/testA$")
    #expect(TestFilter.swiftPMRegex(for: ["swift-testing:DemoTests.Suite/check()"])
            == "^DemoTests\\.Suite\\/check\\(\\)$")
    let combined = TestFilter.swiftPMRegex(for: ["xctest:-[DemoTests.MathTests testA]", "swift-testing:DemoTests.Suite/check()"])
    #expect(combined == "^(?:DemoTests\\.MathTests/testA|DemoTests\\.Suite\\/check\\(\\))$")
    #expect(TestFilter.swiftPMRegex(for: ["xctest:-[DemoTests.MathTests testA]:skipped"]) == nil)
}

@Test func projectConfigParsesPerTestReachability() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-cfg-reach-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let toml = root.appendingPathComponent("tmt.toml")
    try "per_test_reachability = true\ndeterministic = true\n".write(to: toml, atomically: true, encoding: .utf8)
    let parsedToml = try ProjectConfig.load(from: toml)
    #expect(parsedToml.perTestReachability == true)
    #expect(parsedToml.deterministic == true)

    let json = root.appendingPathComponent("tmt.json")
    try "{\"per_test_reachability\": false}\n".write(to: json, atomically: true, encoding: .utf8)
    let parsedJson = try ProjectConfig.load(from: json)
    #expect(parsedJson.perTestReachability == false)
}

@Test func perTestReachabilityNarrowsReplaysAndRecordsReachedTests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("tmt-pertest-\(UUID())", isDirectory: true)
    let srcDir = root.appendingPathComponent("Sources/Demo", isDirectory: true)
    let testDir = root.appendingPathComponent("Tests/DemoTests", isDirectory: true)
    try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: testDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    try """
    // swift-tools-version: 6.0
    import PackageDescription
    let package = Package(
        name: "Demo",
        targets: [
            .target(name: "Demo"),
            .testTarget(name: "DemoTests", dependencies: ["Demo"])
        ]
    )
    """.write(to: root.appendingPathComponent("Package.swift"), atomically: true, encoding: .utf8)

    try """
    public func isEligible(_ age: Int) -> Bool {
        return age >= 18
    }

    public func hasDiscount(_ total: Int) -> Bool {
        return total >= 5000
    }
    """.write(to: srcDir.appendingPathComponent("Demo.swift"), atomically: true, encoding: .utf8)

    try """
    import Demo
    import XCTest

    final class DemoTests: XCTestCase {
        func testEligibility() {
            XCTAssertFalse(isEligible(17))
            XCTAssertTrue(isEligible(18))
        }

        func testDiscountWeak() {
            _ = hasDiscount(5000)
        }
    }
    """.write(to: testDir.appendingPathComponent("DemoTests.swift"), atomically: true, encoding: .utf8)

    #if os(macOS)
    let swift = "/usr/bin/swift"
    #else
    let swift = "swift"
    #endif

    // Deterministic + per-test reachability
    var detConfig = Configuration(project: root, swift: swift)
    detConfig.rules = ["comparison-boundary"]
    detConfig.deterministic = true
    detConfig.perTestReachability = true
    detConfig.assumeStandardIntegerOperators = true
    let detReport = try Campaign.run(detConfig)
    #expect(detReport.candidates == 2)
    #expect((detReport.stats.narrowedReplays ?? 0) == 2)

    let eligibleFinding = try #require(detReport.findings.first { $0.candidate.line == 2 })
    #expect(eligibleFinding.status == .killed)
    #expect(eligibleFinding.reachedTests?.count == 1)
    #expect(eligibleFinding.reachedTests?.first?.contains("testEligibility") == true)

    let discountFinding = try #require(detReport.findings.first { $0.candidate.line == 6 })
    #expect(discountFinding.status == .assertionGap)
    #expect(discountFinding.reachedTests?.count == 1)
    #expect(discountFinding.reachedTests?.first?.contains("testDiscountWeak") == true)
    #expect(discountFinding.detail?.contains("testDiscountWeak") == true)

    // Conventional + per-test reachability: killed stays narrowed, survivor falls back to full suite
    var convConfig = Configuration(project: root, swift: swift)
    convConfig.rules = ["comparison-boundary"]
    convConfig.deterministic = false
    convConfig.perTestReachability = true
    convConfig.assumeStandardIntegerOperators = true
    let convReport = try Campaign.run(convConfig)
    #expect(convReport.candidates == 2)
    #expect((convReport.stats.narrowedReplays ?? 0) == 2)
    // 2 narrowed replays + 1 full fallback for the surviving assertion-gap = 3 total replays
    #expect(convReport.stats.mutationReplays == 3)
    let convDiscount = try #require(convReport.findings.first { $0.candidate.line == 6 })
    #expect(convDiscount.status == .assertionGap)
}
