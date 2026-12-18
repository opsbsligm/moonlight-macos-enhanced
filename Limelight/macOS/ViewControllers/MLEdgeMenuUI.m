//
//  MLEdgeMenuUI.m
//  Moonlight for macOS
//

#import "StreamViewController_Internal.h"

@implementation MLEdgeMenuHandleView {
    NSImageView *_iconView;
    NSPoint _mouseDownPointOnScreen;
    BOOL _dragStarted;
    BOOL _pressActive;
    NSTrackingArea *_trackingArea;
    CALayer *_plateShadowLayer;
    CALayer *_plateLayer;
    CALayer *_plateInnerLayer;
    CAGradientLayer *_plateGradientLayer;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        self.layer.masksToBounds = NO;
        self.layer.cornerRadius = 28.0;

        _plateShadowLayer = [CALayer layer];
        [self.layer addSublayer:_plateShadowLayer];

        _plateLayer = [CALayer layer];
        [_plateShadowLayer addSublayer:_plateLayer];

        _plateInnerLayer = [CALayer layer];
        [_plateLayer addSublayer:_plateInnerLayer];

        _plateGradientLayer = [CAGradientLayer layer];
        _plateGradientLayer.startPoint = CGPointMake(0.5, 1.0);
        _plateGradientLayer.endPoint = CGPointMake(0.5, 0.0);
        _plateGradientLayer.colors = @[
            (id)[NSColor colorWithWhite:1.0 alpha:0.16].CGColor,
            (id)[NSColor colorWithWhite:1.0 alpha:0.0].CGColor,
        ];
        [_plateLayer addSublayer:_plateGradientLayer];

        _iconView = [[NSImageView alloc] initWithFrame:NSZeroRect];
        _iconView.imageScaling = NSImageScaleProportionallyUpOrDown;
        _iconView.autoresizingMask = NSViewMinXMargin | NSViewMaxXMargin | NSViewMinYMargin | NSViewMaxYMargin;
        [self addSubview:_iconView];

        [self updateVisualStyle];
    }
    return self;
}

// Called automatically when the effective appearance changes (Light/Dark mode switch),
// so the handle colours update without needing KVO or notification observation.
- (void)viewDidChangeEffectiveAppearance {
    [super viewDidChangeEffectiveAppearance];
    [self updateVisualStyle];
    [self setNeedsLayout:YES];
}


- (NSImageView *)iconView {
    return _iconView;
}

- (BOOL)isFlipped {
    return YES;
}

- (BOOL)acceptsFirstMouse:(NSEvent *)event {
    return YES;
}

- (NSView *)hitTest:(NSPoint)point {
    NSPoint localPoint = [self convertPoint:point fromView:self.superview];
    if (self.hidden) return nil;
    if (self.compactAppearance) {
        return NSPointInRect(localPoint, self.bounds) ? self : nil;
    }
    CGFloat radius = MIN(self.bounds.size.width, self.bounds.size.height) * 0.33;
    NSBezierPath *hitPath = [NSBezierPath bezierPathWithRoundedRect:self.bounds xRadius:radius yRadius:radius];
    return [hitPath containsPoint:localPoint] ? self : nil;
}

- (void)setActiveAppearance:(BOOL)activeAppearance {
    if (_activeAppearance == activeAppearance) return;
    _activeAppearance = activeAppearance;
    [self updateVisualStyle];
}

- (void)setCompactAppearance:(BOOL)compactAppearance {
    if (_compactAppearance == compactAppearance) return;
    // A release belongs to the control that received the press.
    _pressActive = NO;
    _dragStarted = NO;
    _compactAppearance = compactAppearance;
    [self setNeedsLayout:YES];
    [self updateVisualStyle];
}

- (void)setArmedAppearance:(BOOL)armedAppearance {
    if (_armedAppearance == armedAppearance) return;
    _armedAppearance = armedAppearance;
    [self setNeedsLayout:YES];
    [self updateVisualStyle];
}

- (void)setDockEdge:(MLFreeMouseExitEdge)dockEdge {
    if (_dockEdge == dockEdge) return;
    _dockEdge = dockEdge;
    [self setNeedsLayout:YES];
    [self updateVisualStyle];
}

- (void)layout {
    [super layout];

    CGFloat cornerRadius = MIN(self.bounds.size.width, self.bounds.size.height) * 0.33;
    self.layer.cornerRadius = cornerRadius;
    CGPathRef shadowPath = CGPathCreateWithRoundedRect(NSRectToCGRect(self.bounds), cornerRadius, cornerRadius, NULL);
    self.layer.shadowPath = shadowPath;
    CGPathRelease(shadowPath);
    CGFloat plateSize = MIN(self.bounds.size.width, self.bounds.size.height) * 0.58;
    NSRect plateFrame = NSMakeRect((NSWidth(self.bounds) - plateSize) / 2.0,
                                   (NSHeight(self.bounds) - plateSize) / 2.0,
                                   plateSize,
                                   plateSize);
    _plateShadowLayer.frame = NSInsetRect(plateFrame, -6.0, -6.0);
    _plateLayer.frame = NSInsetRect(_plateShadowLayer.bounds, 6.0, 6.0);
    _plateLayer.cornerRadius = plateSize * 0.30;
    _plateInnerLayer.frame = CGRectInset(_plateLayer.bounds, 4.0, 4.0);
    _plateInnerLayer.cornerRadius = MAX(8.0, _plateLayer.cornerRadius - 4.0);
    _plateGradientLayer.frame = _plateLayer.bounds;
    _plateGradientLayer.cornerRadius = _plateLayer.cornerRadius;

    CGFloat iconSize = plateSize * 0.42;
    if (!self.compactAppearance) {
        _plateInnerLayer.hidden = NO;
        _iconView.hidden = NO;
        _iconView.frame = NSMakeRect(NSMinX(plateFrame) + (plateSize - iconSize) / 2.0,
                                     NSMinY(plateFrame) + (plateSize - iconSize) / 2.0,
                                     iconSize,
                                     iconSize);
        return;
    }
    BOOL armed = self.armedAppearance;
    BOOL verticalDock = self.dockEdge == MLFreeMouseExitEdgeLeft || self.dockEdge == MLFreeMouseExitEdgeRight;
    CGFloat depth = verticalDock ? NSWidth(self.bounds) : NSHeight(self.bounds);
    CGFloat outerGap = MIN(MLEdgeMenuHandleOuterGap, depth);
    CGFloat thickness = MAX(0.0, depth - outerGap - MLEdgeMenuHandleHitSlop);
    plateFrame = self.bounds;
    switch (self.dockEdge) {
        case MLFreeMouseExitEdgeLeft:
            plateFrame.origin.x += outerGap;
            plateFrame.size.width = thickness;
            break;
        case MLFreeMouseExitEdgeRight:
            plateFrame.origin.x += depth - outerGap - thickness;
            plateFrame.size.width = thickness;
            break;
        case MLFreeMouseExitEdgeTop:
            plateFrame.origin.y += outerGap;
            plateFrame.size.height = thickness;
            break;
        case MLFreeMouseExitEdgeBottom:
            plateFrame.origin.y += depth - outerGap - thickness;
            plateFrame.size.height = thickness;
            break;
        default:
            break;
    }
    _plateShadowLayer.frame = NSInsetRect(plateFrame, -6.0, -6.0);
    _plateLayer.frame = NSInsetRect(_plateShadowLayer.bounds, 6.0, 6.0);
    _plateLayer.cornerRadius = thickness / 2.0;
    _plateInnerLayer.frame = CGRectInset(_plateLayer.bounds, 3.0, 3.0);
    _plateInnerLayer.cornerRadius = MAX(6.0, thickness / 2.0 - 3.0);
    _plateInnerLayer.hidden = !armed;
    _iconView.hidden = !armed;
    _plateGradientLayer.frame = _plateLayer.bounds;
    _plateGradientLayer.cornerRadius = _plateLayer.cornerRadius;
    CGFloat tabIcon = MAX(12.0, thickness - 8.0);
    _iconView.frame = NSMakeRect(NSMinX(plateFrame) + (NSWidth(plateFrame) - tabIcon) / 2.0,
                                 NSMinY(plateFrame) + (NSHeight(plateFrame) - tabIcon) / 2.0,
                                 tabIcon,
                                 tabIcon);
}

- (void)updateTrackingAreas {
    [super updateTrackingAreas];

    if (_trackingArea) {
        [self removeTrackingArea:_trackingArea];
    }

    NSTrackingAreaOptions options = NSTrackingMouseEnteredAndExited | NSTrackingMouseMoved | NSTrackingActiveAlways | NSTrackingInVisibleRect;
    _trackingArea = [[NSTrackingArea alloc] initWithRect:self.bounds options:options owner:self userInfo:nil];
    [self addTrackingArea:_trackingArea];
}

- (void)mouseEntered:(NSEvent *)event {
    [super mouseEntered:event];
    if (self.hoverHandler) {
        self.hoverHandler(event);
    }
}

- (void)mouseExited:(NSEvent *)event {
    [super mouseExited:event];
    if (self.hoverHandler) {
        self.hoverHandler(event);
    }
}

- (void)updateVisualStyle {
    BOOL active = self.activeAppearance;
    // Arming is the tab's own reply to a pointer that stopped at the edge, so it is
    // drawn in the accent colour and nothing else changes: no panel, no pointer.
    BOOL armed = self.armedAppearance && self.compactAppearance;

    BOOL isDark = [[self.effectiveAppearance.name lowercaseString] hasSuffix:@"dark"];

    self.layer.borderWidth = 0.0;
    self.layer.borderColor = NSColor.clearColor.CGColor;
    self.layer.shadowColor = [NSColor colorWithRed:0.0 green:0.0 blue:0.0 alpha:0.44].CGColor;
    self.layer.shadowOpacity = 0.0f;
    self.layer.shadowRadius = 0.0f;
    self.layer.shadowOffset = CGSizeZero;

    // A frosted-glass plate: a translucent body with a soft top sheen, a fine rim,
    // and a diffuse shadow, so the tab reads as a piece of glass over the video
    // instead of a flat sticker. Colours still adapt to Light/Dark so the handle
    // is never invisible on either appearance.
    _plateShadowLayer.shadowColor = [NSColor colorWithWhite:0.0 alpha:isDark ? 0.50 : 0.30].CGColor;
    _plateShadowLayer.shadowOpacity = (active || armed) ? 0.38f : 0.26f;
    _plateShadowLayer.shadowRadius = (active || armed) ? 18.0f : 13.0f;
    _plateShadowLayer.shadowOffset = CGSizeMake(0.0, 2.0);

    // Translucent body: light glass in Light mode, smoked glass in Dark mode.
    _plateLayer.backgroundColor = (isDark
        ? [NSColor colorWithWhite:0.10 alpha:0.62].CGColor
        : [NSColor colorWithWhite:1.0 alpha:0.66].CGColor);
    _plateLayer.borderWidth = armed ? 1.5 : 1.0;
    _plateLayer.borderColor = armed
        ? [NSColor.selectedContentBackgroundColor colorWithAlphaComponent:isDark ? 0.85 : 0.90].CGColor
        : (isDark
            ? [NSColor colorWithWhite:1.0 alpha:0.14].CGColor
            : [NSColor colorWithWhite:1.0 alpha:0.70].CGColor);

    // Top sheen gradient lives in _plateGradientLayer; keep its colours keyed to
    // the appearance so the highlight never reads as a grey band on Dark.
    _plateGradientLayer.colors = @[
        (id)[NSColor colorWithWhite:1.0 alpha:isDark ? 0.10 : 0.22].CGColor,
        (id)[NSColor colorWithWhite:1.0 alpha:0.0].CGColor,
    ];

    // Inner fill is only used when armed (the accent wash); idle shows the body.
    _plateInnerLayer.backgroundColor = (armed
        ? (isDark
            ? [NSColor.selectedContentBackgroundColor colorWithAlphaComponent:0.26].CGColor
            : [NSColor colorWithRed:0.35 green:0.62 blue:0.98 alpha:0.24].CGColor)
        : NSColor.clearColor.CGColor);
    _plateInnerLayer.borderWidth = armed ? 1.0 : 0.0;
    _plateInnerLayer.borderColor = (isDark
        ? [NSColor.selectedContentBackgroundColor colorWithAlphaComponent:0.55].CGColor
        : [NSColor.selectedContentBackgroundColor colorWithAlphaComponent:0.45].CGColor);

    _iconView.contentTintColor = (isDark
        ? [NSColor colorWithWhite:0.97 alpha:0.96]
        : [NSColor colorWithWhite:0.18 alpha:0.96]);
}

- (void)setHidden:(BOOL)hidden {
    if (hidden) {
        _pressActive = NO;
        _dragStarted = NO;
    }
    [super setHidden:hidden];
}

- (NSPoint)screenPointForMouseEvent:(NSEvent *)event {
    NSWindow *window = event.window;
    return window ? [window convertPointToScreen:event.locationInWindow] : event.locationInWindow;
}

- (void)mouseDown:(NSEvent *)event {
    _pressActive = YES;
    _mouseDownPointOnScreen = [self screenPointForMouseEvent:event];
    _dragStarted = NO;
}

- (void)mouseDragged:(NSEvent *)event {
    // Only the expanded dock can move. Let mouseUp decide whether the
    // pointer is still inside a compact tab after a little hand motion.
    if (!_pressActive || self.hidden || self.compactAppearance) return;
    NSPoint screenPoint = [self screenPointForMouseEvent:event];
    NSPoint translation = NSMakePoint(screenPoint.x - _mouseDownPointOnScreen.x,
                                      screenPoint.y - _mouseDownPointOnScreen.y);
    if (!_dragStarted) {
        if (fabs(translation.x) < 2.0 && fabs(translation.y) < 2.0) {
            return;
        }
        _dragStarted = YES;
        if (self.dragHandler) {
            self.dragHandler(NSGestureRecognizerStateBegan, NSZeroPoint);
        }
    }

    if (self.dragHandler) {
        self.dragHandler(NSGestureRecognizerStateChanged, translation);
    }
}

- (void)mouseUp:(NSEvent *)event {
    if (!_pressActive || self.hidden) return;
    _pressActive = NO;
    if (_dragStarted) {
        if (self.dragHandler) {
            NSPoint screenPoint = [self screenPointForMouseEvent:event];
            NSPoint translation = NSMakePoint(screenPoint.x - _mouseDownPointOnScreen.x,
                                              screenPoint.y - _mouseDownPointOnScreen.y);
            self.dragHandler(NSGestureRecognizerStateEnded, translation);
        }
    } else if (self.activationHandler && NSPointInRect([self convertPoint:event.locationInWindow fromView:nil], self.bounds)) {
        self.activationHandler(event);
    }
    _dragStarted = NO;
}

- (void)mouseMoved:(NSEvent *)event {
    [super mouseMoved:event];
    if (self.hoverHandler) {
        self.hoverHandler(event);
    }
}


@end

@implementation MLEdgeMenuPanel

// AppKit clamps borderless panels below the menu bar, which cuts the top-docked
// handle in half. The edge handle owns its own geometry, including the strip
// above the menu bar on a top dock, so opt out of that single clamp.
- (NSRect)constrainFrameRect:(NSRect)frame toScreen:(NSScreen *)screen {
    return frame;
}

- (BOOL)canBecomeKeyWindow {
    return NO;
}

- (BOOL)canBecomeMainWindow {
    return NO;
}

@end
