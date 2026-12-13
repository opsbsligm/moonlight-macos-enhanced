// Compile with the shipping pacer under ARC. The test keeps one reference
// until each handoff is checked, so a second release is observable safely.
#import "MLFramePacer.h"
#include <assert.h>

static unsigned released[32];
static CVPixelBufferRef owned[32];
static __weak MLFramePacer *observedPacer;
static unsigned reentries;

static void onRelease(void *context, const void *bytes) {
    ++*(unsigned *)context;
    MLFramePacer *p = observedPacer;
    if (p) {
        // These getters take the same non-recursive lock as every queue mutation.
        assert(p.renderQueueDepth <= MLPacerMaxQueuedFrames);
        assert(p.pacingQueueDepth <= MLPacerMaxQueuedFrames);
        ++reentries;
    }
    free((void *)bytes);
}

static void submit(MLFramePacer *p, unsigned n) {
    assert(n < 32 && !owned[n]);
    void *data = calloc(4, 64);
    assert(data);
    assert(CVPixelBufferCreateWithBytes(NULL, 4, 4, kCVPixelFormatType_32BGRA,
        data, 64, onRelease, &released[n], NULL, &owned[n]) == kCVReturnSuccess);
    [p submitPixelBuffer:owned[n] enqueueTimeUs:n receiveTimeMs:n
        presentationTimeMs:n frameNumber:n isInterpolated:(n % 2)];
}

static void relinquish(unsigned n, BOOL stillQueued) {
    if (released[n]) exit(41); // the queue consumed the caller's reference
    CVPixelBufferRelease(owned[n]);
    owned[n] = NULL;
    assert(released[n] == (stillQueued ? 0u : 1u));
}

@interface Sink : NSObject <MLFramePacerDelegate>
@property(nonatomic, weak) MLFramePacer *pacer;
@property(nonatomic) unsigned drops, last;
@property(nonatomic) BOOL stopDuringRender;
@end
@implementation Sink
- (void)pacerRenderFrame:(CVPixelBufferRef)image enqueueTimeUs:(uint64_t)n interpolated:(BOOL)middle {
    assert(!released[n] && CVPixelBufferGetWidth(image) == 4 && middle == (n % 2));
    self.last = (unsigned)n;
    if (self.stopDuringRender) [self.pacer stop];
}
- (void)pacerDidDropFrame {
    self.drops++;
    assert(self.pacer.pacerDroppedFrames >= self.drops); // callbacks may re-enter
}
- (void)pacerCleanupRenderContext {}
@end

@interface MLFramePacer (Testing)
- (void)renderPacedFrame:(MLPacedFrame *)frame;
@end
@interface StoppingPacer : MLFramePacer
@end
@implementation StoppingPacer
- (void)renderPacedFrame:(MLPacedFrame *)frame {
    [self stop]; // dequeue has finished, delegate admission has not
    [super renderPacedFrame:frame];
}
@end

static void queueOwned(MLFramePacer *p, unsigned n) {
    @autoreleasepool {
        submit(p, n);
        relinquish(n, YES);
    }
}

int main(void) {
    @autoreleasepool {
        Sink *sink = [Sink new];
        MLFramePacer *p = [[MLFramePacer alloc] initWithDelegate:sink];
        sink.pacer = p;
        for (unsigned n = 1; n <= 4; ++n) submit(p, n);
        assert(p.renderQueueDepth == 3 && p.pacingQueueDepth == 0 && sink.drops == 1);
        relinquish(1, NO);
        [p renderOnMainThread];
        assert(sink.last == 2 && sink.drops == 3 && p.renderQueueDepth == 0);
        relinquish(2, YES);
        relinquish(3, NO);
        relinquish(4, NO);
        submit(p, 5);
        [p renderOnMainThread];
        assert(released[2] == 1 && sink.last == 5);
        [p stop];
        [p stop];
        relinquish(5, NO);
        submit(p, 6);
        relinquish(6, NO);
        assert(!p.renderQueueDepth);

        sink.drops = 0;
        p = [[MLFramePacer alloc] initWithDelegate:sink];
        sink.pacer = p;
        assert([p initializeWithMaxVideoFps:90 displayFps:120 enablePacing:YES]);
        for (unsigned n = 7; n <= 10; ++n) submit(p, n);
        assert(p.pacingQueueDepth == 3 && sink.drops == 1);
        [p signalVsync];
        assert(!p.pacingQueueDepth && p.renderQueueDepth == 1 && sink.drops == 3);
        for (unsigned n = 7; n <= 9; ++n) relinquish(n, NO);
        for (unsigned n = 11; n <= 13; ++n) { submit(p, n); [p signalVsync]; }
        relinquish(10, NO);
        [p renderOnMainThread];
        assert(sink.last == 11 && p.renderQueueDepth == 1 && sink.drops == 5);
        relinquish(11, YES);
        relinquish(12, NO);
        submit(p, 14);
        [p signalVsync];
        submit(p, 15);
        sink.stopDuringRender = YES;
        [p renderOnMainThread];
        assert(sink.last == 13 && !p.renderQueueDepth && !p.pacingQueueDepth);
        assert(released[11] == 1);
        for (unsigned n = 13; n <= 15; ++n) relinquish(n, NO);
        p = [[MLFramePacer alloc] initWithDelegate:sink];
        submit(p, 16);
        p = nil;
        relinquish(16, NO);
        // Hand off our reference before dropping, trimming, replacing and stopping.
        sink.stopDuringRender = NO;
        sink.drops = 0;
        p = [[MLFramePacer alloc] initWithDelegate:sink];
        observedPacer = sink.pacer = p;
        @autoreleasepool {
            for (unsigned n = 17; n <= 20; ++n) queueOwned(p, n);
            [p renderOnMainThread];
            assert(sink.last == 18 && sink.drops == 3);
            queueOwned(p, 21);
            [p renderOnMainThread];
            queueOwned(p, 22);
            [p stop];
        }
        assert(reentries == 6);
        sink.drops = 0;
        p = [[MLFramePacer alloc] initWithDelegate:sink];
        observedPacer = sink.pacer = p;
        assert([p initializeWithMaxVideoFps:90 displayFps:120 enablePacing:YES]);
        @autoreleasepool {
            for (unsigned n = 23; n <= 25; ++n) queueOwned(p, n);
            [p signalVsync];
            for (unsigned n = 26; n <= 28; ++n) { queueOwned(p, n); [p signalVsync]; }
            queueOwned(p, 29);
            [p stop];
        }
        assert(reentries == 13 && sink.drops == 3);
        p = [[StoppingPacer alloc] initWithDelegate:sink];
        observedPacer = sink.pacer = p;
        sink.last = 0;
        @autoreleasepool {
            queueOwned(p, 30);
            [p renderOnMainThread];
        }
        assert(!sink.last && reentries == 14);
        for (unsigned n = 1; n <= 30; ++n) assert(released[n] == 1);
    }
    return 0;
}
