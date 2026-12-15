#!/usr/bin/env python3
"""Run Xcode and both transcript gates without publishing the build environment."""
import os
from pathlib import Path
import re
import subprocess
import sys


# Never inherit arbitrary CI variables in Xcode's run-script phases. Keep the
# runner's selected toolchain, account and managed temporary/cache locations.
BUILD_ENV = (
    "HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "TMPDIR",
    "DEVELOPER_DIR", "TOOLCHAINS", "SDKROOT", "CLANG_MODULE_CACHE_PATH",
    "SWIFT_MODULECACHE_PATH", "XDG_CACHE_HOME",
)
LIMIT = 16 * 1024 * 1024
AUDITS = (("build-warning-audit.py", "--log"),
          ("source-membership-audit.py", "--build-log"))


def locations(data):
    # Neither a compiler diagnostic nor a warning's message is safe to echo.
    # Only name existing first-party files and optional line numbers.
    matches = re.finditer(rb"(?:/|::error file=)(Limelight/[A-Za-z0-9_+ ./-]{1,240}"
                          rb"\.(?:swift|mm|m|c|h))(?::(\d+):\d+: (?:warning|error):|::)", data)
    seen = set()
    for match in matches:
        path = Path(match[1].decode("ascii"))
        if ".." in path.parts or path.resolve() != path.absolute() or not path.is_file():
            continue
        site = str(path) + (":" + match[2].decode("ascii") if match[2] else "")
        if site not in seen:
            print(site)
            seen.add(site)
            if len(seen) == 20:
                break


def main(args):
    env = {key: os.environ[key] for key in BUILD_ENV if key in os.environ}
    with subprocess.Popen(["xcodebuild", "-hideShellScriptEnvironment", *args], env=env,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT) as build:
        log = build.stdout.read(LIMIT + 1)
        # Drain on overflow so the compiler can finish and report its own exit
        # status. Never grade or promote a partial transcript.
        while build.stdout.read(65536):
            pass
        status = build.wait()
    if status:
        print(f"xcodebuild failed (exit {status})")
        locations(log)
        return status if status > 0 else 128 - status
    if not log or len(log) > LIMIT:
        print("Missing or oversized build transcript; refusing to publish")
        return 1

    failed = False
    for script, option in AUDITS:
        # Each audit sees the same complete, unfiltered bytes on a fresh pipe.
        result = subprocess.run([sys.executable, "-I", "-B", "scripts/" + script,
                                 option, "/dev/stdin"], input=log, env=env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        print(f"{script}: exit {result.returncode}")
        if result.returncode:
            failed = True
            locations(log if script == "build-warning-audit.py" else result.stdout)
    return int(failed)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
