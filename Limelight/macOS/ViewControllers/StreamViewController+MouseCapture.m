//
//  StreamViewController+MouseCapture.m
//  Moonlight for macOS
//

#import "StreamViewController_Internal.h"
#import "Moonlight-Swift.h"
#import "HIDSupport_Internal.h"
#import "PointerEntryPolicy.h"
#import "AIEventEmitter.h"
#import <dlfcn.h>

// ---------------------------------------------------------------------------
// SIMPLIFIED REFACTOR (2026-08-02): Deferred Command Logic REMOVED.
//
// In the new "Streaming Standard" mode, macOS Command maps DIRECTLY to
// Windows Win. There is NO need for a deferred/timer mechanism to distinguish
// between a standalone Cmd tap and a Cmd+Key shortcut. We simply forward
// the modifier state immediately, just like any other modifier (Ctrl, Alt).
//
// Event-type checks prevent reading keyboard fields from mouse events. They do
// not establish where a genuine keyDown event originated; HIDSupport validates
// unconfirmed C input separately before forwarding it.
// ---------------------------------------------------------------------------

static inline BOOL MLCGCursorIsVisibleCompat(void) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return CGCursorIsVisible();
#pragma clang diagnostic pop
}

static NSTimeInterval const MLDeferredMouseUncaptureRecoveryDelay = 0.12;
static CGFloat const MLCoreHIDFreeMouseCorrectionThreshold = 1.5;
static CGFloat const MLCoreHIDFreeMouseExitHandoffNudge = 1.5;
static CGFloat const MLCoreHIDFreeMouseExitHandoffMaxProjectedOvershoot = 12.0;
static CGFloat const MLCoreHIDFreeMouseExitThreshold = 1.0;
static CGFloat const MLCoreHIDFreeMouseReentryDelayMs = 0.0;
static CGFloat const MLCoreHIDFreeMouseReentryInset = 0.0;

static inline CGFloat MLClampCGFloat(CGFloat value, CGFloat minValue, CGFloat maxValue) {
    return MIN(MAX(value, minValue), maxValue);
}

static inline CGFloat MLSquaredDistanceToRect(NSPoint point, NSRect rect) {
    CGFloat clampedX = MLClampCGFloat(point.x, NSMinX(rect), NSMaxX(rect));
    CGFloat clampedY = MLClampCGFloat(point.y, NSMinY(rect), NSMaxY(rect));
    CGFloat deltaX = point.x - clampedX;
    CGFloat deltaY = point.y - clampedY;
    return (deltaX * deltaX) + (deltaY * deltaY);
}

static inline NSPoint MLClampFreeMousePointToExitEdge(NSPoint point,
                                                      NSRect bounds,
                                                      MLFreeMouseExitEdge edge) {
    NSPoint clampedPoint = point;
    switch (edge) {
        case MLFreeMouseExitEdgeLeft:
            clampedPoint.x = NSMinX(bounds);
            clampedPoint.y = MLClampCGFloat(point.y, NSMinY(bounds), NSMaxY(bounds));
            break;
        case MLFreeMouseExitEdgeRight:
            clampedPoint.x = NSMaxX(bounds);
            clampedPoint.y = MLClampCGFloat(point.y, NSMinY(bounds), NSMaxY(bounds));
            break;
        case MLFreeMouseExitEdgeTop:
            clampedPoint.x = MLClampCGFloat(point.x, NSMinX(bounds), NSMaxX(bounds));
            clampedPoint.y = NSMaxY(bounds);
            break;
        case MLFreeMouseExitEdgeBottom:
            clampedPoint.x = MLClampCGFloat(point.x, NSMinX(bounds), NSMaxX(bounds));
            clampedPoint.y = NSMinY(bounds);
            break;
        case MLFreeMouseExitEdgeNone:
        default:
            break;
    }
    return clampedPoint;
}

@implementation StreamViewController (MouseCapture)

- (CGDirectDisplayID)cursorDisplayIDForCurrentWindow {
    NSScreen *screen = self.view.window.screen;
    NSNumber *screenNumber = screen.deviceDescription[@"NSScreenNumber"];
    return screenNumber != nil ? (CGDirectDisplayID)screenNumber.unsignedIntValue : CGMainDisplayID();
}

- (void)reassertHiddenLocalCursorIfNeededWithReason:(NSString *)reason {
    if (!self.isMouseCaptured || self.stopStreamInProgress || self.reconnectInProgress) {
        return;
    }

    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] &&
        ![self shouldUseCoreHIDVirtualSemanticLocation]) {
        return;
    }

    NSDictionary* prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    BOOL showLocalCursor = prefs ? [prefs[@"showLocalCursor"] boolValue] : NO;
    if (showLocalCursor) {
        return;
    }

    [self.streamView refreshPreferredLocalCursor];

    BOOL cgVisible = MLCGCursorIsVisibleCompat();
    if (!cgVisible) {
        return;
    }

    CGDirectDisplayID displayID = [self cursorDisplayIDForCurrentWindow];
    CGError error = CGDisplayHideCursor(displayID);
    if (error == kCGErrorSuccess) {
        self.cgCursorHiddenCounter += 1;
        Log(LOG_I, @"[diag] Reasserted hidden local cursor: reason=%@ display=%u cgDepth=%d nsDepth=%d",
            reason ?: @"unknown",
            (unsigned int)displayID,
            self.cgCursorHiddenCounter,
            self.cursorHiddenCounter);
    } else {
        Log(LOG_W, @"[diag] Failed to re-hide local cursor: reason=%@ error=%d",
            reason ?: @"unknown",
            (int)error);
    }
}

- (BOOL)reasonAllowsImmediateCaptureInFreeMouseMode:(NSString *)reason {
    static NSSet<NSString *> *allowedReasons;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        allowedReasons = [NSSet setWithArray:@[
            @"mouse-entered-view",
            @"mouse-exited-view-reentry",
            @"free-mouse-pointer-engaged",
            @"free-mouse-edge-return",
            @"mouse-mode-changed",
            @"window-became-key",
            @"app-became-active",
            @"space-transition-finished",
            @"window-entered-fullscreen",
            @"window-exited-fullscreen",
        ]];
    });

    return reason != nil && [allowedReasons containsObject:reason];
}

- (BOOL)remoteDesktopCaptureReasonRequiresPointerInside:(NSString *)reason {
    if (reason == nil) {
        return NO;
    }

    return [reason isEqualToString:@"window-became-key"] ||
           [reason isEqualToString:@"app-became-active"] ||
           [reason isEqualToString:@"space-transition-finished"] ||
           [reason isEqualToString:@"window-entered-fullscreen"] ||
           [reason isEqualToString:@"window-exited-fullscreen"] ||
           [reason isEqualToString:@"mouse-exited-view-reentry"];
}

- (uint64_t)freeMouseEdgeUncaptureSuppressionDurationMsForReason:(NSString *)reason {
    if (reason == nil) {
        return 0;
    }

    if ([reason isEqualToString:@"space-transition-finished"]) {
        return 1200;
    }

    if ([reason isEqualToString:@"window-became-key"] ||
        [reason isEqualToString:@"app-became-active"]) {
        return 900;
    }

    if ([reason isEqualToString:@"window-entered-fullscreen"] ||
        [reason isEqualToString:@"window-exited-fullscreen"]) {
        return 700;
    }

    return 0;
}

- (void)scheduleDeferredMouseCaptureRearmWithReason:(NSString *)reason delay:(NSTimeInterval)delay {
    if (reason.length == 0) {
        return;
    }

    NSUInteger token = self.pendingMouseCaptureRetryToken;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || token != strongSelf.pendingMouseCaptureRetryToken) {
            return;
        }
        [strongSelf rearmMouseCaptureIfPossibleWithReason:reason];
    });
}

- (NSPoint)currentMouseLocationInViewCoordinates {
    if (!self.view.window) {
        return NSZeroPoint;
    }

    NSPoint mouseLocation = [NSEvent mouseLocation];
    NSPoint windowPoint = [self.view.window convertPointFromScreen:mouseLocation];
    return [self.view convertPoint:windowPoint fromView:nil];
}

- (BOOL)shouldUseCoreHIDVirtualSemanticLocation {
    NSWindow *window = self.view.window;
    return self.isRemoteDesktopMode &&
           self.isMouseCaptured &&
           [self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] &&
           window != nil &&
           window.isKeyWindow &&
           window.isMainWindow &&
           [NSApp isActive] &&
           [self isWindowInCurrentSpace] &&
           !self.pendingMouseUncaptureAfterButtonsReleased &&
           !self.edgeMenuTemporaryReleaseActive &&
           !self.edgeMenuDragging &&
           !self.edgeMenuMenuVisible;
}

- (BOOL)shouldPreferAppKitSystemPointerForBoundaryOrGestureEvent:(NSEvent *)event {
    if (event == nil ||
        !self.isRemoteDesktopMode ||
        !self.isMouseCaptured ||
        ![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return NO;
    }

    if (![self.hidSupport hasRecentCoreHIDMouseMovement]) {
        return YES;
    }

    if (event.type == NSEventTypeScrollWheel &&
        event.hasPreciseScrollingDeltas &&
        (event.phase != NSEventPhaseNone || event.momentumPhase != NSEventPhaseNone)) {
        return YES;
    }

    return NO;
}

- (NSPoint)actualAppKitViewPointForBoundaryOrGestureEvent:(NSEvent *)event {
    NSPoint point = NSZeroPoint;
    if ([self rawViewPointForMouseEvent:event outPoint:&point]) {
        return point;
    }

    return [self currentMouseLocationInViewCoordinates];
}

- (void)prepareCoreHIDFreeMouseStateForFocusRegainWithReason:(NSString *)reason {
    if (!self.isRemoteDesktopMode ||
        ![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return;
    }

    self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
    self.pendingFreeMouseReentryAtMs = 0;
    self.pendingMouseExitedRecapture = NO;
    [self prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded];

    BOOL pointerInside = [self isCurrentPointerInsideStreamView];
    Log(LOG_D, @"[diag] CoreHID free mouse focus regain prep: reason=%@ key=%d active=%d pointerInside=%d",
        reason ?: @"unknown",
        self.view.window.isKeyWindow ? 1 : 0,
        [NSApp isActive] ? 1 : 0,
        pointerInside ? 1 : 0);

    if (pointerInside && [self hasReadyInputContext]) {
        [self syncRemoteCursorToCurrentPointerClamped];
    }
}

- (BOOL)currentCoreHIDVirtualCursorPoint:(NSPoint *)point referenceSize:(NSSize *)referenceSize {
    if (![self shouldUseCoreHIDVirtualSemanticLocation]) {
        return NO;
    }

    return [self.hidSupport getFreeMouseVirtualCursorPoint:point referenceSize:referenceSize];
}

- (NSString *)freeMouseSemanticOwnerLabel {
    if (![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return @"legacy-appkit";
    }
    if ([self shouldUseCoreHIDVirtualSemanticLocation]) {
        return @"captured-virtual";
    }
    return @"released-system";
}

- (NSString *)freeMouseSemanticSourceLabel {
    if ([self shouldUseCoreHIDVirtualSemanticLocation]) {
        return @"corehid-virtual";
    }
    return @"appkit-system";
}

- (BOOL)rawViewPointForMouseEvent:(NSEvent *)event outPoint:(NSPoint *)outPoint {
    if (event == nil || event.window != self.view.window || !self.view.window) {
        return NO;
    }

    NSPoint point = [self.view convertPoint:event.locationInWindow fromView:nil];
    if (!isfinite(point.x) || !isfinite(point.y)) {
        return NO;
    }

    if (outPoint != NULL) {
        *outPoint = point;
    }

    return YES;
}

- (void)updateCoreHIDFreeMouseTruthPointFromEvent:(NSEvent *)event {
    if (!self.isRemoteDesktopMode ||
        !self.isMouseCaptured ||
        ![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return;
    }

    NSPoint point = NSZeroPoint;
    if (![self rawViewPointForMouseEvent:event outPoint:&point]) {
        return;
    }

    self.coreHIDFreeMouseLastTruthPoint = point;
    self.hasCoreHIDFreeMouseLastTruthPoint = YES;
}

- (NSPoint)appKitSemanticViewPointForMouseEvent:(NSEvent *)event {
    if ([self shouldUseCurrentPointerSemanticLocationForMouseEvent:event]) {
        return [self currentMouseLocationInViewCoordinates];
    }

    if (event.window == self.view.window) {
        NSPoint eventPoint = [self.view convertPoint:event.locationInWindow fromView:nil];
        NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
        if ([self shouldPreferCurrentPointerLocationForMouseEvent:event
                                                       eventPoint:eventPoint
                                                     currentPoint:currentPoint]) {
            return currentPoint;
        }
        return eventPoint;
    }

    return [self currentMouseLocationInViewCoordinates];
}

- (NSPoint)appKitSemanticScreenPointForMouseEvent:(NSEvent *)event {
    if ([self shouldUseCurrentPointerSemanticLocationForMouseEvent:event]) {
        return [NSEvent mouseLocation];
    }

    if (event.window != nil) {
        NSPoint screenPoint = [event.window convertPointToScreen:event.locationInWindow];
        if (event.window == self.view.window) {
            NSPoint eventPoint = [self.view convertPoint:event.locationInWindow fromView:nil];
            NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
            if ([self shouldPreferCurrentPointerLocationForMouseEvent:event
                                                           eventPoint:eventPoint
                                                         currentPoint:currentPoint]) {
                return [NSEvent mouseLocation];
            }
        }
        return screenPoint;
    }

    return [NSEvent mouseLocation];
}

- (BOOL)shouldUseCurrentPointerSemanticLocationForMouseEvent:(NSEvent *)event {
    if (event == nil || !self.view.window || !self.isRemoteDesktopMode) {
        return NO;
    }
    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return ![self shouldUseCoreHIDVirtualSemanticLocation];
    }
    if ([self usesAbsoluteRemoteDesktopPointerSync]) {
        return NO;
    }

    return self.isMouseCaptured ||
           self.edgeMenuTemporaryReleaseActive ||
           self.pendingMouseExitedRecapture ||
           self.pendingFreeMouseReentryEdge != MLFreeMouseExitEdgeNone;
}

- (BOOL)shouldPreferCurrentPointerLocationForMouseEvent:(NSEvent *)event
                                             eventPoint:(NSPoint)eventPoint
                                           currentPoint:(NSPoint)currentPoint {
    if (event == nil || event.window != self.view.window || !self.view.window) {
        return NO;
    }
    if (!self.isRemoteDesktopMode || !self.isMouseCaptured) {
        return NO;
    }
    if ([self usesAbsoluteRemoteDesktopPointerSync]) {
        return NO;
    }

    if (!isfinite(eventPoint.x) || !isfinite(eventPoint.y) ||
        !isfinite(currentPoint.x) || !isfinite(currentPoint.y)) {
        return YES;
    }

    NSRect toleranceBounds = NSInsetRect(self.view.bounds, -96.0, -96.0);
    BOOL eventNearView = NSPointInRect(eventPoint, toleranceBounds);
    BOOL currentNearView = NSPointInRect(currentPoint, toleranceBounds);
    if (eventNearView != currentNearView) {
        return YES;
    }

    CGFloat deltaX = fabs(eventPoint.x - currentPoint.x);
    CGFloat deltaY = fabs(eventPoint.y - currentPoint.y);
    return deltaX >= 6.0 || deltaY >= 6.0;
}

- (NSPoint)viewPointForMouseEvent:(NSEvent *)event {
    NSPoint virtualPoint = NSZeroPoint;
    NSSize referenceSize = NSZeroSize;
    if ([self currentCoreHIDVirtualCursorPoint:&virtualPoint referenceSize:&referenceSize]) {
        if (referenceSize.width > 0.0 && referenceSize.height > 0.0) {
            return virtualPoint;
        }
    }

    return [self appKitSemanticViewPointForMouseEvent:event];
}

- (NSPoint)boundaryInteractionViewPointForMouseEvent:(NSEvent *)event {
    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return [self currentMouseLocationInViewCoordinates];
    }

    return [self viewPointForMouseEvent:event];
}

- (NSPoint)screenPointForMouseEvent:(NSEvent *)event {
    NSPoint virtualPoint = NSZeroPoint;
    NSSize referenceSize = NSZeroSize;
    if ([self currentCoreHIDVirtualCursorPoint:&virtualPoint referenceSize:&referenceSize] &&
        self.view.window != nil) {
        NSPoint windowPoint = [self.view convertPoint:virtualPoint toView:nil];
        return [self.view.window convertPointToScreen:windowPoint];
    }

    return [self appKitSemanticScreenPointForMouseEvent:event];
}

- (void)prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded {
    if (![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return;
    }

    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    Log(LOG_D, @"[diag] CoreHID free mouse handoff: stage=reseed owner=%@ source=%@ currentView=(%.1f,%.1f) pendingEdge=%ld pendingExited=%d",
        [self freeMouseSemanticOwnerLabel],
        [self freeMouseSemanticSourceLabel],
        currentPoint.x,
        currentPoint.y,
        (long)self.pendingFreeMouseReentryEdge,
        self.pendingMouseExitedRecapture ? 1 : 0);
    [self.hidSupport resetFreeMouseVirtualCursorState];
    self.hasCoreHIDFreeMouseLastTruthPoint = NO;
}

- (BOOL)bestCoreHIDHandoffTruthViewPointForEvent:(NSEvent *)event outPoint:(NSPoint *)outPoint {
    NSPoint point = NSZeroPoint;
    if ([self rawViewPointForMouseEvent:event outPoint:&point]) {
        if (outPoint != NULL) {
            *outPoint = point;
        }
        return YES;
    }

    if (self.hasCoreHIDFreeMouseLastTruthPoint) {
        if (outPoint != NULL) {
            *outPoint = self.coreHIDFreeMouseLastTruthPoint;
        }
        return YES;
    }

    return NO;
}

- (BOOL)shouldUseCoreHIDTightFreeMouseHandoff {
    return [self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration];
}

- (CGFloat)freeMouseReentryDelayMsForCurrentConfiguration {
    if ([self shouldUseCoreHIDTightFreeMouseHandoff]) {
        return MLCoreHIDFreeMouseReentryDelayMs;
    }

    return MLFreeMouseReentryDelayMs;
}

- (CGFloat)freeMouseReentryInsetForCurrentConfiguration {
    if ([self shouldUseCoreHIDTightFreeMouseHandoff]) {
        return MLCoreHIDFreeMouseReentryInset;
    }

    return MLFreeMouseReentryInset;
}

- (NSScreen *)bestScreenForAppKitScreenPoint:(NSPoint)screenPoint fallback:(NSScreen *)fallbackScreen {
    NSScreen *containingScreen = nil;
    NSScreen *nearestScreen = fallbackScreen ?: [NSScreen mainScreen];
    CGFloat nearestDistance = CGFLOAT_MAX;

    for (NSScreen *screen in [NSScreen screens]) {
        if (NSPointInRect(screenPoint, screen.frame)) {
            containingScreen = screen;
            break;
        }

        CGFloat distance = MLSquaredDistanceToRect(screenPoint, screen.frame);
        if (distance < nearestDistance) {
            nearestDistance = distance;
            nearestScreen = screen;
        }
    }

    return containingScreen ?: nearestScreen;
}

- (NSPoint)resolvedCoreHIDExitHandoffViewPointForEvent:(NSEvent *)event
                                              exitEdge:(MLFreeMouseExitEdge)exitEdge
                                     semanticViewPoint:(NSPoint)semanticViewPoint {
    NSRect bounds = self.view.bounds;
    NSPoint basisPoint = semanticViewPoint;
    if (!isfinite(basisPoint.x) || !isfinite(basisPoint.y)) {
        if (![self bestCoreHIDHandoffTruthViewPointForEvent:event outPoint:&basisPoint]) {
            basisPoint = NSMakePoint(NSMidX(bounds), NSMidY(bounds));
        }
    }

    CGFloat sensitivity = [SettingsClass pointerSensitivityFor:self.app.host.uuid];
    if (!isfinite(sensitivity) || sensitivity <= 0.0) {
        sensitivity = 1.0;
    }
    sensitivity = MIN(MAX(sensitivity, 0.25), 3.0);

    CGFloat projectedOvershoot = MLCoreHIDFreeMouseExitHandoffNudge;
    switch (exitEdge) {
        case MLFreeMouseExitEdgeLeft:
        case MLFreeMouseExitEdgeRight:
            projectedOvershoot = fabs(event.deltaX) * sensitivity;
            break;
        case MLFreeMouseExitEdgeTop:
        case MLFreeMouseExitEdgeBottom:
            projectedOvershoot = fabs(event.deltaY) * sensitivity;
            break;
        case MLFreeMouseExitEdgeNone:
        default:
            break;
    }
    projectedOvershoot = MIN(MAX(projectedOvershoot, MLCoreHIDFreeMouseExitHandoffNudge),
                             MLCoreHIDFreeMouseExitHandoffMaxProjectedOvershoot);

    NSPoint handoffPoint = semanticViewPoint;
    switch (exitEdge) {
        case MLFreeMouseExitEdgeLeft:
            handoffPoint.x = MIN(basisPoint.x, NSMinX(bounds) - projectedOvershoot);
            handoffPoint.y = MLClampCGFloat(basisPoint.y, NSMinY(bounds), NSMaxY(bounds));
            break;
        case MLFreeMouseExitEdgeRight:
            handoffPoint.x = MAX(basisPoint.x, NSMaxX(bounds) + projectedOvershoot);
            handoffPoint.y = MLClampCGFloat(basisPoint.y, NSMinY(bounds), NSMaxY(bounds));
            break;
        case MLFreeMouseExitEdgeTop:
            handoffPoint.x = MLClampCGFloat(basisPoint.x, NSMinX(bounds), NSMaxX(bounds));
            handoffPoint.y = MAX(basisPoint.y, NSMaxY(bounds) + projectedOvershoot);
            break;
        case MLFreeMouseExitEdgeBottom:
            handoffPoint.x = MLClampCGFloat(basisPoint.x, NSMinX(bounds), NSMaxX(bounds));
            handoffPoint.y = MIN(basisPoint.y, NSMinY(bounds) - projectedOvershoot);
            break;
        case MLFreeMouseExitEdgeNone:
        default:
            break;
    }

    return handoffPoint;
}

- (BOOL)coreGraphicsCursorPointForViewPoint:(NSPoint)viewPoint
                                      event:(NSEvent *)event
                                   exitEdge:(MLFreeMouseExitEdge)exitEdge
                               outDisplayID:(CGDirectDisplayID *)displayID
                                   outPoint:(CGPoint *)outPoint {
    if (outPoint == NULL || displayID == NULL || self.view.window == nil) {
        return NO;
    }

    NSScreen *fallbackScreen = self.view.window.screen ?: [NSScreen mainScreen];
    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds)) {
        return NO;
    }

    NSPoint handoffPoint = [self resolvedCoreHIDExitHandoffViewPointForEvent:event
                                                                    exitEdge:exitEdge
                                                           semanticViewPoint:viewPoint];
    NSPoint windowPoint = [self.view convertPoint:handoffPoint toView:nil];
    NSPoint screenPoint = [self.view.window convertPointToScreen:windowPoint];

    NSScreen *targetScreen = [self bestScreenForAppKitScreenPoint:screenPoint fallback:fallbackScreen];
    if (targetScreen == nil) {
        return NO;
    }

    NSRect targetFrame = targetScreen.frame;
    NSPoint clampedScreenPoint = screenPoint;
    switch (exitEdge) {
        case MLFreeMouseExitEdgeLeft:
            clampedScreenPoint.x = MAX(screenPoint.x, NSMinX(targetFrame));
            break;
        case MLFreeMouseExitEdgeRight:
            clampedScreenPoint.x = MIN(screenPoint.x, NSMaxX(targetFrame) - 1.0);
            break;
        case MLFreeMouseExitEdgeTop:
            clampedScreenPoint.y = MIN(screenPoint.y, NSMaxY(targetFrame) - 1.0);
            break;
        case MLFreeMouseExitEdgeBottom:
            clampedScreenPoint.y = MAX(screenPoint.y, NSMinY(targetFrame));
            break;
        case MLFreeMouseExitEdgeNone:
        default:
            break;
    }

    CGFloat displayLocalX = clampedScreenPoint.x - NSMinX(targetFrame);
    CGFloat displayLocalY = NSMaxY(targetFrame) - clampedScreenPoint.y;
    displayLocalX = MLClampCGFloat(displayLocalX, 0.0, MAX(NSWidth(targetFrame) - 1.0, 0.0));
    displayLocalY = MLClampCGFloat(displayLocalY, 0.0, MAX(NSHeight(targetFrame) - 1.0, 0.0));
    NSNumber *screenNumber = targetScreen.deviceDescription[@"NSScreenNumber"];
    *displayID = screenNumber != nil ? (CGDirectDisplayID)screenNumber.unsignedIntValue : CGMainDisplayID();
    outPoint->x = displayLocalX;
    outPoint->y = displayLocalY;
    return isfinite(outPoint->x) && isfinite(outPoint->y);
}

- (void)applyCoreHIDReleasedWarpIfNeededForExitEdge:(MLFreeMouseExitEdge)exitEdge
                                              event:(NSEvent *)event
                                  semanticViewPoint:(NSPoint)semanticViewPoint
                                             reason:(NSString *)reason {
    if (![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] ||
        self.view.window == nil ||
        exitEdge == MLFreeMouseExitEdgeNone) {
        return;
    }

    CGDirectDisplayID displayID = CGMainDisplayID();
    CGPoint cursorPoint = CGPointZero;
    if (![self coreGraphicsCursorPointForViewPoint:semanticViewPoint
                                             event:event
                                          exitEdge:exitEdge
                                      outDisplayID:&displayID
                                          outPoint:&cursorPoint]) {
        return;
    }

    Log(LOG_I, @"[diag] CoreHID free mouse handoff: stage=exit reason=%@ owner=%@ source=%@ edge=%ld display=%u warp=(%.1f,%.1f) semanticView=(%.1f,%.1f)",
        reason ?: @"unknown",
        [self freeMouseSemanticOwnerLabel],
        [self freeMouseSemanticSourceLabel],
        (long)exitEdge,
        (unsigned int)displayID,
        cursorPoint.x,
        cursorPoint.y,
        semanticViewPoint.x,
        semanticViewPoint.y);
    CGDisplayMoveCursorToPoint(displayID, cursorPoint);
}

- (void)syncRemoteCursorToViewPoint:(NSPoint)viewPoint clampToBounds:(BOOL)clampToBounds {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext] || !self.view.window) {
        return;
    }
    if (!isfinite(viewPoint.x) || !isfinite(viewPoint.y)) {
        return;
    }
    if (self.edgeMenuTemporaryReleaseActive || self.edgeMenuDragging || self.edgeMenuMenuVisible) {
        return;
    }

    [self.hidSupport updateFreeMouseVirtualCursorAnchorWithViewPoint:viewPoint
                                                      referenceSize:self.view.bounds.size];
    [self.hidSupport sendAbsoluteMousePositionForViewPoint:viewPoint
                                             referenceSize:self.view.bounds.size
                                             clampToBounds:clampToBounds];
}

- (void)uncaptureFreeMouseForExitEdge:(MLFreeMouseExitEdge)exitEdge
                                event:(NSEvent *)event
                        syncViewPoint:(NSPoint)syncViewPoint
                                 code:(NSString *)code
                               reason:(NSString *)reason {
    NSPoint semanticViewPoint = syncViewPoint;
    if (!isfinite(semanticViewPoint.x) || !isfinite(semanticViewPoint.y)) {
        semanticViewPoint = [self viewPointForMouseEvent:event];
    }

    [self syncRemoteCursorToViewPoint:semanticViewPoint clampToBounds:YES];
    [self applyCoreHIDReleasedWarpIfNeededForExitEdge:exitEdge
                                                event:event
                                    semanticViewPoint:semanticViewPoint
                                               reason:reason];
    [self uncaptureMouseWithCode:code reason:reason];

    [self beginFreeMouseEdgeReentryForExitEdge:exitEdge];
    // Uncapture cancels old dwell timers. If the native pointer stopped on the
    // local activation target, restart the dwell in its new ownership context.
    if (self.edgeSensorSummonEnabled && [self edgeMenuCanInteract] &&
        [self edgeSensorPointIsInHoverRegion:[self currentMouseLocationInViewCoordinates] edge:self.edgeMenuDockEdge]) {
        [self beginEdgeSensorDwellTimerIfNeededForEdge:self.edgeMenuDockEdge];
    }
}

- (void)uncaptureFreeMouseForExitEdge:(MLFreeMouseExitEdge)exitEdge
                                event:(NSEvent *)event
                                 code:(NSString *)code
                               reason:(NSString *)reason {
    [self uncaptureFreeMouseForExitEdge:exitEdge
                                  event:event
                          syncViewPoint:[self preferredFreeMouseExitSyncViewPointForEvent:event exitEdge:exitEdge]
                                   code:code
                                 reason:reason];
}

- (BOOL)isCurrentPointerInsideStreamView {
    if (!self.view.window) {
        return NO;
    }

    return NSPointInRect([self currentMouseLocationInViewCoordinates], self.view.bounds);
}

- (void)refreshEdgeSensorSummonPreference {
    NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    id value = prefs ? prefs[@"edgeSensorSummon"] : nil;
    // A settings dictionary from before this key existed has no entry at all. That is
    // the same state as a fresh install, and both mean the band is armed.
    self.edgeSensorSummonEnabled = value ? [value boolValue] : YES;
    id arrival = prefs ? prefs[@"edgeSensorSummonOnArrival"] : nil;
    // A dictionary from before this key existed means the shipped default: arrival opens.
    self.edgeSensorSummonOnArrival = arrival ? [arrival boolValue] : YES;
    // E1 parameterisation: each override is read from prefs and clamped on the
    // getter, so a fresh install (absent key) leaves the override at 0 and the
    // getter falls back to the shipped compile-time constant -- the regression
    // anchor every change is compared against.
    id band = prefs ? prefs[@"edgeSensorBandWidthPoints"] : nil;
    self.edgeSensorBandWidthOverridePoints = band ? [band doubleValue] : 0;
    id dwell = prefs ? prefs[@"edgeSensorDwellSeconds"] : nil;
    self.edgeSensorDwellOverrideSeconds = dwell ? [dwell doubleValue] : 0;
    id collapse = prefs ? prefs[@"edgeMenuAutoCollapseSeconds"] : nil;
    self.edgeMenuAutoCollapseOverrideSeconds = collapse ? [collapse doubleValue] : 0;
    // Wave C: the three remaining sidebar numbers, same absent-key-means-zero
    // contract as the E1 trio above.
    id grace = prefs ? prefs[@"edgeMenuSummonGraceSeconds"] : nil;
    self.edgeMenuSummonGraceOverrideSeconds = grace ? [grace doubleValue] : 0;
    id flick = prefs ? prefs[@"edgeSensorFlickMinTravelPoints"] : nil;
    self.edgeSensorFlickMinTravelOverridePoints = flick ? [flick doubleValue] : 0;
    id idle = prefs ? prefs[@"edgeMenuHandleIdleThicknessPoints"] : nil;
    self.edgeMenuHandleIdleThicknessOverridePoints = idle ? [idle doubleValue] : 0;
    if (!self.edgeSensorSummonEnabled) {
        [self resetEdgeSensorSummonState];
    }
}

// E1 parameter getters: read the override and clamp to the published range so a
// setting older than this build, or one hand-edited by the test harness, cannot
// widen the band past 16pt or stall the dwell beyond 300ms. A zero override means
// "no preference written" and falls back to the shipped constant; that path is
// the regression anchor for every change in this file.
- (NSTimeInterval)edgeSensorDwellSeconds {
    NSTimeInterval override = self.edgeSensorDwellOverrideSeconds;
    if (override <= 0) return MLEdgeSensorDwellSeconds;
    if (override < MLEdgeSensorDwellMinSeconds) return MLEdgeSensorDwellMinSeconds;
    if (override > MLEdgeSensorDwellMaxSeconds) return MLEdgeSensorDwellMaxSeconds;
    return override;
}

- (CGFloat)edgeSensorBandWidthPoints {
    CGFloat override = self.edgeSensorBandWidthOverridePoints;
    if (override <= 0) return MLEdgeSensorBandWidth;
    if (override < MLEdgeSensorBandWidthMinPoints) return MLEdgeSensorBandWidthMinPoints;
    if (override > MLEdgeSensorBandWidthMaxPoints) return MLEdgeSensorBandWidthMaxPoints;
    return override;
}

- (NSTimeInterval)edgeMenuAutoCollapseDelay {
    NSTimeInterval override = self.edgeMenuAutoCollapseOverrideSeconds;
    if (override <= 0) return MLEdgeMenuAutoCollapseDelay;
    if (override < MLEdgeMenuAutoCollapseMinSeconds) return MLEdgeMenuAutoCollapseMinSeconds;
    if (override > MLEdgeMenuAutoCollapseMaxSeconds) return MLEdgeMenuAutoCollapseMaxSeconds;
    return override;
}

// Wave C: the same zero-means-shipped-constant contract as the E1 getters above.
- (NSTimeInterval)edgeMenuSummonGraceSeconds {
    NSTimeInterval override = self.edgeMenuSummonGraceOverrideSeconds;
    if (override <= 0) return MLEdgeMenuSummonGraceDelay;
    if (override < MLEdgeMenuSummonGraceMinSeconds) return MLEdgeMenuSummonGraceMinSeconds;
    if (override > MLEdgeMenuSummonGraceMaxSeconds) return MLEdgeMenuSummonGraceMaxSeconds;
    return override;
}

- (CGFloat)edgeSensorFlickMinTravelPoints {
    CGFloat override = self.edgeSensorFlickMinTravelOverridePoints;
    if (override <= 0) return MLEdgeSensorFlickMinTravel;
    if (override < MLEdgeSensorFlickMinTravelMinPoints) return MLEdgeSensorFlickMinTravelMinPoints;
    if (override > MLEdgeSensorFlickMinTravelMaxPoints) return MLEdgeSensorFlickMinTravelMaxPoints;
    return override;
}

// The idle tab thickness lives on the handle view, not the stream view
// controller, so the clamp belongs to it: this only hands the view the prefilled
// value, and MLEdgeMenuHandleView falls back to the shipped 14pt at zero.
- (CGFloat)edgeMenuHandleIdleThicknessPoints {
    CGFloat override = self.edgeMenuHandleIdleThicknessOverridePoints;
    if (override <= 0) return MLEdgeMenuHandleIdleThickness;
    if (override < MLEdgeMenuHandleIdleThicknessMinPoints) return MLEdgeMenuHandleIdleThicknessMinPoints;
    if (override > MLEdgeMenuHandleIdleThicknessMaxPoints) return MLEdgeMenuHandleIdleThicknessMaxPoints;
    return override;
}

- (void)resetEdgeSensorSummonState {
    [self.edgeSensorDwellTimer invalidate];
    self.edgeSensorDwellTimer = nil;
    // The flick is one continuous stroke. Whatever ends the sensor's attention —
    // a button press, a warp, the bar opening — ends the stroke too; the cooldown
    // lives in its own field and survives here on purpose.
    self.edgeSensorFlickSegmentStartMs = 0;
    self.edgeSensorFlickTravel = 0;
    self.edgeSensorFlickDirection = 0;
    // The tab answers the pointer that is at the edge, and only that pointer. Leaving
    // the band, pressing a button, opening the bar or losing the right to interact all
    // take the answer away; nothing else gets to clear it.
    if (self.edgeMenuHandleArmed) {
        self.edgeMenuHandleArmed = NO;
        [self updateEdgeMenuButtonAppearance];
    }
}

- (void)resetEdgeSensorPointerState {
    [self resetEdgeSensorSummonState];
    self.edgeSensorMustLeaveHoverRegion = NO;
    // Capture/mode changes warp the system pointer. Do not treat that warp as intent.
    self.edgeSensorIgnoreMotionUntilMs = [self nowMs] + 120.0;
}


- (NSPoint)edgeSensorPointForEvent:(__unused NSEvent *)event {
    // Never infer a remote game cursor from accumulated raw motion. The native
    // local pointer is authoritative only when free or explicitly released.
    return [self currentMouseLocationInViewCoordinates];
}

- (void)captureMousePreservingEdgeSensorPoint:(NSPoint)point {
    [self captureMouse];
    self.edgeSensorMustLeaveHoverRegion = [self edgeSensorPointIsInHoverRegion:point edge:self.edgeMenuDockEdge];
}

- (void)beginEdgeSensorDwellTimerIfNeededForEdge:(MLFreeMouseExitEdge)edge {
    if (self.edgeSensorDwellTimer.isValid) return;
    NSUInteger token = self.edgeMenuLifecycleToken;
    NSRect bounds = self.view.bounds;
    __weak typeof(self) weakSelf = self;
    self.edgeSensorDwellTimer = [NSTimer timerWithTimeInterval:[self edgeSensorDwellSeconds] repeats:NO block:^(NSTimer *timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || timer != strongSelf.edgeSensorDwellTimer) return;
        strongSelf.edgeSensorDwellTimer = nil;
        BOOL tokenOK = (token == strongSelf.edgeMenuLifecycleToken);
        BOOL boundsOK = NSEqualRects(bounds, strongSelf.view.bounds);
        // The dwell that lit the tab is also the request to open: say so, with the
        // two staleness checks named, or a session that armed nothing reads like a
        // sensor that never existed.
        NSPoint dwellPoint = [strongSelf edgeSensorPointForEvent:nil];
        Log(LOG_I, @"[diag] Edge dwell fired: token-ok=%d bounds-ok=%d armed=%d summonOnArrival=%d pointerView=(%.0f,%.0f)",
            tokenOK, boundsOK, (int)strongSelf.edgeMenuHandleArmed, (int)strongSelf.edgeSensorSummonOnArrival,
            dwellPoint.x, dwellPoint.y);
        if (!tokenOK || !boundsOK) return;
        [strongSelf armEdgeMenuHandleIfStillAtEdge:edge];
        // UU-style arrival: the dwell that lit the tab is also the request to open.
        // Arming stays a light show on its own; the opening lives here, in the one
        // place that already re-checked the pointer, the lifecycle token and the
        // geometry, so the two-step protocol remains intact when the preference is off.
        if (strongSelf.edgeSensorSummonOnArrival && strongSelf.edgeMenuHandleArmed &&
            !strongSelf.edgeMenuButtonExpanded) {
            [strongSelf summonEdgeMenuDockForEdge:edge reason:@"edge-sensor-arrival"];
        }
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.edgeSensorDwellTimer forMode:NSRunLoopCommonModes];
}

- (BOOL)edgeSensorPointIsInHoverRegion:(NSPoint)point edge:(MLFreeMouseExitEdge)edge {
    NSRect bounds = self.view.bounds;
    if (edge != self.edgeMenuDockEdge || edge == MLFreeMouseExitEdgeNone ||
        NSIsEmptyRect(bounds) || !isfinite(point.x) || !isfinite(point.y)) return NO;
    NSRect region = [self edgeSensorActivationRectInBounds:bounds];
    return !NSIsEmptyRect(region) && point.x >= NSMinX(region) && point.x <= NSMaxX(region) &&
           point.y >= NSMinY(region) && point.y <= NSMaxY(region);
}

// The band check above is clamped to the view, so a pointer that has already crossed the
// edge never matches it — which is exactly the moment the exit handler needs to answer
// "was the player aiming at the dock, or really leaving?" This is that answer, with a
// small overshoot allowance: still along the band, and no more than a swipe-width past the
// edge, means the pointer belongs to the edge, not to the outside.
- (BOOL)edgeSensorPointIsWithinEdgeBandWithOvershoot:(NSPoint)point {
    NSRect bounds = self.view.bounds;
    if (self.edgeMenuDockEdge == MLFreeMouseExitEdgeNone || NSIsEmptyRect(bounds) ||
        !isfinite(point.x) || !isfinite(point.y)) return NO;
    CGFloat tolerance = [self edgeSensorBandWidthPoints] + 4.0;
    switch (self.edgeMenuDockEdge) {
        case MLFreeMouseExitEdgeRight:
            return point.y >= NSMinY(bounds) && point.y <= NSMaxY(bounds) &&
                   point.x >= NSMaxX(bounds) - [self edgeSensorBandWidthPoints] &&
                   point.x <= NSMaxX(bounds) + tolerance;
        case MLFreeMouseExitEdgeLeft:
            return point.y >= NSMinY(bounds) && point.y <= NSMaxY(bounds) &&
                   point.x <= NSMinX(bounds) + [self edgeSensorBandWidthPoints] &&
                   point.x >= NSMinX(bounds) - tolerance;
        case MLFreeMouseExitEdgeTop:
            return point.x >= NSMinX(bounds) && point.x <= NSMaxX(bounds) &&
                   point.y >= NSMaxY(bounds) - [self edgeSensorBandWidthPoints] &&
                   point.y <= NSMaxY(bounds) + tolerance;
        case MLFreeMouseExitEdgeBottom:
            return point.x >= NSMinX(bounds) && point.x <= NSMaxX(bounds) &&
                   point.y <= NSMinY(bounds) + [self edgeSensorBandWidthPoints] &&
                   point.y >= NSMinY(bounds) - tolerance;
        default:
            return NO;
    }
}

// Arriving at the edge and asking for the control bar are two different acts, and the
// bar used to treat them as one: a pointer that happened to rest against the dock for a
// quarter of a second took the mouse out of the game and opened the panel, which is what
// the player experienced as the sidebar firing on its own. Now arrival only lights the
// tab, and the tab is what a click is aimed at. Nothing here hands over the pointer,
// shows the panel, or sends a byte to the host.
- (BOOL)edgeSensorPointIsOnVisibleHandle:(NSPoint)point {
    if (![self edgeMenuShouldBeVisible] || !isfinite(point.x) || !isfinite(point.y)) return NO;
    NSRect handle = [self edgeMenuVisibleHandleRectInBounds:self.view.bounds];
    return !NSIsEmptyRect(handle) && NSPointInRect(point, handle);
}

- (void)armEdgeMenuHandleIfStillAtEdge:(MLFreeMouseExitEdge)edge {
    // One named drop per gate, throttled a second: the field session that never
    // mentions the sensor cannot say which of these stayed shut, and that silence
    // is exactly why "the sidebar does whatever it wants" had no evidence to work
    // from. The pointer reading is what turns a drop into a location, not a guess.
    NSPoint armPointer = [self edgeSensorPointForEvent:nil];
    double armNow = [self nowMs];
    NSString *armDrop = nil;
    if (!self.edgeSensorSummonEnabled) armDrop = @"not-enabled";
    else if (![self edgeMenuCanInteract]) armDrop = @"cannot-interact";
    else if (self.isMouseCaptured && !self.isRemoteDesktopMode) armDrop = @"captured-non-remote";
    else if (self.edgeMenuButtonExpanded) armDrop = @"already-expanded";
    else if (![self edgeMenuShouldBeVisible]) armDrop = @"not-visible";
    else if (self.edgeMenuDockEdge != edge) armDrop = @"edge-mismatch";
    else if (self.edgeSensorMustLeaveHoverRegion) armDrop = @"must-leave-hover";
    else if ([self hasPressedMouseButtonsForCaptureTransition]) armDrop = @"buttons-held";
    else if (self.suppressFreeMouseEdgeUncaptureUntilMs > armNow) armDrop = @"reentry-suppress";
    else if (![self edgeSensorPointIsInHoverRegion:armPointer edge:edge]) armDrop = @"not-in-region";
    // The exit-uncapture dwell timer fires at the warp cooldown's expiry, so the two
    // compete on a millisecond: the arm flips between accepted and dropped on the same
    // pointer. The hover check above already proved the pointer is still in the zone,
    // which is the same proof the blocker path accepts — the transition is over.
    if (armDrop == nil && self.edgeSensorIgnoreMotionUntilMs > armNow &&
        ![self edgeSensorPointerInActivationZone]) armDrop = @"warp-cooldown";
    if (armDrop == nil && self.edgeMenuHandleArmed) armDrop = @"already-armed";
    if (armDrop != nil) {
        if (armNow - self.edgeSensorLastDropLogMs >= 1000.0) {
            self.edgeSensorLastDropLogMs = armNow;
            Log(LOG_I, @"[diag] Edge arm dropped: reason=%@ captured=%d remoteDesktop=%d edge=%ld pointerView=(%.0f,%.0f)",
                armDrop, self.isMouseCaptured, self.isRemoteDesktopMode, (long)edge, armPointer.x, armPointer.y);
        }
        return;
    }
    self.edgeMenuHandleArmed = YES;
    [self updateEdgeMenuButtonAppearance];
    // The one success this path has deserves the same loudness as its drops:
    // DEBUG does not survive the curated log, so the arm that actually worked
    // was the line nobody ever saw.
    Log(LOG_I, @"[diag] Edge handle armed: edge=%ld band=%.0fpt dwell=%.0fms pointer held=1 opened=0",
        (long)edge, [self edgeSensorBandWidthPoints], [self edgeSensorDwellSeconds] * 1000.0);
}

- (void)summonEdgeMenuDockForEdge:(MLFreeMouseExitEdge)edge reason:(NSString *)reason {
    // The four preconditions used to bail in silence too: a tab that lit but
    // never opened left no line at all, so the opening half of the two-act
    // contract had no failure shape.
    NSString *summonDrop = nil;
    if (![self edgeMenuCanInteract]) summonDrop = @"cannot-interact";
    else if (![self edgeMenuShouldBeVisible]) summonDrop = @"not-visible";
    else if (self.edgeMenuButtonExpanded) summonDrop = @"already-open";
    else if ([self hasPressedMouseButtonsForCaptureTransition]) summonDrop = @"buttons-held";
    if (summonDrop != nil) {
        double summonNow = [self nowMs];
        if (summonNow - self.edgeSensorLastDropLogMs >= 1000.0) {
            self.edgeSensorLastDropLogMs = summonNow;
            Log(LOG_I, @"[diag] Edge summon dropped: reason=%@ edge=%ld", summonDrop, (long)edge);
        }
        return;
    }
    [self resetEdgeSensorSummonState];
    BOOL wasCaptured = self.isMouseCaptured;
    if (wasCaptured) [self uncaptureMouseWithCode:@"MUC109" reason:reason];
    if (self.isMouseCaptured) return;
    [self activateEdgeMenuDockForExitEdge:edge];
    self.edgeMenuTemporaryReleaseActive = wasCaptured && !self.userReleasedInput;
    Log(LOG_I, @"[diag] Edge controls opened: reason=%@ edge=%ld capturedBefore=%d band=%.0fpt dwell=%.0fms",
        reason, (long)edge, wasCaptured, [self edgeSensorBandWidthPoints], [self edgeSensorDwellSeconds] * 1000.0);
    [AIEventEmitter emit:@"edge_controls_opened"
                   data:@{@"reason": reason ?: @"",
                          @"edge": @(edge),
                          @"captured_before": @(wasCaptured),
                          @"band_pt": @([self edgeSensorBandWidthPoints]),
                          @"dwell_ms": @([self edgeSensorDwellSeconds] * 1000.0)}];
}

// The locked-mode edge entry. Locked events carry no trusted position, but they do
// carry deltas, and a flick is made of deltas: one stroke, one direction toward the
// docked edge, at least [self edgeSensorFlickMinTravelPoints] points inside
// MLEdgeSensorFlickWindowSeconds. Every guard is aimed at a real false trigger:
// a reversed frame ends the stroke (corrective aim), a pause longer than
// MLEdgeSensorFlickResteerGapSeconds ends it (a drag), and the cooldown keeps the
// motion trailing a collapse from reopening the bar the player just dismissed. The
// gesture is deliberately louder than the deleted slam, which armed on 144pt of
// drift inside 1.5s — ordinary aiming at a moving target.
- (BOOL)noteLockedEdgeFlickMotionForEvent:(NSEvent *)event {
    double now = [self nowMs];
    CGFloat along = 0;
    switch (self.edgeMenuDockEdge) {
        case MLFreeMouseExitEdgeLeft:  along = -event.deltaX; break;
        case MLFreeMouseExitEdgeRight: along = event.deltaX; break;
        case MLFreeMouseExitEdgeTop:   along = event.deltaY; break;
        case MLFreeMouseExitEdgeBottom: along = -event.deltaY; break;
        default: return NO;
    }
    NSInteger direction = along > 0 ? 1 : (along < 0 ? -1 : 0);
    if (direction != 1) {
        // Away from the dock, or still: the stroke is over. The next toward-edge
        // event starts a fresh stroke rather than continuing this one.
        self.edgeSensorFlickTravel = 0;
        self.edgeSensorFlickDirection = 0;
        self.edgeSensorFlickSegmentStartMs = 0;
        return NO;
    }
    if (self.edgeSensorFlickSegmentStartMs > 0 &&
        now - self.edgeSensorFlickLastEventMs > MLEdgeSensorFlickResteerGapSeconds * 1000.0) {
        self.edgeSensorFlickTravel = 0;
        self.edgeSensorFlickSegmentStartMs = 0;
    }
    if (self.edgeSensorFlickSegmentStartMs == 0) {
        self.edgeSensorFlickSegmentStartMs = now;
        self.edgeSensorFlickTravel = 0;
    }
    self.edgeSensorFlickLastEventMs = now;
    self.edgeSensorFlickDirection = 1;
    self.edgeSensorFlickTravel += fabs(along);
    CGFloat travel = self.edgeSensorFlickTravel;
    // Flick-trace probe (INFO, throttled): the stroke lives or dies on this
    // accumulator, and a curated log that cannot see it turns "the flick never
    // fired" into guesswork. Remove with the motion probe once acceptance signs off.
    static double sLastFlickProbeMs = 0;
    if (now - sLastFlickProbeMs >= 1000.0) {
        sLastFlickProbeMs = now;
        Log(LOG_I, @"[diag] Edge flick trace: travel=%.0f along=%.0f age=%.0fms",
            travel, along, now - self.edgeSensorFlickSegmentStartMs);
    }
    if (travel >= [self edgeSensorFlickMinTravelPoints] && now - self.edgeSensorFlickSegmentStartMs <= MLEdgeSensorFlickWindowSeconds * 1000.0) {
        self.edgeSensorFlickTravel = 0;
        self.edgeSensorFlickSegmentStartMs = 0;
        self.edgeSensorFlickDirection = 0;
        if (now < self.edgeSensorFlickCooldownUntilMs) {
            return NO;  // a stroke that lands during the cooldown is spent, not queued
        }
        [self summonEdgeMenuDockForEdge:self.edgeMenuDockEdge reason:@"edge-flick"];
        self.edgeSensorFlickCooldownUntilMs = now + MLEdgeSensorFlickCooldownMs;
        return self.edgeMenuButtonExpanded;
    }
    if (now - self.edgeSensorFlickSegmentStartMs > MLEdgeSensorFlickWindowSeconds * 1000.0) {
        // Too old to be one stroke any more; the next event starts a new one.
        self.edgeSensorFlickTravel = 0;
        self.edgeSensorFlickSegmentStartMs = 0;
    }
    return NO;
}

// Seven conditions decide whether the sensor may act, and they used to bail in silence.
// The real failure log proves what that costs: a session that never mentions the sensor
// cannot say which gate stayed shut, so "it stopped working" has no evidence to work from.
// One named reason, at most once a second, and one place that owns the decision.
- (NSString *)edgeSensorSummonBlocker {
    if (!self.edgeSensorSummonEnabled) return @"disabled";
    if (![self edgeMenuCanInteract]) return @"cannot-interact";
    if (![self edgeMenuShouldBeVisible]) return @"not-visible";
    if (self.edgeMenuButtonExpanded) return @"already-open";
    if ([self hasPressedMouseButtonsForCaptureTransition]) return @"button-held";
    // The cooldown is against the pointer jump a capture or mode change leaves behind.
    // An event that reaches this gate with the local pointer already inside the
    // activation zone is not that jump: the transition is over and the player is
    // aiming at the dock. Swallowing it here is the field log that read
    // "refused: warp-cooldown" while the pointer sat in the band -- the exit-uncapture
    // armed the cooldown, and the very stroke that left the view was the one denied.
    if (self.edgeSensorIgnoreMotionUntilMs > [self nowMs] &&
        ![self edgeSensorPointerInActivationZone]) return @"warp-cooldown";
    if (self.suppressFreeMouseEdgeUncaptureUntilMs > [self nowMs]) return @"reentry-cooldown";
    return nil;
}

- (BOOL)edgeSensorPointerInActivationZone {
    // The live local pointer, not the event's position: the event that gets refused is
    // the one that proves where the pointer is right now.
    return [self edgeSensorPointIsInHoverRegion:[self edgeSensorPointForEvent:nil] edge:self.edgeMenuDockEdge];
}

- (BOOL)handleEdgeSensorSummonForEvent:(NSEvent *)event {
    NSString *blocker = event ? [self edgeSensorSummonBlocker] : @"no-event";
    if (blocker) {
        [self resetEdgeSensorSummonState];
        double blockedNow = [self nowMs];
        // An open bar is the sensor working, not a refusal. A field log that says
        // "refused" once a second while the controls are on screen teaches the wrong thing.
        BOOL ordinary = [blocker isEqualToString:@"already-open"];
        if (!ordinary && blockedNow - self.edgeSensorLastRefusalLogMs >= 1000.0) {
            self.edgeSensorLastRefusalLogMs = blockedNow;
            Log(LOG_I, @"[diag] Edge sensor refused: reason=%@ captured=%d locked=%d edge=%ld",
                blocker, self.isMouseCaptured, self.isMouseCaptured && !self.isRemoteDesktopMode,
                (long)self.edgeMenuDockEdge);
        }
        return NO;
    }
    BOOL lockedGameMotion = self.isMouseCaptured && !self.isRemoteDesktopMode;
    double sampleNow = [self nowMs];
    if (sampleNow - self.edgeSensorLastSampleLogMs >= 1000.0) {
        self.edgeSensorLastSampleLogMs = sampleNow;
        NSPoint samplePoint = lockedGameMotion ? NSMakePoint(NAN, NAN) : [self edgeSensorPointForEvent:event];
        Log(LOG_D, @"[diag] Edge sensor sample: locked=%d captured=%d hover=%d valid=%d point=(%.1f,%.1f)",
            lockedGameMotion, self.isMouseCaptured, !lockedGameMotion,
            (int)(isfinite(samplePoint.x) && isfinite(samplePoint.y)), samplePoint.x, samplePoint.y);
    }
    if (lockedGameMotion) {
        // No authoritative cursor exists while locked, so hover is impossible here and
        // arrival is a gesture instead: one continuous same-direction stroke into the
        // docked edge, fast enough that aiming cannot produce it (see the flick
        // constants). The shortcut stays the other entry; motion outside one clean
        // stroke may only ever take a light off the tab. The flick method owns the
        // stroke state itself; a blanket reset here would clip every stroke to one
        // frame and the gesture could never accumulate its travel.
        if ([self noteLockedEdgeFlickMotionForEvent:event]) return YES;
        return NO;
    }
    NSPoint point = [self edgeSensorPointForEvent:event];
    BOOL inside = [self edgeSensorPointIsInHoverRegion:point edge:self.edgeMenuDockEdge];
    if (self.edgeSensorMustLeaveHoverRegion) {
        // A completed gesture must leave the activation zone before a new dwell.
        if (!inside) self.edgeSensorMustLeaveHoverRegion = NO;
        [self resetEdgeSensorSummonState];
        return NO;
    }
    if (self.edgeMenuHandleArmed) {
        // The tab keeps the pointer that lit it. A player who pulls back a little to click
        // is still aiming at the tab they were shown, and a target that shrank back to idle
        // under that pointer is the "it lit up but the click did nothing" report. Leaving the
        // drawn tab is what puts the light out, and only the band can light it again.
        if (![self edgeSensorPointIsOnVisibleHandle:point]) [self resetEdgeSensorSummonState];
        return NO;
    }
    if (inside) {
        // The inside/outside pair is the difference between "the sensor sees the band"
        // and "the band is not where the pointer is": the 56pt-window geometry that sat
        // outside this log for a field session can no longer stay silent in either state.
        double insideNow = [self nowMs];
        if (insideNow - self.edgeSensorLastInsideLogMs >= 1000.0) {
            self.edgeSensorLastInsideLogMs = insideNow;
            Log(LOG_D, @"[diag] Edge sensor inside: point=(%.1f,%.1f) edge=%ld captured=%d",
                point.x, point.y, (long)self.edgeMenuDockEdge, self.isMouseCaptured);
        }
        [self beginEdgeSensorDwellTimerIfNeededForEdge:self.edgeMenuDockEdge];
    } else {
        double outsideNow = [self nowMs];
        if (outsideNow - self.edgeSensorLastRefusalLogMs >= 1000.0) {
            self.edgeSensorLastRefusalLogMs = outsideNow;
            Log(LOG_D, @"[diag] Edge sensor outside: point=(%.1f,%.1f) edge=%ld captured=%d",
                point.x, point.y, (long)self.edgeMenuDockEdge, self.isMouseCaptured);
        }
        [self resetEdgeSensorSummonState];
    }
    return NO;
}

// Taking the system's global hotkeys is a WindowServer call that Apple does not document
// and does not put in a linkable header, so it is resolved at run time: a tree that links
// it would refuse to launch where the entry point is gone, which is worse than a stream
// that keeps the player's Mission Control. Measured on this host: a bad connection id
// answers 1002 (kCGErrorInvalidConnection) while an unknown mode answers 0, which is what
// says the first word is a connection and that the call really takes two arguments.
#define MLkCGErrorSuccess 0
#define MLkCGErrorUnavailable (-1)

typedef int (*MLSetGlobalHotKeyOperatingModeFunction)(uint32_t connectionID, uint32_t mode);
typedef uint32_t (*MLMainConnectionIDFunction)(void);

typedef struct {
    MLMainConnectionIDFunction connectionID;
    MLSetGlobalHotKeyOperatingModeFunction setMode;
} MLSystemHotkeyBridge;

static MLSystemHotkeyBridge MLSystemHotkeyBridgeResolve(void) {
    static MLSystemHotkeyBridge bridge;
    static BOOL resolved = NO;
    if (resolved) {
        return bridge;
    }
    resolved = YES;
    void *handle = dlopen("/System/Library/Frameworks/CoreGraphics.framework/CoreGraphics", RTLD_NOW);
    if (handle == NULL) {
        handle = dlopen("CoreGraphics", RTLD_NOW);
    }
    if (handle == NULL) {
        return bridge;
    }
    // The handle is deliberately left open for the life of the process: the two pointers
    // above stay valid only while it is mapped, and a stream may ask for either direction
    // at any moment afterwards.
    bridge.connectionID = (MLMainConnectionIDFunction)dlsym(handle, "CGSMainConnectionID");
    bridge.setMode = (MLSetGlobalHotKeyOperatingModeFunction)dlsym(handle, "CGSSetGlobalHotKeyOperatingMode");
    if (bridge.connectionID == NULL || bridge.setMode == NULL) {
        bridge.connectionID = NULL;
        bridge.setMode = NULL;
    }
    return bridge;
}

// Pure so the gate can drive it: the state to remember is the requested one only when the
// call agreed. Remembering a suppression that never happened is how hotkeys stay gone after
// the stream ended -- with nothing left in the app able to hand them back.
static BOOL MLSystemHotkeyStateAfter(int error, BOOL wantSuppressed, BOOL wasSuppressed) {
    return error == MLkCGErrorSuccess ? wantSuppressed : wasSuppressed;
}

static int MLSystemGlobalHotkeysSetEnabled(BOOL enabled) {
    MLSystemHotkeyBridge bridge = MLSystemHotkeyBridgeResolve();
    if (bridge.connectionID == NULL || bridge.setMode == NULL) {
        return MLkCGErrorUnavailable;
    }
    return bridge.setMode(bridge.connectionID(), enabled ? 0u : 1u);
}

- (void)refreshSystemKeyboardShortcutCapturePreference {
    NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    id value = prefs ? prefs[@"systemKeyboardShortcutCapture"] : nil;
    // Absent is "follow fullscreen", which is also what a player who never opened the
    // settings page gets. Anything outside the three cases is read back to it too.
    NSInteger mode = value ? [value integerValue] : MLSystemKeyboardShortcutCaptureFollowFullscreen;
    if (mode != MLSystemKeyboardShortcutCaptureAlways && mode != MLSystemKeyboardShortcutCaptureNever) {
        mode = MLSystemKeyboardShortcutCaptureFollowFullscreen;
    }
    self.systemKeyboardShortcutCapture = mode;
}

- (BOOL)shouldSuppressSystemHotkeys {
    if (self.systemKeyboardShortcutCapture == MLSystemKeyboardShortcutCaptureNever) {
        return NO;
    }
    if (self.userReleasedInput) return NO;
    if (self.view.window == nil) {
        return NO;
    }
    // Handing the keys back while another app is in front is not a courtesy, it is a
    // requirement: the WindowServer scope is this process, and a player stuck behind a
    // stream window with no Mission Control has no way to leave.
    if (!NSApp.isActive) {
        return NO;
    }
    if (self.systemKeyboardShortcutCapture == MLSystemKeyboardShortcutCaptureFollowFullscreen &&
        ![self isWindowFullscreen] && ![self isWindowBorderlessMode]) {
        return NO;
    }
    return YES;
}

- (void)updateSystemHotkeySuppression {
    BOOL wants = [self shouldSuppressSystemHotkeys];
    if (wants == self.systemHotkeysSuppressed) {
        return;
    }

    int error = MLSystemGlobalHotkeysSetEnabled(!wants);
    BOOL next = MLSystemHotkeyStateAfter(error, wants, self.systemHotkeysSuppressed);
    if (next != self.systemHotkeysSuppressed) {
        Log(LOG_I, @"[diag] System hotkey capture: %@ -> %@ (CGError %d)",
            self.systemHotkeysSuppressed ? @"suppressing" : @"released",
            next ? @"suppressing" : @"released",
            error);
        self.systemHotkeysSuppressed = next;
    } else if (error != MLkCGErrorSuccess) {
        Log(LOG_W, @"[diag] System hotkey capture refused (CGError %d), state kept at %@",
            error, self.systemHotkeysSuppressed ? @"suppressing" : @"released");
    }
}

- (void)restoreSystemHotkeySuppressionForReason:(NSString *)reason {
    if (!self.systemHotkeysSuppressed) {
        return;
    }
    int error = MLSystemGlobalHotkeysSetEnabled(YES);
    self.systemHotkeysSuppressed = MLSystemHotkeyStateAfter(error, NO, self.systemHotkeysSuppressed);
    Log(LOG_I, @"[diag] System hotkey capture released for %@ (CGError %d, now %@)",
        reason ?: @"unknown", error, self.systemHotkeysSuppressed ? @"still suppressed" : @"released");
}

- (void)logMouseClickDiagnosticsForPhase:(NSString *)phase event:(NSEvent *)event {
    NSPoint windowPoint = event.window == self.view.window ? event.locationInWindow : [self.view.window convertPointFromScreen:[self screenPointForMouseEvent:event]];
    NSPoint viewPoint = [self viewPointForMouseEvent:event];
    NSPoint screenPoint = [self screenPointForMouseEvent:event];
    NSPoint globalPoint = [NSEvent mouseLocation];
    BOOL insideView = NSPointInRect(viewPoint, self.view.bounds);

    short remoteTargetX = 0;
    short remoteTargetY = 0;
    short remoteTargetWidth = 0;
    short remoteTargetHeight = 0;
    BOOL hasRemoteTarget = [self.hidSupport absoluteMousePayloadForViewPoint:viewPoint
                                                               referenceSize:self.view.bounds.size
                                                               clampToBounds:YES
                                                                       hostX:&remoteTargetX
                                                                       hostY:&remoteTargetY
                                                              referenceWidth:&remoteTargetWidth
                                                             referenceHeight:&remoteTargetHeight];

    short remoteLastX = 0;
    short remoteLastY = 0;
    short remoteLastWidth = 0;
    short remoteLastHeight = 0;
    uint64_t remoteLastAgeMs = 0;
    NSString *remoteLastSource = nil;
    BOOL hasRemoteLast = [self.hidSupport getLastAbsolutePointerHostX:&remoteLastX
                                                                hostY:&remoteLastY
                                                       referenceWidth:&remoteLastWidth
                                                      referenceHeight:&remoteLastHeight
                                                                ageMs:&remoteLastAgeMs
                                                               source:&remoteLastSource];

    NSString *remoteTargetSummary = hasRemoteTarget
        ? [NSString stringWithFormat:@"(%d,%d)/%dx%d", remoteTargetX, remoteTargetY, remoteTargetWidth, remoteTargetHeight]
        : @"n/a";
    NSString *remoteLastSummary = hasRemoteLast
        ? [NSString stringWithFormat:@"(%d,%d)/%dx%d age=%llums src=%@",
           remoteLastX,
           remoteLastY,
           remoteLastWidth,
           remoteLastHeight,
           remoteLastAgeMs,
           remoteLastSource ?: @"unknown"]
        : @"n/a";

    NSString *summary = [NSString stringWithFormat:@"phase=%@ btn=%ld clickCount=%ld eventType=%ld localScreen=(%.1f,%.1f) global=(%.1f,%.1f) localWindow=(%.1f,%.1f) localView=(%.1f,%.1f) insideView=%d remoteTarget=%@ remoteLast=%@ captured=%d key=%d fullscreen=%d",
                         phase ?: @"unknown",
                         (long)event.buttonNumber,
                         (long)event.clickCount,
                         (long)event.type,
                         screenPoint.x,
                         screenPoint.y,
                         globalPoint.x,
                         globalPoint.y,
                         windowPoint.x,
                         windowPoint.y,
                         viewPoint.x,
                         viewPoint.y,
                         insideView ? 1 : 0,
                         remoteTargetSummary,
                         remoteLastSummary,
                         self.isMouseCaptured ? 1 : 0,
                         self.view.window.isKeyWindow ? 1 : 0,
                         [self isWindowFullscreen] ? 1 : 0];

    self.lastMouseClickDiagnosticsAtMs = [self nowMs];
    self.lastMouseClickDiagnosticsSummary = summary;
    self.lastMouseClickPhase = phase ?: @"unknown";
    self.lastMouseClickViewPoint = viewPoint;
    self.lastMouseClickInsideView = insideView;
    Log(LOG_D, @"[clickdiag] %@", summary);
}

- (void)logMouseExitDiagnosticsForEvent:(NSEvent *)event stage:(NSString *)stage {
    NSPoint eventPoint = [self viewPointForMouseEvent:event];
    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    NSRect bounds = self.view.bounds;
    uint64_t clickAgeMs = 0;
    if (self.lastMouseClickDiagnosticsAtMs > 0) {
        uint64_t now = [self nowMs];
        clickAgeMs = now >= self.lastMouseClickDiagnosticsAtMs ? (now - self.lastMouseClickDiagnosticsAtMs) : 0;
    }

    Log(LOG_I, @"[diag] Mouse exit event: stage=%@ owner=%@ source=%@ eventType=%ld eventView=(%.1f,%.1f) currentView=(%.1f,%.1f) insideEvent=%d insideCurrent=%d bounds=%.1fx%.1f clickAge=%llums lastClickPhase=%@ lastClickView=(%.1f,%.1f) lastClickInside=%d captured=%d key=%d main=%d fullscreen=%d",
        stage ?: @"unknown",
        [self freeMouseSemanticOwnerLabel],
        [self freeMouseSemanticSourceLabel],
        (long)event.type,
        eventPoint.x,
        eventPoint.y,
        currentPoint.x,
        currentPoint.y,
        NSPointInRect(eventPoint, bounds) ? 1 : 0,
        NSPointInRect(currentPoint, bounds) ? 1 : 0,
        bounds.size.width,
        bounds.size.height,
        clickAgeMs,
        self.lastMouseClickPhase ?: @"none",
        self.lastMouseClickViewPoint.x,
        self.lastMouseClickViewPoint.y,
        self.lastMouseClickInsideView ? 1 : 0,
        self.isMouseCaptured ? 1 : 0,
        self.view.window.isKeyWindow ? 1 : 0,
        self.view.window.isMainWindow ? 1 : 0,
        [self isWindowFullscreen] ? 1 : 0);
}

- (BOOL)hasRecentTopEdgeClickWithinMs:(uint64_t)maxAgeMs {
    if (self.lastMouseClickDiagnosticsAtMs == 0) {
        return NO;
    }

    uint64_t now = [self nowMs];
    if (now < self.lastMouseClickDiagnosticsAtMs || (now - self.lastMouseClickDiagnosticsAtMs) > maxAgeMs) {
        return NO;
    }

    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds) || !self.lastMouseClickInsideView) {
        return NO;
    }

    CGFloat topBand = MIN(48.0, MAX(24.0, bounds.size.height * 0.06));
    return self.lastMouseClickViewPoint.y >= NSMaxY(bounds) - topBand;
}

- (BOOL)shouldSuppressMouseExitedUncaptureForEvent:(NSEvent *)event {
    if (!self.isRemoteDesktopMode || !self.isMouseCaptured || ![self isWindowFullscreen]) {
        return NO;
    }
    if (![self hasRecentTopEdgeClickWithinMs:450]) {
        return NO;
    }

    NSRect bounds = self.view.bounds;
    NSPoint eventPoint = [self viewPointForMouseEvent:event];
    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    CGFloat topTolerance = 8.0;
    CGFloat sideTolerance = 32.0;
    BOOL eventNearTop = eventPoint.y >= NSMaxY(bounds) - topTolerance;
    BOOL currentNearTop = currentPoint.y >= NSMaxY(bounds) - topTolerance;
    CGFloat deltaX = eventPoint.x - currentPoint.x;
    if (deltaX < 0) {
        deltaX = -deltaX;
    }
    CGFloat deltaY = eventPoint.y - currentPoint.y;
    if (deltaY < 0) {
        deltaY = -deltaY;
    }
    CGFloat bogusDeltaXThreshold = MAX(160.0, bounds.size.width * 0.25);
    CGFloat bogusDeltaYThreshold = MAX(120.0, bounds.size.height * 0.20);
    BOOL eventLooksBogus = deltaX >= bogusDeltaXThreshold || deltaY >= bogusDeltaYThreshold;
    BOOL currentHorizontallyInside =
        currentPoint.x >= NSMinX(bounds) - sideTolerance &&
        currentPoint.x <= NSMaxX(bounds) + sideTolerance;
    BOOL clickHorizontallyInside =
        self.lastMouseClickViewPoint.x >= NSMinX(bounds) - sideTolerance &&
        self.lastMouseClickViewPoint.x <= NSMaxX(bounds) + sideTolerance;

    return (eventNearTop || currentNearTop || eventLooksBogus) &&
           currentHorizontallyInside &&
           clickHorizontallyInside &&
           [NSApp isActive] &&
           self.view.window.isKeyWindow;
}

- (void)logKeyLossDiagnosticsForStage:(NSString *)stage code:(NSString *)code reason:(NSString *)reason {
    NSWindow *window = self.view.window;
    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    NSRect bounds = self.view.bounds;
    BOOL pointerInside = NSPointInRect(currentPoint, bounds);
    BOOL windowInCurrentSpace = [self isWindowInCurrentSpace];

    NSString *clickAgeSummary = @"n/a";
    if (self.lastMouseClickDiagnosticsAtMs > 0) {
        uint64_t now = [self nowMs];
        uint64_t clickAgeMs = now >= self.lastMouseClickDiagnosticsAtMs ? (now - self.lastMouseClickDiagnosticsAtMs) : 0;
        clickAgeSummary = [NSString stringWithFormat:@"%llums", clickAgeMs];
    }

    Log(LOG_I, @"[diag] Key loss event: stage=%@ code=%@ reason=%@ appActive=%d currentSpace=%d key=%d main=%d captured=%d fullscreen=%d fullscreenTransition=%d pointerInside=%d currentView=(%.1f,%.1f) bounds=%.1fx%.1f recentTopEdge=%d clickAge=%@ lastClickPhase=%@ lastClickView=(%.1f,%.1f) lastClickInside=%d",
        stage ?: @"unknown",
        code ?: @"MUC000",
        reason ?: @"unspecified",
        [NSApp isActive] ? 1 : 0,
        windowInCurrentSpace ? 1 : 0,
        window.isKeyWindow ? 1 : 0,
        window.isMainWindow ? 1 : 0,
        self.isMouseCaptured ? 1 : 0,
        [self isWindowFullscreen] ? 1 : 0,
        self.fullscreenTransitionInProgress ? 1 : 0,
        pointerInside ? 1 : 0,
        currentPoint.x,
        currentPoint.y,
        bounds.size.width,
        bounds.size.height,
        [self hasRecentTopEdgeClickWithinMs:450] ? 1 : 0,
        clickAgeSummary,
        self.lastMouseClickPhase ?: @"none",
        self.lastMouseClickViewPoint.x,
        self.lastMouseClickViewPoint.y,
        self.lastMouseClickInsideView ? 1 : 0);
}

- (BOOL)shouldSuppressTransientKeyLossUncaptureForCode:(NSString *)code reason:(__unused NSString *)reason {
    if (!([code isEqualToString:@"MUC003"] || [code isEqualToString:@"MUC005"])) {
        return NO;
    }
    if (!self.isRemoteDesktopMode || !self.isMouseCaptured || ![self isWindowFullscreen]) {
        return NO;
    }
    if (![NSApp isActive]) {
        return NO;
    }
    if (self.stopStreamInProgress || self.reconnectInProgress || self.fullscreenTransitionInProgress) {
        return NO;
    }
    if (![self hasRecentTopEdgeClickWithinMs:450]) {
        return NO;
    }
    return [self isCurrentPointerInsideStreamView];
}

- (void)scheduleTransientKeyLossRecoveryWithReason:(NSString *)reason {
    [self ensureStreamWindowKeyIfPossible];

    __weak typeof(self) weakSelf = self;
    NSArray<NSNumber *> *delays = @[@0.06, @0.18, @0.40];
    for (NSNumber *delayNumber in delays) {
        NSTimeInterval delay = delayNumber.doubleValue;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isMouseCaptured) {
                return;
            }
            if (![NSApp isActive] || strongSelf.stopStreamInProgress || strongSelf.reconnectInProgress) {
                return;
            }
            Log(LOG_D, @"[diag] Transient key loss recovery attempt: reason=%@ delay=%.2f key=%d main=%d pointerInside=%d",
                reason ?: @"unknown",
                delay,
                strongSelf.view.window.isKeyWindow ? 1 : 0,
                strongSelf.view.window.isMainWindow ? 1 : 0,
                [strongSelf isCurrentPointerInsideStreamView] ? 1 : 0);
            [strongSelf ensureStreamWindowKeyIfPossible];
        });
    }
}

- (void)logPointerContextForReason:(NSString *)reason {
    NSPoint localViewPoint = [self currentMouseLocationInViewCoordinates];
    NSPoint globalPoint = [NSEvent mouseLocation];

    short remoteLastX = 0;
    short remoteLastY = 0;
    short remoteLastWidth = 0;
    short remoteLastHeight = 0;
    uint64_t remoteLastAgeMs = 0;
    NSString *remoteLastSource = nil;
    BOOL hasRemoteLast = [self.hidSupport getLastAbsolutePointerHostX:&remoteLastX
                                                                hostY:&remoteLastY
                                                       referenceWidth:&remoteLastWidth
                                                      referenceHeight:&remoteLastHeight
                                                                ageMs:&remoteLastAgeMs
                                                               source:&remoteLastSource];

    NSString *lastClickSummary = @"none";
    if (self.lastMouseClickDiagnosticsSummary.length > 0 && self.lastMouseClickDiagnosticsAtMs > 0) {
        uint64_t now = [self nowMs];
        uint64_t ageMs = now >= self.lastMouseClickDiagnosticsAtMs ? (now - self.lastMouseClickDiagnosticsAtMs) : 0;
        lastClickSummary = [NSString stringWithFormat:@"age=%llums %@", ageMs, self.lastMouseClickDiagnosticsSummary];
    }

    Log(LOG_D, @"[clickdiag] trigger=%@ owner=%@ source=%@ localView=(%.1f,%.1f) global=(%.1f,%.1f) remoteLast=%@ lastClick=%@",
        reason ?: @"unknown",
        [self freeMouseSemanticOwnerLabel],
        [self freeMouseSemanticSourceLabel],
        localViewPoint.x,
        localViewPoint.y,
        globalPoint.x,
        globalPoint.y,
        hasRemoteLast
            ? [NSString stringWithFormat:@"(%d,%d)/%dx%d age=%llums src=%@",
               remoteLastX,
               remoteLastY,
               remoteLastWidth,
               remoteLastHeight,
               remoteLastAgeMs,
               remoteLastSource ?: @"unknown"]
            : @"n/a",
        lastClickSummary);
}

- (BOOL)hasPressedMouseButtonsForCaptureTransition {
    return [NSEvent pressedMouseButtons] != 0 || [self.hidSupport hasPressedMouseButtons];
}

- (void)requestMouseUncaptureWhenSafeWithReason:(NSString *)reason {
    [self requestMouseUncaptureWhenSafeWithReason:reason code:@"MUC000"];
}

- (void)logMouseUncaptureStage:(NSString *)stage code:(NSString *)code reason:(NSString *)reason {
    NSString *resolvedStage = stage.length > 0 ? stage : @"unknown";
    NSString *resolvedCode = code.length > 0 ? code : @"MUC000";
    NSString *resolvedReason = reason.length > 0 ? reason : @"unspecified";
    NSUInteger pressedButtons = [NSEvent pressedMouseButtons];
    BOOL windowKey = self.view.window != nil && self.view.window.isKeyWindow;
    BOOL windowMain = self.view.window != nil && self.view.window.isMainWindow;
    Log(LOG_I, @"[diag] Mouse uncapture: stage=%@ code=%@ reason=%@ owner=%@ source=%@ captured=%d hidden=%ld input=%d buttons=%lu key=%d main=%d fullscreen=%d",
        resolvedStage,
        resolvedCode,
        resolvedReason,
        [self freeMouseSemanticOwnerLabel],
        [self freeMouseSemanticSourceLabel],
        self.isMouseCaptured ? 1 : 0,
        (long)self.cursorHiddenCounter,
        self.hidSupport.shouldSendInputEvents ? 1 : 0,
        (unsigned long)pressedButtons,
        windowKey ? 1 : 0,
        windowMain ? 1 : 0,
        [self isWindowFullscreen] ? 1 : 0);
    // The commit stage is the one the pointer report is read for: the request and
    // skip stages say where an uncapture went, but only the commit says it happened,
    // and an Agent that tails the stream wants the moment, not the detour.
    if ([resolvedStage isEqualToString:@"commit"]) {
        [AIEventEmitter emit:@"mouse_capture"
                       data:@{@"captured": @NO,
                              @"stage": resolvedStage,
                              @"code": resolvedCode,
                              @"reason": resolvedReason}];
    }
}

- (void)requestMouseUncaptureWhenSafeWithReason:(NSString *)reason code:(NSString *)code {
    [self logMouseUncaptureStage:@"request-safe" code:code reason:reason];
    if (!self.isMouseCaptured) {
        self.pendingMouseUncaptureAfterButtonsReleased = NO;
        self.pendingMouseUncaptureRecheckScheduled = NO;
        self.pendingMouseUncaptureDiagnosticCode = nil;
        self.pendingMouseUncaptureDiagnosticReason = nil;
        [self logMouseUncaptureStage:@"skip-not-captured" code:code reason:reason];
        return;
    }

    // Once another application owns focus we may never receive its mouse-up.
    // Local drag handoff may defer; loss of application ownership may not.
    if (!NSApp.isActive || self.view.window == nil) {
        [self uncaptureMouseWithCode:code reason:reason];
        return;
    }

    if ([self hasPressedMouseButtonsForCaptureTransition]) {
        self.pendingMouseUncaptureAfterButtonsReleased = YES;
        self.pendingMouseUncaptureDiagnosticCode = code.length > 0 ? code : @"MUC000";
        self.pendingMouseUncaptureDiagnosticReason = reason ?: @"unspecified";
        [self logMouseUncaptureStage:@"deferred" code:self.pendingMouseUncaptureDiagnosticCode reason:self.pendingMouseUncaptureDiagnosticReason];
        return;
    }

    self.pendingMouseUncaptureAfterButtonsReleased = NO;
    self.pendingMouseUncaptureRecheckScheduled = NO;
    self.pendingMouseUncaptureDiagnosticCode = nil;
    self.pendingMouseUncaptureDiagnosticReason = nil;
    [self uncaptureMouseWithCode:code reason:reason];
}

- (BOOL)shouldDelayDeferredMouseUncaptureCommit {
    NSString *code = self.pendingMouseUncaptureDiagnosticCode;
    if (!([code isEqualToString:@"MUC003"] ||
          [code isEqualToString:@"MUC005"] ||
          [code isEqualToString:@"MUC006"])) {
        return NO;
    }
    if (!self.isRemoteDesktopMode || ![self isWindowFullscreen]) {
        return NO;
    }
    if (self.stopStreamInProgress || self.reconnectInProgress || self.fullscreenTransitionInProgress) {
        return NO;
    }
    if (![self isCurrentPointerInsideStreamView]) {
        return NO;
    }
    return YES;
}

- (void)scheduleDeferredMouseUncaptureRecheckIfNeeded {
    if (self.pendingMouseUncaptureRecheckScheduled ||
        !self.pendingMouseUncaptureAfterButtonsReleased) {
        return;
    }

    self.pendingMouseUncaptureRecheckScheduled = YES;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(MLDeferredMouseUncaptureRecoveryDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }
        strongSelf.pendingMouseUncaptureRecheckScheduled = NO;
        [strongSelf completeDeferredMouseUncaptureIfNeeded];
    });
}

- (void)completeDeferredMouseUncaptureIfNeeded {
    if (!self.pendingMouseUncaptureAfterButtonsReleased) {
        return;
    }
    if ([self hasPressedMouseButtonsForCaptureTransition]) {
        return;
    }

    self.pendingMouseUncaptureAfterButtonsReleased = NO;
    if (!self.isMouseCaptured) {
        [self logMouseUncaptureStage:@"deferred-skip-not-captured"
                                code:self.pendingMouseUncaptureDiagnosticCode
                              reason:self.pendingMouseUncaptureDiagnosticReason];
        self.pendingMouseUncaptureRecheckScheduled = NO;
        self.pendingMouseUncaptureDiagnosticCode = nil;
        self.pendingMouseUncaptureDiagnosticReason = nil;
        return;
    }

    if ([self canCaptureMouseNow]) {
        [self logMouseUncaptureStage:@"deferred-canceled-recovered"
                                code:self.pendingMouseUncaptureDiagnosticCode
                              reason:self.pendingMouseUncaptureDiagnosticReason];
        self.pendingMouseUncaptureRecheckScheduled = NO;
        self.pendingMouseUncaptureDiagnosticCode = nil;
        self.pendingMouseUncaptureDiagnosticReason = nil;
        return;
    }

    if ([self shouldDelayDeferredMouseUncaptureCommit]) {
        self.pendingMouseUncaptureAfterButtonsReleased = YES;
        [self logMouseUncaptureStage:@"deferred-wait-recovery"
                                code:self.pendingMouseUncaptureDiagnosticCode
                              reason:self.pendingMouseUncaptureDiagnosticReason];
        [self scheduleDeferredMouseUncaptureRecheckIfNeeded];
        return;
    }

    NSString *code = self.pendingMouseUncaptureDiagnosticCode;
    NSString *reason = self.pendingMouseUncaptureDiagnosticReason;
    self.pendingMouseUncaptureRecheckScheduled = NO;
    self.pendingMouseUncaptureDiagnosticCode = nil;
    self.pendingMouseUncaptureDiagnosticReason = nil;
    [self logMouseUncaptureStage:@"deferred-commit" code:code reason:reason];
    [self uncaptureMouseWithCode:code reason:reason];
}

- (BOOL)supportsRemoteDesktopCursorSync {
    return self.isRemoteDesktopMode;
}

- (BOOL)usesAbsoluteRemoteDesktopPointerSync {
    if (![self supportsRemoteDesktopCursorSync]) {
        return NO;
    }
    if (self.hidSupport != nil) {
        return [self.hidSupport shouldUseAbsolutePointerPathForCurrentConfiguration];
    }
    return ![SettingsClass shouldUseHybridFreeMouseMotionFor:self.app.host.uuid];
}

- (BOOL)rearmReasonAlreadySyncedRemoteCursorFromEvent:(NSString *)reason {
    static NSSet<NSString *> *eventSyncedReasons;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        eventSyncedReasons = [NSSet setWithArray:@[
            @"mouse-entered-view",
            @"free-mouse-pointer-engaged",
            @"free-mouse-edge-return",
        ]];
    });

    return reason != nil && [eventSyncedReasons containsObject:reason];
}

- (void)syncRemoteCursorToCurrentPointerClamped {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext] || !self.view.window) {
        return;
    }
    if (self.edgeMenuTemporaryReleaseActive || self.edgeMenuDragging || self.edgeMenuMenuVisible) {
        return;
    }

    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    if (! [self usesAbsoluteRemoteDesktopPointerSync]) {
        NSRect toleranceBounds = NSInsetRect(self.view.bounds, -2.0, -2.0);
        if (!NSPointInRect(currentPoint, toleranceBounds)) {
            return;
        }
    }
    [self.hidSupport updateFreeMouseVirtualCursorAnchorWithViewPoint:currentPoint
                                                      referenceSize:self.view.bounds.size];
    [self.hidSupport sendAbsoluteMousePositionForViewPoint:currentPoint
                                             referenceSize:self.view.bounds.size
                                             clampToBounds:YES];
}

- (void)reconcileHybridFreeMouseAnchorToCurrentPointer {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext] || !self.view.window) {
        return;
    }
    if (self.edgeMenuTemporaryReleaseActive || self.edgeMenuDragging || self.edgeMenuMenuVisible) {
        return;
    }
    if (![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return;
    }

    if (!self.hasCoreHIDFreeMouseLastTruthPoint) {
        return;
    }

    NSPoint currentPoint = self.coreHIDFreeMouseLastTruthPoint;
    NSRect toleranceBounds = NSInsetRect(self.view.bounds, -2.0, -2.0);
    if (!NSPointInRect(currentPoint, toleranceBounds)) {
        return;
    }

    [self.hidSupport reconcileFreeMouseVirtualCursorToViewPoint:currentPoint
                                                  referenceSize:self.view.bounds.size
                                            correctionThreshold:MLCoreHIDFreeMouseCorrectionThreshold];
}

- (NSPoint)resolvedAbsoluteSyncViewPointForMouseEvent:(NSEvent *)event
                                        clampToBounds:(BOOL)clampToBounds
                                               reason:(NSString *)reason {
    NSPoint eventPoint = [self viewPointForMouseEvent:event];
    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        return eventPoint;
    }
    if (!clampToBounds || !self.isRemoteDesktopMode || !self.isMouseCaptured || ![self isWindowFullscreen]) {
        return eventPoint;
    }

    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds)) {
        return eventPoint;
    }

    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    BOOL eventInside = NSPointInRect(eventPoint, bounds);
    BOOL currentInside = NSPointInRect(currentPoint, bounds);
    if (!currentInside) {
        return eventPoint;
    }

    CGFloat deltaX = eventPoint.x - currentPoint.x;
    if (deltaX < 0) {
        deltaX = -deltaX;
    }
    CGFloat deltaY = eventPoint.y - currentPoint.y;
    if (deltaY < 0) {
        deltaY = -deltaY;
    }
    CGFloat bogusDeltaXThreshold = MAX(160.0, bounds.size.width * 0.25);
    CGFloat bogusDeltaYThreshold = MAX(120.0, bounds.size.height * 0.20);
    BOOL eventLooksBogus = !eventInside || deltaX >= bogusDeltaXThreshold || deltaY >= bogusDeltaYThreshold;
    if (!eventLooksBogus) {
        return eventPoint;
    }

    if (![self hasRecentTopEdgeClickWithinMs:1600]) {
        return eventPoint;
    }

    Log(LOG_D, @"[diag] Absolute sync fallback: reason=%@ eventView=(%.1f,%.1f) currentView=(%.1f,%.1f) eventInside=%d currentInside=%d",
        reason ?: @"unknown",
        eventPoint.x,
        eventPoint.y,
        currentPoint.x,
        currentPoint.y,
        eventInside ? 1 : 0,
        currentInside ? 1 : 0);
    return currentPoint;
}

- (void)syncRemoteCursorToMouseEvent:(NSEvent *)event clampToBounds:(BOOL)clampToBounds {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext] || !self.view.window) {
        return;
    }
    if (self.edgeMenuTemporaryReleaseActive || self.edgeMenuDragging || self.edgeMenuMenuVisible) {
        return;
    }

    NSPoint resolvedPoint = [self resolvedAbsoluteSyncViewPointForMouseEvent:event
                                                               clampToBounds:clampToBounds
                                                                      reason:@"event-sync"];
    [self.hidSupport updateFreeMouseVirtualCursorAnchorWithViewPoint:resolvedPoint
                                                      referenceSize:self.view.bounds.size];
    [self.hidSupport sendAbsoluteMousePositionForViewPoint:resolvedPoint
                                             referenceSize:self.view.bounds.size
                                             clampToBounds:clampToBounds];
}

- (void)syncRemoteCursorBeforeMouseButtonEvent:(NSEvent *)event {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext]) {
        return;
    }

    NSPoint point = [self viewPointForMouseEvent:event];
    if (!NSPointInRect(point, self.view.bounds)) {
        return;
    }

    [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
    self.pendingHybridRemoteCursorSync = NO;
}

- (void)dispatchMouseButton:(int)button pressed:(BOOL)pressed event:(NSEvent *)event {
    if (![self supportsRemoteDesktopCursorSync] || ![self hasReadyInputContext]) {
        if (pressed) {
            [self.hidSupport mouseDown:event withButton:button];
        } else {
            [self.hidSupport mouseUp:event withButton:button];
        }
        return;
    }

    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] &&
        ![self shouldUseCoreHIDVirtualSemanticLocation]) {
        if (pressed) {
            [self.hidSupport mouseDown:event withButton:button];
        } else {
            [self.hidSupport mouseUp:event withButton:button];
        }
        return;
    }

    NSPoint point = [self viewPointForMouseEvent:event];
    if (!NSPointInRect(point, self.view.bounds)) {
        if (pressed) {
            [self.hidSupport mouseDown:event withButton:button];
        } else {
            [self.hidSupport mouseUp:event withButton:button];
        }
        return;
    }

    NSPoint resolvedPoint = [self resolvedAbsoluteSyncViewPointForMouseEvent:event
                                                               clampToBounds:YES
                                                                      reason:@"button-sync"];
    [self.hidSupport updateFreeMouseVirtualCursorAnchorWithViewPoint:resolvedPoint
                                                      referenceSize:self.view.bounds.size];
    [self.hidSupport sendMouseButton:button
                             pressed:pressed
                   syncedToViewPoint:resolvedPoint
                       referenceSize:self.view.bounds.size
                       clampToBounds:YES];
    self.pendingHybridRemoteCursorSync = NO;
}

- (BOOL)consumePendingHybridRemoteCursorSyncForEvent:(NSEvent *)event reason:(NSString *)reason {
    if (!self.pendingHybridRemoteCursorSync ||
        !self.isRemoteDesktopMode ||
        !self.isMouseCaptured ||
        ![self supportsRemoteDesktopCursorSync]) {
        return NO;
    }

    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] &&
        ![self shouldUseCoreHIDVirtualSemanticLocation]) {
        return NO;
    }

    [self reassertHiddenLocalCursorIfNeededWithReason:reason ?: @"hybrid-free-mouse-sync"];
    [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
    self.pendingHybridRemoteCursorSync = NO;
    Log(LOG_D, @"[diag] Hybrid free mouse cursor sync completed: reason=%@",
        reason ?: @"unknown");
    return YES;
}



- (MLFreeMouseExitEdge)freeMouseExitEdgeForOutsideViewPoint:(NSPoint)point {
    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds) || NSPointInRect(point, bounds)) {
        return MLFreeMouseExitEdgeNone;
    }

    CGFloat leftOverflow = point.x < NSMinX(bounds) ? (NSMinX(bounds) - point.x) : 0.0;
    CGFloat rightOverflow = point.x > NSMaxX(bounds) ? (point.x - NSMaxX(bounds)) : 0.0;
    CGFloat bottomOverflow = point.y < NSMinY(bounds) ? (NSMinY(bounds) - point.y) : 0.0;
    CGFloat topOverflow = point.y > NSMaxY(bounds) ? (point.y - NSMaxY(bounds)) : 0.0;

    CGFloat bestOverflow = 0.0;
    MLFreeMouseExitEdge bestEdge = MLFreeMouseExitEdgeNone;
    if (leftOverflow > bestOverflow) {
        bestOverflow = leftOverflow;
        bestEdge = MLFreeMouseExitEdgeLeft;
    }
    if (rightOverflow > bestOverflow) {
        bestOverflow = rightOverflow;
        bestEdge = MLFreeMouseExitEdgeRight;
    }
    if (bottomOverflow > bestOverflow) {
        bestOverflow = bottomOverflow;
        bestEdge = MLFreeMouseExitEdgeBottom;
    }
    if (topOverflow > bestOverflow) {
        bestOverflow = topOverflow;
        bestEdge = MLFreeMouseExitEdgeTop;
    }

    return bestEdge;
}

- (MLFreeMouseExitEdge)freeMouseExitEdgeForEvent:(NSEvent *)event {
    if (!self.isRemoteDesktopMode || !self.isMouseCaptured) {
        return MLFreeMouseExitEdgeNone;
    }
    if (![self isWindowFullscreen] && ![self isWindowBorderlessMode]) {
        return MLFreeMouseExitEdgeNone;
    }
    if (!self.view.window || !self.view.window.isKeyWindow) {
        return MLFreeMouseExitEdgeNone;
    }

    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds)) {
        return MLFreeMouseExitEdgeNone;
    }

    BOOL tightHandoff = [self shouldUseCoreHIDTightFreeMouseHandoff];
    NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
    NSPoint point = tightHandoff
        ? currentPoint
        : [self boundaryInteractionViewPointForMouseEvent:event];
    CGFloat threshold = tightHandoff ? MLCoreHIDFreeMouseExitThreshold : 2.0;

    MLFreeMouseExitEdge currentPointerExitEdge = [self freeMouseExitEdgeForOutsideViewPoint:currentPoint];
    if (currentPointerExitEdge != MLFreeMouseExitEdgeNone) {
        return currentPointerExitEdge;
    }

    MLFreeMouseExitEdge semanticExitEdge = [self freeMouseExitEdgeForOutsideViewPoint:point];
    if (tightHandoff && semanticExitEdge != MLFreeMouseExitEdgeNone) {
        return semanticExitEdge;
    }
    if (!tightHandoff && semanticExitEdge != MLFreeMouseExitEdgeNone) {
        return semanticExitEdge;
    }

    BOOL pushingLeft = point.x <= NSMinX(bounds) + threshold && event.deltaX < 0.0;
    BOOL pushingRight = point.x >= NSMaxX(bounds) - threshold && event.deltaX > 0.0;
    BOOL pushingBottom = point.y <= NSMinY(bounds) + threshold && event.deltaY < 0.0;
    BOOL pushingTop = point.y >= NSMaxY(bounds) - threshold && event.deltaY > 0.0;

    MLFreeMouseExitEdge candidateEdge = semanticExitEdge;
    if (candidateEdge == MLFreeMouseExitEdgeNone) {
        if (pushingLeft) {
            candidateEdge = MLFreeMouseExitEdgeLeft;
        } else if (pushingRight) {
            candidateEdge = MLFreeMouseExitEdgeRight;
        } else if (pushingBottom) {
            candidateEdge = MLFreeMouseExitEdgeBottom;
        } else if (pushingTop) {
            candidateEdge = MLFreeMouseExitEdgeTop;
        }
    }

    if (tightHandoff && candidateEdge != MLFreeMouseExitEdgeNone) {
        return candidateEdge;
    }

    if (pushingLeft) return MLFreeMouseExitEdgeLeft;
    if (pushingRight) return MLFreeMouseExitEdgeRight;
    if (pushingBottom) return MLFreeMouseExitEdgeBottom;
    if (pushingTop) return MLFreeMouseExitEdgeTop;
    return MLFreeMouseExitEdgeNone;
}

- (BOOL)shouldUncaptureFreeMouseForComputedExitEdge:(MLFreeMouseExitEdge)exitEdge {
    if (exitEdge == MLFreeMouseExitEdgeNone) {
        return NO;
    }

    uint64_t now = [self nowMs];
    if (self.suppressFreeMouseEdgeUncaptureUntilMs > now) {
        return NO;
    }
    if ([self hasPressedMouseButtonsForCaptureTransition]) {
        return NO;
    }
    return YES;
}

- (NSPoint)preferredFreeMouseExitSyncViewPointForEvent:(NSEvent *)event
                                              exitEdge:(MLFreeMouseExitEdge)exitEdge {
    NSPoint semanticPoint = [self boundaryInteractionViewPointForMouseEvent:event];
    if (![self shouldUseCoreHIDTightFreeMouseHandoff] || exitEdge == MLFreeMouseExitEdgeNone) {
        return semanticPoint;
    }

    return MLClampFreeMousePointToExitEdge(semanticPoint, self.view.bounds, exitEdge);
}

- (BOOL)shouldUncaptureFreeMouseForEdgeEvent:(NSEvent *)event {
    return [self shouldUncaptureFreeMouseForComputedExitEdge:[self freeMouseExitEdgeForEvent:event]];
}

- (void)beginFreeMouseEdgeReentryForExitEdge:(MLFreeMouseExitEdge)exitEdge {
    if (exitEdge == MLFreeMouseExitEdgeNone || !self.view.window || !self.isRemoteDesktopMode || self.isMouseCaptured) {
        return;
    }

    self.pendingFreeMouseReentryEdge = exitEdge;
    self.pendingFreeMouseReentryAtMs = [self nowMs];
    self.view.window.acceptsMouseMovedEvents = YES;
}

- (BOOL)shouldRecaptureFreeMouseAfterEdgeUncaptureForEvent:(NSEvent *)event {
    if (self.pendingFreeMouseReentryEdge == MLFreeMouseExitEdgeNone || self.isMouseCaptured || !self.view.window || !self.isRemoteDesktopMode) {
        return NO;
    }

    uint64_t now = [self nowMs];
    CGFloat reentryDelayMs = [self freeMouseReentryDelayMsForCurrentConfiguration];
    if (now < self.pendingFreeMouseReentryAtMs || (now - self.pendingFreeMouseReentryAtMs) < (uint64_t)reentryDelayMs) {
        return NO;
    }

    NSRect bounds = self.view.bounds;
    if (NSIsEmptyRect(bounds)) {
        return NO;
    }

    NSPoint point = [self shouldUseCoreHIDTightFreeMouseHandoff]
        ? [self currentMouseLocationInViewCoordinates]
        : [self viewPointForMouseEvent:event];
    CGFloat reentryInset = [self freeMouseReentryInsetForCurrentConfiguration];
    switch (self.pendingFreeMouseReentryEdge) {
        case MLFreeMouseExitEdgeLeft:
            return event.deltaX > 0.0 && point.x >= NSMinX(bounds) + reentryInset;
        case MLFreeMouseExitEdgeRight:
            return event.deltaX < 0.0 && point.x <= NSMaxX(bounds) - reentryInset;
        case MLFreeMouseExitEdgeTop:
            return event.deltaY < 0.0 && point.y <= NSMaxY(bounds) - reentryInset;
        case MLFreeMouseExitEdgeBottom:
            return event.deltaY > 0.0 && point.y >= NSMinY(bounds) + reentryInset;
        case MLFreeMouseExitEdgeNone:
        default:
            return NO;
    }
}

- (BOOL)recaptureFreeMouseAfterEdgeUncaptureIfNeededForEvent:(NSEvent *)event {
    if (self.edgeMenuTemporaryReleaseActive) {
        return NO;
    }

    if (![self shouldRecaptureFreeMouseAfterEdgeUncaptureForEvent:event]) {
        return NO;
    }

    NSPoint syncPoint = [self shouldUseCoreHIDTightFreeMouseHandoff]
        ? [self currentMouseLocationInViewCoordinates]
        : [self viewPointForMouseEvent:event];
    [self prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded];
    [self syncRemoteCursorToViewPoint:syncPoint clampToBounds:YES];
    [self ensureStreamWindowKeyIfPossible];
    [self rearmMouseCaptureIfPossibleWithReason:@"free-mouse-edge-return"];
    if (self.isMouseCaptured) {
        self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
        self.pendingFreeMouseReentryAtMs = 0;
        return YES;
    }
    return NO;
}

- (BOOL)attemptPendingMouseExitedRecaptureIfNeededForEvent:(NSEvent *)event {
    if (!self.pendingMouseExitedRecapture || self.isMouseCaptured || !self.isRemoteDesktopMode || event == nil) {
        return NO;
    }

    if (!NSPointInRect([self viewPointForMouseEvent:event], self.view.bounds)) {
        return NO;
    }

    self.isMouseInsideView = YES;
    self.globalInactivePointerInsideStreamView = YES;

    if ([self usesAbsoluteRemoteDesktopPointerSync] ||
        [self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        [self prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded];
        [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
    }

    [self ensureStreamWindowKeyIfPossible];
    [self rearmMouseCaptureIfPossibleWithReason:@"mouse-exited-view-reentry"];
    if (self.isMouseCaptured) {
        self.pendingMouseExitedRecapture = NO;
        [self refreshMouseMovedAcceptanceState];
        return YES;
    }

    return NO;
}

- (BOOL)captureFreeMouseIfNeededForEvent:(NSEvent *)event {
    if (self.userReleasedInput) return NO;
    if (self.edgeMenuButtonExpanded || self.edgeMenuTemporaryReleaseActive) {
        [self updateEdgeMenuPointerInsideForPoint:[self currentMouseLocationInViewCoordinates]];
        if (self.edgeMenuPointerInside || self.edgeMenuDragging || self.edgeMenuMenuVisible) {
            return NO;
        }

        [self deactivateEdgeMenuTemporaryReleaseAndRecaptureIfNeeded:YES];
        if (self.isMouseCaptured) {
            return YES;
        }
    }

    if (!self.isRemoteDesktopMode || self.isMouseCaptured) {
        return NO;
    }

    if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
        if (self.pendingFreeMouseReentryEdge != MLFreeMouseExitEdgeNone ||
            self.pendingMouseExitedRecapture ||
            ![self isCurrentPointerInsideStreamView]) {
            return NO;
        }
    }

    [self prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded];
    [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
    [self rearmMouseCaptureIfPossibleWithReason:@"free-mouse-pointer-engaged"];
    return self.isMouseCaptured;
}

- (BOOL)hasReadyInputContext {
    void *inputContext = self.hidSupport.inputContext ?: self.controllerSupport.inputContext;
    if (inputContext == NULL) {
        return NO;
    }

    PML_INPUT_STREAM_CONTEXT ctx = (PML_INPUT_STREAM_CONTEXT)inputContext;
    return ctx != NULL && LiInputContextIsInitialized(ctx);
}

- (BOOL)edgeMenuOwnsPointer {
    return self.edgeMenuTemporaryReleaseActive || self.edgeMenuButtonExpanded;
}

- (BOOL)canCaptureMouseNow {
    if (self.userReleasedInput || [self edgeMenuOwnsPointer]) {
        return NO;
    }
    NSWindow *window = self.view.window;
    if (!window || !window.isKeyWindow) {
        return NO;
    }
    if (![NSApp isActive]) {
        return NO;
    }
    if (self.stopStreamInProgress || self.reconnectInProgress || self.spaceTransitionInProgress) {
        return NO;
    }
    if (![self isWindowInCurrentSpace]) {
        return NO;
    }
    return [self hasReadyInputContext];
}

- (NSString *)mouseCaptureBlockerReason {
    if (self.userReleasedInput) return @"user-released-input";
    if ([self edgeMenuOwnsPointer]) {
        return @"edge-menu-active";
    }
    NSWindow *window = self.view.window;
    if (!window) {
        return @"window-nil";
    }
    if (!window.isKeyWindow) {
        return @"window-not-key";
    }
    if (![NSApp isActive]) {
        return @"app-inactive";
    }
    if (self.stopStreamInProgress) {
        return @"stop-in-progress";
    }
    if (self.reconnectInProgress) {
        return @"reconnect-in-progress";
    }
    if (self.spaceTransitionInProgress) {
        return @"space-transition";
    }
    if (![self isWindowInCurrentSpace]) {
        return @"window-not-current-space";
    }
    if (![self hasReadyInputContext]) {
        return @"input-context-unready";
    }
    return @"unknown";
}

- (void)ensureStreamWindowKeyIfPossible {
    NSWindow *window = self.view.window;
    if (!window || window.isKeyWindow) {
        return;
    }
    if (self.stopStreamInProgress || self.reconnectInProgress || self.spaceTransitionInProgress) {
        return;
    }
    if (![self isWindowInCurrentSpace]) {
        return;
    }
    
    // If the app is not active, activate it first so the window can become key.
    // This fixes the "first click lost" issue where the OS consumes the first
    // click for window activation instead of dispatching it to the app.
    if (![NSApp isActive]) {
        [NSApp activateIgnoringOtherApps:YES];
    }
    
    @try {
        [window makeKeyWindow];
    } @catch (NSException *exception) {
        Log(LOG_W, @"[diag] Failed to make stream window key: %@", exception.reason ?: @"unknown");
    }
}

- (void)refreshMouseMovedAcceptanceState {
    NSWindow *window = self.view.window;
    if (!window) {
        [self.hidSupport setFreeMouseVirtualCursorActive:NO];
        return;
    }

    BOOL shouldAccept = self.userReleasedInput || self.isMouseCaptured ||
                        [self edgeMenuOwnsPointer] ||
                        (self.edgeSensorSummonEnabled && [self edgeMenuCanInteract] && [self edgeMenuShouldBeVisible]) ||
                        (self.pendingMouseExitedRecapture && self.isRemoteDesktopMode);
    window.acceptsMouseMovedEvents = shouldAccept;

    BOOL shouldActivateVirtualCursor = self.isRemoteDesktopMode &&
                                       self.isMouseCaptured &&
                                       !self.stopStreamInProgress &&
                                       !self.reconnectInProgress &&
                                       !self.edgeMenuTemporaryReleaseActive &&
                                       !self.edgeMenuDragging &&
                                       !self.edgeMenuMenuVisible &&
                                       [self hasReadyInputContext];
    [self.hidSupport setFreeMouseVirtualCursorActive:shouldActivateVirtualCursor];
    if (shouldActivateVirtualCursor && [self isCurrentPointerInsideStreamView]) {
        BOOL hasVirtualAnchor = NO;
        if ([self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration]) {
            hasVirtualAnchor = [self.hidSupport getFreeMouseVirtualCursorPoint:NULL referenceSize:NULL];
        }
        if (![self.hidSupport shouldUseCoreHIDFreeMouseAbsoluteSyncForCurrentConfiguration] || !hasVirtualAnchor) {
            [self.hidSupport updateFreeMouseVirtualCursorAnchorWithViewPoint:[self currentMouseLocationInViewCoordinates]
                                                              referenceSize:self.view.bounds.size];
        }
    }
}

- (void)rearmMouseCaptureIfPossibleWithReason:(NSString *)reason {
    if (self.isRemoteDesktopMode && ![self reasonAllowsImmediateCaptureInFreeMouseMode:reason]) {
        return;
    }

    if (self.userReleasedInput || [self edgeMenuOwnsPointer]) {
        return;
    }

    if (self.isMouseCaptured) {
        self.pendingMouseCaptureRetryToken += 1;
        return;
    }

    if (![self canCaptureMouseNow]) {
        NSString *blocker = [self mouseCaptureBlockerReason];
        [self noteInputDiagnosticsRearmSkippedWithBlocker:blocker];
        Log(LOG_D, @"[diag] Rearm skipped: reason=%@ blocker=%@",
            reason ?: @"unknown",
            blocker);
        return;
    }

    if (self.isRemoteDesktopMode &&
        [self remoteDesktopCaptureReasonRequiresPointerInside:reason] &&
        ![self isCurrentPointerInsideStreamView]) {
        [self noteInputDiagnosticsRearmDeferred:reason];
        Log(LOG_D, @"[diag] Rearm deferred until pointer re-enters stream view: reason=%@",
            reason ?: @"unknown");
        return;
    }

    self.pendingMouseCaptureRetryToken += 1;
    [self noteInputDiagnosticsRearmRequested:reason];
    Log(LOG_D, @"[diag] Rearming mouse capture: reason=%@", reason ?: @"unknown");
    uint64_t suppressionMs = [self freeMouseEdgeUncaptureSuppressionDurationMsForReason:reason];
    if (suppressionMs > 0) {
        self.suppressFreeMouseEdgeUncaptureUntilMs = [self nowMs] + suppressionMs;
        self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
        self.pendingFreeMouseReentryAtMs = 0;
    }
    if ([self usesAbsoluteRemoteDesktopPointerSync] &&
        ![self rearmReasonAlreadySyncedRemoteCursorFromEvent:reason] &&
        [self isCurrentPointerInsideStreamView]) {
        [self syncRemoteCursorToCurrentPointerClamped];
    }
    [self captureMouse];
}

- (void)applyLiveMouseSettingsRefreshForSetting:(NSString *)setting {
    if (self.stopStreamInProgress || self.reconnectInProgress) {
        return;
    }

    NSString *desiredMode = [SettingsClass mouseModeFor:self.app.host.uuid];
    BOOL wantsRemoteDesktopMode = [desiredMode isEqualToString:@"remote"];
    if (wantsRemoteDesktopMode != self.isRemoteDesktopMode) {
        [self applyMouseModeNamed:desiredMode showNotification:NO];
        return;
    }

    [self refreshEdgeSensorSummonPreference];
    self.pendingHybridRemoteCursorSync = self.isRemoteDesktopMode &&
                                         [SettingsClass shouldUseHybridFreeMouseMotionFor:self.app.host.uuid];
    [self.hidSupport refreshMouseInputConfiguration];
    [self refreshMouseMovedAcceptanceState];

    if (self.isMouseCaptured &&
        [self usesAbsoluteRemoteDesktopPointerSync] &&
        !self.pendingHybridRemoteCursorSync &&
        [self isCurrentPointerInsideStreamView]) {
        [self syncRemoteCursorToCurrentPointerClamped];
    }

    Log(LOG_D, @"[diag] Live mouse setting refresh applied: setting=%@ remoteDesktop=%d hybrid=%d captured=%d",
        setting ?: @"unknown",
        self.isRemoteDesktopMode ? 1 : 0,
        self.pendingHybridRemoteCursorSync ? 1 : 0,
        self.isMouseCaptured ? 1 : 0);
}

- (void)applyMouseModeNamed:(NSString *)newMode showNotification:(BOOL)showNotification {
    [self resetEdgeSensorPointerState];
    NSString *currentMode = [SettingsClass mouseModeFor:self.app.host.uuid];
    BOOL newRemoteDesktopMode = [newMode isEqualToString:@"remote"];
    BOOL storedModeMatches = (currentMode == nil && newMode == nil) || [currentMode isEqualToString:newMode];
    BOOL runtimeModeMatches = self.isRemoteDesktopMode == newRemoteDesktopMode;
    if (storedModeMatches && runtimeModeMatches) {
        [self rebuildStreamMenu];
        return;
    }

    if (!storedModeMatches) {
        [SettingsClass setMouseMode:newMode for:self.app.host.uuid];
    }
    self.isRemoteDesktopMode = newRemoteDesktopMode;
    self.pendingHybridRemoteCursorSync = self.isRemoteDesktopMode &&
                                         [SettingsClass shouldUseHybridFreeMouseMotionFor:self.app.host.uuid];

    BOOL canApplyLiveTransition = self.isMouseCaptured &&
                                  ![self hasPressedMouseButtonsForCaptureTransition] &&
                                  !self.stopStreamInProgress &&
                                  !self.reconnectInProgress &&
                                  !self.spaceTransitionInProgress;

    if (canApplyLiveTransition) {
        self.pendingMouseCaptureRetryToken += 1;
        self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
        self.pendingFreeMouseReentryAtMs = 0;
        self.pendingMouseExitedRecapture = NO;
        self.pendingMouseUncaptureAfterButtonsReleased = NO;
        self.suppressFreeMouseEdgeUncaptureUntilMs = self.isRemoteDesktopMode ? ([self nowMs] + 700) : 0;

        NSDictionary *prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
        BOOL showLocalCursor = prefs ? [prefs[@"showLocalCursor"] boolValue] : NO;

        CGAssociateMouseAndMouseCursorPosition(self.isRemoteDesktopMode ? YES : NO);
        if (!self.isRemoteDesktopMode) {
            NSWindow *window = self.view.window;
            NSScreen *screen = window.screen;
            if (window != nil && screen != nil) {
                CGRect rectInWindow = [self.view convertRect:self.view.bounds toView:nil];
                CGRect rectInScreen = [window convertRectToScreen:rectInWindow];
                CGFloat screenHeight = screen.frame.size.height;
                if (screenHeight > 0) {
                    CGPoint cursorPoint = CGPointMake(CGRectGetMidX(rectInScreen),
                                                      NSMaxY(NSScreen.screens.firstObject.frame) - CGRectGetMidY(rectInScreen));
                    CGWarpMouseCursorPosition(cursorPoint);
                }
            }
            [self.hidSupport suppressRelativeMouseMotionForMilliseconds:120];
        } else if (!self.pendingHybridRemoteCursorSync && [self isCurrentPointerInsideStreamView]) {
            [self syncRemoteCursorToCurrentPointerClamped];
        }

        if (!showLocalCursor) {
            [self reassertHiddenLocalCursorIfNeededWithReason:@"mouse-mode-changed"];
        }

        [self.hidSupport refreshMouseInputConfiguration];
        [self refreshMouseMovedAcceptanceState];
    } else {
        [self uncaptureMouseWithCode:@"MUC101" reason:@"mouse-mode-changed"];
        [self.hidSupport refreshMouseInputConfiguration];
        [self rearmMouseCaptureIfPossibleWithReason:@"mouse-mode-changed"];
    }

    if (showNotification) {
        NSString *message = [NSString stringWithFormat:@"🖱️ %@", [NSString stringWithFormat:MLString(@"Switched to %@", nil), [self mouseModeDisplayNameForMode:newMode]]];
        if (![newMode isEqualToString:@"remote"]) {
            NSString *releaseHint = [self releaseMouseHintText];
            if (releaseHint.length > 0) {
                message = [NSString stringWithFormat:@"%@ · %@", message, releaseHint];
            }
        }
        [self showNotification:message];
    }

    [self updateControlCenterEntrypointHints];
    [self rebuildStreamMenu];
}

- (void)installLocalKeyMonitorIfNeeded {
    if (self.localKeyDownMonitor) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    self.localKeyDownMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:(NSEventMaskKeyDown | NSEventMaskFlagsChanged) handler:^NSEvent * _Nullable(NSEvent * _Nonnull event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return event;
        }

        NSWindow *window = strongSelf.view.window;
        if (!window) {
            return event;
        }

        // Observe the escape hatch before a panel/menu/responder can take it.
        BOOL belongsToStream = event.window == window || event.window == strongSelf.edgeMenuPanel ||
                               event.window.parentWindow == window ||
                               (event.window == nil && (NSApp.keyWindow == window || NSApp.keyWindow == strongSelf.edgeMenuPanel));
        if (belongsToStream && event.type == NSEventTypeFlagsChanged) {
            [strongSelf handleModifierOnlyReleaseShortcut:event];
            return event;
        }
        if (belongsToStream && event.type == NSEventTypeKeyDown) {
            strongSelf.pendingOptionUncaptureToken += 1;
        }

        // Only intercept events intended for our stream window (or events without an attached window).
        if (event.window && event.window != window) {
            return event;
        }

        // Modifier events were handled above; keyCode must only be read for
        // keyboard key events. The guard keeps that contract explicit:
        // keyCode is undefined on non-keyboard events and must never be read.
        if (!MLIsKeyboardKeyEvent(event)) {
            return event;
        }

        StreamShortcut *releaseShortcut = [strongSelf streamShortcutForAction:MLShortcutActionReleaseMouseCapture];
        if ([strongSelf event:event matchesShortcut:releaseShortcut]) {
            [strongSelf releaseInputToLocalControlWithCode:@"MUC103" reason:@"keyed-release-shortcut"];
            return [strongSelf consumeMonitoredKeyDownEvent:event];
        }

        if ([strongSelf handleKeyboardTranslationRuleForEvent:event]) {
            return [strongSelf consumeMonitoredKeyDownEvent:event];
        }

        StreamShortcut *borderlessShortcut = [strongSelf streamShortcutForAction:MLShortcutActionToggleBorderlessWindowed];
        if ([strongSelf event:event matchesShortcut:borderlessShortcut]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            if ([strongSelf isWindowBorderlessMode]) {
                [strongSelf switchToWindowedMode:nil];
            } else {
                [strongSelf switchToBorderlessMode:nil];
            }
            return [strongSelf consumeMonitoredKeyDownEvent:event];
        }

        StreamShortcut *controlCenterShortcut = [strongSelf streamShortcutForAction:MLShortcutActionOpenControlCenter];
        if ([strongSelf event:event matchesShortcut:controlCenterShortcut]) {
            // When the dock is on screen it *is* the control center: opening its menu on
            // top of it put a modal menu in front of a pointer that has no position to
            // aim with, and the player's next key or click went to that menu -- a field
            // log shows one such press ending in a disconnect chosen by a stray click.
            // The windowed mode has no dock, so there the menu stays the entry point.
            if (![strongSelf openEdgeMenuDockForControlCenterShortcut]) {
                [strongSelf presentControlCenterFromShortcut];
            }
            return [strongSelf consumeMonitoredKeyDownEvent:event];
        }

        return event;
    }];
}

- (NSString *)mouseClickDiagnosticPhaseForMonitoredEvent:(NSEvent *)event {
    switch (event.type) {
        case NSEventTypeLeftMouseDown:
            return @"monitor-left-down";
        case NSEventTypeLeftMouseUp:
            return @"monitor-left-up";
        case NSEventTypeRightMouseDown:
            return @"monitor-right-down";
        case NSEventTypeRightMouseUp:
            return @"monitor-right-up";
        case NSEventTypeOtherMouseDown:
            return @"monitor-other-down";
        case NSEventTypeOtherMouseUp:
            return @"monitor-other-up";
        default:
            return @"monitor-mouse";
    }
}

- (void)installLocalMouseClickMonitorIfNeeded {
    if (self.localMouseClickMonitor) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    NSEventMask mask = (NSEventMaskLeftMouseDown |
                        NSEventMaskLeftMouseUp |
                        NSEventMaskRightMouseDown |
                        NSEventMaskRightMouseUp |
                        NSEventMaskOtherMouseDown |
                        NSEventMaskOtherMouseUp);
    self.localMouseClickMonitor = [NSEvent addLocalMonitorForEventsMatchingMask:mask handler:^NSEvent * _Nullable(NSEvent * _Nonnull event) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return event;
        }

        NSWindow *window = strongSelf.view.window;
        if (!window) {
            return event;
        }
        if (event.window != nil && event.window != window) {
            return event;
        }

        if (event.buttonNumber == 0) {
            // The same field read one layer earlier, so a driver that rewrites the event on the way
            // in is visible as a difference between the two lines instead of a guess.
            [strongSelf.hidSupport logMouseEventDiagnosticsForEvent:event where:@"view"];
        }
        NSPoint viewPoint = [strongSelf viewPointForMouseEvent:event];
        if (event.buttonNumber == 0 && event.clickCount >= 2) {
            // The anchor line for "a key arrived when I clicked": a left double-click is
            // recorded in the same tag space as the keyboard edges, so the log can answer
            // whether the two ever coincide. One line per gesture, not per motion event.
            Log(LOG_D, @"[inputdiag] mouse-button left-double clicks=%lu type=%ld inside=%d",
                (unsigned long)event.clickCount, (long)event.type, NSPointInRect(viewPoint, strongSelf.view.bounds) ? 1 : 0);
        }
        if (!NSPointInRect(viewPoint, strongSelf.view.bounds)) {
            [strongSelf logMouseClickDiagnosticsForPhase:[strongSelf mouseClickDiagnosticPhaseForMonitoredEvent:event] event:event];
        }

        return event;
    }];
}

- (void)installGlobalMouseMonitorIfNeeded {
    if (self.globalMouseMovedMonitor) {
        return;
    }

    __weak typeof(self) weakSelf = self;
    self.globalMouseMovedMonitor = [NSEvent addGlobalMonitorForEventsMatchingMask:(NSEventMaskMouseMoved |
                                                                                   NSEventMaskLeftMouseDragged |
                                                                                   NSEventMaskRightMouseDragged |
                                                                                   NSEventMaskOtherMouseDragged)
                                                                          handler:^(__unused NSEvent *event) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) {
                return;
            }

            if (!strongSelf.isRemoteDesktopMode ||
                strongSelf.isMouseCaptured ||
                strongSelf.stopStreamInProgress ||
                strongSelf.reconnectInProgress ||
                strongSelf.spaceTransitionInProgress ||
                strongSelf.edgeMenuTemporaryReleaseActive ||
                strongSelf.edgeMenuDragging ||
                strongSelf.edgeMenuMenuVisible) {
                strongSelf.globalInactivePointerInsideStreamView = NO;
                return;
            }

            if ([NSApp isActive]) {
                strongSelf.globalInactivePointerInsideStreamView = NO;
                return;
            }

            if (![strongSelf isWindowInCurrentSpace]) {
                strongSelf.globalInactivePointerInsideStreamView = NO;
                return;
            }

            BOOL pointerInside = [strongSelf isCurrentPointerInsideStreamView];
            if (!pointerInside) {
                strongSelf.globalInactivePointerInsideStreamView = NO;
                return;
            }

            if (strongSelf.globalInactivePointerInsideStreamView) {
                return;
            }

            strongSelf.globalInactivePointerInsideStreamView = YES;
            Log(LOG_I, @"[diag] Global pointer re-entered visible stream view while inactive; awaiting explicit click to activate (avoiding hover-steal)");
            // Do NOT auto-activate: hover-stealing focus breaks user workflows.
            // Activation will happen on the next mouseDown via ensureStreamWindowKeyIfPossible.
            dispatch_async(dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || ![NSApp isActive] || ![innerSelf isWindowInCurrentSpace]) {
                    return;
                }
                [innerSelf ensureStreamWindowKeyIfPossible];
                [innerSelf rearmMouseCaptureIfPossibleWithReason:@"mouse-entered-view"];
                [innerSelf scheduleDeferredMouseCaptureRearmWithReason:@"mouse-entered-view" delay:0.10];
                [innerSelf scheduleDeferredMouseCaptureRearmWithReason:@"mouse-entered-view" delay:0.28];
            });
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.06 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                __strong typeof(weakSelf) innerSelf = weakSelf;
                if (!innerSelf || ![NSApp isActive] || ![innerSelf isWindowInCurrentSpace]) {
                    return;
                }
                [innerSelf ensureStreamWindowKeyIfPossible];
                [innerSelf rearmMouseCaptureIfPossibleWithReason:@"mouse-entered-view"];
            });
        });
    }];
}

#pragma mark - Mouse Tracking Area

- (void)installMouseTrackingArea {
    if (self.mouseTrackingArea) {
        [self.view removeTrackingArea:self.mouseTrackingArea];
        self.mouseTrackingArea = nil;
    }

    NSTrackingAreaOptions options = NSTrackingMouseEnteredAndExited | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    self.mouseTrackingArea = [[NSTrackingArea alloc] initWithRect:self.view.bounds
                                                          options:options
                                                            owner:self
                                                         userInfo:nil];
    [self.view addTrackingArea:self.mouseTrackingArea];

    // Check if mouse is currently inside the view
    NSPoint mouseLocation = [NSEvent mouseLocation];
    NSPoint windowPoint = [self.view.window convertPointFromScreen:mouseLocation];
    NSPoint viewPoint = [self.view convertPoint:windowPoint fromView:nil];
    self.isMouseInsideView = NSPointInRect(viewPoint, self.view.bounds);
}

- (void)mouseEntered:(NSEvent *)event {
    if (self.userReleasedInput) return;
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];


    self.isMouseInsideView = YES;
    self.globalInactivePointerInsideStreamView = YES;

    // Whether a hover is allowed to take the window is decided outside AppKit, in
    // MLPointerEntryActionsForState, so that the answer for a situation can be written
    // down and re-run instead of reconstructed from five early returns in a callback.
    // Issues #21 and #40 are the same mechanism seen from two sides, and both are the
    // player's word for "I did not click here".
    MLPointerEntryState state;
    state.hoverActivatesWindow = [self hoverActivatesStreamWindowOnPointerEntry];
    state.remoteDesktopMode = self.isRemoteDesktopMode;
    state.mouseCaptured = self.isMouseCaptured;
    state.edgeMenuTemporaryReleaseActive = self.edgeMenuTemporaryReleaseActive;
    state.pendingReentryEdge = self.pendingFreeMouseReentryEdge != MLFreeMouseExitEdgeNone;

    const MLPointerEntryAction actions = MLPointerEntryActionsForState(state);
    if (actions & MLPointerEntryActionMakeWindowKey) {
        [self ensureStreamWindowKeyIfPossible];
    }
    if (actions & MLPointerEntryActionSyncRemoteCursor) {
        [self prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded];
        [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
    }
    if (actions & MLPointerEntryActionRearmCapture) {
        [self rearmMouseCaptureIfPossibleWithReason:@"mouse-entered-view"];
    }
}

- (BOOL)hoverActivatesStreamWindowOnPointerEntry {
    // The read carries its own default (see the pair of defaults the harness compares), so
    // a host with no stored preference behaves like a fresh install instead of like a
    // host whose preference was deleted.
    return [SettingsClass hoverActivatesStreamWindowFor:self.app.host.uuid];
}

- (void)mouseExited:(NSEvent *)event {
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];


    self.isMouseInsideView = NO;
    self.globalInactivePointerInsideStreamView = NO;
    if (self.isRemoteDesktopMode && self.isMouseCaptured) {
        [self logMouseExitDiagnosticsForEvent:event stage:@"received"];
        NSPoint eventPoint = [self shouldPreferAppKitSystemPointerForBoundaryOrGestureEvent:event]
            ? [self actualAppKitViewPointForBoundaryOrGestureEvent:event]
            : [self viewPointForMouseEvent:event];
        NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
        MLFreeMouseExitEdge currentExitEdge = [self freeMouseExitEdgeForOutsideViewPoint:currentPoint];
        BOOL eventInside = NSPointInRect(eventPoint, self.view.bounds);
        BOOL currentInside = NSPointInRect(currentPoint, self.view.bounds);
        BOOL shouldHonorCurrentOutsideForCoreHID = [self shouldUseCoreHIDTightFreeMouseHandoff] &&
            currentExitEdge != MLFreeMouseExitEdgeNone &&
            !currentInside;
        if ((eventInside || currentInside) && !shouldHonorCurrentOutsideForCoreHID) {
            self.isMouseInsideView = YES;
            self.globalInactivePointerInsideStreamView = YES;
            [self logMouseExitDiagnosticsForEvent:event stage:@"skip-still-inside"];
            [self logMouseUncaptureStage:@"skip-still-inside" code:@"MUC102" reason:@"mouse-exited-view"];
            [self reassertHiddenLocalCursorIfNeededWithReason:@"mouse-exited-view-still-inside"];
            return;
        }
        if ([self hasPressedMouseButtonsForCaptureTransition]) {
            [self logMouseExitDiagnosticsForEvent:event stage:@"skip-buttons-down"];
            [self reassertHiddenLocalCursorIfNeededWithReason:@"mouse-exited-view-buttons-down"];
            return;
        }
        // Edge-band hysteresis: the pointer that is parked against the activation band and
        // overshoots the window by a hair must not bounce the capture state. Each bounce
        // cancelled the dwell timer and re-armed the 120ms warp-cooldown that swallows the
        // sidebar's own 120ms dwell, so the edge the player was trying to hold stayed shut.
        // Still along the band — even a swipe-width past the edge — means still aiming at
        // the dock; hold the capture and let the dwell timer keep running.
        if (self.edgeSensorSummonEnabled && [self edgeMenuCanInteract] &&
            [self edgeSensorPointIsWithinEdgeBandWithOvershoot:currentPoint]) {
            self.isMouseInsideView = YES;
            self.globalInactivePointerInsideStreamView = YES;
            [self logMouseExitDiagnosticsForEvent:event stage:@"skip-edge-band-hysteresis"];
            [self logMouseUncaptureStage:@"skip-edge-band-hysteresis" code:@"MUC102" reason:@"mouse-exited-view"];
            [self reassertHiddenLocalCursorIfNeededWithReason:@"mouse-exited-view-edge-band"];
            return;
        }
        if ([self shouldSuppressMouseExitedUncaptureForEvent:event]) {
            self.isMouseInsideView = YES;
            self.globalInactivePointerInsideStreamView = YES;
            [self logMouseExitDiagnosticsForEvent:event stage:@"skip-top-edge-click"];
            [self logMouseUncaptureStage:@"skip-top-edge-click" code:@"MUC102" reason:@"mouse-exited-view"];
            [self reassertHiddenLocalCursorIfNeededWithReason:@"mouse-exited-view-top-edge"];
            return;
        }
        if (currentExitEdge != MLFreeMouseExitEdgeNone) {
            [self uncaptureFreeMouseForExitEdge:currentExitEdge
                                          event:event
                                  syncViewPoint:[self preferredFreeMouseExitSyncViewPointForEvent:event exitEdge:currentExitEdge]
                                           code:@"MUC102"
                                         reason:@"mouse-exited-view"];
            return;
        }

        [self syncRemoteCursorToMouseEvent:event clampToBounds:YES];
        [self uncaptureMouseWithCode:@"MUC102" reason:@"mouse-exited-view"];
        self.pendingMouseExitedRecapture = YES;
        [self refreshMouseMovedAcceptanceState];
        [self scheduleDeferredMouseCaptureRearmWithReason:@"mouse-exited-view-reentry" delay:0.12];
        [self scheduleDeferredMouseCaptureRearmWithReason:@"mouse-exited-view-reentry" delay:0.35];
    }
}

- (void)flagsChanged:(NSEvent *)event {
    // STREAMING STANDARD (Parsec/UU Remote):
    // Modifiers are forwarded DIRECTLY. No deferred logic, no timer, no
    // "distinguish standalone Cmd from Cmd+Key" dance that caused the
    // double-click-sends-Win bug.
    [self.hidSupport flagsChanged:event];

    if (self.localKeyDownMonitor == nil) {
        [self handleModifierOnlyReleaseShortcut:event];
    }
}

- (NSEventModifierFlags)currentReleaseShortcutModifiers {
    return MLRelevantShortcutModifiers([NSEvent modifierFlags]);
}

- (void)handleModifierOnlyReleaseShortcut:(NSEvent *)event {
    if (self.stopStreamInProgress || self.reconnectInProgress ||
        self.userReleasedInput || (!self.isMouseCaptured && ![self edgeMenuOwnsPointer])) {
        self.pendingModifierOnlyReleaseMask = 0;
        self.pendingOptionUncaptureToken += 1;
        return;
    }
    NSEventModifierFlags relevantModifiers = MLRelevantShortcutModifiers(event.modifierFlags);

    StreamShortcut *releaseShortcut = [self streamShortcutForAction:MLShortcutActionReleaseMouseCapture];
    NSEventModifierFlags relevantMods = relevantModifiers;

    if (releaseShortcut.modifierOnly && relevantMods == releaseShortcut.modifierFlags) {
        NSUInteger token = ++self.pendingOptionUncaptureToken;
        self.pendingModifierOnlyReleaseToken = token;
        self.pendingModifierOnlyReleaseMask = releaseShortcut.modifierFlags;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (token != self.pendingOptionUncaptureToken) {
                return;
            }

            NSEventModifierFlags currentMods = [self currentReleaseShortcutModifiers];
            if (currentMods != releaseShortcut.modifierFlags) {
                return;
            }

            [self releaseInputToLocalControlWithCode:@"MUC103" reason:@"modifier-only-release-shortcut"];
        });
        return;
    }

    // A short chord tap releases on key-up as well. A letter or extra modifier
    // invalidates the pending token, so Shift+Option+letter remains a shortcut.
    BOOL completedTap = self.pendingModifierOnlyReleaseMask != 0 &&
        self.pendingModifierOnlyReleaseToken == self.pendingOptionUncaptureToken &&
        (relevantMods & ~self.pendingModifierOnlyReleaseMask) == 0;
    self.pendingModifierOnlyReleaseMask = 0;
    self.pendingOptionUncaptureToken += 1;
    if (completedTap) {
        [self releaseInputToLocalControlWithCode:@"MUC103" reason:@"modifier-only-release-tap"];
    }
}

// User intent outlives incidental hover, focus, mode, and timer callbacks.
// An explicit mouse-button press into the stream returns ownership to the host.
- (void)releaseInputToLocalControlWithCode:(NSString *)code reason:(NSString *)reason {
    self.userReleasedInput = YES;
    self.pendingModifierOnlyReleaseMask = 0;
    self.pendingOptionUncaptureToken += 1;
    self.pendingMouseCaptureRetryToken += 1;
    self.lastOptionUncaptureAtMs = [self nowMs];
    [self uncaptureMouseWithCode:code reason:reason];
    [self updateSystemHotkeySuppression];
    [self refreshMouseMovedAcceptanceState];
    [self updateControlCenterEntrypointHints];
    Log(LOG_I, @"[diag] Input explicitly released; waiting for a click in the stream");
}

- (void)resumeInputForExplicitStreamClick:(NSEvent *)event {
    if (self.edgeMenuMenuVisible || self.edgeMenuDragging) return;
    if (!self.userReleasedInput || !NSPointInRect([self currentMouseLocationInViewCoordinates], self.view.bounds)) return;
    if ([self isPointInsideEdgeMenuInteractionRect:[self currentMouseLocationInViewCoordinates]]) return;
    [self deactivateEdgeMenuTemporaryReleaseAndRecaptureIfNeeded:NO];
    self.userReleasedInput = NO;
    if ([self canCaptureMouseNow]) [self captureMouse];
    if (!self.isMouseCaptured) self.userReleasedInput = YES;
    [self updateSystemHotkeySuppression];
    Log(LOG_I, @"[diag] Input resume by explicit click: captured=%d", self.isMouseCaptured);
}

- (void)keyDown:(NSEvent *)event {
    // A pending modifier-only release means "the player is holding Ctrl+Option and
    // nothing else", and a key press says otherwise. The window is 150 ms and a
    // letter key does not move the modifier flags at all, so the expiry test still
    // reads Ctrl+Option after Ctrl+Option+S -- and six shipped shortcuts sit behind
    // that exact modifier set. Without this line the release fires on top of the
    // shortcut the player just pressed: every modifier let go on the host, the mouse
    // out of the game, and connection warnings muted for two seconds.
    self.pendingOptionUncaptureToken += 1;

    // Recorded before anything here can consume the key: HIDSupport reports only the
    // edges it receives, and a key the settings page or a local shortcut takes never
    // reaches it, so without this line a swallowed key looks exactly like a key macOS
    // never delivered. The type test is this reader's own gate.
    if (event.type == NSEventTypeKeyDown) {
        Log(LOG_D, @"[inputdiag] keyboard-wire view-down kVK=%hu repeat=%d keyWindow=%d",
            event.keyCode, event.isARepeat ? 1 : 0, self.view.window.isKeyWindow ? 1 : 0);
        if (event.keyCode == kVK_ANSI_C) {
            // Record provenance at the responder entry, before any remapping or
            // filtering. No other character content is collected here.
            CGEventRef cgEvent = event.CGEvent;
            Log(LOG_D, @"[inputdiag] keyboard-wire C-source eventTime=%.6f cgType=%u sourcePid=%lld hidDown=%d sessionDown=%d",
                event.timestamp, cgEvent ? (unsigned int)CGEventGetType(cgEvent) : 0,
                cgEvent ? (long long)CGEventGetIntegerValueField(cgEvent, kCGEventSourceUnixProcessID) : -1LL,
                CGEventSourceKeyState(kCGEventSourceStateHIDSystemState, kVK_ANSI_C),
                CGEventSourceKeyState(kCGEventSourceStateCombinedSessionState, kVK_ANSI_C));
        }
    }

    // The settings page is a child of this content region, so a key the page does
    // not use still walks the responder chain back to this view. While the page
    // owns the region that key belongs to the page: forwarding it would make
    // typing in settings move the character on the host, and the page would look
    // like it steals gameplay keys the moment it is opened. Recording it as
    // consumed also pairs the release, because -keyUp: pays that debt off.
    if ([SettingsWindowObjCBridge isSettingsPresentedInWindow:self.view.window]) {
        [self.hidSupport noteKeyboardKeyDownSuppressedForEvent:event];
        return;
    }

    [self.hidSupport keyDown:event];
}

- (void)keyUp:(NSEvent *)event {
    if (event.type == NSEventTypeKeyUp) {
        Log(LOG_D, @"[inputdiag] keyboard-wire view-up kVK=%hu", event.keyCode);
    }
    [self.hidSupport keyUp:event];
}


- (void)mouseDown:(NSEvent *)event {
    // StreamViewMac accepts the activation click. Capture must enable forwarding
    // before that same press is dispatched, otherwise the first click only arms
    // input and the host cannot see a press until the user clicks again.
    [self ensureStreamWindowKeyIfPossible];
    if ([self expandEdgeMenuForLocalClickAtCurrentPointer]) {
        return;
    }
    [self resumeInputForExplicitStreamClick:event];

    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"left-down"];
    [self logMouseClickDiagnosticsForPhase:@"left-down" event:event];
    [self captureFreeMouseIfNeededForEvent:event];
    if (!self.isRemoteDesktopMode) {
        [self captureMouse];
    }
    [self dispatchMouseButton:BUTTON_LEFT pressed:YES event:event];
}

- (void)mouseUp:(NSEvent *)event {
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"left-up"];
    [self logMouseClickDiagnosticsForPhase:@"left-up" event:event];
    if (self.edgeMenuClickConsumedLocally) {
        // The matching press was the control tab, not a game click: neither edge goes out.
        BOOL opensOnRelease = self.edgeMenuClickOpensOnRelease;
        self.edgeMenuClickConsumedLocally = NO;
        self.edgeMenuClickOpensOnRelease = NO;
        if (opensOnRelease) {
            // The press is down while the tab is clicked, and a capture transition
            // with a button held is exactly what the summon gate rejects. The
            // matching release is button-free, so the unified path applies here:
            // uncapture, temporary pointer release, the open event the AI stream
            // has been promised, none of which the direct expand carried.
            [self summonEdgeMenuDockForEdge:self.edgeMenuDockEdge reason:@"edge-tab-click"];
        }
        [self completeDeferredMouseUncaptureIfNeeded];
        return;
    }
    [self dispatchMouseButton:BUTTON_LEFT pressed:NO event:event];
    [self completeDeferredMouseUncaptureIfNeeded];
}

// The collapsed tab is the visible affordance. When the local pointer is authoritative,
// a click on it must open the controls instead of resuming capture or leaking a press
// the host would read as a game click at an unexplained position.
- (BOOL)expandEdgeMenuForLocalClickAtCurrentPointer {
    // The gate is pointer authority, not the capture flag. A locked relative-mode pointer has
    // no position to aim with, and the tab never lights there; a remote-desktop pointer stays
    // authoritative while capture is on, which is why arrival lights the tab there and why a
    // press that lands on the drawn tab has to be answered by the tab instead of the host.
    if ((self.isMouseCaptured && !self.isRemoteDesktopMode) ||
        self.edgeMenuPhase != MLEdgeMenuPhaseCollapsed ||
        ![self edgeMenuCanInteract] || ![self edgeMenuShouldBeVisible]) {
        return NO;
    }
    // The click has to be aimed at the tab the player can see, so it is measured
    // against the drawn strip and not against the panel that carries it.
    NSPoint point = [self currentMouseLocationInViewCoordinates];
    NSRect handle = [self edgeMenuVisibleHandleRectInBounds:self.view.bounds];
    if (NSIsEmptyRect(handle) || !NSPointInRect(point, handle)) {
        return NO;
    }
    if (self.isMouseCaptured) {
        // The press is down while the tab is aimed, and a capture transition with
        // a button held is exactly what the summon gate rejects. Consume the pair
        // and open on the matching release, where the unified path (uncapture,
        // temporary pointer release, the edge_controls_opened event) applies.
        self.edgeMenuClickConsumedLocally = YES;
        self.edgeMenuClickOpensOnRelease = YES;
        Log(LOG_I, @"[diag] Edge tab clicked while captured: opening on release edge=%ld",
            (long)self.edgeMenuDockEdge);
        return YES;
    }
    [self activateEdgeMenuDockForExitEdge:self.edgeMenuDockEdge];
    self.edgeMenuClickConsumedLocally = self.edgeMenuButtonExpanded;
    Log(LOG_I, @"[diag] Edge controls opened by local click on collapsed tab: expanded=%d armed=%d",
        self.edgeMenuButtonExpanded, self.edgeMenuHandleArmed);
    return self.edgeMenuClickConsumedLocally;
}

- (void)rightMouseDown:(NSEvent *)event {
    [self ensureStreamWindowKeyIfPossible];
    [self resumeInputForExplicitStreamClick:event];
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"right-down"];
    [self logMouseClickDiagnosticsForPhase:@"right-down" event:event];
    // Capture loss also occurs during edge-control handoff. It is not a
    // request for the local menu: resume before forwarding the same press.
    [self captureFreeMouseIfNeededForEvent:event];
    if (!self.isRemoteDesktopMode) {
        [self captureMouse];
    }

    int button = (event.buttonNumber == 0) ? BUTTON_LEFT : BUTTON_RIGHT;
    [self dispatchMouseButton:button pressed:YES event:event];
}

- (void)rightMouseUp:(NSEvent *)event {
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"right-up"];
    [self logMouseClickDiagnosticsForPhase:@"right-up" event:event];

    int button = (event.buttonNumber == 0) ? BUTTON_LEFT : BUTTON_RIGHT;
    [self dispatchMouseButton:button pressed:NO event:event];
    [self completeDeferredMouseUncaptureIfNeeded];
}

- (void)otherMouseDown:(NSEvent *)event {
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"other-down"];
    [self logMouseClickDiagnosticsForPhase:@"other-down" event:event];
    int button = [self getMouseButtonFromEvent:event];
    if (button == 0) {
        return;
    }
    [self ensureStreamWindowKeyIfPossible];
    [self resumeInputForExplicitStreamClick:event];
    [self captureFreeMouseIfNeededForEvent:event];
    if (!self.isRemoteDesktopMode) {
        [self captureMouse];
    }
    [self dispatchMouseButton:button pressed:YES event:event];
}

- (void)otherMouseUp:(NSEvent *)event {
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reassertHiddenLocalCursorIfNeededWithReason:@"other-up"];
    [self logMouseClickDiagnosticsForPhase:@"other-up" event:event];
    int button = [self getMouseButtonFromEvent:event];
    if (button == 0) {
        return;
    }
    [self dispatchMouseButton:button pressed:NO event:event];
    [self completeDeferredMouseUncaptureIfNeeded];
}

- (void)handleMouseMotionEvent:(NSEvent *)event {
    // Motion-entry probe (INFO, throttled to one a second): the locked flick and the
    // released hover both die silently when a mouseMoved never reaches this method,
    // and the DEBUG-level sample line does not survive the curated log. Measured
    // here: injected moves do arrive while locked but the WindowServer folds a
    // posted stroke into one event, so injection cannot exercise the flick —
    // this line is what says "the channel is live" without a wrist.
    static double sLastMotionProbeMs = 0;
    double probeNow = [self nowMs];
    if (probeNow - sLastMotionProbeMs >= 1000.0) {
        sLastMotionProbeMs = probeNow;
        Log(LOG_I, @"[diag] Motion entry: type=%ld captured=%d locked=%d dx=%.0f dy=%.0f",
            (long)event.type, self.isMouseCaptured,
            self.isMouseCaptured && !self.isRemoteDesktopMode,
            event.deltaX, event.deltaY);
    }
    NSString *syncReason, *exitCode, *exitReason;
    switch (event.type) {
        case NSEventTypeMouseMoved:
            syncReason = @"mouse-moved-hybrid-sync";
            exitCode = @"MUC104";
            exitReason = @"free-mouse-edge-mouse-moved";
            break;
        case NSEventTypeLeftMouseDragged:
            syncReason = @"mouse-dragged-hybrid-sync";
            exitCode = @"MUC105";
            exitReason = @"free-mouse-edge-mouse-dragged";
            break;
        case NSEventTypeRightMouseDragged:
            syncReason = @"right-dragged-hybrid-sync";
            exitCode = @"MUC106";
            exitReason = @"free-mouse-edge-right-dragged";
            break;
        case NSEventTypeOtherMouseDragged:
            syncReason = @"other-dragged-hybrid-sync";
            exitCode = @"MUC107";
            exitReason = @"free-mouse-edge-other-dragged";
            break;
        default:
            return;
    }
    [self updateCoreHIDFreeMouseTruthPointFromEvent:event];
    [self reconcileHybridFreeMouseAnchorToCurrentPointer];
    if ([self handleEdgeMenuTemporaryReleaseForEvent:event]) {
        return;
    }
    if ([self handleEdgeSensorSummonForEvent:event]) {
        return;
    }

    if ([self attemptPendingMouseExitedRecaptureIfNeededForEvent:event]) {
        return;
    }

    if ([self recaptureFreeMouseAfterEdgeUncaptureIfNeededForEvent:event]) {
        return;
    }

    if ([self consumePendingHybridRemoteCursorSyncForEvent:event reason:syncReason]) {
        return;
    }

    MLFreeMouseExitEdge exitEdge = [self freeMouseExitEdgeForEvent:event];
    if ([self shouldUncaptureFreeMouseForComputedExitEdge:exitEdge]) {
        [self uncaptureFreeMouseForExitEdge:exitEdge
                                      event:event
                                       code:exitCode
                                     reason:exitReason];
        return;
    }
    [self.hidSupport mouseMoved:event];
}

- (void)mouseMoved:(NSEvent *)event {
    [self handleMouseMotionEvent:event];
}

- (void)mouseDragged:(NSEvent *)event {
    [self handleMouseMotionEvent:event];
}

- (void)rightMouseDragged:(NSEvent *)event {
    [self handleMouseMotionEvent:event];
}

- (void)otherMouseDragged:(NSEvent *)event {
    [self handleMouseMotionEvent:event];
}

- (void)scrollWheel:(NSEvent *)event {
    [self attemptPendingMouseExitedRecaptureIfNeededForEvent:event];
    if (!self.isMouseCaptured && self.isRemoteDesktopMode) {
        return;
    }

    if ([self shouldPreferAppKitSystemPointerForBoundaryOrGestureEvent:event]) {
        NSPoint currentPoint = [self currentMouseLocationInViewCoordinates];
        BOOL pointerInside = NSPointInRect(currentPoint, self.view.bounds);
        if (!pointerInside || !self.view.window.isKeyWindow || ![NSApp isActive]) {
            [self uncaptureMouseWithCode:@"MUC108" reason:@"free-mouse-trackpad-scroll-outside"];
            return;
        }
    }

    [self.hidSupport scrollWheel:event];
}

- (int)getMouseButtonFromEvent:(NSEvent *)event {
    int button;
    switch (event.buttonNumber) {
        case 2:
            button = BUTTON_MIDDLE;
            break;
        case 3:
            button = BUTTON_X1;
            break;
        case 4:
            button = BUTTON_X2;
            break;
        default:
            return 0;
            break;
    }
    
    return button;
}

- (KeyboardTranslationRule *)keyboardTranslationRuleMatchingEvent:(NSEvent *)event {
    // Entry gate: only keyboard events have defined keyCode semantics.
    if (!MLIsKeyboardKeyEvent(event) || self.app.host.uuid.length == 0) {
        return nil;
    }

    NSEventModifierFlags relevantModifiers = MLRelevantShortcutModifiers(event.modifierFlags);
    NSArray<KeyboardTranslationRule *> *rules = [SettingsClass keyboardTranslationRulesFor:self.app.host.uuid];
    for (KeyboardTranslationRule *rule in rules) {
        StreamShortcut *trigger = rule.trigger;
        if (![StreamShortcutProfile shortcutCanMatchKeyboardEvent:trigger]) {
            continue;
        }

        // Refusing this shape in the settings form is not enough: rules are
        // decoded from per-host stored data, and a Shift-only trigger already on
        // disk keeps stealing the movement keys until this line says otherwise.
        if (MLShortcutUsesGameplayOnlyModifiers(MLRelevantShortcutModifiers(trigger.modifierFlags),
                                                trigger.hasKeyCode,
                                                trigger.modifierOnly)) {
            continue;
        }

        if (event.keyCode == trigger.keyCode && relevantModifiers == trigger.modifierFlags) {
            Log(LOG_I, @"[diag] keyboard translation trigger matched: event=%@ outputKind=%ld",
                MLDisconnectEventSummary(event),
                (long)rule.outputKind);
            return rule;
        }
    }

    if (event.keyCode == kVK_ANSI_W) {
        Log(LOG_D, @"[diag] keyboard translation no match for W: event=%@ ruleCount=%lu",
            MLDisconnectEventSummary(event),
            (unsigned long)rules.count);
    }

    return nil;
}

- (BOOL)performKeyboardTranslationLocalAction:(NSString *)action {
    if (action.length == 0) {
        return NO;
    }

    BOOL recognizedAction =
        [action isEqualToString:KeyboardTranslationProfile.localActionShowDisconnectOptions] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionDisconnectStream] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionCloseAndQuitApp] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionReconnectStream] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionTogglePerformanceOverlay] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionToggleMouseMode] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionToggleFullscreenControlBall] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionOpenControlCenter] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionReleaseMouseCapture] ||
        [action isEqualToString:KeyboardTranslationProfile.localActionToggleBorderlessWindowed];
    if (!recognizedAction) {
        return NO;
    }

    // The name is the whole rule: a translation that keeps the stream in the
    // foreground leaves the player's modifiers alone. This runs before the dispatch
    // below so the ordering against the rule firing matches what it replaced.
    if ([[self class] keyboardTranslationLocalActionReleasesHeldModifiers:action]) {
        [self.hidSupport releaseAllModifierKeys];
    }

    __weak typeof(self) weakSelf = self;
    void (^performAction)(void) = ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionDisconnectStream]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf requestStreamCloseWithSource:@"keyboard-translation-disconnect"];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionShowDisconnectOptions]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf performClose:nil];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionCloseAndQuitApp]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf performCloseAndQuitApp:nil];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionReconnectStream]) {
            [strongSelf reconnectFromMenu:nil];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionTogglePerformanceOverlay]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf toggleOverlay];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionToggleMouseMode]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf toggleMouseMode];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionToggleFullscreenControlBall]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            [strongSelf toggleFullscreenControlBallVisibility];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionOpenControlCenter]) {
            [strongSelf presentControlCenterFromShortcut];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionReleaseMouseCapture]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            strongSelf.lastOptionUncaptureAtMs = [strongSelf nowMs];
            [strongSelf suppressConnectionWarningsForSeconds:2.0 reason:@"keyboard-translation-release"];
            [strongSelf releaseInputToLocalControlWithCode:@"MUC104" reason:@"keyboard-translation-release-shortcut"];
            return;
        }

        if ([action isEqualToString:KeyboardTranslationProfile.localActionToggleBorderlessWindowed]) {
            strongSelf.pendingOptionUncaptureToken += 1;
            if ([strongSelf isWindowBorderlessMode]) {
                [strongSelf switchToWindowedMode:nil];
            } else {
                [strongSelf switchToBorderlessMode:nil];
            }
        }
    };

    dispatch_async(dispatch_get_main_queue(), performAction);
    return YES;
}

// The translation rules a player writes are read as one key becoming another, not
// as a licence to let go of everything else they are holding. This used to call
// -releaseAllModifierKeys here, unconditionally, before looking at what the rule
// actually does. That is the shape the reports describe as a key conflict: a
// Parsec-style rule set fires several times a session, and every firing told the
// host that Shift, Control, Option and Command had all come up, while four fingers
// stayed where they were. -releaseAllModifierKeys zeroes the physical tracker in the
// same breath (it has to, or the tracker and the host diverge), so the very next
// gameplay key -- W while the player is still sprinting on Shift, Space on the jump
// that follows it -- is forwarded with a modifier byte of zero. The player never
// released anything; the game stopped sprinting.
//
// What is left is the release owned by whoever actually takes the keyboard away, and
// a synthetic shortcut that already tracks and returns only the modifiers it pressed
// for itself. Nothing else touches the player's held state.
+ (BOOL)keyboardTranslationLocalActionReleasesHeldModifiers:(NSString *)action {
    if (action.length == 0) {
        return NO;
    }
    // Releasing is correct exactly where the stream stops owning the keyboard after
    // this action: the session ends, the pointer is handed back, the control centre
    // takes the key, or the window is rebuilt at a different style.
    return [action isEqualToString:KeyboardTranslationProfile.localActionDisconnectStream]
        || [action isEqualToString:KeyboardTranslationProfile.localActionShowDisconnectOptions]
        || [action isEqualToString:KeyboardTranslationProfile.localActionCloseAndQuitApp]
        || [action isEqualToString:KeyboardTranslationProfile.localActionReconnectStream]
        || [action isEqualToString:KeyboardTranslationProfile.localActionOpenControlCenter]
        || [action isEqualToString:KeyboardTranslationProfile.localActionReleaseMouseCapture]
        || [action isEqualToString:KeyboardTranslationProfile.localActionToggleBorderlessWindowed];
}

- (BOOL)handleKeyboardTranslationRuleForEvent:(NSEvent *)event {
    KeyboardTranslationRule *rule = [self keyboardTranslationRuleMatchingEvent:event];
    if (rule == nil) {
        return NO;
    }

    if (event.isARepeat) {
        // AppKit keeps sending keyDown while a key is held and the key-equivalent
        // chain delivers those repeats exactly like the first press, so the action
        // below would run once per repeat: a panel would strobe, and a rule bound to
        // a window rebuild would lift the player's held modifiers over and over.
        // Consuming it is not optional -- the first press was never forwarded, so a
        // repeat allowed to fall through hands the host a key the player only ever
        // bound to the client.
        return [self consumeKeyDownEvent:event];
    }

    if (rule.outputKind == KeyboardTranslationOutputKindRemoteShortcut) {
        if (rule.outputShortcut != nil) {
            Log(LOG_I, @"[diag] keyboard translation dispatching remote shortcut: event=%@ remoteKey=%ld remoteMods=0x%llx",
                MLDisconnectEventSummary(event),
                (long)rule.outputShortcut.keyCode,
                (unsigned long long)rule.outputShortcut.modifierFlagsRaw);
            [self.hidSupport sendSyntheticRemoteShortcut:rule.outputShortcut];
            // The rule took the key, so AppKit will not deliver -keyDown: for it
            // and the host never learns that the player's own key went down. The
            // release still arrives through ordinary dispatch, and without this
            // record -keyUp: forwards it: one orphan release for a key nobody
            // pressed, which in a game is the jump letting go early.
            return [self consumeKeyDownEvent:event];
        }
        return NO;
    }

    if ([self performKeyboardTranslationLocalAction:rule.localAction]) {
        // The second exit of this method that consumes the key, and the debt is
        // the same one: the client ran the action, so the release is the
        // client's to swallow as well.
        return [self consumeKeyDownEvent:event];
    }
    return NO;
}


#pragma mark - KeyboardNotifiable

// A branch that consumes a key has to say so, because AppKit only consults the
// key-equivalent stage on keyDown. The matching keyUp arrives at -keyUp: through
// ordinary dispatch no matter what the branch returned, and HIDSupport would
// forward a release for a key the host never saw pressed. These two helpers are
// the only way a consumer here records that debt, and -keyUp: pays it off.
//
// Do not call these for non-keyboard events, where keyCode is undefined, or for
// events dropped after teardown, where the release is already suppressed because
// input is switched off.
- (BOOL)consumeKeyDownEvent:(NSEvent *)event {
    [self.hidSupport noteKeyboardKeyDownSuppressedForEvent:event];
    return YES;
}


- (NSEvent *)consumeMonitoredKeyDownEvent:(NSEvent *)event {
    [self.hidSupport noteKeyboardKeyDownSuppressedForEvent:event];
    return nil;
}

- (BOOL)onKeyboardEquivalent:(NSEvent *)event {
    // Validate the event type before shortcut matching reads keyboard fields.
    // This is not a provenance check: an actual keyDown can still be an
    // unpaired/injected event, which the forwarding path handles separately.
    if (!MLIsKeyboardKeyEvent(event)) {
        // Non-keyboard event: SWALLOW (return YES) to prevent it from
        // falling through to keyDown: which would send garbage to remote.
        return YES;
    }

    // -----------------------------------------------------------------------
    // TEARDOWN FAST-PATH
    //
    // Once stopStreamInProgress / reconnectInProgress is set or the HID
    // teardown has already fired, shouldSendInputEvents becomes NO.
    // The code below silently returns YES without doing anything: the
    // event is swallowed, the disconnect never happens, and AppKit
    // eventually falls through to NSBeep().
    //
    // This early-exit fast-path:
    //   1. If teardown already happened -> swallow silently (no beep, no op).
    //   2. If user is pressing the configured disconnect shortcut even when
    //      stopStreamInProgress is already set -> fall through the normal
    //      shortcut path so performCloseStreamWindow can still fire.
    //   3. For any other key during teardown / reconnect: SWALLOW silently
    //      with return YES, so AppKit never plays NSBeep.
    // -----------------------------------------------------------------------
    const BOOL alreadyTornDown = self.hidSupport.keyboardTeardownAlreadyCalled
        || !self.hidSupport.shouldSendInputEvents;
    const BOOL inTransition = alreadyTornDown
        || self.stopStreamInProgress
        || self.reconnectInProgress;

    StreamShortcut *disconnectOptionsShortcut = [self streamShortcutForAction:MLShortcutActionShowDisconnectOptions];
    const NSEventModifierFlags eventModifierFlags = MLRelevantShortcutModifiers(event.modifierFlags);
    StreamShortcut *disconnectShortcut = [self streamShortcutForAction:MLShortcutActionDisconnectStream];
    StreamShortcut *quitShortcut = [self streamShortcutForAction:MLShortcutActionCloseAndQuitApp];
    StreamShortcut *reconnectShortcut = [self streamShortcutForAction:MLShortcutActionReconnectStream];

    const BOOL criticalShortcut =
        [self event:event matchesShortcut:disconnectShortcut]
        || [self event:event matchesShortcut:disconnectOptionsShortcut]
        || [self event:event matchesShortcut:quitShortcut]
        || [self event:event matchesShortcut:reconnectShortcut];

    if (inTransition && !criticalShortcut) {
        // Swallow completely. No NSBeep, no hidSupport call, nothing.
        Log(LOG_D, @"[diag] onKeyboardEquivalent: swallowed key kVK=%hd during teardown (torn=%d stop=%d reconn=%d mods=0x%llx)",
            event.keyCode,
            self.hidSupport.keyboardTeardownAlreadyCalled ? 1 : 0,
            self.stopStreamInProgress ? 1 : 0,
            self.reconnectInProgress ? 1 : 0,
            (unsigned long long)eventModifierFlags);
        return YES;
    }


    if ([self handleKeyboardTranslationRuleForEvent:event]) {
        return [self consumeKeyDownEvent:event];
    }
    
    if (event.keyCode == kVK_ANSI_1 && eventModifierFlags == NSEventModifierFlagCommand) {
        [self.hidSupport releaseAllModifierKeys];
        return NO;
    }
    
    if ((event.keyCode == kVK_ANSI_Grave && eventModifierFlags == NSEventModifierFlagCommand)
        || (event.keyCode == kVK_ANSI_H && eventModifierFlags == NSEventModifierFlagCommand)
        ) {
        if (![self isWindowFullscreen]) {
            [self.hidSupport releaseAllModifierKeys];
            return NO;
        }
    }
    
    if ((event.keyCode == kVK_ANSI_F && eventModifierFlags == (NSEventModifierFlagControl | NSEventModifierFlagCommand))
        || (event.keyCode == kVK_ANSI_F && eventModifierFlags == NSEventModifierFlagFunction)) {
        [self.hidSupport releaseAllModifierKeys];
        return NO;
    }

    if ([self event:event matchesShortcut:disconnectOptionsShortcut]) {
        self.pendingOptionUncaptureToken += 1;
        [self.hidSupport releaseAllModifierKeys];
        [self performClose:nil];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:disconnectShortcut]) {
        self.pendingOptionUncaptureToken += 1;
        [self.hidSupport releaseAllModifierKeys];
        [self requestStreamCloseWithSource:@"keyboard-custom-disconnect"];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:quitShortcut]) {
        self.pendingOptionUncaptureToken += 1;
        [self.hidSupport releaseAllModifierKeys];
        [self performCloseAndQuitApp:nil];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:reconnectShortcut]) {
        [self.hidSupport releaseAllModifierKeys];
        [self reconnectFromMenu:nil];
        return [self consumeKeyDownEvent:event];
    }

    if (event.keyCode == kVK_ANSI_W && eventModifierFlags == NSEventModifierFlagCommand) {
        Log(LOG_D, @"[diag] cmd+w swallowed after custom handlers: %@", MLDisconnectEventSummary(event));
        [self.hidSupport releaseAllModifierKeys];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:[self streamShortcutForAction:MLShortcutActionTogglePerformanceOverlay]]) {
        if (event.isARepeat) {
            // AppKit keeps sending keyDown while a key is held and the key-equivalent
            // chain delivers those repeats exactly like the first press, so the action
            // below would run once per repeat: a panel would strobe, and a rule bound to
            // a window rebuild would lift the player's held modifiers over and over.
            // Consuming it is not optional -- the first press was never forwarded, so a
            // repeat allowed to fall through hands the host a key the player only ever
            // bound to the client.
            return [self consumeKeyDownEvent:event];
        }
        self.pendingOptionUncaptureToken += 1;
        [self toggleOverlay];
        [self showShortcutOSDForAction:MLShortcutActionTogglePerformanceOverlay];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:[self streamShortcutForAction:MLShortcutActionToggleMouseMode]]) {
        if (event.isARepeat) {
            // AppKit keeps sending keyDown while a key is held and the key-equivalent
            // chain delivers those repeats exactly like the first press, so the action
            // below would run once per repeat: a panel would strobe, and a rule bound to
            // a window rebuild would lift the player's held modifiers over and over.
            // Consuming it is not optional -- the first press was never forwarded, so a
            // repeat allowed to fall through hands the host a key the player only ever
            // bound to the client.
            return [self consumeKeyDownEvent:event];
        }
        self.pendingOptionUncaptureToken += 1;
        [self toggleMouseMode];
        [self showShortcutOSDForAction:MLShortcutActionToggleMouseMode];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:[self streamShortcutForAction:MLShortcutActionToggleFullscreenControlBall]]) {
        if (event.isARepeat) {
            // AppKit keeps sending keyDown while a key is held and the key-equivalent
            // chain delivers those repeats exactly like the first press, so the action
            // below would run once per repeat: a panel would strobe, and a rule bound to
            // a window rebuild would lift the player's held modifiers over and over.
            // Consuming it is not optional -- the first press was never forwarded, so a
            // repeat allowed to fall through hands the host a key the player only ever
            // bound to the client.
            return [self consumeKeyDownEvent:event];
        }
        self.pendingOptionUncaptureToken += 1;
        [self toggleFullscreenControlBallVisibility];
        [self showShortcutOSDForAction:MLShortcutActionToggleFullscreenControlBall];
        return [self consumeKeyDownEvent:event];
    }

    if ([self event:event matchesShortcut:[self streamShortcutForAction:MLShortcutActionOpenControlCenter]]) {
        if (event.isARepeat) {
            // AppKit keeps sending keyDown while a key is held and the key-equivalent
            // chain delivers those repeats exactly like the first press, so the action
            // below would run once per repeat: a panel would strobe, and a rule bound to
            // a window rebuild would lift the player's held modifiers over and over.
            // Consuming it is not optional -- the first press was never forwarded, so a
            // repeat allowed to fall through hands the host a key the player only ever
            // bound to the client.
            return [self consumeKeyDownEvent:event];
        }
        // See the monitored path: the dock and its menu are alternatives, never stacked.
        if (![self openEdgeMenuDockForControlCenterShortcut]) {
            [self presentControlCenterFromShortcut];
            [self showShortcutOSDForAction:MLShortcutActionOpenControlCenter];
        }
        return [self consumeKeyDownEvent:event];
    }
    
    // -----------------------------------------------------------------------
    // PASS-THROUGH
    //
    // Nothing here consumed the event, so hand it back to AppKit. It arrives at
    // -keyDown:, which sends the DOWN edge, and later at -keyUp:, which sends
    // the UP edge. That pair is the whole reason the host can see a key held.
    //
    // This block used to emit DOWN and UP back to back and then return YES,
    // which turned every key into a tap: holding W reached the host as
    // DOWN,UP,DOWN,UP from autorepeat instead of one held edge, and a second
    // key could never overlap the first, because the UP that closed W was
    // already queued before the next key was read. That is the reported
    // "W and Space collide" symptom, and it affected every held key and every
    // combination, not just those two. The branches above already return NO for
    // the keys they deliberately let through, so this is the same contract the
    // rest of the method has always used.
    // -----------------------------------------------------------------------
    return NO;
}


#pragma mark - Actions

- (void)captureMouse {
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self captureMouse];
        });
        return;
    }
    if (self.isMouseCaptured || self.userReleasedInput || [self edgeMenuOwnsPointer]) {
        return;
    }

    [self refreshEdgeSensorSummonPreference];
    [self resetEdgeSensorPointerState];
    [self refreshSystemKeyboardShortcutCapturePreference];
    [self updateSystemHotkeySuppression];

    if (self.stopStreamInProgress || self.reconnectInProgress) {
        return;
    }

    if (self.spaceTransitionInProgress) {
        [self noteInputDiagnosticsCaptureSkipped:@"space-transition"];
        Log(LOG_D, @"[diag] captureMouse skipped: space transition in progress");
        return;
    }
    if (![NSApp isActive]) {
        // If the app is not active, try to activate it first.
        // This prevents the "first click lost" issue where the first click
        // is consumed by the OS for app activation instead of being dispatched
        // to the application.
        [NSApp activateIgnoringOtherApps:YES];
        [self noteInputDiagnosticsCaptureSkipped:@"app-inactive-activating"];
        Log(LOG_D, @"[diag] captureMouse: app inactive, activating...");
        // Return early; the capture will be re-attempted when the app becomes active
        // via the NSApplicationDidBecomeActiveNotification observer.
        return;
    }

    NSWindow *window = self.view.window;
    if (!window) {
        [self noteInputDiagnosticsCaptureSkipped:@"window-nil"];
        Log(LOG_D, @"[diag] captureMouse skipped: window is nil");
        return;
    }
    if (![self isWindowInCurrentSpace]) {
        [self noteInputDiagnosticsCaptureSkipped:@"window-not-current-space"];
        Log(LOG_D, @"[diag] captureMouse skipped: window not in current space");
        return;
    }
    NSScreen *screen = window.screen;
    if (!screen) {
        [self noteInputDiagnosticsCaptureSkipped:@"screen-nil"];
        Log(LOG_D, @"[diag] captureMouse skipped: screen is nil");
        return;
    }

    NSDictionary* prefs = [SettingsClass getSettingsFor:self.app.host.uuid];
    BOOL showLocalCursor = prefs ? [prefs[@"showLocalCursor"] boolValue] : NO;
    NSString *mouseMode = [SettingsClass mouseModeFor:self.app.host.uuid];
    self.isRemoteDesktopMode = [mouseMode isEqualToString:@"remote"];
    if (![self hasReadyInputContext]) {
        [self noteInputDiagnosticsCaptureSkipped:@"input-context-unavailable"];
        Log(LOG_D, @"[diag] captureMouse skipped: input context unavailable");
        return;
    }

    self.streamView.prefersHiddenLocalCursor = !showLocalCursor;
    [self.streamView refreshPreferredLocalCursor];

    // Hide system cursor in both game mode and remote desktop mode (unless showLocalCursor is enabled)
    if (!showLocalCursor) {
        if (self.cursorHiddenCounter == 0) {
            [NSCursor hide];
            self.cursorHiddenCounter++;
        }
        if (MLCGCursorIsVisibleCompat()) {
            CGDirectDisplayID displayID = [self cursorDisplayIDForCurrentWindow];
            CGError error = CGDisplayHideCursor(displayID);
            if (error == kCGErrorSuccess) {
                self.cgCursorHiddenCounter += 1;
            }
        }
        // In game mode, also disassociate mouse from cursor position
        if (!self.isRemoteDesktopMode) {
            CGAssociateMouseAndMouseCursorPosition(NO);
            CGRect rectInWindow = [self.view convertRect:self.view.bounds toView:nil];
            CGRect rectInScreen = [window convertRectToScreen:rectInWindow];
            CGFloat screenHeight = screen.frame.size.height;
            if (screenHeight <= 0) {
                return;
            }
            CGPoint cursorPoint = CGPointMake(CGRectGetMidX(rectInScreen), NSMaxY(NSScreen.screens.firstObject.frame) - CGRectGetMidY(rectInScreen));
            CGWarpMouseCursorPosition(cursorPoint);
            [self.hidSupport suppressRelativeMouseMotionForMilliseconds:120];
        }
    }

    [self enableMenuItems:NO];

    [self disallowDisplaySleep];

    // Always enable input when capture is active to avoid accidental lockout
    self.hidSupport.shouldSendInputEvents = YES;
    self.controllerSupport.shouldSendInputEvents = YES;
    [self.hidSupport refreshKeyboardModifiersForCapture];

    // K1.2: open the composition session for this capture when the per-host
    // setting is on. The setting can flip mid-session; re-reading it on
    // every capture keeps the two in lock step without an observer.
    self.hidSupport.imeLocalCompositionEnabled =
        [SettingsClass imeLocalCompositionFor:self.hidSupport.host.uuid];
    self.hidSupport.imeCandidateAnchorRect = [self imeCandidateAnchorRect];
    [self.hidSupport beginIMECompositionIfEnabled];

    self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
    self.pendingFreeMouseReentryAtMs = 0;
    self.pendingMouseExitedRecapture = NO;
    self.pendingMouseUncaptureAfterButtonsReleased = NO;
    self.hasCoreHIDFreeMouseLastTruthPoint = NO;
    self.pendingHybridRemoteCursorSync = self.isRemoteDesktopMode && ![self usesAbsoluteRemoteDesktopPointerSync];
    self.isMouseCaptured = YES;
    [self refreshMouseMovedAcceptanceState];
    [self updateControlCenterEntrypointHints];
    [self noteInputDiagnosticsCaptureArmed];
    // The settings-change path is the only place that records the pointer path, so a
    // session that never touched a mouse setting leaves the ledger empty and the
    // report prints unknown for a path that was in force the whole time. Capture is
    // where the session commits to its input state, so record it there.
    [self.hidSupport recordMouseInputPathStateIntoLedger];
    Log(LOG_D, @"[diag] captureMouse armed: key=%d fullscreen=%d remoteDesktop=%d inputCtx=%p",
        window.isKeyWindow ? 1 : 0,
        [self isWindowFullscreen] ? 1 : 0,
        self.isRemoteDesktopMode ? 1 : 0,
        self.hidSupport.inputContext);
    [AIEventEmitter emit:@"mouse_capture"
                   data:@{@"captured": @YES,
                          @"remote_desktop": @(self.isRemoteDesktopMode),
                          @"fullscreen": @([self isWindowFullscreen])}];
}

// K1.2: the candidate window anchors at the stream view's top-left corner
// in screen coordinates; NSZeroRect when the view is not on screen yet.
- (NSRect)imeCandidateAnchorRect {
    NSView *view = self.view;
    if (view == nil || view.window == nil) {
        return NSZeroRect;
    }
    NSRect inWindow = [view convertRect:view.bounds toView:nil];
    NSRect onScreen = [view.window convertRectToScreen:inWindow];
    return NSMakeRect(NSMinX(onScreen), NSMinY(onScreen), 1.0, 1.0);
}

- (void)uncaptureMouse {
    [self uncaptureMouseWithCode:@"MUC000" reason:@"legacy-direct-call"];
}

- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason {
    [self logMouseUncaptureStage:@"requested" code:code reason:reason];
    if (![NSThread isMainThread]) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self uncaptureMouseWithCode:code reason:reason];
        });
        return;
    }
    [self resetEdgeSensorPointerState];
    if (!self.isMouseCaptured && self.cursorHiddenCounter == 0 && self.cgCursorHiddenCounter == 0 && !self.hidSupport.shouldSendInputEvents) {
        [self logMouseUncaptureStage:@"skip-already-released" code:code reason:reason];
        return;
    }

    // Closing the window is also an input teardown. Do not require a window
    // to return held keys/buttons or restore the cursor's global hide balance.
    self.hidSupport.shouldSendInputEvents = NO;
    self.controllerSupport.shouldSendInputEvents = NO;

    self.streamView.prefersHiddenLocalCursor = NO;
    [self.streamView refreshPreferredLocalCursor];

    // New input is closed; owned releases still use the attached input context.
    [self.hidSupport releaseAllHeldKeys];
    // K1.2: releaseAllHeldKeys above already flushed the last commit onto the
    // still-live context. Only now does the session close and discard any
    // draft that was still marked; ending it earlier would reset the client
    // and drop that commit.
    [self.hidSupport endIMEComposition];
    self.hidSupport.imeLocalCompositionEnabled = NO;
    // The same reason, one tracker over: flagsChanged: stops reaching the sync
    // the moment input is off, so a modifier the host was told about has to be
    // returned here or it stays down over every pointer click that follows.
    [self.hidSupport releaseRemoteModifierKeysForUncapture];
    [self.hidSupport releaseAllPressedMouseButtons];
    // Reset the controller's local edge tracker after the shared button ledger.
    [self.controllerSupport releaseRemoteMouseButtonsForUncapture];
    [self.hidSupport resetScrollInputState];
    self.pendingMouseUncaptureAfterButtonsReleased = NO;
    self.pendingMouseUncaptureRecheckScheduled = NO;
    self.hasCoreHIDFreeMouseLastTruthPoint = NO;

    {
        CGAssociateMouseAndMouseCursorPosition(YES);
        while (self.cgCursorHiddenCounter > 0) {
            CGDisplayShowCursor([self cursorDisplayIDForCurrentWindow]);
            self.cgCursorHiddenCounter--;
        }
        while (self.cursorHiddenCounter != 0) {
            [NSCursor unhide];
            self.cursorHiddenCounter --;
        }
    }
    
    [self enableMenuItems:YES];
    
    [self allowDisplaySleep];
    self.pendingFreeMouseReentryEdge = MLFreeMouseExitEdgeNone;
    self.pendingFreeMouseReentryAtMs = 0;
    self.pendingMouseExitedRecapture = NO;
    self.isMouseCaptured = NO;
    [self refreshMouseMovedAcceptanceState];
    [self updateControlCenterEntrypointHints];
    [self noteInputDiagnosticsUncapture];
    [self logMouseUncaptureStage:@"commit" code:code reason:reason];
}

@end
