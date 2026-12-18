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
    CALayer *_gripLayer;
}

- (instancetype)initWithFrame:(NSRect)frameRect {
    self = [super initWithFrame:frameRect];
    if (self) {
        self.wantsLayer = YES;
        _gripLayer = [CALayer layer];
        _gripLayer.shadowColor = NSColor.blackColor.CGColor;
        _gripLayer.shadowOffset = CGSizeZero;
        [self.layer addSublayer:_gripLayer];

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

    BOOL verticalDock = self.dockEdge == MLFreeMouseExitEdgeLeft || self.dockEdge == MLFreeMouseExitEdgeRight;
    NSRect plateFrame = self.bounds;
    if (self.compactAppearance) {
        CGFloat depth = verticalDock ? NSWidth(self.bounds) : NSHeight(self.bounds);
        CGFloat outerGap = MIN(MLEdgeMenuHandleOuterGap, depth);
        CGFloat thickness = MAX(0.0, depth - outerGap - MLEdgeMenuHandleHitSlop);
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
    }

    CGFloat span = MIN(NSWidth(plateFrame), NSHeight(plateFrame));
    CGFloat diameter = MIN(span, 32.0);
    NSSize gripSize = NSMakeSize(diameter, diameter);
    if (self.compactAppearance && !self.armedAppearance) {
        CGFloat stroke = MIN(span, MAX(2.0, round(3.0 * span / MLEdgeMenuHandleIdleThickness)));
        gripSize.width = MIN(NSWidth(plateFrame), verticalDock ? stroke : 28.0);
        gripSize.height = MIN(NSHeight(plateFrame), verticalDock ? 28.0 : stroke);
    }
    NSRect gripFrame = NSMakeRect(NSMidX(plateFrame) - gripSize.width / 2.0,
                                  NSMidY(plateFrame) - gripSize.height / 2.0,
                                  gripSize.width, gripSize.height);
    gripFrame = [self backingAlignedRect:gripFrame options:NSAlignAllEdgesNearest];
    CGFloat iconSize = MIN(diameter, 16.0);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gripLayer.frame = gripFrame;
    _gripLayer.cornerRadius = MIN(NSWidth(gripFrame), NSHeight(gripFrame)) / 2.0;
    _iconView.frame = NSMakeRect(NSMidX(plateFrame) - iconSize / 2.0, NSMidY(plateFrame) - iconSize / 2.0,
                                 iconSize, iconSize);
    [CATransaction commit];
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
    BOOL armed = self.armedAppearance && self.compactAppearance;
    BOOL idle = self.compactAppearance && !armed;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _gripLayer.backgroundColor = idle ? [NSColor colorWithWhite:1.0 alpha:0.92].CGColor
                                      : [NSColor.windowBackgroundColor colorWithAlphaComponent:0.96].CGColor;
    _gripLayer.borderColor = [NSColor colorWithWhite:0.0 alpha:0.35].CGColor;
    _gripLayer.borderWidth = idle ? 0.5 : 0.0;
    _gripLayer.shadowOpacity = idle ? 0.52f : (self.activeAppearance ? 0.28f : 0.18f);
    _gripLayer.shadowRadius = idle ? 1.5 : 3.0;
    _iconView.hidden = idle;
    _iconView.contentTintColor = armed ? NSColor.controlAccentColor : NSColor.labelColor;
    [CATransaction commit];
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
