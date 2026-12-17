#!/usr/bin/env python3
"""Prove the AI Native semantic event stream and the headless CLI say what an Agent needs.

The 2202 iteration promises two things to an Agent that has no UI: a JSONL file of
semantic runtime events it can tail, and an app binary that answers `--ai-native
report|events` instead of opening a window. Both are cheap to break quietly -- a
renamed event field, a dropped newline, a path that ignores its test override, a hook
that only exists in DEBUG builds -- and a gate that only reads the code cannot tell
the difference, so the emitter is compiled and driven.

The driver issues three known events, flushes, and re-reads the file: one line per
event, each line valid JSON, every line carrying ts/seq/pid/event, seq strictly
increasing from 1, the three event names in the order issued, the data payload
intact, the ISO-8601 timestamp parseable, and the file stable after flushAndClose.
The default location is resolved only. All I/O, including every mutated writer,
uses isolated fixtures. Drive the actual CLI functions against a synthetic report,
then exercise concurrent writers, replacement, unsafe paths and failed reads.

Every binary mutation must match once, compile, run and trip the intended check;
a compiler error, crash or timeout never counts as a catch.

Finally the wiring is checked from the text of the tree, because the stream is worth
nothing if an event is never emitted or the CLI never reached: the eight emit sites
(key mapping, edge controls opened/closed, mouse capture both outcomes, stream
start/stop, report generation) must each be present in their file, the headless hook
must sit outside the DEBUG block in the app delegate, and the emitter must be
registered in the project file.

Usage: ai-native-event-stream-tests.py [root]
Exit 0 when the shipping emitter passes, every planted defect is caught, and the
wiring holds.
"""
import fcntl
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

sys.dont_write_bytecode = True

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import apple_toolchain

ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
EMITTER_HEADER = "Limelight/macOS/Helpers/AIEventEmitter.h"
EMITTER_SOURCE = "Limelight/macOS/Helpers/AIEventEmitter.m"
APP_DELEGATE = "Limelight/macOS/AppDelegateForAppKit.m"
PBX = "Moonlight.xcodeproj/project.pbxproj"
HID = "Limelight/Input/HIDSupport.m"
STREAM = "Limelight/macOS/ViewControllers/StreamViewController.m"
MOUSE = "Limelight/macOS/ViewControllers/StreamViewController+MouseCapture.m"
MENU = "Limelight/macOS/ViewControllers/StreamViewController+MenuUI.m"
LIVE = "Limelight/macOS/Helpers/DiagnosticsReportBuilder+Live.m"
DEFAULT_REL = os.path.join("Library", "Logs", "Moonlight", "ai-events.jsonl")
PBX_ENTRY = "macOS/Helpers/AIEventEmitter.m,"
MIN_DRIVER_CHECKS = 14

failures = []


def check(ok, message):
    print("%s %s" % ("ok  " if ok else "FAIL", message))
    if not ok:
        failures.append(message)


def read(rel):
    with open(os.path.join(ROOT, rel), encoding="utf-8") as handle:
        return handle.read()


def _worker_count(job_count, ceiling=4):
    try:
        cpus = os.cpu_count() or 1
    except Exception:
        cpus = 1
    return max(1, min(ceiling, cpus, job_count))


DRIVER = r'''
#import <Foundation/Foundation.h>
#import "AIEventEmitter.h"
#import "Window.h"
#include <errno.h>
#include <signal.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Exercise the shipping CLI without AppKit, the user's store, or a UI launch.
@interface DiagnosticsReportBuilder : NSObject
+ (NSString *)currentReport;
+ (NSData *)canonicalReportBytesFromString:(NSString *)report;
@end
@implementation DiagnosticsReportBuilder
+ (NSString *)currentReport { return @"状态：正常\r\n\n"; }
/* production report bytes */
@end

/* production CLI */

static BOOL stillOpen(NSString *path) {
    struct stat disk, opened;
    if (stat(path.fileSystemRepresentation, &disk) != 0) return YES;
    NSArray *descriptors = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:@"/dev/fd"
                                                                               error:NULL];
    if (descriptors.count == 0) return YES;
    for (NSString *name in descriptors) {
        if (fstat(name.intValue, &opened) == 0 && disk.st_ino == opened.st_ino &&
            disk.st_dev == opened.st_dev) return YES;
    }
    return NO;
}

static const char *EVENTS[3] = {"stream_started", "key_mapping", "edge_controls_opened"};
static int gFailures = 0;
static int gChecks = 0;

static void ck(BOOL ok, const char *what) {
    gChecks += 1;
    if (!ok) {
        gFailures += 1;
        printf("FAIL %s\n", what);
    }
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        const char *override = getenv("ML_AI_EVENTS_PATH");
        if (argc == 2 && strcmp(argv[1], "--invalid-path") == 0) {
            return override && AIEventEmitter.eventsFilePath.length == 0 ? 0 : 1;
        }
        if (argc == 2 && strcmp(argv[1], "--default-path") == 0) {
            // Resolution only. Do not stat, create, emit, open or remove the default file.
            if (override) return 2;
            printf("%s\n", AIEventEmitter.eventsFilePath.fileSystemRepresentation);
            return 0;
        }
        NSString *root = [[NSString stringWithUTF8String:argv[0]] stringByDeletingLastPathComponent];
        NSString *path = override ? [NSString stringWithUTF8String:override] : nil;
        ck(root.isAbsolutePath && [path hasPrefix:[root stringByAppendingString:@"/"]] &&
           ![path.pathComponents containsObject:@".."] &&
           [AIEventEmitter.eventsFilePath isEqualToString:path],
           "the writer resolves the private fixture path before any I/O");
        if (gFailures) {
            printf("RUN FAILED (%d checks)\n", gChecks);
            return 1; // Including the mutant that ignores the override.
        }
        if (argc == 2 && strcmp(argv[1], "--windows") == 0) {
            VideoStats w = {.measurementStartTimestamp = 1000, .receivedFrames = 1,
                            .decodedFrames = 1, .interpolatedFrames = 1};
            MLFinishVideoWindow(&w, 1999, (VideoStats){0});
            MLEmitClosedVideoStall(w); // Startup, not a completed stall.
            MLFinishVideoWindow(&w, 2000, (VideoStats){0});
            MLEmitClosedVideoStall(w);
            VideoStats next = {.measurementStartTimestamp = 2000, .receivedFrames = 2,
                               .decodedFrames = 2, .interpolatedFrames = 2,
                               .hasDecoderOutputCount = true, .decoderOutputFrames = 1};
            MLFinishVideoWindow(&next, 3150, w);
            MLEmitClosedVideoStall(next);
            VideoStats lost = {.measurementStartTimestamp = 3150, .receivedBytes = 512};
            MLFinishVideoWindow(&lost, 4150, next);
            MLEmitClosedVideoStall(lost);
            VideoStats recovered = {.measurementStartTimestamp = 4150, .receivedFrames = 1,
                                    .decodedFrames = 1, .renderedFrames = 1};
            MLFinishVideoWindow(&recovered, 5150, lost);
            MLEmitClosedVideoStall(recovered); // Healthy, no new stall event.
            [AIEventEmitter flushAndClose];
            return 0;
        }
        if (argc == 2 && strcmp(argv[1], "--batch") == 0) {
            for (int i = 0; i < 24; i++) {
                [AIEventEmitter emit:@"batch" data:@{@"ordinal": @(i)}];
            }
            [AIEventEmitter flushAndClose];
            return 0;
        }
        if (argc > 1) {
            MLRunAINativeCLIAndExitIfRequested();
            return 73; // Would have launched the UI.
        }

        [AIEventEmitter emit:@"stream_started" data:nil];
        [AIEventEmitter emit:@"key_mapping"
                        data:@{@"mode": @"typed", @"layout": @"com.apple.keylayout.ABC",
                               @"host": @"host-uuid-1"}];
        [AIEventEmitter emit:@"edge_controls_opened"
                        data:@{@"reason": @"edge-sensor-arrival", @"edge": @(3)}];
        [AIEventEmitter flushAndClose];
        ck(!stillOpen(path), "the barrier closes the real writer descriptor");

        NSData *raw = [NSData dataWithContentsOfFile:path];
        ck(raw != nil, "the event file exists after flush");
        if (raw == nil) {
            printf("RUN FAILED (%d checks)\n", gChecks);
            return 1;
        }
        NSString *text = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
        NSArray<NSString *> *lines = [text componentsSeparatedByString:@"\n"];
        NSMutableArray<NSString *> *nonempty = [NSMutableArray array];
        for (NSString *line in lines) {
            if (line.length > 0) { [nonempty addObject:line]; }
        }
        ck(nonempty.count == 3, "one line per event, no torn or merged line");
        ck([text hasSuffix:@"\n"], "the file ends with a newline");
        NSDateFormatter *format = [[NSDateFormatter alloc] init];
        format.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        format.timeZone = [NSTimeZone timeZoneWithName:@"UTC"];
        format.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
        long previous = 0;
        for (NSUInteger i = 0; i < MIN(nonempty.count, (NSUInteger)3); i++) {
            char what[128];
            id object = [NSJSONSerialization JSONObjectWithData:
                             [nonempty[i] dataUsingEncoding:NSUTF8StringEncoding]
                                                      options:0 error:NULL];
            snprintf(what, sizeof(what), "line %lu is valid JSON", (unsigned long)(i + 1));
            ck([object isKindOfClass:[NSDictionary class]], what);
            if (![object isKindOfClass:[NSDictionary class]]) { continue; }
            NSDictionary *record = (NSDictionary *)object;
            snprintf(what, sizeof(what), "line %lu carries ts, seq, pid and event",
                     (unsigned long)(i + 1));
            ck(record[@"ts"] != nil && record[@"seq"] != nil &&
               record[@"pid"] != nil && record[@"event"] != nil, what);
            NSNumber *seq = [record[@"seq"] isKindOfClass:[NSNumber class]] ? record[@"seq"] : nil;
            snprintf(what, sizeof(what), "line %lu continues the sequence at %ld",
                     (unsigned long)(i + 1), (long)previous + 1);
            ck(seq != nil && (long)seq.integerValue == (long)previous + 1, what);
            previous = seq != nil ? (long)seq.integerValue : previous;
            snprintf(what, sizeof(what), "line %lu is the event %s", (unsigned long)(i + 1),
                     EVENTS[i]);
            ck([record[@"event"] isKindOfClass:[NSString class]] &&
               [record[@"event"] isEqualToString:@(EVENTS[i])], what);
            ck([record[@"pid"] isEqual:@(getpid())], "the pid belongs to the emitting process");
            ck([record[@"ts"] isKindOfClass:NSString.class] && [record[@"ts"] length] == 24 &&
               [format dateFromString:record[@"ts"]] != nil,
               "the timestamp parses as ISO-8601 UTC with milliseconds");
            if (i == 0) ck(record[@"data"] == nil, "nil data is omitted");
            if (i == 1) {
                ck([record[@"data"][@"mode"] isEqualToString:@"typed"] &&
                   [record[@"data"][@"host"] isEqualToString:@"host-uuid-1"],
                   "the data payload arrives intact");
            }
            if (i == 2) {
                ck([record[@"data"][@"reason"] isEqualToString:@"edge-sensor-arrival"],
                   "the event data keeps its string values");
            }
        }
        [AIEventEmitter flushAndClose];
        NSData *after = [NSData dataWithContentsOfFile:path];
        ck([after isEqualToData:raw], "flushAndClose leaves the file stable");
        // Rotate only the private fixture. A second emit in the same process
        // must re-open with its sequence intact, not follow the old inode.
        NSString *rotated = [path stringByAppendingPathExtension:@"previous"];
        ck([[NSFileManager defaultManager] moveItemAtPath:path toPath:rotated error:NULL],
           "the test can rotate its private log");
        [AIEventEmitter emit:@"reopened" data:nil];
        [AIEventEmitter flushAndClose];
        NSUInteger count = 0;
        NSData *snapshot = [AIEventEmitter eventSnapshotWithCount:&count error:NULL];
        id last = snapshot ? [NSJSONSerialization JSONObjectWithData:snapshot options:0 error:NULL] : nil;
        ck(count == 1 && [last isKindOfClass:NSDictionary.class] &&
           [last[@"seq"] isEqual:@4] && [last[@"event"] isEqual:@"reopened"] && !stillOpen(path),
           "reopening after rotation continues the process sequence and closes both handles");
        ck([[NSData dataWithContentsOfFile:rotated] isEqualToData:raw],
           "the rotated file is untouched");
        if (gFailures == 0) {
            printf("RUN PASSED (%d checks)\n", gChecks);
            return 0;
        }
        printf("RUN FAILED (%d checks)\n", gChecks);
        return 1;
    }
}
'''


def scratch():
    base = Path(os.environ.get("TMPDIR") or tempfile.gettempdir()).resolve(strict=True)
    root = Path(ROOT).resolve(strict=True)
    if not base.is_dir() or base == root or root in base.parents:
        raise ValueError("TMPDIR must be a managed directory outside the checkout")
    return tempfile.TemporaryDirectory(prefix="ai-events-", dir=base)


def environment(work):
    keep = ("HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "DEVELOPER_DIR", "TOOLCHAINS")
    env = {k: os.environ[k] for k in keep if k in os.environ}
    env["TMPDIR"] = str(work)
    env["CLANG_MODULE_CACHE_PATH"] = str(Path(work) / "modules")
    return env


def drive(work, fixture, *args, stdout=subprocess.PIPE):
    env = environment(work)
    if fixture is not None:
        env["ML_AI_EVENTS_PATH"] = str(Path(work) / fixture)
    elif args != ("--default-path",):
        raise ValueError("only the path resolver may omit the override")
    return subprocess.run([str(Path(work) / "emitter"), *args], cwd=work, env=env,
                          stdin=subprocess.DEVNULL, stdout=stdout, stderr=subprocess.PIPE, timeout=15)


def compile_and_run(work, source, cc, sdk):
    """Compile the actual CLI with only its app-dependent report source stubbed."""
    delegate = read(APP_DELEGATE)
    start = "static BOOL MLWriteCLIOutput("
    end = "- (void)applicationWillFinishLaunching:"
    if delegate.count(start) != 1 or delegate.count(end) != 1 or delegate.index(start) >= delegate.index(end):
        return None, "missing or ambiguous production CLI boundary"
    cli = delegate[delegate.index(start):delegate.index(end)]
    header = read("Limelight/Stream/VideoDecoderRenderer.h")
    policy = header[header.index("typedef struct {"):header.index("@interface VideoDecoderRenderer")]
    renderer = read("Limelight/Stream/VideoDecoderRenderer.m")
    emitter = renderer.index("static void MLEmitClosedVideoStall(")
    emit_stall = renderer[emitter:renderer.index("\n}\n", emitter) + 2]
    directory = Path(work)
    (directory / "Window.h").write_text("#include <stdbool.h>\n" + policy + "\n" + emit_stall + "\n",
                                        encoding="utf-8")
    (directory / "AIEventEmitter.h").write_text(read(EMITTER_HEADER), encoding="utf-8")
    (directory / "AIEventEmitter.m").write_text(source, encoding="utf-8")
    builder = read("Limelight/macOS/Helpers/DiagnosticsReportBuilder.m")
    first = builder.index("static BOOL MLIsLineBreak(")
    last = builder.index("+ (BOOL)writeReport:", first)
    driver = DRIVER.replace("/* production CLI */", cli)
    driver = driver.replace("/* production report bytes */", builder[first:last])
    (directory / "driver.m").write_text(driver, encoding="utf-8")
    built = subprocess.run(
        [cc, "-x", "objective-c", "-fobjc-arc", "-fblocks", "-isysroot", sdk, "-Wall", "-Werror",
         "-mmacosx-version-min=27.0", "-framework", "Foundation", "driver.m", "AIEventEmitter.m",
         "-o", "emitter"], cwd=work, env=environment(work), capture_output=True, text=True, timeout=90)
    if built.returncode != 0:
        # Do not publish the toolchain environment or a transcript from CI.
        sites = re.findall(r"(?:driver|AIEventEmitter)\.[mh]:[0-9]+:[0-9]+: (?:fatal )?error", built.stderr)
        return None, apple_toolchain.PROBE_BUILD_FAILED_MESSAGE + ": " + ", ".join(sites[:5])
    ran = drive(work, "events.jsonl")
    return ran.returncode, ran.stdout.decode("utf-8", errors="replace").strip()


def io_contract(work):
    directory = Path(work)
    path_only = drive(work, None, "--default-path")
    expected = os.path.join(os.path.expanduser("~"), DEFAULT_REL)
    check(path_only.returncode == 0 and path_only.stdout == os.fsencode(expected) + b"\n",
          "the default path resolves without touching it")
    for bad in ("", "relative.jsonl", "~/relative.jsonl"):
        env = environment(work)
        env["ML_AI_EVENTS_PATH"] = bad
        resolved = subprocess.run([str(directory / "emitter"), "--invalid-path"], cwd=work,
                                  env=env, capture_output=True, timeout=15)
        check(resolved.returncode == 0 and not resolved.stdout,
              "an invalid override never selects the real log")
    check(drive(work, "unused", "--ordinary").returncode == 73,
          "without the CLI flag the app continues its normal launch")
    for args in ((), ("invalid",), ("events", "extra")):
        ran = drive(work, "unused", "--ai-native", *args)
        check(ran.returncode == 2 and not ran.stdout and not (directory / "unused").exists(),
              "bad CLI arity or command does not enter the UI or emit")

    def status(name, state, code, size=None, records=None):
        ran = drive(work, name, "--ai-native", "status")
        body = json.loads(ran.stdout)
        check(ran.returncode == code and body.get("schema") == 1 and
              set(body) == {"schema", "build", "event_log"} and
              set(body["build"]) == {"git_commit", "version", "number"} and
              body["event_log"] == {"state": state, "bytes": size, "records": records},
              "status is a payload-free summary: " + state)

    windows = drive(work, "windows.jsonl", "--windows")
    rows = [json.loads(line) for line in (directory / "windows.jsonl").read_bytes().splitlines()]
    fields = {"window_ms", "stall_ms", "no_decode", "no_source_submit", "received",
              "decode_accepted", "source_submitted", "interpolated"}
    check(windows.returncode == 0 and len(rows) == 3 and
          all(row["event"] == "video_stall_window" for row in rows) and
          [set(row["data"]) for row in rows] == [fields, fields | {"vt_outputs"}, fields] and
          rows[1]["data"]["vt_outputs"] == 1 and rows[1]["data"]["decode_accepted"] == 2 and
          [(r["data"]["no_decode"], r["data"]["no_source_submit"], r["data"]["stall_ms"])
           for r in rows] == [(0, 1, 1000), (0, 2, 2150), (1, 0, 1000)] and
          rows[1]["data"]["window_ms"] == 1150 and rows[1]["data"]["interpolated"] == 2,
          "one semantic event per abnormal closed window, none for startup or recovery")
    absent = "not-created/log.jsonl"
    ran = drive(work, absent, "--ai-native", "events")
    status(absent, "missing", 0)
    check(ran.returncode == 0 and not ran.stdout and not (directory / "not-created").exists(),
          "no log yet means an empty result, not a new file")
    empty = directory / "empty.jsonl"
    empty.touch(mode=0o600)
    status(empty.name, "ready", 0, 0, 0)
    check(not empty.stat().st_size, "status does not record itself")

    name = "new/report.jsonl"
    report = drive(work, name, "--ai-native", "report")
    path = directory / name
    before = path.read_bytes()
    check(report.returncode == 0 and report.stdout == "状态：正常\n".encode() and
          json.loads(before)["data"] == {"command": "report", "bytes": len(report.stdout)} and
          stat.S_IMODE(path.stat().st_mode) & 0o077 == 0, "report counts UTF-8 bytes in a private log")
    status(name, "ready", 0, len(before), 1)
    check(path.read_bytes() == before, "requesting status leaves the snapshot byte-for-byte intact")
    row = '{"event":"测试","seq":1,"data":{"tag":"private"}}\r\n'.encode()
    path.write_bytes(before + row)
    exported = drive(work, name, "--ai-native", "events")
    after = path.read_bytes()
    check(exported.returncode == 0 and exported.stdout == before + row and
          after.startswith(exported.stdout) and
          json.loads(after[len(exported.stdout):])["data"] ==
          {"command": "events", "bytes": len(exported.stdout)},
          "events writes the original UTF-8 and CRLF bytes before appending its audit event")

    for cmd in ("events", "report", "status"):
        reader, writer = os.pipe()
        os.close(reader)
        try:
            ran = drive(work, name, "--ai-native", cmd, stdout=writer)
        finally:
            os.close(writer)
        check(ran.returncode == 1 and path.read_bytes() == after,
              "a broken stdout pipe is an output failure: " + cmd)

    def rejected(fixture, reason):
        result = drive(work, fixture, "--ai-native", "events")
        check(result.returncode == 1 and not result.stdout and reason.encode() in result.stderr,
              "events fails closed for " + fixture)
        status(fixture, reason, 1)

    for fixture, body in (("torn", b'{"event":'), ("bad-json", b'{bad}\n'),
                          ("bad-utf8", b'{"event":"\xff"}\n'), ("array", b'[]\n')):
        target = directory / fixture
        target.write_bytes(row + body)
        rejected(fixture, "invalid")
        if fixture == "torn":
            check(drive(work, fixture, "--batch").returncode == 0, "attempt appends to an interrupted log")
        check(target.read_bytes() == row + body, "an invalid snapshot is preserved: " + fixture)
    limit = 16 * 1024 * 1024
    bounded = directory / "bounded"
    for remaining in (1, 0):
        seed = b" " * (limit - remaining - len(row)) + row
        bounded.write_bytes(seed)
        result = drive(work, bounded.name, "--batch")
        check(result.returncode == 0 and bounded.read_bytes() == seed,
              "an append that would exceed the reader limit preserves the entire snapshot")
        status(bounded.name, "ready", 0, len(seed), 1)
    bounded.unlink()
    with (directory / "oversize").open("xb") as handle:
        handle.truncate(limit + 1)
    rejected("oversize", "too_large")

    target = directory / "untouched"
    target.write_bytes(row)
    (directory / "symlink").symlink_to(target)
    (directory / "via-link").symlink_to(directory, target_is_directory=True)
    (directory / "folder").mkdir()
    os.mkfifo(directory / "fifo", 0o600)
    for fixture in ("symlink", "via-link/untouched", "folder", "fifo", "hardlink"):
        if fixture == "hardlink":
            os.link(target, directory / fixture)
        rejected(fixture, "unavailable")
        check(drive(work, fixture, "--batch").returncode == 0 and target.read_bytes() == row,
              "the writer refuses unsafe destinations: " + fixture)
    with path.open("rb") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        rejected(name, "unavailable")
    check(path.read_bytes() == after, "an occupied log does not get an audit event")

    shared = directory / "shared.jsonl"
    shared.write_bytes(row)
    with ThreadPoolExecutor(max_workers=2) as pool:
        results = list(pool.map(lambda _: drive(work, shared.name, "--batch"), range(2)))
    content = shared.read_bytes()
    lines = content[len(row):].splitlines()
    batches = {}
    for line in lines:
        event = json.loads(line)
        batches.setdefault(event["pid"], []).append((event["seq"], event["data"]["ordinal"]))
    check(all(r.returncode == 0 for r in results) and content.startswith(row) and
          content.endswith(b"\n") and len(lines) == 48 and len(batches) == 2 and
          all(values == [(n + 1, n) for n in range(24)] for values in batches.values()),
          "two processes preserve the seed and append distinct ordered records without overlap")


def once(text, needle, replacement=""):
    if text.count(needle) != 1:
        return None
    return text.replace(needle, replacement)


def mutation_case(cc, sdk, old, new, expected):
    """Only the named runtime failure counts, not a failure to build or run."""
    with scratch() as work:
        source = read(EMITTER_SOURCE)
        text = once(source, old, new)
        if text is None or text == source:
            return False, "mutation must change exactly one anchor"
        code, log = compile_and_run(work, text, cc, sdk)
        if code is None:
            return False, log[:160]
        caught = (code == 1 and "RUN FAILED" in log and
                  ("FAIL " + expected) in log.splitlines() and "RUN PASSED" not in log)
        return caught, "exit %s; missing expected assertion: %s" % (code, expected)


def report_result():
    if failures:
        print("\n%d ai-native-event-stream failure(s)" % len(failures))
        return 1
    print("\n0 ai-native-event-stream failures")
    return 0


def main():
    pair = apple_toolchain.clang_and_sdk_or_none()
    if pair is None:
        check(False, "no usable clang/SDK on this host for the emitter harness")
        return report_result()
    cc, sdk = pair

    delegate = read(APP_DELEGATE)
    renderer = read("Limelight/Stream/VideoDecoderRenderer.m")
    wiring = [
        ('#import "AIEventEmitter.h"' in renderer and
         renderer.count("MLEmitClosedVideoStall(completedStats);") == 1 and
         re.search(r"if \(currentWindow\) self->_completedVideoStats = completedStats;\s*"
                   r"os_unfair_lock_unlock\(&self->_statsLock\);\s*"
                   r"if \(!currentWindow\) \{[^}]*break;\s*\}\s*"
                   r"MLEmitClosedVideoStall\(completedStats\);", renderer),
         "the stall event follows unlock and stale-stream rejection, not the timer"),
        (re.search(r"- \(void\)applicationWillFinishLaunching.*?"
                   r"MLRunAINativeCLIAndExitIfRequested\(\);.*?#ifdef DEBUG",
                   delegate, re.S) is not None,
         "the --ai-native hook runs before the DEBUG block, so release builds reach it"),
        ('--ai-native' in delegate and '@"events"' in delegate,
         "the headless CLI answers both report and events"),
        (read(PBX).count(PBX_ENTRY) == 1,
         "the emitter is registered in the project file"),
        ('#import "AIEventEmitter.h"' in read(HID) and '@"key_mapping"' in read(HID),
         "the key-mapping choice is emitted at the mapping site"),
        ('@"stream_started"' in read(STREAM) and '@"stream_stopped"' in read(STREAM),
         "stream start and stop are each emitted"),
        ('@"edge_controls_opened"' in read(MOUSE) and
         read(MOUSE).count('@"mouse_capture"') == 2,
         "edge-open and both mouse-capture outcomes are emitted"),
        ('@"edge_controls_closed"' in read(MENU),
         "edge close is emitted"),
        ('@"diagnostics_report"' in read(LIVE) and '#import "AIEventEmitter.h"' in read(LIVE),
         "the report-generation path is emitted"),
    ]
    for ok, message in wiring:
        check(ok, message)

    check('@"bytes": @([report lengthOfBytesUsingEncoding:NSUTF8StringEncoding])' in read(LIVE),
          "the pasteboard event counts UTF-8 bytes, not UTF-16 code units")
    with scratch() as work:
        code, log = compile_and_run(work, read(EMITTER_SOURCE), cc, sdk)
        if code is None:
            check(False, "the shipping emitter does not compile: " + log)
            return report_result()
        passed = re.fullmatch(r"RUN PASSED \(([0-9]+) checks\)", log)
        check(code == 0 and passed, "the shipping emitter passes every driver case"
              if code == 0 and passed else "the shipping emitter failed: " + log[-400:])
        if code != 0 or not passed:
            return report_result()
        checks = int(passed.group(1))
        check(checks >= MIN_DRIVER_CHECKS, "driver checks executed: %d" % checks)
        io_contract(work)

    mutations = [
        ("the line break is dropped", '[lineData appendBytes:(const uint8_t *)"\\n" length:1];',
         "", "the file ends with a newline"),
        ("the path is hardcoded", 'const char *override = getenv("ML_AI_EVENTS_PATH");',
         'const char *override = NULL;', "the writer resolves the private fixture path before any I/O"),
        ("the data payload is dropped", 'line[@"data"] = data;', "", "the data payload arrives intact"),
        ("the sequence resets on every event", "sequence += 1;", "sequence = 1;",
         "line 2 continues the sequence at 2"),
        ("the event field is renamed", 'line[@"event"] = event;', 'line[@"kind"] = event;',
         "line 1 is the event stream_started"),
        ("the pid field is dropped", 'line[@"pid"] = @(getpid());', "",
         "the pid belongs to the emitting process"),
        ("the timestamp format loses milliseconds", "yyyy-MM-dd'T'HH:mm:ss.SSS'Z'",
         "yyyy-MM-dd'T'HH:mm:ss'Z'", "the timestamp parses as ISO-8601 UTC with milliseconds"),
        ("a new descriptor overwrites the prefix", "O_RDWR | O_APPEND | O_CREAT", "O_RDWR | O_CREAT",
         "one line per event, no torn or merged line"),
    ]
    with ThreadPoolExecutor(max_workers=_worker_count(len(mutations))) as pool:
        futures = [pool.submit(mutation_case, cc, sdk, old, new, expected)
                   for _, old, new, expected in mutations]
        for (label, *_), future in zip(mutations, futures):
            caught, detail = future.result()
            check(caught, "mutation caught: %s" % label if caught else
                  "mutation missed: %s (%s)" % (label, detail))

    # A project membership mutation has no binary to run.
    pbx = read(PBX)
    deleted = once(pbx, "\t\t\t\t" + PBX_ENTRY + "\n")
    check(deleted is not None and deleted.count(PBX_ENTRY) == 0,
          "mutation caught: the project-file entry is deleted")

    return report_result()


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (OSError, subprocess.TimeoutExpired, KeyError, ValueError, TypeError) as error:
        check(False, "event probe did not complete: " + type(error).__name__)
        sys.exit(report_result())
