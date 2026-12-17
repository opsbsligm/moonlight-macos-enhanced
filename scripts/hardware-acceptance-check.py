#!/usr/bin/env python3
"""Grade a real-device acceptance run from the exported report, not from anybody's memory.

What this file is about
-----------------------
Seven acceptance items in the goal-mode working document section 4 (moved out of the
repository to the developer's local infra-baseline folder as of Wave AO) have carried
`hardware_validated=false` for weeks. What was missing was not a feature: it was a way
to say "this row was actually evidenced" without a human reading a report and
remembering what they saw. The app now exports a `machine` block (one `key=value` per
line, Wave I), so a checker can index it directly.

Two kinds of evidence exist, and this tool keeps them apart on purpose:

  * the report proves the *configuration was live* during a real stream -- a switch was
    written on, a parameter was overridden rather than sitting on its shipped constant,
    a stream really delivered frames, a backoff really counted an attempt;
  * only a person proves the *host-side behaviour* -- the gamepad icon in Sunshine, the
    candidate window anchoring over the composed text, SAS actually lifting.

An item therefore passes only when both halves are present: the report says the setting
was in force, and a declaration bound to that exact report says the behaviour was seen.
A report alone never yields PASS, and a declaration alone is a claim about a build that
may not have had the switch on.

There is a third thing an item depends on, and it is not a row: which source produced the
bytes under test. `CFBundleVersion` is a monotonic count of whatever branch the checkout
sat on, so "build 2050" identifies a binary only inside one lineage. A report whose
`ml.build.git_commit` is `unknown` (a source tarball, or a build predating that key) is
graded as every row UNKNOWN, because a PASS would be an observation about a source tree
nobody can name. That is a precondition on the whole matrix, not a row someone can tick.

The rule the whole tool exists for: a key the app never wrote is `unknown`, never a
zero and never a pass. `--self-test` exercises the CLI on synthetic reports and
requires each weakened grader to fail for its specific defect, not a broken probe.

Usage:
  hardware-acceptance-check.py REPORT.txt [--json]
  hardware-acceptance-check.py REPORT.txt --expected-commit SHA [--expected-build N]
                              --declare DECL.json [--json]
  hardware-acceptance-check.py REPORT.txt --expected-commit SHA --emit-declaration > DECL.json
  hardware-acceptance-check.py --self-test
Grading exits 0 only for seven passes, 1 for missing or inconsistent evidence,
2 for invocation errors or a file that cannot be read as a UTF-8 report.
"""
import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile

SELF = os.path.abspath(__file__)

# A mutation check runs this file again from a mutated copy. The child only ever runs in
# grade mode, so it cannot fork again; the sentinel is belt-and-braces for whoever edits
# this file next and puts a self-test call inside a code path the mutation touches.
NESTED = os.environ.get("HWC_GATE_NESTED") == "1"

SCHEMA = "1"
MACHINE_HEADER = "[machine]"

PASS, FAIL, UNKNOWN = "PASS", "FAIL", "UNKNOWN"

# The one answer to "what does a key the app never wrote mean?". It is a named constant
# instead of an inline `machine.get(k, default)` so the self-test can plant the opposite
# answer in a copy of this file and show that the contract below notices.
MISSING_READS_AS_SATISFIED = False

# The six hand-feel parameters, by the key name the report writes. These come from the
# labels in `StreamViewController+Diagnostics.m`, lowercased with non-alphanumerics
# folded to `_`; `scripts/diagnostics-report-tests.py` pins the block's shape, this gate
# pins which keys a verdict is allowed to depend on.
SIDEBAR_PARAMS = (
    "edge_sensor_band",
    "edge_sensor_dwell",
    "auto_collapse",
    "summon_grace",
    "flick_stroke",
    "idle_tab_thickness",
)

# Types that mean "the host was told which pad this is". `unknown` is a real answer the
# formatter can emit, and it is not a verified type announcement.
ANNOUNCED_TYPES = ("xbox", "ps", "nintendo")

# The three keys that name the bytes under test. A build number alone is a count of
# whatever branch the checkout sat on, so the commit is the only one that travels.
BUILD_IDENTITY_KEYS = ("ml.build.git_commit", "ml.build.version", "ml.build.number")


class ReportError(Exception):
    """The machine block is missing or malformed, so nothing here is gradable."""


def parse_machine(text):
    """The `machine` block as a dict. Strict: this is data for a checker, not prose."""
    # Split only the export's LF/CRLF separators. The raw text remains unchanged for hashing.
    lines = text.replace("\r\n", "\n").split("\n")
    headers = [i for i, line in enumerate(lines) if re.fullmatch(r"\s*\[\s*machine\s*\]\s*", line)]
    if any(line.startswith("[report truncated:") for line in lines):
        raise ReportError("the exported report was truncated")
    if not headers:
        raise ReportError("missing machine block")
    if len(headers) != 1 or lines[headers[0]] != MACHINE_HEADER:
        raise ReportError("ambiguous or malformed machine block")
    machine = {}
    for line in lines[headers[0] + 1:]:
        if re.fullmatch(r"\[[^\[\]\r\n]+\]", line):
            break
        if not line or line.startswith("#"):
            continue
        key, separator, value = line.partition("=")
        if (not separator or not re.fullmatch(r"ml\.[A-Za-z0-9_.-]+", key) or
                any(ord(ch) < 32 or ord(ch) in (127, 133, 8232, 8233) for ch in value)):
            raise ReportError("malformed machine line")
        if key in machine:
            raise ReportError("duplicate machine key")
        machine[key] = value
    if machine.get("ml.schema") != SCHEMA:
        raise ReportError("missing or unsupported machine schema")
    return machine


def want(machine, key, expected):
    """Is this key exactly the value the verdict needs?"""
    value = machine.get(key)
    if value is None:
        return MISSING_READS_AS_SATISFIED
    return value == expected


def number_at(machine, key, maximum=(1 << 64) - 1):
    """Only canonical, unsigned counters the report writer can produce."""
    value = machine.get(key)
    if not isinstance(value, str) or not re.fullmatch(r"0|[1-9][0-9]{0,19}", value):
        return None
    number = int(value)
    return number if number <= maximum else None


def keys_under(machine, prefix):
    return sorted(k for k in machine if k.startswith(prefix))


def slot_type_keys(machine):
    """The player slots a report told the host about: the bare `slot.N=<type>` rows.

    P0-5 added `slot.N.caps=<bits>` to the same block, and a prefix match alone would
    grade a capability row as if it were a player, so the two callers that count players
    read through this instead.
    """
    prefix = "ml.controllers.slot."
    slots = []
    for key in keys_under(machine, prefix):
        # InputStream.c has 16 slots. A malformed slot makes the set ambiguous
        # even if two *other* rows would otherwise pass. Caps are never players.
        suffix = key[len(prefix):]
        if not re.fullmatch(r"(?:[0-9]|1[0-5])(?:\.caps)?", suffix):
            return []
        if suffix.endswith(".caps"):
            if key[:-len(".caps")] not in machine:
                return []
        elif machine[key] not in ANNOUNCED_TYPES + ("unknown",):
            return []
        else:
            slots.append(key)
    return slots


def stream_was_running(machine):
    """A stream delivered frames, so any host-side claim made in this session has a subject."""
    if machine.get("ml.video.present") != "yes":
        return False, "ml.video.present is %s -- no stream counters in this report" \
            % machine.get("ml.video.present", "absent")
    received = number_at(machine, "ml.video.frames.received", maximum=(1 << 32) - 1)
    if received is None or received == 0:
        return False, "ml.video.frames.received is %s -- a stream that received nothing cannot " \
                      "evidence a host-side behaviour" % machine.get("ml.video.frames.received", "absent")
    return True, "stream delivered %s received frames (%s)" % (
        received, machine.get("ml.video.format", "codec unknown"))


def build_identity(machine):
    """Which source produced these bytes. A precondition on the matrix, not a row.

    `ml.build.number` is a monotonic commit count of whichever branch the checkout sat on, so
    two lineages reach the same number and a build count cannot carry an acceptance statement
    to a source tree. The 40-hex commit is the only key that does, so it is the one this gate
    insists on; version and number are checked too because a report is also meant to name the
    DMG it came from, and `unknown` in either of those means the bundle said it could not read
    its own Info.plist.
    """
    commit = machine.get("ml.build.git_commit")
    if commit is None:
        return False, ("ml.build.git_commit is absent -- this report comes from a build older "
                       "than the build-identity key, so no source tree can be named")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-f]{40}", commit) or commit == "0" * 40:
        return False, "ml.build.git_commit is not a full, non-null commit"
    version = machine.get("ml.build.version")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]{1,8}(?:\.[0-9]{1,8}){0,2}", version):
        return False, "ml.build.version is missing or invalid"
    if not number_at(machine, "ml.build.number"):
        return False, "ml.build.number is not a positive commit count"
    return True, "build identity %s (%s build %s)" % (
        commit[:12], machine["ml.build.version"], machine["ml.build.number"])


def all_true(reasons):
    return all(ok for ok, _ in reasons)


def join_reasons(reasons):
    return "; ".join(text for ok, text in reasons if not ok) or "all required report checks satisfied"


def check_two_pads(machine):
    slots = slot_type_keys(machine)
    reasons = [(machine.get("ml.controllers.present") == "yes",
                "ml.controllers.present is %s" % machine.get("ml.controllers.present", "absent")),
               (want(machine, "ml.controllers.arrivals", "yes"),
                "ml.controllers.arrivals is %s -- nothing was announced to the host"
                % machine.get("ml.controllers.arrivals", "absent"))]
    # The count a checker is allowed to use is the number of player slots the host was told
    # about. `group_count` counts VID/PID/family identities, and two pads of one model are
    # one row there, so a build that dropped the caveat key must not be graded from it.
    caveat = want(machine, "ml.controllers.group_count_is_physical_devices", "no")
    reasons.append((caveat,
                    "ml.controllers.group_count_is_physical_devices is %s -- without that caveat "
                    "the group count reads as a device count"
                    % machine.get("ml.controllers.group_count_is_physical_devices", "absent")))
    reasons.append((len(slots) >= 2,
                    "%d slot row(s) advertised: %s -- two pads have to reach two slots"
                    % (len(slots), ", ".join(slots) or "none")))
    if len(slots) < 2 and (number_at(machine, "ml.controllers.group_count") or 0) >= 2:
        reasons.append((False,
                        "two or more identity groups but a single advertised slot -- the second "
                        "pad was never announced, so this session cannot grade controller input"))
    return all_true(reasons), join_reasons(reasons)


def check_host_side_types(machine):
    slots = slot_type_keys(machine)
    types = [machine[k] for k in slots]
    # P0-5: each graded player has to carry its own capability bits. A pad announced
    # without `slot.N.caps` never completed the handshake the force-feedback row grades,
    # and a set missing the rumble bit is not the baseline the fleet promises.
    caps = [number_at(machine, key + ".caps", maximum=0xFFFF) for key in slots]
    caps_ok = all(bits is not None and bits & 0x02 for bits in caps)
    reasons = [(want(machine, "ml.controllers.present", "yes"), "controller inventory not measured"),
               (want(machine, "ml.controllers.arrivals", "yes"),
                "ml.controllers.arrivals is %s" % machine.get("ml.controllers.arrivals", "absent")),
               (bool(slots), "no ml.controllers.slot.N rows -- the host was told no player at all"),
               (bool(slots) and all(t in ANNOUNCED_TYPES for t in types),
                "advertised slot types: %s -- each has to be one of %s"
                % (", ".join(types) or "none", "/".join(ANNOUNCED_TYPES))),
               (caps_ok,
                "a graded slot has no ml.controllers.slot.N.caps row, or its bits do not "
                "carry rumble -- force feedback was not actually promised for that pad"),
               (want(machine, "ml.controllers.caps.rumble", "yes"),
                "ml.controllers.caps.rumble is %s -- a capability that is not advertised cannot be "
                "graded for force feedback" % machine.get("ml.controllers.caps.rumble", "absent"))]
    return all_true(reasons), join_reasons(reasons)


def check_stream_only(machine):
    """Rows where the report can only prove a session existed; the behaviour is the human's claim."""
    return stream_was_running(machine)


def parameter_number(value):
    """The producer formats finite positive values with %g (six significant digits)."""
    if not isinstance(value, str) or len(value) > 32 or not re.fullmatch(
            r"[0-9]+(?:\.[0-9]+)?(?:e[+-]?[0-9]{1,3})?", value):
        return None
    n = float(value)
    return n if 0 < n < float("inf") and format(n, ".6g") == value else None


def parameter_exercised(machine, param):
    """True for an effective change, False for a default, None for inconsistent evidence."""
    prefix = "ml.param." + param + "."
    effective, shipped, bounds, written, state = (
        machine.get(prefix + key) for key in ("effective", "shipped", "range", "written", "state"))
    if not isinstance(bounds, str) or bounds.count("..") != 1:
        return None
    low, high = bounds.split("..")
    minimum, maximum, default, actual = map(parameter_number, (low, high, shipped, effective))
    if None in (minimum, maximum, default, actual) or not minimum < maximum:
        return None
    if not minimum <= default <= maximum or not minimum <= actual <= maximum:
        return None
    if written == "none":
        return False if state == "shipped" and actual == default else None
    requested = parameter_number(written)
    if requested is None:
        return None
    if requested < minimum:
        target, expected = low, "clamped_below_" + low
    elif requested > maximum:
        target, expected = high, "clamped_above_" + high
    else:
        target, expected = written, "override_of_" + written
    if effective != target or state != expected:
        return None
    return actual != default


def check_sidebar_params(machine):
    changed = []
    for param in SIDEBAR_PARAMS:
        exercised = parameter_exercised(machine, param)
        if exercised is None:
            return False, "missing or inconsistent range, values or state for " + param
        if exercised:
            changed.append(param)
    if not changed:
        return False, "no parameter moved off its shipped default"
    return True, "exercised off their defaults: " + ", ".join(changed)


def check_local_ime(machine):
    state = machine.get("ml.switch.imeLocalComposition")
    if state is None:
        return False, "ml.switch.imeLocalComposition is absent -- the report cannot say the " \
                      "composition path was ever live"
    if state != "on":
        return False, "ml.switch.imeLocalComposition is %s -- composition was not in force, so " \
                      "this session tested pass-through" % state
    return True, "ml.switch.imeLocalComposition=on"


def check_desktop_suite(machine):
    reasons = []
    absolute = machine.get("ml.pointer.absolute")
    reasons.append((absolute == "yes",
                    "ml.pointer.absolute is %s -- P2-1 needs the absolute path actually taken "
                    "at least once" % absolute))
    reconnect_present = machine.get("ml.reconnect.present")
    attempts = number_at(machine, "ml.reconnect.attempt")
    reasons.append((reconnect_present == "yes" and attempts is not None and attempts >= 1,
                    "ml.reconnect.present=%s attempt=%s -- P2-2 needs a backoff that counted at "
                    "least one attempt" % (reconnect_present, attempts)))
    for switch, feature in (("muteOnFocusLoss", "P2-3a"), ("backgroundGamepad", "P2-3b")):
        value = machine.get("ml.switch.%s" % switch)
        reasons.append((value == "on",
                        "ml.switch.%s is %s -- %s was never in force" % (switch, value, feature)))
    return all_true(reasons), join_reasons(reasons)


# The matrix. The ids are stable: a declaration names one, and the checklist in
# `docs/hardware-acceptance-checklist.md` repeats them so a person and a checker mean the
# same thing by the same word.
ITEMS = (
    {"id": "controllers-two-pads", "row": "4.1", "title": "two controllers diagnosed and announced",
     "report": check_two_pads},
    {"id": "host-side-controller-behaviour", "row": "4.2", "title": "host-side type, icons, IMU, battery, touchpad",
     "report": check_host_side_types},
    {"id": "keyboard-unicode", "row": "4.3", "title": "K1.1 Chinese / emoji / full-width / key repeat",
     "report": check_stream_only},
    {"id": "edge-sidebar-params", "row": "4.4", "title": "E1 + Wave C six hand-feel parameters exercised",
     "report": check_sidebar_params},
    {"id": "local-ime-composition", "row": "4.5", "title": "K1.2 local composition (per-host switch on)",
     "report": check_local_ime},
    {"id": "secure-attention-sequence", "row": "4.6", "title": "K2/SAS lifted on the host",
     "report": check_stream_only},
    {"id": "desktop-suite", "row": "4.7", "title": "P2-1 absolute mouse, P2-2 backoff, P2-3a/b focus behaviours",
     "report": check_desktop_suite},
)


def report_sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def unique_object(pairs):
    """Never let a later JSON field overwrite an earlier observation."""
    result = {}
    for key, value in pairs:
        if key in result:
            raise ReportError("duplicate field in declaration")
        result[key] = value
    return result


def reject_constant(_value):
    raise ReportError("non-standard JSON constant in declaration")


def observations(declaration):
    if declaration is None:
        return None, {}
    if not isinstance(declaration, dict) or not isinstance(declaration.get("items"), list):
        raise ReportError("declaration must contain an items array")
    known = {item["id"] for item in ITEMS}
    observed = {}
    for entry in declaration["items"]:
        key = entry.get("id") if isinstance(entry, dict) else None
        if not isinstance(key, str) or key not in known or key in observed:
            raise ReportError("unknown or duplicate observation id")
        observed[key] = entry
    return declaration.get("report_sha256"), observed


def check_target(machine, expected_commit, expected_build):
    if expected_commit is None:
        raise ReportError("an independent --expected-commit is required for acceptance")
    if expected_commit is not None and machine.get("ml.build.git_commit") != expected_commit:
        raise ReportError("report does not belong to the expected commit")
    if expected_build is not None and machine.get("ml.build.number") != expected_build:
        raise ReportError("report does not belong to the expected build number")


def valid_note(note):
    return (isinstance(note, str) and any(ch.isprintable() and not ch.isspace() for ch in note)
            and not any(0xD800 <= ord(ch) <= 0xDFFF for ch in note))


def grade(report_text, declaration, expected_commit=None, expected_build=None):
    """Verdicts per row. `declaration` may be None (nothing was declared by a person yet)."""
    machine = parse_machine(report_text)
    bound, observed = observations(declaration)
    digest = report_sha256(report_text)
    verdicts = []
    # The identity gate is evaluated once for the whole matrix. It is deliberately outside the
    # per-item loops below: an observer statement is a claim about a source tree, and the hash
    # that binds it to a report says nothing about which commit built the bytes in that report.
    identified, identity_reason = build_identity(machine)
    if identified and (declaration is not None or expected_commit is not None or expected_build is not None):
        check_target(machine, expected_commit, expected_build)
    for item in ITEMS:
        satisfied, reason = item["report"](machine)
        entry = observed.get(item["id"])
        if not identified:
            verdict, why = UNKNOWN, "build identity unresolved: " + identity_reason
        elif not satisfied:
            verdict, why = UNKNOWN, "report does not show the setting live: " + reason
        elif bound != digest:
            verdict, why = UNKNOWN, ("no declaration bound to this report (report_sha256 is %s)"
                                     % "missing" if bound is None else
                                     "declaration is bound to a different report")
        elif not entry or entry.get("observed") is not True:
            verdict, why = UNKNOWN, "no explicit boolean observation for this row"
        elif not valid_note(entry.get("note")):
            verdict, why = UNKNOWN, "the observer statement needs a non-empty text note"
        else:
            verdict, why = PASS, reason + " | observed (see the bound note)"
        verdicts.append({"id": item["id"], "row": item["row"], "title": item["title"],
                         "verdict": verdict, "reason": why})
    return {"schema": int(SCHEMA), "report_sha256": digest, "items": verdicts}


def emit_declaration(report_text):
    """A skeleton the observer fills in. Nothing arrives pre-observed: a template that
    already said `true` would be a checkbox with a button on it."""
    return {"report_sha256": report_sha256(report_text),
            "observer": "",
            "accepted_at": "",
            "items": [{"id": item["id"], "observed": False, "note": ""} for item in ITEMS]}


def render(matrix):
    lines = []
    for item in matrix["items"]:
        lines.append("%-7s %-5s %-34s %s" % (item["verdict"], item["row"], item["id"], item["reason"]))
    counts = {verdict: sum(1 for i in matrix["items"] if i["verdict"] == verdict)
              for verdict in (PASS, UNKNOWN, FAIL)}
    lines.append("")
    lines.append("pass %d, unknown %d, fail %d of %d rows -- evidence_complete=%s hardware_validated=false"
                 % (counts[PASS], counts[UNKNOWN], counts[FAIL], len(matrix["items"]),
                    "true" if counts[PASS] == len(matrix["items"]) else "false"))
    return "\n".join(lines)


def read(path):
    # Hash exactly what was exported: universal newline conversion would let
    # the same declaration validate both LF and CRLF versions of a report.
    with open(path, encoding="utf-8", newline="") as handle:
        text = handle.read(4 * 1024 * 1024 + 1)
    if len(text) > 4 * 1024 * 1024:
        raise ReportError("input exceeds the character limit")
    return text


def run_tool(argv, tool=SELF):
    env = {key: os.environ[key] for key in ("PATH", "LANG", "LC_ALL", "TMPDIR") if key in os.environ}
    env["HWC_GATE_NESTED"] = "1"
    done = subprocess.run([sys.executable, "-I", "-B", tool] + argv, capture_output=True,
                          text=True, env=env, encoding="utf-8", timeout=15)
    return done.returncode, done.stdout, done.stderr


def matrix_from(tool, argv):
    code, out, err = run_tool(argv + ["--json"], tool=tool)
    if code == 2:
        return None, err
    try:
        return json.loads(out), out
    except ValueError:
        return None, out + err


# --------------------------------------------------------------------------- fixtures

# A report shaped exactly as `machineStateSectionWithState:snapshot:` writes it. It is
# long on purpose: the contract is about key names, and a shortened fixture lets a grader
# pass on keys the shipped formatter never emits.
GOLDEN_PARAMS = {
    "edge_sensor_band": ("12", "12", "8..16", "none", "shipped"),
    "edge_sensor_dwell": ("0.12", "0.12", "0.06..0.3", "none", "shipped"),
    "auto_collapse": ("0.45", "0.45", "0.3..1", "none", "shipped"),
    "summon_grace": ("4", "2.5", "1..6", "4", "override_of_4"),
    "flick_stroke": ("700", "700", "400..1200", "none", "shipped"),
    "idle_tab_thickness": ("14", "14", "10..20", "none", "shipped"),
}


def golden_report():
    lines = [MACHINE_HEADER, "ml.schema=1",
             "# one key=value per line; unknown means the app could not read it, never zero",
             # The shipped formatter writes the identity three immediately after the comment
             # line, and the grader treats them as a precondition on every row, so the fixture
             # carries a resolvable identity or each contract below would fail for the wrong
             # reason.
             "ml.build.git_commit=0123456789abcdef0123456789abcdef01234567",
             "ml.build.version=1.6.0", "ml.build.number=2050",
             "ml.profile=per-host"]
    for param, values in GOLDEN_PARAMS.items():
        for suffix, value in zip(("effective", "shipped", "range", "written", "state"), values):
            lines.append("ml.param.%s.%s=%s" % (param, suffix, value))
    lines += ["ml.switch.edgeSensorSummon=on", "ml.switch.absoluteMouseMode=on",
              "ml.switch.relativeMouseAsAbsolute=off", "ml.switch.imeLocalComposition=on",
              "ml.switch.muteOnFocusLoss=on", "ml.switch.backgroundGamepad=on",
              "ml.pointer.mouse_mode=remote", "ml.pointer.path=corehid (absolute)",
              "ml.pointer.absolute=yes", "ml.video.present=yes",
              "ml.video.frames.received=12000", "ml.video.frames.decoded=11980",
              "ml.video.frames.rendered=11900", "ml.video.fps=119.4", "ml.video.jitter_ms=2.1",
              "ml.video.bytes=1073741824", "ml.video.format=hevc",
              "ml.reconnect.present=yes", "ml.reconnect.attempt=2", "ml.reconnect.max=10",
              "ml.reconnect.pending=no", "ml.reconnect.host_confirmed_gone=no",
              "ml.controllers.present=yes", "ml.controllers.sessions=1",
              "ml.controllers.recording=yes", "ml.controllers.driver=AppleUserHIDDrivers",
              "ml.controllers.arrivals=yes", "ml.controllers.slot.0=xbox",
              "ml.controllers.slot.1=ps", "ml.controllers.slot.0.caps=7",
              "ml.controllers.slot.1.caps=251",
              "ml.controllers.caps.analog_triggers=yes",
              "ml.controllers.caps.rumble=yes", "ml.controllers.group_count=2",
              "ml.controllers.group_count_is_physical_devices=no",
              "ml.controllers.group.0.vid=045e", "ml.controllers.group.0.pid=0b12",
              "ml.controllers.group.0.family=xbox", "ml.controllers.group.0.type_map=0",
              "ml.controllers.group.0.transport=usb",
              "ml.controllers.group.0.battery_percent=unknown",
              "ml.controllers.group.0.nodes=1", "ml.controllers.group.1.vid=054c",
              "ml.controllers.group.1.pid=0ce6", "ml.controllers.group.1.family=ps",
              "ml.controllers.group.1.type_map=1", "ml.controllers.group.1.transport=bluetooth",
              "ml.controllers.group.1.battery_percent=87", "ml.controllers.group.1.nodes=2",
              ""]
    return "[report]\napp: MoonlightEnhanced\n\n" + "\n".join(lines)


def golden_declaration(report_text):
    declaration = emit_declaration(report_text)
    declaration["observer"] = "fixture"
    for entry in declaration["items"]:
        entry["observed"] = True
        entry["note"] = "fixture observation"
    return declaration


def mutated_copy(workdir, old, new):
    """This file with one answer flipped, on disk, for a contract run against it."""
    source = read(SELF)
    # Only the grading half is mutable. Everything from the MUTATIONS table down is the
    # harness, and it quotes the anchors verbatim -- searching the whole file would find
    # the quotation as well as the code and report every anchor as ambiguous. The child
    # copy still parses and runs, because `main()` and the entry point stay in the tail.
    marker = "\nMUTATIONS = ("
    if source.count(marker) != 1:
        raise AssertionError("could not locate the grading half of this file")
    head, tail = source.split(marker, 1)
    if head.count(old) != 1:
        raise AssertionError("mutation anchor is not unique in the grading half: %r" % old)
    mutated = head.replace(old, new) + marker + tail
    if mutated == source:
        raise AssertionError("mutation changed nothing")
    compile(mutated, "<grader mutation>", "exec")
    with tempfile.NamedTemporaryFile("w", suffix=".py", delete=False, dir=workdir, encoding="utf-8") as handle:
        handle.write(mutated)
    return handle.name


def fail(message, failures):
    print("FAIL %s" % message)
    failures.append(message)


def ok(message):
    print("ok   %s" % message)


def contract(tool, workdir, failures, label):
    """The assertions any copy of this tool has to satisfy. A weakened copy must trip one."""
    def write(name, text):
        path = os.path.join(workdir, name)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def verdicts(matrix):
        return {item["id"]: item["verdict"] for item in matrix["items"]}

    golden = golden_report()
    # The one declaration used raw, so C6 has a statement that belongs to a *different*
    # report than the one it is graded against.
    full_path = write("full.json", json.dumps(golden_declaration(golden)))

    def grade_with(report_path, declare=None):
        argv = [report_path, "--expected-commit", "0123456789abcdef0123456789abcdef01234567"]
        if declare:
            argv += ["--declare", declare]
        matrix, raw = matrix_from(tool, argv)
        if matrix is None or len(matrix.get("items", [])) != 7:
            failures.append("%s: could not grade %s: %s" % (label, os.path.basename(report_path), raw))
            return {}
        return verdicts(matrix)

    def grade_text(name, text, observe=True):
        """Grade `text` with a declaration bound to that very text.

        Each variant needs its own statement. Reusing the golden declaration would make
        the hash check fail every row into UNKNOWN, and the assertions below ("this row
        must not read PASS") would then hold for the wrong reason -- a weakened grader
        would survive. Binding per report keeps the only thing under test the keys.
        """
        report_path = write("%s.txt" % name, text)
        declare = None
        if observe:
            declare = write("%s.json" % name, json.dumps(golden_declaration(text)))
        return grade_with(report_path, declare)

    # C1 -- the shape a completed acceptance run has: live settings plus bound statements.
    graded = grade_text("golden", golden)
    if graded and all(v == PASS for v in graded.values()):
        ok("%s: a fully evidenced run grades every row PASS" % label)
    else:
        fail("%s: fully evidenced run did not grade PASS: %s" % (label, graded), failures)

    # C2 -- the report alone is not an acceptance run.
    graded = grade_text("golden-unobserved", golden, observe=False)
    if graded and not any(v == PASS for v in graded.values()):
        ok("%s: a report with no observer statement yields no PASS" % label)
    else:
        fail("%s: report without a declaration produced PASS: %s" % (label, graded), failures)

    # C3 -- mutation class one: a key that is not there is not a pass.
    graded = grade_text("no-machine",
                        "[report]\napp: MoonlightEnhanced\n[features]\n"
                        "edge sensor band: 12 (shipped default)\n")
    if graded and not any(v == PASS for v in graded.values()):
        ok("%s: a report with no machine block yields no PASS" % label)
    else:
        fail("%s: missing machine block graded PASS: %s" % (label, graded), failures)

    # C4 -- mutation class two, value shape: arrivals never sent is not a pass.
    graded = grade_text("no-arrival", golden.replace("ml.controllers.arrivals=yes",
                                                     "ml.controllers.arrivals=no"))
    if graded.get("controllers-two-pads") != PASS and \
       graded.get("host-side-controller-behaviour") != PASS:
        ok("%s: an unannounced controller is not graded as announced" % label)
    else:
        fail("%s: arrivals=no graded PASS: %s" % (label, graded), failures)

    # C5 -- mutation class two, meaning shape: shipped defaults are not an exercised slider.
    defaults = golden
    defaults = defaults.replace("ml.param.summon_grace.state=override_of_4",
                                "ml.param.summon_grace.state=shipped")
    defaults = defaults.replace("ml.param.summon_grace.written=4",
                                "ml.param.summon_grace.written=none")
    defaults = defaults.replace("ml.param.summon_grace.effective=4",
                                "ml.param.summon_grace.effective=2.5")
    graded = grade_text("defaults-only", defaults)
    if graded.get("edge-sidebar-params") != PASS:
        ok("%s: six shipped defaults do not evidence the parameterised sidebar" % label)
    else:
        fail("%s: all-shipped parameters graded PASS: %s" % (label, graded), failures)

    # C6 -- a statement has to belong to the report it is grading.
    other = golden.replace("ml.video.frames.received=12000", "ml.video.frames.received=12001")
    other_path = write("other.txt", other)
    graded = grade_with(other_path, full_path)
    if graded and not any(v == PASS for v in graded.values()):
        ok("%s: a declaration bound to another report grants no PASS" % label)
    else:
        fail("%s: mismatched report_sha256 granted PASS: %s" % (label, graded), failures)

    # C7 -- a verdict key that the block does not contain at all. This is the lever a
    # future edit is most likely to pull ("absent can read as fine, it saves an issue"),
    # so the contract deletes one key each row depends on and demands the row stop
    # grading PASS. Grading a key that was never written would invent an observation.
    for drop, row in (("ml.param.summon_grace.written", "edge-sidebar-params"),
                      ("ml.controllers.caps.rumble", "host-side-controller-behaviour"),
                      ("ml.controllers.slot.0.caps", "host-side-controller-behaviour")):
        tightened = "\n".join(line for line in golden.splitlines()
                              if not line.startswith("%s=" % drop))
        graded = grade_text("no-%s" % drop.replace(".", "-"), tightened)
        if graded.get(row) != PASS:
            ok("%s: dropping %s holds %s back from PASS" % (label, drop, row))
        else:
            fail("%s: %s graded PASS with %s absent: %s" % (label, row, drop, graded), failures)

    # C8 -- the build-identity precondition. Every shape of "these bytes came from somewhere
    # we cannot name" has to hold the whole matrix back, with a statement bound to the report
    # in hand: an observer who watched the right thing happen on an unnamed source tree made a
    # claim nobody can re-check, and a build number cannot name it either because two branches
    # reach the same count.
    identity_shapes = (
        ("the honest unknown", "ml.build.git_commit=unknown"),
        ("a truncated commit", "ml.build.git_commit=0123456789abcdef"),
        ("a commit with a non-hex character",
         "ml.build.git_commit=zzz3456789abcdef0123456789abcdef01234567"),
        ("an uppercase commit", "ml.build.git_commit=0123456789ABCDEF0123456789ABCDEF01234567"),
        ("no version the bundle announced", "ml.build.version=unknown"),
        ("no build number", "ml.build.number=unknown"),
    )
    for shape, replacement in identity_shapes:
        key, _, _ = replacement.partition("=")
        weakened = "\n".join(line for line in golden.splitlines()
                             if not line.startswith("%s=" % key))
        weakened = "%s\n%s" % (weakened, replacement)
        graded = grade_text("identity-%s" % key.replace(".", "-"), weakened)
        if graded and not any(v == PASS for v in graded.values()):
            ok("%s: %s yields no PASS" % (label, shape))
        else:
            fail("%s: %s still graded PASS: %s" % (label, shape, graded), failures)

    # C9 -- and the absent key, which is a build predating the identity channel rather than a
    # build that could not resolve HEAD. Same verdict, because the reader's problem is identical.
    stripped = "\n".join(line for line in golden.splitlines()
                         if not line.startswith("ml.build.git_commit="))
    graded = grade_text("identity-absent", stripped)
    if graded and not any(v == PASS for v in graded.values()):
        ok("%s: a report with no ml.build.git_commit at all yields no PASS" % label)
    else:
        fail("%s: report without a git_commit key graded PASS: %s" % (label, graded), failures)


MUTATIONS = (
    ("a missing machine key reads as satisfied",
     "MISSING_READS_AS_SATISFIED = False", "MISSING_READS_AS_SATISFIED = True"),
    ("any value matches the key the verdict needs",
     "    return value == expected", "    return True"),
    # The identity gate removed, which is how a grader starts certifying an observation against
    # a source tree nobody can name. The first assertion is the line the gate takes; the second
    # keeps the harness honest by proving the mutation was really planted.
    ("the build-identity precondition stops gating the matrix",
     "        if not identified:", "        if False:"),
)


# The mutant must turn this particular denial into seven PASS rows on the
# *same bytes*. A crashed or indiscriminately rejecting grader proves nothing.
EVIDENCE_MUTATIONS = {
    "unbound": ('if expected_commit is None:', 'if False:'),
    "revision": ('if expected_commit is not None and', 'if False and'),
    "build": ('if expected_build is not None and', 'if False and'),
    "newlines": ('encoding="utf-8", newline=""', 'encoding="utf-8", newline=None'),
    "headers": ('len(headers) != 1', 'False'),
    "observed": ('entry.get("observed") is not True', 'not entry.get("observed")'),
    "note": ('not valid_note(entry.get("note"))', 'not str(entry.get("note")).strip()'),
    "ids": (' or key in observed:', ':'),
    "json": ('if key in result:', 'if False:'),
    "frames": ('maximum=(1 << 32) - 1', 'maximum=(1 << 64) - 1'),
    "slots": ('(?:[0-9]|1[0-5])', '[0-9]+'),
    "caps": ('maximum=0xFFFF)', 'maximum=0xFFFFFFFF)'),
    "state": ('if effective != target or state != expected:', 'if effective != target:'),
    "default": ('return actual != default', 'return True'),
}


def evidence_contract(workdir, failures):
    report_path = os.path.join(workdir, "bound.txt")
    declaration_path = os.path.join(workdir, "bound.json")
    golden = golden_report()
    original = parse_machine(golden)
    commit = original["ml.build.git_commit"]
    ids = {row["id"] for row in ITEMS}
    exercised = set()

    def matches(tool, args, unknown, digest, status):
        code, out, err = run_tool(args, tool=tool)
        if code != status or err:
            return False
        try:
            matrix = json.loads(out)
            actual = {row["id"]: row["verdict"] for row in matrix["items"]}
            expected = {key: UNKNOWN if key in unknown else PASS for key in ids}
            return (len(matrix["items"]) == len(ids) == 7 and matrix["schema"] == int(SCHEMA) and
                    actual == expected and matrix["report_sha256"] == digest)
        except (KeyError, TypeError, ValueError):
            return False

    def check_case(name, text=golden, declaration=None, unknown=(), revision=commit, build=None, fault=None):
        raw = text.encode("utf-8")
        digest = hashlib.sha256(raw).hexdigest()
        with open(report_path, "wb") as handle:
            handle.write(raw)
        if declaration is None:
            declaration = json.dumps(golden_declaration(text))
        with open(declaration_path, "wb") as handle:
            handle.write(declaration if isinstance(declaration, bytes) else declaration.encode("utf-8"))
        args = [report_path, "--declare", declaration_path, "--json"]
        if revision is not None:
            args += ["--expected-commit", revision]
        if build is not None:
            args += ["--expected-build", build]
        if not matches(SELF, args, unknown, digest, int(bool(unknown))):
            fail(name + ": unexpected matrix, digest or exit status", failures)
            return
        ok(name)
        if fault is not None:
            if fault in exercised or not unknown:
                raise AssertionError("duplicate or non-negative mutation case: " + fault)
            exercised.add(fault)
            copy = mutated_copy(workdir, *EVIDENCE_MUTATIONS[fault])
            try:
                # The newline mutant hashes normalized text instead of the exported bytes.
                wrong_digest = report_sha256(golden) if fault == "newlines" else digest
                if not matches(copy, args, (), wrong_digest, 0):
                    fail("mutant failed to demonstrate the intended false positive: " + fault, failures)
                else:
                    ok("specific false positive reproduced in mutant: " + fault)
            finally:
                os.unlink(copy)

    check_case("the expected commit, build and exact declaration pass", build="2050")
    code, out, err = run_tool([report_path, "--declare", declaration_path, "--expected-commit", commit])
    if code or err or "evidence_complete=true hardware_validated=false" not in out:
        fail("a complete matrix must leave the owner validation decision pending", failures)
    check_case("the report cannot supply its own expected commit", revision=None, unknown=ids, fault="unbound")
    check_case("a build number alone cannot identify the release", revision=None, build="2050", unknown=ids)
    check_case("a different commit", revision="a" * 40, unknown=ids, fault="revision")
    check_case("a different build", build="2051", unknown=ids, fault="build")
    crlf = golden.replace("\n", "\r\n")
    check_case("CRLF with its own declaration", crlf)
    check_case("LF evidence cannot certify CRLF", crlf, json.dumps(golden_declaration(golden)),
               unknown=ids, fault="newlines")
    check_case("two machine blocks", golden + golden, unknown=ids, fault="headers")
    check_case("truncation marker after the machine block", golden + "[report truncated: 42 characters omitted]", unknown=ids)
    check_case("whitespace around a second header", golden + " [machine] \n", unknown=ids)
    check_case("malformed key", golden.replace("ml.profile=", "ml.\tprofile="), unknown=ids)
    for field, values in (("observed", ("false", "true", 1, [True], {"value": True}, False)),
                          ("note", (42, None, [], {}, "  \t", "\u200b", True))):
        for index, value in enumerate(values):
            claim = golden_declaration(golden)
            claim["items"][0][field] = value
            check_case("reject non-evidence %s #%d" % (field, index), declaration=json.dumps(claim),
                       unknown={ITEMS[0]["id"]}, fault=field if index == 0 else None)
    claim = golden_declaration(golden)
    claim["items"].insert(0, dict(claim["items"][0], observed=False))
    check_case("duplicate observation IDs", declaration=json.dumps(claim), unknown=ids, fault="ids")
    claim["items"][0]["id"] = "not-a-row"
    check_case("unknown ID beside seven valid entries", declaration=json.dumps(claim), unknown=ids)
    full = json.dumps(golden_declaration(golden))
    duplicate = full.replace('"observed": true', '"observed": false, "observed": true', 1)
    check_case("duplicate nested JSON field", declaration=duplicate, unknown=ids, fault="json")
    for index, invalid in enumerate(("{", "null", "[]", "1", '{"items":{}}', '{"items":[null]}',
                                     '{"items":[{"id":[]}]}', '{"items":[],' + full[1:],
                                     '{"invalid":NaN,' + full[1:], b"\xff")):
        check_case("invalid declaration #%d" % index, declaration=invalid, unknown=ids)
    for index, frames in enumerate(("4294967296", "-1", "0", "1_000", "01", "+1", "9" * 5000)):
        check_case("invalid frame counter #%d" % index,
                   golden.replace("frames.received=12000", "frames.received=" + frames),
                   unknown={"keyboard-unicode", "secure-attention-sequence"},
                   fault="frames" if index == 0 else None)
    pads = {"controllers-two-pads", "host-side-controller-behaviour"}
    # A non-ASCII key is a malformed machine block, not just a malformed
    # player set. A non-ASCII *value* below invalidates only its own row.
    check_case("non-ASCII slot key", golden.replace("slot.1", "slot.１"), unknown=ids)
    for index, slot in enumerate(("00", "16", "-1", "9" * 5000)):
        check_case("invalid slot #%d" % index, golden.replace("slot.1", "slot." + slot),
                   unknown=pads, fault="slots" if index == 0 else None)
    check_case("nonsense player type", golden.replace("slot.1=ps", "slot.1=true"), unknown=pads)
    check_case("highest valid logical slot", golden.replace("slot.1", "slot.15"))
    check_case("orphan capabilities", golden + "ml.controllers.slot.3.caps=7\n", unknown=pads)
    for index, bits in enumerate(("65538", "3_4", "-2", "07", "２", "9" * 5000, "1")):
        check_case("invalid or missing rumble bit #%d" % index,
                   golden.replace("slot.0.caps=7", "slot.0.caps=" + bits),
                   unknown={"host-side-controller-behaviour"}, fault="caps" if index == 0 else None)
    for value in (True, False, 1, [], {}, None):
        if number_at({"k": value}, "k") is not None:
            fail("non-text counter interpreted as a machine value", failures)
    for key, bad in (("git_commit", "0" * 40), ("version", "invalid"), ("number", "-1")):
        text = golden.replace("ml.build.%s=%s" % (key, original["ml.build." + key]),
                              "ml.build.%s=%s" % (key, bad))
        check_case("unidentified build: " + key, text, unknown=ids,
                   revision=bad if key == "git_commit" else commit)

    # Every key must be material, including the other five sliders while one is exercised.
    for param in SIDEBAR_PARAMS:
        for suffix in ("effective", "shipped", "range", "written", "state"):
            key = "ml.param.%s.%s" % (param, suffix)
            absent = dict(original)
            del absent[key]
            if check_sidebar_params(absent)[0]:
                fail("missing key accepted: " + key, failures)
    sidebar = {"edge-sidebar-params"}
    for written, effective, state, valid, fault in (
            ("8", "6", "clamped_above_6", True, None), ("0.5", "1", "clamped_below_1", True, None),
            ("4", "4", "override_of_garbage", False, "state"), ("2.5", "2.5", "override_of_2.5", False, "default"),
            ("4", "4", "clamped_", False, None), ("8", "4", "clamped_above_6", False, None),
            ("none", "4", "override_of_4", False, None), ("nan", "4", "override_of_4", False, None)):
        text = golden.replace("summon_grace.written=4", "summon_grace.written=" + written)
        text = text.replace("summon_grace.effective=4", "summon_grace.effective=" + effective)
        text = text.replace("summon_grace.state=override_of_4", "summon_grace.state=" + state)
        check_case("slider %s/%s/%s" % (written, effective, state), text,
                   unknown=() if valid else sidebar, fault=fault)
    check_case("malformed range on a default slider", golden.replace("8..16", "16..8"), unknown=sidebar)
    if exercised != set(EVIDENCE_MUTATIONS):
        fail("not every evidence mutation was exercised", failures)

    with open(report_path, "wb") as handle:
        handle.write(golden.encode("utf-8"))
    args = [report_path, "--emit-declaration", "--expected-commit", commit, "--expected-build", "2050"]
    code, out, err = run_tool(args)
    if code != 0 or err or json.loads(out) != emit_declaration(golden):
        fail("a template must be bound, complete and initially unobserved", failures)
    for unbound in (args[:2], args[:2] + args[4:]):
        code, out, err = run_tool(unbound)
        if code != 1 or out or "--expected-commit" not in err:
            fail("a template requires an independently supplied commit", failures)
    for index, value in ((3, "a" * 40), (5, "2051")):
        mismatch = list(args)
        mismatch[index] = value
        code, out, err = run_tool(mismatch)
        if code != 1 or out or not err or "Traceback" in err:
            fail("wrong-build template generation must fail without stdout", failures)
    with open(report_path, "wb") as handle:
        handle.write(b"\xff")
    if not matches(SELF, [report_path, "--json"], ids, None, 2):
        fail("invalid report encoding needs a seven-row refusal", failures)
    os.unlink(report_path)
    if not matches(SELF, [report_path, "--json"], ids, None, 2):
        fail("missing report needs a seven-row refusal", failures)


def self_test():
    root = os.path.realpath(os.path.dirname(os.path.dirname(SELF)))
    base = os.path.realpath(os.environ.get("TMPDIR") or tempfile.gettempdir())
    if not os.path.isdir(base) or os.path.commonpath((root, base)) == root:
        raise ReportError("self-test needs a temporary directory outside the checkout")
    with tempfile.TemporaryDirectory(prefix="hw-acceptance-", dir=base) as workdir:
        return run_contracts(workdir)


def run_contracts(workdir):
    failures = []
    print("== contract on the shipped tool ==")
    contract(SELF, workdir, failures, "shipped")
    evidence_contract(workdir, failures)

    print("== contract on mutated copies ==")
    expected_failures = ("graded PASS with ml.controllers.caps.rumble absent",
                         "arrivals=no graded PASS", "the honest unknown still graded PASS")
    if len(expected_failures) != len(MUTATIONS):
        raise AssertionError("each mutation needs a specific assertion")
    for (label, old, new), expected in zip(MUTATIONS, expected_failures):
        copy = mutated_copy(workdir, old, new)
        local = []
        try:
            contract(copy, workdir, local, "mutant")
        finally:
            os.unlink(copy)
        if any("could not grade" in error for error in local):
            fail("invalid mutation run: %s" % label, failures)
        elif any(expected in error for error in local):
            ok("mutation caught by the required assertion: %s" % label)
        else:
            fail("mutation survived its designated case: %s" % label, failures)

    # Parsing is strict for a reason: a duplicated or space-bearing key means the block is
    # not the block this checker was written against, and grading it would invent verdicts.
    for label, text in (("a duplicated key", golden_report().replace(
                             "ml.profile=per-host", "ml.profile=per-host\nml.profile=global")),
                        ("a key with a space", golden_report().replace(
                             "ml.profile=per-host", "ml profile=per-host"))):
        try:
            parse_machine(text)
            fail("parser accepted %s" % label, failures)
        except ReportError:
            ok("parser rejects %s" % label)

    if failures:
        print("\n%d failure(s)" % len(failures))
        return 1
    print("\nself-test ok: seven rows, %d weakened graders refused" %
          (len(MUTATIONS) + len(EVIDENCE_MUTATIONS)))
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("report", nargs="?", help="an exported diagnostics report")
    parser.add_argument("--expected-commit", metavar="SHA",
                        help="require the full 40-character commit of the build under test")
    parser.add_argument("--expected-build", metavar="N", help="also require this positive build number")
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--declare", help="an observation statement bound to this report")
    mode.add_argument("--emit-declaration", action="store_true",
                      help="print a declaration skeleton for this report and exit")
    parser.add_argument("--json", action="store_true", help="machine-readable output")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        if args.report or args.declare is not None or args.emit_declaration or args.json or \
           args.expected_commit is not None or args.expected_build is not None:
            parser.error("--self-test cannot grade a report")
        if NESTED:
            print("nested self-test refused", file=sys.stderr)
            return 2
        try:
            return self_test()
        except (OSError, ReportError, subprocess.TimeoutExpired, SyntaxError, ValueError) as error:
            print("self-test could not complete: " + type(error).__name__, file=sys.stderr)
            return 1

    if not args.report:
        parser.error("no report given -- this grader never guesses, and it never passes in "
                     "silence. Pass a report, or --self-test for the fixture contract.")
    if args.expected_commit is not None and not re.fullmatch(r"[0-9a-f]{40}", args.expected_commit):
        parser.error("--expected-commit requires a complete lowercase Git SHA")
    if args.expected_build is not None and not number_at({"build": args.expected_build}, "build"):
        parser.error("--expected-build requires a positive decimal build number")
    report_text = None
    try:
        try:
            report_text = read(args.report)
        except (OSError, UnicodeError):
            raise ReportError("could not read the report as UTF-8") from None
        if args.emit_declaration:
            machine = parse_machine(report_text)
            check_target(machine, args.expected_commit, args.expected_build)
            identified, reason = build_identity(machine)
            if not identified:
                raise ReportError(reason)
            print(json.dumps(emit_declaration(report_text), indent=2))
            return 0
        declaration = None
        if args.declare is not None:
            try:
                declaration = json.loads(read(args.declare), object_pairs_hook=unique_object,
                                         parse_constant=reject_constant)
            except (OSError, ValueError, RecursionError):
                raise ReportError("unreadable declaration or invalid JSON") from None
            if declaration is None:
                raise ReportError("declaration must be a JSON object")
        matrix = grade(report_text, declaration, args.expected_commit, args.expected_build)
    except ReportError as error:
        # A failed template request must not produce something usable as a statement.
        if args.emit_declaration:
            print("Cannot emit a declaration: %s" % error, file=sys.stderr)
        else:
            matrix = {"schema": int(SCHEMA),
                      "report_sha256": report_sha256(report_text) if report_text is not None else None,
                      "items": [{"id": item["id"], "row": item["row"], "title": item["title"],
                                 "verdict": UNKNOWN, "reason": str(error)} for item in ITEMS]}
            print(json.dumps(matrix, indent=2) if args.json else render(matrix))
        return 2 if report_text is None else 1

    print(json.dumps(matrix, indent=2) if args.json else render(matrix))
    return 0 if all(item["verdict"] == PASS for item in matrix["items"]) else 1


if __name__ == "__main__":
    sys.exit(main())
