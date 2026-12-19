#!/usr/bin/env python3
"""Prove that the keyboard-constraint assertions fail when the code regresses.

An assertion that only looks for words passes on code that no longer behaves,
so every guard we rely on has to be broken on purpose at least once and shown
to be caught. Each mutation below is a realistic regression: the words stay in
place while the behaviour is gone.

Usage: assertion-battery.py [--keep-broken <name>]
Exit 0 only when every mutation is caught by constraints-audit.py.
"""
import atexit
import os
import re
import signal
import subprocess
import sys
import time

import importlib
battery_scope = importlib.import_module("battery-self-proof-scope")
from apple_toolchain import NO_TOOLCHAIN_MESSAGE, PROBE_BUILD_FAILED_MESSAGE

root = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

# How many self-proofs the aggregate excused across this whole run. The battery is
# the only thing that sets the marker, so this number is the trim's own evidence: a
# run that reported zero either had nothing out of scope or the mechanism never
# fired, and those two used to be indistinguishable from the job log.
SELF_PROOFS_EXCUSED = 0

# The run's own cost, kept at module scope so the restore path can read it. The
# restore path is not a convenience: a cancelled or timed-out job re-raises its own
# signal with the default disposition, so the process dies there and neither the
# summary nor `atexit` ever runs. A total printed after the loop is therefore a
# total a long run cannot reach -- which is exactly the run whose number is wanted.
RUN_STARTED = None
AGGREGATE_SECONDS = []
LIGHT_SECONDS = []
UNAPPLIED_NAMES = []
COST_REPORTED = False


def report_cost():
    """Say what this run cost, once, from whichever path happens to end it.

    Idempotent because three paths can reach it -- the orderly summary, the signal
    handler's restore, and `atexit` -- and two totals for one run would be a worse
    report than none. Says whether the run finished rather than implying it from a
    count, since a mutation whose anchor has gone stops timing itself and would
    otherwise read as a run that stopped early.
    """
    global COST_REPORTED
    if COST_REPORTED:
        return
    COST_REPORTED = True
    done = len(AGGREGATE_SECONDS) + len(LIGHT_SECONDS)
    settled = done + len(UNAPPLIED_NAMES)
    total = (time.monotonic() - RUN_STARTED) if RUN_STARTED is not None else 0.0

    def mean(values):
        return sum(values) / len(values) if values else 0.0

    outcome = ("the run got through all of them" if settled >= len(MUTATIONS) else
               "the run ended with %d cases unjudged" % (len(MUTATIONS) - settled))
    report = ("COST    %.1fs total | %d aggregate cases mean %.1fs | %d light cases mean %.1fs\n"
              "COST    %d of %d cases reached a verdict (%s)\n"
              "COST    self-proofs excused: %d\n"
              % (total, len(AGGREGATE_SECONDS), mean(AGGREGATE_SECONDS),
                 len(LIGHT_SECONDS), mean(LIGHT_SECONDS), done, len(MUTATIONS),
                 outcome, SELF_PROOFS_EXCUSED))
    os.write(1, report.encode("ascii"))


HID = os.path.join(root, "Limelight", "Input", "HIDSupport.m")
HID_INTERNAL = os.path.join(root, "Limelight", "Input", "HIDSupport_Internal.h")
POINTER_FILE = os.path.join(root, "Limelight", "Input", "HIDSupport+Pointer.m")
CONTROLLER_FILE = os.path.join(root, "Limelight", "Input", "ControllerSupport.m")
STREAM_SVC = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                          "StreamViewController.m")
CAPTURE = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                       "StreamViewController+MouseCapture.m")
MENU = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                    "StreamViewController+MenuUI.m")
DIAGNOSTICS = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                           "StreamViewController+Diagnostics.m")
APPDELEGATE = os.path.join(root, "Limelight", "macOS", "AppDelegateForAppKit.m")
SHORTCUTS = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                         "SettingsShortcuts.swift")
DERIVED = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                       "SettingsModel+DerivedValues.swift")
L10N = os.path.join(root, "scripts", "l10n-audit.py")
ANALYZER = os.path.join(root, "scripts", "analyzer-audit.py")
COLLECTION_VIEW = os.path.join(root, "Limelight", "macOS", "Views", "CollectionView.m")
APP_CELL = os.path.join(root, "Limelight", "macOS", "ViewControllers", "AppCell.m")
PREPARER = os.path.join(root, "scripts", "prepare-release.py")
BUILD_SH = os.path.join(root, "Limelight", "build-number.sh")
WORKFLOW = os.path.join(root, ".github", "workflows", "build.yml")
TRUTH_CI = os.path.join(root, ".gitlab-ci.yml")
PACKAGER = os.path.join(root, "scripts", "package-dmg.sh")
CHANGELOG = os.path.join(root, "CHANGELOG.md")
FETCHER = os.path.join(root, "scripts", "download-frameworks.sh")
AUDIT = os.path.join(root, "scripts", "constraints-audit.py")
CRED_SCAN = os.path.join(root, "scripts", "credential-scan-audit.py")
HELD_PAIR = os.path.join(root, "scripts",
                          "held-modifier-keyboard-pair-tests.py")
TOOLCHAIN = os.path.join(root, "scripts", "apple_toolchain.py")
EN_STRINGS = os.path.join(root, "Limelight", "macOS", "en.lproj", "Localizable.strings")
INTERNAL = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                        "StreamViewController_Internal.h")
WINDOW_MODES = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                             "StreamViewController+WindowModes.m")
VIDEO_RULES = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                      "SettingsModel+VideoPageRules.swift")
REPORT_BUILDER = os.path.join(root, "Limelight", "macOS", "Helpers",
                                "DiagnosticsReportBuilder+Live.m")
PBXPROJ = os.path.join(root, "Moonlight.xcodeproj", "project.pbxproj")
RENDER_PROBE = os.path.join(root, "scripts", "render-probe.py")
VIDEO_RENDERER = os.path.join(root, "Limelight", "Stream", "VideoDecoderRenderer.m")
NAVIGATION = os.path.join(root, "Limelight", "macOS", "Views", "NavigatableAlertView.m")
RENDER_PROBE = os.path.join(root, "scripts", "render-probe.py")


# A mutation is judged by the gate that is supposed to notice it. Both gates run an
# extra proof of their own when invoked normally, so the battery has to tell the
# gate it is asking not to ask back.
# The default gate is the aggregate without the battery, so a mutation owned by a
# behavioural harness has to name that harness: the aggregate's full pass is where
# harnesses run, and asking for it here would run the battery inside the battery.
AUDIT_GATE = (os.path.join(root, "scripts", "constraints-audit.py"), ["--no-battery"])
# The localization gate has no opt-out: its self-test is part of the gate.
L10N_GATE = (L10N, [])
ANALYZER_GATE = (ANALYZER, ["--self-test"])
# The synthetic-shortcut gate is its own harness: it compiles the state machine, so
# only it can see a packet sequence that strands the modifier tracker.
SHORTCUT_GATE = (os.path.join(root, "scripts", "keyboard-shortcut-modifier-tests.py"), [])
HELD_IDENTITY_GATE = (os.path.join(root, "scripts", "held-key-identity-tests.py"), [])
COLLISION_GATE = (os.path.join(root, "scripts", "modifier-only-release-collision-tests.py"), [])
SPACE_HELD_GATE = (os.path.join(root, "scripts", "space-transition-held-key-tests.py"), [])
NAVIGATION_GATE = (os.path.join(root, "scripts", "controller-key-navigation-tests.py"), [])
VIDEO_GATE = (os.path.join(root, "scripts", "video-enhancement-tests.py"), [])
ASPECT_GATE = (os.path.join(root, "scripts", "aspect-fit-presentation-tests.py"), [])
# The run loop timer measurement is its own harness: it compiles four repeating timers and
# asks AppKit which of them fired, so it is the only gate that can notice the probe having
# stopped asking the question it was written to ask.
TIMER_HARNESS = os.path.join(root, "scripts", "timer-registration-tests.py")
TIMER_GATE = (TIMER_HARNESS, [])
# The block observer measurement is a harness of the same kind: it compiles observers and a
# real window and asks AppKit how many times a callback ran, so it is the only gate that can
# notice the probe having stopped asking.
OBSERVER_HARNESS = os.path.join(root, "scripts", "notification-observer-tests.py")
OBSERVER_GATE = (OBSERVER_HARNESS, [])
# The battery edits itself when its own guard is what is being tested: the gate that reads
# the guard is the audit, and the file it reads is this one.
BATTERY_SELF = os.path.join(root, "scripts", "assertion-battery.py")
# The workflow audit reads the pipeline that runs every other gate, so a mutation of
# the pipeline itself is judged by it and by nothing else.
WF_GATE = (os.path.join(root, "scripts", "workflow-audit.py"), [])
# The credential scan judges planted shapes rather than the tree, so a rule that
# has stopped matching is visible to its own self test and nowhere else: the tree
# it scans is clean, and a clean tree is what a dead rule also reports.
CRED_GATE = (CRED_SCAN, ["--self-test"])
# The held-modifier pair harness replays hand shapes against the compiled
# state machine, so a modifier that is recorded wrongly is visible to it and
# to nothing else: the source still reads a flag AppKit really does set.
PAIR_GATE = (HELD_PAIR, [])
# Both SDK-shaped mutations are judged by the aggregate rather than by
# scripts/compile-audit.py itself: the audit runner has no Apple toolchain, a gate that
# has to skip answers "I cannot tell", and the battery would read that as a mutation
# that slipped through. compile-audit is still run for real -- by the aggregate and by
# the CI analyze job -- and it proves its own two directions with --self-test.
# The glass ratchet is a source rule, so a reverted panel is visible to it.
LIQUID_GATE = (os.path.join(root, "scripts", "liquid-glass-audit.py"), [])
# And this is the runtime half of the same rule: the container is compiled and run, so a
# behaviour inside it -- an answer that never reaches the glass -- is visible here and
# nowhere in a source scan.
OVERLAY_GATE = (os.path.join(root, "scripts", "liquid-glass-overlay-tests.py"), [])
# The release preparer's own self-test, reached through the gate that CI already
# runs: `--self-test` on release-gate.py executes the preparation fixtures too, so a
# preparer whose release procedure has gone wrong cannot leave the audit green.
PREP_GATE = (os.path.join(root, "scripts", "release-gate.py"), ["--self-test"])
# The notch consumer is judged by the harness that lifts it out of the header and
# runs it, since the behaviour lives in an inline function the app never calls on a
# testable path here.
NOTCH_GATE = (os.path.join(root, "scripts", "scroll-notch-consumption-tests.py"), [])
GAIN_GATE = (os.path.join(root, "scripts", "relative-pointer-gain-tests.py"), [])
# The notch count a packet answers with lives in the same header, and the
# harness that judges it compiles the function out and runs it, because no
# test path in the app reaches the quantized branch.
CLICK_GATE = (os.path.join(root, "scripts", "discrete-scroll-click-tests.py"), [])
# The stick-driven pointer is judged by the harness that runs the shared
# normaliser and the drain the shipping sequence uses, and that also reads the
# call site, because the defect was in how the frame was answered.
EMULATION_GATE = (os.path.join(root, "scripts",
                            "controller-mouse-emulation-tests.py"), [])
SHORTCUT_PROFILE = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                                 "SettingsShortcuts.swift")
MOUSE_CAPTURE = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                             "StreamViewController+MouseCapture.m")
GLASS_CONTAINER = os.path.join(root, "Limelight", "macOS", "Views",
                               "GlassOverlayContainer.m")
VIDEO_PANE = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                          "SettingsVideoPane.swift")
CAPTURE_SHEET = os.path.join(root, "Limelight", "macOS", "ViewControllers",
                            "SettingsSharedControls.swift")
SETTINGS_PAGE = os.path.join(root, "Limelight", "macOS", "ViewControllers", "LiquidGlass",
                             "SettingsOverlayPresenter.swift")
MDNS = os.path.join(root, "Limelight", "Network", "MDNSManager.h")
ASSET_MANAGER = os.path.join(root, "Limelight", "Network", "AppAssetManager.m")
MICROPHONE = os.path.join(root, "Limelight", "macOS", "Helpers", "MicrophoneManager.swift")

# What the release path refuses before it sends anything: a release whose press the app kept to
# itself, and every release once the host stopped taking input. The four records are spent ahead
# of this guard rather than inside it, which is a proof of its own (drop-release): a release the
# app keeps to itself still ends the press, and a record left behind here answers the next
# keyDown as a press still owned.
UP_GUARD = """    if (!self.shouldSendInputEvents || (savedCode == nil && pending == nil)) {
        Log(LOG_D, @"[inputdiag] keyboard-wire up-swallowed kVK=%hu", event.keyCode);
        // No matching forwarded press: no orphan UP reaches the host.
        return;
    }
"""
UP_GUARD_TEST = "    if (!self.shouldSendInputEvents || (savedCode == nil && pending == nil)) {\n"
UP_DISPATCH = """        Log(LOG_D, @"[inputdiag] keyboard-wire sent-up code=0x%hx mods=0x%hhx", (unsigned short)keyCode, modifiers);
        LiSendKeyboardEvent2Ctx(inputCtx, keyCode, KEY_ACTION_UP, modifiers, keyFlags);
    });
"""
UP_SPEND = """    [self.keyboardForwardedKeyDownKeyCodes removeObjectForKey:physical];
"""
DOWN_CLEAR = """    [self.keyboardSuppressedKeyDownKeyCodes removeObject:physical];
"""
# The same line clears the record in both -keyDown: and -keyUp:, and the clear that
# late-clear moves is keyDown's -- the one that follows the guard refusing a repeat with no
# press of its own. Naming that neighbour is what turns "found 2 times" into a claim that
# can actually go stale: the assertion says which clear it means, not just what it says.
DOWN_CLEAR_ONESHOT = "    }\n" + DOWN_CLEAR
DOWN_DISPATCH = """    HIDDispatchInput(self, inputLease, ^{
        Log(LOG_D, @"[inputdiag] keyboard-wire sent-down code=0x%hx mods=0x%hhx", (unsigned short)keyCode, modifiers);
        LiSendKeyboardEvent2Ctx(inputCtx, keyCode, KEY_ACTION_DOWN, modifiers, wireFlags);
    });
"""
# What the stick cursor asks before it moves the remote cursor, and the send it
# asks about. Handing the pointer back to the Mac clears this flag and leaves the
# timer running, so these two anchors are what a session depends on.
STICK_FORWARDING_GATE = """            if (!_shouldSendInputEvents) {
                continue;
            }
"""
STICK_SEND = "                if (truncX != 0 || truncY != 0) {\n"

# The mouse-mode click path and the uncapture that has to lift its buttons. A
# gamepad in mouse mode presses the host's mouse buttons with A and B, and the
# handler that does it outlives the pointer capture, so these two anchors are
# what a hand-back depends on.
MOUSE_MODE_A_EDGE = ("                    if (currentA != lastA && pointerForwarded) {\n"
                     "                        [self sendMouseButton:BUTTON_LEFT pressed:currentA forController:limeController];\n")
MOUSE_MODE_B_EDGE = ("                    if (currentB != lastB && pointerForwarded) {\n"
                     "                        [self sendMouseButton:BUTTON_RIGHT pressed:currentB forController:limeController];\n")
POINTER_GATE_DECL = "                    BOOL pointerForwarded = self->_shouldSendInputEvents;\n"
UNCAPTURE_MOUSE_RELEASE = ("    [self.controllerSupport releaseRemoteMouseButtonsForUncapture];\n")

# The two exits of the translation-rule helper that consume a key. AppKit asks
# the key-equivalent question on keyDown only, so a key consumed here still has
# its release delivered to -keyUp:, and only the record makes that pair.
TRANSLATION_SHORTCUT_DISPATCH = "[self.hidSupport sendSyntheticRemoteShortcut:rule.outputShortcut];"
TRANSLATION_RECORD_LINE = "            return [self consumeKeyDownEvent:event];\n"
TRANSLATION_ACTION_EXIT = (
    "    if ([self performKeyboardTranslationLocalAction:rule.localAction]) {\n"
    "        // The second exit of this method that consumes the key, and the debt is\n"
    "        // the same one: the client ran the action, so the release is the\n"
    "        // client's to swallow as well.\n"
    "        return [self consumeKeyDownEvent:event];\n"
    "    }\n"
    "    return NO;\n}\n")


DISPLAY_ORDER = "static let displayOrder: [Self] = [.automatic, .coreHID, .gameController]"
COREHID_STOP_LINE = 'summaryKey:@"Mouse Runtime Path CoreHID Stopped"'
DISPATCHER_CREDIT = (
    '    if ([sourceTag isEqualToString:@"mouseMoved"]) {\n'
    '        [self noteMotionSource:sourceTag\n'
    '                    summaryKey:@"Mouse Runtime Path AppKit Active"\n'
    '                     detailKey:@"Mouse Runtime Detail AppKit Active"];\n'
    '    }')
STOPPED_RUNTIME_ROW = '"Mouse Runtime Detail CoreHID Stopped Runtime" = '


def once(text, needle, where):
    if text.count(needle) != 1:
        raise SystemExit("anchor found %d times, expected 1: %s in %s"
                         % (text.count(needle), where, os.path.basename(needle[:40])))
    return text


def replace_nth(text, needle, repl, position, where):
    """Replace only the nth occurrence, for anchors that appear once per edge."""
    index, seen = -1, 0
    while True:
        index = text.find(needle, index + 1)
        if index == -1:
            raise SystemExit("anchor found %d times, expected >= %d: %s"
                             % (seen, position, where))
        seen += 1
        if seen == position:
            return text[:index] + repl + text[index + len(needle):]


HEADER_PIN = '\t\t\t\tSWIFT_OBJC_INTERFACE_HEADER_NAME = "Moonlight-Swift.h";\n'


PROBE_BINARY_READ = ('    binary = os.path.join(app, "Contents", "MacOS",\n'
                     '                                   '
                     'project_identity.bundle_executable(app))')


def spell_the_binary_name_again(text):
    return once(text, PROBE_BINARY_READ, "the probe's read of the bundle").replace(
        PROBE_BINARY_READ, '    binary = os.path.join(app, "Contents", "MacOS", "Moonlight")', 1)


def drift_the_pinned_header_name(text):
    assert text.count(HEADER_PIN) == 2, "expected the header pin in both configurations"
    return text.replace(HEADER_PIN,
                        '\t\t\t\tSWIFT_OBJC_INTERFACE_HEADER_NAME = '
                        '"MoonlightEnhanced-Swift.h";\n')


def drop_the_pinned_header_name(text):
    assert text.count(HEADER_PIN) == 2, "expected the header pin in both configurations"
    return text.replace(HEADER_PIN, "")


def offer_the_retired_strategy_again(text):
    return once(text, DISPLAY_ORDER, "the mouse strategy order").replace(
        DISPLAY_ORDER,
        "static let displayOrder: [Self] = [.automatic, .coreHID, .compatibility, "
        ".gameController]", 1)


def strand_an_unconfigured_host(text):
    anchor = ("      self = Self.defaultStrategy\n    }\n  }\n\n  init(selection: String) {")
    once(text, anchor, "the mouse strategy fallback")
    return text.replace("      self = Self.defaultStrategy\n    }\n  }\n\n  init(selection: String) {",
                        "      self = .compatibility\n    }\n  }\n\n  init(selection: String) {", 1)


def name_a_sender_that_was_never_seen(text):
    return once(text, COREHID_STOP_LINE, "the CoreHID stop line").replace(
        COREHID_STOP_LINE, 'summaryKey:@"Mouse Runtime Path AppKit Fallback"', 1)


def uncredit_the_sender_that_sent(text):
    return once(text, DISPATCHER_CREDIT, "the dispatcher's credit").replace(
        DISPATCHER_CREDIT, "    // (credit removed)", 1)


def credit_the_sender_on_the_way_in(text):
    anchor = ("        // No status line here: whether this delta reaches the host is decided inside the\n"
              "        // dispatcher, which credits itself once it does.\n")
    once(text, anchor, "the AppKit dispatch site")
    return text.replace(anchor, (
        '        [SettingsClass updateMouseInputRuntimeStatusFor:self.host.uuid\n'
        '                                            summaryKey:@"Mouse Runtime Path AppKit Active"\n'
        '                                             detailKey:@"Mouse Runtime Detail AppKit Active"];\n'), 1)


def promise_a_path_the_sender_never_took(text):
    start = once(text, STOPPED_RUNTIME_ROW, "the CoreHID stop detail").index(
        STOPPED_RUNTIME_ROW)
    end = text.index('";', start) + 2
    return text[:start] + (
        '"Mouse Runtime Detail AppKit Fallback Runtime" = "CoreHID failed at runtime, '
        'so Moonlight fell back to the AppKit compatibility path.";') + text[end:]


def neuter_if(text):
    once(text, UP_GUARD, "keyUp guard")
    return text.replace(UP_GUARD_TEST,
                        "    if (NO && (!self.shouldSendInputEvents ||"
                        " (savedCode == nil && pending == nil))) {\n", 1)


def no_return(text):
    once(text, UP_GUARD, "keyUp guard")
    return text.replace(UP_GUARD, UP_GUARD.replace("        return;\n", "", 1), 1)


def drop_release(text):
    once(text, UP_GUARD, "keyUp guard")
    once(text, UP_SPEND, "the release path's held-key spend")
    rest = text.replace(UP_SPEND, "", 1)
    return rest.replace(UP_GUARD, UP_GUARD + UP_SPEND, 1)


def late_guard(text):
    once(text, UP_GUARD, "keyUp guard")
    once(text, UP_DISPATCH, "keyUp dispatch")
    rest = text.replace(UP_GUARD, "", 1)
    return rest.replace(UP_DISPATCH, UP_DISPATCH + UP_GUARD, 1)


def commented_guard(text):
    once(text, UP_GUARD, "keyUp guard")
    return text.replace(UP_GUARD, "".join("//" + line + "\n" for line in
                                          UP_GUARD.rstrip("\n").split("\n")), 1)

def neuter_settings(text):
    return once(text, "if ([SettingsWindowObjCBridge isSettingsPresentedInWindow:self.view.window]) {",
                "settings guard").replace(
        "if ([SettingsWindowObjCBridge isSettingsPresentedInWindow:self.view.window]) {",
        "if (NO && [SettingsWindowObjCBridge isSettingsPresentedInWindow:self.view.window]) {", 1)


def late_clear(text):
    once(text, DOWN_CLEAR_ONESHOT, "keyDown clear")
    once(text, DOWN_DISPATCH, "keyDown dispatch")
    rest = text.replace(DOWN_CLEAR, "", 1)
    return rest.replace(DOWN_DISPATCH, DOWN_DISPATCH + DOWN_CLEAR, 1)


REC = """    self.keyboardForwardedKeyDownKeyCodes[physical] = @(pair);
"""

INIT = """        self.keyboardForwardedKeyDownKeyCodes = [NSMutableDictionary dictionary];
"""

# The record is keyed by the physical key code and spends by it. Keying it by the
# dispatched code is the shape that shipped, and it is invisible to a harness that
# drives non-colliding keys, because two Mac keys that share a Windows code share
# one record there: Return and Keypad Enter, Equals and Keypad Equals. The gate
# for this pair of edits is the identity harness, which reads the colliding pairs
# out of the table itself.
# The spend is the same line the release path spends it with, and the pair of edits is the
# defect that shipped: file the press by the code it sent and spend it by that code too, and
# two Mac keys that share one Windows code share one record.
SPEND = UP_SPEND
RECORD_BY_DISPATCHED_CODE = """    self.keyboardForwardedKeyDownKeyCodes[@(keyCode)] = @(keyCode);
"""
# The spend has to name the dispatched code with an expression that exists where it lands.
# -keyUp: declares its own `short keyCode` much later, from the saved wire code, so the
# obvious `@(keyCode)` here is an undeclared identifier: clang refuses the probe, the
# harness reports it cannot build, and the battery can only print UNPROVED -- a mutation
# that grades as "nothing was measured" forever. Recomputing the code the release would
# send is in scope, says the same thing, and was checked to make the identity harness fail
# on both colliding pairs while still agreeing on the non-colliding one.
SPEND_BY_DISPATCHED_CODE = """    [self.keyboardForwardedKeyDownKeyCodes removeObjectForKey:@((short)(0x8000 | [self translateKeyCodeWithEvent:event]))];
"""



def record_keyed_by_dispatched_code(text):
    once(text, REC, "held-key record")
    once(text, SPEND, "held-key spend")
    text = text.replace(REC, RECORD_BY_DISPATCHED_CODE, 1)
    return text.replace(SPEND, SPEND_BY_DISPATCHED_CODE, 1)


CLEAR = """    [self.keyboardForwardedKeyDownKeyCodes removeAllObjects];
"""
TEARDOWN = "    [self releaseAllHeldKeys];\n"
UNCAPTURE_CALL = """    [self.hidSupport releaseAllHeldKeys];
"""
UNCAPTURE_OFF = """    self.hidSupport.shouldSendInputEvents = NO;
"""


def no_record(text):
    once(text, REC, "held-key record")
    return text.replace(REC, "", 1)


def late_record(text):
    once(text, REC, "held-key record")
    once(text, DOWN_DISPATCH, "keyDown dispatch")
    rest = text.replace(REC, "", 1)
    return rest.replace(DOWN_DISPATCH, DOWN_DISPATCH + REC, 1)


def no_init(text):
    once(text, INIT, "held-key record init")
    return text.replace(INIT, "", 1)


def leak_records(text):
    once(text, CLEAR, "held-key release")
    return text.replace(CLEAR, "", 1)


def drop_teardown_release(text):
    once(text, TEARDOWN, "session teardown")
    return text.replace(TEARDOWN, "", 1)


def drop_uncapture_release(text):
    once(text, UNCAPTURE_CALL, "capture release")
    return text.replace(UNCAPTURE_CALL, "", 1)


def late_uncapture_release(text):
    once(text, UNCAPTURE_CALL, "capture release")
    once(text, UNCAPTURE_OFF, "input switch off")
    rest = text.replace(UNCAPTURE_OFF, "", 1)
    return rest.replace(UNCAPTURE_CALL, UNCAPTURE_CALL + UNCAPTURE_OFF, 1)



FLOOR = "    return modifierCount(relevantModifierFlags(shortcut.modifierFlags)) >= 1\n"
MENU_GATE = "    if (![StreamShortcutProfile shortcutCanMatchKeyboardEvent:shortcut]) {\n"
RULE_GATE = "        if (![StreamShortcutProfile shortcutCanMatchKeyboardEvent:trigger]) {\n"
MENU_EQUIV = "    guard StreamShortcutProfile.shortcutCanMatchKeyboardEvent(shortcut),\n"


def bare_predicate(text):
    once(text, FLOOR, "modifier floor")
    return text.replace(FLOOR, FLOOR.replace(">= 1", ">= 0"), 1)


def bare_menu_gate(text):
    once(text, MENU_GATE, "responder gate")
    return text.replace(MENU_GATE,
                        MENU_GATE.replace("if (![", "if (NO && !["), 1)


def bare_rule_gate(text):
    once(text, RULE_GATE, "translation matcher")
    return text.replace(RULE_GATE,
                        RULE_GATE.replace("if (![", "if (NO && !["), 1)


def bare_menu_equivalent(text):
    once(text, MENU_EQUIV, "menu key equivalent")
    return text.replace(MENU_EQUIV, "    guard true,\n", 1)



MFX_QUERY = "      return MTLFXSpatialScalerDescriptor.supportsDevice(device)\n"
FI_DECISION = "      return slots >= 1 ? .available : .unavailable\n"
SR_GUARD = "      guard !factors.isEmpty else { return .unavailable }\n"
FI_TOGGLE = """  var frameInterpolationIsCapable: Bool {
    videoCapabilityMatrix.items.first(where: { $0.id == \"enhancement.vtLowLatencyFI\" })?
      .availability == .available
  }"""


def unmeasured_mfx(text):
    once(text, MFX_QUERY, "MetalFX query")
    return text.replace(MFX_QUERY, "      return true\n", 1)


def unmeasured_interpolation(text):
    once(text, FI_DECISION, "interpolation decision")
    return text.replace(FI_DECISION, "      return .available\n", 1)


def unmeasured_scaler(text):
    once(text, SR_GUARD, "scaler guard")
    return text.replace(SR_GUARD, "      _ = factors\n", 1)


def constant_toggle(text):
    """Make the interpolation gate believe the GPU can always interpolate.

    The rule lives on the model now, because the page and the thing that checks the
    page have to be measured against one answer. Breaking it here breaks both.
    """
    once(text, FI_TOGGLE, "interpolation toggle gate")
    return text.replace(FI_TOGGLE, """  var frameInterpolationIsCapable: Bool {
    return true
  }""", 1)



# The wire code now carries a real-key flag in the high bit, so the unmapped test
# looks at the virtual-key half: zero there means the table has no entry.
UNMAPPED_GUARD = "    if ((keyCode & 0x7FFF) == 0) {\n"

SPACE_ROW = "    {kVK_Space, 0x20},\n"
ISO_ROW = "    {kVK_ISO_Section, 0xE2},\n"
JIS_ROW = "    {kVK_JIS_Yen, 0x7D},\n"
W_ROW = "    {kVK_ANSI_W, 'W'},\n"


def unmapped_press(text):
    return replace_nth(text, UNMAPPED_GUARD,
                       "        if (NO && (keyCode & 0x7FFF) == 0) {\n", 1, "keyDown zero guard")


def unmapped_release(text):
    once(text, UP_GUARD, "keyUp guard")
    return text.replace(UP_GUARD_TEST, "    if (!self.shouldSendInputEvents) {\n", 1)



def drop_space_row(text):
    once(text, SPACE_ROW, "space mapping")
    return text.replace(SPACE_ROW, "", 1)


def undocumented_mapping(text):
    once(text, ISO_ROW, "ISO section mapping")
    return text.replace(ISO_ROW, JIS_ROW + ISO_ROW, 1)


def duplicate_w_row(text):
    once(text, W_ROW, "W mapping")
    return text.replace(W_ROW, W_ROW + W_ROW, 1)



SCAN_HEALTH = "def scan_health(keys_found, tokens_present):\n"
# Built from single characters so no layer of quoting can eat a metacharacter:
# AT_TOLERANT is the backslash-paren-question-quote the audit compiles, and
# AT_BLIND is the same pattern with the at-sign branch removed.
AT_TOLERANT = chr(92) + "(?@?" + chr(34)
AT_BLIND = chr(92) + "(?" + chr(34)
IMPORTS = "import io, os, plistlib, re, sys\n"


def blind_scan_health(text):
    once(text, SCAN_HEALTH, "scan health rule")
    return text.replace(SCAN_HEALTH, SCAN_HEALTH + "    return None\n", 1)


def at_blind_scan(text):
    once(text, AT_TOLERANT, "at-quoted call pattern")
    return text.replace(AT_TOLERANT, AT_BLIND, 1)


def grep_scanned(text):
    once(text, IMPORTS, "localization imports")
    return text.replace(IMPORTS, "import io, os, plistlib, re, subprocess, sys\n", 1)



EVENT_RELEASE = "    CFRelease(cgEvent);\n"
PATH_ANNOTATION = " CF_RETURNS_RETAINED {"
HID_RELEASE = "        CFRelease(_hidManager);\n"
DISPLAY_RELEASE = "        CVDisplayLinkRelease(_displayLink);\n"
SWEEP_RULE = "def sweep_health(analyzed, source_count, scan_root=\".\"):\n"
ADDED_RULE = "if key not in baseline"
BUILD_VIA_SCRIPT = "else str(build_number())"
TEARDOWN_BEFORE_STOP = '    [self.hidSupport tearDownKeyboardStateForSessionEnd:"performCloseStreamWindow"];\n'
UNCAPTURE_BEFORE_ALERT = '    [self uncaptureMouseWithCode:@"MUC301" reason:@"perform-close"];\n'
ALERT_SESSION_OPENS = "    [alert beginSheetModalForWindow:self.view.window completionHandler:^(NSModalResponse returnCode) {\n"
KEYBOARD_STEP = "      run: python3 scripts/keyboard-concurrency-tests.py\n"
SHALLOW_GUARD = r'''if [ "${1:-}" = "--print" ] && \
   [ "$("$git" rev-parse --is-shallow-repository 2>/dev/null)" = "true" ]; then
    echo "error: $PWD is a shallow clone, so rev-list --count HEAD reports $bundleVersion instead of the real total; run: git fetch --unshallow" >&2
    exit 1
fi
'''


def leak_the_key_event(text):
    once(text, EVENT_RELEASE, "key event release")
    return text.replace(EVENT_RELEASE, "", 1)


def unowned_path_helper(text):
    once(text, PATH_ANNOTATION, "path ownership annotation")
    return text.replace(PATH_ANNOTATION, " {", 1)


def hid_manager_outlives(text):
    once(text, HID_RELEASE, "HID manager release")
    return text.replace(HID_RELEASE, "", 1)


def display_link_outlives(text):
    once(text, DISPLAY_RELEASE, "display link release")
    return text.replace(DISPLAY_RELEASE, "", 1)


# Two guards of the aggregate gate, quoted from the gate itself so that a rewrite
# of either one fails the battery loudly instead of quietly. Blinding a guard makes
# the rule hand back nothing, which is what each rule's planted counter-example is
# there to notice.
IOKIT_GUARD = '                   if not re.search(r"IOObjectRelease\\(\\s*%s\\s*\\)" % re.escape(name), body)})'
CF_GUARD = ('                   for type_name, name in rows\n'
            '                   if name not in released.get(class_name, set())})')
BLIND_GUARD = ('                   for type_name, name in rows\n'
               '                   if False})')


def blind_iookit_rule(text):
    """The IOKit rule, told to hand back nothing."""
    once(text, IOKIT_GUARD, "IOKit iterator guard")
    return text.replace(IOKIT_GUARD, BLIND_GUARD, 1)


def blind_cf_property_rule(text):
    """The CF property rule, told to hand back nothing."""
    once(text, CF_GUARD, "CF property guard")
    return text.replace(CF_GUARD, BLIND_GUARD, 1)

# The two lines that decide who pays for a reference an object stores in an ivar. Read out
# of the gate rather than retyped, so moving them lands here as a missing anchor.
IVAR_CREDIT = ('            kept = (name.startswith("_")\n'
               '                    and ivar_released_by_its_owner(text, position, name))\n')
IVAR_CREDIT_BY_FILE = ('            kept = (name.startswith("_")\n'
                       '                    and re.search(r"\\w*Release\\(\\s*%s\\s*\\)" % re.escape(name), text))\n')


def credit_stored_references_by_file(text):
    """Bill a stored reference to the file again, so a neighbour's teardown settles the debt."""
    once(text, IVAR_CREDIT, "the owner the ivar credit asks about")
    return text.replace(IVAR_CREDIT, IVAR_CREDIT_BY_FILE, 1)


# The three lines the repeating timer rules and their measurement are written against,
# read from the files rather than retyped, so a rewrite of any of them lands here as a
# missing anchor -- which is counted apart -- instead of a mutation that silently does
# nothing.
POLL_MODE = '        [[NSRunLoop mainRunLoop] addTimer:pointerPoll forMode:NSRunLoopCommonModes];\n'
POLL_ONE_MODE = '        [[NSRunLoop mainRunLoop] addTimer:pointerPoll forMode:NSDefaultRunLoopMode];\n'
POLL_STOP = '        [_mouseTimer invalidate];\n'
DRAIN_MODAL = '        Drain(NSModalPanelRunLoopMode, 300);\n'
DRAIN_AS_MODAL = '        Drain(NSDefaultRunLoopMode, 300);\n'
# The withdrawal that keeps a second -viewDidAppear from registering a second observer, the
# token the app delegate stopped throwing away, the hide that makes the window re-appear, and
# the two rule readers that decide whether either shape is a defect. All five strings are
# read out of the shipped files rather than retyped, and `once` below refuses one that has
# moved.
OBSERVER_WITHDRAWAL = ('    // one observer.\n'
                       '    [self removeStreamSettingsObservers];\n')
OBSERVER_STORED_TOKEN = ('self.localNetworkTriggerObserver = [[NSNotificationCenter')
OBSERVER_HIDE_WINDOW = '        [window orderOut:nil];\n'
BATTERY_GUARD_CALL = ('    refuse_a_dirty_checkout(sorted({entry[1] for entry in MUTATIONS}))'
                      '\n\n')
# Where HIDSupport hands its display link back, and the reader that decides which class a
# CoreFoundation property belongs to.
CF_LINK_DEALLOC_RELEASE = '        CVDisplayLinkRelease(_displayLink);\n'
CF_LINK_TEARDOWN_RELEASE = '        CVDisplayLinkRelease(self.displayLink);\n'
CLASS_SEGMENT_READER = ('CLASS_BLOCK = re.compile(r"^(?:@interface|@implementation)'
                        '\\s+([A-Za-z_]\\w*)", re.M)')
LIFECYCLE_READER = 'REPEATING_LIFECYCLE = re.compile(r"^[-+]\\s*\\(\\s*void\\s*\\)\\s*(viewDidAppear|viewWillAppear)\\b")'
TOKEN_READER_RETURN = '    return re.search(r"(?<![=!<>])=(?!=)|\\breturn\\b", before) is not None'


def poll_fires_in_one_mode_only(text):
    """Put the pointer poll back into the mode a modal session does not run in."""
    once(text, POLL_MODE, "the pointer poll's run loop modes")
    return text.replace(POLL_MODE, POLL_ONE_MODE, 1)


def poll_stopped_nowhere(text):
    """Take out the stop, leaving only a dealloc that cannot run to end the poll."""
    once(text, POLL_STOP, "the pointer poll's stop")
    return text.replace(POLL_STOP, '', 1)


def timer_modes_measured_blind(text):
    """Have the probe drain the default mode and call it the modal one."""
    once(text, DRAIN_MODAL, "the probe draining the modal mode")
    return text.replace(DRAIN_MODAL, DRAIN_AS_MODAL, 1)


def re_register_the_observer_each_pass(text):
    """Take out the withdrawal, leaving the comment that says the withdrawal is there."""
    once(text, OBSERVER_WITHDRAWAL, "the withdrawal before a block registration")
    return text.replace(OBSERVER_WITHDRAWAL, "    // one observer.\n", 1)


def discard_the_observer_token(text):
    """Throw the token away on the spot, the way the local network observer used to."""
    once(text, OBSERVER_STORED_TOKEN, "the stored block observer token")
    return text.replace(OBSERVER_STORED_TOKEN, "[[NSNotificationCenter", 1)


def never_hide_the_window(text):
    """Stop hiding the window, so the probe never asks whether -viewDidAppear returns."""
    once(text, OBSERVER_HIDE_WINDOW, "the probe hiding the window it re-shows")
    return text.replace(OBSERVER_HIDE_WINDOW, "", 1)


def stop_releasing_the_display_link(text):
    """Stop the class that owns the display link from ever handing it back.

    Both releases go, not one: the rule asks whether the owning class releases the name
    anywhere, and leaving either in place would answer the question the way it already is
    answered today. What this mutation is after is the other class -- `VideoDecoderRenderer`
    releases a property of the same name, so the version of the rule that matched by name
    across the whole tree stayed silent here.
    """
    once(text, CF_LINK_DEALLOC_RELEASE, "the dealloc release of the display link")
    once(text, CF_LINK_TEARDOWN_RELEASE, "the teardown release of the display link")
    return (text.replace(CF_LINK_DEALLOC_RELEASE, "", 1)
                .replace(CF_LINK_TEARDOWN_RELEASE, "", 1))


def blind_class_segment_reader(text):
    """Stop the class reader from finding any class, so nothing belongs to anybody."""
    once(text, CLASS_SEGMENT_READER, "the class segment reader")
    return text.replace(CLASS_SEGMENT_READER,
                        CLASS_SEGMENT_READER.replace("@interface|@implementation",
                                                      "@interfaceThatNeverExists"), 1)


def skip_the_dirty_checkout(text):
    """Take out the guard, leaving every word that argues for it."""
    once(text, BATTERY_GUARD_CALL, "the guard ahead of the battery's first write")
    return text.replace(BATTERY_GUARD_CALL, "", 1)


def blind_lifecycle_reader(text):
    """Make the repeated-lifecycle reader match a method AppKit never calls."""
    once(text, LIFECYCLE_READER, "the repeated lifecycle reader")
    return text.replace(LIFECYCLE_READER,
                        LIFECYCLE_READER.replace("viewDidAppear|viewWillAppear",
                                                 "viewDidNeverAppear"), 1)


def blind_token_reader(text):
    """Make the stored-token reader answer yes without looking."""
    once(text, TOKEN_READER_RETURN, "the stored token reader")
    return text.replace(TOKEN_READER_RETURN, "    return True", 1)


def blind_sweep(text):
    once(text, SWEEP_RULE, "sweep health rule")
    return text.replace(SWEEP_RULE, SWEEP_RULE + "    return None\n", 1)


def accept_new_findings(text):
    once(text, ADDED_RULE, "new finding rule")
    return text.replace(ADDED_RULE, "if False", 1)



def recounted_build(text):
    once(text, BUILD_VIA_SCRIPT, "build number asked of the shared script")
    return text.replace(BUILD_VIA_SCRIPT,
                        'else git("rev-list", "--count", "HEAD").strip()', 1)


# A cleared promotion used to end with "the gate accepts the tag". That is true of
# the working tree and false about the release, because the next thing a person does
# is commit: BUILD_NUMBER counts that commit, so the section just written names a
# build one too low, and every further commit moves the target again. The sentence
# telling them to amend is the only thing preventing the loop, so it is an assertion.
AMEND_ADVICE = '    print("Do not commit that as a new commit. %s" % AMEND_HOWTO)\n'


# Restoring the one-notch clamp is the regression this consumer was written to keep
# out: the arrival can be several notches, and answering one while subtracting one
# parks the rest in an accumulator that a finished gesture never returns to.
NOTCH_LIMIT = "    CGFloat limit = (CGFloat)(SHRT_MAX / HIDScrollWheelDelta);\n"


# The draining replacement is only a fix where the call sites use it, so the
# mutation rewires one of them to the per-frame answer that promises a pixel.
POINTER_DRAIN = "                short moveX = HIDDrainRelativeDelta(&residualX, normalizedDeltaX, sensitivity);\n"


# The count a wheel event answers with, and the step the changelog claims for it.
WHEEL_ROUND = "    NSInteger clicks = (NSInteger)llround(MIN(MAX(delta, -limit), limit));\n"

GAIN_STEP = re.compile(
    r"    - name: Verify the pointer ships the motion it was asked for\n"
    r"(?:.*\n)*?      run: python3 scripts/relative-pointer-gain-tests\.py\n\n"
)


def answer_one_notch(text):
    """Answer one notch for a wheel event that carries several.

    The count is what the fix widened, so the mutation is the exact line the defect shipped
    with: round the accumulated delta, then refuse anything past a single notch. The
    accumulator half of the path is untouched, which is why only the harness that runs the
    quantized branch can see it.
    """
    once(text, WHEEL_ROUND, "the rounded notch count a wheel event answers with")
    clamp = "    if (clicks > 1) { clicks = 1; } else if (clicks < -1) { clicks = -1; }\n"
    return text.replace(WHEEL_ROUND, WHEEL_ROUND + clamp, 1)


LOST_ROUND_HEADER = ("### Round 33: a fast flick lost most of its scroll before "
                     "the host saw it\n")


DOWNLOAD_ATTEMPTS = "  for attempt in 1 2 3; do\n"


TRUNCATE_A_FRAME = ("            short moveX = HIDDrainRelativeDelta(&emulationResidualX,\n"
                    "                                                emulationDeltaX,\n"
                    "                                                HIDMouseEmulationSpeed);\n")
DRAFT_THE_RATE = ("                                                -emulationDeltaY,\n"
                  "                                                HIDMouseEmulationSpeed);\n")

NORMALISE_Y_HERE = "        CGFloat emulationDeltaY = HIDControllerMouseDeltaForAxis(ry);\n"


REASON_PRESERVATION = '    reasons = previous.get("_accepted_reasons") or DEFAULT_ACCEPTED_REASONS\n'
# The gate that an accepted finding has to have a reason written down. Its anchor is
# the whole body, because the mutation that matters is answering "explained" no
# matter what the baseline actually holds.
REASON_GATE = (
    '    reasons = (baseline_document or {}).get("_accepted_reasons") or {}\n'
    '    return unexplained_shapes(findings, reasons)\n'
)


def forget_the_written_reasons(text):
    """Let a refresh overwrite the explanations a person wrote.

    The baseline is the file that says why a finding is tolerated, and the tool that
    regenerates it used to carry its own copy of those sentences and write them over
    whatever was on file -- it deleted the audit and printed a success line. Fixing
    one finding is what makes the damage visible, so the battery keeps the guard on.
    """
    once(text, REASON_PRESERVATION, "the refresh keeping the reasons already on file")
    return text.replace(REASON_PRESERVATION,
                        "    reasons = DEFAULT_ACCEPTED_REASONS\n", 1)


def explain_any_reason(text):
    """Report every accepted finding as explained, whatever the baseline says.

    The table of reasons shipped in the tree is what asked for this mutation: four
    sentences were keyed by phrases that appear in none of the seven shapes they
    were meant to cover, so all seven looked unexplained at once, the notice a
    refresh prints could not single out the one that had really lost its reason,
    and the self test stayed green because its own fixture keyed the phrases the way
    the contract asks. Only a gate that fails when the reasons explain nothing sees
    that.
    """
    once(text, REASON_GATE, "the rule that an accepted finding needs a reason on file")
    return text.replace(REASON_GATE, "    return []\n", 1)


def truncate_a_stick_frame(text):
    """Answer one stick frame on its own, which is what shipped.

    The lost fraction is largest exactly where a careful player holds the stick, and
    the display-link path was already exact, so the two paths disagreed about how far
    the same stick position moved the cursor.
    """
    once(text, TRUNCATE_A_FRAME, "the drained X frame of the emulated pointer")
    return text.replace(TRUNCATE_A_FRAME,
                        "            short moveX = (short)(emulationDeltaX * HIDMouseEmulationSpeed);\n",
                        1)


def draft_the_emulation_rate(text):
    """Give one axis its own number for the pointer rate."""
    once(text, DRAFT_THE_RATE, "the drained Y frame of the emulated pointer")
    return text.replace(DRAFT_THE_RATE,
                        "                                                -emulationDeltaY,\n"
                        "                                                8.0);\n", 1)


def count_the_stick_in_raw_units(text):
    """Compare the deadzone against raw stick counts on one path again."""
    once(text, NORMALISE_Y_HERE, "the normalised Y axis of the emulated pointer")
    return text.replace(NORMALISE_Y_HERE,
                        "        CGFloat emulationDeltaY = (fabs(ry) > 4000) ? ry / 32767.0 : 0.0;\n",
                        1)


def drag_the_uncaptured_pointer(text):
    """Stop the stick cursor from asking, which is how it shipped.

    Handing the pointer back to the Mac turns forwarding off and leaves this timer
    running until the session ends, so a right stick parked past its deadzone kept
    dragging the remote cursor while the player moved their own mouse.
    """
    once(text, STICK_FORWARDING_GATE, "the stick timer forwarding gate")
    return text.replace(STICK_FORWARDING_GATE, "", 1)


def unrecord_the_shortcut_consumption(text):
    """Consume the key on the way to a synthetic shortcut, without saying so.

    This is the shape that shipped: the rule fires, the host gets the shortcut it
    was asked for, and then it gets a release for the player's own key -- a key
    the host never saw pressed. In a game that is the jump letting go early, and
    it reads exactly like the key conflicts players report.
    """
    once(text, TRANSLATION_SHORTCUT_DISPATCH, "the synthetic-shortcut dispatch")
    start = text.index(TRANSLATION_SHORTCUT_DISPATCH)
    at = text.index(TRANSLATION_RECORD_LINE, start)
    return text[:at] + "            return YES;\n" + text[at + len(TRANSLATION_RECORD_LINE):]


def unrecord_the_local_action_consumption(text):
    """Hand the action's answer straight back through the gate as key ownership.

    Whether an action ran is not a claim about the key, and the release still
    comes: the other exit that shipped unpaired.
    """
    once(text, TRANSLATION_ACTION_EXIT, "the local-action exit")
    return text.replace(TRANSLATION_ACTION_EXIT,
                        "    return [self performKeyboardTranslationLocalAction:rule.localAction];\n"
                        "}\n", 1)



def ignore_the_pointer_gate(text):
    """Stop asking whether input is forwarded before clicking on the host.

    This is the shape that shipped: the pointer has gone back to the Mac, the
    player clicks with the gamepad at their own desktop, and the host takes the
    click as if the player were still inside the stream.
    """
    once(text, POINTER_GATE_DECL, "the mouse-mode forwarding gate")
    once(text, MOUSE_MODE_A_EDGE, "the mouse-mode A edge")
    once(text, MOUSE_MODE_B_EDGE, "the mouse-mode B edge")
    rest = text.replace(POINTER_GATE_DECL, "", 1)
    for edge in (MOUSE_MODE_A_EDGE, MOUSE_MODE_B_EDGE):
        rest = rest.replace(edge, edge.replace(" && pointerForwarded", ""), 1)
    return rest


def gate_the_packet_and_record_the_edge_anyway(text):
    """Gate the packet but keep the refused edge, which is only half a gate.

    Nothing goes out while the player owns the cursor, but the refused press is
    remembered, so the first packet after recapture is a release for a button the
    host was never told about.
    """
    once(text, MOUSE_MODE_A_EDGE, "the mouse-mode A edge")
    once(text, MOUSE_MODE_B_EDGE, "the mouse-mode B edge")
    rest = text
    for edge in (MOUSE_MODE_A_EDGE, MOUSE_MODE_B_EDGE):
        moved = edge.replace(" && pointerForwarded", "")
        send = edge.splitlines()[1].strip()
        moved = moved.replace(send, "if (pointerForwarded) " + send)
        rest = rest.replace(edge, moved, 1)
    return rest


def forget_the_gamepad_button_at_handback(text):
    """Take the fourth flush out of the uncapture commit point.

    The keys, the modifiers and the HID buttons all go back to the host here; a
    gamepad mouse button is tracked nowhere else, so this is the last moment its
    release can still arrive.
    """
    once(text, UNCAPTURE_MOUSE_RELEASE, "the uncapture button return")
    return text.replace(UNCAPTURE_MOUSE_RELEASE, "", 1)



def bank_the_refused_stick_motion(text):
    """Ask after the accumulation, so refused motion is owed rather than dropped.

    The gate still stands before the send, so nothing goes out while the player owns
    the pointer -- the pixels pile up instead, and recapture spends the whole
    uncapture on the host as one throw.
    """
    once(text, STICK_FORWARDING_GATE, "the stick timer forwarding gate")
    once(text, STICK_SEND, "the stick timer send")
    rest = text.replace(STICK_FORWARDING_GATE, "", 1)
    return rest.replace(STICK_SEND, STICK_FORWARDING_GATE + STICK_SEND, 1)



def give_up_on_one_connection(text):
    """Take the retry out of the only download path the build has.

    The failure was real: a runner could not open a connection to github.com for
    nine seconds, curl made one attempt, and both macOS builds ended. Keeping the
    same flags written by hand across a growing list of dependencies is not a rule,
    so the battery has to notice the moment the rule stops being true in the file.
    """
    once(text, DOWNLOAD_ATTEMPTS, "the bounded attempts on the only download path")
    return text.replace(DOWNLOAD_ATTEMPTS, "  for attempt in 1; do\n", 1)


def lose_a_round_header(text):
    """Delete a round's heading from the changelog.

    A rewrite that swallows the tail of the file does not look like a deletion of
    seven rounds when the gate only reads sentences: the claim above this one was
    green while it happened. Round numbers are the part of the file a truncation
    cannot survive, so the rule that reads them has to be judged by the same
    battery it exists to complement.
    """
    once(text, LOST_ROUND_HEADER, "the round-33 heading")
    return text.replace(LOST_ROUND_HEADER, "", 1)


def unhook_a_claimed_step(text):
    """Delete the build step the changelog says the pointer harness has.

    Round 34 wrote that its harness is a step in both macOS build jobs when the
    step existed in no commit. The rule that replaced that sentence reads the
    claim back out of the changelog and looks for the step, so removing the step
    has to redden the aggregate -- a claim about the pipeline that the pipeline
    cannot show is the class of defect this battery exists to keep impossible.
    """
    match = GAIN_STEP.search(text)
    if not match:
        raise SystemExit("anchor found 0 times, expected 1: the pointer harness step")
    return text[:match.start()] + text[match.end():]


def promise_a_pixel(text):
    once(text, POINTER_DRAIN, "the display-link drain of relative pointer motion")
    return text.replace(POINTER_DRAIN,
                        "                short moveX = HIDScaledRelativeDelta(normalizedDeltaX, sensitivity);\n",
                        1)


def hoard_a_notch(text):
    once(text, NOTCH_LIMIT, "the notch consumer's packet limit")
    return text.replace(NOTCH_LIMIT,
                        "    if (whole > 1.0) { whole = 1.0; } else if (whole < -1.0) { whole = -1.0; }\n"
                        + NOTCH_LIMIT, 1)


def forgot_the_amend(text):
    once(text, AMEND_ADVICE, "the amend advice in the promotion report")
    return text.replace(AMEND_ADVICE, "", 1)


def believe_shallow(text):
    once(text, SHALLOW_GUARD, "shallow history refusal")
    return text.replace(SHALLOW_GUARD, "", 1)



def unplug_gate(text):
    once(text, KEYBOARD_STEP, "keyboard gate wiring")
    return text.replace(KEYBOARD_STEP, "", 1)



def stop_without_release(text):
    once(text, TEARDOWN_BEFORE_STOP, "keyboard teardown before the stop")
    return text.replace(TEARDOWN_BEFORE_STOP, "", 1)


def defer_the_keyboard_return_behind_the_alert(text):
    """Open the disconnect alert while the keyboard is still on its way to the host.

    Moving the uncapture call into the alert's completion handler leaves every word in
    the method in place and still changes what the player feels: the release only runs
    once they answer, so a key held when the close shortcut opened the panel stays down
    on the host for as long as the panel is up, with every click in between carrying a
    modifier nobody is holding.
    """
    once(text, UNCAPTURE_BEFORE_ALERT, "the keyboard return ahead of the alert")
    once(text, ALERT_SESSION_OPENS, "the alert presentation")
    text = text.replace(UNCAPTURE_BEFORE_ALERT, "", 1)
    return text.replace(ALERT_SESSION_OPENS, ALERT_SESSION_OPENS + UNCAPTURE_BEFORE_ALERT, 1)


BUS_ANSWER_READ = "panel.busHasBeenScanned ? MLUSBBusSnapshotStatusName(panel.busStatus)"
BUS_ANSWER_BOUNDARY = '@"" : @" (a report never enumerates the bus)"'


def report_enumerates_the_bus_it_says_it_skipped(text):
    """Let the report scan the bus and keep claiming that it did not.

    This is the shape a well-meant completeness fix takes. The device section suddenly has
    real rows in it, so the report looks more useful, while three things quietly went wrong:
    copying a report now iterates the registry on the one machine whose device is already
    misbehaving, the `not-scanned` line became a statement about a scan that did run, and a
    report generated while nothing is plugged in reads as "this build sees no devices" rather
    than "nobody looked".
    """
    once(text, BUS_ANSWER_READ, "the report's own bus reading")
    once(text, BUS_ANSWER_BOUNDARY, "the report's not-scanned boundary")
    text = text.replace(BUS_ANSWER_READ,
                        "[panel rowsByScanningBusWithHostPaired:YES].count"
                        " ? MLUSBBusSnapshotStatusName(panel.busStatus)", 1)
    return text.replace(BUS_ANSWER_BOUNDARY, '@"" : @" (scanned for this report)"', 1)


SCREEN_CAVEAT = '" the one window-list call compares its own window number,"\n                                                   @" and the ungranted case is not measured here)",'
SCREEN_TAIL = '@" and the ungranted case is not measured here)"'


def report_drops_what_it_never_measured(text):
    """Print the permission answer and drop the sentence about its own limits.

    The line still says something true -- the preflight really did answer -- but a bare
    `screen recording: not granted` reads as a refusal the player made, and the fix is to go
    switch something this build never requested. spikes/permission-probe/ could not measure
    the ungranted case at all, because the machine it ran on had already granted everything;
    that absence is the information the caveat carries.
    """
    once(text, SCREEN_TAIL, "the measured-no-further caveat")
    return text.replace(SCREEN_TAIL, "@"",", 1)


def report_answers_for_a_capture_api_it_never_calls(text):
    """Call a capture API while the report keeps claiming that the build calls none.

    The claim now lives in a sentence and in a gate, and the gate reads the tree rather than
    the sentence. This is the mutation that separates the two: the report text is untouched,
    so every check on the wording still passes, and only a rule that actually walks Limelight
    notices the build stopped matching its own description.
    """
    head = "+ (DiagnosticsReportSection *)permissionsSection {"
    once(text, head, "the permissions section builder")
    return text.replace(head,
                        head + "\n    CGImageRef *unusedProbe = (CGImageRef *)CGDisplayCreateImage(CGRectZero);\n"
                               "    (void)unusedProbe;", 1)


def drop_swift_debug_condition(text):
    """Stop compiling the Debug-only Swift code, while its caller stays.

    Naming the condition for the Swift compiler is what makes `#if DEBUG` in a
    .swift file mean anything. Remove the line and the file reads as though it
    were part of the app, Release is unchanged, and only a Debug link would notice.
    """
    return re.sub(r"\n\t+SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;", "", text, count=1)


def read_the_matrix_while_it_is_shut(text):
    """Take the capability claims from the pass that opened nothing.

    The Advanced section ships collapsed and SwiftUI vends nothing inside a collapsed
    group, so the merged text of every pass makes a machine that never opened the
    section look the same as one that did. Renaming the channel the checker reads is
    how that split disappears without any line of the check being edited.
    """
    return text.replace("readableContentExpanded", "readableContentNeverOpened")


def pane_keeps_its_own_rule(text):
    """Move the enhancement gate back inside the page.

    The words stay plausible. What disappears is any way for something outside the
    page to disagree with it, which is the reason the rule was moved in the first
    place -- measured, a page and a checker built from two copies disagreed.
    """
    return text.replace("!settingsModel.frameInterpolationControlIsEnabled",
                        "!showsMetalTuningControls")


DIAG_TRANSIENT_CALL = '        [self showTransientTitle:MLString(@"Copied", nil)'
APPDELEGATE_IMPORT = '#import "Localization.h"'


def unadvertise_section(text):
    return once(text, "    monitorItem.tag = StreamMenuSectionMonitor;\n",
                "the monitor tag assignment").replace(
        "    monitorItem.tag = StreamMenuSectionMonitor;\n", "", 1)


def address_by_title_again(text):
    """The regression that actually shipped: keep the tag, add the old words back."""
    return once(text, "        if (item.tag == section && item.submenu != nil) {",
                "the section lookup").replace(
        "        if (item.tag == section && item.submenu != nil) {",
        '        if ((item.tag == section && item.submenu != nil)\n'
        '            || [item.title isEqualToString:@"\u5c4f\u5e55"]) {', 1)


def point_a_button_at_the_wrong_section(text):
    return once(text, "[self popUpStreamSubmenuForSection:StreamMenuSectionMonitor fromButton:sender];",
                "the monitor button").replace(
        "StreamMenuSectionMonitor fromButton:sender]",
        "StreamMenuSectionWindow fromButton:sender]", 1)


def a_second_localization_macro(text):
    """A file that stops asking the shared macro and answers for itself again."""
    return once(text, APPDELEGATE_IMPORT, "the shared localization import").replace(
        APPDELEGATE_IMPORT,
        APPDELEGATE_IMPORT + "\n#define MLString(key, comment) (key)", 1)


def localize_a_localized_string(text):
    """Wrap a finished translation in the lookup a second time."""
    return once(text, DIAG_TRANSIENT_CALL, "the transient title call").replace(
        '[self showTransientTitle:MLString(@"Copied", nil)',
        '[self showTransientTitle:[[LanguageManager sharedLanguage] localize:MLString(@"Copied", nil)]',
        1)


LOGGER = os.path.join(root, "Limelight", "Utility", "Logger.m")

RESOLVER_M = os.path.join(root, "Limelight", "Input", "KeyboardMapResolver.m")
RESOLVER_H = os.path.join(root, "Limelight", "Input", "KeyboardMapResolver.h")

RIGHT_COMMAND_ROW = "    KMR_Remote_RightMeta,   // KMR_Phys_RightCommand"
LWIN_DECL = "    KMR_VK_LWIN     = 0x5B,"
FLAGS_COMMAND = "        out |= KMR_MaskForPhysicalPref(KMR_Phys_LeftCommand, pref);"


def right_command_sends_the_left_win(text):
    """Both hands of one modifier answering as the left hand."""
    return once(text, RIGHT_COMMAND_ROW, "the right Command row").replace(
        RIGHT_COMMAND_ROW, "    KMR_Remote_LeftMeta,    // KMR_Phys_RightCommand", 1)


def a_virtual_key_one_digit_off(text):
    return once(text, LWIN_DECL, "the left Win declaration").replace(
        LWIN_DECL, "    KMR_VK_LWIN     = 0x5C,", 1)


def the_flags_path_asks_for_the_right_hand(text):
    """NSEvent flags do not say which side went down, so this invents an answer."""
    return once(text, FLAGS_COMMAND, "the flags path Command line").replace(
        FLAGS_COMMAND, "        out |= KMR_MaskForPhysicalPref(KMR_Phys_RightCommand, pref);", 1)


HIDDEN_LOG_ROW = 'MLLogRow(@"WARN", @"Log", @"Repeated log lines suppressed")'


def hide_a_row_behind_a_variable(text):
    """Correct code, and a key no scan can ask a table about."""
    return once(text, HIDDEN_LOG_ROW, "the suppression row").replace(
        HIDDEN_LOG_ROW, 'MLLogRow(@"WARN", logCategory, @"Repeated log lines suppressed")', 1)


ONE_ARGUMENT_CALL = 'MLString(@"NSURLError %@", nil)'


def call_the_localizer_with_one_argument(text):
    """The tree does not build: MLString takes two arguments, this hands it one."""
    return once(text, ONE_ARGUMENT_CALL, "the NSURLError row").replace(
        ONE_ARGUMENT_CALL, 'MLString(@"NSURLError %@")', 1)


def uncapture_leaves_the_host_holding_modifiers(text):
    """Capture release hands back the pointer but keeps the host holding keys.

    The commit point already lets go of held keys and pressed buttons, so the
    modifier tracker looks like the third item of a tidy three. It is not:
    flagsChanged: stops reaching the sync the moment input is off, so a modifier
    the player lets go of on the Mac desktop never comes up on the host until some
    later keyboard event happens to correct it, and every pointer click in between
    carries a modifier nobody is holding.
    """
    line = "    [self.hidSupport releaseRemoteModifierKeysForUncapture];\n"
    if text.count(line) != 1:
        raise SystemExit("the capture-release modifier return is not where this "
                         "mutation expects it, so it would prove nothing")
    return text.replace(line, "", 1)


def recapture_loses_a_modifier_still_held(text):
    """The capture-release return clears the physical hold as well.

    The player triggers capture release with a finger still on Shift and comes back
    to a tracker that says nothing is held, so the first gameplay key after
    recapture goes out with a modifier byte of zero: the sprint they never stopped
    became a walk, and it reads as another keyboard mapping conflict.
    """
    kept = """    HIDKeyboardPhysicalModifierMask heldPhysical =
        self.keyboardPhysicalModifierSourceMask;
    [self releaseAllModifierKeys];
    self.keyboardPhysicalModifierSourceMask = heldPhysical;
"""
    plain = "    [self releaseAllModifierKeys];\n"
    if text.count(kept) != 1:
        raise SystemExit("the physical-tracking guard in the capture-release return "
                         "is not where this mutation expects it, so it would "
                         "prove nothing")
    return text.replace(kept, plain, 1)


def record_no_modifier_behind_the_door(text):
    """A modifier pressed while input forwarding is off is never learned about.

    The gate reads as one more input guard, and it is the shape that shipped: it
    stands in front of the physical record as well as the send, so when the player
    comes back from the embedded settings page still holding Shift, the tracker has
    never heard of it. The host is told to walk where the player is running, and the
    release that follows is gated the same way, so nothing is ever logged.
    """
    shipped = """    [self updateKeyboardPhysicalModifierStateFromEvent:event];

    if (!self.shouldSendInputEvents) {
        return;
    }
"""
    gated = """    if (!self.shouldSendInputEvents) {
        return;
    }

    [self updateKeyboardPhysicalModifierStateFromEvent:event];
"""
    if text.count(shipped) != 1:
        raise SystemExit("the record-before-gate pair in -flagsChanged: is not where "
                         "this mutation expects it, so it would prove nothing")
    return text.replace(shipped, gated, 1)


def release_a_modifier_the_player_is_holding(text):
    """The rule lets go of a modifier the player never released.

    Correct-looking code, and the packet sequence strands the physical modifier
    tracker: the sync diffs desired against the tracker, the tracker still says the key
    is down, so no corrective press is ever sent and the host stays without Shift until
    the player releases and presses it again.
    """
    mutated = text \
        .replace("HIDSyntheticOwnedModifierMask(support, remoteModifierMask)", "remoteModifierMask") \
        .replace("HIDSyntheticOwnedModifierMask(self, remoteModifierMask)", "remoteModifierMask")
    if mutated == text:
        raise SystemExit("the modifier-ownership rule is not in HIDSupport.m any more, so "
                         "this mutation would be proving nothing")
    return mutated


def release_modifiers_without_clearing_the_tracker(text):
    """Releases all eight keys on the host and leaves the tracker saying they are down.

    The sync diffs desired against that tracker, so the next real event computes a
    diff of zero and sends nothing: the tracker and the host never meet again until
    each key is pressed and released separately.
    """
    cleared = """    self.keyboardPhysicalModifierSourceMask = 0;
    self.keyboardRemoteModifierMask = 0;
"""
    if text.count(cleared) != 1:
        raise SystemExit("the tracker-clearing pair in releaseAllModifierKeys is not "
                         "where this mutation expects it, so it would prove nothing")
    return text.replace(cleared, "", 1)


def hotkey_fires_at_autorepeat_rate(text):
    """Removes the guard that makes a held hotkey fire once.

    AppKit keeps sending keyDown while a key is held, and the key-equivalent chain
    delivers those deliveries exactly like the first press, so this version runs the
    rule once per repeat: a bound panel strobes at the autorepeat rate, and a rule
    bound to a window rebuild releases the player's held modifiers over and over while
    one finger never leaves the key. The screen says the hotkey is held; the game says
    the player keeps letting go of everything else they were holding.
    """
    start = text.index("- (BOOL)handleKeyboardTranslationRuleForEvent:(NSEvent *)event {")
    end = text.index("\n}\n", start) + 3
    body = text[start:end]
    guard = re.search(r"    if \(event\.isARepeat\) \{\n(?:.*\n)*?    \}\n", body)
    if guard is None:
        raise SystemExit("the translation-rule handler no longer guards key repeats, so "
                         "this mutation would be proving nothing")
    return text[:start] + body.replace(guard.group(0), "", 1) + text[end:]


def release_ignores_the_modifier_its_press_carried(text):
    """Answers every key release with a modifier byte of zero.

    It compiles, it still releases the key, and the simplest test passes: the press went
    out as "W with Shift" while the release says plain "W", which the host cannot pair
    with anything it was told, so the character keeps running after the finger lifts.
    Only a packet-level probe of -keyUp: sees it, which is why this one is planted.
    """
    start = text.index("- (void)keyUp:(NSEvent *)event {")
    end = text.index("\n}\n", start) + 3
    body = text[start:end]
    line = "char modifiers = [self translateKeyModifierWithEvent:event];"
    if body.count(line) != 1:
        raise SystemExit("the modifier byte in -keyUp: is not where this mutation "
                         "expects it, so it would prove nothing")
    return text[:start] + body.replace(line, "char modifiers = 0;", 1) + text[end:]


def blanket_release_at_the_translation_rules(text):
    """Puts the release back at the translation-rule entry point, unguarded.

    This is the shape the project shipped until now: every rule the player wrote
    released all eight modifiers as it fired, so a rule invoked while Shift was held for
    a sprint took the sprint away on the next key press. The harness that owns this
    reads the caller's source, so the mutation has to be in the caller's source.
    """
    anchor = """    KeyboardTranslationRule *rule = [self keyboardTranslationRuleMatchingEvent:event];
    if (rule == nil) {
        return NO;
    }
"""
    if text.count(anchor) != 1:
        raise SystemExit("the translation-rule handler no longer has the shape this "
                         "mutation expects, so it would prove nothing")
    return text.replace(anchor, anchor + "\n    [self.hidSupport releaseAllModifierKeys];\n", 1)


def naming_an_api_only_the_newest_sdk_declares(text):
    """Names `effectIsInteractive` instead of asking the object for it.

    The property is declared in a newer SDK than the one the build jobs compile with,
    so every local grep and every behavioural harness stayed silent while three CI jobs
    failed to build. Only a compiler pointed at the build's own SDK can see this, which
    is why the compile gate exists and why this mutation belongs to it.
    """
    needle = "MLSetGlassInteractivity(self.backgroundView, glassIsInteractive);"
    if text.count(needle) != 1:
        raise SystemExit("the glass container no longer asks for interactivity through the "
                         "lookup this mutation replaces, so it would prove nothing")
    return text.replace(needle, "self.backgroundView.effectIsInteractive = glassIsInteractive;", 1)


def menu_hint_offers_a_word(text):
    """Hands `Space` to AppKit instead of declining to register a hint.

    A word is not a key equivalent: a live NSMenu matches neither the key the word names
    nor the key its first letter names, so the row advertises something nobody can press
    and the binding survives only while the stream view is taking keys. The gate reads
    the answer out of the compiled profile, so the mutation has to live in that file.
    """
    mutated, hits = re.subn(
        r"\n    guard key\.utf16\.count[\s\S]*?\n    \}\n", "\n", text, count=1)
    if hits != 1:
        raise SystemExit("the menu-equivalent guard is not where this mutation expects it, "
                         "so it would prove nothing")
    return mutated


def drift_one_upload_action(text):
    """Moves one upload step to a different major of the same action.

    This is what a partial dependency bump leaves behind: the file still parses, every
    job still runs, and the producer and the consumer of an artifact are now two
    versions of one action. Only the pipeline's own audit can see that, so it has to be
    run against the pipeline.
    """
    mutated = text.replace("uses: actions/upload-artifact@v7",
                           "uses: actions/upload-artifact@v6", 1)
    if mutated == text:
        raise SystemExit("no upload-artifact@v7 is in the workflow any more, so this "
                         "mutation would be proving nothing")
    return mutated


GLASS_PANEL_CALL = "    self.logOverlayContainer = [GlassOverlayContainer containerWithCornerRadius:12.0];"


def glass_is_never_told_it_must_answer(text):
    """The container keeps the request and never hands it to the glass.

    The control-centre pill is a button, and its glass is asked to respond to being
    pressed. A setter that stores the answer without passing it on is invisible to every
    source rule -- only the glass view knows, so the compiled container is run and asked.
    """
    needle = "MLSetGlassInteractivity(self.backgroundView, glassIsInteractive);"
    if text.count(needle) != 1:
        raise SystemExit("the container no longer hands interactivity to the glass in one "
                         "place, so this mutation would be proving nothing")
    return text.replace(needle, "MLSetGlassInteractivity(self.backgroundView, NO);", 1)


def give_the_log_panel_its_own_vibrancy(text):
    """A panel goes back to the pre-glass material it shipped with.

    The look a reviewer signed off is a claim about a specific view, so a silent move
    back to the old material has to be refused by the list that says which panels are
    converted.
    """
    if text.count(GLASS_PANEL_CALL) != 1:
        raise SystemExit("the log panel no longer asks the glass container for its "
                         "background, so this mutation would be proving nothing")
    return text.replace(GLASS_PANEL_CALL, """    self.logOverlayContainer = [[NSVisualEffectView alloc] initWithFrame:NSZeroRect];
    self.logOverlayContainer.material = NSVisualEffectMaterialHUDWindow;""", 1)


HOSTS_VC = os.path.join(root, "Limelight", "macOS", "ViewControllers", "HostsViewController.m")

RETRY_SHAPE = """    BOOL retryableElsewhere = reason == PairFailureReasonNetwork ||
                              reason == PairFailureReasonTimeout;
"""
TIMEOUT_CASE = """        case PairFailureReasonTimeout:
            return NSLocalizedString(@"Pairing timed out. Make sure the host PC is reachable and try again.", @"Pairing timed out");
"""


def guess_the_retry_from_text(text):
    """The shape that shipped: decide the retry by searching the message for words."""
    return once(text, RETRY_SHAPE, "the retry decision").replace(
        RETRY_SHAPE,
        """    NSString *lowered = detail.lowercaseString ?: @"";
    BOOL retryableElsewhere = [lowered containsString:@"timeout"] ||
                              [lowered containsString:@"network"] ||
                              [lowered containsString:@"\u8bf7\u6c42\u8d85\u65f6"];
""", 1)


def drop_a_reason_from_the_wording(text):
    """A new reason arrives and one screen never learns to answer it."""
    return once(text, TIMEOUT_CASE, "the timeout wording").replace(TIMEOUT_CASE, "", 1)


MARKER_LITERAL = '@"[curated] repeated %ld time(s) within %.1fs (last: %@)"'
BROWSER_MATCH = '[line containsString:@"[curated] repeated "]'


def reword_the_written_marker(text):
    """A copy edit in Logger.m that the log browser never hears about."""
    return once(text, MARKER_LITERAL, "the summary marker").replace(
        MARKER_LITERAL,
        MARKER_LITERAL.replace("[curated] repeated", "[curated] suppressed", 1), 1)


def fold_on_prose_again(text):
    return once(text, BROWSER_MATCH, "the browser fold test").replace(
        BROWSER_MATCH,
        '[line localizedCaseInsensitiveContainsString:@"\u5185\u91cd\u590d"]', 1)


# The project file is the only thing that decides whether a new source file is
# compiled at all, and a missing entry produces no error, no warning and no
# binary: the feature simply is not in the product. The membership audit reads
# that file, so the entry has to be loadable.
# The app target's dependency list, and the field Xcode writes next to it the moment a
# synchronized folder is handed to that target. Until that field exists the project's
# membership exceptions are metadata: the build log shows all 93 implementation files
# under them being compiled. Writing it is therefore the realistic regression -- a
# folder joined to a target -- and the audit has to notice that those entries started
# excluding, which is the moment a file stops reaching the binary.
TARGET_DEPENDENCIES = ("\t\t\tdependencies = (\n"
                       "\t\t\t\t4C38E8301FF0C726000425CD /* PBXTargetDependency */,\n"
                       "\t\t\t);\n")
SYNCHRONIZED_GROUPS = ("\t\t\tfileSystemSynchronizedGroups = (\n"
                       "\t\t\t\tA40F5A3F2D432ABE006DA227 /* Limelight */,\n"
                       "\t\t\t);\n")
# The internal header declared a property whose class it could not see, so every
# translation unit that reached it failed to compile and the feature lived in no
# binary. Only a build of the app itself notices, and this host cannot run one, so
# the rule that does notice is shape: the class has to be reachable from the header.
# The shared compiler finder answers "which clang, which SDK", and on a host with
# no xcrun the answer has to be "none", not a traceback: two CI runs on ubuntu
# learned the difference the expensive way. Narrowing the exception to something
# that cannot happen is how a hardening like that quietly stops being one.
NARROWED_EXCEPTION = '    except OSError:\n        return ""\n'


def xcrun_assumed_present(text):
    return once(text, NARROWED_EXCEPTION, "the compiler finder's answer").replace(
        NARROWED_EXCEPTION, '    except KeyboardInterrupt:\n        return ""\n', 1)


BLIND_IMPORT = '#import "GlassOverlayContainer.h"\n'


def header_blind_to_its_type(text):
    return once(text, BLIND_IMPORT, "the internal header's import").replace(
        BLIND_IMPORT, "", 1)


MEMBERSHIP_STEP = 'os.path.join(root, "scripts", "source-membership-audit.py")'


def membership_becomes_effective(text):
    return once(text, TARGET_DEPENDENCIES, "the app target's dependency list").replace(
        TARGET_DEPENDENCIES, TARGET_DEPENDENCIES + SYNCHRONIZED_GROUPS, 1)


def aggregate_stops_running_an_audit(text):
    # Realistic shape: someone edits the aggregate to speed it up and loses a
    # step, so CI keeps checking while the local verdict quietly stops covering it.
    return once(text, MEMBERSHIP_STEP, "the aggregate's membership step").replace(
        MEMBERSHIP_STEP, 'os.path.join(root, "scripts", "l10n-audit.py")', 1)


PAT_RULE = 'r"github_[p]at_[0-9A-Za-z]{6,}_[0-9A-Za-z]{20,}"'
PRESCREEN_GITHUB = 'rb"(?i)github_pat_|gh[pousr]_|AKIA[0-9A-Z]|xox[baprs]-|AIza|"'
REDACT_TAIL = '    return "%s%s%s" % (value[:6]'
# The two anchors of the rule that this repository's own history needed. The
# identifier that carried the shipped temporary-keychain password was
# kTempKeychainPassword -- the credential noun is a *suffix* there -- so a matcher that
# only anchors a name that starts with the noun is a rule that reports itself
# armed while missing the one shape this gate was written for.
CRED_RULE_NOUN_PREFIX = 'r"(?i)\\b[A-Za-z0-9_]*(?:password|'
CRED_MODE_GUARD = '    if mode != "history":\n        return False'


def password_rule_narrows_away_the_shipped_name(text):
    # Plausible tidy-up: drop the leading wildcard because "a password variable
    # starts with the word password". It does not -- the shipped one ended with it --
    # so the rule stops matching the literal that started this gate, while the
    # self-test's summary line still counts nine rules. Only the planted samples
    # can tell a working matcher from a narrowed one.
    return once(text, CRED_RULE_NOUN_PREFIX, "the hardcoded-password rule").replace(
        CRED_RULE_NOUN_PREFIX, 'r"(?i)\\b(?:password|', 1)


def history_exemption_leaks_into_the_tree(text):
    # The one property that keeps an exemption from rotting into a mute button is
    # that it is historical: the live tree never consults the table. Dropping the
    # mode test is two characters of tidy-up that put every exempted value back
    # into circulation, in current code, with the gate reporting clean.
    return once(text, CRED_MODE_GUARD, "the exemption mode guard").replace(
        CRED_MODE_GUARD, "", 1)


# The read this file made before the shift-pair fix: the family bit alone, which
# stays set while a twin holds it, so releasing one shift keeps it held forever.
PER_KEY_READ = """    BOOL pressed;
    NSEventModifierFlags deviceMask =
        HIDDeviceModifierMaskForKeyCode(event.keyCode);
    if (deviceMask != 0 &&
        HIDEventCarriesDeviceModifierState(event.modifierFlags)) {
        // Ask about the key the event names, not about its family.
        pressed = (event.modifierFlags & deviceMask) != 0;
    } else {
        pressed = (event.modifierFlags & modifierFlag) != 0;
    }"""
FAMILY_READ = "    BOOL pressed = (event.modifierFlags & modifierFlag) != 0;"
LEFT_SHIFT_ROW = "        case kVK_Shift:        return NX_DEVICELSHIFTKEYMASK;"


def shift_pair_falls_back_to_the_family_bit(text):
    return once(text, PER_KEY_READ, "the per-key modifier read").replace(
        PER_KEY_READ, FAMILY_READ, 1)


def the_shift_halves_are_swapped(text):
    # A plausible way to fill the table in: the two shifts differ by one letter
    # in the constant name, and every single-key case still behaves, because the
    # family bit is what the fallback reads.
    return once(text, LEFT_SHIFT_ROW, "the left shift row").replace(
        LEFT_SHIFT_ROW,
        "        case kVK_Shift:        return NX_DEVICERSHIFTKEYMASK;", 1)


def pair_step_dropped_from_ci(text):
    start = text.index(
        "    - name: Verify a held modifier survives the key pressed beside it")
    end = text.index(
        "    - name: Verify the timeout overlay can reach its submenus")
    return text[:start] + text[end:]


def pat_rule_stops_matching(text):
    # The summary line counts rules, not matches, so a rule whose literal no
    # longer describes the thing it names still reports itself as armed. Only a
    # planted value can tell a working matcher from a decoration.
    return once(text, PAT_RULE, "the fine-grained token rule").replace(
        PAT_RULE, 'r"github_[p]at_NOSTART_[0-9A-Za-z]{20,}"', 1)


def prescreen_drops_a_family(text):
    # The prescreen decides which bytes never reach a rule. Drop one family from
    # it and detection for that family switches off while every count still says
    # the rules are armed, so a tree containing that credential reports clean.
    return once(text, PRESCREEN_GITHUB, "the byte prescreen").replace(
        PRESCREEN_GITHUB,
        'rb"(?i)gh[pousr]_|AKIA[0-9A-Z]|xox[baprs]-|AIza|"', 1)


def report_prints_the_whole_value(text):
    # A gate that quotes what it found is a second copy of the secret, and this
    # copy is written into the log of every future run, by a job nobody reads
    # until it goes red.
    return once(text, REDACT_TAIL, "the redaction").replace(
        REDACT_TAIL, '    return value\n' + REDACT_TAIL, 1)


def credential_step_dropped_from_ci(text):
    # The trim that nobody notices: a workflow is tidied and one step goes with
    # it. The aggregate still invokes the scan, so reachability stays satisfied,
    # every other parity check still holds, and CI has stopped running the only
    # guard that looks at what a file contains.
    start = text.index("    - name: Verify no credential is carried by this tree")
    end = text.index("    - name: Verify localization coverage")
    return text[:start] + text[end:]


# The mouse-capture escape hatch is Ctrl+Option held alone, and the shipped default
# shortcut table puts six keyed actions behind that same pair. The guard is one line
# at the top of -keyDown:, and its absence is invisible in every other gate: the
# shortcut still fires, the overlay still toggles, and the only thing that happens
# is that the player's held modifiers let go on the host 150 ms later.
# The active-Space observer releases modifiers on the path that skips the uncapture,
# and -releaseAllModifierKeys is eight fixed VK packets: without the held-key release
# a movement key held while the Space changes stays pressed with no window left on
# that Space to ever deliver its keyUp:.
SPACE_HELD_RELEASE = """            [strongSelf.hidSupport releaseAllHeldKeys];
            [strongSelf.hidSupport releaseAllModifierKeys];"""


def drop_space_held_release(text):
    once(text, SPACE_HELD_RELEASE, "the active-Space held-key release")
    return text.replace(SPACE_HELD_RELEASE,
                        "            [strongSelf.hidSupport releaseAllModifierKeys];", 1)


KEY_DOWN_PENDING_CANCEL = """- (void)keyDown:(NSEvent *)event {
    // A pending modifier-only release means"""


def drop_pending_cancel(text):
    once(text, KEY_DOWN_PENDING_CANCEL, "keyDown's cancellation of a pending release")
    start = text.index(KEY_DOWN_PENDING_CANCEL)
    marker = "    self.pendingOptionUncaptureToken += 1;\n"
    return text[:start] + text[start:].replace(marker, "", 1)


# A pad cannot press half a key, so the view that presses keys on its behalf has to send
# both edges of the stroke it claims. The helper has always taken a `down:` argument and
# always called keyDown:, and every caller passed YES: nothing downstream of it was ever
# told the key came back up. Both halves of that mistake are worth a mutation -- a stroke
# missing its release, and a release delivered as a second press -- because either one
# compiles, ships, and reads on a pad as a button that does not quite work.
CONTROLLER_STROKE = """    [self sendKey:keyCode down:YES modifiers:modifierFlags];
    [self sendKey:keyCode down:NO modifiers:modifierFlags];"""


def drop_controller_release(text):
    once(text, CONTROLLER_STROKE, "the controller press-and-release pair")
    return text.replace(CONTROLLER_STROKE,
                        "    [self sendKey:keyCode down:YES modifiers:modifierFlags];", 1)


EDGE_DELIVERY = """    if (down) {
        [self.responder keyDown:event];
    } else {
        [self.responder keyUp:event];
    }"""


def swallow_controller_release(text):
    once(text, EDGE_DELIVERY, "the delivery that matches the edge it was given")
    return text.replace(EDGE_DELIVERY, "    [self.responder keyDown:event];", 1)


# Zero interpolation slots is two answers, and only the re-asked question tells them
# apart: a GPU with no interpolation engine and a GPU that has one but is being asked
# about a stream above its ceiling both report zero at the stream size. Either half of
# that can be lost without touching a line of the interpolation code itself.
INTERPOLATION_CEILING_PROBE = """                    VTLowLatencyFrameInterpolationConfiguration *probe =
                        [[VTLowLatencyFrameInterpolationConfiguration alloc]
                            initWithFrameWidth:ML_INTERPOLATION_PROBE_WIDTH
                                   frameHeight:ML_INTERPOLATION_PROBE_HEIGHT
                       numberOfInterpolatedFrames:1];
                    slotsAtProbeSize = probe ? probe.numberOfInterpolatedFrames : 0;"""


def ask_the_engine_the_same_question_again(text):
    once(text, INTERPOLATION_CEILING_PROBE, "the re-ask at a size the engine can answer")
    return text.replace(INTERPOLATION_CEILING_PROBE,
                        "                    slotsAtProbeSize = configuration.numberOfInterpolatedFrames;",
                        1)


TWO_ZERO_SLOT_ANSWERS = """    return slotsAtProbeSize >= 1 ? MLInterpolationSlotVerdictStreamAboveCeiling
                                 : MLInterpolationSlotVerdictNoHardware;"""


def merge_the_two_zero_slot_answers(text):
    once(text, TWO_ZERO_SLOT_ANSWERS, "the two zero-slot verdicts")
    return text.replace(TWO_ZERO_SLOT_ANSWERS,
                        "    return MLInterpolationSlotVerdictNoHardware;", 1)


# The letterbox. A window is whatever shape the player dragged it to, and the picture
# has to keep its own shape inside it; three places used to decide that for themselves.
CONTENT_VIEWPORT = "[renderEncoder setViewport:MLViewportForContent(content)];"
SCALER_OUTPUT = ("scalerDesc.outputWidth = content.width;" + chr(10)
                 + "            scalerDesc.outputHeight = content.height;")
LETTERBOX_CLEAR = ("passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;" + chr(10)
                   + "    passDescriptor.colorAttachments[0].clearColor ="
                   " MTLClearColorMake(0.0, 0.0, 0.0, 1.0);")


def stretch_the_picture_across_the_window(text):
    once(text, CONTENT_VIEWPORT, "the blit's content viewport")
    return text.replace(CONTENT_VIEWPORT, "", 1)


def hand_the_scaler_the_drawable(text):
    once(text, SCALER_OUTPUT, "MetalFX's content-sized output")
    return text.replace(SCALER_OUTPUT,
                        "scalerDesc.outputWidth = drawable.texture.width;" + chr(10)
                        + "            scalerDesc.outputHeight = drawable.texture.height;", 1)


def leave_the_bars_full_of_the_last_frame(text):
    once(text, LETTERBOX_CLEAR, "the letterbox clear")
    return text.replace(LETTERBOX_CLEAR,
                        "passDescriptor.colorAttachments[0].loadAction = MTLLoadActionDontCare;", 1)


def close_the_page_over_an_open_capture(text):
    """The settings page is torn down with a shortcut capture still open.

    One line deleted is the realistic regression, and it is the one no reader catches:
    the teardown still removes the key monitor it installed, so every word about
    cleaning up stays in the file, while the sheet's monitor -- the app-level one that
    answers a key by writing a shortcut -- keeps answering keys in every window.
    """
    once(text, "    SettingsKeyCaptureMonitor.end()", "the capture ended by the teardown")
    return text.replace("    SettingsKeyCaptureMonitor.end()" + chr(10), "", 1)


def the_capture_monitor_keeps_recording(text):
    """The monitor closes over one sheet's handler instead of asking the slot.

    Every line still says the capture can be ended; what stops being true is that ending
    it silences the monitor, so one registered after an ended capture still swallows a
    key and still writes the shortcut nobody was recording.
    """
    once(text, "SettingsKeyCaptureMonitor.handler?(event) ?? event", "the monitor's read of the slot")
    return text.replace("SettingsKeyCaptureMonitor.handler?(event) ?? event",
                        "handler(event) ?? event", 1)


def the_view_holds_the_monitor_again(text):
    """The revert this whole rule exists to refuse: the token goes back into the sheet.

    The words about lifetime stay in the file, and so does the `onDisappear`. What goes
    back is the arrangement where the only thing between a registered app-level key
    monitor and a permanently stolen keyboard is a callback SwiftUI may not run.
    """
    anchor = ("  /// Which capture this sheet started. The monitor itself is held by" + chr(10)
              + "  /// ``SettingsKeyCaptureMonitor``, which is why losing this value costs nothing."
              + chr(10) + "  @SwiftUI.State private var captureGeneration: Int?")
    once(text, anchor, "the generation the shortcut sheet holds")
    return text.replace(anchor, anchor + chr(10)
                        + "  @SwiftUI.State private var eventMonitor: Any?", 1)


def the_browser_kept_its_owner_again(text):
    """MDNSManager holds its callback strongly again.

    This is the revert, and it is invisible to every reader: the property still says
    callback, the manager still reports hosts to whoever asked, and the page still sees
    hosts. What comes back is that the DiscoveryManager owns the browser and the browser
    owns the DiscoveryManager, so neither is ever released -- and the hosts page builds a
    new pair of them every time it refreshes.
    """
    once(text, "@property (nonatomic, weak) id<MDNSCallback> callback;",
         "the weak promise to report hosts")
    return text.replace("@property (nonatomic, weak) id<MDNSCallback> callback;",
                        "@property (nonatomic) id<MDNSCallback> callback;", 1)


def the_box_art_kept_its_page_again(text):
    """The apps page is kept alive by the artwork it asked for.

    Dropping one qualifier out of an ivar declaration is the whole regression, and the
    page still works: it just cannot be released after the host it was showing.
    """
    once(text, "    __weak id<AppAssetCallback> _callback;",
         "the weak promise to report artwork")
    return text.replace("    __weak id<AppAssetCallback> _callback;",
                        "    id<AppAssetCallback> _callback;", 1)


def the_stream_stops_letting_go_of_its_controller(text):
    """The one strong delegate that is allowed stops being allowed, by deleting its proof.

    The excuse is that the page nils its controller support on the way out, and that
    sentence is the only thing standing between a strong delegate and a cycle. Delete the
    line and the excuse is gone -- which is exactly what the rule has to notice, because
    the excuse is a claim about a line of code and not a property of the type.
    """
    once(text, "    self.controllerSupport = nil;", "the teardown that breaks the cycle")
    return text.replace("    self.controllerSupport = nil;" + chr(10), "", 1)


def the_helper_plist_traps_again(text):
    """A `try!` comes back to the path that installs a privileged helper.

    The line still builds the same plist, and the helper still installs, so nothing about
    the change is visible until the day somebody adds a field that is not plist-safe -- and
    then the app stops instead of reporting that the helper is not ready. The rule this
    trips is not about this line: it is about the class.
    """
    once(text, "        return try PropertyListSerialization.data(",
         "the throwing answer that reports a failure")
    return text.replace("        return try PropertyListSerialization.data(",
                        "        return try! PropertyListSerialization.data(", 1)


# The texture cache lifetime. Both mutations are the shipped shape before the fix: read the
# shared pointer while drawing, or free the cache without handing it over.
CACHE_SNAPSHOT_BLOCK = """    CVMetalTextureCacheRef cacheSnapshot = NULL;
    @synchronized(self) {
        if (_textureCache) {
            cacheSnapshot = (CVMetalTextureCacheRef)CFRetain(_textureCache);
        }
    }
    id textureCacheLifetime = (__bridge_transfer id)cacheSnapshot;
    if (!_computePipelineState || textureCacheLifetime == nil) {"""
CACHE_STOP_HANDOFF = """        retiredCache = _textureCache;
        _textureCache = NULL;"""


def draw_with_the_shared_pointer(text):
    # The draw body can live inside an admission cleanup scope. Match its actual
    # indentation rather than losing this proof when the enclosing scope changes.
    match = re.search(r"(?m)^([ \t]*)CVMetalTextureCacheRef cacheSnapshot = NULL;", text)
    if match is None:
        raise SystemExit("the draw cache snapshot anchor is gone")
    indent = match.group(1)
    block = "\n".join(indent + line[4:] for line in CACHE_SNAPSHOT_BLOCK.splitlines())
    once(text, block, "the draw cache snapshot")
    text = text.replace(block, indent + "if (!_computePipelineState || !_textureCache) {", 1)
    # The minimal indentation fixtures end at the guard. In the real draw,
    # drop both ARC owners so that the mutation borrows the shared cache.
    if 'cacheOwner' in text:
        for old, new in [
            ('__attribute__((objc_precise_lifetime)) id cacheOwner = nil;', ''),
            ('cacheOwner = textureCacheLifetime;', ''),
            ('CVMetalTextureCacheRef textureCache = (__bridge CVMetalTextureCacheRef)cacheOwner;',
             'CVMetalTextureCacheRef textureCache = _textureCache;'),
        ]:
            once(text, old, 'the draw cache owner')
            text = text.replace(old, new, 1)
    return text


def stop_frees_the_cache_under_a_draw(text):
    once(text, CACHE_STOP_HANDOFF, "the stop cache handoff")
    declaration = '    CVMetalTextureCacheRef retiredCache = NULL;\n'
    release = '    if (retiredCache) CFRelease(retiredCache);'
    once(text, declaration, 'the retired cache declaration')
    once(text, release, 'the retired cache release')
    return text.replace(declaration, '', 1).replace(CACHE_STOP_HANDOFF, '', 1).replace(
        release, '    if (_textureCache) {\n        CFRelease(_textureCache);\n        _textureCache = NULL;\n    }', 1)


SEAL_OF_STAGED_COPY = ('bash "${SCRIPT_DIR}/codesign-bundle.sh" '
                       '"$STAGING_DIR/$APP_NAME.app"')
VERSION_FROM_SOURCE = ('expected_version="$(python3 scripts/project_identity.py '
                       '--print-version)"')


def seal_the_bundle_it_was_handed(text):
    """Seal the derived-data bundle instead of the copy that goes into the image.

    This is the regression that actually shipped: the seal ran, reported success, and
    sealed the wrong directory, so the image a user downloaded carried whatever Xcode
    left behind -- including no `InfoPlist.strings` at all.
    """
    once(text, SEAL_OF_STAGED_COPY, "the seal of the staged copy")
    return text.replace('"$STAGING_DIR/$APP_NAME.app"', '"$APP_PATH"', 1)


def keep_only_the_explanation(text):
    """Delete the sealing command and leave the paragraph that justifies it.

    The packaging script explains its sealing at length, in prose naming the very
    script it runs. A guard that searches raw text is satisfied by that paragraph, so
    the check itself can go quiet while the file still reads as documented.
    """
    once(text, SEAL_OF_STAGED_COPY, "the seal of the staged copy")
    return text.replace(SEAL_OF_STAGED_COPY, "# " + SEAL_OF_STAGED_COPY, 1)


def seal_after_the_image_is_built(text):
    """Move the sealing to after `hdiutil create`.

    The command is still there and still seals a staged copy, but the image is already
    written by then, so it is made of bytes that were never signed.
    """
    once(text, SEAL_OF_STAGED_COPY, "the seal of the staged copy")
    text = text.replace(SEAL_OF_STAGED_COPY + "\n", "", 1)
    anchor = 'echo "DMG created: $OUTPUT_DMG"\n'
    once(text, anchor, "the line that reports the finished image")
    return text.replace(anchor, SEAL_OF_STAGED_COPY + "\n" + anchor, 1)


def drop_the_image_audit(text):
    """Stop opening the image the packaging job just made.

    The job keeps its checksum self-test, so the pipeline still reports a packaging
    step that ran something and passed.
    """
    # The checksum self-test in the gates job is the first occurrence; the image
    # audit this mutation must reach is the second one, in package-dmg. The
    # first is kept on purpose: that is the "something still ran" the docstring
    # names. Pipeline 1534 proved the old single-occurrence anchor: MR 67 added
    # the self-test line and the battery reported the anchor twice.
    return replace_nth(text, "scripts/dmg-audit.py", "scripts/none.py",
                       2, "the image audit step")


def audit_the_image_against_itself(text):
    """Ask the built bundle what version it is, and require the image to agree.

    This is the shape that let a build stamped 1720 by a stale xcconfig ship from a
    commit that counted 2054: the name, the bundle and the expectation all came from
    the same wrong artifact, so the audit could only ever agree with itself.
    """
    once(text, VERSION_FROM_SOURCE, "the version read from the project")
    return text.replace(
        VERSION_FROM_SOURCE,
        'expected_version="$(/usr/libexec/PlistBuddy -c '
        '\'Print :CFBundleShortVersionString\' '
        '"$DERIVED_DATA_PATH/Build/Products/$CONFIGURATION/MoonlightEnhanced.app/'
        'Contents/Info.plist")"', 1)


MUTATIONS = [
    ("neuter-if", HID, neuter_if, "keyUp release guard is disabled but still worded"),
    ("no-key-cancel", CAPTURE, drop_pending_cancel,
     "a key press no longer cancels a pending modifier-only release", COLLISION_GATE),
    ("space-change-keeps-a-held-key", STREAM_SVC, drop_space_held_release,
     "a Space change releases modifiers but leaves an ordinary key pressed",
     SPACE_HELD_GATE),
    ("press-without-release", NAVIGATION, drop_controller_release,
     "a gamepad press reaches the responder as a press and never as a release",
     NAVIGATION_GATE),
    ("release-as-a-press", NAVIGATION, swallow_controller_release,
     "the release half of a gamepad stroke is delivered as a second press",
     NAVIGATION_GATE),
    ("cache-freed-under-a-draw", VIDEO_RENDERER, stop_frees_the_cache_under_a_draw,
     "stop frees the texture cache while a drawn frame is still using it", AUDIT_GATE),
    ("draw-shares-the-cache-pointer", VIDEO_RENDERER, draw_with_the_shared_pointer,
     "a drawn frame builds textures from the shared cache pointer it does not own", AUDIT_GATE),
    ("oversized-stream-blames-the-gpu", VIDEO_RENDERER, merge_the_two_zero_slot_answers,
     "a stream above the interpolation ceiling is reported as a Mac without the engine",
     VIDEO_GATE),
    ("interpolation-never-reasked", VIDEO_RENDERER, ask_the_engine_the_same_question_again,
     "a refused stream size is re-asked at the same refused size",
     VIDEO_GATE),
    ("stretched-into-a-window", VIDEO_RENDERER, stretch_the_picture_across_the_window,
     "a window of another shape stretches the stream instead of letterboxing it",
     ASPECT_GATE),
    ("scaler-told-to-stretch", VIDEO_RENDERER, hand_the_scaler_the_drawable,
     "MetalFX is handed the drawable, so its output is already out of shape", ASPECT_GATE),
    ("bars-keep-the-previous-frame", VIDEO_RENDERER, leave_the_bars_full_of_the_last_frame,
     "the bars around a letterboxed picture keep whatever the drawable carried",
     ASPECT_GATE),
    ("no-return", HID, no_return, "keyUp guard records without returning"),
    ("drop-release", HID, drop_release,
     "the release spends its record only when it forwards, so the next press reads as owned"),
    ("late-guard", HID, late_guard, "keyUp guard runs after the release is sent"),
    ("commented-guard", HID, commented_guard, "keyUp guard moved into a comment"),
    ("neuter-settings", CAPTURE, neuter_settings, "settings guard is disabled but still worded"),
    ("late-clear", HID, late_clear, "stale record cleared after the press is sent"),
    ("no-record", HID, no_record, "forwarded presses are never recorded"),
    ("record-keys-the-dispatched-code", HID, record_keyed_by_dispatched_code,
     "the held-key record identifies a press by the code it sent, so two Mac"
     " keys that share one Windows code share one record", HELD_IDENTITY_GATE),
    ("late-record", HID, late_record, "the press is recorded after it is sent"),
    ("no-init", HID, no_init, "the held-key set is left nil so records vanish"),
    ("leak-records", HID, leak_records, "the held-key release keeps its records"),
    ("drop-teardown", HID, drop_teardown_release, "session teardown no longer releases held keys"),
    ("drop-uncapture", CAPTURE, drop_uncapture_release, "capture release forgets held keys entirely"),
    ("late-uncapture", CAPTURE, late_uncapture_release, "input admission remains open while owned keys are released"),
    ("bare-predicate", SHORTCUTS, bare_predicate, "the modifier floor is dropped to zero"),
    ("bare-menu-gate", MENU, bare_menu_gate, "the responder gate ignores the floor"),
    ("bare-rule-gate", CAPTURE, bare_rule_gate, "a bare translation rule eats a gameplay key"),
    ("bare-menu-equiv", SHORTCUTS, bare_menu_equivalent, "a bare key becomes a menu key equivalent"),
    ("unmeasured-mfx", DERIVED, unmeasured_mfx, "MetalFX availability falls back to trusting the OS version"),
    ("unmeasured-fi", DERIVED, unmeasured_interpolation, "interpolation claims available without slots"),
    ("unmeasured-sr", DERIVED, unmeasured_scaler, "the scaler ignores an empty scale factor list"),
    ("constant-fi-toggle", VIDEO_RULES, constant_toggle, "the interpolation control ignores the measured capability"),
    ("unmapped-keydown", HID, unmapped_press, "an unmapped press is forwarded as VK 0"),
    ("unmapped-keyup", HID, unmapped_release,
     "an orphan release reaches the host, which lets go of a key it never saw pressed"),
    ("drop-space-row", HID, drop_space_row, "the mapping table loses the space bar"),
    ("duplicate-row", HID, duplicate_w_row, "a physical code is mapped twice so one row wins"),
    ("undocumented-mapping", HID, undocumented_mapping, "a key gap closes without the list saying why"),
    ("leaked-key-event", COLLECTION_VIEW, leak_the_key_event, "a gamepad press leaks its synthesized key event"),
    ("unowned-path-helper", APP_CELL, unowned_path_helper, "a path hands out +1 without saying so"),
    ("hid-manager-outlives", HID, hid_manager_outlives, "the HID manager survives the object its callbacks use"),
    ("display-link-outlives", HID, display_link_outlives,
     "the display link keeps firing into an object that is already gone"),
    ("iookit-rule-blinded", AUDIT, blind_iookit_rule,
     "the rule that counts a registry walk which never returns its iterator"
     " stops counting, so the walk it planted stops tripping it", AUDIT_GATE),
    ("cf-property-rule-blinded", AUDIT, blind_cf_property_rule,
     "the rule that asks who releases a CoreFoundation property stops asking,"
     " so the property it planted stops tripping it", AUDIT_GATE),
    ("pointer-poll-in-one-mode", CONTROLLER_FILE, poll_fires_in_one_mode_only,
     "the gamepad pointer stops answering the moment the app opens a menu or a modal"),
    ("pointer-poll-outlives-its-owner", CONTROLLER_FILE, poll_stopped_nowhere,
     "nothing on a path that can run ends the poll, so it outlives what it polls"),
    ("timer-modes-measured-blind", TIMER_HARNESS, timer_modes_measured_blind,
     "the probe drains the default mode and reports the count as the modal one",
     TIMER_GATE),
    ("observer-reregistered-each-appear", STREAM_SVC, re_register_the_observer_each_pass,
     "a re-shown window registers the same block observer a second time, and nothing can"
     " reach the first one any more", AUDIT_GATE),
    ("observer-token-thrown-away", APPDELEGATE, discard_the_observer_token,
     "a block observer is registered with no token, so -removeObserver: can never withdraw it",
     AUDIT_GATE),
    ("observer-reregistration-unmeasured", OBSERVER_HARNESS, never_hide_the_window,
     "the probe never hides the window, so it never learns that -viewDidAppear is delivered"
     " a second time", OBSERVER_GATE),
    ("observer-lifecycle-rule-blinded", AUDIT, blind_lifecycle_reader,
     "the rule that counts a registration AppKit runs twice stops counting, so the"
     " registration it planted stops tripping it", AUDIT_GATE),
    ("observer-token-rule-blinded", AUDIT, blind_token_reader,
     "the rule that asks whether a registration keeps its token answers yes without looking",
     AUDIT_GATE),
    ("dirty-checkout-guard-never-called", BATTERY_SELF, skip_the_dirty_checkout,
     "the battery defines a guard against writing into somebody's uncommitted work and then"
     " writes anyway", AUDIT_GATE),
    ("cf-owner-stops-releasing-its-link", HID, stop_releasing_the_display_link,
     "the class that owns the display link stops handing it back, and the class that merely"
     " shares the name keeps saying nothing about it", AUDIT_GATE),
    ("cf-class-segments-blinded", AUDIT, blind_class_segment_reader,
     "the rule that asks which class owns a CoreFoundation property can no longer tell a"
     " class apart, so its own planted pair stops being answered", AUDIT_GATE),
    ("stored-reference-credited-to-a-neighbour", AUDIT,
     credit_stored_references_by_file,
     "the credit for a reference an object stores stops asking which class stores it, so"
     " the second owner planted under the same name pays the first owner's debt", AUDIT_GATE),
    ("blind-sweep", ANALYZER, blind_sweep, "an analyzer that did not run reads as clean", ANALYZER_GATE),
    ("accept-new-findings", ANALYZER, accept_new_findings, "a new finding class slips past the baseline", ANALYZER_GATE),
    ("blind-scan-health", L10N, blind_scan_health, "an empty scan reads as a clean tree", L10N_GATE),
    ("at-blind-scan", L10N, at_blind_scan, "the at-quoted call sites go unseen again", L10N_GATE),
    ("grep-scanned", L10N, grep_scanned, "the scan shells out to the host grep dialect", AUDIT_GATE),
    ("recounted-build", PREPARER, recounted_build, "the release tool counts commits its own way"),
    ("believed-shallow", BUILD_SH, believe_shallow, "a shallow clone stamps a build number that is too small"),
    ("promoted-then-committed", PREPARER, forgot_the_amend,
     "a cleared promotion hides the amend the build count forces", PREP_GATE),
    ("notch-consumer-hoards-a-notch", HID_INTERNAL, hoard_a_notch,
     "one scroll event hoards the notches it was given, and a finished gesture never pays them",
     NOTCH_GATE),
    ("pointer-promises-a-pixel", POINTER_FILE, promise_a_pixel,
     "a pointer frame answers a whole pixel for a tenth of one, so the slider's low half lies",
     GAIN_GATE),
    ("wheel-answers-one-notch-for-several", HID_INTERNAL, answer_one_notch,
     "a wheel event carrying three notches answers for one, and the other two never existed",
     CLICK_GATE),
    ("changelog-claims-a-step-the-pipeline-lacks", WORKFLOW, unhook_a_claimed_step,
     "the changelog says a harness is a build step and the workflow does not run it",
     AUDIT_GATE),
    ("changelog-loses-a-whole-round", CHANGELOG, lose_a_round_header,
     "a rewrite takes a round of history out of the changelog and nothing notices",
     AUDIT_GATE),
    ("download-gives-up-on-one-connection", FETCHER, give_up_on_one_connection,
     "one refused connection ends both macOS builds, as it did on the runner",
     AUDIT_GATE),
    ("stick-keeps-only-whole-pixels", POINTER_FILE, truncate_a_stick_frame,
     "a stick held just past the deadzone ships a little over half the travel it asked for",
     EMULATION_GATE),
    ("stick-rate-drafted-into-a-literal", POINTER_FILE, draft_the_emulation_rate,
     "one axis of the emulated pointer stops agreeing with the other about the rate",
     EMULATION_GATE),
    ("stick-counted-in-raw-units", POINTER_FILE, count_the_stick_in_raw_units,
     "the two pointer paths disagree about where stick movement begins",
     EMULATION_GATE),
    ("stick-cursor-drags-a-pointer-it-no-longer-owns", CONTROLLER_FILE,
     drag_the_uncaptured_pointer,
     "the right stick keeps moving the remote cursor after the pointer went back "
     "to the Mac, because the timer never asks", EMULATION_GATE),
    ("stick-timer-owes-the-whole-uncapture", CONTROLLER_FILE,
     bank_the_refused_stick_motion,
     "the gate sits behind the accumulation, so recapture spends every refused "
     "frame as one throw", EMULATION_GATE),
    ("mouse-mode-clicks-ignore-the-forwarding-gate", CONTROLLER_FILE,
     ignore_the_pointer_gate,
     "a gamepad clicks the host after the pointer went back to the Mac, because "
     "the click path never asks", EMULATION_GATE),
    ("click-gate-keeps-the-edge-it-refused", CONTROLLER_FILE,
     gate_the_packet_and_record_the_edge_anyway,
     "the refused press is remembered, so recapture releases a button the host "
     "was never told about", EMULATION_GATE),
    ("uncapture-keeps-a-gamepad-button-down", MOUSE_CAPTURE,
     forget_the_gamepad_button_at_handback,
     "the last moment a gamepad mouse button can be released passes without one",
     EMULATION_GATE),
    ("translation-rule-consumes-a-key-silently", MOUSE_CAPTURE,
     unrecord_the_shortcut_consumption,
     "a rule that sends a shortcut also hands the host a release for a key it "
     "never saw pressed", AUDIT_GATE),
    ("local-action-answer-becomes-key-ownership", MOUSE_CAPTURE,
     unrecord_the_local_action_consumption,
     "whether an action ran is not a claim that the client owns the key release",
     AUDIT_GATE),
    ("baseline-refresh-forgets-why", ANALYZER, forget_the_written_reasons,
     "regenerating the analyzer baseline deletes the reasons a person wrote for it",
     ANALYZER_GATE),
     ("accepted-finding-without-a-why", ANALYZER, explain_any_reason,
      "a tolerated warning nobody read passes as an audited one",
      ANALYZER_GATE),
    ("unwired-gate", WORKFLOW, unplug_gate, "a gate exists that CI never runs"),
    ("upload-action-split-across-versions", WORKFLOW, drift_one_upload_action,
     "one workflow uses two versions of the same upload action", WF_GATE),
    ("translation-rule-clears-a-held-modifier", MOUSE_CAPTURE,
     blanket_release_at_the_translation_rules,
     "a keyboard translation rule releases a modifier the player is holding", SHORTCUT_GATE),
    ("keyup-forgets-the-modifier-its-press-carried", HID,
     release_ignores_the_modifier_its_press_carried,
     "a key release does not carry the modifier byte its press carried"),
    ("held-hotkey-fires-at-autorepeat-rate", MOUSE_CAPTURE,
     hotkey_fires_at_autorepeat_rate,
     "a held hotkey runs its action again for every repeated keyDown AppKit sends"),
    ("naming-an-sdk-the-build-does-not-have", GLASS_CONTAINER,
     naming_an_api_only_the_newest_sdk_declares,
     "a source file names an API the build's SDK does not declare"),
    ("menu-hint-offers-a-word-instead-of-a-key", SHORTCUT_PROFILE,
     menu_hint_offers_a_word,
     "a bound shortcut shows a hint no keyboard can produce"),
    ("stop-without-release", WINDOW_MODES, stop_without_release, "the stream stops while the host still holds a key"),
    ("alert-before-return", WINDOW_MODES, defer_the_keyboard_return_behind_the_alert,
     "the disconnect alert opens while the keyboard is still forwarded to the host"),
    ("swift-debug-condition-gone", PBXPROJ, drop_swift_debug_condition,
     "Debug-only Swift code stops compiling while the Objective-C half keeps calling it"),
    ("matrix-read-while-shut", RENDER_PROBE, read_the_matrix_while_it_is_shut,
     "the capability matrix is certified from a pass in which its section stayed shut"),
    ("pane-keeps-own-rule", VIDEO_PANE, pane_keeps_its_own_rule,
     "the video page recomputes the enhancement rule instead of asking the model"),
    ("unadvertised-section", MENU, unadvertise_section,
     "a submenu stops advertising the section the overlay addresses it by"),
    ("report-drops-what-it-never-measured", REPORT_BUILDER,
     report_drops_what_it_never_measured,
     "the permissions section prints a yes/no and deletes the sentence about its limits"),
    ("report-answers-for-a-capture-api-it-never-calls", REPORT_BUILDER,
     report_answers_for_a_capture_api_it_never_calls,
     "the build starts calling a capture API while the report still says it calls none"),
    ("report-enumerates-the-bus-it-says-it-skipped", REPORT_BUILDER,
     report_enumerates_the_bus_it_says_it_skipped,
     "the report scans the bus while still printing that a report never scans it"),
    ("address-by-title-again", DIAGNOSTICS, address_by_title_again,
     "the submenu lookup compares the words on the item again"),
    ("wrong-section-button", DIAGNOSTICS, point_a_button_at_the_wrong_section,
     "a timeout button pops up another section's submenu"),
    ("second-localization-macro", APPDELEGATE, a_second_localization_macro,
     "a file answers localization for itself instead of the shared macro"),
    ("double-lookup", DIAGNOSTICS, localize_a_localized_string,
     "a translated string is looked up a second time on the way to the screen"),
    ("reworded-log-marker", LOGGER, reword_the_written_marker,
     "the summary Logger.m writes stops carrying the marker the browser folds on"),
    ("fold-on-prose", DIAGNOSTICS, fold_on_prose_again,
     "the log browser folds on a Chinese sentence instead of the marker"),
    ("guessed-pairing-retry", HOSTS_VC, guess_the_retry_from_text,
     "the pairing retry is decided by searching the failure text for words again"),
    ("unanswered-pair-reason", HOSTS_VC, drop_a_reason_from_the_wording,
     "a pairing reason reaches a screen that has no wording for it"),
    ("right-command-left-win", RESOLVER_M, right_command_sends_the_left_win,
     "the right Command key sends the left Win key, so one of the two disappears"),
    ("modifier-vk-drift", RESOLVER_H, a_virtual_key_one_digit_off,
     "a modifier is sent as the virtual key of a different key"),
    ("flags-invent-a-side", RESOLVER_M, the_flags_path_asks_for_the_right_hand,
     "the flags path answers a modifier with a side it cannot know"),
    ("log-row-hidden-from-scan", DIAGNOSTICS, hide_a_row_behind_a_variable,
     "a log row hides its category behind a value no scan can read", L10N_GATE),
    ("localizer-called-with-one-argument", DIAGNOSTICS, call_the_localizer_with_one_argument,
     "a two-argument localizer macro is invoked with one argument, which the "
     "preprocessor refuses", L10N_GATE),
    ("modifier-release-forgets-the-tracker", HID, release_modifiers_without_clearing_the_tracker,
     "all modifiers are released on the host while the tracker still claims they are held"),
    ("panel-reverts-to-its-own-vibrancy", DIAGNOSTICS, give_the_log_panel_its_own_vibrancy,
     "a stream panel goes back to drawing the pre-glass vibrancy material", LIQUID_GATE),
    ("glass-never-told-it-must-answer", GLASS_CONTAINER, glass_is_never_told_it_must_answer,
     "a control asks its glass to answer interaction and the glass is never told",
     OVERLAY_GATE),
    ("shortcut-releases-held-modifier", HID, release_a_modifier_the_player_is_holding,
     "a synthetic shortcut releases a modifier the player is still holding", SHORTCUT_GATE),
    ("record-no-modifier-behind-the-door", HID, record_no_modifier_behind_the_door,
     "a modifier pressed while input forwarding is off is never recorded",
     SHORTCUT_GATE),
    ("uncapture-leaves-host-modifiers", CAPTURE,
     uncapture_leaves_the_host_holding_modifiers,
     "capture release returns keys and buttons but leaves the host holding "
     "modifiers", AUDIT_GATE),
    ("recapture-loses-a-held-modifier", HID, recapture_loses_a_modifier_still_held,
     "capture release clears a hold the player's finger never left",
     SHORTCUT_GATE),
    ("membership-exceptions-attached-to-a-target", PBXPROJ, membership_becomes_effective,
     "a synchronized group joins the target and its exceptions begin excluding real files"),
    ("aggregate-drops-a-ci-audit", AUDIT, aggregate_stops_running_an_audit,
     "the local aggregate stops running an audit that CI still runs"),
    ("header-names-a-type-it-cannot-see", INTERNAL, header_blind_to_its_type,
     "a property names a first-party class that its own imports cannot see"),
    ("xcrun-assumed-present", TOOLCHAIN, xcrun_assumed_present,
     "a host with no xcrun gets a traceback instead of an answer"),
    ("pat-rule-stops-matching-its-token", CRED_SCAN, pat_rule_stops_matching,
     "a credential rule no longer matches the credential it is named for",
     CRED_GATE),
    ("prescreen-drops-a-credential-family", CRED_SCAN,
     prescreen_drops_a_family,
     "the byte prescreen skips a family before any rule can see it", CRED_GATE),
    ("credential-report-quotes-the-secret", CRED_SCAN,
     report_prints_the_whole_value,
     "the scan copies a whole credential into its own report", CRED_GATE),
    ("password-rule-narrows-away-the-shipped-name", CRED_SCAN,
     password_rule_narrows_away_the_shipped_name,
     "the hardcoded-credential rule no longer matches the identifier shape that shipped", CRED_GATE),
    ("history-exemption-leaks-into-the-tree", CRED_SCAN,
     history_exemption_leaks_into_the_tree,
     "a historical exemption excuses the same value in the live tree", CRED_GATE),
    ("credential-scan-dropped-from-ci", WORKFLOW, credential_step_dropped_from_ci,
     "CI stops running the credential scan while the aggregate still does",
     AUDIT_GATE),
    ("shift-release-reads-the-family-bit", HID,
     shift_pair_falls_back_to_the_family_bit,
     "a released shift stays held because its twin still holds the family bit",
     PAIR_GATE),
    ("shift-halves-swapped-in-the-table", HID, the_shift_halves_are_swapped,
     "left shift is recorded as right shift, so its release never lands",
     PAIR_GATE),
    ("held-modifier-pair-step-dropped-from-ci", WORKFLOW,
     pair_step_dropped_from_ci,
     "CI stops running the held-modifier pair harness while the aggregate does",
     AUDIT_GATE),
    ("retired-mouse-strategy-offered-again", DERIVED, offer_the_retired_strategy_again,
     "the picker offers the strategy whose label said HID and whose effect switched CoreHID off",
     AUDIT_GATE),
    ("unconfigured-host-stranded-on-the-retired-mode", DERIVED, strand_an_unconfigured_host,
     "a host nobody configured lands in the mode that strands a locked pointer (issue 24)",
     AUDIT_GATE),
    ("core-hid-failure-names-a-replacement-again", HID, name_a_sender_that_was_never_seen,
     "a driver failure reports a sender that nothing observed delivering motion", AUDIT_GATE),
    ("relative-sender-never-credited", HID, uncredit_the_sender_that_sent,
     "the line that says who moved the pointer stops being written by who moved it",
     AUDIT_GATE),
    ("sender-credited-before-the-motion-survives", POINTER_FILE,
     credit_the_sender_on_the_way_in,
     "a pointer event that is dropped downstream still credits the AppKit path",
     AUDIT_GATE),
    ("strings-table-promises-a-path-again", EN_STRINGS, promise_a_path_the_sender_never_took,
     "the row that names a sender nobody credits comes back word for word", AUDIT_GATE),
    ("generated-header-name-drifts", PBXPROJ, drift_the_pinned_header_name,
     "the product rename moves the header the Swift compiler emits, and 17 imports break",
     AUDIT_GATE),
    ("generated-header-pin-dropped", PBXPROJ, drop_the_pinned_header_name,
     "the pin disappears, so a clean derived data path dies in twenty-four seconds",
     AUDIT_GATE),
    ("binary-name-spelled-into-a-consumer", RENDER_PROBE, spell_the_binary_name_again,
     "the probe looks for a binary the product rename stopped producing (issue 41's tail)",
     AUDIT_GATE),    ("settings-page-closes-over-an-open-capture", SETTINGS_PAGE,
     close_the_page_over_an_open_capture,
     "the settings page is torn down with a shortcut capture still open"),
    ("settings-capture-monitor-keeps-recording", CAPTURE_SHEET,
     the_capture_monitor_keeps_recording,
     "an ended shortcut capture still answers keys because the monitor kept one handler"),
    ("settings-capture-monitor-held-by-the-view", CAPTURE_SHEET,
     the_view_holds_the_monitor_again,
     "a capture sheet holds its app-level key monitor token in its own storage again"),
    ("discovery-browser-owned-its-owner-again", MDNS,
     the_browser_kept_its_owner_again,
     "the discovery stack and the page behind it are kept alive by their own callback"),
    ("box-art-manager-owned-its-page-again", ASSET_MANAGER,
     the_box_art_kept_its_page_again,
     "the apps page is kept alive forever by the manager that reports artwork to it"),
    ("stream-controller-nil-drop-removed", STREAM_SVC,
     the_stream_stops_letting_go_of_its_controller,
     "the line that made a strong delegate safe to hold is gone, and the excuse with it"),
    ("helper-plist-traps-instead-of-reporting", MICROPHONE,
     the_helper_plist_traps_again,
     "a try! comes back to the path that installs the privileged helper"),
    ("dmg-sealed-the-bundle-it-was-handed", PACKAGER,
     seal_the_bundle_it_was_handed,
     "the image is made of bytes sealed somewhere else, so the download carries no signature "
     "over its own resources"),
    ("dmg-kept-only-the-comment-about-sealing", PACKAGER,
     keep_only_the_explanation,
     "the seal is gone but the paragraph naming it stays, so a text search still reads as "
     "compliance"),
    ("dmg-sealed-after-the-image-was-written", PACKAGER,
     seal_after_the_image_is_built,
     "the seal runs, reports success, and lands on bytes the image never contained"),
    ("packaging-job-stopped-opening-its-image", TRUTH_CI,
     drop_the_image_audit,
     "the source of truth ships a disk image nothing ever read"),
    ("image-audit-asked-the-image-its-own-version", TRUTH_CI,
     audit_the_image_against_itself,
     "the expected version comes out of the artifact being graded, so any artifact passes"),

]


# Every mutation below is planted by rewriting a real file in this checkout. The battery
# restores what it read, so an uncommitted edit inside a file it is about to mutate is not
# destroyed by the restore -- but it is indistinguishable from a mutation that is still in
# place if the process dies between the two writes, and a signal landing inside the restore
# leaves a tree nobody can read as either the shipped source or their own work. The check
# below asks git, before the first write, whether any file the battery is about to edit
# already differs from HEAD.
#
# This is not a hypothetical defence. A run stopped part way through this battery left a
# planted mutation in `HIDSupport.m` -- the record of a forwarded key press sitting after
# the dispatch instead of before it -- on a file that also carried an uncommitted edit, and
# nothing in the tree said which of the two wrote what. Earlier, an uncommitted fix was
# found gone after a gate had run over the same checkout. Where the write comes from, the
# answer is the same: do not start a write into a checkout somebody is standing in.
def dirty_among(paths, porcelain):
    """Which of `paths` the checkout already has changes in.

    `porcelain` is `git status --porcelain=v1` output. The format names the path after a
    two-character status and a space, and a rename names both sides separated by ` -> `,
    so the side that exists now is the one that matters.
    """
    named = {os.path.realpath(path) for path in paths}
    dirty = set()
    for line in porcelain.splitlines():
        if len(line) < 4:
            continue
        candidate = line[3:].split(" -> ")[-1].strip().strip('"')
        if os.path.realpath(os.path.join(root, candidate)) in named:
            dirty.add(candidate)
    return sorted(dirty)


def refuse_a_dirty_checkout(paths):
    """Stop the battery before its first write if the files it edits are already changed."""
    if "--allow-dirty" in sys.argv:
        print("--allow-dirty: planting mutations into a checkout with uncommitted changes")
        return
    listing = subprocess.run(["git", "status", "--porcelain=v1", "--"] + list(paths),
                             capture_output=True, text=True, cwd=root)
    if listing.returncode != 0:
        print("the battery cannot ask git whether the checkout is clean: "
              + (listing.stdout + listing.stderr).strip()[-300:])
        sys.exit(1)
    dirty = dirty_among(paths, listing.stdout)
    if dirty:
        print("these files carry changes the battery has not seen committed, so a planted")
        print("mutation would be indistinguishable from somebody's work:")
        for name in dirty:
            print("        %s" % name)
        print("commit or stash them first, or pass --allow-dirty if you are the one")
        print("watching the terminal and nothing else writes into this checkout.")
        sys.exit(1)


def gate_failed(gate):
    # A gate that runs the battery as one of its own checks has to be told not to
    # ask back, which is what the flags carried with each gate are for.

    # True and False are verdicts. None is the answer a boolean cannot carry: a gate
    # that reached for a clang and macOS SDK pair and found none has not read the
    # source at all, and a battery that counted that as a caught mutation was printing
    # 128 proofs on a runner that had made none -- a green that meant the environment
    # had answered instead of the assertion. The sentence is apple_toolchain's own, not
    # a phrase invented here, so the tool that refuses is the tool that is read.
    # A probe that failed to compile is the same shape of non-answer: the harness could
    # not build the thing that would have exercised the assertion, so it says so with
    # PROBE_BUILD_FAILED_MESSAGE. Grading that as "caught" would reward a broken toolchain.
    script, extra_args = gate
    proc = subprocess.run([sys.executable, script] + list(extra_args),
                          capture_output=True, text=True, cwd=root)
    outcome = proc.stdout + proc.stderr
    # The aggregate says out loud which self-proofs it excused; the run says how
    # many it heard. A trim that never fired would otherwise look identical to a
    # trim that fired forty times, and the ceiling question turns on that count.
    global SELF_PROOFS_EXCUSED
    SELF_PROOFS_EXCUSED += outcome.count(battery_scope.EXCUSED_LINE)
    if proc.returncode != 0 and NO_TOOLCHAIN_MESSAGE in outcome:
        return None, [line for line in outcome.splitlines()
                      if NO_TOOLCHAIN_MESSAGE in line]
    if proc.returncode != 0 and PROBE_BUILD_FAILED_MESSAGE in outcome:
        # Carry the compiler's own lines too. A probe that failed to build is usually
        # the battery's fault -- a mutation that names a local which does not exist
        # where it lands -- and without the `error:` line the report says only that
        # nothing was measured, which is the sentence that sent somebody hunting for a
        # broken toolchain. The harness prints the sentinel first and the compiler
        # output after it, so the lines that follow the sentinel belong to it.
        lines = outcome.splitlines()
        detail = [line for line in lines
                  if PROBE_BUILD_FAILED_MESSAGE in line or " error: " in " %s " % line]
        return None, detail
    detail = [line for line in outcome.splitlines() if "FAIL" in line]
    return proc.returncode != 0, detail


def main():
    # CI consumes a pipe, not a terminal. Keep each progress line visible.
    sys.stdout.reconfigure(line_buffering=True)
    keep = None
    if "--keep-broken" in sys.argv:
        keep = sys.argv[sys.argv.index("--keep-broken") + 1]
    if "--no-audit-recursion" in sys.argv:
        print("(audit recursion suppressed: this run was started by the audit)")

    refuse_a_dirty_checkout(sorted({entry[1] for entry in MUTATIONS}))

    original = {entry[1]: open(entry[1], encoding="utf-8").read()
                for entry in MUTATIONS}
    missed = []
    unapplied = []
    unproved = []

    # A planted mutation lives in the real file for as long as the gate reads it.
    # The restore below runs in a finally, which covers an exception inside the
    # gate but not a signal: Ctrl+C on this terminal, or the SIGTERM a cancelled
    # CI job delivers, lands wherever it lands, and a second one can land inside
    # the restore itself. The result is a source tree that still carries the
    # defect the battery planted, and the next person to read it -- or to run the
    # audit, or to commit it -- is looking at a regression that never existed.
    # That is not hypothetical: one interrupted audit here left a moved
    # removeObject: call in the keyboard state machine, four keyboard scenarios
    # read as broken, and the audit's own release-path rule reported nothing.
    #
    # So signals are held rather than acted on while a file is dirty, every dirty
    # file is tracked, and the tree is put back before this process leaves, by
    # whichever of the three paths takes it there.
    pending = {}

    def restore_pending(report=True):
        while pending:
            path, text = pending.popitem()
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(text)
        # The cost is reported here, and not only in the summary below, because the
        # handler re-raises with the default disposition: a job that is cancelled or
        # timed out dies on that signal and `atexit` never runs. Reporting only in the
        # summary would make the total unreachable for exactly the long run whose total
        # is the reason this job was changed. The gate that watches this handler runs
        # the body against its own child with its own `restore_pending`, so adding the
        # call here -- rather than to the handler -- keeps that harness unchanged.
        # `report=False` is the orderly path, which prints its total after the verdict
        # count instead of here; one run still gets exactly one total either way.
        if report:
            report_cost()

    def restore_and_return(signum, frame):
        # Block all three while the tree goes back. The failure this whole
        # block exists for is the second interrupt landing inside the restore,
        # so the restore must not be interruptible. Waiting for the gate to
        # finish first would be safe and useless: a gate here can be the whole
        # audit, and nobody wants a Ctrl+C that answers twenty minutes later.
        signal.pthread_sigmask(signal.SIG_BLOCK,
                               {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})
        restore_pending()
        # Then end the way the terminal asked, with the tree whole.
        # The re-raise only lands if the signal is unmasked first: a signal still
        # blocked when os.kill delivers it stays pending forever, the handler
        # returns, and the process walks on with the tree restored and the stop
        # never honoured -- a Ctrl+C that reads as ignored. That is shown by
        # scripts/battery-interrupt-tests.py, which runs this body in a child and
        # times it; its negative control deletes the unblock below and gets a
        # child that outlives its own goodbye. Unblocking after the restore also
        # re-delivers a signal that arrived during the plant, so an interrupt is
        # honoured whichever side of the restore it landed on.
        signal.pthread_sigmask(signal.SIG_UNBLOCK,
                               {signal.SIGINT, signal.SIGTERM, signal.SIGHUP})
        signal.signal(signum, signal.SIG_DFL)
        os.kill(os.getpid(), signum)

    displaced = {}
    for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        try:
            displaced[signum] = signal.signal(signum, restore_and_return)
        except (OSError, ValueError):
            pass
    atexit.register(restore_pending)

    # The job has to report its own cost. Without this the only timing evidence
    # is the per-case TIME lines, so a run that overran its timeout left nobody
    # able to say how far over, and the next attempt guessed again.
    global RUN_STARTED
    RUN_STARTED = time.monotonic()

    try:
        for entry in MUTATIONS:
            name, path, mutate, note = entry[:4]
            gate = entry[4] if len(entry) > 4 else AUDIT_GATE
            # Evaluate the mutation before the file is opened. `open(path, "w")`
            # truncates the moment it is called, and `write(mutate(...))` evaluates
            # the file name first, so a mutation that raises part way through used to
            # leave the real source empty -- which is how a green-looking battery run
            # once took the video pane apart and left the tree unable to compile.
            try:
                mutated = mutate(original[path])
            except SystemExit as anchor:
                # The anchor is the battery's claim about where the source says what
                # it says. When the source moves and the anchor does not, the mutation
                # cannot be planted: that is neither a gate that caught a regression
                # nor a gate that let one through, it is evidence that stopped
                # existing. It used to leave through SystemExit, which destroyed the
                # verdict for every mutation after it -- a hundred and three proofs
                # were thrown away because one anchor was stale, and the aggregate
                # called the whole run "no verdict reported". Name it, count it apart,
                # and go on proving the rest.
                print("ANCHOR  %-18s %s" % (name, str(anchor).strip()))
                unapplied.append(name)
                # Kept in the module tally too, so a run that stops early can tell
                # "anchor gone" apart from "never reached" instead of under-reporting
                # the cases it did settle.
                UNAPPLIED_NAMES.append(name)
                continue
            pending[path] = original[path]
            os.environ[battery_scope.MUTATED_ENVIRONMENT_VARIABLE] = os.path.relpath(path, root)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(mutated)
            started = time.monotonic()
            print("RUN     %s (%s)" % (name, os.path.basename(gate[0])), flush=True)
            try:
                failed, detail = gate_failed(gate)
            finally:
                # A signal that lands while a mutation is planted runs the restore below,
                # and the restore empties the table on its way out. By the time the frame
                # unwinds here the tree is already back the way it was, so this has to
                # notice that rather than insist on a key somebody else just restored --
                # a cancelled CI job used to end in a traceback after a clean restore.
                text = pending.pop(path, None)
                if text is not None:
                    with open(path, "w", encoding="utf-8") as handle:
                        handle.write(text)
            elapsed = time.monotonic() - started
            print("TIME    %s %.2fs" % (name, elapsed), flush=True)
            # Sorted by the judge, not by the mutation's name, because the two
            # halves of the battery have different cost shapes and a single mean
            # over both hid which half the ceiling was actually being spent on.
            if os.path.basename(gate[0]) == "constraints-audit.py":
                AGGREGATE_SECONDS.append(elapsed)
            else:
                LIGHT_SECONDS.append(elapsed)
            if failed is None:
                # The gate reached for a compiler this host does not have. Counting that
                # either way would be a lie -- as a proof, because nothing was tested, and
                # as a miss, because nothing in the tree caused it -- so it is named apart
                # and the summary says how many proofs this host was unable to make.
                unproved.append(name)
                print("UNPROVED %-18s %s" % (name, note))
                # Unproved proofs are rare, so every line the gate gave is worth printing,
                # and a compiler diagnostic truncated at the path is no diagnostic at all.
                for line in detail:
                    print("        %s" % line.strip()[:400])
                continue
            caught = "CAUGHT " if failed else "MISSED "
            print("%s %-18s %s" % (caught, name, note))
            if failed and detail:
                print("        %s" % detail[0].strip()[:160])
            if not failed:
                missed.append(name)
    finally:
        os.environ.pop(battery_scope.MUTATED_ENVIRONMENT_VARIABLE, None)
        # The orderly path defers its own total to just after the verdict count.
        restore_pending(False)
        for signum, handler in displaced.items():
            signal.signal(signum, handler)

    print("\n%d/%d mutations caught"
          % (len(MUTATIONS) - len(missed) - len(unapplied) - len(unproved),
             len(MUTATIONS)), flush=True)
    # The cost of the run, split by the two shapes of judge, because the ceiling is
    # a question about the aggregate half and a single mean over both hid that. The
    # excuse count is here for the same reason: without it a trim that never fired
    # and a trim that fired a hundred times print the same total.
    # One call, because the same function already fired from the restore path if the
    # run was interrupted, and two totals for one run would be a worse report.
    report_cost()
    if missed:
        print("assertions that a real regression would slip past: %s" % ", ".join(missed))
    if unapplied:
        print("mutations whose anchor is gone, so nothing was proved either way: %s"
              % ", ".join(unapplied))
    if unproved:
        print("mutations this host could not test at all, %d of them, because the gate that"
              " judges each one asked for a clang and macOS SDK pair that is not here: %s"
              % (len(unproved), ", ".join(unproved)))
    if keep:
        for entry in MUTATIONS:
            name, path, mutate = entry[0], entry[1], entry[2]
            if name == keep:
                with open(path, "w", encoding="utf-8") as handle:
                    handle.write(mutate(original[path]))
                print("left %s applied for manual inspection" % name)
    return 1 if missed or unapplied else 0


if __name__ == "__main__":
    sys.exit(main())
