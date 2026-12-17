//
//  VideoDecoderRenderer.h
//  Moonlight
//
//  Created by Cameron Gutman on 10/18/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import <Foundation/Foundation.h>
#include <stdbool.h>

#import "StreamConfiguration.h"

@import AVFoundation;

typedef struct {
  uint32_t receivedFrames;
  uint32_t decodedFrames;  // Accepted decode submissions, including asynchronous ones.
  uint32_t renderedFrames;
  uint32_t totalFrames;
  uint32_t networkDroppedFrames;
  uint32_t pacerDroppedFrames;
  uint64_t totalReassemblyTime;
  uint64_t totalDecodeTime;
  uint64_t totalPacerTime;
  uint64_t totalRenderTime;
  uint64_t totalHostProcessingLatency;
  uint32_t framesWithHostProcessingLatency;

  float totalFps;
  float receivedFps;
  float decodedFps;
  float renderedFps;

  uint64_t measurementStartTimestamp;
  uint64_t lastUpdatedTimestamp;

  // Bytes of video payload received during this measurement window.
  // Can be used to estimate current bitrate.
  uint64_t receivedBytes;

  // RFC3550-style inter-arrival jitter estimate (ms) derived from frame
  // receiveTimeMs and presentationTimeMs deltas.
  float jitterMs;

  // Rolling 1% low FPS derived from recent rendered frame intervals.
  float renderedFpsOnePercentLow;

  // Interpolated submissions. Actual display is observed by the drawable handler.
  uint32_t interpolatedFrames;

  // interpolatedFrames as a rate over the window that just closed.
  float interpolatedFps;

  // Hardware-scaled submissions can also be interpolated.
  uint32_t scaledFrames;

  // scaledFrames as a rate over the window that just closed.
  float scaledFps;

  // The size the scaler wrote those frames at, from the window that published
  // scaledFps. What the player asked for was a bigger picture, so the size is the
  // part of the answer that a count cannot give: 0 means no scaler ran.
  uint32_t scaledOutputWidth;
  uint32_t scaledOutputHeight;

  // Count closed receive windows even if the main-thread timer misses a tick.
  uint32_t noDecodeWindows;
  uint32_t noSourceSubmitWindows;
  uint64_t stallStartMs;
  bool hasDecoderOutputCount;
  uint32_t decoderOutputFrames;
} VideoStats;

// Ignore duplicates and out-of-order frames. Unsigned forward distance also
// covers a wrap from UINT32_MAX to zero.
static inline uint32_t MLVideoFrameGap(uint32_t *previous, uint32_t number) {
    uint32_t distance = number - *previous;
    if (!distance || distance > INT32_MAX) return 0;
    *previous = number;
    return distance - 1;
}

static inline void MLFinishVideoWindow(VideoStats *window, uint64_t endMs, VideoStats previous) {
    uint64_t startMs = window->measurementStartTimestamp;
    double perSecond = endMs > startMs ? 1000.0 / (double)(endMs - startMs) : 0.0;
    window->lastUpdatedTimestamp = endMs;
    window->totalFps = (float)(window->totalFrames * perSecond);
    window->receivedFps = (float)(window->receivedFrames * perSecond);
    window->decodedFps = (float)(window->decodedFrames * perSecond);
    window->renderedFps = (float)(window->renderedFrames * perSecond);
    window->interpolatedFps = (float)(window->interpolatedFrames * perSecond);
    window->scaledFps = (float)(window->scaledFrames * perSecond);

    bool adjacent = previous.lastUpdatedTimestamp == startMs && previous.measurementStartTimestamp &&
                    startMs > previous.measurementStartTimestamp && startMs - previous.measurementStartTimestamp >= 1000;
    bool complete = startMs != 0 && endMs > startMs && endMs - startMs >= 1000;
    bool hasPayload = complete && (window->receivedFrames > 0 || window->receivedBytes > 0);
    window->noDecodeWindows = hasPayload && !window->decodedFrames
        ? 1 + (adjacent ? previous.noDecodeWindows : 0) : 0;
    window->noSourceSubmitWindows = hasPayload && window->decodedFrames && !window->renderedFrames
        ? 1 + (adjacent ? previous.noSourceSubmitWindows : 0) : 0;
    uint32_t streak = window->noDecodeWindows + window->noSourceSubmitWindows;
    window->stallStartMs = streak > 1 ? previous.stallStartMs : (streak ? startMs : 0);
}

// Only closed receive windows count. Zero with an active streak means unknown:
// a corrupt start must not turn uptime into stall time or imply recovery.
static inline uint64_t MLVideoWindowStallMs(VideoStats window) {
    uint64_t start = window.measurementStartTimestamp;
    uint64_t end = window.lastUpdatedTimestamp;
    uint64_t first = window.stallStartMs;
    if (!first || first > start || end <= start || end - start < 1000) return 0;
    if (window.noDecodeWindows && window.noSourceSubmitWindows) return 0;
    uint64_t count = window.noDecodeWindows ? window.noDecodeWindows : window.noSourceSubmitWindows;
    if (!count || (count == 1 && first != start) || start - first < (count - 1) * 1000) return 0;
    return end - first;
}

static inline bool MLVideoWindowIsFresh(VideoStats window, uint64_t nowMs) {
    uint64_t endMs = window.lastUpdatedTimestamp;
    return window.measurementStartTimestamp != 0 && endMs > window.measurementStartTimestamp &&
           endMs - window.measurementStartTimestamp >= 1000 && nowMs >= endMs && nowMs - endMs <= 1500;
}

// A timer may visit window 1 and then window 3. Report the threshold crossing
// once even if it missed the exact boundary. A recovered streak starts over.
static inline bool MLVideoWindowShouldWarn(VideoStats window, uint64_t lastEndMs,
                                           uint32_t windows, uint32_t seen) {
    if (window.lastUpdatedTimestamp <= lastEndMs || windows < 2) return false;
    if (window.stallStartMs >= lastEndMs) seen = 0;
    return seen < 2 || windows / 4 > seen / 4;
}

@interface VideoDecoderRenderer : NSObject

@property(nonatomic, assign) void *depacketizerContext;

@property(nonatomic, readonly) VideoStats videoStats;
/// Last closed receive window. Per-frame decode and render updates cannot refresh it.
/// The getter takes the renderer's non-recursive stats lock to copy the snapshot.
@property(nonatomic, readonly) VideoStats completedVideoStats;
/// Independent Metal drawable observations; available=NO means no fresh measured FPS.
/// Present wait is client submission-to-display time, not input-to-photon latency.
- (NSDictionary<NSString *, NSNumber *> *)actualPresentationMetrics;
@property(nonatomic, readonly) int videoFormat;

/// Player opt-in for a halved-cadence queue depth. Default OFF keeps the
/// buffered default (drawable=3, inflight=3) so the queue depth the player
/// sees on the settings page is the queue depth the renderer ships. When
/// the owner enables it, the renderer takes one frame off the pending
/// target on a doubled-cadence pairing, with the vsync floor kept.
@property(nonatomic, assign) BOOL shortQueueOnDoubledCadence;

- (id)initWithView:(OSView *)view;

- (void)prewarmPresentationForStreamConfig:(StreamConfiguration *)streamConfig;
/// Returns NO if activation failed or the stream was retired during setup.
- (BOOL)setupWithVideoFormat:(int)videoFormat
                   frameRate:(int)frameRate
               upscalingMode:(int)upscalingMode
                streamConfig:(StreamConfiguration *)streamConfig;
- (void)start;
- (void)stop;

- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts;

- (int)submitDecodeUnit:(void *)du;

@end
