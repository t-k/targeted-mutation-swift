#!/usr/bin/env python3
"""Package release tarballs, SwiftPM artifact bundle, binary plugin package, Homebrew formula, and checksums."""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import stat
import tarfile
import zipfile

TOOL_NAME = "targeted-mutation-swift"
REPO_SLUG = "t-k/targeted-mutation-swift"


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def make_tarball(binary: Path, output: Path, license_file: Path, readme_file: Path) -> str:
    with tarfile.open(output, "w:gz") as tf:
        info = tf.gettarinfo(str(binary), arcname=TOOL_NAME)
        info.mode = 0o755
        with binary.open("rb") as f:
            tf.addfile(info, f)
        for extra in (license_file, readme_file):
            if extra.exists():
                tf.add(str(extra), arcname=extra.name)
    return sha256_file(output)


def make_artifact_bundle(version: str, variants: list[tuple[str, str, Path]], output: Path) -> str:
    bundle_root = f"{TOOL_NAME}.artifactbundle"
    manifest = {
        "schemaVersion": "1.0",
        "artifacts": {
            TOOL_NAME: {
                "version": version,
                "type": "executable",
                "variants": [
                    {
                        "path": f"{TOOL_NAME}-{version}-{slug}/bin/{TOOL_NAME}",
                        "supportedTriples": [triple],
                    }
                    for slug, triple, _ in variants
                ],
            }
        },
    }
    with zipfile.ZipFile(output, "w", compression=zipfile.ZIP_DEFLATED) as zf:
        zf.writestr(f"{bundle_root}/info.json", json.dumps(manifest, indent=2) + "\n")
        for slug, _, binary in variants:
            arcname = f"{bundle_root}/{TOOL_NAME}-{version}-{slug}/bin/{TOOL_NAME}"
            zinfo = zipfile.ZipInfo(arcname)
            zinfo.external_attr = (stat.S_IFREG | 0o755) << 16
            zf.writestr(zinfo, binary.read_bytes())
    return sha256_file(output)


def render_homebrew_formula(tag: str, version: str, macos_sha: str | None, linux_sha: str | None) -> str:
    lines = [
        "class TargetedMutationSwift < Formula",
        '  desc "Targeted mutation testing for Swift (SwiftPM and Xcode)"',
        f'  homepage "https://github.com/{REPO_SLUG}"',
        f'  version "{version}"',
        '  license "Apache-2.0"',
        "",
    ]
    if macos_sha:
        lines += [
            "  on_macos do",
            "    on_arm do",
            f'      url "https://github.com/{REPO_SLUG}/releases/download/{tag}/{TOOL_NAME}-{tag}-macos-arm64.tar.gz"',
            f'      sha256 "{macos_sha}"',
            "    end",
            "  end",
            "",
        ]
    if linux_sha:
        lines += [
            "  on_linux do",
            "    on_intel do",
            f'      url "https://github.com/{REPO_SLUG}/releases/download/{tag}/{TOOL_NAME}-{tag}-linux-x86_64.tar.gz"',
            f'      sha256 "{linux_sha}"',
            "    end",
            "  end",
            "",
        ]
    lines += [
        "  def install",
        f'    bin.install "{TOOL_NAME}"',
        "  end",
        "",
        "  test do",
        f'    assert_match "{version}", shell_output("#{{bin}}/{TOOL_NAME} --version")',
        "  end",
        "end",
        "",
    ]
    return "\n".join(lines)


def render_binary_package_swift(tag: str, bundle_sha: str) -> str:
    return f"""// swift-tools-version: 6.0
// Prebuilt binaryTarget manifest for SwiftPM Command Plugin consumers (no swift-syntax build required).
import PackageDescription

let package = Package(
    name: "targeted-mutation-swift-plugin",
    platforms: [.macOS(.v13)],
    products: [
        .plugin(name: "TMTPlugin", targets: ["TMTPlugin"])
    ],
    targets: [
        .binaryTarget(
            name: "{TOOL_NAME}",
            url: "https://github.com/{REPO_SLUG}/releases/download/{tag}/{TOOL_NAME}.artifactbundle.zip",
            checksum: "{bundle_sha}"
        ),
        .plugin(
            name: "TMTPlugin",
            capability: .command(
                intent: .custom(
                    verb: "tmt",
                    description: "Run targeted mutation testing on this Swift package"
                )
            ),
            dependencies: ["{TOOL_NAME}"]
        )
    ]
)
"""


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--tag", required=True, help="Release tag (e.g. v0.1.0)")
    parser.add_argument("--macos-arm64", type=Path, help="Path to macOS arm64 binary")
    parser.add_argument("--linux-x86-64", type=Path, help="Path to Linux x86_64 binary")
    parser.add_argument("--output-dir", type=Path, required=True)
    args = parser.parse_args()

    version = args.tag.lstrip("v")
    out = args.output_dir
    out.mkdir(parents=True, exist_ok=True)
    repo_root = Path(__file__).resolve().parent.parent
    license_file = repo_root / "LICENSE"
    readme_file = repo_root / "README.md"

    variants: list[tuple[str, str, Path]] = []
    checksums: list[tuple[str, str]] = []
    macos_sha = None
    linux_sha = None

    if args.macos_arm64:
        tar_path = out / f"{TOOL_NAME}-{args.tag}-macos-arm64.tar.gz"
        macos_sha = make_tarball(args.macos_arm64, tar_path, license_file, readme_file)
        checksums.append((macos_sha, tar_path.name))
        variants.append(("macos-arm64", "arm64-apple-macosx", args.macos_arm64))

    if args.linux_x86_64:
        tar_path = out / f"{TOOL_NAME}-{args.tag}-linux-x86_64.tar.gz"
        linux_sha = make_tarball(args.linux_x86_64, tar_path, license_file, readme_file)
        checksums.append((linux_sha, tar_path.name))
        variants.append(("linux-x86_64", "x86_64-unknown-linux-gnu", args.linux_x86_64))

    if not variants:
        raise SystemExit("At least one platform binary must be provided")

    bundle_path = out / f"{TOOL_NAME}.artifactbundle.zip"
    bundle_sha = make_artifact_bundle(version, variants, bundle_path)
    checksums.append((bundle_sha, bundle_path.name))

    formula_path = out / f"{TOOL_NAME}.rb"
    formula_path.write_text(render_homebrew_formula(args.tag, version, macos_sha, linux_sha), encoding="utf-8")
    checksums.append((sha256_file(formula_path), formula_path.name))

    plugin_tar = out / f"{TOOL_NAME}-plugin-{args.tag}.tar.gz"
    plugin_src = repo_root / "Plugins/TMTPlugin/TMTPlugin.swift"
    manifest_bytes = render_binary_package_swift(args.tag, bundle_sha).encode("utf-8")
    with tarfile.open(plugin_tar, "w:gz") as tf:
        manifest_info = tarfile.TarInfo(name=f"{TOOL_NAME}-plugin/Package.swift")
        manifest_info.size = len(manifest_bytes)
        manifest_info.mode = 0o644
        tf.addfile(manifest_info, io.BytesIO(manifest_bytes))
        if plugin_src.exists():
            tf.add(str(plugin_src), arcname=f"{TOOL_NAME}-plugin/Plugins/TMTPlugin/TMTPlugin.swift")
        if license_file.exists():
            tf.add(str(license_file), arcname=f"{TOOL_NAME}-plugin/LICENSE")
    checksums.append((sha256_file(plugin_tar), plugin_tar.name))

    sums_path = out / "SHA256SUMS.txt"
    sums_path.write_text("".join(f"{digest}  {name}\n" for digest, name in checksums), encoding="utf-8")
    print(f"Packaged release artifacts for {args.tag} in {out}")


if __name__ == "__main__":
    main()
