#!/usr/bin/env python3

import argparse
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import subprocess


FRAMEWORKS = {
    "ffmpeg": "xcframeworks/FFmpeg.xcframework",
    "opus": "xcframeworks/Opus.xcframework",
    "sdl": "xcframeworks/SDL2.xcframework",
    "openssl": "Packages/OpenSSL.xcframework",
}
ARCHITECTURES = {"arm64", "x86_64"}
RELEASE_CPES = {
    "openssl": ("openssl", "openssl"),
    "sdl": ("libsdl", "simple_directmedia_layer"),
}


def bundle_file(bundle, path):
    resolved = path.resolve(strict=True)
    if not resolved.is_relative_to(bundle) or not resolved.is_file():
        raise ValueError(f"{bundle.name} contains an invalid input path")
    return resolved


def read_version(name, bundle, library, binary, slice_dir, entry):
    if name == "sdl":
        with bundle_file(bundle, library / "Resources/Info.plist").open("rb") as source:
            return plistlib.load(source)["CFBundleShortVersionString"]
    if name == "opus":
        readings = set(re.findall(rb"\blibopus ([0-9]+\.[0-9]+(?:\.[0-9]+)?(?:-git)?)\x00", binary.read_bytes()))
        if len(readings) != 1:
            raise ValueError("Opus version is missing or ambiguous")
        return readings.pop().decode("ascii")
    if name == "openssl":
        header = library / "Headers/opensslv.h"
        macro = "OPENSSL_VERSION_STR"
    else:
        header = slice_dir / entry["HeadersPath"] / "libavutil/ffversion.h"
        macro = "FFMPEG_VERSION"
    match = re.search(r'^\s*#\s*define\s+' + macro + r'\s+"([^"\r\n]+)"',
                      bundle_file(bundle, header).read_text(encoding="utf-8"), re.MULTILINE)
    if match is None:
        raise ValueError(f"{name} version is missing from {header.name}")
    return match.group(1)


def file_digest(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def framework_component(root, name, bundle_path):
    bundle = (root / bundle_path).resolve(strict=True)
    if not bundle.is_relative_to(root):
        raise ValueError(f"{name} XCFramework path escapes the checkout")
    with bundle_file(bundle, bundle / "Info.plist").open("rb") as source:
        entries = plistlib.load(source)["AvailableLibraries"]
    covered = set()
    versions = set()
    slice_properties = []
    for entry in sorted(entries, key=lambda item: item["LibraryIdentifier"]):
        if entry["SupportedPlatform"] != "macos" or entry.get("SupportedPlatformVariant"):
            continue
        architectures = ARCHITECTURES.intersection(entry["SupportedArchitectures"])
        if not architectures:
            continue
        if covered.intersection(architectures):
            raise ValueError(f"{name} has overlapping macOS slices")
        covered.update(architectures)
        slice_id = entry["LibraryIdentifier"]
        slice_dir = bundle / slice_id
        library = slice_dir / entry["LibraryPath"]
        if library.suffix == ".framework":
            binary = library / library.stem
        else:
            binary = library
        binary = bundle_file(bundle, binary)
        declared_binary = entry.get("BinaryPath")
        if declared_binary and bundle_file(bundle, slice_dir / declared_binary) != binary:
            raise ValueError(f"{name} macOS binary path disagrees with the framework layout")
        versions.add(read_version(name, bundle, library, binary, slice_dir, entry))
        attributes = {
            "architectures": ",".join(sorted(architectures)),
            "path": binary.relative_to(root).as_posix(),
            "sha256": file_digest(binary),
        }
        slice_properties.extend({"name": f"moonlight:slice:{slice_id}:{key}", "value": value}
                                for key, value in attributes.items())
    if covered != ARCHITECTURES or len(versions) != 1:
        raise ValueError(f"{name} does not have one consistent version across both macOS architectures")
    version = versions.pop()
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9.+_-]{0,99}", version):
        raise ValueError(f"{name} version has an unexpected format")
    component = {
        "type": "library",
        "bom-ref": name,
        "name": name,
        "version": version,
        "properties": slice_properties,
    }
    if name in RELEASE_CPES and re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        vendor, product = RELEASE_CPES[name]
        component["cpe"] = f"cpe:2.3:a:{vendor}:{product}:{version}:*:*:*:*:*:*:*"
    else:
        component["properties"].append({
            "name": "moonlight:cpe-scan:coverage",
            "value": "No verified release CPE. Requires source-advisory review.",
        })
    return component


def inventory(root, revision, pipeline_id):
    return {
        "bomFormat": "CycloneDX",
        "specVersion": "1.6",
        "version": 1,
        "metadata": {
            "component": {"type": "application", "name": "Moonlight macOS Enhanced", "version": revision},
            "properties": [
                {"name": "moonlight:scope", "value": "macOS XCFramework link inputs"},
                {"name": "moonlight:gitlab:pipeline-id", "value": pipeline_id},
            ],
        },
        "components": [framework_component(root, name, path) for name, path in FRAMEWORKS.items()],
    }


def main():
    parser = argparse.ArgumentParser(description="Inventory the XCFrameworks used by this macOS build")
    parser.add_argument("--verify", type=Path, metavar="SBOM")
    arguments = parser.parse_args()
    root = Path(__file__).resolve().parents[2]
    try:
        revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=root, text=True).strip()
        if os.getenv("CI_COMMIT_SHA", revision) != revision:
            raise ValueError("checkout revision does not match CI_COMMIT_SHA")
        document = inventory(root, revision, os.getenv("CI_PIPELINE_ID", "local"))
        if arguments.verify:
            if json.loads(arguments.verify.read_text(encoding="utf-8")) != document:
                raise ValueError("macOS framework inputs do not match the dependency job inventory")
        else:
            print(json.dumps(document, indent=2))
    except (OSError, subprocess.CalledProcessError, ValueError, KeyError, TypeError) as error:
        parser.exit(1, f"native framework inventory: {error}\n")


if __name__ == "__main__":
    main()
