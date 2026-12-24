#!/usr/bin/env python3
"""Compare the cost and the findings of the default profile and the full catalogue on one SwiftPM package.

Each function marked `gap` has a test that misses one realistic mistake. The report counts how many such functions each run identifies. The package also contains code no test calls.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import time


MANIFEST = '''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Shop", targets: [
    .target(name: "Shop"), .testTarget(name: "ShopTests", dependencies: ["Shop"])
])
'''
SOURCE = '''public struct Line: Sendable {
    public var name: String
    public var price: Int
    public var count: Int
    public var note: String?
    public init(name: String, price: Int, count: Int, note: String? = nil) {
        self.name = name; self.price = price; self.count = count; self.note = note
    }
}

public enum OrderError: Error, Equatable { case empty, tooMany(Int) }

public enum Shop {
    // gap: comparison (no test at the limit)
    public static func isAdult(_ age: Int) -> Bool {
        age >= 18
    }

    // gap: logical (no test with only one condition true)
    public static func canCheckOut(signedIn: Bool, items: Int) -> Bool {
        signedIn && items > 0
    }

    // gap: arithmetic (the test uses a count of one)
    public static func total(_ line: Line) -> Int {
        line.price * line.count
    }

    // gap: arithmetic (the test uses no shipping cost)
    public static func withShipping(_ amount: Int, shipping: Int) -> Int {
        let sum = amount + shipping
        return sum
    }

    // gap: min/max (the test uses equal values)
    public static func cheapest(_ a: Int, _ b: Int) -> Int {
        min(a, b)
    }

    // gap: order (the test uses one line)
    public static func names(_ lines: [Line]) -> [String] {
        lines.map(\\.name).sorted()
    }

    // gap: collection (the test uses one line)
    public static func newest(_ lines: [Line]) -> String {
        guard let line = lines.last else { return "-" }
        return line.name
    }

    // gap: collection (no list with mixed results)
    public static func allAvailable(_ counts: [Int]) -> Bool {
        let result = counts.allSatisfy { $0 > 0 }
        return result
    }

    // gap: optional (no line without a note)
    public static func note(_ line: Line) -> String {
        let text = line.note ?? "none"
        return text
    }

    // gap: guard (the empty order is never tested)
    public static func average(_ lines: [Line]) throws -> Int {
        guard !lines.isEmpty else { throw OrderError.empty }
        var sum = 0
        for line in lines { sum += line.price }
        return sum / lines.count
    }

    // gap: error (the test ignores the result)
    public static func averageOrZero(_ lines: [Line]) throws -> Int {
        do {
            return try checkedAverage(lines)
        } catch {
            return 0
        }
    }

    static func checkedAverage(_ lines: [Line]) throws -> Int {
        if lines.isEmpty { throw OrderError.empty }
        return lines.map(\\.price).reduce(0) { $0 + $1 } / lines.count
    }

    // complete tests
    public static func discount(_ amount: Int, member: Bool) -> Int {
        if member && amount >= 100 { return amount - amount / 10 }
        return amount
    }

    public static func find(_ name: String, in lines: [Line]) -> Int? {
        for index in 0..<lines.count where lines[index].name == name {
            return index
        }
        return nil
    }

    // never called by a test
    public static func loyaltyPoints(_ amount: Int, years: Int) -> Int {
        let base = amount / 10 + years * 5
        if years > 10 || amount > 1000 { return base * 2 }
        return max(base, 1)
    }

    public static func label(_ line: Line) -> String {
        let extra = line.note ?? "no note"
        return line.count == 1 ? line.name : line.name + " (" + extra + ")"
    }
}
'''
TESTS = '''import Testing
@testable import Shop

private let tea = Line(name: "tea", price: 40, count: 1, note: "green")

@Test func adult() { #expect(Shop.isAdult(30)); #expect(!Shop.isAdult(10)) }
@Test func checkOut() { #expect(Shop.canCheckOut(signedIn: true, items: 2)); #expect(!Shop.canCheckOut(signedIn: false, items: 0)) }
@Test func total() { #expect(Shop.total(tea) == 40) }
@Test func shipping() { #expect(Shop.withShipping(40, shipping: 0) == 40) }
@Test func cheapest() { #expect(Shop.cheapest(3, 3) == 3) }
@Test func names() { #expect(Shop.names([tea]) == ["tea"]) }
@Test func newest() { #expect(Shop.newest([tea]) == "tea"); #expect(Shop.newest([]) == "-") }
@Test func available() { #expect(Shop.allAvailable([1, 2])); #expect(!Shop.allAvailable([0, 0])) }
@Test func note() { #expect(Shop.note(tea) == "green") }
@Test func average() throws { #expect(try Shop.average([tea, Line(name: "cup", price: 60, count: 2)]) == 50) }
@Test func averageOrZero() throws {
    #expect(try Shop.averageOrZero([tea, tea]) == 40)
    _ = try? Shop.averageOrZero([])
}
@Test func discount() {
    #expect(Shop.discount(100, member: true) == 90); #expect(Shop.discount(99, member: true) == 99)
    #expect(Shop.discount(200, member: false) == 200); #expect(Shop.discount(101, member: true) == 91)
}
@Test func find() {
    let lines = [tea, Line(name: "cup", price: 60, count: 2), Line(name: "cup", price: 70, count: 1)]
    #expect(Shop.find("cup", in: lines) == 1); #expect(Shop.find("tea", in: lines) == 0); #expect(Shop.find("pot", in: lines) == nil)
}
'''
QUICK_SOURCE = """public enum Shop {
    // gap: no test at 18
    public static func adult(_ age: Int) -> Bool {
        age >= 18
    }
    // gap: no mixed input
    public static func checkout(_ member: Bool, _ paid: Bool) -> Bool {
        member && paid
    }
    // gap: only single units
    public static func total(_ unitPrice: Int, _ count: Int) -> Int {
        unitPrice * count
    }
    // gap: no distinct prices
    public static func cheaper(_ a: Int, _ b: Int) -> Int {
        min(a, b)
    }
    // gap: no missing value
    public static func points(_ credit: Int?, _ fallback: Int) -> Int {
        credit ?? fallback
    }
    public static func unused(_ price: Int, _ discount: Int) -> Int {
        price - discount
    }
}
"""
QUICK_TESTS = """import XCTest
import Shop
final class ShopTests: XCTestCase {
    func testOrder() {
        XCTAssertTrue(Shop.adult(19))
        XCTAssertFalse(Shop.adult(17))
        XCTAssertTrue(Shop.checkout(true, true))
        XCTAssertFalse(Shop.checkout(false, false))
        XCTAssertEqual(Shop.total(20, 1), 20)
        XCTAssertEqual(Shop.cheaper(5, 5), 5)
        XCTAssertEqual(Shop.points(2, 0), 2)
    }
}
"""
GAPS = ('input-gap', 'assertion-gap', 'source-survivor')


def weak_functions(source):
    """Maps the first and last line of every function marked `gap` to its name."""
    lines = source.split('\n')
    found = {}
    for index, line in enumerate(lines):
        if line.strip().startswith('// gap:'):
            name = re.search(r'func (\w+)', lines[index + 1]).group(1)
            end = next(i for i in range(index + 1, len(lines)) if lines[i] == '    }')
            found[name] = (index + 1, end + 1)
    return found


def measure(label, binary, project, flags, source):
    started = time.perf_counter()
    result = subprocess.run([str(binary), 'analyze', str(project), '--jobs', '2', '--no-config', '--format', 'json', *flags],
                            capture_output=True, text=True, timeout=1500,
                            env=os.environ | {'PATH': '/usr/bin:' + os.environ['PATH']})
    elapsed = time.perf_counter() - started
    if result.returncode not in (0, 2, 3):
        raise RuntimeError(f'{label} exited {result.returncode}\n{result.stderr}\n{result.stdout[-2400:]}')
    report = json.loads(result.stdout)
    weak = weak_functions(source)
    gaps = [f['candidate'] for f in report['findings'] if f['status'] in GAPS]
    seen = sorted(name for name, (first, last) in weak.items() if any(first <= c['line'] <= last for c in gaps))
    stats = report['stats']
    return label, {
        'seconds': round(elapsed, 1), 'exit': result.returncode, 'candidates': report['candidates'], 'counts': report['counts'],
        'sharedBuilds': stats.get('timing', {}).get('shared-build', {}).get('invocations', 0),
        'builds': stats['builds'], 'sharedReplays': stats['mutationReplays'], 'sourceRuns': stats['sourceRuns'],
        'weakFunctionsFound': len(seen), 'weakFunctions': len(weak), 'missed': sorted(set(weak) - set(seen)),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=Path, help='an earlier build of the tool')
    parser.add_argument('--after', type=Path, required=True)
    parser.add_argument('--output', type=Path)
    parser.add_argument('--full', action='store_true', help='also run --full with every given build')
    parser.add_argument('--quick', action='store_true', help='use a smaller XCTest checkout example with five missed cases and the native SwiftPM build system')
    parser.add_argument('--parallel', action='store_true', help='run the cases side by side; use it for counts, not for times')
    options = parser.parse_args()
    source, tests = (QUICK_SOURCE, QUICK_TESTS) if options.quick else (SOURCE, TESTS)
    flags = ['--swift-build-system', 'native'] if options.quick else []
    cases = []
    for name, binary in (('before', options.before), ('after', options.after)):
        if binary:
            cases.append((f'{name} default', binary.resolve(), flags))
            if options.full:
                cases.append((f'{name} full', binary.resolve(), flags + ['--full']))
    results = {}
    with tempfile.TemporaryDirectory(prefix='tmt-swift-profiles-') as folder:
        project = Path(folder) / 'Shop'
        for path, text in (('Package.swift', MANIFEST), ('Sources/Shop/Shop.swift', source), ('Tests/ShopTests/ShopTests.swift', tests)):
            (project / path).parent.mkdir(parents=True, exist_ok=True)
            (project / path).write_text(text)
        with ThreadPoolExecutor(max_workers=len(cases) if options.parallel else 1) as pool:
            for label, result in pool.map(lambda case: measure(case[0], case[1], project, case[2], source), cases):
                results[label] = result
                print(label, json.dumps(result), flush=True)
    if options.output:
        options.output.write_text(json.dumps(results, indent=2) + '\n')


if __name__ == '__main__':
    main()
