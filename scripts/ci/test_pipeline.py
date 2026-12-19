#!/usr/bin/env python3
"""Exercise CI failure propagation and mirroring with disposable Git repos."""

import hashlib
import json
import os
import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]
CI = yaml.safe_load((ROOT / ".gitlab-ci.yml").read_text())
MIRROR = ROOT / "scripts/ci/publish-github.sh"

# Gate scripts that compile a probe against a header of the common submodule.
# The runner only holds that tree when the job fetches it, because
# GIT_SUBMODULE_STRATEGY is none and build slots are reused at random. The
# marker is assembled so this file, which only names it, is not itself a reader.
SUBMODULE_MARKER = "moonlight-" + "common"
PYTHON_CALL = re.compile(r"python3?\s+(\S+\.py)")
SELF = Path(__file__).resolve().relative_to(ROOT).as_posix()


def submodule_reader_names():
    """Repo-relative script paths that touch the submodule tree."""
    names = set()
    for path in (ROOT / "scripts").rglob("*.py"):
        if path.resolve() == Path(__file__).resolve():
            continue
        if SUBMODULE_MARKER in path.read_text(encoding="utf-8", errors="ignore"):
            names.add(path.relative_to(ROOT).as_posix())
    return names


def jobs_missing_submodule_fetch(ci):
    """Jobs that run a submodule reader without fetching the submodule first.

    Pipeline 699 job 3729 is why this exists: audit:sources ran in a fresh
    second build slot, six of its gates wanted moonlight-common-c/Limelight.h,
    and the job died on FileNotFoundError before a single assertion spoke. The
    tree looked healthy and the pipeline was red for a missing input.
    """
    readers = submodule_reader_names()
    offenders = []
    for name, job in ci.items():
        if not isinstance(job, dict) or "script" not in job:
            continue
        steps = [str(step) for step in job.get("before_script", [])]
        steps += [str(step) for step in job["script"]]
        wanted = set()
        for step in steps:
            for called in PYTHON_CALL.findall(step):
                resolved = Path(called).as_posix()
                if resolved in readers:
                    wanted.add(resolved)
        if not wanted:
            continue
        if not any("fetch-submodules" in step for step in steps):
            offenders.append((name, sorted(wanted)))
    return sorted(offenders)


def run(*args, cwd=None, env=None, check=True):
    result = subprocess.run(args, cwd=cwd, env=env, text=True,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            timeout=60)
    if check and result.returncode:
        raise AssertionError(result.stdout)
    return result


def executable(path, text):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    path.chmod(0o700)


def selected(rules, context):
    # Deliberately support only the simple rules in this pipeline. A new
    # expression must extend the scenarios instead of silently passing.
    def value(term):
        if re.fullmatch(r"\$[A-Z_]+", term):
            return context.get(term[1:], "")
        if re.fullmatch(r'"[^"]*"', term):
            return term[1:-1]
        raise AssertionError("Unsupported CI expression: " + term)

    for rule in rules:
        terms = [term.strip() for term in rule["if"].split(" && ")]
        matches = True
        for term in terms:
            condition = term.split(" == ")
            if len(condition) == 1:
                # A bare `$VAR` is GitLab's truthiness test: an unset or empty
                # variable -- including the empty CI_OPEN_MERGE_REQUESTS that
                # every push without an open merge request carries -- is false.
                matches = matches and bool(value(condition[0]))
            elif len(condition) == 2:
                matches = matches and value(condition[0]) == value(condition[1])
            else:
                raise AssertionError("Unsupported CI rule: " + rule["if"])
        if matches:
            return rule.get("when") != "never"
    return False


class Sandbox(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory(prefix="moonlight-ci-test-")
        self.addCleanup(self.directory.cleanup)
        self.root = Path(self.directory.name)
        self.home = self.root / "home"
        self.temp = self.root / "job temp"
        self.bin = self.root / "bin"
        for path in [self.home, self.temp, self.bin]:
            path.mkdir()
        # HOME is sandboxed only for these child processes.
        self.env = {
            **os.environ, "HOME": str(self.home), "TMPDIR": str(self.temp),
            "GIT_CONFIG_GLOBAL": os.devnull, "GIT_CONFIG_NOSYSTEM": "1",
            "PATH": str(self.bin) + os.pathsep + os.environ["PATH"],
            "GIT_AUTHOR_NAME": "CI Fixture", "GIT_AUTHOR_EMAIL": "ci@example.invalid",
            "GIT_COMMITTER_NAME": "CI Fixture", "GIT_COMMITTER_EMAIL": "ci@example.invalid",
        }
        for key in list(self.env):
            if key.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_")):
                del self.env[key]
        self.env.pop("GIT_CONFIG_COUNT", None)

    def git(self, path, *args, check=True):
        return run("git", "-C", str(path), *args, env=self.env, check=check)


class PipelineTests(Sandbox):
    def test_event_matrix_and_stage_barrier(self):
        scenarios = [
            ("push", "main", "", True, True, True),
            ("push", "feature/example", "", True, False, True),
            ("push", "", "v1.2.3", True, True, True),
            ("web", "main", "", True, True, True),
            ("web", "feature/example", "", True, False, True),
            ("web", "", "v1.2.3", True, True, True),
            ("merge_request_event", "", "", True, False, False),
            ("schedule", "main", "", False, False, False),
            ("api", "", "v1.2.3", False, False, False),
        ]
        gates = ["lint:toolchain", "audit:python", "download-deps",
                 "build-app", "test-app", "audit:sources"]
        for source, branch, tag, workflow, package, mirror in scenarios:
            with self.subTest(source=source, branch=branch, tag=tag):
                context = {"CI_PIPELINE_SOURCE": source, "CI_COMMIT_BRANCH": branch,
                           "CI_COMMIT_TAG": tag, "CI_DEFAULT_BRANCH": "main"}
                enabled = selected(CI["workflow"]["rules"], context)
                self.assertEqual(enabled, workflow)
                for gate in gates:
                    self.assertEqual(enabled and selected(CI[gate]["rules"], context), workflow)
                self.assertEqual(enabled and selected(CI["package-dmg"]["rules"], context), package)
                self.assertEqual(enabled and selected(CI["publish-github"]["rules"], context), mirror)
                # The battery covers the same events as the DMG gate.
                self.assertEqual(enabled and selected(CI["mutation-battery"]["rules"], context), package)
        publisher = CI["publish-github"]
        self.assertGreater(CI["stages"].index(publisher["stage"]),
                           CI["stages"].index(CI["package-dmg"]["stage"]))
        self.assertNotIn("needs", publisher, "DAG needs must not bypass the stage barrier")
        self.assertEqual(publisher["resource_group"], "github-mirror")
        self.assertFalse(publisher["interruptible"])
        self.assertEqual(publisher["tags"], ["gitlab-mirror"])
        self.assertEqual(publisher["script"], [
            "MIRROR_DRY_RUN=1 python3 scripts/ci/publish-github.py",
            "python3 scripts/ci/publish-github.py"])
        for name in gates + ["package-dmg", "publish-github"]:
            self.assertIn("timeout", CI[name])
            self.assertFalse(CI[name].get("allow_failure", False))
        self.assertNotIn("cache", CI)

    def test_battery_runs_after_the_release_path(self):
        # Pipeline 647: the battery shared the test stage with the release path
        # on one 8-core runner and starved audit:python into its timeout, which
        # skipped every downstream gate and left main without a DMG. The
        # structural guarantee against that regression is the stage order plus
        # the absence of a needs: shortcut, so both are pinned here.
        battery = CI["mutation-battery"]
        for name, job in CI.items():
            if isinstance(job, dict) and "stage" in job:
                self.assertIn(job["stage"], CI["stages"], f"{name} declares an unknown stage")
        stages = CI["stages"]
        self.assertGreater(stages.index(battery["stage"]),
                           stages.index(CI["package-dmg"]["stage"]),
                           "the battery must not compete with the release path")
        self.assertLess(stages.index(battery["stage"]),
                        stages.index(CI["publish-github"]["stage"]),
                        "a red battery must still hold the mirror back")
        self.assertNotIn("needs", battery,
                         "needs: would let the battery start beside the release path")
        self.assertEqual(battery["resource_group"], "macos-battery",
                         "two batteries must not share the runner at once")
        self.assertIn("timeout", battery)
        self.assertFalse(battery.get("allow_failure", False),
                         "a skipped battery silently stops gating")

    def test_an_open_merge_request_is_judged_once(self):
        # One push to a branch that has an open merge request used to produce two
        # identical pipelines: 791 for the branch, 792 for the merge request. Each
        # carried the instance's five security jobs, and those land on a runner
        # whose concurrency is one -- the cross-file scan alone measured 858s and
        # 1524s in pipelines 786 and 775 -- so the second copy queued ten security
        # jobs ahead of the Mac gates of every other pipeline for a verdict the
        # merge-request pipeline already renders. The push pipeline is only kept
        # when nothing is reviewing that branch.
        rules = CI["workflow"]["rules"]
        judged = [
            # source, branch, open merge requests, pipeline expected
            ("push", "feature/example", "", True),
            ("push", "feature/example", "moonlight/moonlight-macos-enhanced!30", False),
            ("push", "main", "", True),
            ("push", "main", "moonlight/moonlight-macos-enhanced!30", False),
            ("merge_request_event", "", "moonlight/moonlight-macos-enhanced!30", True),
            ("web", "feature/example", "moonlight/moonlight-macos-enhanced!30", True),
        ]
        for source, branch, merge_requests, expected in judged:
            with self.subTest(source=source, branch=branch, merge_requests=merge_requests):
                context = {"CI_PIPELINE_SOURCE": source, "CI_COMMIT_BRANCH": branch,
                           "CI_COMMIT_TAG": "", "CI_DEFAULT_BRANCH": "main",
                           "CI_OPEN_MERGE_REQUESTS": merge_requests}
                self.assertEqual(selected(rules, context), expected)
        # A rule that never fires would satisfy the matrix above by accident, so
        # the suppression has to be the first matching rule rather than the absence
        # of a later one.
        self.assertEqual(rules[0].get("when"), "never")
        self.assertIn("CI_OPEN_MERGE_REQUESTS", rules[0]["if"])
        self.assertIn("CI_PIPELINE_SOURCE", rules[0]["if"])

    def test_selected_refuses_an_expression_it_cannot_evaluate(self):
        # The truthiness branch is the only new thing `selected` learned; an
        # expression with two operators in one term still has to be refused, or a
        # future rule reads as false and the gate quietly stops gating.
        for unsupported in ('$A == "x" == "y"', '$A || $B'):
            with self.subTest(rule=unsupported):
                with self.assertRaises(AssertionError):
                    selected([{"if": unsupported}], {"A": "x", "B": "y"})

    def job(self, name):
        return run("bash", "-c", "\n".join(CI[name]["script"]),
                   cwd=self.root, env=self.env, check=False)

    def build_fixture(self, code=0, version_code=0, inventory_code=0):
        self.env["CI_COMMIT_SHA"] = "a" * 40
        executable(self.root / "Limelight/build-number.sh",
                   '#!/bin/sh\nif test "$1" = --print-sha; then\n'
                   '  printf "%s\\n" "' + "a" * 40 + '"\nelse\n  printf "123\\n"\nfi\n'
                   f'exit {version_code}\n')
        # Feed the compiler stub's output (including stderr) to both real audits.
        for script in ("ci/checked-build.py", "build-warning-audit.py", "source-membership-audit.py",
                       "analyzer-audit.py"):
            dest = self.root / "scripts" / script
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / "scripts" / script, dest)
        project = self.root / "Moonlight.xcodeproj"
        project.mkdir()
        (project / "project.pbxproj").write_text("// fixture\n")
        (self.root / "Limelight/Included.m").write_text("// fixture\n")
        self.env["UNRELATED_CI_SETTING"] = "fixture-only"
        executable(self.bin / "xcodebuild",
                   '#!/bin/sh\nprintf "%s\\n" "$@" > build-arguments\n'
                   'test -z "${UNRELATED_CI_SETTING+x}" || exit 35\n'
                   'printf "CompileC %s/Limelight/Included.m\\n" "$PWD"\n'
                   'if test -f with-analysis; then printf "%s\\n" "--analyze /fixture/Limelight/Included.m"; fi\n'
                   'printf "fixture-private-output\\n" >&2\n'
                   'if test -f with-warning; then\n'
                   '  printf "%s/Limelight/Included.m:2:1: warning: fixture-private-output\\n" "$PWD" >&2\n'
                   'fi\n'
                   f'exit {code}\n')
        # The build step re-runs the dependency script to rebuild the gitignored
        # libs/ header links; the stub stands in for the real download and only
        # proves the step ran and produced a readable evp.h.
        executable(self.root / "scripts/download-frameworks.sh",
                   "#!/bin/sh\nmkdir -p libs/openssl\n"
                   "printf 'stub evp\n' > libs/openssl/evp.h\n"
                   "printf 'header links rebuilt\n' > libs-rebuilt\n")
        executable(self.root / "scripts/ci/native-framework-sbom.py",
                   "import sys\n"
                   "assert sys.argv[1:] == ['--verify', 'moonlight-native-frameworks.cdx.json']\n"
                   f"sys.exit({inventory_code})\n")
        self.env.update(XCODE_PROJECT="Fixture.xcodeproj", XCODE_SCHEME="Fixture",
                        CONFIGURATION="Release", DERIVED_DATA_PATH="build/derivedData")

    def test_failed_build_keeps_exit_status_but_not_raw_output(self):
        self.build_fixture(code=42)
        result = self.job("build-app")
        self.assertEqual(result.returncode, 42)
        self.assertNotIn("fixture-private-output", result.stdout)
        self.assertFalse((self.root / "build.log").exists())
        self.assertEqual((self.root / "build-arguments").read_text().splitlines()[-2:],
                         ["clean", "build"])

    def test_successful_build_passes(self):
        self.build_fixture()
        result = self.job("build-app")
        self.assertEqual(result.returncode, 0)
        self.assertNotIn("fixture-private-output", result.stdout)
        self.assertIn("build-warning-audit.py: exit 0", result.stdout)
        self.assertIn("source-membership-audit.py: exit 0", result.stdout)
        self.assertIn("-hideShellScriptEnvironment",
                      (self.root / "build-arguments").read_text().splitlines())
        self.assertIn("ML_GIT_SHA=" + self.env["CI_COMMIT_SHA"],
                      (self.root / "build-arguments").read_text().splitlines())
        self.assertFalse((self.root / "build.log").exists())
        artifacts = CI["build-app"]["artifacts"]
        self.assertEqual(artifacts["when"], "on_success")
        self.assertEqual(artifacts["paths"], [
            "$DERIVED_DATA_PATH/Build/Products/$CONFIGURATION/MoonlightEnhanced.app"])
        self.assertFalse(artifacts.get("untracked"))
        self.assertNotIn("reports", artifacts)

    def test_each_transcript_gate_still_blocks_the_app(self):
        self.build_fixture()
        marker = self.root / "with-warning"
        marker.touch()
        warned = self.job("build-app")
        self.assertNotEqual(warned.returncode, 0)
        self.assertIn("build-warning-audit.py: exit 1", warned.stdout)
        self.assertIn("Limelight/Included.m:2", warned.stdout)
        self.assertNotIn("fixture-private-output", warned.stdout)
        marker.unlink()
        (self.root / "Limelight/Missing.m").write_text("// not in the compiler transcript\n")
        missing = self.job("build-app")
        self.assertNotEqual(missing.returncode, 0)
        self.assertIn("source-membership-audit.py: exit 1", missing.stdout)
        self.assertIn("Limelight/Missing.m", missing.stdout)

    def test_mirror_build_and_analysis_keep_transcripts_private(self):
        self.build_fixture()
        workflow = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())
        self.assertNotIn("artifacts", CI["audit:deep"])
        self.assertIn("bash -eo pipefail -x < gates-deep.txt", CI["audit:deep"]["script"])
        for job, action in (("build_arch", "build"), ("analyze", "analyze")):
            steps = workflow["jobs"][job]["steps"]
            commands = [step.get("run", "") for step in steps]
            checked = [cmd for cmd in commands if "scripts/ci/checked-build.py" in cmd]
            self.assertEqual(len(checked), 1)
            self.assertTrue(checked[0].rstrip().endswith(" " + action))
            self.assertNotIn("| tee", checked[0])
            self.assertNotIn("analyze.log", json.dumps(steps))
            self.assertNotIn("leaks-sweep", json.dumps(steps))
            if job == "build_arch":
                self.assertTrue(any("leak-audit.py" in cmd and "--growth-cycles 16" in cmd for cmd in commands))
        command = [sys.executable, "-I", "-B", "scripts/ci/checked-build.py", "analyze"]
        for marker, expected in ((None, 1), ("with-analysis", 0), ("with-warning", 1)):
            if marker:
                (self.root / marker).touch()
            result = run(*command, cwd=self.root, env=self.env, check=False)
            self.assertEqual(result.returncode, expected)
            self.assertIn("analyzer-audit.py: exit %d" % expected, result.stdout)
            self.assertNotIn("fixture-private-output", result.stdout)

    def test_incomplete_transcript_cannot_pass(self):
        self.build_fixture()
        for emit in ("exit 0", "printf 'fixture-private-output\\n'; head -c 16777217 /dev/zero"):
            executable(self.bin / "xcodebuild", "#!/bin/sh\n" + emit + "\n")
            result = self.job("build-app")
            self.assertEqual(result.returncode, 1)
            self.assertIn("Missing or oversized build transcript", result.stdout)
            self.assertNotIn("fixture-private-output", result.stdout)
            self.assertFalse((self.root / "build.log").exists())

    def test_build_rejects_changed_native_frameworks(self):
        self.build_fixture(inventory_code=1)
        self.assertNotEqual(self.job("build-app").returncode, 0)
        self.assertFalse((self.root / "build-arguments").exists())

    def test_build_app_rebuilds_the_gitignored_header_links(self):
        # Pipeline 1449 (job 10544): download-deps uploads xcframeworks/ and
        # Packages/ but libs/ is gitignored, so a fresh build slot compiled
        # moonlight-common with no openssl header path and died on evp.h. The
        # build must therefore re-run the shared preparation script, which is
        # idempotent when every bundle is already present.
        self.build_fixture()
        self.assertEqual(self.job("build-app").returncode, 0)
        self.assertTrue((self.root / "libs-rebuilt").exists(),
                        "build-app did not rebuild the libs/ header links")
        self.assertTrue((self.root / "libs/openssl/evp.h").exists())
        # A checker that cannot fail checks nothing: without the step the
        # stub never runs and the marker never appears again.
        saved = CI["build-app"]["script"]
        try:
            shutil.rmtree(self.root / "libs", ignore_errors=True)
            (self.root / "libs-rebuilt").unlink()
            CI["build-app"]["script"] = [step for step in saved
                                         if "download-frameworks" not in str(step)]
            self.assertEqual(self.job("build-app").returncode, 0)
            self.assertFalse((self.root / "libs-rebuilt").exists())
        finally:
            CI["build-app"]["script"] = saved

    def test_build_number_failure_stops_before_build(self):
        self.build_fixture(version_code=19)
        self.assertEqual(self.job("build-app").returncode, 19)
        self.assertFalse((self.root / "build-arguments").exists())

    def test_wrong_checkout_never_builds_and_images_require_pipeline_identity(self):
        self.build_fixture()
        self.env["CI_COMMIT_SHA"] = "b" * 40
        self.assertNotEqual(self.job("build-app").returncode, 0)
        self.assertFalse((self.root / "build-arguments").exists())
        for step in CI["package-dmg"]["script"]:
            if "scripts/dmg-audit.py" in step:
                self.assertIn('--commit "$CI_COMMIT_SHA"', step)
                break
        else:
            self.fail("missing GitLab DMG audit")
        jobs = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())["jobs"]
        for job in ("build_arch", "build_universal"):
            audits = [step["run"] for step in jobs[job]["steps"] if "scripts/dmg-audit.py" in step.get("run", "")]
            self.assertEqual(len(audits), 1)
            self.assertIn('--commit "$GITHUB_SHA"', audits[0])

    def test_release_toolchain_and_packaging(self):
        jobs = yaml.safe_load((ROOT / ".github/workflows/build.yml").read_text())["jobs"]
        matrix = jobs["build_arch"]["strategy"]["matrix"]["include"]
        variants = {"arm64", "x86_64", "universal"}
        self.assertCountEqual([item["variant"] for item in matrix], variants - {"universal"})
        for item in matrix:
            self.assertEqual(item["runner"], "xcode-27")
            self.assertEqual(item["archs"], item["variant"])
        for steps in (CI["build-app"]["script"], [step.get("run", "") for step in jobs["build_arch"]["steps"]]):
            build, = [command for command in steps if "scripts/ci/checked-build.py" in command]
            self.assertIn('CODE_SIGN_IDENTITY="-"', build)
            self.assertNotIn("CODE_SIGNING_ALLOWED=NO", build)
        for name in ("build_arch", "build_universal", "analyze"):
            job = jobs[name]
            if name != "build_arch":
                self.assertEqual(job["runs-on"], "xcode-27")
            self.assertEqual(job["env"]["DEVELOPER_DIR"], "/Applications/Xcode_27.3.app/Contents/Developer")
            commands = "\n".join(step.get("run", "") for step in job["steps"])
            self.assertIn('test "$(xcrun --sdk macosx --show-sdk-version)" = 27.3', commands)
            if name != "analyze":
                self.assertIn("bash scripts/package-dmg.sh", commands)
                self.assertIn("--version", commands)
                self.assertIn("--build", commands)
                self.assertIn("--write-checksums", commands)
        self.assertIn("bash scripts/package-dmg.sh", "\n".join(CI["package-dmg"]["script"]))
        self.assertIn("build/*.dmg.sha256", CI["package-dmg"]["artifacts"]["paths"])
        self.assertIn('scripts/prepare-release.py --tag "$CI_COMMIT_TAG"', "\n".join(CI["audit:python"]["script"]))
        release = next(step["with"] for step in jobs["release"]["steps"] if "files" in step.get("with", {}))
        self.assertCountEqual(release["files"].splitlines(), [
            f"dist/Moonlight-macOS-Enhanced-{variant}.dmg{suffix}"
            for variant in variants for suffix in ("", ".sha256")])
        self.assertTrue(release["fail_on_unmatched_files"])
        self.assertFalse(release["overwrite_files"])

    def test_release_images_require_a_complete_matching_set(self):
        images = self.temp / "dist"
        checksums = self.temp / "checksums"
        images.mkdir()
        checksums.mkdir()
        for variant in ("arm64", "x86_64", "universal"):
            image = images / f"Moonlight-macOS-Enhanced-{variant}.dmg"
            image.write_bytes(variant.encode())
            digest = hashlib.sha256(image.read_bytes()).hexdigest()
            (checksums / (image.name + ".sha256")).write_text(f"{digest}  {image.name}\n")

        def verify():
            return run("bash", str(ROOT / "scripts/verify-release-images.sh"), "checksums", "dist",
                       cwd=self.temp, env=self.env, check=False)

        target = images / "Moonlight-macOS-Enhanced-arm64.dmg"
        sidecar = checksums / (target.name + ".sha256")
        record = sidecar.read_text()
        sidecar.unlink()
        self.assertNotEqual(verify().returncode, 0)
        wrong = (checksums / "Moonlight-macOS-Enhanced-universal.dmg.sha256").read_text()
        for malformed in [wrong, record + record, record[:32] + record[64:], record.replace("  ", "  ../")]:
            sidecar.write_text(malformed)
            self.assertNotEqual(verify().returncode, 0)
        sidecar.write_text(record)
        target.write_bytes(b"modified")
        self.assertNotEqual(verify().returncode, 0)
        target.unlink()
        self.assertNotEqual(verify().returncode, 0)
        target.write_bytes(b"arm64")
        extra = images / "stale.dmg"
        extra.write_bytes(b"extra")
        self.assertNotEqual(verify().returncode, 0)
        extra.unlink()
        result = verify()
        self.assertEqual(result.returncode, 0, result.stdout)
        for path in checksums.iterdir():
            self.assertEqual((images / path.name).read_bytes(), path.read_bytes())

    def test_failed_smoke_stops_pipeline_without_log_artifacts(self):
        executable(self.root / "scripts/integration-test.sh", "#!/bin/sh\nexit 31\n")
        self.env.update(CONFIGURATION="Release", DERIVED_DATA_PATH="build/derivedData")
        self.assertEqual(self.job("test-app").returncode, 31)
        self.assertNotIn("artifacts", CI["test-app"])
        self.assertFalse((self.root / "test-integration.log").exists())

    def test_public_dependencies_need_no_token_and_preserve_runner_config(self):
        executable(self.bin / "git", "#!" + sys.executable + "\n"
                   "import json, os, sys\n"
                   "with open(os.environ['CAPTURE'], 'a') as stream:\n"
                   "    stream.write(json.dumps({k:v for k,v in os.environ.items() "
                   "if k.startswith('GIT_CONFIG_')}) + '\\n')\n")
        capture = self.root / "git-env"
        tab = chr(9)
        self.env.pop("GRP_CI_JOB_TOKEN", None)
        self.env.update(GIT_CONFIG_COUNT="1", GIT_CONFIG_KEY_0="core.autocrlf",
                        GIT_CONFIG_VALUE_0="false", CAPTURE=str(capture))
        for url in ("https://github.com/cgutman/enet.git",
                    "https://github.com/simd-everywhere/simde-no-tests.git"):
            (self.root / ".gitmodules").write_text(
                "[submodule \"public-dependency\"]\n"
                + tab + "path = public-dependency\n"
                + tab + "url = " + url + "\n",
                encoding="utf-8")
            capture.write_text("")
            run("bash", str(ROOT / "scripts/ci/fetch-submodules.sh"),
                env=self.env, cwd=str(self.root))
            entries = [json.loads(line) for line in capture.read_text().splitlines()]
            self.assertEqual(len(entries), 2,
                             "exactly the two submodule fetches expected, got %d" % len(entries))
            for entry in entries:
                self.assertEqual(entry["GIT_CONFIG_COUNT"], "1")
                self.assertEqual(entry["GIT_CONFIG_VALUE_0"], "false")
                self.assertEqual(entry["GIT_CONFIG_KEY_0"], "core.autocrlf")
                self.assertNotIn("GIT_CONFIG_KEY_1", entry)
        self.assertFalse((self.home / ".gitconfig").exists())

    def test_old_submodule_pointer_is_preserved_without_hiding_tracked_sources(self):
        library = self.root / "moonlight-common/moonlight-common-c"
        library.mkdir(parents=True)
        pointer = "gitdir: ../../.git/modules/legacy-protocol\n"
        (library / ".git").write_text(pointer)
        (library / "source.c").write_text("unchanged source\n")
        metadata = self.root / ".git/protocol-migration"
        executable(self.bin / "git", "#!" + sys.executable + "\n"
                   "import sys\n"
                   "if sys.argv[1:] == ['rev-parse', '--git-path', 'protocol-migration']:\n"
                   "    print(" + repr(str(metadata)) + ")\n")
        run("bash", str(ROOT / "scripts/ci/fetch-submodules.sh"),
            env=self.env, cwd=self.root)
        self.assertFalse((library / ".git").exists())
        self.assertEqual((library / "source.c").read_text(), "unchanged source\n")
        self.assertEqual([p.read_text() for p in metadata.iterdir()], [pointer])

    def test_protocol_sources_are_tracked_and_public_dependency_pins_match(self):
        prefix = "moonlight-common/moonlight-common-c"
        provenance = json.loads((ROOT / prefix / "UPSTREAM.json").read_text())
        source = run("git", "ls-files", "--stage", prefix + "/src/Limelight.h",
                     cwd=ROOT).stdout.strip()
        self.assertTrue(source.startswith("100644 "), source)
        library = run("git", "ls-files", "--stage", prefix, cwd=ROOT).stdout
        self.assertNotIn("\t" + prefix + "\n", library)
        modules = run("git", "config", "--file", ".gitmodules", "--get-regexp",
                      r"submodule\..*\.url", cwd=ROOT).stdout.splitlines()
        self.assertEqual(len(modules), len(provenance["dependencies"]))
        for name, dependency in provenance["dependencies"].items():
            path = prefix + "/" + name
            pin = run("git", "ls-files", "--stage", path, cwd=ROOT).stdout.strip()
            self.assertEqual(pin, "160000 " + dependency["commit"] + " 0\t" + path)
            url = run("git", "config", "--file", ".gitmodules", "--get",
                      "submodule." + path + ".url", cwd=ROOT).stdout.strip()
            self.assertEqual(url, dependency["url"])

    def test_every_submodule_reader_fetches_the_submodule(self):
        offenders = jobs_missing_submodule_fetch(CI)
        self.assertEqual(
            offenders, [],
            "these jobs compile against the common submodule without fetching it")
        # A checker that cannot fail checks nothing. Removing the fetch must be
        # reported, a job that only wants the submodule after fetching it must
        # pass, and a job that never touches it must not be flagged.
        readers = sorted(submodule_reader_names())
        self.assertIn("scripts/controller-event-baseline.py", readers)
        self.assertNotIn(SELF, readers)
        baseline = (ROOT / ".gitlab-ci.yml").read_text()

        lost = yaml.safe_load(baseline)
        lost["audit:sources"]["before_script"] = []
        self.assertIn("audit:sources",
                      [name for name, _ in jobs_missing_submodule_fetch(lost)])

        after = yaml.safe_load(baseline)
        after["lint:toolchain"]["before_script"] = ["bash scripts/ci/fetch-submodules.sh"]
        after["lint:toolchain"]["script"] = ["python3 " + readers[0]]
        self.assertNotIn("lint:toolchain",
                         [name for name, _ in jobs_missing_submodule_fetch(after)])

        before = yaml.safe_load(baseline)
        before["lint:toolchain"]["script"] = ["python3 " + readers[0]]
        self.assertIn("lint:toolchain",
                      [name for name, _ in jobs_missing_submodule_fetch(before)])


class MirrorTests(Sandbox):
    def setUp(self):
        super().setUp()
        self.source = self.root / "source.git"
        self.target = self.root / "target.git"
        self.work = self.root / "work"
        for bare in [self.source, self.target]:
            run("git", "init", "--bare", "--quiet", str(bare), env=self.env)
        self.work.mkdir()
        self.git(self.work, "init", "--quiet")
        self.git(self.work, "checkout", "-b", "main")
        self.git(self.work, "commit", "--allow-empty", "-m", "first")
        self.first = self.git(self.work, "rev-parse", "HEAD").stdout.strip()
        self.git(self.work, "branch", "feature/example")
        self.git(self.work, "tag", "-a", "release-one", "-m", "annotated tag")
        self.git(self.work, "push", str(self.source), "--all")
        self.git(self.work, "push", str(self.source), "--tags")
        key = self.root / "fixture-key"
        key.write_text("fixture only; local Git transport does not authenticate\n")
        (self.home / ".ssh").mkdir()
        for name in ["config", "known_hosts", "gh_deploy"]:
            (self.home / ".ssh" / name).write_text("untouched " + name)
        self.env.update(GH_DEPLOY_KEY=str(key), CI_REPOSITORY_URL=str(self.source),
                        CI_COMMIT_REF_NAME="main", CI_COMMIT_SHA=self.first,
                        CI_COMMIT_TAG="", GITHUB_MIRROR_URL=str(self.target))

    def refs(self, repo):
        return self.git(repo, "for-each-ref", "--format=%(objectname) %(refname)",
                        "refs/heads", "refs/tags").stdout

    def mirror(self, success=True):
        result = run("bash", str(MIRROR), env=self.env, check=False)
        if success:
            self.assertEqual(result.returncode, 0, result.stdout)
        else:
            self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertEqual(list(self.temp.iterdir()), [], "temporary credentials must be removed")
        for name in ["config", "known_hosts", "gh_deploy"]:
            self.assertEqual((self.home / ".ssh" / name).read_text(), "untouched " + name)
        self.assertFalse((self.home / ".gitconfig").exists())
        return result

    def advance(self):
        self.git(self.work, "commit", "--allow-empty", "-m", "second")
        sha = self.git(self.work, "rev-parse", "HEAD").stdout.strip()
        self.git(self.work, "push", str(self.source), "main")
        return sha

    def test_mirrors_all_branches_and_annotated_tags_and_prunes_both(self):
        self.git(self.work, "push", str(self.target), "main:refs/heads/obsolete",
                 "HEAD:refs/tags/obsolete")
        self.mirror()
        self.assertEqual(self.refs(self.source), self.refs(self.target))
        self.git(self.source, "update-ref", "-d", "refs/heads/feature/example")
        self.git(self.source, "update-ref", "-d", "refs/tags/release-one")
        self.mirror()
        self.assertEqual(self.refs(self.source), self.refs(self.target))

    def test_annotated_tag_pipeline_uses_peeled_commit(self):
        self.env.update(CI_COMMIT_REF_NAME="release-one", CI_COMMIT_TAG="release-one")
        self.mirror()
        self.assertEqual(self.refs(self.source), self.refs(self.target))

    def test_retry_of_old_pipeline_cannot_overwrite_new_mirror(self):
        self.mirror()
        self.env["CI_COMMIT_SHA"] = self.advance()
        self.mirror()
        expected = self.refs(self.target)
        self.env["CI_COMMIT_SHA"] = self.first
        self.assertIn("superseded", self.mirror().stdout)
        self.assertEqual(self.refs(self.target), expected)

    def test_deleted_trigger_skips(self):
        self.mirror()
        before = self.refs(self.target)
        self.env.update(CI_COMMIT_REF_NAME="feature/example")
        self.git(self.source, "update-ref", "-d", "refs/heads/feature/example")
        self.assertIn("superseded", self.mirror().stdout)
        self.assertEqual(self.refs(self.target), before)

    def test_failed_fetch_and_empty_source_leave_target_intact(self):
        self.mirror()
        before = self.refs(self.target)
        self.env["CI_REPOSITORY_URL"] = str(self.root / "missing.git")
        self.mirror(success=False)
        self.assertEqual(self.refs(self.target), before)
        empty = self.root / "empty.git"
        run("git", "init", "--bare", "--quiet", str(empty), env=self.env)
        self.env["CI_REPOSITORY_URL"] = str(empty)
        self.assertIn("no branches", self.mirror(success=False).stdout)
        self.assertEqual(self.refs(self.target), before)

    def test_rejected_tag_does_not_partially_update_branches(self):
        self.mirror()
        before = self.refs(self.target)
        self.env["CI_COMMIT_SHA"] = self.advance()
        self.git(self.work, "tag", "blocked")
        self.git(self.work, "push", str(self.source), "refs/tags/blocked")
        executable(self.target / "hooks/update",
                   '#!/bin/sh\n[ "$1" != refs/tags/blocked ]\n')
        self.mirror(success=False)
        self.assertEqual(self.refs(self.target), before)

    def test_ssh_options_are_isolated_and_host_verification_is_strict(self):
        # Route the Git protocol to the fixture but let real OpenSSH resolve
        # the generated config. No network access or private key is required.
        capture = self.root / "ssh-options"
        executable(self.bin / "ssh", "#!" + sys.executable + "\n"
                   "import os, subprocess, sys\n"
                   "config = sys.argv[sys.argv.index('-F') + 1]\n"
                   "with open(os.environ['SSH_CAPTURE'], 'w') as stream:\n"
                   "    subprocess.run(['/usr/bin/ssh', '-G', '-F', config, 'github.com'], "
                   "stdout=stream, check=True)\n"
                   "command = sys.argv[-1].split()[0]\n"
                   "assert command in ('git-receive-pack', 'git-upload-pack')\n"
                   "os.execvp(command, [command, os.environ['FIXTURE_TARGET']])\n")
        self.env.update(GITHUB_MIRROR_URL="git@github.com:opsbsligm/moonlight-macos-enhanced.git",
                        SSH_CAPTURE=str(capture), FIXTURE_TARGET=str(self.target))
        self.mirror()
        options = dict(line.split(" ", 1) for line in capture.read_text().splitlines()
                       if " " in line)
        self.assertEqual(options["stricthostkeychecking"], "true")
        self.assertEqual(options["identitiesonly"], "yes")
        self.assertEqual(options["identityagent"], "none")
        self.assertEqual(options["batchmode"], "yes")
        self.assertEqual(options["globalknownhostsfile"], "/dev/null")
        self.assertIn(str(self.temp), options["identityfile"])
        self.assertIn(str(self.temp), options["userknownhostsfile"])
        self.assertEqual(self.refs(self.source), self.refs(self.target))


@unittest.skipUnless(sys.platform == "darwin", "launch fixture needs macOS codesign")
class LaunchTests(Sandbox):
    def test_existing_instance_cannot_mask_a_failed_launch_and_is_not_killed(self):
        app = self.root / "MoonlightEnhanced.app"
        contents = app / "Contents"
        for folder in ["MacOS", "Resources", "Frameworks"]:
            (contents / folder).mkdir(parents=True)
        with (contents / "Info.plist").open("wb") as stream:
            plistlib.dump({"CFBundleIdentifier": "test.moonlight.ci",
                          "CFBundleShortVersionString": "1.0",
                          "CFBundleExecutable": "SmokeFixture",
                          "LSMinimumSystemVersion": "12.0"}, stream)
        source = self.root / "smoke.c"
        source.write_text('#include <stdlib.h>\n#include <unistd.h>\n'
                          'int main(void) { if (getenv("SMOKE_EXIT")) { '
                          'write(2, "private-launch-output\\n", 22); return 17; } '
                          'sleep(45); return 0; }\n')
        binary = contents / "MacOS/SmokeFixture"
        run("xcrun", "clang", str(source), "-o", str(binary))
        run("codesign", "--force", "--sign", "-", str(app))
        (self.home / "Library/Logs/DiagnosticReports").mkdir(parents=True)
        existing = subprocess.Popen([str(binary)], env=self.env)
        def stop():
            if existing.poll() is None:
                existing.terminate()
            existing.wait(timeout=5)
        self.addCleanup(stop)
        for fail in [False, True]:
            env = dict(self.env)
            if fail:
                env["SMOKE_EXIT"] = "1"
            result = run("bash", str(ROOT / "scripts/integration-test.sh"), str(app),
                         env=env, check=False)
            self.assertEqual(result.returncode == 0, not fail, result.stdout)
            self.assertNotIn("private-launch-output", result.stdout)
            if fail:
                self.assertIn("App did not stay running (exit 17)", result.stdout)
            self.assertIsNone(existing.poll(), "the user's existing instance must survive")
        self.assertEqual(list(self.temp.iterdir()), [])


if __name__ == "__main__":
    unittest.main(verbosity=2)
