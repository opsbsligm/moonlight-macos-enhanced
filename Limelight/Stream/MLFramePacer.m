//
//  MLFramePacer.m
//  Moonlight
//
//  Ported from moonlight-qt Pacer (pacer.h/pacer.cpp).
//  Dual-queue frame pacing algorithm with adaptive frame dropping.
//  Licensed under GPL-3.0.
//

#import "MLFramePacer.h"

@interface MLFramePacer ()
{
    // Queues
    NSMutableArray<MLPacedFrame *> *_pacingQueue;
    NSMutableArray<MLPacedFrame *> *_renderQueue;
    
    // Queue depth history for adaptive drop decisions
    NSMutableArray<NSNumber *> *_pacingQueueHistory;
    NSMutableArray<NSNumber *> *_renderQueueHistory;
    NSUInteger _historyWindowCount;
    
    // Sync
    NSLock *_lock;
    NSCondition *_renderQueueNotEmpty;
    NSCondition *_pacingQueueNotEmpty;
    
    // Config
    int _maxVideoFps;
    int _displayFps;
    BOOL _enablePacing;
    BOOL _stopping;
    
    // Stats
    uint32_t _pacerDroppedFrames;
    
    // Deferred free (GPU safety: keep one frame alive until next render)
    MLPacedFrame *_deferredFreeFrame;
    
    __weak id<MLFramePacerDelegate> _delegate;
}
// Transfer any displaced frame to the caller until it has unlocked the queues.
- (MLPacedFrame *)enqueueFrame:(MLPacedFrame *)frame
                       inQueue:(NSMutableArray<MLPacedFrame *> *)queue NS_RETURNS_RETAINED;
@end

@implementation MLFramePacer

// The two diagnostic getters read the live queue count, never a stored value,
// so there is no backing ivar: @synthesize would declare one that -Wall then
// reports as unused. pacerDroppedFrames does store a value its getter reads.
@dynamic pacingQueueDepth;
@dynamic renderQueueDepth;
@synthesize pacerDroppedFrames = _pacerDroppedFrames;

- (instancetype)initWithDelegate:(id<MLFramePacerDelegate>)delegate
{
    self = [super init];
    if (self) {
        _delegate = delegate;
        _pacingQueue = [[NSMutableArray alloc] initWithCapacity:MLPacerMaxQueuedFrames + 1];
        _renderQueue = [[NSMutableArray alloc] initWithCapacity:MLPacerMaxQueuedFrames + 1];
        _pacingQueueHistory = [[NSMutableArray alloc] init];
        _renderQueueHistory = [[NSMutableArray alloc] init];
        _lock = [[NSLock alloc] init];
        _renderQueueNotEmpty = [[NSCondition alloc] init];
        _pacingQueueNotEmpty = [[NSCondition alloc] init];
        _stopping = NO;
        _pacerDroppedFrames = 0;
        _maxVideoFps = 0;
        _displayFps = 0;
        _enablePacing = NO;
        _historyWindowCount = 1;
    }
    return self;
}

- (BOOL)initializeWithMaxVideoFps:(int)maxVideoFps
                       displayFps:(int)displayFps
                     enablePacing:(BOOL)enablePacing
{
    [_lock lock];
    _maxVideoFps = maxVideoFps;
    _displayFps = displayFps;
    _enablePacing = enablePacing;
    
    // History window = 500ms
    _historyWindowCount = (NSUInteger)MAX(displayFps / 2, 1);
    [_lock unlock];
    
    if (enablePacing) {
        NSLog(@"[pacer] Frame pacing: target %d Hz with %d FPS stream", displayFps, maxVideoFps);
    } else {
        NSLog(@"[pacer] Frame pacing disabled: target %d Hz with %d FPS stream", displayFps, maxVideoFps);
    }
    
    return YES;
}

- (void)submitPixelBuffer:(CVPixelBufferRef)pixelBuffer
             enqueueTimeUs:(uint64_t)enqueueTimeUs
             receiveTimeMs:(uint64_t)receiveTimeMs
        presentationTimeMs:(unsigned int)presentationTimeMs
              frameNumber:(uint32_t)frameNumber
            isInterpolated:(BOOL)isInterpolated
{
    MLPacedFrame *frame = [[MLPacedFrame alloc] init];
    frame.pixelBuffer = CVPixelBufferRetain(pixelBuffer);
    frame.enqueueTimeUs = enqueueTimeUs;
    frame.receiveTimeMs = receiveTimeMs;
    frame.presentationTimeMs = presentationTimeMs;
    frame.frameNumber = frameNumber;
    frame.isInterpolated = isInterpolated;
    
    [_lock lock];
    if (_stopping) {
        [_lock unlock];
        return;
    }
    BOOL pacing = _enablePacing;
    __attribute__((objc_precise_lifetime)) MLPacedFrame *dropped =
        [self enqueueFrame:frame inQueue:pacing ? _pacingQueue : _renderQueue];
    [_lock unlock];
    if (dropped) [_delegate pacerDidDropFrame];
    NSCondition *condition = pacing ? _pacingQueueNotEmpty : _renderQueueNotEmpty;
    [condition signal];
}

// Caller holds _lock. MLPacedFrame owns the single retain from submitPixelBuffer.
- (MLPacedFrame *)enqueueFrame:(MLPacedFrame *)frame inQueue:(NSMutableArray<MLPacedFrame *> *)queue
{
    MLPacedFrame *dropped = nil;
    if (queue.count >= MLPacerMaxQueuedFrames) {
        dropped = queue.firstObject;
        [queue removeObjectAtIndex:0];
        _pacerDroppedFrames++;
    }
    [queue addObject:frame];
    return dropped;
}

- (void)signalVsync
{
    [_lock lock];
    if (_stopping || !_enablePacing || !_maxVideoFps || !_pacingQueue.count) {
        [_lock unlock];
        return;
    }

    // Promote only the newest frame on this refresh.
    // The last CVPixelBufferRelease can invoke an arbitrary client callback.
    __attribute__((objc_precise_lifetime)) NSArray<MLPacedFrame *> *batch = [_pacingQueue copy];
    NSUInteger drops = batch.count - 1;
    _pacerDroppedFrames += (uint32_t)drops;
    [_pacingQueue removeAllObjects];
    __attribute__((objc_precise_lifetime)) MLPacedFrame *evicted =
        [self enqueueFrame:batch.lastObject inQueue:_renderQueue];
    if (evicted) drops++;
    [_lock unlock];
    for (NSUInteger i = 0; i < drops; i++) [_delegate pacerDidDropFrame];
    [_renderQueueNotEmpty signal];
}

- (void)renderOnMainThread
{
    MLPacedFrame *frame = nil;
    
    [_lock lock];
    if (!_stopping && _renderQueue.count > 0) {
        frame = _renderQueue.firstObject;
        [_renderQueue removeObjectAtIndex:0];
    }
    [_lock unlock];
    
    if (frame) {
        [self renderPacedFrame:frame];
    }
}

- (void)renderPacedFrame:(MLPacedFrame *)frame
{
    // A stop between dequeue and admission cancels the callback. Once admitted,
    // the callback may itself call stop and must never run under the queue lock.
    [_lock lock];
    id<MLFramePacerDelegate> delegate = _stopping ? nil : _delegate;
    [_lock unlock];
    if (!delegate) return;
    [delegate pacerRenderFrame:frame.pixelBuffer
                 enqueueTimeUs:frame.enqueueTimeUs
                  interpolated:frame.isInterpolated];

    [_lock lock];
    if (_stopping) {
        [_lock unlock];
        return;
    }
    __attribute__((objc_precise_lifetime, unused)) MLPacedFrame *previous = _deferredFreeFrame;
    _deferredFreeFrame = frame;
    NSUInteger frameDropTarget;
    // Keep render queue minimal: 0 frames normally, 1 for high-fps streams
    // to avoid pipeline stalls without adding noticeable latency.
    frameDropTarget = 0;
    if (_maxVideoFps > 60 && _displayFps > 0) {
        frameDropTarget = 1;
    }
    while (_renderQueueHistory.count >= _historyWindowCount) {
        [_renderQueueHistory removeObjectAtIndex:0];
    }
    [_renderQueueHistory addObject:@(_renderQueue.count)];
    
    __attribute__((objc_precise_lifetime)) NSArray *batch =
        _renderQueue.count > frameDropTarget ? [_renderQueue copy] : nil;
    NSUInteger drops = batch ? batch.count - frameDropTarget : 0;
    if (drops) [_renderQueue removeObjectsInRange:NSMakeRange(0, drops)];
    _pacerDroppedFrames += (uint32_t)drops;
    [_lock unlock];
    for (NSUInteger i = 0; i < drops; i++) [_delegate pacerDidDropFrame];
}

- (void)stop
{
    [_lock lock];
    _stopping = YES;
    __attribute__((objc_precise_lifetime, unused)) NSArray *pacing = _pacingQueue;
    __attribute__((objc_precise_lifetime, unused)) NSArray *render = _renderQueue;
    __attribute__((objc_precise_lifetime, unused)) MLPacedFrame *previous = _deferredFreeFrame;
    _pacingQueue = nil;
    _renderQueue = nil;
    _deferredFreeFrame = nil;
    [_lock unlock];

    [_renderQueueNotEmpty broadcast];
    [_pacingQueueNotEmpty broadcast];
}

- (NSInteger)pacingQueueDepth
{
    [_lock lock];
    NSInteger depth = _pacingQueue.count;
    [_lock unlock];
    return depth;
}

- (NSInteger)renderQueueDepth
{
    [_lock lock];
    NSInteger depth = _renderQueue.count;
    [_lock unlock];
    return depth;
}

- (uint32_t)pacerDroppedFrames
{
    [_lock lock];
    uint32_t count = _pacerDroppedFrames;
    [_lock unlock];
    return count;
}

- (void)dealloc
{
    [self stop];
}

@end

@implementation MLPacedFrame

- (void)dealloc
{
    if (_pixelBuffer) {
        CVPixelBufferRelease(_pixelBuffer);
        _pixelBuffer = NULL;
    }
}

@end
