#!/usr/bin/env python3
"""Prove the window that closes is the window the app reports.

A receive window is a full second of frames. When it closes the receive thread
counts how many windows in a row had no decode, or had a decode but no source
submit, and stamps when the streak began. That tally is the difference between
"a stream that is actually stuck" and "a timer that happened to look away for a
moment", so it is the number the stall warning is built on.

Until now none of that was played. The math lived in three inline functions in
the renderer header and was only exercised by whatever a real stream happened to
do, which is exactly how a reset can be mistaken for a stall: the live counters
are zeroed when the window rolls over, a timer that misses a tick or visits one
twice reads a window that is no longer there, and nothing anywhere said whether
the closed window it did read was still fresh or was the same one it had already
warned about.

So the three functions are compiled here out of the shipping header and played
against hand-built windows, and the text that runs is the product's own: a
complete window must rate at its per-second count and start no streak; a window
with no decode must start a streak at one and, when the previous window closed
exactly at this start, continue it instead of restarting it; a decoded-but-never
rendered window must be the source-submit streak, not the decode one; a short
window must count for nothing because it is not a full second; and a recovered
window must clear the streak even when it is adjacent to one. Freshness must
turn on at a closed full window and off at fifteen hundred milliseconds plus one.
The warn decision must report a threshold crossing once and then only on a real
jump, never again for a window it has already seen.

Reading the number is the other half, so the wiring is checked as well: the
receive thread has to feed the previously closed window forward when it closes
the next one without recursively acquiring the stats lock. The poller must take
that lock to copy the snapshot, the diagnostics have to read it rather than the live
counters, and they have to gate it on freshness and on a watermark that advances
only past a newer window so a repeated tick reports nothing twice.
"""
import os, re, subprocess, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import apple_toolchain

ROOT = sys.argv[1] if len(sys.argv) > 1 else "."
RENDERER = "Limelight/Stream/VideoDecoderRenderer.m"
STATS_HEADER = "Limelight/Stream/VideoDecoderRenderer.h"
DIAGNOSTICS = "Limelight/macOS/ViewControllers/StreamViewController+Diagnostics.m"
INTERNAL = "Limelight/macOS/ViewControllers/StreamViewController_Internal.h"
FINISH = "MLFinishVideoWindow"
FRESH = "MLVideoWindowIsFresh"
WARN = "MLVideoWindowShouldWarn"

failures = []


def check(ok, message):
    print("%-4s %s" % ("ok" if ok else "FAIL", message))
    if not ok:
        failures.append(message)


def read(rel):
    return open(os.path.join(ROOT, rel), encoding="utf-8").read()


def brace_span(text, start):
    """The text from start through the brace that closes the first brace after it."""
    brace = text.index("{", start)
    depth, index = 0, brace
    while index < len(text):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    raise AssertionError("unbalanced braces after " + text[start:start + 60])


def stats_struct(text):
    """The shipping VideoStats definition, the typedef keyword and name included."""
    span = brace_span(text, text.index("typedef struct {"))
    return span + " VideoStats;"


def inline_function(text, name):
    """The shipping text of a static inline function, signature included."""
    match = re.search("^static inline [^(]*" + name, text, re.M)
    assert match, "no inline definition of " + name
    return brace_span(text, match.start())


def compiled(source, work, name, cc, sdk):
    path = os.path.join(work, name + ".m")
    open(path, "w", encoding="utf-8").write(source)
    command = [cc, "-x", "objective-c", "-isysroot", sdk, "-Wall", "-Werror",
               "-framework", "Foundation", path, "-o", os.path.join(work, name)]
    built = subprocess.run(command, capture_output=True, text=True)
    if built.returncode != 0:
        return None, (built.stdout + built.stderr).strip()[-1600:]
    try:
        ran = subprocess.run([os.path.join(work, name)], capture_output=True, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        return None, "window probe did not finish in 10 seconds"
    if ran.returncode:
        return None, "probe exited %d: %s" % (ran.returncode, (ran.stdout + ran.stderr).strip()[-1200:])
    return ran.stdout, (ran.stdout + ran.stderr).strip()[-1600:]


def reading(stdout):
    """{scenario: (values...)} plus the scenario count the run reported."""
    rows, checked = {}, None
    for line in stdout.splitlines():
        fields = line.split()
        if fields[:1] == ["checked"]:
            checked = int(fields[1])
        elif fields[:1] == ["scenario"]:
            rows[fields[1]] = tuple(int(v) for v in fields[2:])
    return rows, checked


DRIVER = r"""
#import <Foundation/Foundation.h>
#include <stdint.h>
#include <stdbool.h>

@@STRUCT@@

@@FINISH@@

@@FRESH@@

@@WARN@@

static VideoStats mk(uint64_t start, uint64_t end,
                     uint32_t total, uint32_t received, uint32_t decoded,
                     uint32_t rendered, uint32_t interp, uint64_t bytes) {
    VideoStats s = (VideoStats){0};
    s.measurementStartTimestamp = start;
    s.lastUpdatedTimestamp = end;
    s.totalFrames = total;
    s.receivedFrames = received;
    s.decodedFrames = decoded;
    s.receivedBytes = bytes;
    s.renderedFrames = rendered;
    s.interpolatedFrames = interp;
    return s;
}

// Run the renderer's close expression while locked, and its getter only after
// unlocking. Passing 'previous' directly to the math missed recursive reads.
#import <os/lock.h>
@interface WindowProbe : NSObject {
@public
    os_unfair_lock _statsLock;
    VideoStats _completedVideoStats;
}
@property(nonatomic, readonly) VideoStats completedVideoStats;
@end

@implementation WindowProbe
@@GETTER@@
@end

static VideoStats close_(uint64_t start, uint64_t now,
                         uint32_t total, uint32_t received, uint32_t decoded,
                         uint32_t rendered, uint32_t interp, uint64_t bytes,
                         VideoStats previous) {
    WindowProbe *self = [WindowProbe new];
    self->_statsLock = OS_UNFAIR_LOCK_INIT;
    VideoStats completedStats = mk(start, now, total, received, decoded, rendered, interp, bytes);
    os_unfair_lock_lock(&self->_statsLock);
    self->_completedVideoStats = previous;
    @@CLOSE@@
    self->_completedVideoStats = completedStats;
    os_unfair_lock_unlock(&self->_statsLock);
    VideoStats result = self.completedVideoStats;
    [self release];
    return result;
}

// One finished window, printed as the two streak counts, the stall start, and the
// per-second rates times one hundred so a rate is an exact integer to assert on.
static void finish_row(const char *name, const VideoStats w) {
    printf("scenario %s %u %u %llu %d %d %d", name,
           (unsigned)w.noDecodeWindows, (unsigned)w.noSourceSubmitWindows,
           (unsigned long long)w.stallStartMs,
           (int)(w.totalFps * 100.0), (int)(w.renderedFps * 100.0),
           (int)(w.interpolatedFps * 100.0));
    puts("");
}

static void flag_row(const char *name, bool v) {
    printf("scenario %s %d", name, (int)v);
    puts("");
}

int main(void) {
    int checked = 0;
    VideoStats z = (VideoStats){0};

    // --- a closed window, and the streaks it may start or continue -----------
    // A full second of frames all the way through: rates are the per-second count,
    // no stall is open.
    finish_row("finish_full", close_(100000, 101000, 60, 60, 60, 60, 0, 0, z));
    checked++;
    // A full second with frames received but nothing decoded: the decode streak
    // begins, at one, and the stall is stamped at this window's start.
    finish_row("finish_nondecode_first", close_(100000, 101000, 60, 60, 0, 0, 0, 0, z));
    checked++;
    // The same window, but the previous one closed exactly at this start: the streak
    // continues instead of restarting, and the stall start is inherited, not reset.
    VideoStats prev2 = mk(99000, 100000, 60, 60, 0, 0, 0, 0);
    prev2.noDecodeWindows = 1;
    prev2.stallStartMs = 99000;
    finish_row("finish_nondecode_adjacent", close_(100000, 101000, 60, 60, 0, 0, 0, 0, prev2));
    checked++;
    // Decoded but never rendered as a source frame (a pure interpolated present):
    // the source-submit streak is what this is, not the decode streak.
    finish_row("finish_nonsourcesubmit_interpolated",
               close_(100000, 101000, 60, 60, 60, 0, 60, 0, z));
    checked++;
    // Less than a full second: not a complete window, so nothing decoded counts for
    // no streak even though the rates still scale up from the short span.
    finish_row("finish_short", close_(100000, 100400, 30, 30, 0, 0, 0, 0, z));
    checked++;
    // Decode comes back: the streak, even though the previous window is adjacent,
    // clears to nothing.
    VideoStats prevRec = mk(99000, 100000, 60, 60, 0, 0, 0, 0);
    prevRec.noDecodeWindows = 2;
    prevRec.stallStartMs = 98000;
    finish_row("finish_recovered", close_(100000, 101000, 60, 60, 60, 60, 0, 0, prevRec));
    checked++;

    // --- freshness: the window the diagnostics is allowed to report on --------
    VideoStats closed = mk(100000, 101000, 0, 0, 0, 0, 0, 0);
    flag_row("fresh_edge_0", MLVideoWindowIsFresh(closed, 101000));
    checked++;
    flag_row("fresh_edge_1500", MLVideoWindowIsFresh(closed, 102500));
    checked++;
    flag_row("fresh_edge_1501", MLVideoWindowIsFresh(closed, 102501));
    checked++;
    flag_row("fresh_future", MLVideoWindowIsFresh(closed, 100999));
    checked++;
    VideoStats shortWin = mk(100000, 100400, 0, 0, 0, 0, 0, 0);
    flag_row("fresh_incomplete", MLVideoWindowIsFresh(shortWin, 100400));
    checked++;

    // --- the warn decision: a crossing is reported once, then only on a jump ---
    // lastEndMs is the watermark of the last window already reported.
    VideoStats warnWin = mk(100000, 101000, 0, 0, 0, 0, 0, 0);
    warnWin.stallStartMs = 99000;
    flag_row("warn_windows_lt_2", MLVideoWindowShouldWarn(warnWin, 100500, 1, 0));
    checked++;
    VideoStats staleWin = warnWin;
    staleWin.lastUpdatedTimestamp = 100400;
    flag_row("warn_stale", MLVideoWindowShouldWarn(staleWin, 100500, 4, 0));
    checked++;
    flag_row("warn_first_crossing_seen0", MLVideoWindowShouldWarn(warnWin, 100500, 4, 0));
    checked++;
    flag_row("warn_seen1", MLVideoWindowShouldWarn(warnWin, 100500, 4, 1));
    checked++;
    flag_row("warn_seen2_same_quartile", MLVideoWindowShouldWarn(warnWin, 100500, 4, 2));
    checked++;
    flag_row("warn_seen2_no_jump", MLVideoWindowShouldWarn(warnWin, 100500, 4, 4));
    checked++;
    flag_row("warn_jump_next_quartile", MLVideoWindowShouldWarn(warnWin, 100500, 8, 4));
    checked++;
    VideoStats recoveredWin = warnWin;
    recoveredWin.stallStartMs = 100800;
    flag_row("warn_recovered_restart", MLVideoWindowShouldWarn(recoveredWin, 100500, 4, 5));
    checked++;

    printf("checked %d", checked);
    puts("");
    return 0;
}
"""


def build(cc, sdk, work, name, driver, finish_fn, fresh_fn, warn_fn):
    source = (driver.replace("@@FINISH@@", finish_fn)
                    .replace("@@FRESH@@", fresh_fn)
                    .replace("@@WARN@@", warn_fn))
    return compiled(source, work, name, cc, sdk)


def locked_close_statement(renderer):
    # Reject getter dispatch before running the probe: a recursive unfair lock
    # can terminate the process, which is not a useful negative test in CI.
    window = brace_span(renderer, renderer.index(
        "if (now - self->_activeWndVideoStats.measurementStartTimestamp >= 1000)"))
    calls = re.findall(r"^\s*(MLFinishVideoWindow\([^;]*\);)", window, re.M)
    if calls != ["MLFinishVideoWindow(&completedStats, now, self->_completedVideoStats);"]:
        return None
    if re.search(r"\bself\s*\.\s*completedVideoStats\b|\[\s*self\s+completedVideoStats\s*\]", renderer):
        return None
    return calls[0]


def main():
    renderer = read(RENDERER)
    header = read(STATS_HEADER)
    diag = read(DIAGNOSTICS)
    internal = read(INTERNAL)

    struct = stats_struct(header)
    finish_fn = inline_function(header, FINISH)
    fresh_fn = inline_function(header, FRESH)
    warn_fn = inline_function(header, WARN)

    print("-- a closed window is the window that gets reported --")

    # --- the struct carries the answer ---------------------------------------
    check("uint32_t noDecodeWindows;" in header
          and "uint32_t noSourceSubmitWindows;" in header
          and "uint64_t stallStartMs;" in header,
          "the stats struct carries the two stall-streak counters and the stall start")

    # --- the close, the freshness gate and the warn decision are named --------
    check("static inline void MLFinishVideoWindow(" in header,
          "closing a window is one named inline function, not inline guesswork")
    check("static inline bool MLVideoWindowIsFresh(" in header,
          "freshness is one named inline function")
    check("static inline bool MLVideoWindowShouldWarn(" in header,
          "the warn decision is one named inline function")

    # --- the receive thread feeds the previous closed window forward ----------
    close = locked_close_statement(renderer)
    check(close is not None,
          "rollover reads the previous window directly, never via the locking getter")
    if close is None:
        return finish()
    recursive = renderer.replace(close, close.replace("self->_completedVideoStats",
                                                     "self.completedVideoStats"), 1)
    check(recursive != renderer and locked_close_statement(recursive) is None,
          "routing the close through the getter is rejected before it can re-lock")
    check(re.search(r"os_unfair_lock_lock\(&self->_statsLock\);\s*"
                    r"BOOL currentWindow = streamGeneration == self->_streamGeneration;\s*"
                    r"if \(currentWindow\) self->_completedVideoStats = completedStats;\s*"
                    r"os_unfair_lock_unlock\(&self->_statsLock\);", renderer),
          "the closed window is published under the lock only for its own stream")
    check("memset(&self->_activeWndVideoStats, 0, sizeof(VideoStats));" in renderer,
          "the live window is fully zeroed on close, so a reset cannot carry a stale streak")
    getter = brace_span(renderer, renderer.index("- (VideoStats)completedVideoStats"))
    check("@property(nonatomic, readonly) VideoStats completedVideoStats;" in header
          and re.search(r"os_unfair_lock_lock\(&_statsLock\);\s*"
                        r"VideoStats stats = _completedVideoStats;\s*"
                        r"os_unfair_lock_unlock\(&_statsLock\);\s*return stats;", getter),
          "the poller copies the whole snapshot between lock and unlock")
    driver = (DRIVER.replace("@@STRUCT@@", struct)
                    .replace("@@GETTER@@", getter)
                    .replace("@@CLOSE@@", close))

    # --- the diagnostics report the snapshot, gated and deduped ---------------
    check("VideoStats closed = renderer.completedVideoStats;" in diag,
          "the stall report reads the last closed window, not the live counters")
    check("BOOL freshWindow = MLVideoWindowIsFresh(closed, nowStatsMs);" in diag,
          "a window is reported only while it is still fresh")
    check("uint64_t lastEndMs = self.streamHealthLastClosedWindowMs;" in diag,
          "the warn decision is fed a watermark of the last window end already reported")
    check("MLVideoWindowShouldWarn(closed, lastEndMs, closed.noDecodeWindows" in diag
          and "MLVideoWindowShouldWarn(closed, lastEndMs, closed.noSourceSubmitWindows" in diag,
          "both stall kinds are asked the warn decision with the shared watermark")
    check("if (freshWindow && closed.lastUpdatedTimestamp > lastEndMs) {" in diag
          and "self.streamHealthLastClosedWindowMs = closed.lastUpdatedTimestamp;" in diag,
          "the watermark advances only past a newer closed window, so a repeat tick reports nothing")
    check("self.streamHealthNoDecodeStreak = freshWindow ? closed.noDecodeWindows : 0;" in diag,
          "the seen count is the streak persisted across ticks, so a missed window still re-reports")
    check("@property (nonatomic) uint64_t streamHealthLastClosedWindowMs;" in internal,
          "the watermark has a home on the view controller")

    # --- play the shipping window math ----------------------------------------
    cc, sdk = apple_toolchain.clang_and_sdk("video window completion")
    with tempfile.TemporaryDirectory() as work:
        rows, log = build(cc, sdk, work, "window", driver, finish_fn, fresh_fn, warn_fn)
        check(rows is not None,
              "the shipping window functions compile" if rows is not None
              else "the shipping window functions must compile:%s" % log)
    if rows is None:
        return finish()

    seen, checked = reading(rows)
    check(checked == 19 and len(seen) == 19,
          "%d windows of the shipping text across %d scenarios" % (checked or -1, len(seen)))

    # A complete, fully-processed window: rates are the per-second count, no streak.
    check(seen.get("finish_full") == (0, 0, 0, 6000, 6000, 0),
          "a full second of 60 frames closes at 60 fps with no stall streak (%s)"
          % (seen.get("finish_full"),))
    # No decode in a complete window: the decode streak starts at one, stamped at start.
    check(seen.get("finish_nondecode_first") == (1, 0, 100000, 6000, 0, 0),
          "a received-but-undecoded window opens the decode streak at one, stamped at its start (%s)"
          % (seen.get("finish_nondecode_first"),))
    # Adjacent to a prior undecoded window: the streak continues, the start is inherited.
    check(seen.get("finish_nondecode_adjacent") == (2, 0, 99000, 6000, 0, 0),
          "a back-to-back undecoded window continues the streak to two and keeps the earlier stall start (%s)"
          % (seen.get("finish_nondecode_adjacent"),))
    # Decoded but never rendered as source (pure interpolated present): the other streak.
    check(seen.get("finish_nonsourcesubmit_interpolated") == (0, 1, 100000, 6000, 0, 6000),
          "a decoded window with no source render opens the source-submit streak, not the decode one (%s)"
          % (seen.get("finish_nonsourcesubmit_interpolated"),))
    # Short window: not complete, so no streak even with nothing decoded.
    check(seen.get("finish_short") == (0, 0, 0, 7500, 0, 0),
          "a sub-second window is not complete and opens no streak, though its rate scales up (%s)"
          % (seen.get("finish_short"),))
    # Decode recovers: the streak clears even when the prior window was adjacent.
    check(seen.get("finish_recovered") == (0, 0, 0, 6000, 6000, 0),
          "a window that decodes again clears the streak even when it is adjacent (%s)"
          % (seen.get("finish_recovered"),))

    # Freshness is a closed band, inclusive at fifteen hundred, off at the instant past.
    check(seen.get("fresh_edge_0") == (1,),
          "a closed full window read at its own end is fresh")
    check(seen.get("fresh_edge_1500") == (1,),
          "a closed full window read at fifteen hundred milliseconds old is still fresh")
    check(seen.get("fresh_edge_1501") == (0,),
          "the same window one millisecond older is no longer fresh, so a reset cannot be reported as live")
    check(seen.get("fresh_future") == (0,),
          "a clock that is ahead of the window it reads is not fresh")
    check(seen.get("fresh_incomplete") == (0,),
          "a window that did not fill a second is not fresh even read at its own end")

    # The warn decision reports a crossing once, then only on a jump to a new quartile.
    check(seen.get("warn_windows_lt_2") == (0,),
          "a single window is never enough to warn")
    check(seen.get("warn_stale") == (0,),
          "a window the watermark has already seen is not reported again")
    check(seen.get("warn_first_crossing_seen0") == (1,),
          "the first time the threshold is crossed the warning fires")
    check(seen.get("warn_seen1") == (1,),
          "the crossing is still inside the first report band and stays reported")
    check(seen.get("warn_seen2_same_quartile") == (1,),
          "jumping to a quartile ahead of what was seen re-arms the report")
    check(seen.get("warn_seen2_no_jump") == (0,),
          "no jump past the seen quartile re-reports nothing")
    check(seen.get("warn_jump_next_quartile") == (1,),
          "a larger window that moves to the next quartile re-reports")
    check(seen.get("warn_recovered_restart") == (1,),
          "a recovered streak that restarts warns immediately, even after a large seen count")

    # --- the assertions have to be the thing that fails -----------------------
    tight = fresh_fn.replace("nowMs - endMs <= 1500", "nowMs - endMs < 1500", 1)
    check(tight != fresh_fn, "the mutation that tightens the fresh band has to be a real edit")
    with tempfile.TemporaryDirectory() as work:
        mut, log = build(cc, sdk, work, "mut_fresh", driver, finish_fn, tight, warn_fn)
        check(mut is not None,
              "the mutation that tightens the fresh band compiles" if mut is not None
              else "the mutation that tightens the fresh band must compile:%s" % log)
        if mut is not None:
            mut_rows, _ = reading(mut)
            check(mut_rows.get("fresh_edge_1500") == (0,)
                  and mut_rows.get("fresh_edge_1500") != (1,),
                  "the freshness assertion fails when the band drops its inclusive edge (%s)"
                  % (mut_rows.get("fresh_edge_1500"),))

    loose = warn_fn.replace("windows / 4 > seen / 4", "windows / 4 >= seen / 4", 1)
    check(loose != warn_fn, "the mutation that re-reports without a jump has to be a real edit")
    with tempfile.TemporaryDirectory() as work:
        mut, log = build(cc, sdk, work, "mut_warn", driver, finish_fn, fresh_fn, loose)
        check(mut is not None,
              "the mutation that re-reports without a jump compiles" if mut is not None
              else "the mutation that re-reports without a jump must compile:%s" % log)
        if mut is not None:
            mut_rows, _ = reading(mut)
            check(mut_rows.get("warn_seen2_no_jump") == (1,)
                  and mut_rows.get("warn_seen2_no_jump") != (0,),
                  "the warn assertion fails when a window without a new quartile re-reports (%s)"
                  % (mut_rows.get("warn_seen2_no_jump"),))

    return finish()


def finish():
    print("%d video-window-completion failures" % len(failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
