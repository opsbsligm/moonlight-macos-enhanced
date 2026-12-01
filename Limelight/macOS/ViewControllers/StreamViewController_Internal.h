//
//  StreamViewController_Internal.h
//  Moonlight for macOS
//

#pragma once

#import "StreamViewController.h"
#import "StreamingSessionManager.h"
#import <QuartzCore/QuartzCore.h>
#import "StreamViewMac.h"
#import "GlassOverlayContainer.h"
#import "MLStreamReconnector.h"
#import "AppsViewController.h"
#import "NSWindow+Moonlight.h"
#import "AlertPresenter.h"
#import "Connection.h"
#import "StreamConfiguration.h"
#import "DataManager.h"
#import "ControllerSupport.h"
#import "StreamManager.h"
#import "VideoDecoderRenderer.h"
#import "HIDSupport.h"
#import "Moonlight-Swift.h"
#import "LogBuffer.h"
#import "USBBusSnapshot.h"
#import "USBMenuStatus.h"

#import <IOKit/pwr_mgt/IOPMLib.h>
#import <Carbon/Carbon.h>
#include <arpa/inet.h>

#import "Localization.h"

// Forward declarations rather than an import: this header is included by most of the macOS
// sources, and DiagnosticsReportBuilder.h opens an NS_ASSUME_NONNULL region. Pulling that
// region into a header whose own pointers are unannotated makes every one of them a
// nullability-completeness warning, so the two value types the diagnostics block hands out
// are named here and the file that reads them does the import.
@class DiagnosticsFeatureParam;
@class DiagnosticsFeatureState;

#include "Limelight.h"
#include "Limelight-internal.h"

@import VideoToolbox;

// Which stream-menu submenu a button of the connection-timeout overlay should open.
// The overlay used to look those items up by their title, comparing against a
// Chinese literal: `if ([item.title isEqualToString:@"屏幕"])`. The titles are
// localized, so that comparison only worked in the Chinese interface -- in English
// the loop matched nothing, `popUpMenuPositioningItem:` was never reached, and the
// Resolution, Bitrate and Display Mode buttons did nothing at all without saying so.
// A tag is AppKit's contract for "this item, in whatever language it is wearing",
// and it is set where the item is built rather than assumed from what it says.
typedef NS_ENUM(NSInteger, StreamMenuSection) {
    StreamMenuSectionWindow = 7201,
    StreamMenuSectionMonitor = 7202,
    StreamMenuSectionQuality = 7203,
};

typedef NS_ENUM(NSInteger, PendingWindowMode) {
    PendingWindowModeNone,
    PendingWindowModeWindowed,
    PendingWindowModeBorderless
};

typedef NS_ENUM(NSInteger, MLFreeMouseExitEdge) {
    MLFreeMouseExitEdgeNone,
    MLFreeMouseExitEdgeLeft,
    MLFreeMouseExitEdgeRight,
    MLFreeMouseExitEdgeTop,
    MLFreeMouseExitEdgeBottom,
};

static NSString * const MLShortcutActionReleaseMouseCapture = @"releaseMouseCapture";
static NSString * const MLShortcutActionTogglePerformanceOverlay = @"togglePerformanceOverlay";
static NSString * const MLShortcutActionToggleMouseMode = @"toggleMouseMode";
static NSString * const MLShortcutActionToggleFullscreenControlBall = @"toggleFullscreenControlBall";
static NSString * const MLShortcutActionShowDisconnectOptions = @"showDisconnectOptions";
static NSString * const MLShortcutActionDisconnectStream = @"disconnectStream";
static NSString * const MLShortcutActionCloseAndQuitApp = @"closeAndQuitApp";
static NSString * const MLShortcutActionReconnectStream = @"reconnectStream";
static NSString * const MLShortcutActionOpenControlCenter = @"openControlCenter";
static NSString * const MLShortcutActionToggleBorderlessWindowed = @"toggleBorderlessWindowed";

// Presentation is exclusive; pointer return intent is stored separately.
typedef NS_ENUM(NSInteger, MLEdgeMenuPhase) {
    MLEdgeMenuPhaseHidden,
    MLEdgeMenuPhaseCollapsed,
    MLEdgeMenuPhaseExpanded,
    MLEdgeMenuPhaseMenu,
    MLEdgeMenuPhaseDragging,
};

static CGFloat const MLEdgeMenuButtonWidth = 56.0;
static CGFloat const MLEdgeMenuButtonHeight = 56.0;
static CGFloat const MLEdgeMenuButtonInsetY = 88.0;
// How far into the stream the docked handle reaches. The handle is a permanent
// affordance: the player has to see where the control bar is without hunting, and the
// click that opens the bar has to land on something the player was shown. At 8pt the
// dock read as an absent seam, while the 56pt panel behind it opened on a click that
// aimed at nothing - the "it fires on its own" complaint in both directions.
static CGFloat const MLEdgeMenuButtonVisiblePeek = 34.0;
// The tab is drawn thinner than the panel that carries it, so the dock reads as a tab
// and not as a panel that happens to sit half off screen. Growing the drawing to the
// panel's own width is all "armed" means: the handle answers the pointer that arrived
// at the edge, and the click is still what opens the bar.
static CGFloat const MLEdgeMenuHandleIdleThickness = 14.0;
// Wave C: the 14pt idle tab is the shipped hand-feel. Thinning it below 10pt makes
// the target harder to see and hit; thickening it past 20pt starts to read as a
// button, not a tab. The armed 30pt and the 48pt length stay fixed.
static CGFloat const MLEdgeMenuHandleIdleThicknessMinPoints = 10.0;
static CGFloat const MLEdgeMenuHandleIdleThicknessMaxPoints = 20.0;
static CGFloat const MLEdgeMenuHandleArmedThickness = 30.0;
static CGFloat const MLEdgeMenuHandleLength = 48.0;
// A click may fall on the 2pt of air the tab floats on plus this much again, and no
// further in. It used to be 6pt, which made the target 22pt deep and swallowed presses
// meant for a HUD or a taskbar sitting on the seam: the bar opened because something was
// clicked near the edge, not because the player aimed at the tab. The tab flush with the
// edge is the target, and a wider invisible band would only be a second sensor.
static CGFloat const MLEdgeMenuHandleHitSlop = 2.0;
static CGFloat const MLEdgeMenuInteractionOutwardPadding = 6.0;
static CGFloat const MLEdgeMenuInteractionInwardPadding = 8.0;
static CGFloat const MLEdgeMenuInteractionVerticalPadding = 8.0;
static NSTimeInterval const MLEdgeMenuAutoCollapseDelay = 0.45;
// E1 parameterisation: the shipped 450ms is the regression anchor. A range wider than
// 300-1000ms lets the bar either out-race the pointer or hand it back so late that a
// dismissal looks frozen.
static NSTimeInterval const MLEdgeMenuAutoCollapseMinSeconds = 0.30;
static NSTimeInterval const MLEdgeMenuAutoCollapseMaxSeconds = 1.00;

// One timer, two honest durations, chosen by one fact the timer already reads.
// 450ms is what a pointer that has just left the bar deserves. A bar summoned by a
// keyboard has to be reachable from wherever the pointer happens to be --
// in locked game mode the local pointer is parked at the centre of the screen, and
// 960 points of travel is not 450ms: the bar vanished before it could be clicked, so
// the entry the player asked for looked broken. Until the pointer has actually been
// on the bar, the bar waits.
static NSTimeInterval const MLEdgeMenuSummonGraceDelay = 2.5;
// Wave C: 2.5s is the shipped wait for a keyboard-summoned bar nobody has hovered.
// Under 1s the bar closes before a pointer parked anywhere but the tab can reach
// it; past 6s a summon nobody wanted lingers.
static NSTimeInterval const MLEdgeMenuSummonGraceMinSeconds = 1.0;
static NSTimeInterval const MLEdgeMenuSummonGraceMaxSeconds = 6.0;

// Activation is a narrow local-pointer target at the dock, independent of the
// expanded interaction region and of the host's resolution or mouse acceleration.
// It only governs states where the local pointer is authoritative (free mouse or an
// explicit release); a locked game pointer never reaches hover semantics at all.
// 12pt is wide enough to stop on reliably after a release yet shallow enough that a
// pointer parked anywhere but against the dock never qualifies.
static CGFloat const MLEdgeSensorBandWidth = 12.0;
// E1 parameterisation: 12pt is what shipping proves; the slider widens to 16pt for
// a pointer that overshoots and narrows to 8pt so a parked cursor against the edge
// never reopens the bar from the title bar above it.
static CGFloat const MLEdgeSensorBandWidthMinPoints = 8.0;
static CGFloat const MLEdgeSensorBandWidthMaxPoints = 16.0;
// Lighting the tab is feedback, not an action: it sends nothing, opens nothing and leaves
// the pointer with the game. A quarter second of it made a pointer that was already at the
// edge read as ignored, so the wait is now below the threshold where a hover response feels
// delayed, while still being a timer so the fire-time revalidation keeps its meaning.
static NSTimeInterval const MLEdgeSensorDwellSeconds = 0.12;
// E1 parameterisation: the shipped 120ms reads as instant; letting it drift above
// 300ms turns arrival into a deliberate hover that the player will keep missing.
static NSTimeInterval const MLEdgeSensorDwellMinSeconds = 0.060;
static NSTimeInterval const MLEdgeSensorDwellMaxSeconds = 0.300;
// Locked game motion has no local cursor to hover with, and a player who never
// releases the pointer has no edge to arrive at. The pointer entry for that mode
// is a flick: one continuous same-direction push at the docked edge, fast enough
// that aiming cannot fake it. The old slam gesture died because 144pt inside 1.5s
// is ordinary aim; these thresholds ask for ~2800pt/s of pure one-way travel,
// a reversed stroke breaks the accumulation, and a second flick waits two seconds.
static CGFloat const MLEdgeSensorFlickMinTravel = 700.0;
// Wave C: 700pt in 0.25s is the shipped one-way stroke. Below 400pt a deliberate
// aim along the edge can fake a summon; past 1200pt the flick is a real swipe the
// player must commit to, which is fine but no tighter than it needs to be.
static CGFloat const MLEdgeSensorFlickMinTravelMinPoints = 400.0;
static CGFloat const MLEdgeSensorFlickMinTravelMaxPoints = 1200.0;
static NSTimeInterval const MLEdgeSensorFlickWindowSeconds = 0.25;
static NSTimeInterval const MLEdgeSensorFlickResteerGapSeconds = 0.12;
static NSTimeInterval const MLEdgeSensorFlickCooldownMs = 2000.0;

// A locked relative-mode pointer has no authoritative position, and the accumulated-motion
// gesture that used to stand in for arrival is deleted, not retuned: a 48pt flick, a 24pt
// return and a second flick inside 1.5 seconds is what aiming at moving targets looks like,
// and every completion answered it by taking the pointer out of the game. Locked mode has
// no pointer-based entry. The configured control-center shortcut opens the bar, and the
// configured release shortcut frees the pointer so the tab can be lit and clicked like
// arrival at any other edge.

// Which moments the app takes the system's own global hotkeys away for. Always captures
// covers a borderless window that is not fullscreen; never is the regression anchor.
typedef NS_ENUM(NSInteger, MLSystemKeyboardShortcutCapture) {
    MLSystemKeyboardShortcutCaptureFollowFullscreen = 0,
    MLSystemKeyboardShortcutCaptureAlways = 1,
    MLSystemKeyboardShortcutCaptureNever = 2,
};

static CGFloat const MLFreeMouseReentryDelayMs = 140.0;
static CGFloat const MLFreeMouseReentryInset = 32.0;
static BOOL const MLUseOnScreenControlCenterEntrypoints = YES;
static BOOL const MLUseFloatingControlOrb = YES;

static inline NSEventModifierFlags MLRelevantShortcutModifiers(NSEventModifierFlags flags) {
    return flags & (NSEventModifierFlagShift | NSEventModifierFlagControl | NSEventModifierFlagOption | NSEventModifierFlagCommand | NSEventModifierFlagFunction);
}

// Shift is not a free modifier in a game. It is sprint, aim, crouch-walk and the
// jump variant, and the player holds it while pressing the movement cluster, so a
// rule triggered by Shift+W is reachable by ordinary play. A matched rule consumes
// the press, which means the host never learns the player started running forward,
// and the release that does arrive reads as a key letting go on its own. The
// report this produced was "W and Space collide when I play": the binding looked
// harmless in the settings form, and the game lost the keys at runtime.
//
// Control, Option and Command are exempt because no game reads one of them as an
// action of its own, so a binding behind one cannot be reached by playing. Function
// alone is exempt as well: a bare F-key carries its own risk, but a player picks
// that knowingly and nothing has reported it.
//
// The settings form asks the same question in Swift, as
// StreamShortcutProfile.shortcutUsesGameplayOnlyModifiers, because the runtime
// cannot depend on the form having refused the shape: rules are decoded from
// per-host stored data and normalization repairs identity, not validity. The two
// are pinned to each other by scripts/constraints-audit.py, and this function is
// compiled and played key by key by scripts/gameplay-modifier-tests.py.
static inline BOOL MLShortcutUsesGameplayOnlyModifiers(NSEventModifierFlags relevantModifiers,
                                                       BOOL hasKeyCode,
                                                       BOOL modifierOnly) {
    if (!hasKeyCode || modifierOnly) {
        return NO;
    }
    const NSEventModifierFlags outsideGames = NSEventModifierFlagControl |
                                              NSEventModifierFlagOption |
                                              NSEventModifierFlagCommand;
    if (relevantModifiers & outsideGames) {
        return NO;
    }
    return (relevantModifiers & NSEventModifierFlagShift) != 0;
}

static inline BOOL MLIsPrivateOrLocalIPv4String(NSString *ip) {
    struct in_addr addr;
    if (inet_pton(AF_INET, ip.UTF8String, &addr) != 1) {
        return NO;
    }

    uint32_t host = ntohl(addr.s_addr);
    if ((host & 0xFF000000) == 0x0A000000) return YES;
    if ((host & 0xFFF00000) == 0xAC100000) return YES;
    if ((host & 0xFFFF0000) == 0xC0A80000) return YES;
    if ((host & 0xFFFF0000) == 0xA9FE0000) return YES;
    if ((host & 0xFF000000) == 0x7F000000) return YES;
    return NO;
}

static inline BOOL MLIsPrivateOrLocalIPv6String(NSString *ip) {
    struct in6_addr addr6;
    if (inet_pton(AF_INET6, ip.UTF8String, &addr6) != 1) {
        return NO;
    }

    BOOL isLoopback = YES;
    for (int i = 0; i < 15; i++) {
        if (addr6.s6_addr[i] != 0) {
            isLoopback = NO;
            break;
        }
    }
    if (isLoopback && addr6.s6_addr[15] == 1) {
        return YES;
    }

    if (addr6.s6_addr[0] == 0xFE && (addr6.s6_addr[1] & 0xC0) == 0x80) {
        return YES;
    }

    if ((addr6.s6_addr[0] & 0xFE) == 0xFC) {
        return YES;
    }

    return NO;
}

static inline BOOL MLIsIpLiteralString(NSString *host) {
    if (host.length == 0) {
        return NO;
    }
    struct in_addr addr4;
    if (inet_pton(AF_INET, host.UTF8String, &addr4) == 1) {
        return YES;
    }
    struct in6_addr addr6;
    return inet_pton(AF_INET6, host.UTF8String, &addr6) == 1;
}

static inline BOOL MLShouldTreatAsKnownLocalHost(NSString *host) {
    if (host.length == 0) {
        return NO;
    }
    NSString *lower = host.lowercaseString;
    if ([lower isEqualToString:@"localhost"] || [lower hasSuffix:@".local"]) {
        return YES;
    }
    if (!MLIsIpLiteralString(host)) {
        return NO;
    }
    return MLIsPrivateOrLocalIPv4String(host) || MLIsPrivateOrLocalIPv6String(host);
}

static inline NSString *MLDisconnectEventSummary(NSEvent *event) {
    if (event == nil) {
        return @"(null)";
    }
    NSString *chars = event.charactersIgnoringModifiers ?: @"";
    NSEventModifierFlags mods = event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    return [NSString stringWithFormat:@"type=%ld keyCode=%hu mods=0x%llx chars=%@ win=%ld",
            (long)event.type,
            event.keyCode,
            (unsigned long long)mods,
            chars,
            (long)event.window.windowNumber];
}
/// Single source of truth: is this NSEvent a keyboard event?
/// Mouse / tablet / gesture / scroll events have UNDEFINED -keyCode
/// semantics. Some device drivers return garbage values that collide
/// with real kVK_ANSI_* constants (e.g. kVK_ANSI_C == 8) during
/// multi-click dispatch. ALL keyCode readers MUST gate on this FIRST.
static inline BOOL MLIsKeyboardKeyEvent(NSEvent *event) {
    if (event == nil) {
        return NO;
    }
    switch (event.type) {
        case NSEventTypeKeyDown:
        case NSEventTypeKeyUp:
        case NSEventTypeFlagsChanged:
            return YES;
        default:
            return NO;
    }
}
static inline CGFloat MLMeasureMultilineTextHeight(NSString *text, NSFont *font, CGFloat width) {
    if (text.length == 0 || font == nil || width <= 0.0) {
        return 0.0;
    }

    NSDictionary<NSAttributedStringKey, id> *attributes = @{ NSFontAttributeName: font };
    NSRect rect = [text boundingRectWithSize:NSMakeSize(width, CGFLOAT_MAX)
                                     options:NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingUsesFontLeading
                                  attributes:attributes];
    return ceil(NSHeight(rect));
}

static inline CGFloat MLOverlayButtonWidth(NSButton *button, CGFloat minWidth, CGFloat maxWidth) {
    if (button == nil) {
        return minWidth;
    }

    NSDictionary<NSAttributedStringKey, id> *attributes = @{
        NSFontAttributeName: button.font ?: [NSFont systemFontOfSize:[NSFont systemFontSize]]
    };
    CGFloat titleWidth = ceil([button.title sizeWithAttributes:attributes].width);
    CGFloat imageWidth = button.image != nil ? MAX(14.0, button.image.size.width) + 8.0 : 0.0;
    CGFloat width = titleWidth + imageWidth + 24.0;
    return MIN(maxWidth, MAX(minWidth, width));
}

static inline BOOL MLGetUsableRttInfo(PML_CONTROL_STREAM_CONTEXT controlCtx, uint32_t *rtt, uint32_t *rttVar) {
    uint32_t currentRtt = 0;
    uint32_t currentRttVar = 0;
    if (controlCtx == NULL || !LiGetEstimatedRttInfoCtx(controlCtx, &currentRtt, &currentRttVar)) {
        return NO;
    }

    if (currentRtt == 0 && currentRttVar == 0) {
        return NO;
    }

    if (rtt != NULL) {
        *rtt = currentRtt;
    }
    if (rttVar != NULL) {
        *rttVar = currentRttVar;
    }
    return YES;
}

static inline NSString *MLRttLogSummary(PML_CONTROL_STREAM_CONTEXT controlCtx) {
    uint32_t rtt = 0;
    uint32_t rttVar = 0;
    if (!MLGetUsableRttInfo(controlCtx, &rtt, &rttVar)) {
        return @"n/a";
    }

    NSString *rttText = rtt == 0 ? @"<1" : [NSString stringWithFormat:@"%u", rtt];
    NSString *rttVarText = rttVar == 0 ? @"<1" : [NSString stringWithFormat:@"%u", rttVar];
    return [NSString stringWithFormat:@"%@/%@", rttText, rttVarText];
}

static const NSTimeInterval MLControlCenterRefreshIntervalSec = 0.5;
static const NSTimeInterval MLStatsOverlayRefreshIntervalSec = 0.5;

@protocol MLStreamScopedCallbackOwner <ConnectionCallbacks>
- (BOOL)isActiveStreamGeneration:(NSUInteger)generation;
@end

@interface MLEdgeMenuHandleView : NSView
@property (nonatomic, strong, readonly) NSImageView *iconView;
@property (nonatomic, copy) void (^activationHandler)(NSEvent *event);
@property (nonatomic, copy) void (^dragHandler)(NSGestureRecognizerState state, NSPoint translation);
@property (nonatomic, copy) void (^hoverHandler)(NSEvent *event);
@property (nonatomic) BOOL activeAppearance;
@property (nonatomic) BOOL compactAppearance;
// The compact tab answering a pointer that stopped at the edge. Drawing-only: it
// never hands the pointer over and never opens anything.
@property (nonatomic) BOOL armedAppearance;
@property (nonatomic) MLFreeMouseExitEdge dockEdge;
// Wave C: zero means "use the shipped 14pt idle tab"; the armed 30pt and the
// 48pt length never move. The stream view controller pushes the clamped pref.
@property (nonatomic) CGFloat idleThicknessPoints;
@end

@interface MLEdgeMenuPanel : NSPanel
@end

@interface StreamViewController ()

@property (nonatomic, strong) ControllerSupport *controllerSupport;
@property (nonatomic, strong) HIDSupport *hidSupport;
@property (nonatomic) BOOL useSystemControllerDriver;
@property (nonatomic, strong) StreamManager *streamMan;
@property (nonatomic, strong) NSOperationQueue *streamOpQueue;
@property (nonatomic, strong) MLStreamReconnector *reconnector;
@property (nonatomic, readonly) StreamViewMac *streamView;
@property (nonatomic, strong) id windowDidExitFullScreenNotification;
@property (nonatomic, strong) id windowDidEnterFullScreenNotification;
@property (nonatomic, strong) id windowDidResignKeyNotification;
@property (nonatomic, strong) id windowDidBecomeKeyNotification;
@property (nonatomic, strong) id windowWillCloseNotification;
@property (nonatomic, strong) id appDidBecomeActiveObserver;
@property (nonatomic, strong) id appDidResignActiveObserver;
@property (nonatomic) int cursorHiddenCounter;
@property (nonatomic) int cgCursorHiddenCounter;

@property (nonatomic) IOPMAssertionID powerAssertionID;

@property (nonatomic, strong) GlassOverlayContainer *overlayContainer;
@property (nonatomic, strong) NSTextField *overlayLabel;
@property (nonatomic, strong) NSTimer *statsTimer;
@property (nonatomic, strong) NSTimer *streamHealthTimer;
@property (nonatomic, strong) NSTimer *inputDiagnosticsTimer;
@property (nonatomic) BOOL inputDiagnosticsFinalized;
@property (nonatomic) BOOL inputDiagnosticsDetailActiveForStream;
@property (nonatomic) NSUInteger inputDiagnosticsMouseMoveEvents;
// K1.2: drafts and commits the local IME produced during this stream.
@property (nonatomic) NSUInteger inputDiagnosticsIMECompositions;
@property (nonatomic) NSUInteger inputDiagnosticsIMECommits;
@property (nonatomic) NSUInteger inputDiagnosticsNonZeroRelativeEvents;
@property (nonatomic) NSUInteger inputDiagnosticsRelativeDispatches;
@property (nonatomic) NSUInteger inputDiagnosticsAbsoluteDispatches;
@property (nonatomic) NSUInteger inputDiagnosticsAbsoluteDuplicateSkips;
@property (nonatomic) NSUInteger inputDiagnosticsCoreHIDRawEvents;
@property (nonatomic) NSUInteger inputDiagnosticsCoreHIDDispatches;
@property (nonatomic) NSUInteger inputDiagnosticsSuppressedRelativeEvents;
@property (nonatomic) NSInteger inputDiagnosticsRawRelativeDeltaX;
@property (nonatomic) NSInteger inputDiagnosticsRawRelativeDeltaY;
@property (nonatomic) NSInteger inputDiagnosticsSentRelativeDeltaX;
@property (nonatomic) NSInteger inputDiagnosticsSentRelativeDeltaY;
@property (nonatomic) NSUInteger inputDiagnosticsCaptureArmedCount;
@property (nonatomic) NSUInteger inputDiagnosticsCaptureSkipCount;
@property (nonatomic) NSUInteger inputDiagnosticsRearmCount;
@property (nonatomic) NSUInteger inputDiagnosticsRearmSkippedCount;
@property (nonatomic) NSUInteger inputDiagnosticsRearmDeferredCount;
@property (nonatomic) NSUInteger inputDiagnosticsUncaptureCount;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsRelativeMotionBySource;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsAbsoluteMotionBySource;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsCaptureSkipReasons;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsRearmReasons;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsRearmSkipReasons;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *inputDiagnosticsRearmDeferredReasons;
@property (nonatomic) BOOL streamHealthSawPayload;
@property (nonatomic) NSUInteger streamHealthNoPayloadStreak;
@property (nonatomic) NSUInteger streamHealthNoDecodeStreak;
@property (nonatomic) NSUInteger streamHealthNoRenderStreak;
@property (nonatomic) NSUInteger streamHealthHighDropStreak;
@property (nonatomic) NSUInteger streamHealthFrozenStatsStreak;
@property (nonatomic) uint32_t streamHealthLastReceivedFrames;
@property (nonatomic) uint32_t streamHealthLastDecodedFrames;
@property (nonatomic) uint32_t streamHealthLastRenderedFrames;
@property (nonatomic) uint32_t streamHealthLastTotalFrames;
@property (nonatomic) uint64_t streamHealthLastReceivedBytes;
@property (nonatomic) uint64_t streamHealthLastMitigationMs;
@property (nonatomic) uint64_t streamHealthLastPayloadReconnectMs;
@property (nonatomic) uint64_t streamHealthConnectionStartedMs;
@property (nonatomic) NSInteger streamHealthMitigationStep;
@property (nonatomic) BOOL waitingForFirstRenderedFrame;
@property (nonatomic) int lastConnectionStatus;
@property (nonatomic) NSUInteger connectionPoorStatusBurstCount;
@property (nonatomic) uint64_t connectionPoorStatusBurstWindowStartMs;
@property (nonatomic) uint64_t connectionLastIdrRequestMs;
@property (nonatomic) NSInteger runtimeAutoBitrateCapKbps;
@property (nonatomic) NSInteger runtimeAutoBitrateBaselineKbps;
@property (nonatomic) NSUInteger runtimeAutoBitrateStableStreak;
@property (nonatomic) uint64_t runtimeAutoBitrateLastRaiseMs;

@property (nonatomic, strong) GlassOverlayContainer *connectionWarningContainer;
@property (nonatomic, strong) NSTextField *connectionWarningLabel;

@property (nonatomic, strong) GlassOverlayContainer *notificationContainer;
@property (nonatomic, strong) NSTextField *notificationLabel;
@property (nonatomic, strong) NSTimer *notificationTimer;

@property (nonatomic, strong) GlassOverlayContainer *mouseModeContainer;
@property (nonatomic, strong) NSTextField *mouseModeLabel;

@property (nonatomic) BOOL disconnectWasUserInitiated;
@property (nonatomic) uint64_t suppressConnectionWarningsUntilMs;
@property (nonatomic, copy) NSString *pendingDisconnectSource;
@property (nonatomic) uint64_t lastOptionUncaptureAtMs;
@property (nonatomic) NSUInteger pendingOptionUncaptureToken;
@property (nonatomic) NSUInteger pendingModifierOnlyReleaseToken;
@property (nonatomic) NSEventModifierFlags pendingModifierOnlyReleaseMask;
@property (nonatomic) BOOL isMouseCaptured;
@property (nonatomic) BOOL userReleasedInput;
@property (nonatomic) BOOL isRemoteDesktopMode;
@property (nonatomic) MLFreeMouseExitEdge pendingFreeMouseReentryEdge;
@property (nonatomic) uint64_t pendingFreeMouseReentryAtMs;
@property (nonatomic) uint64_t suppressFreeMouseEdgeUncaptureUntilMs;
@property (nonatomic) BOOL pendingMouseExitedRecapture;
@property (atomic) BOOL stopStreamInProgress;

@property (nonatomic) BOOL shouldAttemptReconnect;
@property (nonatomic) NSInteger reconnectAttemptCount;
@property (nonatomic) BOOL reconnectInProgress;
@property (atomic) NSUInteger activeStreamGeneration;

@property (nonatomic) BOOL reconnectPreserveFullscreenStateValid;
@property (nonatomic) NSInteger reconnectPreservedWindowMode;

@property (nonatomic, strong) NSTitlebarAccessoryViewController *menuTitlebarAccessory;
@property (nonatomic, strong) NSButton *menuTitlebarButton;
@property (nonatomic, strong) MLEdgeMenuPanel *edgeMenuPanel;
@property (nonatomic, strong) MLEdgeMenuHandleView *edgeMenuButton;
@property (nonatomic) NSPoint edgeMenuButtonPanStartOrigin;
@property (nonatomic) MLFreeMouseExitEdge edgeMenuDockEdge;
@property (nonatomic) CGFloat edgeMenuButtonEdgeRatio;
@property (nonatomic, strong) NSTimer *edgeMenuAutoCollapseTimer;
@property (nonatomic) BOOL edgeMenuPointerInside;
// Has the pointer been on the bar during this expansion? It is a record of a fact,
// not a second owner of the lifecycle: it only picks which of the two collapse
// durations the single auto-collapse timer was armed with.
@property (nonatomic) BOOL edgeMenuPointerHasVisited;
@property (nonatomic) MLEdgeMenuPhase edgeMenuPhase;
@property (nonatomic) NSUInteger edgeMenuLifecycleToken;
@property (nonatomic) BOOL edgeMenuTemporaryReleaseActive;

@property (nonatomic, strong) NSMenu *streamMenu;
// Main-thread-owned, immutable enumeration result; never a claim of device attachment.
@property (nonatomic, copy) NSArray<MLUSBDeviceIdentity *> *usbMenuDeviceSnapshot;
@property (nonatomic) MLUSBBusSnapshotStatus usbMenuBusStatus;
@property (nonatomic) BOOL usbMenuScanInFlight;
@property (nonatomic) NSUInteger usbMenuSnapshotGeneration;
@property (nonatomic) NSTimeInterval usbMenuScannedAt;
// What this session's host answered when asked whether it offers USB redirection, held as an
// MLUSBMenuHostClaim and never inferred from the video connection being up. NotAsked is the state
// before the first question and after a host change; an answer belongs to one machine.
@property (nonatomic) NSInteger usbMenuHostClaim;
// One capability question per host per session at a time, because a host's answer does not expire
// on a timer: a menu rebuild that has already heard something must not ask again.
@property (nonatomic) BOOL usbMenuHostClaimInFlight;
// The stream generation the in-flight question was asked on, so a completion from a session that
// has already ended cannot credit its answer to whoever is streaming now.
@property (nonatomic) NSUInteger usbMenuHostClaimGeneration;
// The capability the sidebar last printed, kept only so the log records a transition instead of a
// hover. -1 until the first state is reported.
@property (nonatomic) NSInteger usbMenuLastLoggedCapability;


@property (nonatomic, strong) GlassOverlayContainer *controlCenterPill;
@property (nonatomic, strong) NSImageView *controlCenterSignalImageView;
@property (nonatomic, strong) NSTextField *controlCenterTimeLabel;
@property (nonatomic, strong) NSTextField *controlCenterTitleLabel;
@property (nonatomic, strong) NSTimer *controlCenterTimer;
@property (nonatomic, strong) NSDate *streamStartDate;

@property (nonatomic) BOOL hideFullscreenControlBall;
// Whether the edge summon band is armed for this session. Read on every capture so a
// change made in the settings page lands without restarting the stream; the off state
// is what the regression anchor compares against.
@property (nonatomic) BOOL edgeSensorSummonEnabled;
// Whether a completed dwell opens the dock outright (UU-style arrival) or only lights
// the tab and waits for a click. Read with the other edge-sensor preferences.
@property (nonatomic) BOOL edgeSensorSummonOnArrival;
// E1 overrides for the three published hand-feel numbers. Zero / not set means
// "follow the compile-time constant", which is the shipped default and the
// regression anchor every change is compared against.
@property (nonatomic) CGFloat edgeSensorBandWidthOverridePoints;
@property (nonatomic) NSTimeInterval edgeSensorDwellOverrideSeconds;
@property (nonatomic) NSTimeInterval edgeMenuAutoCollapseOverrideSeconds;
// Wave C: the three remaining sidebar constants, same "zero means follow the
// shipped constant" contract as the E1 trio above.
@property (nonatomic) NSTimeInterval edgeMenuSummonGraceOverrideSeconds;
@property (nonatomic) CGFloat edgeSensorFlickMinTravelOverridePoints;
@property (nonatomic) CGFloat edgeMenuHandleIdleThicknessOverridePoints;
@property (nonatomic, strong) NSTimer *edgeSensorDwellTimer;
@property (nonatomic) double edgeSensorIgnoreMotionUntilMs;
@property (nonatomic) BOOL edgeSensorMustLeaveHoverRegion;
// Whether the docked tab is currently answering the pointer at the edge. The only
// visual state the sensor owns, and the only thing it can change.
@property (nonatomic) BOOL edgeMenuHandleArmed;
// A left press that opened the collapsed tab was consumed locally; its release must
// not reach the host either, or the game sees an unpaired button-up.
@property (nonatomic) BOOL edgeMenuClickConsumedLocally;
// The tab was pressed while the pointer was still captured: the pair is consumed,
// the bar opens on the matching release where a capture transition is safe.
@property (nonatomic) BOOL edgeMenuClickOpensOnRelease;
@property (nonatomic) double edgeSensorLastSampleLogMs;
@property (nonatomic) double edgeSensorLastRefusalLogMs;
@property (nonatomic) double edgeSensorLastInsideLogMs;
// Arm/summon drops are named, not silent: one line a second per path says which
// gate stayed shut, so a field session that never mentions the sensor can still
// answer "why".
@property (nonatomic) double edgeSensorLastDropLogMs;
// The flick accumulator is one stroke, not a history: the moment the pointer
// reverses or pauses, the stroke is over. What survives is only the cooldown.
@property (nonatomic) double edgeSensorFlickSegmentStartMs;
@property (nonatomic) double edgeSensorFlickLastEventMs;
@property (nonatomic) double edgeSensorFlickTravel;
@property (nonatomic) NSInteger edgeSensorFlickDirection;
@property (nonatomic) double edgeSensorFlickCooldownUntilMs;
// The three-way capture mode read from settings, and whether the system's global hotkeys
// are ours to suppress right now. The second is a claim about the outside world, so it is
// only written after the call that changes it reported success.
@property (nonatomic) NSInteger systemKeyboardShortcutCapture;
@property (nonatomic) BOOL systemHotkeysSuppressed;

@property (nonatomic, strong) NSSlider *menuVolumeSlider;
@property (nonatomic, strong) NSSlider *menuBitrateSlider;
@property (nonatomic, strong) NSTextField *menuBitrateValueLabel;

// The log browser sits on the system glass where the system has it; see
// Limelight/macOS/Views/GlassOverlayContainer.h for why one container owns
// that choice.
@property (nonatomic, strong) GlassOverlayContainer *logOverlayContainer;
@property (nonatomic, strong) NSScrollView *logOverlayScrollView;
@property (nonatomic, strong) NSTextView *logOverlayTextView;
@property (nonatomic, strong) NSSearchField *logOverlaySearchField;
@property (nonatomic, strong) NSPopUpButton *logOverlayModePopup;
@property (nonatomic, strong) NSPopUpButton *logOverlayLevelPopup;
@property (nonatomic, strong) NSPopUpButton *logOverlayCategoryPopup;
@property (nonatomic, strong) id logDidAppendObserver;
@property (nonatomic, strong) NSMutableArray<NSString *> *logOverlayAllRawLines;
@property (nonatomic, strong) NSMutableArray<NSString *> *logOverlayDisplayLines;
@property (nonatomic, strong) NSMutableArray<NSString *> *logOverlayPausedRawLines;
@property (nonatomic, copy) NSString *logOverlayLastFoldKey;
@property (nonatomic, copy) NSString *logOverlayLastFoldBaseLine;
@property (nonatomic, copy) NSString *logOverlayModeKey;
@property (nonatomic, copy) NSString *logOverlayMinimumLevelKey;
@property (nonatomic, copy) NSString *logOverlaySearchText;
@property (nonatomic, copy) NSString *logOverlayCategoryFilterKey;
@property (nonatomic) NSUInteger logOverlayLastFoldCount;
@property (nonatomic) NSRange logOverlayLastRenderedRange;
@property (nonatomic) BOOL logOverlayHasLastRenderedRange;
@property (nonatomic) BOOL logOverlayPauseUpdates;
@property (nonatomic) BOOL logOverlayAutoScrollEnabled;
@property (nonatomic) NSUInteger logOverlaySoftMaxLines;
@property (nonatomic) NSUInteger logOverlayTrimToLines;

@property (nonatomic, strong) NSView *reconnectOverlayContainer;
@property (nonatomic, strong) GlassOverlayContainer *reconnectGlassCard;
@property (nonatomic, strong) NSProgressIndicator *reconnectSpinner;
@property (nonatomic, strong) NSTextField *reconnectLabel;

@property (nonatomic, strong) GlassOverlayContainer *timeoutOverlayContainer;
@property (nonatomic, strong) NSTextField *timeoutIconLabel;
@property (nonatomic, strong) NSTextField *timeoutTitleLabel;
@property (nonatomic, strong) NSTextField *timeoutLabel;
@property (nonatomic, strong) NSButton *timeoutReconnectButton;
@property (nonatomic, strong) NSButton *timeoutWaitButton;
@property (nonatomic, strong) NSButton *timeoutExitButton;
@property (nonatomic, strong) NSButton *timeoutResolutionButton;
@property (nonatomic, strong) NSButton *timeoutBitrateButton;
@property (nonatomic, strong) NSButton *timeoutDisplayModeButton;
@property (nonatomic, strong) NSButton *timeoutConnectionButton;
@property (nonatomic, strong) NSButton *timeoutRecommendedProfileButton;
@property (nonatomic, strong) NSButton *timeoutViewLogsButton;
@property (nonatomic, strong) NSButton *timeoutCopyLogsButton;
@property (nonatomic, strong) StreamRiskAssessment *currentStreamRiskAssessment;

@property (nonatomic) NSInteger connectWatchdogToken;
@property (nonatomic) uint64_t connectWatchdogStartMs;
@property (nonatomic) BOOL didAutoReconnectAfterTimeout;

@property (nonatomic, strong) id settingsDidChangeObserver;
@property (nonatomic, strong) id streamShortcutSettingsDidChangeObserver;
@property (nonatomic, strong) id mouseSettingsDidChangeObserver;
@property (nonatomic, strong) id hostLatencyUpdatedObserver;

@property (nonatomic) PendingWindowMode pendingWindowMode;

@property (nonatomic) BOOL menuTitlebarAccessoryInstalled;
// One-shot guard: the health tick drives the badge's mount/unmount, and the
// mount path itself updates the badge content. Without this the update
// re-enters its own mount decision.
@property (nonatomic) BOOL updatingControlCenterStatus;

@property (nonatomic, strong) id localKeyDownMonitor;
@property (nonatomic, strong) id localMouseClickMonitor;
@property (nonatomic, strong) id globalMouseMovedMonitor;

@property (nonatomic) BOOL savedPresentationOptionsValid;
@property (nonatomic) NSApplicationPresentationOptions savedPresentationOptions;
@property (nonatomic) BOOL savedStreamWindowChromeValid;
@property (nonatomic, strong) NSToolbar *savedStreamWindowToolbar;
@property (nonatomic) NSWindowTitleVisibility savedStreamWindowTitleVisibility;
@property (nonatomic) BOOL savedStreamWindowTitlebarAppearsTransparent;
@property (nonatomic) BOOL savedStreamWindowMovableByWindowBackground;
@property (nonatomic) BOOL savedStreamWindowFullSizeContentView;

@property (nonatomic) BOOL savedContentAspectRatioValid;
@property (nonatomic) NSSize savedContentAspectRatio;

@property (nonatomic, strong) NSTrackingArea *mouseTrackingArea;
@property (nonatomic) BOOL isMouseInsideView;
@property (nonatomic) BOOL globalInactivePointerInsideStreamView;

@property (nonatomic, strong) id activeSpaceDidChangeObserver;
@property (nonatomic, strong) NSTimer *clipboardMonitorTimer;
@property (nonatomic, strong) Connection *clipboardRuntimeConnection;
@property (nonatomic) NSInteger clipboardLastChangeCount;
@property (nonatomic) NSInteger clipboardLastActivationDiagnosticState;
@property (nonatomic) uint64_t clipboardLastActivationDiagnosticLogMs;
@property (nonatomic, copy) NSString *clipboardLastActivationDiagnosticMessage;
@property (nonatomic) BOOL clipboardSessionBound;
@property (nonatomic) BOOL clipboardAwaitingInitialSnapshot;
@property (nonatomic) uint64_t clipboardInitialSnapshotDeadlineMs;
@property (nonatomic) BOOL clipboardSnapshotRetried;
@property (nonatomic) uint64_t clipboardPendingEchoSuppressionHash;
@property (nonatomic) BOOL clipboardHasPendingEchoSuppressionHash;
@property (nonatomic) uint64_t clipboardLastSentHash;
@property (nonatomic) BOOL clipboardHasLastSentHash;
@property (nonatomic) uint64_t clipboardLastSentMs;
@property (nonatomic) uint64_t clipboardLastDedupeLogMs;
@property (nonatomic) BOOL spaceTransitionInProgress;
@property (nonatomic) BOOL fullscreenTransitionInProgress;
@property (nonatomic) BOOL streamMenuEntrypointsUpdateScheduled;
@property (nonatomic) BOOL pendingCloseWindowAfterFullscreenExit;
@property (nonatomic, strong) id closeWindowOnFullscreenExitObserver;
@property (nonatomic) NSUInteger pendingMouseCaptureRetryToken;
@property (nonatomic) BOOL pendingMouseUncaptureAfterButtonsReleased;
@property (nonatomic) BOOL pendingMouseUncaptureRecheckScheduled;
@property (nonatomic) BOOL pendingHybridRemoteCursorSync;
@property (nonatomic) BOOL hasCoreHIDFreeMouseLastTruthPoint;
@property (nonatomic) NSPoint coreHIDFreeMouseLastTruthPoint;
@property (nonatomic, copy) NSString *pendingMouseUncaptureDiagnosticCode;
@property (nonatomic, copy) NSString *pendingMouseUncaptureDiagnosticReason;
@property (nonatomic) uint64_t lastMouseClickDiagnosticsAtMs;
@property (nonatomic, copy) NSString *lastMouseClickDiagnosticsSummary;
@property (nonatomic, copy) NSString *lastMouseClickPhase;
@property (nonatomic) NSPoint lastMouseClickViewPoint;
@property (nonatomic) BOOL lastMouseClickInsideView;
- (BOOL)useSystemControllerDriver;
- (void)viewDidLoad;
- (void)handleSessionDisconnectRequest:(NSNotification *)note;
- (void)beginStopStreamIfNeededWithReason:(NSString *)reason;
- (void)beginStopStreamIfNeededWithReason:(NSString *)reason completion:(void (^)(void))completion;
- (void)tearDownStreamLifecycleObserversAndTimers;
- (void)broadcastHostOnlineStateForExit;
- (void)viewDidAppear;
- (void)updateWindowSubtitle;
- (void)dealloc;
- (BOOL)isWindowBorderlessMode;
- (StreamViewMac *)streamView;
- (void)prepareForStreaming;
- (void)scheduleInitialRenderedFrameCheckForGeneration:(NSUInteger)generation remainingAttempts:(NSUInteger)remainingAttempts;
- (void)stageStarting:(const char *)stageName;
- (void)stageComplete:(const char *)stageName;
- (void)connectionStarted;
- (void)connectionTerminated:(int)errorCode;
- (void)stageFailed:(const char *)stageName withError:(int)errorCode;
- (void)launchFailed:(NSString *)message;
- (void)rumble:(unsigned short)controllerNumber lowFreqMotor:(unsigned short)lowFreqMotor highFreqMotor:(unsigned short)highFreqMotor;
- (void)setControllerLED:(unsigned short)controllerNumber red:(unsigned char)red green:(unsigned char)green blue:(unsigned char)blue;
- (void)triggersRumble:(unsigned short)controllerNumber leftTriggerMotor:(unsigned short)leftTriggerMotor rightTriggerMotor:(unsigned short)rightTriggerMotor;
- (void)motionEventState:(unsigned short)controllerNumber motionType:(unsigned char)motionType reportRateHz:(unsigned short)reportRateHz;
- (void)connectionStatusUpdate:(int)status;
- (Connection *)currentClipboardConnection;
- (BOOL)isClipboardSyncEnabledForCurrentHost;
- (BOOL)isClipboardSyncOwner;
- (void)claimClipboardSyncOwnershipIfNeeded;
- (void)releaseClipboardSyncOwnershipWithUnbind:(BOOL)shouldUnbind;
- (void)activateClipboardBindingIfPossible;
- (void)startClipboardMonitorIfNeeded;
- (void)stopClipboardMonitor;
- (void)handleClipboardMonitorTick;
- (void)sendCurrentLocalClipboardIfNeeded;

// P2-2 reconnect backoff. The decision lives in MLStreamReconnector; these are
// the stream controller's own entry points, implemented next to the triggers
// that call them, so they belong to the main class rather than a category.
- (BOOL)scheduleBackoffReconnectWithTrigger:(MLReconnectTrigger)trigger reason:(NSString *)reason;
- (uint64_t)streamStartupElapsedMs;
- (void)markHostConfirmedGoneFromDiagnosticsWithReason:(NSString *)reason;

@end

@interface StreamViewController (MouseCaptureInternal)
- (void)prepareCoreHIDFreeMouseStateForFocusRegainWithReason:(NSString *)reason;
- (KeyboardTranslationRule *)keyboardTranslationRuleMatchingEvent:(NSEvent *)event;
- (BOOL)performKeyboardTranslationLocalAction:(NSString *)action;
- (BOOL)handleKeyboardTranslationRuleForEvent:(NSEvent *)event;
// The edge summon band is read and armed in the capture category, and only its dock
// call reaches the menu one, so these belong to the capture interface.
- (NSString *)edgeSensorSummonBlocker;
- (BOOL)handleEdgeSensorSummonForEvent:(NSEvent *)event;
- (BOOL)noteLockedEdgeFlickMotionForEvent:(NSEvent *)event;
- (void)refreshEdgeSensorSummonPreference;
- (void)resetEdgeSensorSummonState;
- (void)resetEdgeSensorPointerState;
- (BOOL)expandEdgeMenuForLocalClickAtCurrentPointer;
// One rectangle describes where the tab is drawn and where a click opens the bar, so
// the two can no longer disagree about the player's own pointer.
- (CGFloat)edgeMenuHandleThickness;
- (NSRect)edgeMenuVisibleHandleRectInBounds:(NSRect)bounds;
- (NSPoint)edgeSensorPointForEvent:(NSEvent *)event;
- (BOOL)edgeSensorPointIsInHoverRegion:(NSPoint)point edge:(MLFreeMouseExitEdge)edge;
// Whether a point is on the tab as it is currently drawn. The band decides when a pointer
// may ask for the tab; this decides whether the tab keeps answering one that already asked,
// so a player who pulls back slightly to click is still pointing at what they were shown.
- (BOOL)edgeSensorPointIsOnVisibleHandle:(NSPoint)point;
- (BOOL)hasPressedMouseButtonsForCaptureTransition;
- (void)captureMousePreservingEdgeSensorPoint:(NSPoint)point;
- (BOOL)edgeMenuOwnsPointer;
- (void)beginEdgeSensorDwellTimerIfNeededForEdge:(MLFreeMouseExitEdge)edge;
- (void)armEdgeMenuHandleIfStillAtEdge:(MLFreeMouseExitEdge)edge;
- (void)summonEdgeMenuDockForEdge:(MLFreeMouseExitEdge)edge reason:(NSString *)reason;
// System hotkey capture: the state machine lives in the capture category because every
// moment that decides it is an input or window moment that category already watches.
- (BOOL)shouldSuppressSystemHotkeys;
- (void)updateSystemHotkeySuppression;
- (void)restoreSystemHotkeySuppressionForReason:(NSString *)reason;
- (void)refreshSystemKeyboardShortcutCapturePreference;
@end
@interface StreamViewController (MenuUI) <MLStreamScopedCallbackOwner>
- (BOOL)edgeMenuButtonExpanded;
- (void)transitionEdgeMenuToPhase:(MLEdgeMenuPhase)phase;
- (BOOL)edgeMenuCanInteract;
- (void)handleEdgeMenuHover;
- (NSRect)edgeSensorActivationRectInBounds:(NSRect)bounds;
- (BOOL)edgeMenuDragging;
- (BOOL)edgeMenuMenuVisible;
- (NSString *)mouseModeDisplayNameForMode:(NSString *)mode;
- (NSString *)mouseModeHintForMode:(NSString *)mode;
- (NSString *)shortcutDisplayStringForAction:(NSString *)action;
- (NSString *)releaseMouseHintText;
- (NSString *)openControlCenterHintText;
- (void)updateControlCenterEntrypointHints;
- (void)scheduleDeferredStreamMenuEntrypointsVisibilityRetries;
- (NSView *)preferredControlCenterSourceView;
- (void)presentControlCenterFromShortcut;
- (BOOL)openEdgeMenuDockForControlCenterShortcut;
- (StreamShortcut *)streamShortcutForAction:(NSString *)action;
- (BOOL)event:(NSEvent *)event matchesShortcut:(StreamShortcut *)shortcut;
- (void)applyShortcut:(StreamShortcut *)shortcut toMenuItem:(NSMenuItem *)item;
- (void)updateConfiguredShortcutMenus;
- (BOOL)windowSupportsTitlebarAccessoryControllers:(NSWindow *)window;
- (BOOL)windowAllowsTitlebarAccessories:(NSWindow *)window;
- (BOOL)isMenuTitlebarAccessoryInstalledInWindow:(NSWindow *)window;
- (void)buildMenuTitlebarAccessoryIfNeeded;
- (void)removeMenuTitlebarAccessoryFromWindowIfNeeded;
- (void)ensureMenuTitlebarAccessoryInstalledIfNeeded;
- (void)handleTitlebarControlCenterPressed:(id)sender;
- (NSString *)fullscreenControlBallDefaultsKey;
- (NSString *)fullscreenControlBallDockSideDefaultsKey;
- (NSString *)fullscreenControlBallVerticalRatioDefaultsKey;
- (MLFreeMouseExitEdge)defaultEdgeMenuDockEdge;
- (BOOL)edgeMenuDockEdgeUsesVerticalAxis;
- (CGFloat)resolvedEdgeMenuCoordinateInRect:(NSRect)rect;
- (NSRect)edgeMenuFrameInRect:(NSRect)rect expanded:(BOOL)expanded;
- (void)resetEdgeMenuPlacementForNewStreamSession;
- (void)hideEdgeMenuForInactiveSpaceIfNeeded;
- (void)attachEdgeMenuPanelToWindowIfNeeded;
- (NSRect)edgeMenuAnchorRectInScreen;
- (NSRect)collapsedFrameForEdgeMenuPanelInScreenRect:(NSRect)screenRect;
- (NSRect)expandedFrameForEdgeMenuPanelInScreenRect:(NSRect)screenRect;
- (NSRect)frameForCurrentEdgeMenuPanelStateInScreenRect:(NSRect)screenRect;
- (BOOL)edgeMenuMatchesExitEdge:(MLFreeMouseExitEdge)exitEdge;
- (NSRect)collapsedFrameForEdgeMenuButtonInBounds:(NSRect)bounds;
- (NSRect)expandedFrameForEdgeMenuButtonInBounds:(NSRect)bounds;
- (NSRect)edgeMenuInteractionRectInBounds:(NSRect)bounds;
- (BOOL)isPointInsideEdgeMenuInteractionRect:(NSPoint)point;
- (void)updateEdgeMenuPointerInsideForPoint:(NSPoint)point;
- (NSRect)frameForEdgeMenuButtonInBounds:(NSRect)bounds;
- (void)cancelEdgeMenuAutoCollapse;
- (BOOL)edgeMenuShouldBeVisible;
- (void)updateEdgeMenuButtonTrackingArea;
- (void)setEdgeMenuButtonExpanded:(BOOL)expanded animated:(BOOL)animated;
- (void)deactivateEdgeMenuTemporaryReleaseAndRecaptureIfNeeded:(BOOL)shouldRecapture;
- (void)scheduleEdgeMenuAutoCollapse;
- (void)activateEdgeMenuDockForExitEdge:(MLFreeMouseExitEdge)exitEdge;
- (BOOL)handleEdgeMenuTemporaryReleaseForEvent:(NSEvent *)event;

- (void)updateEdgeMenuButtonAppearance;
- (void)handleEdgeMenuButtonDragWithState:(NSGestureRecognizerState)state translation:(NSPoint)translation;
- (void)startControlCenterTimerIfNeeded;
- (void)bringStreamControlsToFront;
- (NSString *)formatElapsed:(NSTimeInterval)seconds;
- (NSString *)currentPreferredAddressForStatus;
- (BOOL)isActiveStreamGeneration:(NSUInteger)generation;
- (NSString *)formattedLatencyTextForDisplay:(NSNumber *)latencyNumber;
- (NSString *)currentLatencyLogSummary;
- (NSInteger)currentLatencyMs;
- (NSString *)currentStreamHealthBadgeText;
- (void)updateControlCenterStatus;
- (void)installStreamMenuEntrypoints;
- (void)layoutStreamMenuEntrypointsIfNeeded;
- (void)requestStreamMenuEntrypointsVisibilityUpdate;
- (void)updateStreamMenuEntrypointsVisibility;
- (void)handleStreamMenuButtonPressed:(id)sender event:(NSEvent *)event;
- (void)presentStreamMenuFromView:(NSView *)sourceView;
- (void)presentStreamMenuFromView:(NSView *)sourceView event:(NSEvent *)event;
- (void)rebuildStreamMenu;
- (void)handleToggleFullscreenFromMenu:(id)sender;
- (void)toggleLogOverlayFromMenu:(id)sender;
- (void)copyLogsFromMenu:(id)sender;
- (void)reconnectFromMenu:(id)sender;
- (void)selectConnectionMethodFromMenu:(NSMenuItem *)sender;
- (void)selectFollowHostFromMenu:(id)sender;
- (void)selectCustomResolutionFromMenu:(id)sender;
- (void)selectMatchDisplayFromMenu:(id)sender;
- (void)selectResolutionFromMenu:(NSMenuItem *)sender;
- (void)selectFrameRateFromMenu:(NSMenuItem *)sender;
- (void)selectCustomFpsFromMenu:(id)sender;
- (void)selectBitrateFromMenu:(NSMenuItem *)sender;
- (void)handleVolumeSliderChanged:(NSSlider *)sender;
- (void)updateBitrateSliderPosition:(NSInteger)currentKbps;
- (void)handleBitrateSliderChanged:(NSSlider *)sender;
- (void)handleBitrateInputChanged:(NSTextField *)sender;
- (void)handleBitrateApplyClicked:(NSButton *)sender;
- (void)toggleFullscreenControlBallFromMenu:(NSMenuItem *)sender;
- (void)toggleFullscreenControlBallVisibility;
- (void)toggleMouseMode;
- (void)toggleMouseModeFromMenu:(id)sender;
- (void)selectLockedMouseModeFromMenu:(id)sender;
- (void)selectFreeMouseModeFromMenu:(id)sender;
@end

@interface StreamViewController (MouseCapture) <KeyboardNotifiableDelegate>
// Edge-sensor accessors live on this category because the primary class
// cannot implement them. Moving them here (instead of leaving them on the
// primary interface) stops clang from emitting -Wincomplete-implementation
// and the matching -Wobjc-protocol-method-implementation cross-warning.
- (NSTimeInterval)edgeSensorDwellSeconds;
- (CGFloat)edgeSensorBandWidthPoints;
- (NSTimeInterval)edgeMenuAutoCollapseDelay;
- (CGFloat)edgeMenuHandleIdleThicknessPoints;
- (CGFloat)edgeSensorFlickMinTravelPoints;
- (NSTimeInterval)edgeMenuSummonGraceSeconds;
- (BOOL)reasonAllowsImmediateCaptureInFreeMouseMode:(NSString *)reason;
- (BOOL)remoteDesktopCaptureReasonRequiresPointerInside:(NSString *)reason;
- (uint64_t)freeMouseEdgeUncaptureSuppressionDurationMsForReason:(NSString *)reason;
- (void)scheduleDeferredMouseCaptureRearmWithReason:(NSString *)reason delay:(NSTimeInterval)delay;
- (NSPoint)currentMouseLocationInViewCoordinates;
- (NSPoint)viewPointForMouseEvent:(NSEvent *)event;
- (NSPoint)screenPointForMouseEvent:(NSEvent *)event;
- (BOOL)isCurrentPointerInsideStreamView;
- (void)logMouseClickDiagnosticsForPhase:(NSString *)phase event:(NSEvent *)event;
- (void)logPointerContextForReason:(NSString *)reason;
- (void)logKeyLossDiagnosticsForStage:(NSString *)stage code:(NSString *)code reason:(NSString *)reason;
- (BOOL)shouldSuppressTransientKeyLossUncaptureForCode:(NSString *)code reason:(NSString *)reason;
- (void)scheduleTransientKeyLossRecoveryWithReason:(NSString *)reason;
- (NSPoint)resolvedAbsoluteSyncViewPointForMouseEvent:(NSEvent *)event
                                        clampToBounds:(BOOL)clampToBounds
                                               reason:(NSString *)reason;
- (void)reassertHiddenLocalCursorIfNeededWithReason:(NSString *)reason;
- (void)prepareCoreHIDVirtualCursorForSystemPointerSyncIfNeeded;
- (void)syncRemoteCursorToCurrentPointerClamped;
- (void)syncRemoteCursorToViewPoint:(NSPoint)viewPoint clampToBounds:(BOOL)clampToBounds;
- (void)reconcileHybridFreeMouseAnchorToCurrentPointer;
- (void)syncRemoteCursorToMouseEvent:(NSEvent *)event clampToBounds:(BOOL)clampToBounds;
- (MLFreeMouseExitEdge)freeMouseExitEdgeForEvent:(NSEvent *)event;
- (BOOL)shouldUncaptureFreeMouseForEdgeEvent:(NSEvent *)event;
- (void)beginFreeMouseEdgeReentryForExitEdge:(MLFreeMouseExitEdge)exitEdge;
- (BOOL)shouldRecaptureFreeMouseAfterEdgeUncaptureForEvent:(NSEvent *)event;
- (BOOL)recaptureFreeMouseAfterEdgeUncaptureIfNeededForEvent:(NSEvent *)event;
- (BOOL)attemptPendingMouseExitedRecaptureIfNeededForEvent:(NSEvent *)event;
- (BOOL)captureFreeMouseIfNeededForEvent:(NSEvent *)event;
- (BOOL)hasReadyInputContext;
- (BOOL)canCaptureMouseNow;
- (NSString *)mouseCaptureBlockerReason;
- (void)ensureStreamWindowKeyIfPossible;
- (BOOL)hoverActivatesStreamWindowOnPointerEntry;
- (void)refreshMouseMovedAcceptanceState;
- (void)rearmMouseCaptureIfPossibleWithReason:(NSString *)reason;
- (void)applyMouseModeNamed:(NSString *)newMode showNotification:(BOOL)showNotification;
- (void)applyLiveMouseSettingsRefreshForSetting:(NSString *)setting;
- (void)installLocalKeyMonitorIfNeeded;
- (void)installLocalMouseClickMonitorIfNeeded;
- (void)installGlobalMouseMonitorIfNeeded;
- (void)installMouseTrackingArea;
- (void)mouseEntered:(NSEvent *)event;
- (void)mouseExited:(NSEvent *)event;
- (void)flagsChanged:(NSEvent *)event;
- (void)handleModifierOnlyReleaseShortcut:(NSEvent *)event;
- (NSEventModifierFlags)currentReleaseShortcutModifiers;
- (void)releaseInputToLocalControlWithCode:(NSString *)code reason:(NSString *)reason;
- (void)resumeInputForExplicitStreamClick:(NSEvent *)event;
- (void)keyDown:(NSEvent *)event;
- (void)keyUp:(NSEvent *)event;
- (void)handleMouseMotionEvent:(NSEvent *)event;
- (void)mouseDown:(NSEvent *)event;
- (void)mouseUp:(NSEvent *)event;
- (void)rightMouseDown:(NSEvent *)event;
- (void)rightMouseUp:(NSEvent *)event;
- (void)otherMouseDown:(NSEvent *)event;
- (void)otherMouseUp:(NSEvent *)event;
- (void)mouseMoved:(NSEvent *)event;
- (void)mouseDragged:(NSEvent *)event;
- (void)rightMouseDragged:(NSEvent *)event;
- (void)otherMouseDragged:(NSEvent *)event;
- (void)scrollWheel:(NSEvent *)event;
- (int)getMouseButtonFromEvent:(NSEvent *)event;
- (BOOL)onKeyboardEquivalent:(NSEvent *)event;
- (void)captureMouse;
- (void)uncaptureMouse;
- (void)uncaptureMouseWithCode:(NSString *)code reason:(NSString *)reason;
- (void)requestMouseUncaptureWhenSafeWithReason:(NSString *)reason;
- (void)requestMouseUncaptureWhenSafeWithReason:(NSString *)reason code:(NSString *)code;
- (void)completeDeferredMouseUncaptureIfNeeded;
- (void)logMouseUncaptureStage:(NSString *)stage code:(NSString *)code reason:(NSString *)reason;
@end

@interface StreamViewController (WindowModes) <NSWindowDelegate>
- (void)enterBorderlessPresentationOptionsIfNeeded;
- (void)restorePresentationOptionsIfNeeded;
- (void)prepareStreamWindowChromeForStreamingIfNeeded;
- (void)restoreStreamWindowChromeIfNeeded;
- (NSApplicationPresentationOptions)window:(NSWindow *)window willUseFullScreenPresentationOptions:(NSApplicationPresentationOptions)proposedOptions;
- (IBAction)performClose:(id)sender;
- (IBAction)performCloseStreamWindow:(id)sender;
- (IBAction)performCloseAndQuitApp:(id)sender;
- (IBAction)resizeWindowToActualResulution:(id)sender;
- (void)enableMenuItems:(BOOL)enable;
- (NSString *)displayModeDebugName:(NSInteger)displayMode;
- (void)logCurrentWindowStateWithContext:(NSString *)context;
- (void)applyStartupDisplayMode:(NSInteger)displayMode;
- (void)applyWindowedMode;
- (void)switchToWindowedMode:(id)sender;
- (void)switchToFullscreenMode:(id)sender;
- (void)applyBorderlessMode;
- (void)switchToBorderlessMode:(id)sender;
- (void)windowWillEnterFullScreen:(NSNotification *)notification;
- (void)windowWillExitFullScreen:(NSNotification *)notification;
- (BOOL)isWindowInCurrentSpace;
- (BOOL)isWindowFullscreen;
- (BOOL)isOurWindowTheWindowInNotiifcation:(NSNotification *)note;
- (NSMenuItem *)itemWithMenu:(NSMenu *)menu andAction:(SEL)action;
- (void)disallowDisplaySleep;
- (void)allowDisplaySleep;
- (void)prepareStreamWindowForSafeClose:(NSWindow *)window;
- (void)teardownStreamMenuEntrypointsForClosingWindow:(NSWindow *)window;
- (void)requestSafeCloseOfStreamWindow;
- (void)closeWindowFromMainQueueWithMessage:(NSString *)message;
@end

@interface StreamViewController (Diagnostics) <InputPresenceDelegate>
- (BOOL)hasReceivedAnyVideoFrames;
// The six sidebar hand-feel parameters as the stream itself states them: the shipped
// constant, the published range its own getters clamp to, and the override read from the
// given settings profile. It is a class method because nothing here needs a live session,
// and it lives beside the getters so a diagnostics report cannot quote a number the
// sidebar would never use.
// The overrides dict may be nil, meaning "nothing was written", which is how an unset
// hand-feel parameter reaches a report. It is worded rather than annotated because this
// header carries no nullability annotations at all: one annotation would put every pointer
// in it under the completeness audit and turn the shortcut-action strings above into warnings.
+ (NSArray<DiagnosticsFeatureParam *> *)sidebarFeatureParamsWithOverrides:(NSDictionary<NSString *, NSNumber *> *)overrides;
// The live half of the report's feature block: everything in this build that a player can
// change or measure, read as it is in force right now. It is an instance method because the
// three things it reports -- the profile a host resolves to, the renderer's counters, the
// reconnect attempt counter -- only exist on a controller, and a class method would have to
// guess at all three.
- (DiagnosticsFeatureState *)featureStateSnapshot;
// The controller a report should read live state from, or nil when no stream has ever
// started in this process. Weak by construction, so a window that closed while the player
// was composing a bug report stops being a source instead of reporting a stale stream.
// A nil return is the "no stream has ever started in this process" case, again left
// unannotated for the same reason as the method above.
+ (StreamViewController *)featureStateSourceController;
- (void)startConnectWatchdog;
- (void)scheduleConnectWatchdogCheckForToken:(NSInteger)token delay:(NSTimeInterval)delay;
- (void)showErrorOverlayWithTitle:(NSString *)title message:(NSString *)message canWait:(BOOL)canWait;
- (void)hideConnectionTimeoutOverlay;
- (void)handleTimeoutReconnect:(id)sender;
- (void)handleTimeoutWait:(id)sender;
- (void)handleTimeoutExitStream:(id)sender;
- (void)handleTimeoutResolution:(id)sender;
- (void)handleTimeoutBitrate:(id)sender;
- (void)handleTimeoutDisplayMode:(id)sender;
- (void)handleTimeoutConnection:(id)sender;
- (void)handleConnectionSelection:(NSMenuItem *)item;
- (void)handleTimeoutRecommendedProfile:(id)sender;
- (void)handleRecommendedProfileSelection:(NSMenuItem *)item;
- (BOOL)isAutomaticRecoveryModeEnabled;
- (void)presentManualRiskOverlayForReason:(NSString *)reason;
- (void)handleTimeoutViewLogs:(id)sender;
- (uint64_t)nowMs;
- (void)resetInputDiagnosticsState;
- (void)stopInputDiagnosticsTimer;
- (void)refreshInputDiagnosticsPreference;
- (void)accumulateInputDiagnosticsSnapshot:(HIDInputDiagnosticsSnapshot *)snapshot;
- (void)incrementInputDiagnosticsBucket:(NSMutableDictionary<NSString *, NSNumber *> *)bucket key:(NSString *)key;
- (NSString *)inputDiagnosticsTopReasonsFrom:(NSDictionary<NSString *, NSNumber *> *)bucket limit:(NSUInteger)limit;
- (void)noteInputDiagnosticsCaptureArmed;
- (void)noteInputDiagnosticsCaptureSkipped:(NSString *)reason;
- (void)noteInputDiagnosticsRearmRequested:(NSString *)reason;
- (void)noteInputDiagnosticsRearmSkippedWithBlocker:(NSString *)blocker;
- (void)noteInputDiagnosticsRearmDeferred:(NSString *)reason;
- (void)noteInputDiagnosticsUncapture;
- (void)pollInputDiagnostics:(NSTimer *)timer;
- (void)finalizeInputDiagnosticsWithReason:(NSString *)reason;
- (void)resetStreamHealthDiagnostics;
- (void)stopStreamHealthDiagnostics;
- (void)startStreamHealthDiagnostics;
- (void)attemptAdaptiveMitigationForDropRate:(float)dropRate;
- (void)pollStreamHealthDiagnostics:(NSTimer *)timer;
- (void)logStreamHealthSummaryWithReason:(NSString *)reason;
- (void)requestStreamCloseWithSource:(NSString *)source;
- (NSString *)resolvedDisconnectSourceFromSender:(id)sender;
- (BOOL)isRemoteStreamTargetAddress:(NSString *)targetAddress;
- (void)suppressConnectionWarningsForSeconds:(double)seconds reason:(NSString *)reason;
- (void)markUserInitiatedDisconnectAndSuppressWarningsForSeconds:(double)seconds reason:(NSString *)reason;
- (void)cancelPendingReconnectForUserExitWithReason:(NSString *)reason;
- (void)toggleOverlay;
- (void)toggleLogOverlay;
- (void)resetLogOverlayState;
- (NSString *)errorCodeFromLogLine:(NSString *)line;
- (NSDictionary<NSString *, NSString *> *)compactPresentationForLogLine:(NSString *)rawLine;
- (NSString *)foldedDisplayLineWithBase:(NSString *)base count:(NSUInteger)count;
- (void)appendRenderedLineToOverlayTextView:(NSString *)line;
- (void)replaceLastRenderedLineInOverlayTextView:(NSString *)line;
- (void)rebuildOverlayTextFromDisplayLines;
- (void)trimLogOverlayIfNeeded;
- (void)appendRawLogLineToOverlayState:(NSString *)rawLine;
- (void)appendRawLinesToOverlayState:(NSArray<NSString *> *)rawLines;
- (void)scrollLogOverlayToLatest;
- (void)updateLogOverlayToolbarState;
- (NSArray<NSString *> *)compactLinesFromRawLines:(NSArray<NSString *> *)rawLines;
- (void)handleTimeoutCopyLogs:(id)sender;
- (void)showLogOverlay;
- (void)hideLogOverlay;
- (void)handleLogOverlayClose:(id)sender;
- (void)handleLogOverlayPauseToggle:(id)sender;
- (void)handleLogOverlayAutoScrollToggle:(id)sender;
- (void)handleLogOverlayJumpLatest:(id)sender;
- (void)handleLogOverlayCopyCompact:(id)sender;
- (void)handleLogOverlayClearFromNow:(id)sender;
- (void)appendLogLineToOverlay:(NSString *)line;
- (void)copyAllLogsToPasteboard;
- (void)showReconnectOverlayWithMessage:(NSString *)message;
- (void)hideReconnectOverlay;
- (void)attemptReconnectWithReason:(NSString *)reason;
- (void)setupOverlay;
- (void)updateStats;
- (void)showConnectionWarning;
- (void)viewDidLayout;
- (void)layoutConnectionWarning;
- (void)hideConnectionWarning;
- (void)gamepadPresenceChanged;
- (void)mousePresenceChanged;
- (void)mouseModeToggled:(BOOL)enabled;
- (void)showMouseModeIndicator;
- (void)layoutMouseModeIndicator;
- (void)hideMouseModeIndicator;
- (void)handleMouseModeToggledNotification:(NSNotification *)note;
- (void)handleGamepadQuitNotification:(NSNotification *)note;
- (void)showNotification:(NSString *)message;
- (void)showShortcutOSDForAction:(NSString *)action;
- (void)showNotification:(NSString *)message forSeconds:(NSTimeInterval)seconds;
@end

@interface StreamViewController (InternalTeardown)
- (void)tearDownControllerSupportOnMainThreadIfNeeded;
@end
