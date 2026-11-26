#!/usr/bin/env python3
"""Exercise the CLI against both SwiftPM test frameworks and the source oracle."""
import argparse
import hashlib
import json
from pathlib import Path
import shutil
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("binary", type=Path)
parser.add_argument("--xcode", action="store_true")
parser.add_argument("--xcode-only", action="store_true")
parser.add_argument("--swift-build-system", choices=["native", "swiftbuild"])
options = parser.parse_args()
binary = str(options.binary.resolve())
fixtures = Path(__file__).resolve().parent / "fixtures"

def run(*args, expected):
    result = subprocess.run([binary, *map(str, args)], stdout=subprocess.PIPE,
                            stderr=subprocess.PIPE, text=True, timeout=1200)
    if result.returncode != expected:
        raise RuntimeError(f"exit {result.returncode}, want {expected}\n{result.stdout}\n{result.stderr}")
    return json.loads(result.stdout)

with tempfile.TemporaryDirectory(prefix="tmt-swift-smoke-") as folder:
    root = Path(folder)
    if not options.xcode_only:
        project = root / "mixed"
        shutil.copytree(fixtures / "mixed", project)
        source = project / "Sources/Rules/Rules.swift"
        original = hashlib.sha256(source.read_bytes()).digest()
        args = [project, "--format", "json", "--jobs", "2"]
        if options.swift_build_system:
            args += ["--swift-build-system", options.swift_build_system]
        listing = run("list", *args, expected=0)
        boundary = {c["line"]: c for c in listing if c["rule"] == "comparison-boundary"}
        xctest = next(c for c in listing if c["line"] == 2 and c["rule"] == "comparison-negation")
        assert len(boundary) == 4
        checkpoint = project / "checkpoint.jsonl"
        cmd = [*args, "--rule", "comparison-boundary", "--rule", "comparison-negation",
               "--deterministic", "--assume-standard-integer-operators", "--audit",
               "--checkpoint", checkpoint]
        report = run(*cmd, expected=2)
        assert report["candidates"] == 8
        assert report["stats"]["mutationReplays"] > 0 and report["stats"]["sourceRuns"] == 8, report
        findings = {f["candidate"]["id"]: f for f in report["findings"]}
        assert findings[boundary[2]["id"]]["status"] == "input-gap"
        assert findings[boundary[6]["id"]]["status"] == "killed"
        assert findings[boundary[6]["id"]]["failedTests"][0].startswith("swift-testing:")
        assert findings[xctest["id"]]["status"] == "killed"
        assert findings[xctest["id"]]["failedTests"][0].startswith("xctest:")
        assert findings[boundary[10]["id"]]["status"] == "assertion-gap"
        assert findings[boundary[14]["id"]]["status"] == "unreached"
        assert hashlib.sha256(source.read_bytes()).digest() == original
        assert run(*cmd, "--resume", expected=2)["stats"]["resumed"] == 8
        assert hashlib.sha256(source.read_bytes()).digest() == original
        shards = [run("list", *args, "--shard", f"{i}/2", expected=0) for i in (0, 1)]
        assert {m["id"] for m in shards[0]}.isdisjoint(m["id"] for m in shards[1])
        assert {m["id"] for shard in shards for m in shard} == {m["id"] for m in listing}
        print("SwiftPM, mixed test failure attribution, source audit, resume, and sharding passed")

    if options.xcode or options.xcode_only:
        project = root / "xcode"
        shutil.copytree(fixtures / "xcode", project)
        subprocess.run(["xcodegen", "generate", "--spec", "project.yml"], cwd=project, check=True, timeout=30)
        args = [project, "--xcode", "Rules.xcodeproj", "--scheme", "Rules", "--format", "json"]
        candidates = run("list", *args, "--rule", "comparison-boundary", expected=0)
        target = next(c for c in candidates if c["line"] == 2)
        report = run(*args, "--candidate", target["id"], expected=0)
        assert report["counts"] == {"killed": 1}, report
        print("Xcode source-replay kill passed")
