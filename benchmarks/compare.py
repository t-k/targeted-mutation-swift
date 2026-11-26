#!/usr/bin/env python3
"""Compare identical Swift comparison edits against MutantKit 1.3.2."""
import argparse
import json
import os
from pathlib import Path
import platform
import statistics
import subprocess
import tempfile
import time


def fixture(root, count):
    files = {
        "Package.swift": """// swift-tools-version: 6.0
import PackageDescription
let package = Package(name: "Thresholds", targets: [
    .target(name: "Thresholds"),
    .testTarget(name: "ThresholdsTests", dependencies: ["Thresholds"])
])
""",
        "Sources/Thresholds/Thresholds.swift": "\n\n".join(
            f"public func threshold{i}(_ input: Int) -> Bool {{\n    return input >= {i + 20}\n}}"
            for i in range(count)
        ) + "\n",
        "Tests/ThresholdsTests/ThresholdsTests.swift": (
            "import Thresholds\nimport XCTest\n\nfinal class ThresholdsTests: XCTestCase {\n    func testThresholds() {\n"
            + "".join(
                f"        XCTAssertFalse(threshold{i}(0))\n        XCTAssertTrue(threshold{i}(100))\n"
                for i in range(count)
            )
            + "    }\n}\n"
        ),
        "mutantkit.yml": """version: 1
project:
  kind: swiftPackageMacOS
sources:
  include: [Sources/**]
tests:
  parallel: false
operators:
  profile: default
execution:
  strategy: schemata
  workers: 4
  budget:
    maxMutants: 500
""",
    }
    for path, contents in files.items():
        output = root / path
        output.parent.mkdir(parents=True, exist_ok=True)
        output.write_text(contents)


def run(args, env, codes=(0,), timeout=1800):
    start = time.perf_counter()
    result = subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout, text=True)
    elapsed = time.perf_counter() - start
    if result.returncode not in codes:
        raise RuntimeError(f"{args[0]} exited {result.returncode}\n{result.stdout[-3000:]}\n{result.stderr[-3000:]}")
    return elapsed, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tmt", type=Path, required=True)
    parser.add_argument("--mutantkit", type=Path, required=True)
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--sites", type=int, default=12)
    parser.add_argument("--runs", type=int, default=3)
    parser.add_argument("--warmup", type=int, default=1)
    parser.add_argument("--jobs", type=int, default=4)
    options = parser.parse_args()
    assert 1 <= options.sites <= 250 and options.runs >= 1 and options.warmup >= 0
    assert 1 <= options.jobs <= 8
    env = dict(os.environ)
    env["PATH"] = "/usr/bin:" + env.get("PATH", "")
    tools = (str(options.tmt.resolve()), str(options.mutantkit.resolve()))
    base = Path(tempfile.mkdtemp(prefix="tmt-swift-compare-"))
    try:
        project = base / "target"
        fixture(project, options.sites)
        plan = base / "plan.json"
        peer_flags = ["--project-root", str(project), "--config", str(project / "mutantkit.yml"),
                      "--workers", str(options.jobs), "--execution-profile", "optimized"]
        discover, _ = run([tools[1], "plan", *peer_flags, "--output", str(plan)], env)
        edits = json.loads(plan.read_text())["mutations"]
        expected = {(m["file"], m["line"], m["column"], m["originalText"], m["replacementText"]): m["id"] for m in edits}
        assert len(expected) == 2 * options.sites
        measurements = {"tmt-replay": [], "mutantkit": []}
        details = {}
        for i in range(options.warmup + options.runs):
            order = list(measurements)
            if i % 2:
                order.reverse()
            for name in order:
                if name == "tmt-replay":
                    seconds, stdout = run([tools[0], "analyze", str(project), "--full", "--rule", "comparison-boundary",
                                           "--rule", "comparison-negation", "--jobs", str(options.jobs), "--format", "json"], env, (2,))
                    report = json.loads(stdout)
                    found = {}
                    for finding in report["findings"]:
                        c = finding["candidate"]
                        key = c["file"], c["line"], c["column"], c["before"], c["after"]
                        found[expected[key]] = "killed" if finding["status"] == "killed" else "survived"
                        assert finding["status"] in {"killed", "source-survivor", "assertion-gap", "input-gap"}
                    assert report["stats"]["mutationReplays"] == 2 * options.sites
                    details[name] = report["stats"]
                else:
                    output = base / "mutantkit-result.json"
                    seconds, _ = run([tools[1], "run", *peer_flags, "--plan", str(plan), "--output", str(output),
                                      "--no-resume", "--no-history", "--require-schemata"], env)
                    report = json.loads(output.read_text())
                    found = peer_outcomes(report)
                    details[name] = {k: report[k] for k in ("score", "executionStrategy", "integrity") if k in report}
                    assert all(item.get("origin", "fresh") == "fresh" for item in report["results"])
                assert set(found) == set(expected.values()), (name, len(found))
                for (_, _, _, _, after), identifier in expected.items():
                    assert found[identifier] == ("survived" if after == ">" else "killed"), (name, after, found[identifier])
                if i >= options.warmup:
                    measurements[name].append(seconds)
                print(i, name, f"{seconds:.3f}s", flush=True)
        result = {
            "platform": platform.platform(),
            "swift": run(["/usr/bin/swift", "--version"], env)[1].strip(),
            "tmt": run([tools[0], "--version"], env)[1].strip(),
            "mutantkit": run([tools[1], "--version"], env)[1].splitlines()[0],
            "tmtMode": "full catalogue filtered to matching rules",
            "mutantkitMode": "optimized schemata using a precomputed plan",
            "operators": [">= → >", ">= → <"],
            "sites": options.sites,
            "workers": options.jobs,
            "warmup": options.warmup,
            "measuredPairs": options.runs,
            "peerPlanningSeconds": discover,
            "seconds": measurements,
            "medians": {name: statistics.median(times) for name, times in measurements.items()},
            "details": details,
        }
        options.output.parent.mkdir(parents=True, exist_ok=True)
        options.output.write_text(json.dumps(result, indent=2) + "\n")
    finally:
        import shutil
        shutil.rmtree(base)


def peer_outcomes(report):
    results = report.get("results")
    if not isinstance(results, list):
        raise ValueError(f"Unexpected MutantKit report keys: {list(report)}")
    found = {}
    for item in results:
        identifier = item["point"]["id"]
        verdict = item["outcome"]
        if not isinstance(identifier, str) or verdict not in {"survived", "killedByAssertion"}:
            raise ValueError(f"Unexpected MutantKit result: {item}")
        found[identifier] = "killed" if verdict == "killedByAssertion" else "survived"
    return found


if __name__ == "__main__":
    main()
