#!/usr/bin/env python3
"""Compare typed replay, identical edits, and an isolated SwiftPM build cache."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import time


MANIFEST = '''// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Rules", targets: [
    .target(name: "Rules"), .testTarget(name: "RulesTests", dependencies: ["Rules"])
])
'''
SOURCE = '''public func addTwo(_ x: Int) -> Int { x + 2 }
public func both(_ a: Bool, _ b: Bool) -> Bool { return a && b }
public func value() -> Bool { return true }
'''
TESTS = '''import Rules
import XCTest
final class RulesTests: XCTestCase {
    func testArithmetic() { XCTAssertEqual(addTwo(5), 7) }
    func testLogic() {
        XCTAssertTrue(both(true, true))
        XCTAssertFalse(both(true, false))
        XCTAssertFalse(both(false, true))
    }
    func testConstant() { XCTAssertTrue(Rules.value()) }
}
'''


def run(binary, project, command, *flags):
    arguments = [str(binary), command, str(project), '--full', '--jobs', '1', '--format', 'json', *flags]
    started = time.perf_counter()
    result = subprocess.run(arguments, capture_output=True, text=True, timeout=240,
                            env=os.environ | {'PATH': '/usr/bin:' + os.environ['PATH']})
    elapsed = time.perf_counter() - started
    if result.returncode != 0:
        raise RuntimeError(f'{command} exited {result.returncode}\n{result.stderr}\n{result.stdout[-2400:]}')
    return json.loads(result.stdout), elapsed


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--before', type=Path, required=True)
    parser.add_argument('--after', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--audit', action='store_true')
    options = parser.parse_args()
    results = {}
    with tempfile.TemporaryDirectory(prefix='tmt-swift-performance-') as folder:
        folder = Path(folder)
        project = folder / 'Rules'
        source = project / 'Sources/Rules/Rules.swift'
        tests = project / 'Tests/RulesTests/RulesTests.swift'
        for path, text in ((project / 'Package.swift', MANIFEST), (source, SOURCE), (tests, TESTS)):
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)
        digest = hashlib.sha256(source.read_bytes()).digest()
        old = options.before.resolve()
        new = options.after.resolve()
        candidates, _ = run(old, project, 'list')
        selected = {c['id'] for c in candidates if (
            (c['line'] == 1 and c['rule'] in ('arithmetic-operator', 'return-value')) or
            (c['line'] == 2 and c['rule'] in ('logical-operator', 'logical-operand', 'return-value')) or
            (c['line'] == 3 and c['before'] == 'true' and c['after'] == 'false'))}
        assert len(selected) == 12, selected
        flags = [word for identifier in sorted(selected) for word in ('--candidate', identifier)]
        cache = ('--build-cache', str(folder / 'cache'))
        cases = [('before', old, ()), ('after', new, ()), ('cache-cold', new, cache), ('cache-warm', new, cache)]
        if options.audit:
            cases.append(('audit', new, ('--audit',)))
        expected = None
        for label, binary, mode in cases:
            report, elapsed = run(binary, project, 'analyze', *flags, *mode)
            assert (report['candidates'], report['counts']) == (12, {'killed': 12}), report
            assert hashlib.sha256(source.read_bytes()).digest() == digest
            findings = {f['candidate']['id']: (f['status'], f['failedTests']) for f in report['findings']}
            assert set(findings) == selected, findings
            if expected is None:
                expected = findings
            assert findings == expected and all(tests for _, tests in findings.values()), findings
            stats = report['stats']
            if label == 'cache-cold':
                assert stats.get('buildCache') == 'miss', stats
            if label == 'cache-warm':
                assert stats.get('buildCache') == 'hit', stats
            if label != 'before':
                assert stats.get('reusedEdits') == 1 and stats['mutationReplays'] == 10, stats
                assert stats['sourceRuns'] == (11 if label == 'audit' else 1), stats
            results[label] = {'seconds': elapsed, 'stats': stats}
            options.output.write_text(json.dumps({'workers': 1, 'matchedEdits': 12, 'matchingVerdicts': report['counts'],
                                                  'scenarios': results}, indent=2) + '\n')
            print(f"{label}: {elapsed:.3f}s, {stats['builds']} builds, {stats['sourceRuns']} source executions", flush=True)


if __name__ == '__main__':
    main()
