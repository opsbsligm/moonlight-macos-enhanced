// Shipping FI methods + deterministic VT double; native CV and dispatch stay real.
// This is ownership/deadline evidence, not hardware interpolation quality evidence.
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#include <assert.h>
#include <math.h>
#include <stdatomic.h>
#include "EnhancementProcessingPolicy.h"
#include "EnhancedPresentationPolicy.h"
// Never register doubles under the system VideoToolbox runtime class names.
#define VTFrameProcessorFrame MLTestFIFrameProcessorFrame
#define VTLowLatencyFrameInterpolationParameters MLTestFILowLatencyFrameInterpolationParameters
#define VTFrameProcessor MLTestFIFrameProcessor
#define LOG_W 1
#define Log(level, ...) do {} while (0)
static _Atomic uint64_t testClock = 100;
static uint64_t LiGetMillis(void) { return atomic_load(&testClock); }
@@ENUMS@@
static NSString *MLVideoFrameInterpolationEngineName(MLActiveVideoFrameInterpolationEngine e) { return @"test"; }
@interface VTFrameProcessorFrame : NSObject
@property(nonatomic) CVImageBufferRef buffer;
@property(nonatomic) CMTime timestamp;
- (instancetype)initWithBuffer:(CVImageBufferRef)b presentationTimeStamp:(CMTime)t;
@end
@implementation VTFrameProcessorFrame
- (instancetype)initWithBuffer:(CVImageBufferRef)b presentationTimeStamp:(CMTime)t {
    if ((self=[super init])) { _buffer=b;_timestamp=t; } return self;
}
@end
@interface VTLowLatencyFrameInterpolationParameters : NSObject
@property VTFrameProcessorFrame *source, *previous, *destination;
- (instancetype)initWithSourceFrame:(VTFrameProcessorFrame *)s previousFrame:(VTFrameProcessorFrame *)p
               interpolationPhase:(NSArray *)phase destinationFrames:(NSArray *)d;
@end
@implementation VTLowLatencyFrameInterpolationParameters
- (instancetype)initWithSourceFrame:(VTFrameProcessorFrame *)s previousFrame:(VTFrameProcessorFrame *)p
               interpolationPhase:(NSArray *)phase destinationFrames:(NSArray *)d {
    if ((self=[super init])) { _source=s;_previous=p;_destination=d.firstObject; } return self;
}
@end
@interface VTFrameProcessor : NSObject
@property BOOL blockProcessing, fail, ended, endedDuringProcess, ranOnCaller, processing;
@property NSUInteger calls;
@property uint64_t elapsedMs;
@property double midpoint, previousTime, inputTime;
@property dispatch_semaphore_t entered, releaseWork;
- (BOOL)processWithParameters:(VTLowLatencyFrameInterpolationParameters *)p error:(NSError **)error;
- (void)endSession;
@end
@implementation VTFrameProcessor
- (instancetype)init { if ((self=[super init])) { _entered=dispatch_semaphore_create(0);_releaseWork=dispatch_semaphore_create(0); } return self; }
- (BOOL)processWithParameters:(VTLowLatencyFrameInterpolationParameters *)p error:(NSError **)error {
    self.processing=YES;self.calls+=1;self.ranOnCaller=NSThread.isMainThread;
    self.midpoint=CMTimeGetSeconds(p.destination.timestamp);
    self.previousTime=CMTimeGetSeconds(p.previous.timestamp);self.inputTime=CMTimeGetSeconds(p.source.timestamp);
    assert(CVPixelBufferGetWidth(p.source.buffer)==8 && CVPixelBufferGetWidth(p.previous.buffer)==8);
    dispatch_semaphore_signal(self.entered);
    if (self.blockProcessing) assert(dispatch_semaphore_wait(self.releaseWork,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))==0);
    atomic_fetch_add(&testClock,self.elapsedMs);
    self.processing=NO;return !self.fail;
}
- (void)endSession { self.endedDuringProcess=self.processing;self.ended=YES; }
@end
@interface Probe : NSObject {
@public
    struct { uint64_t generation; } _actualPresentationState;
    uint64_t _requestedGeneration;
    dispatch_queue_t _vtInterpolationQueue;
    NSUInteger _interpolationProcessGeneration, _frameInterpolationWarmupGeneration;
    uint32_t _interpolationOverloadStrikes;
    BOOL _interpolationSuspended;
    uint64_t _interpolationSuspendedSinceMs, _interpolationProbeBackoffMs;
    uint64_t _lastInterpolationTimingProbeMs;
    uint64_t _interpolationGateOffSinceMs;
    BOOL _interpolationGateOffFreshProbe;
    uint64_t _interpolationGateOffProbeMs;
    BOOL _interpolationProcessInFlight, _frameInterpolationWarmupInFlight, _frameInterpolationCadenceForced;
    NSInteger _frameInterpolationWarmupWidth, _frameInterpolationWarmupHeight;
    NSInteger _frameInterpolationInputWidth, _frameInterpolationInputHeight;
    OSType _frameInterpolationSourcePixelFormat, _frameInterpolationRefusedSourcePixelFormat;
    id _frameInterpolationProcessor, _frameInterpolationConfiguration;
    CVPixelBufferPoolRef _frameInterpolationOutputPool;
    CVImageBufferRef _currentFrame, _previousInterpolationSourceFrame, _pendingInterpolatedFrame;
    CMTime _currentFramePresentationTimeStamp, _previousInterpolationSourcePresentationTimeStamp;
    CMTime _pendingInterpolatedPresentationTimeStamp;
    uint64_t _currentFrameSequence, _lastPresentedFrameSequence, _interpolationStagingSequence;
    uint64_t _interpolationStagingStartedAtMs, _interpolationStagingBudgetMs, _interpolationCallEmaMs;
    uint64_t _pendingInterpolatedEnqueueTimeMs, _pendingInterpolatedForSourceSequence, _deferredCurrentSourceSequence;
    uint32_t _pendingInterpolatedFrameNumber;
    BOOL _pendingInterpolatedPresented;
    MLActiveVideoFrameInterpolationEngine _activeFrameInterpolationEngine, _lastLoggedFrameInterpolationEngine;
}
@property int frameRate;
@property dispatch_semaphore_t finished;
@property MLVideoFrameInterpolationReport report;
- (BOOL)shouldUseFrameInterpolationForDisplayRefreshRate:(double)r report:(MLVideoFrameInterpolationReport *)report reason:(NSString **)reason;
- (BOOL)prepareFrameInterpolationProcessorForSourceFrame:(CVImageBufferRef)f report:(MLVideoFrameInterpolationReport *)report;
- (void)logActiveFrameInterpolationEngine:(MLActiveVideoFrameInterpolationEngine)e report:(MLVideoFrameInterpolationReport)r reason:(NSString *)reason;
- (void)requestEnhancedDrawForGeneration:(uint64_t)generation;
- (void)teardownFrameInterpolationProcessor;
@end
@implementation Probe
- (BOOL)shouldUseFrameInterpolationForDisplayRefreshRate:(double)r report:(MLVideoFrameInterpolationReport *)report reason:(NSString **)reason { return YES; }
- (BOOL)prepareFrameInterpolationProcessorForSourceFrame:(CVImageBufferRef)f report:(MLVideoFrameInterpolationReport *)report { return _frameInterpolationProcessor != nil && _frameInterpolationOutputPool != NULL; }
- (void)logActiveFrameInterpolationEngine:(MLActiveVideoFrameInterpolationEngine)e report:(MLVideoFrameInterpolationReport)r reason:(NSString *)reason { self.report=r; }
- (void)publishVideoFrameInterpolationRuntimeStatusSummary:(NSString *)s detail:(NSString *)d {}
- (NSString *)runtimeDetailKeyForFrameInterpolationReport:(MLVideoFrameInterpolationReport)r { return @"test"; }
- (void)publishVideoCadenceRuntimeReadoutStopped {}
- (void)requestEnhancedDrawForGeneration:(uint64_t)generation { _requestedGeneration=generation; dispatch_semaphore_signal(self.finished); }
@@METHODS@@
@end
static void waitFor(dispatch_semaphore_t s) { assert(dispatch_semaphore_wait(s,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC))==0); }
static Probe *freshProbe(BOOL blocked) {
    atomic_store(&testClock,100);
    Probe *r=[Probe new];r->_actualPresentationState.generation=11;r.frameRate=90;r.finished=dispatch_semaphore_create(0);
    r->_vtInterpolationQueue=dispatch_queue_create("test.fi",DISPATCH_QUEUE_SERIAL);
    VTFrameProcessor *processor=[VTFrameProcessor new];processor.blockProcessing=blocked;r->_frameInterpolationProcessor=processor;
    NSDictionary *attrs=@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),(id)kCVPixelBufferWidthKey:@8,(id)kCVPixelBufferHeightKey:@8};
    assert(CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&r->_frameInterpolationOutputPool)==kCVReturnSuccess);
    assert(CVPixelBufferPoolCreatePixelBuffer(NULL,r->_frameInterpolationOutputPool,&r->_currentFrame)==kCVReturnSuccess);
    assert(CVPixelBufferPoolCreatePixelBuffer(NULL,r->_frameInterpolationOutputPool,&r->_previousInterpolationSourceFrame)==kCVReturnSuccess);
    r->_currentFramePresentationTimeStamp=CMTimeMake(100,100);r->_previousInterpolationSourcePresentationTimeStamp=CMTimeMake(99,100);
    r->_currentFrameSequence=7;r->_lastPresentedFrameSequence=6;r->_interpolationStagingSequence=7;
    r->_interpolationStagingStartedAtMs=100;r->_interpolationStagingBudgetMs=5;return r;
}
static BOOL stageMeasurement(Probe *r, BOOL measureOnly) {
    return [r stageInterpolatedFrameFromPreviousSource:r->_previousInterpolationSourceFrame
                                              toSource:r->_currentFrame
                                         frameSequence:7 enqueueTimeMs:90 frameNumber:42
                                    displayRefreshRate:180 measureOnly:measureOnly];
}
static BOOL stage(Probe *r) { return stageMeasurement(r, NO); }
static void dispose(Probe *r) { [r teardownFrameInterpolationProcessor];dispatch_sync(r->_vtInterpolationQueue,^{});if(r->_currentFrame){CVBufferRelease(r->_currentFrame);r->_currentFrame=NULL;} }
int main(void) { @autoreleasepool {
    assert([NSStringFromClass([VTFrameProcessorFrame class]) isEqualToString:@"MLTestFIFrameProcessorFrame"]);
    assert([NSStringFromClass([VTLowLatencyFrameInterpolationParameters class]) isEqualToString:@"MLTestFILowLatencyFrameInterpolationParameters"]);
    assert([NSStringFromClass([VTFrameProcessor class]) isEqualToString:@"MLTestFIFrameProcessor"]);

    // Successful path carries the exact immutable midpoint; repeats cannot queue more work.
    Probe *r=freshProbe(NO);VTFrameProcessor *p=r->_frameInterpolationProcessor;
    assert(stage(r));waitFor(r.finished);assert(r->_pendingInterpolatedFrame && r->_pendingInterpolatedForSourceSequence==7);
    assert(!p.ranOnCaller && fabs(p.midpoint-0.995)<0.000001 && fabs(p.previousTime-0.99)<0.000001);
    assert(r->_interpolationStagingSequence==0 && r->_pendingInterpolatedFrameNumber==42);dispose(r);
    // A timing probe must update a stale estimate even after the source displayed.
    // It also must not publish a midpoint when the source has yet to display.
    for (int submitted = 0; submitted <= 1; ++submitted) {
        r = freshProbe(NO);
        p = r->_frameInterpolationProcessor;
        p.elapsedMs = 2;
        r->_interpolationGateOffSinceMs = 0;
        r->_interpolationStagingSequence = 0;
        r->_lastPresentedFrameSequence = submitted ? 7 : 6;
        r->_interpolationCallEmaMs = 12;
        assert(MLPresentationNeedsDraw(7, 0, r->_lastPresentedFrameSequence, 0, false) == !submitted);
        assert(stageMeasurement(r, YES));
        waitFor(r.finished);
        // The probe charges the running estimate as well as reporting it: the re-arm
        // window is anchored to the probe's verdict, and a verdict the estimate never
        // absorbed cannot lower itself back down after a cold-start pin.
        assert(p.calls == 1 && r->_interpolationCallEmaMs == (12 * 3 + 2) / 4);
        assert(MLInterpolationCanFinishBeforeNextSource(1000.0 / 90.0, r->_interpolationCallEmaMs, true));
        assert(!r->_pendingInterpolatedFrame && !r->_interpolationStagingSequence);
        dispose(r);
    }
    // Timeout releases source without releasing the task's ownership slot.
    r=freshProbe(YES);p=r->_frameInterpolationProcessor;assert(stage(r));waitFor(p.entered);
    assert(!stage(r));atomic_store(&testClock,106);[r expireInterpolationStagingIfNeeded];
    assert(r->_interpolationStagingSequence==0 && r->_interpolationProcessInFlight);
    assert(MLPresentationNeedsDraw(7,0,6,0,false));dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);
    assert(!r->_pendingInterpolatedFrame && !r->_interpolationProcessInFlight && p.calls==1);dispose(r);
    // Stop retires behind processing; same sequence on a new generation cannot publish.
    r=freshProbe(YES);p=r->_frameInterpolationProcessor;assert(stage(r));waitFor(p.entered);
    [r teardownFrameInterpolationProcessor];assert(r->_interpolationProcessInFlight && !p.ended);
    @synchronized(r) {
        r->_actualPresentationState.generation++;
        r->_currentFrameSequence=7;
        r->_interpolationStagingSequence=7;
    }
    dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);
    assert(r->_requestedGeneration==11 && r->_interpolationStagingSequence==7);
    dispatch_sync(r->_vtInterpolationQueue,^{});assert(p.ended && !p.endedDuringProcess && !r->_pendingInterpolatedFrame);dispose(r);
    // New decode replaces source while old task runs; stale result never attaches to it.
    r=freshProbe(YES);p=r->_frameInterpolationProcessor;assert(stage(r));waitFor(p.entered);
    @synchronized(r){r->_currentFrameSequence=8;r->_interpolationStagingSequence=8;}
    dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);assert(!r->_pendingInterpolatedFrame && r->_interpolationStagingSequence==8);dispose(r);
    // A queued task invalidated before execution never asks VT.
    r=freshProbe(NO);p=r->_frameInterpolationProcessor;dispatch_semaphore_t gate=dispatch_semaphore_create(0);
    dispatch_async(r->_vtInterpolationQueue,^{waitFor(gate);});assert(stage(r));
    @synchronized(r){r->_currentFrameSequence=8;}
    dispatch_semaphore_signal(gate);waitFor(r.finished);assert(p.calls==0 && !r->_pendingInterpolatedFrame);dispose(r);
    // A source already submitted cannot be overtaken by its midpoint.
    r=freshProbe(YES);p=r->_frameInterpolationProcessor;assert(stage(r));waitFor(p.entered);
    @synchronized(r){r->_lastPresentedFrameSequence=7;}
    dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);assert(!r->_pendingInterpolatedFrame);dispose(r);
    // Backend failure unblocks presentation and reports runtime failure, not active.
    r=freshProbe(NO);p=r->_frameInterpolationProcessor;p.fail=YES;assert(stage(r));waitFor(r.finished);
    assert(!r->_pendingInterpolatedFrame && r->_interpolationStagingSequence==0 && r.report==MLVideoFrameInterpolationReportPausedForProcessing);
    assert(r->_interpolationSuspended && r->_frameInterpolationProcessor==p && !p.ended);
    for(int i=0;i<20;i++) {assert(!stage(r));assert(p.calls==1);}
    dispose(r);assert(!r->_interpolationSuspended && r->_interpolationOverloadStrikes==0);
    // Preparatory staging also expires, without requiring a task to have been admitted.
    r=freshProbe(NO);atomic_store(&testClock,105);[r expireInterpolationStagingIfNeeded];
    assert(r->_interpolationStagingSequence==0);dispose(r);
    // Severe/gross overruns stop compute; in-budget work resets gross strikes.
    // A single severe spike scores one strike (the measured 104ms call on a
    // healthy engine was GPU preemption, not engine death), so only a severe
    // call after any strike, or two consecutive gross overloads, trips. A
    // late-but-under-twice call publishes nothing and charges nothing (the
    // breaker must not kill an engine for the calendar).
    for(int mode=0;mode<4;mode++) {
        r=freshProbe(NO);p=r->_frameInterpolationProcessor;
        int tasks=mode==0?1:(mode==3?2:3);
        for(int task=0;task<tasks;task++) {
            @synchronized(r) {
                r->_currentFrameSequence=7+task;r->_interpolationStagingSequence=7+task;
                r->_interpolationStagingStartedAtMs=LiGetMillis();
            }
            p.elapsedMs=mode==0?900:((mode==3&&task==1)?900:((mode==2&&task==1)?4:10));
            assert([r stageInterpolatedFrameFromPreviousSource:r->_previousInterpolationSourceFrame toSource:r->_currentFrame frameSequence:7+task enqueueTimeMs:90 frameNumber:42 displayRefreshRate:180 measureOnly:NO]);
            waitFor(r.finished);
        }
        assert(r->_interpolationSuspended==(mode!=0&&mode!=2));
        assert(r->_interpolationOverloadStrikes==((mode==0||mode==2)?1:3));
        if(mode!=0&&mode!=2) {for(int i=0;i<20;i++) {assert(!stage(r));assert(p.calls==(NSUInteger)tasks);}}
        dispose(r);
    }
    // Actual failed work on a stale source must still pause its session. A
    // single severe slow call is a spike (one strike, engine kept); the
    // session that already armed a strike trips on the next severe call.
    {
        r=freshProbe(YES);p=r->_frameInterpolationProcessor;p.fail=YES;p.elapsedMs=0;
        assert(stage(r));waitFor(p.entered);
        @synchronized(r){r->_currentFrameSequence=8;}
        dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);
        assert(r->_interpolationSuspended && r->_interpolationOverloadStrikes==3
            && !r->_pendingInterpolatedFrame && p.calls==1);dispose(r);
    }
    {
        r=freshProbe(NO);p=r->_frameInterpolationProcessor;p.elapsedMs=900;
        assert(stage(r));waitFor(r.finished);
        assert(!r->_interpolationSuspended && r->_interpolationOverloadStrikes==1);
        atomic_store(&testClock,105);
        @synchronized(r){r->_currentFrameSequence=8;r->_interpolationStagingSequence=8;r->_interpolationStagingStartedAtMs=LiGetMillis();}
        p.elapsedMs=900;
        assert([r stageInterpolatedFrameFromPreviousSource:r->_previousInterpolationSourceFrame toSource:r->_currentFrame frameSequence:8 enqueueTimeMs:105 frameNumber:42 displayRefreshRate:180 measureOnly:NO]);
        waitFor(r.finished);
        assert(r->_interpolationSuspended && r->_interpolationOverloadStrikes==3 && !r->_pendingInterpolatedFrame && p.calls==2);
        dispose(r);
    }
    // Retired task's late completion must not charge the replacement: the
    // generation guard keeps the old session's strike out of the new session's
    // breaker, so the replacement's first honest call is judged on its own.
    r=freshProbe(YES);p=r->_frameInterpolationProcessor;p.fail=YES;p.elapsedMs=900;
    assert(stage(r));waitFor(p.entered);[r teardownFrameInterpolationProcessor];
    VTFrameProcessor *q=[VTFrameProcessor new];q.elapsedMs=10;
    {
        NSDictionary *attrs=@{(id)kCVPixelBufferPixelFormatTypeKey:@(kCVPixelFormatType_32BGRA),(id)kCVPixelBufferWidthKey:@8,(id)kCVPixelBufferHeightKey:@8};
        assert(CVPixelBufferPoolCreate(NULL,NULL,(__bridge CFDictionaryRef)attrs,&r->_frameInterpolationOutputPool)==kCVReturnSuccess);
        assert(CVPixelBufferPoolCreatePixelBuffer(NULL,r->_frameInterpolationOutputPool,&r->_previousInterpolationSourceFrame)==kCVReturnSuccess);
    }
    @synchronized(r){r->_frameInterpolationProcessor=q;r->_previousInterpolationSourcePresentationTimeStamp=CMTimeMake(99,100);}
    dispatch_semaphore_signal(p.releaseWork);waitFor(r.finished);
    assert(!r->_interpolationSuspended && r->_interpolationOverloadStrikes==0 && p.calls==1);
    @synchronized(r){r->_currentFrameSequence=8;r->_interpolationStagingSequence=8;r->_interpolationStagingStartedAtMs=LiGetMillis();}
    assert([r stageInterpolatedFrameFromPreviousSource:r->_previousInterpolationSourceFrame toSource:r->_currentFrame frameSequence:8 enqueueTimeMs:LiGetMillis() frameNumber:42 displayRefreshRate:180 measureOnly:NO]);
    waitFor(r.finished);
    assert(r->_interpolationOverloadStrikes==1 && !r->_interpolationSuspended && q.calls==1);
    dispose(r);
    puts("ok: FI failure does not rewarm; overload stops compute; healthy calls reset; stale/retired completions isolated");
    puts("ok: native FI lifecycle 8 scenarios; real CV/dispatch, simulated VT");
} return 0; }
