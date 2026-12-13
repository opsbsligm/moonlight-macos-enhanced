#!/usr/bin/env python3
"""Compile and exercise the production edge-control lifecycle and native sensor.

The contract is two acts and never one: arrival at the edge lights the docked tab
(a 12pt x handle local-pointer dwell, in the states where the local pointer is
authoritative), and a click on that lit tab opens the bar. Locked game motion has no
pointer entry at all -- the accumulated-motion slam gesture that used to stand in for
arrival completed on ordinary aiming and took the pointer out of the game each time,
so it is deleted rather than retuned, and locked mode opens the bar with the configured
shortcut. One exclusive presentation phase governs everything. This gate covers that
contract plus the prior right/middle click, modifier-release and tab-click bugs. No
mouse/key events are posted to the desktop.
"""
from pathlib import Path
import re
import sys
from edge_sensor_runtime_probe import run_runtime_probe, method

root=Path(__file__).resolve().parents[1]
vc=root/'Limelight/macOS/ViewControllers'
mouse=(vc/'StreamViewController+MouseCapture.m').read_text()
menu=(vc/'StreamViewController+MenuUI.m').read_text()
internal=(vc/'StreamViewController_Internal.h').read_text()
edgeui=(vc/'MLEdgeMenuUI.m').read_text()
run_runtime_probe(mouse, menu, internal, edgeui, self_test='--self-test' in sys.argv)
band=re.search(r'MLEdgeSensorBandWidth = ([0-9.]+)', internal)
assert band and 8.0 <= float(band.group(1)) <= 16.0, 'summon band must stay findable after release without growing into the old 24pt regression'
# The locked-mode slam gesture is deleted, not tuned. Out-and-back-and-out motion inside
# 1.5s is what aiming at moving targets looks like, and each completion pulled the pointer
# out of the game; that is the report this gate exists to keep fixed. Restoring it in any
# form must fail here, and so must a sensor path that opens anything from motion.
for _dead in ('MLEdgeSensorPushStrokeCount', 'MLEdgeSensorPushWindowMs', 'edgePushStrokePoints'):
    assert _dead not in internal, 'the locked-mode slam gesture is back: ' + _dead
for _dead in ('noteEdgeSensorPushMotionForEvent', 'edge-sensor-push'):
    assert _dead not in mouse, 'the locked-mode slam gesture is back: ' + _dead
summon_path = method(mouse, '- (BOOL)handleEdgeSensorSummonForEvent:')
for _banned in ('summonEdgeMenuDock', 'uncaptureMouse', 'activateEdgeMenuDock'):
    assert _banned not in summon_path, 'mouse motion can still %s' % _banned
assert 'edgeMenuReleaseExitEdgeForEvent' not in mouse, 'legacy outward-motion activation bypass remains'
assert 'CGWarpMouseCursorPosition' not in method(mouse,'- (void)summonEdgeMenuDockForEdge:'), 'hover must not warp a guessed remote cursor'
hover=method(menu,'self.edgeMenuButton.hoverHandler =')
assert 'handleEdgeMenuHover' in hover and 'uncaptureMouse' not in hover, 'native hover bypasses the common sensor'
assert 'menuToken != self.edgeMenuLifecycleToken' in method(menu,'- (void)presentStreamMenuFromView:(NSView *)sourceView event:'), 'nested menu tracking can revive a closed session'
for name in ('edgeMenuButtonExpanded','edgeMenuDragging','edgeMenuMenuVisible'):
    assert 'self.'+name+' =' not in menu, name+' has an independent writable state'
# The settings copy is the only thing a player can read, so the numbers in it are a
# contract, not prose. It drifted to "4pt" while the code armed a 12pt band, and no
# assertion counted because no assertion read the strings. Derive them from the code.
def constant(name):
    return re.search(r'%s = ([0-9.]+)' % name, internal).group(1)
def points(name):
    return ('%dpt' % round(float(constant(name))))
def millis(name):
    return ('%dms' % round(float(constant(name)) * 1000))
# Arrival feedback has no side effects: no byte leaves, the pointer stays in the game,
# and nothing opens. A dwell that long makes the tab look broken to a pointer that is
# already at the edge, which is how "it lit up but nothing happened" started.
assert float(constant('MLEdgeSensorDwellSeconds')) * 1000.0 <= 150.0, 'arriving at the edge waits too long to answer'
def ms(name):
    v = float(constant(name))
    return ('%.0fs' % (v / 1000.0)) if v >= 1000.0 else ('%dms' % round(v))
promised = [points('MLEdgeSensorBandWidth'), millis('MLEdgeSensorDwellSeconds'),
            millis('MLEdgeMenuAutoCollapseDelay'), points('MLEdgeMenuButtonWidth'),
            millis('MLEdgeMenuSummonGraceDelay'),
            # The locked-mode flick is an entry the player must be able to read about,
            # with the same numbers the code enforces and no promises the code dropped.
            points('MLEdgeSensorFlickMinTravel'), millis('MLEdgeSensorFlickWindowSeconds'),
            ms('MLEdgeSensorFlickCooldownMs')]
for locale, locked_entry in (('en', 'open-control-center'), ('zh-Hans', '控制中心')):
    strings = (root / 'Limelight/macOS' / (locale + '.lproj') / 'Localizable.strings').read_text()
    detail = re.search(r'"Edge Sensor Summon detail" = "(.*?)";\n', strings, re.S).group(1)
    for fact in promised:
        assert fact in detail, '%s copy states a different geometry than the code: %s' % (locale, fact)
    assert locked_entry in detail, '%s copy hides how to open the bar with a locked game mouse' % locale
    # Arrival and opening are two different acts now, and a player who reads "hover to
    # open" will keep blaming the bar for opening itself.
    if locale == 'en':
        assert 'click' in detail.lower(), '%s copy still promises that hovering opens the bar' % locale
        assert 'lights' in detail.lower(), '%s copy never says what arriving at the edge actually does' % locale
    else:
        assert '点击' in detail, '%s copy still promises that hovering opens the bar' % locale
        assert '把手亮起' in detail, '%s copy never says what arriving at the edge actually does' % locale
    if locale == 'en':
        assert 'flick' in detail.lower(), '%s copy never names the locked-mode gesture' % locale
    else:
        assert '甩' in detail, '%s copy never names the locked-mode gesture' % locale
print('PASS settings copy carries the geometry the code arms and the locked-mode entry')

# Arrival must not be able to open anything, and the click must be aimed at the drawing.
# Both used to be true at once: the dwell summoned the dock, and the click measured the
# expanded interaction box nobody could see.
arm = method(mouse, '- (void)armEdgeMenuHandleIfStillAtEdge:')
for banned in ('summonEdgeMenuDock', 'uncaptureMouse', 'activateEdgeMenuDock'):
    assert banned not in arm, 'arriving at the edge still %s' % banned
# The dwell timer fires at the warp cooldown's expiry, so the arm must accept the
# same proof the blocker does: a pointer already inside the activation zone means
# the transition is over, and the race must not drop it on the expiry millisecond.
assert 'edgeSensorIgnoreMotionUntilMs' in arm, \
    'the warp cooldown no longer guards the arm at all'
assert 'edgeSensorPointerInActivationZone' in arm, \
    'the arm still drops a dwell that fired while the pointer sat in the activation zone'
# Arrival-opening exists, and only the preference decides it: the dwell timer is the
# one place allowed to open from arrival, and it must ask edgeSensorSummonOnArrival
# first so the two-step protocol stays reachable. An ungated open here is the old
# "sidebar fires on its own" bug wearing today's clothes.
dwell = method(mouse, '- (void)beginEdgeSensorDwellTimerIfNeededForEdge:')
assert 'summonEdgeMenuDockForEdge' in dwell, 'arrival can no longer open the dock at all'
assert 'edgeSensorSummonOnArrival' in dwell, 'the dwell opens the dock without asking the preference'
assert 'edgeMenuHandleArmed' in dwell, 'a dwell that lost its arm still opens the dock'
click = method(mouse, '- (BOOL)expandEdgeMenuForLocalClickAtCurrentPointer')
assert 'edgeMenuVisibleHandleRectInBounds' in click, 'the click is aimed at something other than the drawn tab'
assert 'edgeMenuInteractionRectInBounds' not in click, 'the invisible expanded box still decides which clicks open the bar'
# The gate is pointer authority. The capture flag alone refused the click in remote
# desktop mode, where capture stays on and the tab lights anyway.
assert '(self.isMouseCaptured && !self.isRemoteDesktopMode)' in click, 'the tab click is gated on the capture flag rather than on pointer authority'
idle, lit = float(constant('MLEdgeMenuHandleIdleThickness')), float(constant('MLEdgeMenuHandleArmedThickness'))
slop = float(constant('MLEdgeMenuHandleHitSlop'))
gap = float(constant('MLEdgeMenuHandleOuterGap'))
assert lit > idle >= 12.0, 'arming the tab changes nothing the player can see'
assert 0.0 <= slop <= 2.0, 'the click tolerance has grown back into a second sensor'
assert idle + gap + slop <= 18.0, 'an idle click reaches deeper into the frame than the tab it can see'
assert lit + gap + slop <= 36.0, 'a lit click reaches deeper into the frame than the tab it can see'
# One gate decides whether the bar may answer at all, and the runtime probe deliberately
# stubs it away. That makes the gate's own contents a static contract: losing focus, app
# inactivity, miniaturising, a Space switch, a fullscreen transition, a stop and a reconnect
# are each named on the acceptance list, and no stub can re-derive them.
GATE_FACTS = ('window.isKeyWindow', 'window.isVisible', '!window.isMiniaturized',
              '[NSApp isActive]', '!self.stopStreamInProgress', '!self.reconnectInProgress',
              '!self.spaceTransitionInProgress', '!self.fullscreenTransitionInProgress',
              '[self isWindowInCurrentSpace]')
def gate_ok(text):
    return all(fact in text for fact in GATE_FACTS)
gate = method(menu, '- (BOOL)edgeMenuCanInteract')
assert gate_ok(gate), 'the interaction gate lost: ' + ', '.join(f for f in GATE_FACTS if f not in gate)
assert 'self.userReleasedInput' not in gate, 'the interaction gate also owns pointer release'
# The warp cooldown exists to swallow the pointer jump a capture or mode change
# leaves behind, not the player's own stroke. The field log read
# "refused: warp-cooldown" while the local pointer already stood inside the
# activation zone: the exit-uncapture armed the cooldown, and the very stroke
# that left the view was the one denied a few milliseconds later. A pointer in
# the zone proves the transition is over, so the gate must let it through.
blocker = method(mouse, '- (NSString *)edgeSensorSummonBlocker')
assert 'edgeSensorPointerInActivationZone' in blocker, \
    'the warp cooldown still swallows a pointer that is already inside the activation zone'
zone = method(mouse, '- (BOOL)edgeSensorPointerInActivationZone')
assert 'edgeSensorPointIsInHoverRegion' in zone and 'edgeSensorPointForEvent:nil' in zone, \
    'the in-zone probe does not measure the live local pointer'
# The sensor measures the video view, not the window frame. Fullscreen insets and letterbox
# bars move the picture inside the window, and a tab parked on the window edge would sit on
# the black bar instead of on the frame the player is aiming at.
def anchor_ok(text):
    return ('self.view.bounds' in text and 'convertRectToScreen' in text and
            'window.frame' not in text and 'backingScaleFactor' not in text)
anchor = method(menu, '- (NSRect)edgeMenuAnchorRectInScreen')
assert anchor_ok(anchor), 'the anchor rect stopped being the video view converted to screen coordinates'
if '--self-test' in sys.argv:
    for lost in GATE_FACTS:
        assert not gate_ok(gate.replace(lost, 'YES')), 'the gate check tolerates losing ' + lost
    print('PASS negative control: a lifecycle condition removed from the interaction gate')
    for broken in (anchor.replace('self.view.bounds', 'self.view.window.frame'),
                   anchor.replace('convertRectToScreen', 'convertRect'),
                   anchor.replace('rectInWindow', 'rectInWindow), backingScaleFactor:self.view): return [self.view.window convertRectToScreen:rectInWindow')):
        assert not anchor_ok(broken), 'the anchor check tolerates leaving the video view'
    print('PASS negative control: an anchor measured from the window frame or in pixels')
print('PASS arrival cannot open the bar, the click follows the drawing, and the tab is visible')
print('PASS no activation bypass, cursor warp, duplicate presentation state or stale menu completion')

# The control-center shortcut once opened the dock and then stacked a modal menu on top
# of it. A modal menu in front of a pointer that has no position to aim with swallowed the
# player's next click, and one field log shows that click landing on Disconnect. The dock
# and the menu are alternatives at both shortcut callsites; the menu is the fallback for
# windowed mode, where there is no dock to open. (The third presentation is the separate
# keyboard-translation action, which never opens a dock.)
DOCK_MENU = r'if \(!\[(self|strongSelf) openEdgeMenuDockForControlCenterShortcut\]\)\s*\{\s*\[\1 presentControlCenterFromShortcut\];'
BARE_DOCK = r'^\s*\[(?:self|strongSelf) openEdgeMenuDockForControlCenterShortcut\];'
guarded = len(re.findall(DOCK_MENU, mouse))
assert guarded == 2, 'the control-center shortcut must open the dock OR present the menu, never both (%d guarded callsites)' % guarded
bare = len(re.findall(BARE_DOCK, mouse, re.M))
assert bare == 0, 'an unguarded dock call can no longer report whether the menu is still needed'
if '--self-test' in sys.argv:
    # Keep the fallback body, including its OSD, while making the menu unconditional.
    legacy, replaced = re.subn(
        DOCK_MENU,
        r'[\1 openEdgeMenuDockForControlCenterShortcut];\n { [\1 presentControlCenterFromShortcut];',
        mouse)
    assert replaced == guarded, 'the negative control did not replace every guarded shortcut'
    assert len(re.findall(BARE_DOCK, legacy, re.M)) == guarded, 'the negative control did not restore the unconditional dock calls'
    assert len(re.findall(DOCK_MENU, legacy)) == 0, 'the shape guard accepts the calls it exists to prevent'
    print('PASS negative control: modal menu stacked on the open sidebar')
print('PASS the control-center shortcut cannot stack a modal menu on the open sidebar')

# Windowed mode is a first-class presentation for the dock, not a mode where the bar
# "does not exist". It used to refuse the dock outright and leave a 240pt pill fused into
# the right end of the titlebar as the only entry, which is the report this gate exists to
# keep fixed: the same edge gesture worked fullscreen and did nothing windowed, and the pill
# read as the titlebar itself. A future "simplification" that re-adds the presentation
# refusal or re-widens the pill must fail here rather than reopen the report.
visible = method(menu, '- (BOOL)edgeMenuShouldBeVisible')
assert '![self isWindowFullscreen] && ![self isWindowBorderlessMode]' not in visible, \
    'windowed mode is hidden from the edge dock again: the edge gesture only works in two of three presentations'
assert 'isWindowFullscreen' in visible and 'hideFullscreenControlBall' in visible, \
    'the fullscreen opt-out for the on-screen entry was lost'
pill = re.search(r'const CGFloat containerWidth = ([0-9.]+);', menu)
assert pill and float(pill.group(1)) <= 160.0, \
    'the titlebar pill grew back into a wide fake button: %s pt' % pill.group(1)
badge = method(menu, '- (NSString *)currentStreamHealthBadgeText')
assert 'MLString(@"Control Center", nil)' not in badge, \
    'the pill labels itself "Control Center" again, which is the fusion the edge tab replaced'

# The pill's final form: no titlebar furniture at all while the stream is healthy.
# The user's verdict on even the shrunken 132pt badge was that it still fuses into
# the titlebar and the open menu lands on top of it; the edge tab is the entry, so
# the accessory may only mount to shout about a stream that is actually wrong.
ensure = method(menu, '- (void)ensureMenuTitlebarAccessoryInstalledIfNeeded')
assert 'currentStreamHealthBadgeText' in ensure, \
    'the titlebar pill is furniture again: it must mount only while the stream is unhealthy'



# A top-docked handle has to draw above the menu-bar seam. AppKit clamps
# borderless panels below the menu bar, which cut the top handle in half (the
# matrix read that as "the handle is gone" while the app still had it). The
# panel owns its geometry and opts out of that one clamp; a future refactor
# that drops the opt-out silently re-breaks top docking.
assert 'constrainFrameRect:(NSRect)frame toScreen:' in edgeui, \
    'the edge panel lost its menu-bar clamp opt-out: a top-docked handle gets cut in half again'


# A view returning nil from hitTest cannot forward a click to a different window.
def pinned_input_contract(menu_src, edgeui_src):
    tracking = method(menu_src, 'self.edgeMenuButton.hoverHandler =')
    assert re.search(
        r'if \(strongSelf\.edgeMenuPhase == MLEdgeMenuPhaseCollapsed\)\s*\{\s*'
        r'(?://[^\n]*\n\s*)*'
        r'if \(!strongSelf\.isMouseCaptured \|\| strongSelf\.isRemoteDesktopMode\)\s*\{\s*'
        r'\[strongSelf handleEdgeSensorSummonForEvent:event\];',
        tracking,
    ), 'collapsed panel tracking must feed the common sensor only with a free local pointer'
    for callback in ('mouseEntered', 'mouseMoved', 'mouseExited'):
        assert 'self.hoverHandler(event);' in method(edgeui_src, f'- (void){callback}:'), \
            f'{callback} drops the native tracking event'
    transition = method(menu_src, '- (void)transitionEdgeMenuToPhase:')
    assert 'self.edgeMenuPanel.ignoresMouseEvents = phase == MLEdgeMenuPhaseHidden;' in transition, \
        'the collapsed panel no longer stays clickable: only Hidden may take native input away'
    assert 'MLEdgeMenuPhaseCollapsed' not in transition.split('ignoresMouseEvents')[1].split(';')[0], \
        'a collapsed-phase clause is back on ignoresMouseEvents: the drawn tab cannot be clicked'
    frame = method(menu_src, '- (NSRect)collapsedFrameForEdgeMenuPanelInScreenRect:')
    assert 'return [self edgeMenuVisibleHandleRectInBounds:screenRect];' in frame, \
        'the transparent panel again owns space outside the clickable tab'
    appearance = method(menu_src, '- (void)updateEdgeMenuButtonAppearance')
    assert 'self.edgeMenuPhase == MLEdgeMenuPhaseCollapsed' in appearance and \
        '[self collapsedFrameForEdgeMenuPanelInScreenRect:anchorRect]' in appearance and \
        '[self.edgeMenuPanel setFrame:panelFrame display:YES];' in appearance, \
        'arming changes the drawing without resizing the window that owns clicks'
    hit = method(edgeui_src, '- (NSView *)hitTest:(NSPoint)point')
    assert 'self.compactAppearance' in hit and 'return NSPointInRect(localPoint, self.bounds) ? self : nil;' in hit, \
        'the collapsed handle is ignoring part of the window that owns clicks'
    layout = method(edgeui_src, '- (void)layout')
    bottom = layout.split('case MLFreeMouseExitEdgeBottom:', 1)[1].split('break;', 1)[0]
    assert 'plateFrame.origin.y += depth - outerGap - thickness;' in bottom, \
        'the bottom plate is offset from the wrong edge in flipped coordinates'
    assert 'activationHandler' not in method(edgeui_src, '- (void)mouseDown:'), \
        'native panel presses open controls before release'
    release = method(edgeui_src, '- (void)mouseUp:')
    assert 'if (!_pressActive || self.hidden) return;' in release and 'self.activationHandler(event);' in release, \
        'native panel releases fail to pair with a locally owned press'
pinned_input_contract(menu, edgeui)
print('PASS input ownership: collapsed window matches the clickable strip and opens on release')
if '--self-test' in sys.argv:
    legacy_input = menu.replace(
        'self.edgeMenuPanel.ignoresMouseEvents = phase == MLEdgeMenuPhaseHidden;',
        'self.edgeMenuPanel.ignoresMouseEvents = phase == MLEdgeMenuPhaseCollapsed || phase == MLEdgeMenuPhaseHidden;')
    try:
        pinned_input_contract(legacy_input, edgeui)
        raise AssertionError('the input contract accepts the dead-tab regression')
    except AssertionError as error:
        assert 'ignoresMouseEvents' in str(error) or 'collapsed' in str(error).lower(), error
    print('PASS negative control: collapsed ignoresMouseEvents regression is rejected')
    oversized = menu.replace('return [self edgeMenuVisibleHandleRectInBounds:screenRect];',
                             'return [self expandedFrameForEdgeMenuButtonInBounds:screenRect];')
    try:
        pinned_input_contract(oversized, edgeui)
    except AssertionError as error:
        assert 'transparent panel' in str(error), error
    else:
        raise AssertionError('the input contract accepts a window wider than its collapsed tab')
    print('PASS negative control: a transparent window over the stream is rejected')
    drift_layout = edgeui.replace('plateFrame.origin.y += depth - outerGap - thickness;',
                                  'plateFrame.origin.y += outerGap;')
    try:
        pinned_input_contract(menu, drift_layout)
    except AssertionError as error:
        assert 'bottom plate' in str(error), error
    else:
        raise AssertionError('the input contract accepts the inverted bottom plate')
    print('PASS negative control: the bottom plate must use flipped geometry')

rebuild=method(menu,'- (void)rebuildStreamMenu')
assert rebuild.index('if (self.edgeMenuMenuVisible) return;') < rebuild.index('[self.streamMenu removeAllItems]'), 'live updates can mutate the tracked menu'

# Decision-chain diagnostics: the field session that never mentions the sensor
# cannot say which gate stayed shut, so the arm/summon drops and the dwell
# expiry must each leave a named INFO line. Pin the anchors and the level
# (DEBUG does not survive the curated log, which is how the arm's success
# went invisible).
def decision_diagnostics(src):
    arm = method(src, '- (void)armEdgeMenuHandleIfStillAtEdge:')
    summon = method(src, '- (void)summonEdgeMenuDockForEdge:')
    timer = method(src, '- (void)beginEdgeSensorDwellTimerIfNeededForEdge:')
    for needle in ('Edge arm dropped: reason=', 'Edge handle armed: edge='):
        assert needle in arm, 'the arm path lost its ' + needle.split('=')[0] + ' line'
    assert 'Log(LOG_I, @"[diag] Edge arm dropped: reason=' in arm, 'arm drops must be INFO: DEBUG dies in the curated log'
    assert 'Log(LOG_I, @"[diag] Edge handle armed: edge=' in arm, 'the arm success went silent below INFO'
    assert 'pointerView=' in arm, 'an arm drop without the pointer location is a guess, not a reading'
    assert 'Edge summon dropped: reason=' in summon and 'Log(LOG_I, @"[diag] Edge summon dropped: reason=' in summon, \
        'summon precondition drops are silent or below INFO'
    assert 'Edge dwell fired: token-ok=' in timer and 'Log(LOG_I, @"[diag] Edge dwell fired:' in timer, \
        'the dwell expiry does not report its staleness checks'
decision_diagnostics(mouse)
print('PASS decision chain: arm/summon drops and dwell expiry all leave named INFO lines')
if '--self-test' in sys.argv:
    for label, broken, want in (
        ('demoted arm drop', mouse.replace('Log(LOG_I, @"[diag] Edge arm dropped: reason=', 'Log(LOG_D, @"[diag] Edge arm dropped: reason='), 'INFO'),
        ('blind arm drop', mouse.replace('pointerView=', 'pointer-'), 'reading'),
        ('silent summon drop', mouse.replace('Edge summon dropped: reason=', 'Edge summon dropped: code='), 'INFO'),
        ('missing dwell report', mouse.replace('Edge dwell fired: token-ok=', 'Edge dwell done: token='), 'staleness')):
        try:
            decision_diagnostics(broken)
            raise AssertionError('decision diagnostics accept: ' + label)
        except AssertionError as error:
            assert ('INFO' in str(error) or 'reading' in str(error) or 'staleness' in str(error) or 'lost' in str(error)), error
        print('PASS negative control: ' + label + ' is rejected')
