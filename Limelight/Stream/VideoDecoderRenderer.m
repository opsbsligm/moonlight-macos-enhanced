//
//  VideoDecoderRenderer.m
//  Moonlight
//
//  Created by Cameron Gutman on 10/18/14.
//  Copyright (c) 2014 Moonlight Stream. All rights reserved.
//

#import "VideoDecoderRenderer.h"
#import "AIEventEmitter.h"
#include "Limelight-internal.h"
#import "RendererLayerContainer.h"
#import <Foundation/Foundation.h>
@class MLFramePacer;
#import "InterpolationCadencePolicy.h"
#import "MLBandwidthTracker.h"
#include "EnhancedPresentationPolicy.h"
#include "ActualPresentationMetrics.h"
#include "EnhancementProcessingPolicy.h"

#include "Limelight.h"
#include <math.h>
#include <pthread.h>
#import <os/lock.h>
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdocumentation"
#include <libavcodec/avcodec.h>
#include <libavcodec/cbs.h>
#include <libavcodec/cbs_av1.h>
#include <libavformat/avio.h>
#include <libavutil/mem.h>
#pragma clang diagnostic pop
#import "Moonlight-Swift.h"

@import VideoToolbox;
@import MetalKit;

// CVDisplayLink and AVSampleBufferDisplayLayer are deprecated in macOS 15.0
// but remain the proven APIs for low-latency game streaming. The new
// NSView.displayLink and sampleBufferRenderer APIs are not yet validated for
// sub-frame-latency rendering. Suppress deprecation at file scope; tracked
// for migration in a future release once the new APIs are benchmarked.
#pragma clang diagnostic ignored "-Wdeprecated-declarations"

#if __has_include(<MetalFX/MetalFX.h>)
#import <MetalFX/MetalFX.h>
#define ML_HAS_METALFX 1
#else
#define ML_HAS_METALFX 0
@protocol MTLFXSpatialScaler;
@end
#endif

// Sample only abnormal, closed windows, never individual frames or UI timer
// ticks. No device identifiers, input values, host data or frame content.
static void MLEmitClosedVideoStall(VideoStats window) {
    if (!window.noDecodeWindows && !window.noSourceSubmitWindows) return;
    if (!MLVideoWindowIsFresh(window, window.lastUpdatedTimestamp)) return;
    NSMutableDictionary *data = [@{
        @"window_ms": @(window.lastUpdatedTimestamp - window.measurementStartTimestamp),
        @"no_decode": @(window.noDecodeWindows),
        @"no_source_submit": @(window.noSourceSubmitWindows),
        @"received": @(window.receivedFrames),
        @"decode_accepted": @(window.decodedFrames),
        @"source_submitted": @(window.renderedFrames),
        @"interpolated": @(window.interpolatedFrames)
    } mutableCopy];
    if (window.hasDecoderOutputCount) data[@"vt_outputs"] = @(window.decoderOutputFrames);
    uint64_t duration = MLVideoWindowStallMs(window);
    if (duration) data[@"stall_ms"] = @(duration);
    [AIEventEmitter emit:@"video_stall_window" data:data];
}

// What a frame that has just been drawn is worth to the numbers on screen.
//
// Both kinds of frame leave through the same drawable: an interpolated frame is
// drawn by the same pass that would have drawn its source frame, so one present
// has to pick a counter, and that pick decides whether interpolation can be
// measured at all.
//
// Charging an interpolated frame to the rendered counter would fold it into every
// figure that describes the road a source frame travelled. The queue time comes
// from that frame's own enqueue stamp, so a frame that never crossed the network
// would be timed from the arrival of its neighbour; the intervals behind the 1%
// low would gain an ~8ms cadence nobody streamed; and rendered fps would report
// twice the frames the host ever sent. So an interpolated frame never counts as a
// rendered one.
//
// Counting nothing instead is the failure a player actually sees: a 120 FPS
// picture still reports 60 Rd, which looks exactly like interpolation that never
// produced a frame. Hence a counter of its own, incremented by the same present
// that put those pixels on the panel.
typedef NS_OPTIONS(NSUInteger, MLPresentedFrameAccounting) {
    MLPresentedFrameAccountingNone = 0,
    MLPresentedFrameAccountingRendered = 1 << 0,
    MLPresentedFrameAccountingInterpolated = 1 << 1,
};

// Why preparing the interpolator for one more source frame should do the work it does.
//
// A low-latency interpolation configuration accepts one source pixel format, and on
// Apple silicon that format is 420v -- measured, not assumed. The decoder is asked for
// something else whenever the stream is 10-bit or 4:4:4, both of which are ordinary
// settings, so the mismatch arrives on every decoded frame rather than never.
//
// Asking anyway is expensive in a way that no log made visible. With a session already
// running, the old shape of this decision fell through to a warmup request, and the
// warmup answered "the session for this size already exists" and did nothing. The
// caller read that as a runtime failure and tore the session down. The next frame built
// another configuration, queried the hardware for its slots, allocated another frame
// processor and started another session, and was refused again at the same line. That is
// one hardware session destroyed and rebuilt per frame -- 60 times a second at 60 FPS --
// plus a warning per frame, plus a settings status that alternated between two sentences
// and so never de-duplicated.
//
// So the refusal is remembered as a fact about the stream, and the session that is
// already there is left alone: a format the interpolator will never accept is not a
// reason to throw away hardware work, and the same stream can switch back.
typedef NS_ENUM(NSInteger, MLFrameInterpolationPrepareAction) {
    MLFrameInterpolationPrepareActionReuse = 0,
    MLFrameInterpolationPrepareActionBuildOutputPool,
    MLFrameInterpolationPrepareActionRequestWarmup,
    MLFrameInterpolationPrepareActionSourceFormatUnsupported,
};

static inline MLFrameInterpolationPrepareAction MLFrameInterpolationPrepareActionForSource(
    BOOL processorExists,
    BOOL sizeMatches,
    OSType rememberedSourceFormat,
    OSType refusedSourceFormat,
    OSType incomingSourceFormat)
{
    // The refusal is per format, not per frame: 4:4:4 and 10-bit arrive together with
    // every other property of the stream, and a size change does not make a rejected
    // format acceptable, because the accepted list belongs to the format family.
    if (refusedSourceFormat != 0 && incomingSourceFormat == refusedSourceFormat) {
        return MLFrameInterpolationPrepareActionSourceFormatUnsupported;
    }
    if (processorExists && sizeMatches) {
        if (incomingSourceFormat == rememberedSourceFormat) {
            return MLFrameInterpolationPrepareActionReuse;
        }
        if (rememberedSourceFormat == 0) {
            // A session exists but no pool has been agreed for any format yet.
            return MLFrameInterpolationPrepareActionBuildOutputPool;
        }
        // A different format needs a configuration built for it, which is a new session.
        return MLFrameInterpolationPrepareActionRequestWarmup;
    }
    return MLFrameInterpolationPrepareActionRequestWarmup;
}

static inline MLPresentedFrameAccounting MLAccountingForPresentedFrame(
    BOOL interpolatedFrameWasDrawn,
    BOOL sourceFramePresentedForFirstTime)
{
    // One pass draws one buffer, so the two never both apply. The interpolated
    // case is asked first: a present cannot be counted as its own source frame
    // just because that source frame had not been presented yet.
    if (interpolatedFrameWasDrawn) {
        return MLPresentedFrameAccountingInterpolated;
    }
    if (sourceFramePresentedForFirstTime) {
        return MLPresentedFrameAccountingRendered;
    }
    return MLPresentedFrameAccountingNone;
}

// Which scaler, if any, put its pixels into the frame that is about to be shown.
//
// Two scalers can enlarge a stream in this renderer, and neither of them is the
// blit that draws the result: MetalFX runs inside the render pass, and VideoToolbox
// super resolution hands back an already-enlarged buffer before the pass starts.
// Both leave through the same drawable, so the question "did a hardware scaler make
// the picture I am looking at" cannot be answered by the engine name alone.
typedef NS_ENUM(NSInteger, MLScalerKind) {
    MLScalerKindNone = 0,
    MLScalerKindMetalFX,
    MLScalerKindVideoToolbox,
};

typedef struct {
    BOOL reachedDisplay;
    uint32_t outputWidth;
    uint32_t outputHeight;
} MLScaledFrameEvidence;

// Decide, from what the encode actually did rather than from what was requested,
// whether this present is worth reporting as hardware scaling, and what the scaler
// wrote.
//
// A scaler asked to write no more pixels than it was handed invented nothing, so it
// reports nothing: the figure a player reads has to survive the window where the
// stream already fills the panel, or "0 fps scaled" and "the picture is being scaled
// 1:1" become the same line. Both axes have to grow, because a scaler that widens a
// frame while shortening it is resampling, not inventing pixels.
static inline MLScaledFrameEvidence MLHardwareScaledEvidenceForPresentedFrame(
    MLScalerKind scalerKind,
    uint32_t scalerInputWidth,
    uint32_t scalerInputHeight,
    uint32_t scalerOutputWidth,
    uint32_t scalerOutputHeight)
{
    MLScaledFrameEvidence evidence = { NO, 0, 0 };

    if (scalerKind == MLScalerKindNone) {
        return evidence;
    }
    if (scalerInputWidth == 0 || scalerInputHeight == 0 ||
        scalerOutputWidth == 0 || scalerOutputHeight == 0) {
        return evidence;
    }
    if (scalerOutputWidth <= scalerInputWidth || scalerOutputHeight <= scalerInputHeight) {
        return evidence;
    }

    evidence.reachedDisplay = YES;
    evidence.outputWidth = scalerOutputWidth;
    evidence.outputHeight = scalerOutputHeight;
    return evidence;
}

extern int ff_isom_write_av1c(AVIOContext *pb, const uint8_t *buf, int size,
                              int write_seq_header);

typedef struct MLDecodeFrameContext MLDecodeFrameContext;

@interface VideoDecoderRenderer () <MTKViewDelegate>
@property (nonatomic) int frameRate;
@property (nonatomic, strong) MLBandwidthTracker *bandwidthTracker;
- (void)resetVideoParameterSetState;
- (BOOL)loadSharedMetalPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
                                        error:(NSError **)errorOut;
- (BOOL)currentDisplayHasActiveEDRHeadroom;
- (BOOL)currentDisplaySupportsEDRPresentation;
- (void)prewarmEnhancedDrawableIfNeeded;
- (void)refreshEnhancedHDRPresentationIfNeeded;
- (void)handleDecompressionOutput:(CVImageBufferRef)imageBuffer
            presentationTimeStamp:(CMTime)presentationTimeStamp
                         duration:(CMTime)duration
                     frameContext:(const MLDecodeFrameContext *)frameContext;
- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs;
- (NSUInteger)desiredEnhancedDrawableDepth;
- (void)teardownFrameInterpolationProcessor;
- (BOOL)ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                                         sourcePixelFormat:(OSType)sourcePixelFormat API_AVAILABLE(macos(26.0));
- (void)requestFrameInterpolationWarmupForStreamWidth:(NSInteger)streamWidth
                                         streamHeight:(NSInteger)streamHeight;
- (void)resolveHDRLuminanceFromHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                             hasHostMetadata:(BOOL)hasHostHdrMetadata
                                minLuminance:(float *)minOut
                                maxLuminance:(float *)maxOut
                      maxAverageLuminance:(float *)maxAverageOut;
- (void)copyResolvedHDRStaticMetadataWithHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                                      hasHostMetadata:(BOOL)hasHostHdrMetadata
                                       displayInfoOut:(CFDataRef *)displayInfoOut
                                       contentInfoOut:(CFDataRef *)contentInfoOut
                                         minLuminance:(float *)minOut
                                         maxLuminance:(float *)maxOut
                               maxAverageLuminance:(float *)maxAverageOut;
- (int)submitDecodeUnit:(void *)unit streamGeneration:(uint64_t)streamGeneration;
- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
            enqueueTimeMs:(uint64_t)enqueueTimeMs
         streamGeneration:(uint64_t)streamGeneration;
- (BOOL)isCurrentDecode:(const MLDecodeFrameContext *)context;
@end

typedef struct {
    vector_float4 offset;
    vector_float4 scale;
    matrix_float3x3 matrix;
    vector_float4 hdrMetadata;
    vector_float4 hdrControls;
    vector_float4 hdrLuminance;
} MLYCbCrConversionParameters;

struct MLDecodeFrameContext {
    uint64_t streamGeneration;
    uint64_t decoderGeneration;
    uint64_t presentationGeneration;
    uint64_t enqueueTimeMs;
    uint32_t frameNumber;
    BOOL syncFrame;
};

enum {
    kMLRenderIntervalSampleCapacity = 900,
    kMLEnhancedStartupPacingWindowMs = 350,
    kMLEnhancedStartupPacingPresentThreshold = 8,
};

typedef NS_ENUM(NSInteger, MLRequestedVideoRendererMode) {
    MLRequestedVideoRendererModeAuto = 0,
    MLRequestedVideoRendererModeEnhanced = 1,
    MLRequestedVideoRendererModeNative = 2,
    MLRequestedVideoRendererModeCompatibility = 3,
};

typedef NS_ENUM(NSInteger, MLActiveVideoRendererMode) {
    MLActiveVideoRendererModeUnknown = 0,
    MLActiveVideoRendererModeEnhanced = 1,
    MLActiveVideoRendererModeNative = 2,
    MLActiveVideoRendererModeCompatibility = 3,
};

typedef NS_ENUM(NSInteger, MLRequestedVideoEnhancementMode) {
    MLRequestedVideoEnhancementModeOff = 0,
    MLRequestedVideoEnhancementModeMetalFXQuality = 1,
    MLRequestedVideoEnhancementModeMetalFXPerformance = 2,
    MLRequestedVideoEnhancementModeVTLowLatencySuperResolution = 3,
    MLRequestedVideoEnhancementModeVTQualitySuperResolution = 4,
    MLRequestedVideoEnhancementModeBasicScaling = 5,
    MLRequestedVideoEnhancementModeAuto = 6,
};

typedef NS_ENUM(NSInteger, MLActiveVideoEnhancementEngine) {
    MLActiveVideoEnhancementEngineNone = 0,
    MLActiveVideoEnhancementEngineBasicScaling = 1,
    MLActiveVideoEnhancementEngineMetalFXQuality = 2,
    MLActiveVideoEnhancementEngineMetalFXPerformance = 3,
    MLActiveVideoEnhancementEngineVTLowLatencySuperResolution = 4,
    MLActiveVideoEnhancementEngineVTQualitySuperResolution = 5,
};

// What the enhancement resolver decided, as a state rather than as a sentence. The line the
// settings page shows used to be chosen by searching the reason text for "fell back", "fallback"
// or "temporarily using", with the question "is the engine none" asked before any of that -- so a
// player who had asked for a hardware scaler and gotten none read the same line as a player who
// never enabled the feature, and rewording a reason silently moved a sentence. This is the shape
// the interpolation report already replaced, for the same reason: words drift, codes do not.
//
// Eight, because eight things a player can act on are true here. Two of them exist nowhere in the
// prose that was routed before: the window is not bigger than the stream (nothing to invent, and
// no amount of enabling will change that), and VideoToolbox's scalers are macOS 26 API, which a
// player on an older system will never satisfy however they resize the window.
typedef NS_ENUM(NSInteger, MLVideoEnhancementReport) {
    MLVideoEnhancementReportActive = 0,
    MLVideoEnhancementReportFellBack,
    MLVideoEnhancementReportNeedsNewerSystem,
    MLVideoEnhancementReportNeedsStreamShape,
    MLVideoEnhancementReportWarmup,
    MLVideoEnhancementReportNoUpScaleNeeded,
    MLVideoEnhancementReportDisabledForHdr,
    MLVideoEnhancementReportDisabled,
    MLVideoEnhancementReportProcessingBudget,
    MLVideoEnhancementReportPausedForProcessing,
};

// Busy can retry another source; paused keeps the circuit breaker until reconfiguration.
static inline MLVideoEnhancementReport MLVideoEnhancementProcessingReport(BOOL suspended) {
    return suspended ? MLVideoEnhancementReportPausedForProcessing : MLVideoEnhancementReportProcessingBudget;
}

typedef NS_ENUM(NSInteger, MLRequestedVideoFrameInterpolationMode) {
    MLRequestedVideoFrameInterpolationModeOff = 0,
    MLRequestedVideoFrameInterpolationModeVTLowLatency = 1,
};

typedef NS_ENUM(NSInteger, MLActiveVideoFrameInterpolationEngine) {
    MLActiveVideoFrameInterpolationEngineNone = 0,
    MLActiveVideoFrameInterpolationEngineVTLowLatency = 1,
};

// Which sentence to show the player about frame interpolation. The prose reasons in this
// file belong to the log, where a person reads them; the settings line used to be chosen
// by searching one of them for a phrase, and that is what made the feature report itself
// broken twice over. "provides cadence headroom over" and "does not have cadence headroom
// over" share the phrase the branch looked for, so a working interpolator was described
// by the refusal sentence; and a per-frame failure was caught by the shortcut that asks
// only whether the engine is none, telling a player who enabled the feature that no
// stream had asked for it. The states are named here so the answer cannot be inferred
// from wording again.
typedef NS_ENUM(NSInteger, MLVideoFrameInterpolationReport) {
    MLVideoFrameInterpolationReportActive = 0,
    // The cadence gate would have refused this stream but the player forced
    // interpolation on. It runs; the extra frames may drop or repeat at scanout,
    // and the page says so instead of claiming the quiet success.
    MLVideoFrameInterpolationReportActiveForced,
    MLVideoFrameInterpolationReportWarmup,
    MLVideoFrameInterpolationReportRuntimeUnavailable,
    MLVideoFrameInterpolationReportPausedForProcessing,
    MLVideoFrameInterpolationReportSourceFormatUnsupported,
    MLVideoFrameInterpolationReportNoCadenceHeadroom,
    MLVideoFrameInterpolationReportRequiresMetalRenderer,
    MLVideoFrameInterpolationReportDisabledForHdr,
    MLVideoFrameInterpolationReportRefreshRateUnknown,
    MLVideoFrameInterpolationReportNoInterpolationSlots,
    MLVideoFrameInterpolationReportAboveInterpolationCeiling,
    MLVideoFrameInterpolationReportWaitingForSourceFrame,
    MLVideoFrameInterpolationReportDisabled,
};

typedef NS_ENUM(NSUInteger, MLHDRTransferMode) {
    MLHDRTransferModeSDR = 0,
    MLHDRTransferModePQ = 1,
    MLHDRTransferModeHLG = 2,
};

typedef NS_ENUM(NSInteger, MLHDRMetadataSourceMode) {
    MLHDRMetadataSourceModeHost = 0,
    MLHDRMetadataSourceModeClientOverride = 1,
    MLHDRMetadataSourceModeHybrid = 2,
};

typedef NS_ENUM(NSInteger, MLHDRClientDisplayProfileMode) {
    MLHDRClientDisplayProfileModeAuto = 0,
    MLHDRClientDisplayProfileModeManual = 1,
};

typedef NS_ENUM(NSInteger, MLHDRHLGViewingEnvironment) {
    MLHDRHLGViewingEnvironmentAuto = 0,
    MLHDRHLGViewingEnvironmentReference = 1,
    MLHDRHLGViewingEnvironmentDimRoom = 2,
    MLHDRHLGViewingEnvironmentOffice = 3,
    MLHDRHLGViewingEnvironmentBrightRoom = 4,
};

typedef NS_ENUM(NSInteger, MLHDREDRStrategy) {
    MLHDREDRStrategyAuto = 0,
    MLHDREDRStrategyConservative = 1,
    MLHDREDRStrategyBalanced = 2,
    MLHDREDRStrategyPeak = 3,
};

typedef NS_ENUM(NSInteger, MLHDRToneMappingPolicy) {
    MLHDRToneMappingPolicyAuto = 0,
    MLHDRToneMappingPolicyPreserveHighlights = 1,
    MLHDRToneMappingPolicyPreserveMidtones = 2,
    MLHDRToneMappingPolicyPreserveShadows = 3,
    MLHDRToneMappingPolicyReference = 4,
    MLHDRToneMappingPolicyNoExposureShift = 5,
};

typedef NS_ENUM(NSInteger, MLDisplaySyncMode) {
    MLDisplaySyncModeAuto = 0,
    MLDisplaySyncModeOn = 1,
    MLDisplaySyncModeOff = 2,
};

typedef NS_ENUM(NSInteger, MLAllowDrawableTimeoutMode) {
    MLAllowDrawableTimeoutModeAuto = 0,
    MLAllowDrawableTimeoutModeOn = 1,
    MLAllowDrawableTimeoutModeOff = 2,
};

static id<MTLDevice> MLSharedMetalDevice(void);
static void MLPrewarmSharedMetalPipelines(void);
static BOOL MLGetSharedMetalPipelines(MTLPixelFormat pixelFormat,
                                      id<MTLDevice> *deviceOut,
                                      id<MTLComputePipelineState> *computePipelineOut,
                                      id<MTLRenderPipelineState> *blitPipelineOut,
                                      NSError **errorOut);
static BOOL MLHDRTransferColorSpaceSupported(MLHDRTransferMode mode);

static NSString *MLVideoRuntimeSummaryKey(MLActiveVideoRendererMode mode)
{
    switch (mode) {
        case MLActiveVideoRendererModeEnhanced:
            return @"Video Runtime Path Enhanced Active";
        case MLActiveVideoRendererModeNative:
            return @"Video Runtime Path Native Active";
        case MLActiveVideoRendererModeCompatibility:
            return @"Video Runtime Path Compatibility Active";
        default:
            return @"Video Runtime Path Idle";
    }
}

static NSString *MLVideoEnhancementEngineName(MLActiveVideoEnhancementEngine engine)
{
    switch (engine) {
        case MLActiveVideoEnhancementEngineBasicScaling:
            return @"Basic Scaling";
        case MLActiveVideoEnhancementEngineMetalFXQuality:
            return @"MetalFX Spatial (Quality)";
        case MLActiveVideoEnhancementEngineMetalFXPerformance:
            return @"MetalFX Spatial (Performance)";
        case MLActiveVideoEnhancementEngineVTLowLatencySuperResolution:
            return @"VT Low-Latency Super Resolution";
        case MLActiveVideoEnhancementEngineVTQualitySuperResolution:
            return @"VT Quality Super Resolution";
        case MLActiveVideoEnhancementEngineNone:
        default:
            return @"Off";
    }
}

static NSString *MLVideoFrameInterpolationEngineName(MLActiveVideoFrameInterpolationEngine engine)
{
    switch (engine) {
        case MLActiveVideoFrameInterpolationEngineVTLowLatency:
            return @"VT Low-Latency Frame Interpolation";
        case MLActiveVideoFrameInterpolationEngineNone:
        default:
            return @"Off";
    }
}

static int MLCompareUInt16Ascending(const void *lhs, const void *rhs)
{
    uint16_t a = *(const uint16_t *)lhs;
    uint16_t b = *(const uint16_t *)rhs;
    if (a < b) {
        return -1;
    }
    if (a > b) {
        return 1;
    }
    return 0;
}

static float MLComputeRenderedOnePercentLowFps(const uint16_t *samples, NSUInteger count)
{
    if (samples == NULL || count < 30 || count > kMLRenderIntervalSampleCapacity) {
        return 0.0f;
    }

    uint16_t sorted[kMLRenderIntervalSampleCapacity];
    memcpy(sorted, samples, count * sizeof(uint16_t));
    qsort(sorted, count, sizeof(uint16_t), MLCompareUInt16Ascending);

    NSUInteger worstSampleCount = MAX((NSUInteger)1, (NSUInteger)ceil((double)count * 0.01));
    if (worstSampleCount > count) {
        worstSampleCount = count;
    }

    NSUInteger startIndex = count - worstSampleCount;
    uint64_t worstFrameTimeTotalMs = 0;
    for (NSUInteger idx = startIndex; idx < count; idx++) {
        worstFrameTimeTotalMs += sorted[idx];
    }

    if (worstFrameTimeTotalMs == 0) {
        return 0.0f;
    }

    double averageWorstFrameTimeMs = (double)worstFrameTimeTotalMs / (double)worstSampleCount;
    if (averageWorstFrameTimeMs <= 0.0) {
        return 0.0f;
    }

    return 1000.0f / (float)averageWorstFrameTimeMs;
}

static BOOL MLMetalFXIsSupported(id<MTLDevice> device)
{
#if ML_HAS_METALFX
    if (@available(macOS 13.0, *)) {
        // Class lookup only proves the symbol linked. A GPU that ships the class
        // but cannot run a scaler still passes that test and then hands back a nil
        // scaler, which the caller would report as an unexplained fallback. The
        // descriptor is the API that answers the real question, so ask it. The
        // class check stays because MetalFX is weak-linked on older systems.
        if (NSClassFromString(@"MTLFXSpatialScalerDescriptor") == nil) {
            return NO;
        }
        if (device == nil) {
            device = MLSharedMetalDevice();
        }
        return device != nil && [MTLFXSpatialScalerDescriptor supportsDevice:device];
    }
#endif
    return NO;
}

// ---------------------------------------------------------------------------
//  What "zero interpolation slots" actually means
// ---------------------------------------------------------------------------
//
// `VTLowLatencyFrameInterpolationConfiguration` is created on every Mac, asks any
// size, and starts a session successfully; the only honest answer it gives is the
// slot count. That count is zero for two unrelated reasons, and shipping them
// under one sentence is what made an available feature look broken:
//
//   * the GPU has no interpolation engine at all. Measured on Apple M2: 720p,
//     1080p and 4K, both initialisers, one, two and three requested frames, every
//     one reported zero slots while `isSupported` said yes.
//   * the requested size is above what the engine accepts. Measured on that same
//     machine, the published ceiling for temporal interpolation is 1920 per side
//     and 2073600 pixels -- a 1440p or 4K stream is outside it -- and an engine
//     that does exist refuses an oversized request the same way it refuses a
//     size, by reporting zero.
//
// So zero at the stream size is only evidence about the hardware once the stream
// size was itself a question the engine could answer. Ask the same question at a
// size the engine can be asked -- the size the settings matrix already probes --
// and let that answer decide whether to blame the GPU or the resolution.
#define ML_INTERPOLATION_PROBE_WIDTH 1280
#define ML_INTERPOLATION_PROBE_HEIGHT 720

typedef NS_ENUM(NSInteger, MLInterpolationSlotVerdict) {
    MLInterpolationSlotVerdictRuns = 0,
    MLInterpolationSlotVerdictNoHardware,
    MLInterpolationSlotVerdictStreamAboveCeiling,
};

static const char *MLInterpolationSlotReason(MLInterpolationSlotVerdict verdict) {
    switch (verdict) {
        case MLInterpolationSlotVerdictRuns:
            return "the interpolation engine offered slots for this stream size";
        case MLInterpolationSlotVerdictNoHardware:
            return "the system offered no interpolation slots";
        case MLInterpolationSlotVerdictStreamAboveCeiling:
            return "the stream resolution is above the interpolation ceiling";
    }
    return "the interpolation engine gave no answer";
}

// slotsAtStreamSize is what the engine said about the stream; slotsAtProbeSize is
// what it said about ML_INTERPOLATION_PROBE_* (pass the stream answer again when
// the stream already is that size). Negative means no configuration was made.
static MLVideoFrameInterpolationReport MLVideoFrameInterpolationReportForSlotVerdict(
    MLInterpolationSlotVerdict verdict) {
    switch (verdict) {
        case MLInterpolationSlotVerdictNoHardware:
            return MLVideoFrameInterpolationReportNoInterpolationSlots;
        case MLInterpolationSlotVerdictStreamAboveCeiling:
            return MLVideoFrameInterpolationReportAboveInterpolationCeiling;
        case MLInterpolationSlotVerdictRuns:
            // The engine said yes and the frame has not landed yet, which is what the
            // warm-up line says. Nothing refuses on a verdict of Runs today, so this
            // branch keeps a new verdict from having to answer for it later.
            return MLVideoFrameInterpolationReportWarmup;
    }
    return MLVideoFrameInterpolationReportDisabled;
}

static MLInterpolationSlotVerdict MLClassifyInterpolationSlots(NSInteger streamWidth,
                                                              NSInteger streamHeight,
                                                              NSInteger slotsAtStreamSize,
                                                              NSInteger slotsAtProbeSize) {
    if (slotsAtStreamSize >= 1) {
        return MLInterpolationSlotVerdictRuns;
    }

    // Asking again at the same size proves nothing new, and a stream already at or
    // below the probe size was never refused for being too large.
    if (streamWidth <= ML_INTERPOLATION_PROBE_WIDTH &&
        streamHeight <= ML_INTERPOLATION_PROBE_HEIGHT) {
        return MLInterpolationSlotVerdictNoHardware;
    }

    return slotsAtProbeSize >= 1 ? MLInterpolationSlotVerdictStreamAboveCeiling
                                 : MLInterpolationSlotVerdictNoHardware;
}

static MLHDRTransferMode MLResolveHDRTransferMode(BOOL hdrEnabled, NSInteger hdrTransferFunction)
{
    if (!hdrEnabled) {
        return MLHDRTransferModeSDR;
    }

    switch (hdrTransferFunction) {
        case 1:
            return MLHDRTransferModePQ;
        case 2:
            return MLHDRTransferModeHLG;
        case 0:
        default:
            return MLHDRTransferColorSpaceSupported(MLHDRTransferModeHLG)
                ? MLHDRTransferModeHLG
                : MLHDRTransferModePQ;
    }
}

static NSString *MLHDRTransferModeName(MLHDRTransferMode mode)
{
    switch (mode) {
        case MLHDRTransferModeHLG:
            return @"HLG";
        case MLHDRTransferModePQ:
            return @"PQ";
        case MLHDRTransferModeSDR:
        default:
            return @"SDR";
    }
}

static BOOL MLHDRTransferColorSpaceSupported(MLHDRTransferMode mode)
{
    CGColorSpaceRef colorSpace = nil;
    switch (mode) {
        case MLHDRTransferModeHLG:
            colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_HLG);
            break;
        case MLHDRTransferModePQ:
            colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
            break;
        case MLHDRTransferModeSDR:
        default:
            return YES;
    }

    if (colorSpace != nil) {
        CGColorSpaceRelease(colorSpace);
        return YES;
    }

    return NO;
}

static float MLResolvedOpticalOutputScaleForTransfer(MLHDRTransferMode transferMode,
                                                     MLHDRHLGViewingEnvironment viewingEnvironment,
                                                     float baseScale)
{
    float resolved = fmaxf(baseScale, 1.0f);
    if (transferMode != MLHDRTransferModeHLG) {
        return resolved;
    }

    switch (viewingEnvironment) {
        case MLHDRHLGViewingEnvironmentReference:
            resolved *= 0.95f;
            break;
        case MLHDRHLGViewingEnvironmentDimRoom:
            resolved *= 1.00f;
            break;
        case MLHDRHLGViewingEnvironmentOffice:
            resolved *= 1.08f;
            break;
        case MLHDRHLGViewingEnvironmentBrightRoom:
            resolved *= 1.16f;
            break;
        case MLHDRHLGViewingEnvironmentAuto:
        default:
            resolved *= 1.04f;
            break;
    }

    return resolved;
}

static float MLResolvedEDRHeadroomForStrategy(MLHDREDRStrategy strategy,
                                              float currentEDR,
                                              float potentialEDR)
{
    float safeCurrent = fmaxf(currentEDR, 1.0f);
    float safePotential = fmaxf(potentialEDR, safeCurrent);

    switch (strategy) {
        case MLHDREDRStrategyConservative:
            return MIN(safePotential, 1.25f);
        case MLHDREDRStrategyBalanced:
            return MIN(safePotential, 1.75f);
        case MLHDREDRStrategyPeak:
            return safePotential;
        case MLHDREDRStrategyAuto:
        default:
            return MIN(safePotential, 1.55f);
    }
}

/// The overall exposure the HDR-to-SDR tone map starts from.
///
/// This number used to live inside the Metal source, where nothing but a running stream
/// could see it, and where "what does each policy actually apply" had no answer to point
/// at. Upstream PR #47 argued the compensation should go away entirely; this fork ships a
/// family of policies rather than one person's eye, so the removal arrives as a policy of
/// its own and every default keeps the number it has always applied.
static float MLHDRSdrExposureForPolicy(MLHDRToneMappingPolicy policy,
                                       MLHDRTransferMode transferMode)
{
    if (policy == MLHDRToneMappingPolicyNoExposureShift) {
        return 1.0f;
    }
    return transferMode == MLHDRTransferModePQ ? 0.82f : 1.08f;
}

static BOOL MLBoolForDisplaySyncMode(MLDisplaySyncMode mode, BOOL legacyVsync)
{
    switch (mode) {
        case MLDisplaySyncModeOn:
            return YES;
        case MLDisplaySyncModeOff:
            return NO;
        case MLDisplaySyncModeAuto:
        default:
            return legacyVsync;
    }
}

static BOOL MLBoolForDrawableTimeoutMode(MLAllowDrawableTimeoutMode mode,
                                         BOOL hdrEnabled,
                                         MLActiveVideoRendererMode activeMode)
{
    switch (mode) {
        case MLAllowDrawableTimeoutModeOn:
            return YES;
        case MLAllowDrawableTimeoutModeOff:
            return NO;
        case MLAllowDrawableTimeoutModeAuto:
        default:
            return hdrEnabled && activeMode == MLActiveVideoRendererModeEnhanced;
    }
}

static BOOL MLEnhancedHDRPresentationIsSupported(void)
{
    return MLSharedMetalDevice() != nil;
}

static BOOL MLGetHostHdrMetadataSnapshot(PSS_HDR_METADATA metadata)
{
    if (metadata == NULL) {
        return NO;
    }

    memset(metadata, 0, sizeof(*metadata));
    return LiGetHdrMetadata(metadata);
}

static CFDataRef MLCreateMasteringDisplayColorVolumeData(const SS_HDR_METADATA *hdrMetadata)
{
    if (hdrMetadata == NULL ||
        hdrMetadata->displayPrimaries[0].x == 0 ||
        hdrMetadata->displayPrimaries[1].x == 0 ||
        hdrMetadata->displayPrimaries[2].x == 0 ||
        hdrMetadata->maxDisplayLuminance == 0) {
        return NULL;
    }

    struct {
        vector_ushort2 primaries[3];
        vector_ushort2 whitePoint;
        uint32_t luminanceMax;
        uint32_t luminanceMin;
    } __attribute__((packed, aligned(4))) mdcv;

    mdcv.primaries[0].x = __builtin_bswap16(hdrMetadata->displayPrimaries[1].x);
    mdcv.primaries[0].y = __builtin_bswap16(hdrMetadata->displayPrimaries[1].y);
    mdcv.primaries[1].x = __builtin_bswap16(hdrMetadata->displayPrimaries[2].x);
    mdcv.primaries[1].y = __builtin_bswap16(hdrMetadata->displayPrimaries[2].y);
    mdcv.primaries[2].x = __builtin_bswap16(hdrMetadata->displayPrimaries[0].x);
    mdcv.primaries[2].y = __builtin_bswap16(hdrMetadata->displayPrimaries[0].y);
    mdcv.whitePoint.x = __builtin_bswap16(hdrMetadata->whitePoint.x);
    mdcv.whitePoint.y = __builtin_bswap16(hdrMetadata->whitePoint.y);
    mdcv.luminanceMax = __builtin_bswap32((uint32_t)hdrMetadata->maxDisplayLuminance * 10000U);
    mdcv.luminanceMin = __builtin_bswap32((uint32_t)hdrMetadata->minDisplayLuminance);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&mdcv, sizeof(mdcv));
}

static CFDataRef MLCreateContentLightLevelInfoData(const SS_HDR_METADATA *hdrMetadata)
{
    if (hdrMetadata == NULL ||
        hdrMetadata->maxContentLightLevel == 0 ||
        hdrMetadata->maxFrameAverageLightLevel == 0) {
        return NULL;
    }

    struct {
        uint16_t maxContentLightLevel;
        uint16_t maxFrameAverageLightLevel;
    } __attribute__((packed, aligned(2))) cll;

    cll.maxContentLightLevel = __builtin_bswap16(hdrMetadata->maxContentLightLevel);
    cll.maxFrameAverageLightLevel = __builtin_bswap16(hdrMetadata->maxFrameAverageLightLevel);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&cll, sizeof(cll));
}

static CFDataRef MLCreateMasteringDisplayColorVolumeDataFromLuminance(float minLuminanceNits,
                                                                      float maxLuminanceNits)
{
    const uint16_t redX = 35400;
    const uint16_t redY = 14600;
    const uint16_t greenX = 8500;
    const uint16_t greenY = 39850;
    const uint16_t blueX = 6550;
    const uint16_t blueY = 2300;
    const uint16_t whiteX = 15635;
    const uint16_t whiteY = 16450;

    struct {
        vector_ushort2 primaries[3];
        vector_ushort2 whitePoint;
        uint32_t luminanceMax;
        uint32_t luminanceMin;
    } __attribute__((packed, aligned(4))) mdcv;

    mdcv.primaries[0].x = __builtin_bswap16(greenX);
    mdcv.primaries[0].y = __builtin_bswap16(greenY);
    mdcv.primaries[1].x = __builtin_bswap16(blueX);
    mdcv.primaries[1].y = __builtin_bswap16(blueY);
    mdcv.primaries[2].x = __builtin_bswap16(redX);
    mdcv.primaries[2].y = __builtin_bswap16(redY);
    mdcv.whitePoint.x = __builtin_bswap16(whiteX);
    mdcv.whitePoint.y = __builtin_bswap16(whiteY);
    mdcv.luminanceMax = __builtin_bswap32((uint32_t)llroundf(fmaxf(maxLuminanceNits, 100.0f) * 10000.0f));
    mdcv.luminanceMin = __builtin_bswap32((uint32_t)llroundf(fmaxf(minLuminanceNits, 0.0001f) * 10000.0f));

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&mdcv, sizeof(mdcv));
}

static CFDataRef MLCreateContentLightLevelInfoDataFromLuminance(float maxContentLightLevel,
                                                                float maxFrameAverageLightLevel)
{
    struct {
        uint16_t maxContentLightLevel;
        uint16_t maxFrameAverageLightLevel;
    } __attribute__((packed, aligned(2))) cll;

    cll.maxContentLightLevel = __builtin_bswap16((uint16_t)llroundf(fmaxf(maxContentLightLevel, 1.0f)));
    cll.maxFrameAverageLightLevel = __builtin_bswap16((uint16_t)llroundf(fmaxf(maxFrameAverageLightLevel, 1.0f)));

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&cll, sizeof(cll));
}

static CGColorSpaceRef MLCreateTransferColorSpace(MLHDRTransferMode mode)
{
    switch (mode) {
        case MLHDRTransferModeHLG:
            return CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_HLG);
        case MLHDRTransferModePQ:
            return CGColorSpaceCreateWithName(kCGColorSpaceITUR_2100_PQ);
        case MLHDRTransferModeSDR:
        default:
            return CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
    }
}

static CFDataRef MLCreateHLGAmbientViewingEnvironmentData(MLHDRHLGViewingEnvironment viewingEnvironment)
{
    uint32_t ambientIlluminanceScaled = 3140000;
    switch (viewingEnvironment) {
        case MLHDRHLGViewingEnvironmentReference:
            ambientIlluminanceScaled = 50000;
            break;
        case MLHDRHLGViewingEnvironmentDimRoom:
            ambientIlluminanceScaled = 200000;
            break;
        case MLHDRHLGViewingEnvironmentOffice:
            ambientIlluminanceScaled = 1000000;
            break;
        case MLHDRHLGViewingEnvironmentBrightRoom:
            ambientIlluminanceScaled = 3000000;
            break;
        case MLHDRHLGViewingEnvironmentAuto:
        default:
            ambientIlluminanceScaled = 3140000;
            break;
    }

    struct {
        uint32_t ambientIlluminance;
        uint16_t ambientLightX;
        uint16_t ambientLightY;
    } __attribute__((packed, aligned(4))) ambient;

    ambient.ambientIlluminance = __builtin_bswap32(ambientIlluminanceScaled);
    ambient.ambientLightX = __builtin_bswap16(15635);
    ambient.ambientLightY = __builtin_bswap16(16450);

    return CFDataCreate(kCFAllocatorDefault, (const UInt8 *)&ambient, sizeof(ambient));
}

static int MLClampInt(int value, int minValue, int maxValue)
{
    if (value < minValue) {
        return minValue;
    }
    if (value > maxValue) {
        return maxValue;
    }
    return value;
}

static BOOL MLPixelFormatIsVideoRange(OSType pixelFormat)
{
    switch (pixelFormat) {
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            return YES;
        default:
            return NO;
    }
}

static MLYCbCrConversionParameters MLYCbCrConversionParametersForPixelFormat(OSType pixelFormat,
                                                                             MLHDRTransferMode hdrTransferMode,
                                                                             float opticalOutputScale,
                                                                             BOOL useEDR,
                                                                             BOOL toneMapToSDR,
                                                                             MLHDRToneMappingPolicy toneMappingPolicy,
                                                                             float minLuminance,
                                                                             float maxLuminance,
                                                                             float maxAverageLuminance)
{
    const BOOL videoRange = MLPixelFormatIsVideoRange(pixelFormat);
    vector_float4 offset = { 0.0f, 0.5f, 0.5f, 0.0f };
    vector_float4 scale = { 1.0f, 1.0f, 1.0f, 1.0f };

    switch (pixelFormat) {
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
            if (videoRange) {
                offset = (vector_float4){ 64.0f / 1023.0f, 512.0f / 1023.0f, 512.0f / 1023.0f, 0.0f };
                scale = (vector_float4){ 1023.0f / 876.0f, 1023.0f / 896.0f, 1023.0f / 896.0f, 1.0f };
            }
            break;
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
            offset = (vector_float4){ 4096.0f / 65535.0f, 32768.0f / 65535.0f, 32768.0f / 65535.0f, 0.0f };
            scale = (vector_float4){ 65535.0f / 56064.0f, 65535.0f / 57344.0f, 65535.0f / 57344.0f, 1.0f };
            break;
        default:
            if (videoRange) {
                offset = (vector_float4){ 16.0f / 255.0f, 128.0f / 255.0f, 128.0f / 255.0f, 0.0f };
                scale = (vector_float4){ 255.0f / 219.0f, 255.0f / 224.0f, 255.0f / 224.0f, 1.0f };
            }
            break;
    }

    matrix_float3x3 matrix;
    if (hdrTransferMode != MLHDRTransferModeSDR) {
        matrix.columns[0] = (vector_float3){ 1.0f, 1.0f, 1.0f };
        matrix.columns[1] = (vector_float3){ 0.0f, -0.164553f, 1.8814f };
        matrix.columns[2] = (vector_float3){ 1.4746f, -0.571353f, 0.0f };
    } else {
        matrix.columns[0] = (vector_float3){ 1.0f, 1.0f, 1.0f };
        matrix.columns[1] = (vector_float3){ 0.0f, -0.187324f, 1.8556f };
        matrix.columns[2] = (vector_float3){ 1.5748f, -0.468124f, 0.0f };
    }

    MLYCbCrConversionParameters params;
    params.offset = offset;
    params.scale = scale;
    params.matrix = matrix;
    params.hdrMetadata = (vector_float4){
        (float)hdrTransferMode,
        toneMapToSDR ? -fmaxf(fabsf(opticalOutputScale), 1.0f) : fmaxf(opticalOutputScale, 1.0f),
        useEDR ? 1.0f : 0.0f,
        toneMapToSDR ? 1.0f : 0.0f,
    };
    params.hdrControls = (vector_float4){
        (float)toneMappingPolicy,
        MLHDRSdrExposureForPolicy(toneMappingPolicy, hdrTransferMode),
        0.0f,
        0.0f,
    };
    params.hdrLuminance = (vector_float4){
        fmaxf(minLuminance, 0.0001f),
        fmaxf(maxLuminance, 100.0f),
        fmaxf(maxAverageLuminance, 1.0f),
        0.0f,
    };
    return params;
}

static NSString *const kMetalShaderSource = @"#include <metal_stdlib>\n"
"using namespace metal;\n"
"struct RasterizerData {\n"
"    float4 position [[position]];\n"
"    float2 texCoord;\n"
"};\n"
"vertex RasterizerData fullscreenVertex(uint vertexID [[vertex_id]]) {\n"
"    float2 positions[4] = { float2(-1.0, -1.0), float2(1.0, -1.0), float2(-1.0, 1.0), float2(1.0, 1.0) };\n"
"    float2 texCoords[4] = { float2(0.0, 1.0), float2(1.0, 1.0), float2(0.0, 0.0), float2(1.0, 0.0) };\n"
"    RasterizerData out;\n"
"    out.position = float4(positions[vertexID], 0.0, 1.0);\n"
"    out.texCoord = texCoords[vertexID];\n"
"    return out;\n"
"}\n"
"fragment float4 textureBlitFragment(RasterizerData in [[stage_in]], texture2d<float> colorTexture [[texture(0)]]) {\n"
"    constexpr sampler textureSampler(mag_filter::linear, min_filter::linear, address::clamp_to_edge);\n"
"    return colorTexture.sample(textureSampler, in.texCoord);\n"
"}\n"
"struct YCbCrConversionParameters {\n"
"    float4 offset;\n"
"    float4 scale;\n"
"    float3x3 matrix;\n"
"    float4 hdrMetadata;\n"
"    float4 hdrControls;\n"
"    float4 hdrLuminance;\n"
"};\n"
"float hlgInverseOETF(float value) {\n"
"    constexpr float a = 0.17883277;\n"
"    constexpr float b = 0.28466892;\n"
"    constexpr float c = 0.55991073;\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    if (value <= 0.5) {\n"
"        return (value * value) / 3.0;\n"
"    }\n"
"    return (exp((value - c) / a) + b) / 12.0;\n"
"}\n"
"float pqInverseEOTF(float value) {\n"
"    constexpr float m1 = 0.1593017578125;\n"
"    constexpr float m2 = 78.84375;\n"
"    constexpr float c1 = 0.8359375;\n"
"    constexpr float c2 = 18.8515625;\n"
"    constexpr float c3 = 18.6875;\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    float p = pow(value, 1.0 / m2);\n"
"    float numerator = max(p - c1, 0.0);\n"
"    float denominator = max(c2 - c3 * p, 1e-6);\n"
"    return pow(numerator / denominator, 1.0 / m1);\n"
"}\n"
"float3 hdrLinearize(float3 rgb, uint hdrMode, float opticalOutputScale) {\n"
"    rgb = clamp(rgb, 0.0, 1.0);\n"
"    if (hdrMode == 1) {\n"
"        float3 pqLinear = float3(pqInverseEOTF(rgb.r), pqInverseEOTF(rgb.g), pqInverseEOTF(rgb.b));\n"
"        return pqLinear * (10000.0 / max(opticalOutputScale, 0.001));\n"
"    }\n"
"    if (hdrMode == 2) {\n"
"        return float3(hlgInverseOETF(rgb.r), hlgInverseOETF(rgb.g), hlgInverseOETF(rgb.b)) * 12.0;\n"
"    }\n"
"    return saturate(rgb);\n"
"}\n"
"float3 gammaEncodeSDR(float3 linear) {\n"
"    return pow(clamp(linear, 0.0, 1.0), float3(1.0 / 2.2));\n"
"}\n"
"float rec709EncodeChannel(float value) {\n"
"    value = clamp(value, 0.0, 1.0);\n"
"    if (value < 0.018) {\n"
"        return 4.5 * value;\n"
"    }\n"
"    return 1.099 * pow(value, 0.45) - 0.099;\n"
"}\n"
"float3 rec709Encode(float3 linear) {\n"
"    return float3(rec709EncodeChannel(linear.r), rec709EncodeChannel(linear.g), rec709EncodeChannel(linear.b));\n"
"}\n"
"float3 bt2020ToRec709(float3 color) {\n"
"    const float3x3 transform = float3x3(\n"
"        float3(1.6605, -0.1246, -0.0182),\n"
"        float3(-0.5876, 1.1329, -0.1006),\n"
"        float3(-0.0728, -0.0083, 1.1187)\n"
"    );\n"
"    return max(transform * color, float3(0.0));\n"
"}\n"
"float3 acesToneMap(float3 color) {\n"
"    const float a = 2.51;\n"
"    const float b = 0.03;\n"
"    const float c = 2.43;\n"
"    const float d = 0.59;\n"
"    const float e = 0.14;\n"
"    return saturate((color * (a * color + b)) / (color * (c * color + d) + e));\n"
"}\n"
"float3 toneMapHdrToSdr(float3 rgb, uint hdrMode, float opticalOutputScale, uint tonePolicy, float sdrExposure, float4 hdrLuminance) {\n"
"    float3 linear = hdrLinearize(rgb, hdrMode, opticalOutputScale);\n"
"    linear = bt2020ToRec709(linear);\n"
"    float exposure = sdrExposure;\n"
"    float minLuminance = max(hdrLuminance.x, 0.0001);\n"
"    float maxLuminance = max(hdrLuminance.y, 100.0);\n"
"    float maxAverageLuminance = clamp(hdrLuminance.z, minLuminance, maxLuminance);\n"
"    float peakNormalization = clamp(1000.0 / maxLuminance, 0.28, 2.8);\n"
"    float averageNormalization = clamp(203.0 / max(maxAverageLuminance, 40.0), 0.40, 3.0);\n"
"    float contentNormalization = mix(peakNormalization, averageNormalization, 0.45);\n"
"    if (tonePolicy == 1) {\n"
"        exposure *= 0.72;\n"
"    } else if (tonePolicy == 2) {\n"
"        exposure *= 0.92;\n"
"    } else if (tonePolicy == 3) {\n"
"        exposure *= 1.16;\n"
"    } else if (tonePolicy == 4) {\n"
"        exposure *= 0.88;\n"
"    }\n"
"    float blackCompensation = clamp(log2(1.0 + minLuminance * 10000.0) * 0.0025, 0.0, 0.06);\n"
"    float3 mapped = acesToneMap(linear * exposure * contentNormalization);\n"
"    if (tonePolicy == 1) {\n"
"        mapped = pow(mapped, float3(1.06));\n"
"    } else if (tonePolicy == 2) {\n"
"        mapped = pow(mapped, float3(0.98));\n"
"    } else if (tonePolicy == 3) {\n"
"        mapped = min(pow(mapped, float3(0.90)) * 1.02, float3(1.0));\n"
"    }\n"
"    if (blackCompensation > 0.0) {\n"
"        mapped = clamp((mapped - blackCompensation) / max(1.0 - blackCompensation, 0.001), 0.0, 1.0);\n"
"    }\n"
"    return rec709Encode(mapped);\n"
"}\n"
"float3 processHdr(float3 rgb, uint hdrMode, float opticalOutputScale, bool useEDR, uint tonePolicy, float sdrExposure, float4 hdrLuminance) {\n"
"    rgb = clamp(rgb, 0.0, 1.0);\n"
"    if (hdrMode == 0) {\n"
"        return rgb;\n"
"    }\n"
"    if (!useEDR && opticalOutputScale < 0.0) {\n"
"        return toneMapHdrToSdr(rgb, hdrMode, -opticalOutputScale, tonePolicy, sdrExposure, hdrLuminance);\n"
"    }\n"
"    if (useEDR) {\n"
"        return hdrLinearize(rgb, hdrMode, opticalOutputScale);\n"
"    }\n"
"    return rgb;\n"
"}\n"
"kernel void ycbcrToRgb(texture2d<float, access::read> textureY [[texture(0)]],\n"
"                       texture2d<float, access::read> textureCbCr [[texture(1)]],\n"
"                       texture2d<float, access::write> textureRGB [[texture(2)]],\n"
"                       constant YCbCrConversionParameters& params [[buffer(0)]],\n"
"                       uint2 gid [[thread_position_in_grid]]) {\n"
"    if (gid.x >= textureRGB.get_width() || gid.y >= textureRGB.get_height()) return;\n"
"    float y = textureY.read(gid).r;\n"
"    uint chromaWidth = max((uint)1, textureCbCr.get_width());\n"
"    uint chromaHeight = max((uint)1, textureCbCr.get_height());\n"
"    uint2 chromaCoord = uint2(\n"
"        min((gid.x * chromaWidth) / max((uint)1, textureRGB.get_width()), chromaWidth - 1),\n"
"        min((gid.y * chromaHeight) / max((uint)1, textureRGB.get_height()), chromaHeight - 1)\n"
"    );\n"
"    float2 cbcr = textureCbCr.read(chromaCoord).rg;\n"
"    float3 ycbcr = (float3(y, cbcr.x, cbcr.y) - params.offset.xyz) * params.scale.xyz;\n"
"    float3 rgb = params.matrix * ycbcr;\n"
"    rgb = processHdr(rgb,\n"
"                     (uint)(params.hdrMetadata.x + 0.5),\n"
"                     params.hdrMetadata.y,\n"
"                     params.hdrMetadata.z > 0.5,\n"
"                     (uint)(params.hdrControls.x + 0.5),\n"
"                     params.hdrControls.y,\n"
"                     params.hdrLuminance);\n"
"    textureRGB.write(float4(rgb, 1.0), gid);\n"
"}\n";

static id<MTLDevice> MLSharedMetalDevice(void)
{
    static id<MTLDevice> sharedDevice = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedDevice = MTLCreateSystemDefaultDevice();
    });
    return sharedDevice;
}

static dispatch_queue_t MLSharedMetalPipelineQueue(void)
{
    static dispatch_queue_t queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = dispatch_queue_create("std.skyhua.moonlight.video.metal-pipeline", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

static dispatch_group_t MLSharedMetalPipelineWarmupGroup(void)
{
    static dispatch_group_t group = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        group = dispatch_group_create();
    });
    return group;
}

static id<MTLLibrary> sSharedMetalLibrary = nil;
static id<MTLComputePipelineState> sSharedComputePipelineState = nil;
static NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *sSharedBlitPipelineStates = nil;
static NSError *sSharedMetalPipelineError = nil;

static id<MTLRenderPipelineState> MLCreateBlitPipelineState(id<MTLDevice> device,
                                                            id<MTLLibrary> library,
                                                            MTLPixelFormat pixelFormat,
                                                            NSError **errorOut)
{
    if (device == nil || library == nil) {
        return nil;
    }

    id<MTLFunction> vertexFunction = [library newFunctionWithName:@"fullscreenVertex"];
    id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"textureBlitFragment"];
    if (vertexFunction == nil || fragmentFunction == nil) {
        return nil;
    }

    MTLRenderPipelineDescriptor *renderDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
    renderDescriptor.vertexFunction = vertexFunction;
    renderDescriptor.fragmentFunction = fragmentFunction;
    renderDescriptor.colorAttachments[0].pixelFormat = pixelFormat;
    return [device newRenderPipelineStateWithDescriptor:renderDescriptor error:errorOut];
}

static void MLPrewarmSharedMetalPipelines(void)
{
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dispatch_group_enter(MLSharedMetalPipelineWarmupGroup());
        dispatch_async(MLSharedMetalPipelineQueue(), ^{
            @autoreleasepool {
                id<MTLDevice> device = MLSharedMetalDevice();
                if (device == nil) {
                    sSharedMetalPipelineError = [NSError errorWithDomain:@"Moonlight.VideoRenderer"
                                                                    code:-1
                                                                userInfo:@{NSLocalizedDescriptionKey: @"Metal device unavailable"}];
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                NSError *error = nil;
                id<MTLLibrary> library = [device newLibraryWithSource:kMetalShaderSource options:nil error:&error];
                if (library == nil) {
                    sSharedMetalPipelineError = error;
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                id<MTLFunction> computeFunction = [library newFunctionWithName:@"ycbcrToRgb"];
                id<MTLComputePipelineState> computePipeline = [device newComputePipelineStateWithFunction:computeFunction error:&error];
                if (computePipeline == nil) {
                    sSharedMetalPipelineError = error;
                    dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                    return;
                }

                NSMutableDictionary<NSNumber *, id<MTLRenderPipelineState>> *blitPipelines = [NSMutableDictionary dictionary];
                NSArray<NSNumber *> *pixelFormats = @[
                    @(MTLPixelFormatBGRA8Unorm),
                    @(MTLPixelFormatBGR10A2Unorm),
                    @(MTLPixelFormatRGBA16Float),
                ];
                for (NSNumber *pixelFormatNumber in pixelFormats) {
                    MTLPixelFormat pixelFormat = (MTLPixelFormat)pixelFormatNumber.unsignedIntegerValue;
                    id<MTLRenderPipelineState> pipeline = MLCreateBlitPipelineState(device, library, pixelFormat, &error);
                    if (pipeline == nil) {
                        sSharedMetalPipelineError = error;
                        dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
                        return;
                    }
                    blitPipelines[pixelFormatNumber] = pipeline;
                }

                sSharedMetalLibrary = library;
                sSharedComputePipelineState = computePipeline;
                sSharedBlitPipelineStates = blitPipelines;
            }

            dispatch_group_leave(MLSharedMetalPipelineWarmupGroup());
        });
    });
}

static BOOL MLGetSharedMetalPipelines(MTLPixelFormat pixelFormat,
                                      id<MTLDevice> *deviceOut,
                                      id<MTLComputePipelineState> *computePipelineOut,
                                      id<MTLRenderPipelineState> *blitPipelineOut,
                                      NSError **errorOut)
{
    MLPrewarmSharedMetalPipelines();
    dispatch_group_wait(MLSharedMetalPipelineWarmupGroup(), DISPATCH_TIME_FOREVER);

    id<MTLRenderPipelineState> blitPipeline = sSharedBlitPipelineStates[@(pixelFormat)];
    BOOL success = (sSharedComputePipelineState != nil && blitPipeline != nil);
    if (deviceOut != NULL) {
        *deviceOut = MLSharedMetalDevice();
    }
    if (computePipelineOut != NULL) {
        *computePipelineOut = sSharedComputePipelineState;
    }
    if (blitPipelineOut != NULL) {
        *blitPipelineOut = blitPipeline;
    }
    if (!success && errorOut != NULL) {
        *errorOut = sSharedMetalPipelineError;
    }

    return success;
}

// The rectangle a picture of one shape occupies inside a surface of another.
//
// The metal view resizes with its window in both axes (`_metalView.frame = _view.bounds`
// with a flexible width and height), so the drawable is whatever shape the player
// dragged the window to, not the shape of the stream. Drawing a texture across the
// whole drawable is what turns 2560x1440 in a 16:10 window into a stretched picture,
// and it is the same fault whichever way the pixels got there: a blit that covers the
// drawable, a MetalFX scaler asked for drawable-sized output, or a VideoToolbox
// processor handed a drawable-sized target. So the question is answered once and the
// answer is shared by the blit viewport, the scaler's output size, the super
// resolution target, the enhancement decision that asks whether there is anything to
// enlarge at all, and the evidence that says what a scaler wrote. Where the two
// shapes agree the answer is the whole surface, which is why an ordinary fullscreen
// stream is untouched by any of this.
typedef struct {
    NSUInteger width;
    NSUInteger height;
    NSUInteger originX;
    NSUInteger originY;
} MLContentRect;

static MLContentRect MLContentRectForSource(NSUInteger sourceWidth,
                                           NSUInteger sourceHeight,
                                           NSUInteger targetWidth,
                                           NSUInteger targetHeight)
{
    MLContentRect fit = { targetWidth, targetHeight, 0, 0 };
    if (sourceWidth == 0 || sourceHeight == 0 || targetWidth == 0 || targetHeight == 0) {
        return fit;
    }

    // Cross-multiplied instead of comparing two ratios: this decides pixel counts, and
    // two quotients that disagree below a unit in the last place would move the
    // letterbox by a pixel on some sources and not on others.
    const unsigned long long sourceIsWider = (unsigned long long)sourceWidth * (unsigned long long)targetHeight;
    const unsigned long long targetIsWider = (unsigned long long)targetWidth * (unsigned long long)sourceHeight;
    if (sourceIsWider == targetIsWider) {
        return fit;
    }

    if (sourceIsWider > targetIsWider) {
        // The source is the wider of the two: full width, bars above and below.
        fit.width = targetWidth;
        fit.height = (NSUInteger)(((unsigned long long)targetWidth * (unsigned long long)sourceHeight) /
                                 (unsigned long long)sourceWidth);
        if (fit.height == 0) {
            fit.height = 1;
        }
        fit.originY = (targetHeight - fit.height) / 2;
    } else {
        // The target is the wider of the two: full height, bars left and right.
        fit.height = targetHeight;
        fit.width = (NSUInteger)(((unsigned long long)targetHeight * (unsigned long long)sourceWidth) /
                                (unsigned long long)sourceHeight);
        if (fit.width == 0) {
            fit.width = 1;
        }
        fit.originX = (targetWidth - fit.width) / 2;
    }
    return fit;
}

/// The geometry the blit will be handed for one content rectangle.
///
/// It exists as a function of its own so a check can run the answer rather than read
/// it back out of a method body: the rectangle and the viewport are two names for one
/// decision, and the failure mode worth fearing is the two of them disagreeing.
static MTLViewport MLViewportForContent(MLContentRect content)
{
    const MTLViewport viewport = {
        .originX = (double)content.originX,
        .originY = (double)content.originY,
        .width = (double)content.width,
        .height = (double)content.height,
        .znear = 0.0,
        .zfar = 1.0,
    };
    return viewport;
}

#import "MLFramePacer.h"
// Counts events in a receive interval, including work for frames queued before it.
typedef struct {
    uint32_t vtOutputs, drawPosts, drawCalls, stagingWaits;
    uint32_t srWaits, sourceBypasses, gpuBusy, drawableMisses;
    uint32_t nativeBackpressure, sampleFailures, encodeFailures;
} MLSubmitProgress;

@implementation VideoDecoderRenderer {
    OSView *_view;

    // AVSampleBufferDisplayLayer (Legacy)
    AVSampleBufferDisplayLayer* displayLayer;
    RendererLayerContainer *layerContainer;

    // Metal (Modern)
    MTKView *_metalView;
    id<MTLDevice> _device;
    id<MTLCommandQueue> _commandQueue;
    CVMetalTextureCacheRef _textureCache;
    id _spatialScaler;
    id<MTLTexture> _upscaledTexture;
    id<MTLTexture> _intermediateTexture;
    id<MTLComputePipelineState> _computePipelineState;
    id<MTLRenderPipelineState> _blitRenderPipelineState;
    MTLPixelFormat _blitRenderPipelinePixelFormat;
    CAEDRMetadata *_hdrEDRMetadata;
    CGColorSpaceRef _hdrLinearColorSpace;
    CGColorSpaceRef _hdrTransferColorSpace;
    CGColorSpaceRef _hdrSDROutputColorSpace;
    CGColorSpaceRef _nativeDisplayColorSpace;
    CFDataRef _nativeMasteringDisplayColorVolume;
    CFDataRef _nativeContentLightLevelInfo;

    // Common
    Boolean waitingForSps, waitingForPps, waitingForVps;

    int videoFormat;

    NSData *spsData, *ppsData, *vpsData;
    CMVideoFormatDescriptionRef formatDesc;
    CMVideoFormatDescriptionRef _nativeImageFormatDesc;

    // Serializes installation and draining. Neither the display callback nor VT
    // output takes this lock. Never wait for the main queue while holding it.
    NSObject *_displayLinkLifecycle;
    NSLock *_displayPullLock; // Held through completion of every polled unit.
    CVDisplayLinkRef _displayLink;

    // Leaf lock. Never hold across decoder, GPU, logger or renderer callbacks.
    os_unfair_lock _statsLock;
    VideoStats _videoStats;
    VideoStats _completedVideoStats;
    VideoStats _activeWndVideoStats;
    MLSubmitProgress _submitProgress;
    MLActualPresentationState _actualPresentationState;
    CFTimeInterval _lastActualPresentationLogTime;
    BOOL _actualPresentationZeroSteadyState;
    uint64_t _actualPresentationZeroSinceMs;
    uint64_t _actualPresentationLastDrawableID;
    uint32_t _lastFrameNumber;
    // A stream survives a decoder or layer replacement. Transitions write the
    // generation with both locks held. Readers may hold either lock.
    uint64_t _streamGeneration;
    BOOL _acceptingFrames;
    BOOL _compatibilityPending;
    BOOL _decoderRefreshPending;

    NSString *_runtimeHostKey;
    MLRequestedVideoRendererMode _requestedRendererMode;
    MLActiveVideoRendererMode _activeRendererMode;
    int _upscalingMode;
    MLRequestedVideoEnhancementMode _requestedEnhancementMode;
    MLActiveVideoEnhancementEngine _activeEnhancementEngine;
    MLActiveVideoEnhancementEngine _lastLoggedEnhancementEngine;
    MLRequestedVideoFrameInterpolationMode _requestedFrameInterpolationMode;
    MLActiveVideoFrameInterpolationEngine _activeFrameInterpolationEngine;
    MLActiveVideoFrameInterpolationEngine _lastLoggedFrameInterpolationEngine;
    // The session and both generations are snapshotted together under @synchronized(self).
    VTDecompressionSessionRef _decompressionSession;
    uint64_t _decoderGeneration;
    CVImageBufferRef _currentFrame;
    CMTime _currentFramePresentationTimeStamp;
    uint64_t _currentFrameEnqueueTimeMs;
    uint32_t _currentFrameNumber;
    uint64_t _currentFrameSequence;
    uint64_t _lastPresentedFrameSequence;
    uint64_t _waitingForEnhancedSourceSequence;
    id _frameProcessor;
    id _frameProcessorConfiguration;
    CVPixelBufferPoolRef _frameProcessorOutputPool;
    MLActiveVideoEnhancementEngine _frameProcessorEngine;
    NSInteger _frameProcessorInputWidth;
    NSInteger _frameProcessorInputHeight;
    float _frameProcessorScaleFactor;
    BOOL _enhancementWarmupInFlight;
    NSUInteger _enhancementWarmupGeneration;
    NSInteger _enhancementWarmupWidth;
    NSInteger _enhancementWarmupHeight;
    float _enhancementWarmupScaleFactor;
    MLActiveVideoEnhancementEngine _enhancementWarmupEngine;
    CVImageBufferRef _previousEnhancedSourceFrame;
    CVImageBufferRef _previousEnhancedOutputFrame;
    id _frameInterpolationProcessor;
    id _frameInterpolationConfiguration;
    CVPixelBufferPoolRef _frameInterpolationOutputPool;
    NSInteger _frameInterpolationInputWidth;
    NSInteger _frameInterpolationInputHeight;
    OSType _frameInterpolationSourcePixelFormat;
    // The source format the running configuration refused, remembered so a stream that
    // cannot be interpolated is refused once instead of once per frame. Zero means the
    // question has not been asked and answered.
    OSType _frameInterpolationRefusedSourcePixelFormat;
    dispatch_queue_t _vtWarmupQueue;
    dispatch_queue_t _vtEnhancementQueue;
    dispatch_queue_t _vtInterpolationQueue;
    NSUInteger _interpolationProcessGeneration;
    BOOL _interpolationProcessInFlight;
    uint32_t _interpolationOverloadStrikes;
    BOOL _interpolationSuspended;
    // Cooldown probe state: when the interpolation breaker last paused us and how
    // long to wait before the next single-frame retry. Both reset with the breaker.
    uint64_t _interpolationSuspendedSinceMs;
    uint64_t _interpolationProbeBackoffMs;
    uint64_t _lastInterpolationTimingProbeMs;
    uint64_t _interpolationStagingStartedAtMs;
    uint64_t _interpolationStagingBudgetMs;
    // Exponential mean of finished VTLLFI calls in ms. The staging deadline is
    // raised to meet it (bounded), so a lawful engine is refused by measurement
    // rather than by a display-period guess. It survives the breaker: a paused
    // engine should re-test under the same honest window, and it resets with the
    // processor configuration that produced the measurement.
    uint64_t _interpolationCallEmaMs;
    // The cost gate flipped Off/On at frame rate on the field session: the measured cost
    // sat on the 36 FPS source's interval-jitter boundary, and one stale reading re-lit
    // the engine every 48 ms. After an Off, the first On therefore needs the fresh probe's
    // own verdict, and this pair remembers when the gate left and whether the probe that
    // followed it already ran.
    uint64_t _interpolationGateOffSinceMs;
    BOOL _interpolationGateOffFreshProbe;
    // The re-arm window is anchored to the probe's own completion, not to the Off: a window
    // that closes before its anchor probe has finished never sees a fresh verdict at all,
    // which is how the cold-start session pinned a pre-measurement ema and starved the
    // re-arm for a ten minute session. Zero means "the Off is out and no probe has finished".
    uint64_t _interpolationGateOffProbeMs;
    BOOL _interpolationGateOffLogged;
    NSUInteger _enhancementProcessGeneration;
    BOOL _enhancementProcessInFlight;
    CVImageBufferRef _enhancementTaskSourceFrame; // borrowed from the retained task
    uint64_t _enhancementTaskSequence;
    uint64_t _enhancementTaskStartedAtMs;
    uint64_t _enhancementFailedSequence;
    uint64_t _enhancementFailedInterpolatedSequence;
    uint32_t _enhancementOverloadStrikes;
    BOOL _enhancementSuspended;
    // Cooldown probe state, mirroring the interpolation breaker above.
    uint64_t _enhancementSuspendedWhenMs;
    uint64_t _enhancementProbeBackoffMs;
    CVImageBufferRef _enhancementResultFrame;
    CVImageBufferRef _enhancementResultSourceFrame;
    uint64_t _enhancementResultSequence;
    CMTime _previousEnhancedPresentationTimeStamp;

    BOOL _frameInterpolationForceAdmission;
    MLFramePacer *_pacer;
    BOOL _frameInterpolationCadenceForced;
    BOOL _cadenceSnapLogged;
    BOOL _frameInterpolationWarmupInFlight;
    NSUInteger _frameInterpolationWarmupGeneration;
    NSInteger _frameInterpolationWarmupWidth;
    NSInteger _frameInterpolationWarmupHeight;
    NSInteger _frameInterpolationNoSlotWidth;
    NSInteger _frameInterpolationNoSlotHeight;
    CVImageBufferRef _previousInterpolationSourceFrame;
    CMTime _previousInterpolationSourcePresentationTimeStamp;
    CVImageBufferRef _pendingInterpolatedFrame;
    CMTime _pendingInterpolatedPresentationTimeStamp;
    uint64_t _pendingInterpolatedEnqueueTimeMs;
    uint32_t _pendingInterpolatedFrameNumber;
    uint64_t _pendingInterpolatedForSourceSequence;
    BOOL _pendingInterpolatedPresented;
    uint64_t _deferredCurrentSourceSequence;
    uint64_t _interpolationStagingSequence;
    double _lastDisplayRefreshRate;
    // The measured source frame rate, one-second windows blended into an EMA. The
    // negotiated frame rate is an agreement; this is what the host actually produced.
    // Updated only while the interpolation engine is active, where the cadence answer
    // can read it.
    double _measuredSourceFpsEma;
    double _lastLoggedMeasuredSourceFps;
    // The measured interpolation output rate, same window blend as the source. The snap's
    // production answer used to assume one interpolated frame per source frame; the field
    // session measured a ~50% interpolation success rate, so that assumption overshot the
    // real production and the hold grid outran the frames it was supposed to pace.
    double _measuredInterpolatedFpsEma;
    double _lastLoggedMeasuredInterpolatedFps;
    // The whole-refresh answer the last cadence decision produced for queue sizing.
    long long _activeCadenceRefreshesPerFrame;
    // The hold the last present asked the window server for, in printed milliseconds, and the frame
    // rate it was computed for. Both exist so the answer is logged when it changes and not
    // once per frame: a cadence claim that never appears in the log is a claim nobody can
    // check against a subjective report of a real session.
    int64_t _lastLoggedPresentationHoldMs;
    BOOL _lastSoftHoldLogLogged;
    NSInteger _lastLoggedPresentationHoldFps;

    // Stats helpers
    uint64_t _lastFrameReceiveTimeMs;
    unsigned int _lastFramePresentationTimeMs;
    float _jitterMsEstimate;
    uint16_t _renderIntervalSamples[kMLRenderIntervalSampleCapacity];
    NSUInteger _renderIntervalSampleCount;
    NSUInteger _renderIntervalSampleIndex;
    uint64_t _lastRenderedSampleTimeMs;
    uint64_t _lastDequeuedFrameMs;
    uint64_t _lastIdleLogMs;
    NSUInteger _remainingDequeuedFrameLogCount;
    NSInteger _framePacingMode;
    NSInteger _smoothnessLatencyMode;
    NSInteger _timingBufferLevel;
    BOOL _timingEnableVsync;
    BOOL _timingPrioritizeResponsiveness;
    BOOL _timingCompatibilityMode;
    BOOL _timingSdrCompatibilityWorkaround;
    NSInteger _lastLoggedPendingTarget;
    MLDisplaySyncMode _displaySyncMode;
    NSInteger _frameQueueTargetOverride;
    NSInteger _timingResponsivenessBias;
    MLAllowDrawableTimeoutMode _allowDrawableTimeoutMode;
    BOOL _enableHdr;
    NSInteger _hdrTransferFunctionPreference;
    MLHDRMetadataSourceMode _hdrMetadataSourceMode;
    MLHDRClientDisplayProfileMode _hdrClientDisplayProfileMode;
    MLHDRHLGViewingEnvironment _hdrHlgViewingEnvironment;
    MLHDREDRStrategy _hdrEdrStrategy;
    MLHDRToneMappingPolicy _hdrToneMappingPolicy;
    BOOL _hdrBrightnessOverrideEnabled;
    MLHDRTransferMode _hdrTransferMode;
    float _hdrOpticalOutputScale;
    float _hdrMinLuminance;
    float _hdrMaxLuminance;
    float _hdrMaxAverageLuminance;
    BOOL _hdrOutputUsesEDR;
    BOOL _hdrToneMapToSDR;
    BOOL _hdrUsesTransferMetadataPresentation;
    float _hdrDisplayHeadroom;
    BOOL _preparedHDRDisplayStateValid;
    BOOL _preparedHDRDisplayHasEDRHeadroom;
    BOOL _preparedHDRDisplaySupportsEDRPresentation;
    CGDirectDisplayID _preparedHDRDisplayID;
    BOOL _metalDrawScheduled;
    uint64_t _metalDrawScheduledMs;
    uint64_t _metalDrawRequestGeneration;
    uint64_t _metalDrawWatchdogLoggedGeneration;
    NSUInteger _lastLoggedDrawableWidth;
    NSUInteger _lastLoggedDrawableHeight;
    OSType _lastLoggedDecodedPixelFormat;
    size_t _lastLoggedDecodedPlaneCount;
    uint64_t _lastNativeDisplayBackpressureLogMs;
    NSUInteger _nativeDisplayBackpressureCount;
    uint64_t _nativeDisplayBackpressureWindowStartMs;
    NSUInteger _nativeDisplayBackpressureBurstCount;
    BOOL _nativeFallbackScheduled;
    uint64_t _rendererStartTimeMs;
    uint64_t _enhancedStartupPacingUntilMs;
    NSUInteger _enhancedStartupPresentedFrameCount;
    BOOL _didLogEnhancedStartupPacing;
    NSUInteger _metalInflightLimit;
    uint64_t _lastDrawableUnavailableLogMs;
    NSUInteger _drawableUnavailableCount;
    uint64_t _lastInflightBackpressureLogMs;
    NSUInteger _inflightBackpressureCount;
    dispatch_semaphore_t _metalInflightSemaphore;
}

@synthesize videoFormat;

- (BOOL)reinitializeDisplayLayer
{
    // Keep the previous path intact if a replacement cannot be built.
    if (!_view) return NO;
    RendererLayerContainer *replacement = [[RendererLayerContainer alloc] init];
    if (![replacement.layer isKindOfClass:[AVSampleBufferDisplayLayer class]]) return NO;
    if (displayLayer != nil) {
        [displayLayer flushAndRemoveImage];
    }

    if (_nativeImageFormatDesc != NULL) {
        CFRelease(_nativeImageFormatDesc);
        _nativeImageFormatDesc = NULL;
    }

    if (_metalView) {
        _metalView.delegate = nil;
        [_metalView removeFromSuperview];
        _metalView = nil;
    }

    [layerContainer removeFromSuperview];
    layerContainer = replacement;
    layerContainer.frame = _view.bounds;
    layerContainer.autoresizingMask = UIViewAutoresizingFlexibleHeight | UIViewAutoresizingFlexibleWidth;
    [_view addSubview:layerContainer];

    displayLayer = (AVSampleBufferDisplayLayer *)layerContainer.layer;
    displayLayer.backgroundColor = [OSColor blackColor].CGColor;
    displayLayer.videoGravity = AVLayerVideoGravityResizeAspect;
    displayLayer.opaque = YES;
    [self prepareNativePresentationResources];
    // A layer replacement retires pending images, but must not discard the
    // compressed format being used for the first compatibility sample.
    _decoderGeneration++;
    return YES;
}

static CGDirectDisplayID getDisplayID(NSScreen* screen)
{
    NSNumber *screenNumber = [screen deviceDescription][@"NSScreenNumber"];
    return [screenNumber unsignedIntValue];
}

- (id)initWithView:(OSView *)view
{
    self = [super init];

    _view = view;
    [self resetVideoParameterSetState];
    _device = MLSharedMetalDevice();
    if (_device != nil) {
        MLPrewarmSharedMetalPipelines();
    }
    _vtWarmupQueue = dispatch_queue_create("std.skyhua.moonlight.video.vt-warmup", DISPATCH_QUEUE_SERIAL);
    _vtEnhancementQueue = dispatch_queue_create("std.skyhua.moonlight.video.vt-enhancement", DISPATCH_QUEUE_SERIAL);
    _vtInterpolationQueue = dispatch_queue_create("std.skyhua.moonlight.video.vt-interpolation", DISPATCH_QUEUE_SERIAL);

    _displayLinkLifecycle = [NSObject new];
    _displayPullLock = [NSLock new];
    _statsLock = OS_UNFAIR_LOCK_INIT;
    _pacer = [[MLFramePacer alloc] initWithDelegate:(id<MLFramePacerDelegate>)self];
    _bandwidthTracker = [[MLBandwidthTracker alloc] initWithWindowSeconds:10 bucketIntervalMs:250];

    return self;
}

- (void)prewarmPresentationForStreamConfig:(StreamConfiguration *)streamConfig
{
    if (streamConfig == nil) {
        return;
    }

    void (^warmBlock)(void) = ^{
        @synchronized(self->_displayLinkLifecycle) {
            // A late prewarm must not reconfigure a started or stopped stream.
            if (self->_streamGeneration != 0) return;
            uint64_t warmStartMs = LiGetMillis();
            if (![self setupWithVideoFormat:0
                             frameRate:streamConfig.frameRate
                         upscalingMode:streamConfig.upscalingMode
                          streamConfig:streamConfig]) return;
            Log(LOG_I, @"[video] Presentation prewarm finished in %llums requested=%@ active=%@ hdr=%d",
                (unsigned long long)(LiGetMillis() - warmStartMs),
                [self requestedRendererModeName:self->_requestedRendererMode],
                [self activeRendererModeName:self->_activeRendererMode],
                streamConfig.enableHdr ? 1 : 0);

            if (self->_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
                !self->_enableHdr &&
                streamConfig.width > 0 &&
                streamConfig.height > 0 &&
                self->_metalView != nil &&
                self->_metalView.drawableSize.width > 0.0 &&
                self->_metalView.drawableSize.height > 0.0) {
                // The same rectangle the first real frame will draw into, so a session
                // warmed here is a session the first frame can use. Warming the drawable
                // size and presenting into a smaller one spends the warmup on nothing.
                const MLContentRect prewarmContent =
                    MLContentRectForSource((NSUInteger)streamConfig.width,
                                           (NSUInteger)streamConfig.height,
                                           (NSUInteger)llround(self->_metalView.drawableSize.width),
                                           (NSUInteger)llround(self->_metalView.drawableSize.height));
                float prewarmScaleFactor = 1.0f;
                NSString *prewarmReason = nil;
                MLActiveVideoEnhancementEngine prewarmEngine =
                    [self resolveEnhancementEngineForSourceWidth:streamConfig.width
                                                    sourceHeight:streamConfig.height
                                                     targetWidth:prewarmContent.width
                                                    targetHeight:prewarmContent.height
                                                     scaleFactor:&prewarmScaleFactor
                                                          reason:&prewarmReason
                                                          report:NULL];
                if (prewarmEngine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution ||
                    prewarmEngine == MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
                    [self requestEnhancementWarmupForEngine:prewarmEngine
                                                sourceWidth:streamConfig.width
                                               sourceHeight:streamConfig.height
                                                scaleFactor:prewarmScaleFactor];
                }
            }

            if (self->_requestedFrameInterpolationMode == MLRequestedVideoFrameInterpolationModeVTLowLatency &&
                self->_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
                !self->_enableHdr) {
                [self requestFrameInterpolationWarmupForStreamWidth:streamConfig.width
                                                       streamHeight:streamConfig.height];
            }
        }
    };

    if ([NSThread isMainThread]) {
        warmBlock();
    } else {
        // TODO: dispatch_sync on the main queue can deadlock if the main thread
        // is blocked by an external caller. Kept synchronous so warmup completes
        // before start() proceeds; revisit if deadlocks are observed.
        dispatch_sync(dispatch_get_main_queue(), warmBlock);
    }
}

- (void)resetVideoParameterSetState
{
    waitingForSps = true;
    spsData = nil;
    waitingForPps = true;
    ppsData = nil;
    waitingForVps = true;
    vpsData = nil;
}

- (BOOL)usesDecompressionSession
{
    return _activeRendererMode == MLActiveVideoRendererModeEnhanced ||
           _activeRendererMode == MLActiveVideoRendererModeNative;
}

- (NSString *)requestedRendererModeName:(MLRequestedVideoRendererMode)mode
{
    switch (mode) {
        case MLRequestedVideoRendererModeAuto:
            return @"Auto";
        case MLRequestedVideoRendererModeEnhanced:
            return @"Enhanced";
        case MLRequestedVideoRendererModeNative:
            return @"Native";
        case MLRequestedVideoRendererModeCompatibility:
            return @"Compatibility";
    }
}

- (NSString *)activeRendererModeName:(MLActiveVideoRendererMode)mode
{
    switch (mode) {
        case MLActiveVideoRendererModeEnhanced:
            return @"Enhanced";
        case MLActiveVideoRendererModeNative:
            return @"Native";
        case MLActiveVideoRendererModeCompatibility:
            return @"Compatibility";
        case MLActiveVideoRendererModeUnknown:
        default:
            return @"Unknown";
    }
}

// Detach under the renderer monitor. VT invalidation may wait for an output
// handler that is itself entering this monitor, so always invalidate outside.
- (VTDecompressionSessionRef)detachDecoder CF_RETURNS_RETAINED
{
    _decoderGeneration++;
    VTDecompressionSessionRef session = _decompressionSession;
    _decompressionSession = NULL;
    return session;
}

static void MLRetireDecoder(VTDecompressionSessionRef session CF_CONSUMED)
{
    if (!session) return;
    VTDecompressionSessionInvalidate(session);
    CFRelease(session);
}

// Detach before waiting. A pull already admitted can finish on the original
// depacketizer, while a later callback will reject the detached link. Do not
// rely on CVDisplayLinkStop to synchronously drain a running callback.
- (void)drainDisplayLink
{
    CVDisplayLinkRef link;
    @synchronized(self) {
        link = _displayLink;
        _displayLink = NULL;
    }
    if (link) {
        CVDisplayLinkStop(link);
        [_displayPullLock lock];
        [_displayPullLock unlock];
        CVDisplayLinkRelease(link);
    }
}

- (uint64_t)retireVideoStream
{
    @synchronized(_displayLinkLifecycle) {
        VTDecompressionSessionRef session;
        CMVideoFormatDescriptionRef description;
        uint64_t generation;
        @synchronized(self) {
            _acceptingFrames = NO;
            _compatibilityPending = NO;
            _decoderRefreshPending = NO;
            os_unfair_lock_lock(&_statsLock);
            generation = ++_streamGeneration;
            os_unfair_lock_unlock(&_statsLock);
            session = [self detachDecoder];
            description = formatDesc;
            formatDesc = NULL;
            [self resetVideoParameterSetState];
            [self clearCurrentFrame];
        }
        [self drainDisplayLink];
        MLRetireDecoder(session);
        if (description) CFRelease(description);
        return generation;
    }
}

- (void)clearCurrentFrame
{
    @synchronized(self) {
        MLActualPresentationReset(&_actualPresentationState);
        _metalDrawScheduled = NO;
        _metalDrawRequestGeneration++;
        _actualPresentationZeroSteadyState = NO;
        _actualPresentationZeroSinceMs = 0;
        _actualPresentationLastDrawableID = 0;
        _lastActualPresentationLogTime = 0.0;
        if (_currentFrame) {
            CVBufferRelease(_currentFrame);
            _currentFrame = NULL;
        }
        _currentFramePresentationTimeStamp = kCMTimeInvalid;
        _currentFrameEnqueueTimeMs = 0;
        _currentFrameNumber = 0;
        _currentFrameSequence = 0;
        _lastPresentedFrameSequence = 0;
        _waitingForEnhancedSourceSequence = 0;
        _deferredCurrentSourceSequence = 0;
        _interpolationStagingSequence = 0;
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
            _previousInterpolationSourceFrame = NULL;
        }
    }
}

- (NSDictionary<NSString *, NSNumber *> *)actualPresentationMetrics
{
    @synchronized(self) {
        MLActualPresentationReading reading = MLActualPresentationRead(&_actualPresentationState, CACurrentMediaTime());
        return @{ @"available": @(reading.available), @"samples": @(reading.count),
                  @"fps": @(reading.fps), @"frameP95Ms": @(reading.frameP95Ms),
                  @"waitAvailable": @(reading.waitAvailable), @"waitP95Ms": @(reading.waitP95Ms),
                  @"presented": @(_actualPresentationState.presented),
                  @"interpolated": @(_actualPresentationState.interpolated),
                  @"scaled": @(_actualPresentationState.scaled),
                  @"unpresentedCallbacks": @(_actualPresentationState.unpresented),
                  @"invalidCallbacks": @(_actualPresentationState.invalid) };
    }
}

- (void)recordActualDrawableTime:(CFTimeInterval)time
                    submittedAt:(CFTimeInterval)submittedAt
                     generation:(uint64_t)generation
                 drawableID:(uint64_t)drawableID
                   interpolated:(BOOL)interpolated
                         scaled:(BOOL)scaled
{
    @synchronized(self) {
        if (generation != _actualPresentationState.generation) return;
        // The drawable identity travels with the callback and lands inside the
        // same lock, after the generation check: an older stream's completion
        // cannot stamp the current session's diagnostics.
        _actualPresentationLastDrawableID = drawableID;
        MLActualPresentationRecord(&_actualPresentationState, generation, time, submittedAt, interpolated, scaled);
        CFTimeInterval now = CACurrentMediaTime();
        if (now - _lastActualPresentationLogTime < 1.0) return;
        MLActualPresentationReading reading = MLActualPresentationRead(&_actualPresentationState, now);
        _lastActualPresentationLogTime = now;
        if (!reading.available) {
            // An all-zero steady state (frames shown while CAMetalLayer stops
            // stamping presentedTime, e.g. the app is not the active one) used
            // to log one line per second. Log the transition once with
            // disambiguating context, then only a per-minute heartbeat.
            uint64_t nowMs = LiGetMillis();
            if (!_actualPresentationZeroSteadyState) {
                _actualPresentationZeroSteadyState = YES;
                _actualPresentationZeroSinceMs = nowMs;
                Log(LOG_W, @"[video] Actual drawable presentation went all-zero: appActive=%d drawableID=%llu unpresented=%llu presented=%llu (CAMetalLayer stopped stamping while the stream continues)",
                    (int)[NSApp isActive],
                    (unsigned long long)_actualPresentationLastDrawableID,
                    (unsigned long long)_actualPresentationState.unpresented,
                    (unsigned long long)_actualPresentationState.presented);
            } else if (nowMs - (nowMs / 60000) * 60000 < 1000) {
                Log(LOG_I, @"[video] Actual drawable presentation still all-zero: unpresented=%llu for %llums appActive=%d",
                    (unsigned long long)_actualPresentationState.unpresented,
                    (unsigned long long)(nowMs - _actualPresentationZeroSinceMs),
                    (int)[NSApp isActive]);
            }
            return;
        }
        _actualPresentationZeroSteadyState = NO;
        Log(LOG_I, @"[video] Actual drawable present fps=%.2f frameP95=%.3fms submitWaitP95=%.3fms waitAvailable=%d samples=%lu source=%llu interpolated=%llu scaled=%llu",
            reading.fps, reading.frameP95Ms, reading.waitP95Ms, reading.waitAvailable,
            (unsigned long)reading.count,
            (unsigned long long)(_actualPresentationState.presented - _actualPresentationState.interpolated),
            (unsigned long long)_actualPresentationState.interpolated,
            (unsigned long long)_actualPresentationState.scaled);
    }
}

// Consistent copy of the last closed window. Both writers hold _statsLock, so
// readers must take it too: the snapshot struct is larger than one atomic word.
- (VideoStats)completedVideoStats
{
    os_unfair_lock_lock(&_statsLock);
    VideoStats stats = _completedVideoStats;
    os_unfair_lock_unlock(&_statsLock);
    return stats;
}

- (VideoStats)videoStats
{
    uint16_t samples[kMLRenderIntervalSampleCapacity];
    os_unfair_lock_lock(&_statsLock);
    VideoStats stats = _videoStats;
    NSUInteger count = _renderIntervalSampleCount;
    memcpy(samples, _renderIntervalSamples, count * sizeof(*samples));
    os_unfair_lock_unlock(&_statsLock);
    stats.renderedFpsOnePercentLow = MLComputeRenderedOnePercentLowFps(samples, count);
    return stats;
}

// Caller owns _statsLock. Keep interval sorting off the frame submission path.
- (void)recordRenderedFrameSampleAtTimeMs:(uint64_t)renderSampleNowMs
                            enqueueTimeMs:(uint64_t)enqueueTimeMs
{
    if (_lastRenderedSampleTimeMs != 0 && renderSampleNowMs > _lastRenderedSampleTimeMs) {
        uint64_t frameIntervalMs = renderSampleNowMs - _lastRenderedSampleTimeMs;
        if (frameIntervalMs > UINT16_MAX) {
            frameIntervalMs = UINT16_MAX;
        }
        _renderIntervalSamples[_renderIntervalSampleIndex] = (uint16_t)frameIntervalMs;
        _renderIntervalSampleIndex = (_renderIntervalSampleIndex + 1) % kMLRenderIntervalSampleCapacity;
        if (_renderIntervalSampleCount < kMLRenderIntervalSampleCapacity) {
            _renderIntervalSampleCount++;
        }
    }
    _lastRenderedSampleTimeMs = renderSampleNowMs;

    _activeWndVideoStats.renderedFrames++;
    if (enqueueTimeMs != 0 && renderSampleNowMs >= enqueueTimeMs) {
        _activeWndVideoStats.totalRenderTime += renderSampleNowMs - enqueueTimeMs;
    }

    VideoStats snapshotStats = _activeWndVideoStats;
    snapshotStats.jitterMs = _jitterMsEstimate;
    snapshotStats.lastUpdatedTimestamp = renderSampleNowMs;
    _videoStats = snapshotStats;
}

- (void)releasePreviousEnhancedFrames
{
    if (_previousEnhancedSourceFrame) {
        CVBufferRelease(_previousEnhancedSourceFrame);
        _previousEnhancedSourceFrame = NULL;
    }
    if (_previousEnhancedOutputFrame) {
        CVBufferRelease(_previousEnhancedOutputFrame);
        _previousEnhancedOutputFrame = NULL;
    }
}

- (void)releaseFrameInterpolationFrames
{
    @synchronized(self) {
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
            _previousInterpolationSourceFrame = NULL;
        }
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        _deferredCurrentSourceSequence = 0;
        _interpolationStagingSequence = 0;
    }
}

- (void)teardownEnhancementProcessor
{
    @synchronized(self) {
        _enhancementWarmupGeneration += 1;
        _enhancementProcessGeneration += 1;
        _enhancementWarmupInFlight = NO;
        _enhancementWarmupWidth = 0;
        _enhancementWarmupHeight = 0;
        _enhancementWarmupScaleFactor = 0.0f;
        _enhancementWarmupEngine = MLActiveVideoEnhancementEngineNone;
        // Retire on the processing queue, behind any task using this session.
        // Neither mode changes nor stop may endSession underneath processWithParameters.
        id retiredProcessor = _frameProcessor;
        _frameProcessor = nil;
        if (retiredProcessor != nil) {
            dispatch_async(_vtEnhancementQueue, ^{
                if ([retiredProcessor respondsToSelector:@selector(endSession)]) [retiredProcessor endSession];
            });
        }
        _frameProcessorConfiguration = nil;
        _frameProcessorEngine = MLActiveVideoEnhancementEngineNone;
        _frameProcessorInputWidth = 0;
        _frameProcessorInputHeight = 0;
        _frameProcessorScaleFactor = 0.0f;
        if (_frameProcessorOutputPool != NULL) {
            CFRelease(_frameProcessorOutputPool);
            _frameProcessorOutputPool = NULL;
        }
        if (_enhancementResultFrame) CVBufferRelease(_enhancementResultFrame);
        if (_enhancementResultSourceFrame) CVBufferRelease(_enhancementResultSourceFrame);
        _enhancementResultFrame = NULL;
        _enhancementResultSourceFrame = NULL;
        _enhancementResultSequence = 0;
        _enhancementFailedSequence = 0;
        _enhancementFailedInterpolatedSequence = 0;
        _enhancementOverloadStrikes = 0;
        _enhancementSuspended = NO;
        _enhancementSuspendedWhenMs = 0;
        _enhancementProbeBackoffMs = 0;
        // Do not clear the single-flight slot here. Its old task still owns it
        // until the queued completion releases its retained input and pool.
        [self releasePreviousEnhancedFrames];
        _previousEnhancedPresentationTimeStamp = kCMTimeInvalid;
        _activeEnhancementEngine = MLActiveVideoEnhancementEngineNone;
        _lastLoggedEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    }
    [self publishVideoEnhancementRuntimeStatusSummary:MLVideoEnhancementEngineName(MLActiveVideoEnhancementEngineNone)
                                               detail:@"Video Enhancement Runtime Detail Off"];
}

- (void)teardownFrameInterpolationProcessor
{
    @synchronized(self) {
        _interpolationProcessGeneration += 1;
        _interpolationOverloadStrikes = 0;
        _interpolationSuspended = NO;
        _interpolationSuspendedSinceMs = 0;
        _interpolationProbeBackoffMs = 0;
        _lastInterpolationTimingProbeMs = 0;
        _interpolationCallEmaMs = 0;
        _frameInterpolationWarmupGeneration += 1;
        _frameInterpolationWarmupInFlight = NO;
        _frameInterpolationWarmupWidth = 0;
        _frameInterpolationWarmupHeight = 0;
        id retiredProcessor = _frameInterpolationProcessor;
        _frameInterpolationProcessor = nil;
        if (retiredProcessor != nil) {
            dispatch_async(_vtInterpolationQueue, ^{
                if ([retiredProcessor respondsToSelector:@selector(endSession)]) [retiredProcessor endSession];
            });
        }
        // The task, not teardown, releases the single-flight slot and retained snapshots.
        _frameInterpolationConfiguration = nil;
        _frameInterpolationInputWidth = 0;
        _frameInterpolationInputHeight = 0;
        _frameInterpolationSourcePixelFormat = 0;
        _frameInterpolationRefusedSourcePixelFormat = 0;
        _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
        _lastLoggedFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
        [self publishVideoFrameInterpolationRuntimeStatusSummary:MLVideoFrameInterpolationEngineName(MLActiveVideoFrameInterpolationEngineNone)
                                                          detail:[self runtimeDetailKeyForFrameInterpolationReport:MLVideoFrameInterpolationReportDisabled]];
        [self publishVideoCadenceRuntimeReadoutStopped];

        if (_frameInterpolationOutputPool != NULL) {
            CFRelease(_frameInterpolationOutputPool);
            _frameInterpolationOutputPool = NULL;
        }

        [self releaseFrameInterpolationFrames];
    }
}

- (void)teardownHDRPresentationResources
{
    _hdrEDRMetadata = nil;
    _hdrOutputUsesEDR = NO;
    _hdrToneMapToSDR = NO;
    _hdrUsesTransferMetadataPresentation = NO;
    _hdrDisplayHeadroom = 1.0f;
    _preparedHDRDisplayStateValid = NO;
    _preparedHDRDisplayHasEDRHeadroom = NO;
    _preparedHDRDisplaySupportsEDRPresentation = NO;
    _preparedHDRDisplayID = 0;
    if (_hdrLinearColorSpace != NULL) {
        CGColorSpaceRelease(_hdrLinearColorSpace);
        _hdrLinearColorSpace = NULL;
    }
    if (_hdrTransferColorSpace != NULL) {
        CGColorSpaceRelease(_hdrTransferColorSpace);
        _hdrTransferColorSpace = NULL;
    }
    if (_hdrSDROutputColorSpace != NULL) {
        CGColorSpaceRelease(_hdrSDROutputColorSpace);
        _hdrSDROutputColorSpace = NULL;
    }
}

- (void)teardownNativePresentationResources
{
    if (_nativeDisplayColorSpace != NULL) {
        CGColorSpaceRelease(_nativeDisplayColorSpace);
        _nativeDisplayColorSpace = NULL;
    }
    if (_nativeMasteringDisplayColorVolume != NULL) {
        CFRelease(_nativeMasteringDisplayColorVolume);
        _nativeMasteringDisplayColorVolume = NULL;
    }
    if (_nativeContentLightLevelInfo != NULL) {
        CFRelease(_nativeContentLightLevelInfo);
        _nativeContentLightLevelInfo = NULL;
    }
    if (_nativeImageFormatDesc != NULL) {
        CFRelease(_nativeImageFormatDesc);
        _nativeImageFormatDesc = NULL;
    }
}

- (void)prepareNativePresentationResources
{
    [self->_pacer stop];
    [self teardownNativePresentationResources];

    _nativeDisplayColorSpace = MLCreateTransferColorSpace(_enableHdr ? _hdrTransferMode : MLHDRTransferModeSDR);
    if (_nativeDisplayColorSpace == NULL && _enableHdr) {
        _nativeDisplayColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2020);
    }
    if (_nativeDisplayColorSpace == NULL) {
        _nativeDisplayColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }

    if (!_enableHdr) {
        return;
    }

    SS_HDR_METADATA hostHdrMetadata;
    BOOL hasHostHdrMetadata = MLGetHostHdrMetadataSnapshot(&hostHdrMetadata);
    float resolvedMinLuminance = _hdrMinLuminance;
    float resolvedMaxLuminance = _hdrMaxLuminance;
    float resolvedMaxAverageLuminance = _hdrMaxAverageLuminance;
    [self copyResolvedHDRStaticMetadataWithHostMetadata:&hostHdrMetadata
                                        hasHostMetadata:hasHostHdrMetadata
                                         displayInfoOut:&_nativeMasteringDisplayColorVolume
                                         contentInfoOut:&_nativeContentLightLevelInfo
                                           minLuminance:&resolvedMinLuminance
                                           maxLuminance:&resolvedMaxLuminance
                                 maxAverageLuminance:&resolvedMaxAverageLuminance];
}

- (void)applyNativePresentationAttachmentsToImageBuffer:(CVImageBufferRef)imageBuffer
{
    if (imageBuffer == NULL) {
        return;
    }

    if (_nativeDisplayColorSpace == NULL) {
        [self prepareNativePresentationResources];
    }

    if (_nativeDisplayColorSpace != NULL) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferCGColorSpaceKey,
                              _nativeDisplayColorSpace,
                              kCVAttachmentMode_ShouldPropagate);
    }

    if (!_enableHdr) {
        return;
    }

    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_2020,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_2020,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(imageBuffer,
                          kCVImageBufferTransferFunctionKey,
                          _hdrTransferMode == MLHDRTransferModeHLG
                            ? kCVImageBufferTransferFunction_ITU_R_2100_HLG
                            : kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ,
                          kCVAttachmentMode_ShouldPropagate);

    if (_nativeMasteringDisplayColorVolume != NULL) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferMasteringDisplayColorVolumeKey,
                              _nativeMasteringDisplayColorVolume,
                              kCVAttachmentMode_ShouldPropagate);
    }
    if (_nativeContentLightLevelInfo != NULL) {
        CVBufferSetAttachment(imageBuffer,
                              kCVImageBufferContentLightLevelInfoKey,
                              _nativeContentLightLevelInfo,
                              kCVAttachmentMode_ShouldPropagate);
    }
}

- (BOOL)prepareHDRPresentationResources
{
    [self teardownHDRPresentationResources];

    if (!_enableHdr) {
        return YES;
    }

    SS_HDR_METADATA hostHdrMetadata;
    BOOL hasHostHdrMetadata = MLGetHostHdrMetadataSnapshot(&hostHdrMetadata);
    CFDataRef resolvedDisplayInfo = NULL;
    CFDataRef resolvedContentInfo = NULL;
    [self copyResolvedHDRStaticMetadataWithHostMetadata:&hostHdrMetadata
                                        hasHostMetadata:hasHostHdrMetadata
                                         displayInfoOut:&resolvedDisplayInfo
                                         contentInfoOut:&resolvedContentInfo
                                           minLuminance:&_hdrMinLuminance
                                           maxLuminance:&_hdrMaxLuminance
                                 maxAverageLuminance:&_hdrMaxAverageLuminance];

    _hdrTransferColorSpace = MLCreateTransferColorSpace(_hdrTransferMode);
    if (_hdrTransferColorSpace == NULL && _enableHdr) {
        _hdrTransferColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_2020);
    }
    if (_hdrTransferColorSpace == NULL) {
        Log(LOG_E, @"[video] Failed to create HDR transfer output colorspace for transfer=%@",
            MLHDRTransferModeName(_hdrTransferMode));
        if (resolvedDisplayInfo != NULL) {
            CFRelease(resolvedDisplayInfo);
        }
        if (resolvedContentInfo != NULL) {
            CFRelease(resolvedContentInfo);
        }
        return NO;
    }

    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat potentialEDR = 1.0;
    CGFloat currentEDR = 1.0;
    CGFloat referenceEDR = 0.0;
    CGDirectDisplayID displayId = screen != nil ? getDisplayID(screen) : 0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            referenceEDR = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
            potentialEDR = currentEDR;
        }
    }

    const BOOL screenHasActiveEDRHeadroom = (currentEDR > 1.05f);
    const BOOL screenSupportsEDRPresentation = (potentialEDR > 1.05f) || (referenceEDR > 0.0f);
    const float targetEDRHeadroom = screenSupportsEDRPresentation
        ? MLResolvedEDRHeadroomForStrategy(_hdrEdrStrategy, (float)currentEDR, (float)potentialEDR)
        : fmaxf((float)currentEDR, 1.0f);
    _hdrDisplayHeadroom = targetEDRHeadroom;
    _preparedHDRDisplayStateValid = YES;
    _preparedHDRDisplayHasEDRHeadroom = screenSupportsEDRPresentation;
    _preparedHDRDisplaySupportsEDRPresentation = screenSupportsEDRPresentation;
    _preparedHDRDisplayID = displayId;

    // Use the display capability, not the currently-active headroom, to decide whether
    // we should build the true EDR presentation path. `currentEDR` only rises after a
    // layer already requests HDR/EDR, so treating it as a capability check traps us in
    // the transfer-only path on HDR displays.
    _hdrOutputUsesEDR = screenSupportsEDRPresentation;
    _hdrUsesTransferMetadataPresentation = NO;
    _hdrToneMapToSDR = !screenSupportsEDRPresentation;

    if (_hdrToneMapToSDR) {
        _hdrSDROutputColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceITUR_709);
        if (_hdrSDROutputColorSpace == NULL) {
            _hdrSDROutputColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        }
        if (_hdrSDROutputColorSpace == NULL) {
            Log(LOG_E, @"[video] Failed to create SDR output colorspace for HDR tone mapping");
            return NO;
        }

        Log(LOG_I, @"[video] Enhanced HDR output is using explicit SDR tone mapping: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@ metadataSource=%ld tonePolicy=%ld",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode),
            (long)_hdrMetadataSourceMode,
            (long)_hdrToneMappingPolicy);
        return YES;
    }

    if (_hdrUsesTransferMetadataPresentation) {
        Log(LOG_I, @"[video] Enhanced HDR output is using transfer-colorspace + metadata presentation: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode));
        return YES;
    }

    if (!_hdrOutputUsesEDR) {
        Log(LOG_I, @"[video] Enhanced HDR output is using transfer-colorspace presentation: screen=%@ potentialEDR=%.2f currentEDR=%.2f referenceEDR=%.2f transfer=%@",
            screen.localizedName ?: @"Unknown",
            potentialEDR,
            currentEDR,
            referenceEDR,
            MLHDRTransferModeName(_hdrTransferMode));
        return YES;
    }

    if (!MLEnhancedHDRPresentationIsSupported()) {
        return NO;
    }

    _hdrLinearColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearITUR_2020);
    if (_hdrLinearColorSpace == NULL) {
        _hdrLinearColorSpace = CGColorSpaceCreateWithName(kCGColorSpaceExtendedLinearDisplayP3);
    }
    if (_hdrLinearColorSpace == NULL) {
        Log(LOG_E, @"[video] Failed to create an HDR-capable linear output colorspace");
        return NO;
    }

    if (_hdrTransferMode == MLHDRTransferModeHLG) {
        if (@available(macOS 10.15, *)) {
            if (@available(macOS 14.0, *)) {
                CFDataRef ambientViewingEnvironment = MLCreateHLGAmbientViewingEnvironmentData(_hdrHlgViewingEnvironment);
                if (ambientViewingEnvironment != NULL) {
                    _hdrEDRMetadata = [CAEDRMetadata HLGMetadataWithAmbientViewingEnvironment:(__bridge NSData *)ambientViewingEnvironment];
                    CFRelease(ambientViewingEnvironment);
                }
            }
            if (_hdrEDRMetadata == nil) {
                _hdrEDRMetadata = CAEDRMetadata.HLGMetadata;
            }
        }
    } else {
        if (@available(macOS 10.15, *)) {
            if (resolvedDisplayInfo != NULL || resolvedContentInfo != NULL) {
                _hdrEDRMetadata = [CAEDRMetadata HDR10MetadataWithDisplayInfo:(__bridge NSData *)resolvedDisplayInfo
                                                                  contentInfo:(__bridge NSData *)resolvedContentInfo
                                                           opticalOutputScale:fmaxf(_hdrOpticalOutputScale, 1.0f)];
            }
            if (_hdrEDRMetadata == nil) {
                _hdrEDRMetadata = [CAEDRMetadata HDR10MetadataWithMinLuminance:fmaxf(_hdrMinLuminance, 0.0f)
                                                                  maxLuminance:fmaxf(_hdrMaxLuminance, 100.0f)
                                                            opticalOutputScale:fmaxf(_hdrOpticalOutputScale, 1.0f)];
            }
        }
    }

    if (resolvedDisplayInfo != NULL) {
        CFRelease(resolvedDisplayInfo);
    }
    if (resolvedContentInfo != NULL) {
        CFRelease(resolvedContentInfo);
    }

    if (_hdrEDRMetadata == nil) {
        Log(LOG_E, @"[video] Failed to create HDR EDR metadata for transfer=%@",
            MLHDRTransferModeName(_hdrTransferMode));
        return NO;
    }

    Log(LOG_I, @"[video] Enhanced HDR EDR presentation armed: transfer=%@ scale=%.2f min=%.4f max=%.2f maxAvg=%.2f targetHeadroom=%.2f currentEDR=%.2f potentialEDR=%.2f referenceEDR=%.2f activeBeforeArm=%d metadataSource=%ld edrStrategy=%ld tonePolicy=%ld",
        MLHDRTransferModeName(_hdrTransferMode),
        _hdrOpticalOutputScale,
        _hdrMinLuminance,
        _hdrMaxLuminance,
        _hdrMaxAverageLuminance,
        _hdrDisplayHeadroom,
        currentEDR,
        potentialEDR,
        referenceEDR,
        screenHasActiveEDRHeadroom ? 1 : 0,
        (long)_hdrMetadataSourceMode,
        (long)_hdrEdrStrategy,
        (long)_hdrToneMappingPolicy);
    return YES;
}

- (BOOL)currentDisplayHasActiveEDRHeadroom
{
    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat currentEDR = 1.0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            currentEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        }
    }

    return currentEDR > 1.05;
}

- (BOOL)currentDisplaySupportsEDRPresentation
{
    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGFloat potentialEDR = 1.0;
    CGFloat referenceEDR = 0.0;
    if (screen != nil) {
        if (@available(macOS 10.15, *)) {
            potentialEDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue;
            referenceEDR = screen.maximumReferenceExtendedDynamicRangeColorComponentValue;
        } else if (@available(macOS 10.11, *)) {
            potentialEDR = screen.maximumExtendedDynamicRangeColorComponentValue;
        }
    }

    return potentialEDR > 1.05 || referenceEDR > 0.0;
}

- (void)applyHDRPresentationStateToMetalLayer:(CAMetalLayer *)metalLayer
{
    if (metalLayer == nil) {
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (_enableHdr && _hdrOutputUsesEDR) {
            metalLayer.preferredDynamicRange = CADynamicRangeHigh;
            metalLayer.contentsHeadroom = MAX(_hdrDisplayHeadroom, 1.0f);
        } else if (_enableHdr && _hdrUsesTransferMetadataPresentation) {
            metalLayer.preferredDynamicRange = CADynamicRangeAutomatic;
            metalLayer.contentsHeadroom = 0.0f;
        } else {
            metalLayer.preferredDynamicRange = CADynamicRangeStandard;
            metalLayer.contentsHeadroom = 0.0f;
        }
    }

    if (@available(macOS 15.0, *)) {
        metalLayer.toneMapMode = (_enableHdr && (_hdrUsesTransferMetadataPresentation || _hdrOutputUsesEDR))
            ? CAToneMapModeIfSupported
            : CAToneMapModeAutomatic;
    }

    if (_enableHdr && _hdrToneMapToSDR) {
        metalLayer.wantsExtendedDynamicRangeContent = NO;
        metalLayer.colorspace = _hdrSDROutputColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    } else if (_enableHdr && _hdrUsesTransferMetadataPresentation) {
        metalLayer.wantsExtendedDynamicRangeContent = NO;
        metalLayer.colorspace = _hdrTransferColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = _hdrEDRMetadata;
        }
    } else if (_enableHdr && _hdrOutputUsesEDR) {
        metalLayer.wantsExtendedDynamicRangeContent = YES;
        metalLayer.colorspace = _hdrLinearColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = _hdrEDRMetadata;
        }
    } else if (_enableHdr) {
        const BOOL nonEDRHLGPresentation = (_hdrTransferMode == MLHDRTransferModeHLG &&
                                            !_preparedHDRDisplayHasEDRHeadroom);
        metalLayer.wantsExtendedDynamicRangeContent = nonEDRHLGPresentation ? NO : YES;
        metalLayer.colorspace = _hdrTransferColorSpace;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    } else {
        metalLayer.wantsExtendedDynamicRangeContent = NO;
        metalLayer.colorspace = nil;
        if (@available(macOS 10.15, *)) {
            metalLayer.EDRMetadata = nil;
        }
    }
}

- (CGSize)updatePreferredEnhancedDrawableSizeForView:(MTKView *)view
                                         sourceWidth:(NSUInteger)sourceWidth
                                        sourceHeight:(NSUInteger)sourceHeight
{
    CGSize currentSize = view.drawableSize;
    CGFloat maxWidth = MAX(currentSize.width, 1.0);
    CGFloat maxHeight = MAX(currentSize.height, 1.0);
    if (!_enableHdr || sourceWidth == 0 || sourceHeight == 0) {
        return CGSizeMake(maxWidth, maxHeight);
    }

    CGFloat scale = MIN(maxWidth / (CGFloat)sourceWidth, maxHeight / (CGFloat)sourceHeight);
    if (!isfinite(scale) || scale <= 0.0) {
        scale = 1.0;
    }
    scale = MIN(scale, 1.0);

    NSUInteger desiredWidth = MAX((NSUInteger)1, (NSUInteger)floor((CGFloat)sourceWidth * scale));
    NSUInteger desiredHeight = MAX((NSUInteger)1, (NSUInteger)floor((CGFloat)sourceHeight * scale));
    CGSize desiredSize = CGSizeMake((CGFloat)desiredWidth, (CGFloat)desiredHeight);

    if (fabs(currentSize.width - desiredSize.width) > 0.5 ||
        fabs(currentSize.height - desiredSize.height) > 0.5) {
        view.drawableSize = desiredSize;
        currentSize = view.drawableSize;
    }

    NSUInteger actualWidth = MAX((NSUInteger)1, (NSUInteger)llround(currentSize.width));
    NSUInteger actualHeight = MAX((NSUInteger)1, (NSUInteger)llround(currentSize.height));
    if (actualWidth != _lastLoggedDrawableWidth || actualHeight != _lastLoggedDrawableHeight) {
        Log(LOG_I, @"[video] Enhanced drawable size=%zux%zu source=%zux%zu view=%0.fx%0.f hdr=%d",
            actualWidth,
            actualHeight,
            sourceWidth,
            sourceHeight,
            maxWidth,
            maxHeight,
            _enableHdr ? 1 : 0);
        _lastLoggedDrawableWidth = actualWidth;
        _lastLoggedDrawableHeight = actualHeight;
    }

    return CGSizeMake((CGFloat)actualWidth, (CGFloat)actualHeight);
}

- (id<MTLTexture>)intermediateTextureForWidth:(NSUInteger)width
                                       height:(NSUInteger)height
                                  pixelFormat:(MTLPixelFormat)pixelFormat
{
    if (_intermediateTexture != nil &&
        _intermediateTexture.width == width &&
        _intermediateTexture.height == height &&
        _intermediateTexture.pixelFormat == pixelFormat) {
        return _intermediateTexture;
    }

    MTLTextureDescriptor *desc =
        [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixelFormat
                                                          width:width
                                                         height:height
                                                      mipmapped:NO];
    desc.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget;
    desc.storageMode = MTLStorageModePrivate;
    _intermediateTexture = [_device newTextureWithDescriptor:desc];
    return _intermediateTexture;
}

- (NSString *)requestedEnhancementModeName:(MLRequestedVideoEnhancementMode)mode
{
    switch (mode) {
        case MLRequestedVideoEnhancementModeAuto:
            return @"Auto";
        case MLRequestedVideoEnhancementModeVTLowLatencySuperResolution:
            return @"VT Low-Latency Super Resolution";
        case MLRequestedVideoEnhancementModeVTQualitySuperResolution:
            return @"VT Quality Super Resolution";
        case MLRequestedVideoEnhancementModeMetalFXQuality:
            return @"MetalFX Spatial (Quality)";
        case MLRequestedVideoEnhancementModeMetalFXPerformance:
            return @"MetalFX Spatial (Performance)";
        case MLRequestedVideoEnhancementModeBasicScaling:
            return @"Basic Scaling";
        case MLRequestedVideoEnhancementModeOff:
        default:
            return @"Off";
    }
}

- (void)logActiveEnhancementEngine:(MLActiveVideoEnhancementEngine)engine
                            reason:(NSString *)reason
                            report:(MLVideoEnhancementReport)report
{
    // The summary and the detail are read as one row, so both are published from the same decision:
    // a line naming a hardware engine above a sentence saying nothing is enabled is exactly what a
    // player would read as a bug in the other half.
    [self publishVideoEnhancementRuntimeStatusSummary:MLVideoEnhancementEngineName(engine)
                                               detail:[self runtimeDetailKeyForEnhancementReport:report]];

    if (_lastLoggedEnhancementEngine == engine) {
        return;
    }

    _lastLoggedEnhancementEngine = engine;
    Log(LOG_I, @"[video] enhancement requested=%@ active=%@ reason=%@",
        [self requestedEnhancementModeName:_requestedEnhancementMode],
        MLVideoEnhancementEngineName(engine),
        reason ?: @"");
}

- (NSString *)requestedFrameInterpolationModeName:(MLRequestedVideoFrameInterpolationMode)mode
{
    switch (mode) {
        case MLRequestedVideoFrameInterpolationModeVTLowLatency:
            return @"VT Low-Latency Frame Interpolation";
        case MLRequestedVideoFrameInterpolationModeOff:
        default:
            return @"Off";
    }
}

- (void)logActiveFrameInterpolationEngine:(MLActiveVideoFrameInterpolationEngine)engine
                                   report:(MLVideoFrameInterpolationReport)report
                                   reason:(NSString *)reason
{
    [self publishVideoFrameInterpolationRuntimeStatusSummary:MLVideoFrameInterpolationEngineName(engine)
                                                      detail:[self runtimeDetailKeyForFrameInterpolationReport:report]];


    if (_lastLoggedFrameInterpolationEngine == engine) {
        return;
    }

    _lastLoggedFrameInterpolationEngine = engine;
    Log(LOG_I, @"[video] frame interpolation requested=%@ active=%@ reason=%@",
        [self requestedFrameInterpolationModeName:_requestedFrameInterpolationMode],
        MLVideoFrameInterpolationEngineName(engine),
        reason ?: @"");
}

- (void)requestEnhancedDrawForGeneration:(uint64_t)generation
{
    uint64_t requestGeneration = 0;

    @synchronized(self) {
        if (!_acceptingFrames || _activeRendererMode != MLActiveVideoRendererModeEnhanced || !_metalView) return;
        if (generation != _actualPresentationState.generation || _metalDrawScheduled) {
            return;
        }
        _metalDrawScheduled = YES;
        _metalDrawScheduledMs = LiGetMillis();
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.drawPosts++;
        os_unfair_lock_unlock(&_statsLock);
        // A new request retires every block already queued for an older one:
        // an expired block that still draws would race the replacement, and a
        // stop in between must not leave a queued draw for the next stream.
        _metalDrawRequestGeneration += 1;
        requestGeneration = _metalDrawRequestGeneration;
    }

    void (^drawBlock)(void) = ^{
        MTKView *view;
        @synchronized(self) {
            if (requestGeneration != self->_metalDrawRequestGeneration) return;
            self->_metalDrawScheduled = NO;
            if (!self->_acceptingFrames || generation != self->_actualPresentationState.generation ||
                self->_activeRendererMode != MLActiveVideoRendererModeEnhanced) return;
            view = self->_metalView;
        }
        // MTKView state is main-thread only. Its delegate checks admission
        // again before touching the renderer or submitting any GPU work.
        if (!view.isPaused) return;
        [view draw];
    };

    if ([NSThread isMainThread]) {
        drawBlock();
        return;
    }

    CFRunLoopRef mainRunLoop = CFRunLoopGetMain();
    if (mainRunLoop != NULL) {
        CFRunLoopPerformBlock(mainRunLoop, kCFRunLoopCommonModes, drawBlock);
        CFRunLoopWakeUp(mainRunLoop);
    } else {
        dispatch_async(dispatch_get_main_queue(), drawBlock);
    }
}

- (void)performWatchdogEnhancedDraw
{
    // Watch for the posted draw block when the main runloop has been busy longer
    // than a frame period (CUA screen capture/AX/paste bursts hold it for
    // seconds; submitted=0 + queueAvg=0 freeze windows). The display-link
    // thread only observes here: MTKView is main-thread UI-actor territory, so
    // the draw itself stays with the main-thread block that the generation
    // check above makes the single authority. One warning per request
    // generation keeps a stuck main thread from logging at refresh rate.
    @synchronized(self) {
        if (!_metalDrawScheduled) {
            return;
        }
        uint64_t requestGeneration = _metalDrawRequestGeneration;
        if (LiGetMillis() - _metalDrawScheduledMs < 100) {
            return;
        }
        if (_metalDrawWatchdogLoggedGeneration == requestGeneration) {
            return;
        }
        _metalDrawWatchdogLoggedGeneration = requestGeneration;
        Log(LOG_W, @"[video] Main-thread draw watchdog: posted draw pending %llums, awaiting main thread",
            (unsigned long long)(LiGetMillis() - _metalDrawScheduledMs));
    }
}

- (void)publishVideoRuntimeStatusSummary:(NSString *)summaryKey
                                  detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

- (void)publishVideoEnhancementRuntimeStatusSummary:(NSString *)summaryKey
                                             detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoEnhancementRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

- (void)publishVideoFrameInterpolationRuntimeStatusSummary:(NSString *)summaryKey
                                                    detail:(NSString *)detailKey
{
    NSString *hostKey = _runtimeHostKey ?: @"__global__";
    [SettingsClass updateVideoFrameInterpolationRuntimeStatusFor:hostKey summaryKey:summaryKey detailKey:detailKey];
}

// The numbers a player has to see to answer "is it actually interpolating, and against what".
// A sentence that says interpolation is running is not a measurement: the reported engine comes
// from the admission, while whether extra frames are reaching the display is only visible in the
// counters. These readings are taken here rather than in the stats overlay because the overlay
// exists only when the player turned it on -- a readout that lived on that path would stop
// updating exactly for the people who never enable it -- and this block is the per-second
// roll-up the counters themselves are computed in, next to the refresh rate the display link
// just measured. The suggested rate is the shared policy's answer for that refresh, so the page
// cannot offer a frame rate this file's admission would then refuse.
- (void)publishVideoCadenceRuntimeReadoutWithSourceFps:(double)sourceFps
                                             outputFps:(double)outputFps
                                        interpolatedFps:(double)interpolatedFps
                                             refreshHz:(double)refreshHz
{
    int suggestedFps = MLInterpolationSuggestedFpsForRefresh(refreshHz);
    [SettingsClass updateVideoCadenceReadoutFor:_runtimeHostKey ?: @"__global__"
                                      sourceFps:sourceFps
                                      outputFps:outputFps
                                interpolatedFps:interpolatedFps
                                      refreshHz:refreshHz
                                   suggestedFps:suggestedFps];
}

// Stopping a stream ends the measurement rather than leaving the last second of it on screen:
// a page that still says "120 FPS interpolated" under a host that is no longer streaming is a
// reading nobody can distinguish from a live one.
- (void)publishVideoCadenceRuntimeReadoutStopped
{
    [self publishVideoCadenceRuntimeReadoutWithSourceFps:0.0
                                              outputFps:0.0
                                         interpolatedFps:0.0
                                              refreshHz:0.0];
}

- (NSString *)runtimeDetailKeyForEnhancementReport:(MLVideoEnhancementReport)report
{
    // One line per state, chosen by the state. The prose this replaces asked whether the engine was
    // none before it asked whether anything had fallen back, and it searched the reason for "fell
    // back", "fallback" and "temporarily using" -- so the player who asked for a hardware scaler and
    // was quietly given bilinear scaling read the same sentence as the player who never enabled
    // upscaling, and any rewording in the resolver moved a sentence on this page without anyone
    // touching this file. Coverage is what makes the eight lines worth having, and the gate that
    // counts them lifts the resolver's own reasons out of the source to do it.
    switch (report) {
        case MLVideoEnhancementReportActive:
            return @"Video Enhancement Runtime Detail Active";
        case MLVideoEnhancementReportFellBack:
            return @"Video Enhancement Runtime Detail Fallback";
        case MLVideoEnhancementReportNeedsNewerSystem:
            return @"Video Enhancement Runtime Detail Needs Newer System";
        case MLVideoEnhancementReportNeedsStreamShape:
            return @"Video Enhancement Runtime Detail Needs Stream Shape";
        case MLVideoEnhancementReportWarmup:
            return @"Video Enhancement Runtime Detail Warmup";
        case MLVideoEnhancementReportProcessingBudget:
            return @"Video Enhancement Runtime Detail Processing Budget";
        case MLVideoEnhancementReportPausedForProcessing:
            return @"Video Enhancement Runtime Detail Processing Paused";
        case MLVideoEnhancementReportNoUpScaleNeeded:
            return @"Video Enhancement Runtime Detail No Up Scale Needed";
        case MLVideoEnhancementReportDisabledForHdr:
            return @"Video Enhancement Runtime Detail Disabled For Hdr";
        case MLVideoEnhancementReportDisabled:
            return @"Video Enhancement Runtime Detail Off";
    }
    return @"Video Enhancement Runtime Detail Off";
}

- (NSString *)runtimeDetailKeyForFrameInterpolationReport:(MLVideoFrameInterpolationReport)report
{
    // Every state keeps its own line on purpose. Collapsing the refusals into the generic
    // Off sentence is what made the feature look broken -- a 120 FPS stream on a 144 Hz
    // panel was indistinguishable from a player who never enabled interpolation -- and the
    // collapse ran the other way too while this was chosen by searching the reason for
    // phrases: interpolation that was running answered the refusal line, because "provides
    // cadence headroom over" carries the phrase the refusal branch looked for, and a
    // per-frame failure answered "not enabled", because the engine-is-none shortcut ran
    // before the word "unavailable" was ever consulted.
    switch (report) {
        case MLVideoFrameInterpolationReportActive:
            return @"Video Frame Interpolation Runtime Detail Active";
        case MLVideoFrameInterpolationReportActiveForced:
            return @"Video Frame Interpolation Runtime Detail Active Forced";
        case MLVideoFrameInterpolationReportWarmup:
            return @"Video Frame Interpolation Runtime Detail Warmup";
        case MLVideoFrameInterpolationReportRuntimeUnavailable:
            return @"Video Frame Interpolation Runtime Detail Fallback";
        case MLVideoFrameInterpolationReportPausedForProcessing:
            return @"Video Frame Interpolation Runtime Detail Processing Paused";
        case MLVideoFrameInterpolationReportSourceFormatUnsupported:
            // Not a failure of the machine and not a setting to turn on: the stream
            // is being decoded in a format the interpolator cannot be given. Telling
            // somebody to retry, or to look for a hardware engine, points at a knob
            // that will not move.
            return @"Video Frame Interpolation Runtime Detail Source Format Unsupported";
        case MLVideoFrameInterpolationReportNoCadenceHeadroom:
            return @"Video Frame Interpolation Runtime Detail No Cadence Headroom";
        case MLVideoFrameInterpolationReportRequiresMetalRenderer:
            return @"Video Frame Interpolation Runtime Detail Requires Metal Renderer";
        case MLVideoFrameInterpolationReportDisabledForHdr:
            return @"Video Frame Interpolation Runtime Detail Disabled For Hdr";
        case MLVideoFrameInterpolationReportRefreshRateUnknown:
            return @"Video Frame Interpolation Runtime Detail Refresh Rate Unknown";
        case MLVideoFrameInterpolationReportNoInterpolationSlots:
            return @"Video Frame Interpolation Runtime Detail No Interpolation Slots";
        case MLVideoFrameInterpolationReportAboveInterpolationCeiling:
            return @"Video Frame Interpolation Runtime Detail Above Interpolation Ceiling";
        case MLVideoFrameInterpolationReportWaitingForSourceFrame:
            return @"Video Frame Interpolation Runtime Detail Off";
        case MLVideoFrameInterpolationReportDisabled:
            return @"Video Frame Interpolation Runtime Detail Off";
    }
    return @"Video Frame Interpolation Runtime Detail Off";
}


- (NSString *)runtimeDetailKeyForActiveMode:(MLActiveVideoRendererMode)mode
                              requestedMode:(MLRequestedVideoRendererMode)requestedMode
{
    switch (requestedMode) {
        case MLRequestedVideoRendererModeAuto:
            switch (mode) {
                case MLActiveVideoRendererModeEnhanced:
                    return @"Video Runtime Detail Auto Enhanced";
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Auto Native Fallback";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Auto Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeEnhanced:
            switch (mode) {
                case MLActiveVideoRendererModeEnhanced:
                    return @"Video Runtime Detail Enhanced Forced";
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Enhanced Native Fallback";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Enhanced Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeNative:
            switch (mode) {
                case MLActiveVideoRendererModeNative:
                    return @"Video Runtime Detail Native Forced";
                case MLActiveVideoRendererModeCompatibility:
                    return @"Video Runtime Detail Native Compatibility Fallback";
                default:
                    return @"Video Runtime Path Idle";
            }
        case MLRequestedVideoRendererModeCompatibility:
            return @"Video Runtime Detail Compatibility Forced";
    }
}

// Called on main under the renderer monitor, after the old link has drained.
- (BOOL)activatePresentationPathForMode:(MLActiveVideoRendererMode)mode
{
    switch (mode) {
        case MLActiveVideoRendererModeEnhanced:
            return [self setupMetalRenderer];
        case MLActiveVideoRendererModeNative:
        case MLActiveVideoRendererModeCompatibility:
            return [self reinitializeDisplayLayer];
        default:
            return NO;
    }
}

- (BOOL)resolveActiveRendererModeForStreamConfig:(StreamConfiguration *)streamConfig
{
    _runtimeHostKey = streamConfig.hostUUID.length > 0 ? streamConfig.hostUUID : @"__global__";
    _requestedRendererMode = (MLRequestedVideoRendererMode)MAX(0, MIN(streamConfig.videoRendererMode, MLRequestedVideoRendererModeCompatibility));

    const BOOL metalAvailable = (MLSharedMetalDevice() != nil);
    const BOOL enhancedSupported = metalAvailable && (!_enableHdr || MLEnhancedHDRPresentationIsSupported());
    MLActiveVideoRendererMode resolvedMode = MLActiveVideoRendererModeUnknown;
    NSString *resolutionReason = @"compatibility requested";
    MLActiveVideoRendererMode candidateModes[3] = {
        MLActiveVideoRendererModeCompatibility,
        MLActiveVideoRendererModeCompatibility,
        MLActiveVideoRendererModeCompatibility,
    };
    NSUInteger candidateCount = 0;

    switch (_requestedRendererMode) {
        case MLRequestedVideoRendererModeEnhanced:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeEnhanced;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeNative:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeNative;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeCompatibility:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
        case MLRequestedVideoRendererModeAuto:
        default:
            candidateModes[candidateCount++] = MLActiveVideoRendererModeNative;
            candidateModes[candidateCount++] = MLActiveVideoRendererModeCompatibility;
            break;
    }

    for (NSUInteger index = 0; index < candidateCount; index++) {
        MLActiveVideoRendererMode candidate = candidateModes[index];
        if (candidate == MLActiveVideoRendererModeEnhanced && !enhancedSupported) {
            continue;
        }
        if ([self activatePresentationPathForMode:candidate]) {
            resolvedMode = candidate;
            break;
        }
    }
    if (resolvedMode == MLActiveVideoRendererModeUnknown) {
        Log(LOG_E, @"[video] No presentation path could be activated");
        return NO;
    }

    switch (_requestedRendererMode) {
        case MLRequestedVideoRendererModeAuto:
            if (resolvedMode == MLActiveVideoRendererModeNative) {
                resolutionReason = @"Auto selected Native";
            } else {
                resolutionReason = @"Auto fell back to Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeEnhanced:
            if (resolvedMode == MLActiveVideoRendererModeEnhanced) {
                resolutionReason = @"Metal renderer requested";
            } else {
                resolutionReason = @"Metal renderer unavailable; using Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeNative:
            if (resolvedMode == MLActiveVideoRendererModeNative) {
                resolutionReason = @"Native renderer requested";
            } else {
                resolutionReason = @"Native renderer unavailable; using Compatibility";
            }
            break;
        case MLRequestedVideoRendererModeCompatibility:
        default:
            resolutionReason = @"compatibility requested";
            break;
    }

    _activeRendererMode = resolvedMode;
    Log(LOG_I, @"[video] renderer requested=%@ active=%@ reason=%@",
        [self requestedRendererModeName:_requestedRendererMode],
        [self activeRendererModeName:_activeRendererMode],
        resolutionReason);
    [self publishVideoRuntimeStatusSummary:MLVideoRuntimeSummaryKey(_activeRendererMode)
                                    detail:[self runtimeDetailKeyForActiveMode:_activeRendererMode requestedMode:_requestedRendererMode]];
    return YES;
}

// The display link must not wait for the main queue. A main-thread stop can
// itself be waiting for this callback. Keep just the first compressed sample
// and leave subsequent units on the bounded depacketizer queue until activation.
- (BOOL)scheduleCompatibilityForSample:(CMSampleBufferRef)sample context:(MLDecodeFrameContext)context
{
    VTDecompressionSessionRef retired;
    @synchronized(self) {
        if (![self isCurrentDecode:&context] || ![self usesDecompressionSession] || _compatibilityPending) return NO;
        _compatibilityPending = YES;
        retired = [self detachDecoder];
        context.decoderGeneration = _decoderGeneration;
    }
    MLRetireDecoder(retired);
    // A fresh layer has no reference pictures. Reject a delta unit so its
    // normal LiCompleteVideoFrameCtx path asks the original stream for an IDR.
    id sampleOwner = context.syncFrame ? CFBridgingRelease(CFRetain(sample)) : nil;
    __weak typeof(self) weakRenderer = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        __strong typeof(weakRenderer) renderer = weakRenderer;
        [renderer finishCompatibilityForSample:(__bridge CMSampleBufferRef)sampleOwner context:context];
    });
    return context.syncFrame;
}

- (void)finishCompatibilityForSample:(CMSampleBufferRef)sample context:(MLDecodeFrameContext)context
{
    @synchronized(self) {
        if (![self isCurrentDecode:&context] || !_compatibilityPending) return;
        _compatibilityPending = NO;
        BOOL ready = [self reinitializeDisplayLayer];
        if (ready) {
            [self clearCurrentFrame];
            [self teardownEnhancementProcessor];
            [self teardownFrameInterpolationProcessor];
            _activeRendererMode = MLActiveVideoRendererModeCompatibility;
            _nativeDisplayBackpressureWindowStartMs = 0;
            _nativeDisplayBackpressureBurstCount = 0;
            _nativeFallbackScheduled = NO;
            Log(LOG_W, @"[video] Falling back to Compatibility renderer");
            [self publishVideoRuntimeStatusSummary:MLVideoRuntimeSummaryKey(_activeRendererMode)
                                            detail:[self runtimeDetailKeyForActiveMode:_activeRendererMode requestedMode:_requestedRendererMode]];
        }
        if (!ready || (context.syncFrame && ![self enqueueDisplaySample:sample enqueueTimeMs:context.enqueueTimeMs])) {
            if (formatDesc) CFRelease(formatDesc);
            formatDesc = NULL;
            [self resetVideoParameterSetState];
            // The accepted IDR has already left the pull callback. Defer the
            // refresh to that same link, never capture a raw connection here.
            _decoderRefreshPending = context.syncFrame;
            os_unfair_lock_lock(&_statsLock);
            _submitProgress.sampleFailures++;
            os_unfair_lock_unlock(&_statsLock);
        }
    }
}

- (BOOL)setupWithVideoFormat:(int)codec
                   frameRate:(int)rate
               upscalingMode:(int)upscalingMode
                streamConfig:(StreamConfiguration *)streamConfig
{
    uint64_t generation = [self retireVideoStream];
    __block BOOL ready = NO;
    void (^configure)(void) = ^{
        @synchronized(self) {
            if (generation != self->_streamGeneration) return;
            self->videoFormat = codec;
            self.frameRate = rate;
            [self applyStreamConfiguration:streamConfig upscalingMode:upscalingMode];
            ready = [self resolveActiveRendererModeForStreamConfig:streamConfig];
            self->_acceptingFrames = ready;
        }
    };
    if ([NSThread isMainThread]) configure();
    else dispatch_sync(dispatch_get_main_queue(), configure);
    return ready;
}

- (void)applyStreamConfiguration:(StreamConfiguration *)streamConfig upscalingMode:(int)upscalingMode
{
    _framePacingMode = streamConfig ? streamConfig.framePacingMode : 1;
    _smoothnessLatencyMode = streamConfig ? streamConfig.smoothnessLatencyMode : 1;
    _timingBufferLevel = streamConfig ? streamConfig.timingBufferLevel : 1;
    _timingEnableVsync = streamConfig ? streamConfig.enableVsync : NO;
    _timingPrioritizeResponsiveness = streamConfig ? streamConfig.timingPrioritizeResponsiveness : NO;
    _timingCompatibilityMode = streamConfig ? streamConfig.timingCompatibilityMode : NO;
    _timingSdrCompatibilityWorkaround = streamConfig ? streamConfig.timingSdrCompatibilityWorkaround : NO;
    _displaySyncMode = streamConfig ? (MLDisplaySyncMode)streamConfig.displaySyncMode : MLDisplaySyncModeAuto;
    _frameQueueTargetOverride = streamConfig ? streamConfig.frameQueueTarget : -1;
    _timingResponsivenessBias = streamConfig ? streamConfig.timingResponsivenessBias : (_timingPrioritizeResponsiveness ? 1 : 0);
    _allowDrawableTimeoutMode = streamConfig ? (MLAllowDrawableTimeoutMode)streamConfig.allowDrawableTimeoutMode : MLAllowDrawableTimeoutModeAuto;
    _enableHdr = streamConfig ? streamConfig.enableHdr : NO;
    _hdrTransferFunctionPreference = streamConfig ? streamConfig.hdrTransferFunction : 0;
    _hdrMetadataSourceMode = streamConfig ? (MLHDRMetadataSourceMode)streamConfig.hdrMetadataSource : MLHDRMetadataSourceModeHybrid;
    _hdrClientDisplayProfileMode = streamConfig ? (MLHDRClientDisplayProfileMode)streamConfig.hdrClientDisplayProfile : MLHDRClientDisplayProfileModeAuto;
    _hdrHlgViewingEnvironment = streamConfig ? (MLHDRHLGViewingEnvironment)streamConfig.hdrHlgViewingEnvironment : MLHDRHLGViewingEnvironmentAuto;
    _hdrEdrStrategy = streamConfig ? (MLHDREDRStrategy)streamConfig.hdrEdrStrategy : MLHDREDRStrategyAuto;
    _hdrToneMappingPolicy = streamConfig ? (MLHDRToneMappingPolicy)streamConfig.hdrToneMappingPolicy : MLHDRToneMappingPolicyAuto;
    _hdrBrightnessOverrideEnabled = streamConfig
        ? streamConfig.hdrClientDisplayProfile == MLHDRClientDisplayProfileModeManual
        : NO;
    _hdrTransferMode = MLResolveHDRTransferMode(_enableHdr, _hdrTransferFunctionPreference);
    _hdrOpticalOutputScale = streamConfig ? fmaxf((float)streamConfig.hdrOpticalOutputScale, 1.0f) : 100.0f;
    _hdrMinLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMinBrightness, 0.0001f) : 0.001f;
    _hdrMaxLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMaxBrightness, 100.0f) : 1000.0f;
    _hdrMaxAverageLuminance = streamConfig ? fmaxf((float)streamConfig.hdrManualMaxAverageBrightness, 1.0f) : 1000.0f;
    _hdrOpticalOutputScale = MLResolvedOpticalOutputScaleForTransfer(_hdrTransferMode,
                                                                     _hdrHlgViewingEnvironment,
                                                                     _hdrOpticalOutputScale);
    _lastLoggedPendingTarget = NSIntegerMin;
    _lastLoggedDrawableWidth = 0;
    _lastLoggedDrawableHeight = 0;
    _requestedEnhancementMode = (MLRequestedVideoEnhancementMode)MAX(0, MIN(upscalingMode, MLRequestedVideoEnhancementModeAuto));
    _activeEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    _lastLoggedEnhancementEngine = MLActiveVideoEnhancementEngineNone;
    _requestedFrameInterpolationMode = streamConfig
        ? (MLRequestedVideoFrameInterpolationMode)MAX(0, MIN(streamConfig.frameInterpolationMode, MLRequestedVideoFrameInterpolationModeVTLowLatency))
        : MLRequestedVideoFrameInterpolationModeOff;
    _frameInterpolationForceAdmission = streamConfig ? streamConfig.frameInterpolationForce : NO;
    _shortQueueOnDoubledCadence = streamConfig ? streamConfig.shortQueueOnDoubledCadence : NO;
    _frameInterpolationCadenceForced = NO;
    _cadenceSnapLogged = NO;
    _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    _lastLoggedFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
    _lastDisplayRefreshRate = 0.0;
    _measuredSourceFpsEma = 0.0;
    _lastLoggedMeasuredSourceFps = 0.0;
    _measuredInterpolatedFpsEma = 0.0;
    _lastLoggedMeasuredInterpolatedFps = 0.0;
    _activeCadenceRefreshesPerFrame = 1;
    _lastLoggedPresentationHoldMs = -1;
    _lastSoftHoldLogLogged = NO;
    _interpolationGateOffSinceMs = 0;
    _interpolationGateOffFreshProbe = NO;
    _interpolationGateOffProbeMs = 0;
    _interpolationGateOffLogged = NO;
    _lastLoggedPresentationHoldFps = 0;
    _frameInterpolationNoSlotWidth = 0;
    _frameInterpolationNoSlotHeight = 0;
    [self teardownFrameInterpolationProcessor];

    self->_upscalingMode = upscalingMode;
    os_unfair_lock_lock(&_statsLock);
    _submitProgress = (MLSubmitProgress){0};
    memset(&_activeWndVideoStats, 0, sizeof(_activeWndVideoStats));
    _lastFrameNumber = 0;
    _videoStats = (VideoStats){0};
    _completedVideoStats = (VideoStats){0};

    _lastFrameReceiveTimeMs = 0;
    _lastFramePresentationTimeMs = 0;
    _jitterMsEstimate = 0;
    _renderIntervalSampleCount = 0;
    _renderIntervalSampleIndex = 0;
    _lastRenderedSampleTimeMs = 0;
    _lastDequeuedFrameMs = 0;
    _lastIdleLogMs = 0;
    _remainingDequeuedFrameLogCount = 8;
    memset(_renderIntervalSamples, 0, sizeof(_renderIntervalSamples));
    os_unfair_lock_unlock(&_statsLock);
    _requestedRendererMode = MLRequestedVideoRendererModeAuto;
    _activeRendererMode = MLActiveVideoRendererModeUnknown;
    _lastLoggedDecodedPixelFormat = 0;
    _lastLoggedDecodedPlaneCount = 0;
    _lastNativeDisplayBackpressureLogMs = 0;
    _nativeDisplayBackpressureCount = 0;
    _nativeDisplayBackpressureWindowStartMs = 0;
    _nativeDisplayBackpressureBurstCount = 0;
    _nativeFallbackScheduled = NO;
    _rendererStartTimeMs = 0;
    _enhancedStartupPacingUntilMs = 0;
    _enhancedStartupPresentedFrameCount = 0;
    _didLogEnhancedStartupPacing = NO;
    _metalInflightLimit = 0;
    _lastDrawableUnavailableLogMs = 0;
    _drawableUnavailableCount = 0;
    _lastInflightBackpressureLogMs = 0;
    _inflightBackpressureCount = 0;

    [self teardownEnhancementProcessor];
}

- (int)desiredPendingFramesForDisplayRefreshRate:(double)displayRefreshRate
{
    if (_frameQueueTargetOverride >= 0) {
        return MLClampInt((int)_frameQueueTargetOverride, 0, 3);
    }

    int target = 1;
    switch (_timingBufferLevel) {
        case 0:
            target = 0;
            break;
        case 2:
            target = 2;
            break;
        default:
            target = 1;
            break;
    }

    if (_framePacingMode == 0) {
        target = MIN(target, 1);
        if (_smoothnessLatencyMode == 0) {
            target = 0;
        }
    }

    if (_timingResponsivenessBias >= 2) {
        target -= 2;
    } else if (_timingResponsivenessBias >= 1 || _timingPrioritizeResponsiveness) {
        target -= 1;
    }

    if (_timingEnableVsync) {
        target = MAX(target, 1);
    }

    if (_timingCompatibilityMode) {
        target = MAX(target, 1);
    }

    if (_timingSdrCompatibilityWorkaround && !(videoFormat & VIDEO_FORMAT_MASK_10BIT)) {
        target += 1;
    }

    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
        !_timingEnableVsync &&
        !_timingCompatibilityMode) {
        target -= 1;
    }

    if (displayRefreshRate > 0 && displayRefreshRate < (double)self.frameRate * 0.90) {
        if (_timingCompatibilityMode || _timingEnableVsync) {
            target = MAX(target, 1);
        } else {
            target -= 1;
        }
    }

    // Short-queue opt-in: a player who has chosen the "short queue on
    // doubled cadence" preference in Settings gets one frame off the
    // pending target so the pipeline is not padded with latency this
    // source cannot spend. The default is OFF, the player-visible queue
    // depth stays at the buffered value (3) until the owner opts in.
    // The vsync floor (1) is the same expression the previous build
    // shipped, kept here so the constraints-audit mutation "vsync-floor-lost"
    // has a real branch to bite.
    if (self.shortQueueOnDoubledCadence &&
        _activeRendererMode == MLActiveVideoRendererModeEnhanced &&
        !_timingCompatibilityMode) {
        target = MAX(target - 1, _timingEnableVsync ? 1 : 0);
    }

    if (_activeRendererMode == MLActiveVideoRendererModeEnhanced &&
        !_timingEnableVsync &&
        !_timingCompatibilityMode &&
        _enhancedStartupPresentedFrameCount < kMLEnhancedStartupPacingPresentThreshold &&
        _enhancedStartupPacingUntilMs != 0 &&
        LiGetMillis() < _enhancedStartupPacingUntilMs) {
        if (!_didLogEnhancedStartupPacing) {
            _didLogEnhancedStartupPacing = YES;
            Log(LOG_I, @"[video] Enhanced startup pacing enabled: pending=0 window=%dms",
                (int)kMLEnhancedStartupPacingWindowMs);
        }
        target = 0;
    }

    return MLClampInt(target, 0, 3);
}

- (NSUInteger)desiredEnhancedDrawableDepth
{
    if (_timingCompatibilityMode) {
        return 3;
    }

    if (_timingEnableVsync || _timingBufferLevel >= 2 || _smoothnessLatencyMode >= 2) {
        return 3;
    }

    // CAMetalLayer supports at most three drawables. Use the extra slot
    // during a multi-refresh hold so the next frame can obtain a drawable.
    if (_activeFrameInterpolationEngine == MLActiveVideoFrameInterpolationEngineVTLowLatency &&
        _activeCadenceRefreshesPerFrame >= 2) {
        return 3;
    }

    return 2;
}

- (NSUInteger)desiredEnhancedInflightLimit
{
    NSUInteger drawableDepth = [self desiredEnhancedDrawableDepth];
    if (_timingEnableVsync || _timingCompatibilityMode || _timingBufferLevel >= 2 || _smoothnessLatencyMode >= 2) {
        return drawableDepth;
    }

    if (_activeFrameInterpolationEngine == MLActiveVideoFrameInterpolationEngineVTLowLatency &&
        _activeCadenceRefreshesPerFrame >= 2) {
        return 2;
    }

    if (_enableHdr) {
        return MIN(drawableDepth, (NSUInteger)2);
    }

    return 1;
}

- (void)updateEnhancedQueueDepthIfNeeded
{
    // Draws run on the main thread. Change only queue resources, before this
    // draw reserves a permit; stop() retires them under the same lock.
    @synchronized(self) {
        if (_metalInflightSemaphore == nil || _metalInflightLimit == 0) return;
        NSUInteger drawableDepth = [self desiredEnhancedDrawableDepth];
        NSUInteger inflightLimit = [self desiredEnhancedInflightLimit];
        CAMetalLayer *layer = (CAMetalLayer *)_metalView.layer;
        if (![layer isKindOfClass:[CAMetalLayer class]]) return;
        if (_metalInflightLimit == inflightLimit && layer.maximumDrawableCount == drawableDepth) return;

        // A completion owns its original semaphore. Wait for all outstanding
        // commands without blocking the UI, or retry on the next draw.
        dispatch_semaphore_t previous = _metalInflightSemaphore;
        NSUInteger reserved = 0;
        while (reserved < _metalInflightLimit &&
               dispatch_semaphore_wait(previous, DISPATCH_TIME_NOW) == 0) {
            reserved++;
        }
        BOOL drained = reserved == _metalInflightLimit;
        while (reserved > 0) {
            dispatch_semaphore_signal(previous);
            reserved--;
        }
        if (!drained) return;

        layer.maximumDrawableCount = drawableDepth;
        _metalInflightSemaphore = dispatch_semaphore_create((long)inflightLimit);
        _metalInflightLimit = inflightLimit;
        Log(LOG_I, @"[video] Enhanced queue updated drawable=%lu inflight=%lu display=%.2fHz stream=%d",
            (unsigned long)drawableDepth, (unsigned long)inflightLimit,
            _lastDisplayRefreshRate, self.frameRate);
    }
}

- (BOOL)setupMetalRenderer {
    // Tear down AVSBDL
    [layerContainer removeFromSuperview];
    layerContainer = nil;
    displayLayer = nil;

    if (_device == nil) {
        _device = MLSharedMetalDevice();
    }
    if (!_device) {
        Log(LOG_E, @"Failed to create Metal device");
        return NO;
    }

    if (![self prepareHDRPresentationResources]) {
        return NO;
    }

    if (_metalView == nil) {
        _metalView = [[MTKView alloc] initWithFrame:_view.bounds device:_device];
        if (!_metalView || !_view) return NO;
        [_view addSubview:_metalView];
    } else if (_metalView.superview != _view) {
        [_view addSubview:_metalView];
    }

    _metalView.frame = _view.bounds;
    _metalView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    _metalView.device = _device;
    _metalView.delegate = self;
    _metalView.paused = YES;
    _metalView.enableSetNeedsDisplay = NO;
    _metalView.framebufferOnly = NO;
    if ([_metalView respondsToSelector:@selector(setPreferredFramesPerSecond:)]) {
        _metalView.preferredFramesPerSecond = MAX(self.frameRate, 60);
    }

    MTLPixelFormat desiredPixelFormat = MTLPixelFormatBGRA8Unorm;
    if (_enableHdr && _hdrOutputUsesEDR) {
        desiredPixelFormat = MTLPixelFormatRGBA16Float;
    } else if (_enableHdr && !_hdrToneMapToSDR) {
        desiredPixelFormat = MTLPixelFormatBGR10A2Unorm;
    }
    BOOL outputFormatChanged = (_metalView.colorPixelFormat != desiredPixelFormat);
    NSUInteger desiredDrawableDepth = [self desiredEnhancedDrawableDepth];
    NSUInteger desiredInflightLimit = [self desiredEnhancedInflightLimit];
    _metalView.colorPixelFormat = desiredPixelFormat;
    _metalView.colorspace = (_enableHdr && _hdrToneMapToSDR)
        ? _hdrSDROutputColorSpace
        : ((_enableHdr && _hdrOutputUsesEDR)
            ? _hdrLinearColorSpace
            : (_enableHdr ? _hdrTransferColorSpace : nil));

    CAMetalLayer *metalLayer = (CAMetalLayer *)_metalView.layer;
    if ([metalLayer isKindOfClass:[CAMetalLayer class]]) {
        metalLayer.device = _device;
        metalLayer.presentsWithTransaction = NO;
        if (@available(macOS 10.13, *)) {
            metalLayer.allowsNextDrawableTimeout = MLBoolForDrawableTimeoutMode(_allowDrawableTimeoutMode,
                                                                               _enableHdr,
                                                                               MLActiveVideoRendererModeEnhanced);
            metalLayer.displaySyncEnabled = MLBoolForDisplaySyncMode(_displaySyncMode, _timingEnableVsync);
        }
        if (@available(macOS 10.15, *)) {
            if (_metalInflightSemaphore == nil || _metalInflightLimit == 0) {
                metalLayer.maximumDrawableCount = desiredDrawableDepth;
            }
        }
        [self applyHDRPresentationStateToMetalLayer:metalLayer];
    }

    if (_commandQueue == nil) {
        _commandQueue = [_device newCommandQueue];
    }
    if (!_commandQueue) {
        Log(LOG_E, @"Failed to create Metal command queue");
        [_metalView removeFromSuperview];
        _metalView = nil;
        return NO;
    }

    if (_textureCache == NULL) {
        CVReturn err = CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, _device, nil, &_textureCache);
        if (err != kCVReturnSuccess) {
            Log(LOG_E, @"Failed to create texture cache: %d", err);
            [_metalView removeFromSuperview];
            _metalView = nil;
            _commandQueue = nil;
            return NO;
        }
    }

    if (_metalInflightSemaphore == nil || _metalInflightLimit == 0) {
        _metalInflightSemaphore = dispatch_semaphore_create((long)desiredInflightLimit);
        _metalInflightLimit = desiredInflightLimit;
        Log(LOG_I, @"[video] Enhanced drawable depth=%lu inflight=%lu vsync=%d compatibility=%d buffer=%ld smoothness=%ld",
            (unsigned long)desiredDrawableDepth,
            (unsigned long)desiredInflightLimit,
            _timingEnableVsync ? 1 : 0,
            _timingCompatibilityMode ? 1 : 0,
            (long)_timingBufferLevel,
            (long)_smoothnessLatencyMode);
    } else {
        [self updateEnhancedQueueDepthIfNeeded];
    }

    if (outputFormatChanged) {
        _blitRenderPipelineState = nil;
        _intermediateTexture = nil;
    }

    if (!_computePipelineState || !_blitRenderPipelineState || _blitRenderPipelinePixelFormat != desiredPixelFormat) {
        NSError *sharedPipelineError = nil;
        if (![self loadSharedMetalPipelineForPixelFormat:desiredPixelFormat error:&sharedPipelineError]) {
            if (sharedPipelineError != nil) {
                Log(LOG_W, @"[video] Shared Metal pipeline cache unavailable; compiling locally: %@", sharedPipelineError);
            }
            [self setupMetalPipeline];
        }
    }

    if (!_computePipelineState || !_blitRenderPipelineState || _blitRenderPipelinePixelFormat != desiredPixelFormat) {
        Log(LOG_E, @"[video] Metal pipeline unavailable for selected output format");
        return NO;
    }
    Log(LOG_I, @"Metal renderer initialized with upscaling mode: %d hdr=%d transfer=%@ outputFormat=%lu",
        _upscalingMode,
        _enableHdr ? 1 : 0,
        MLHDRTransferModeName(_hdrTransferMode),
        (unsigned long)desiredPixelFormat);

    if (_rendererStartTimeMs == 0) {
        [self prewarmEnhancedDrawableIfNeeded];
    }

    return YES;
}

- (void)prewarmEnhancedDrawableIfNeeded
{
    if (_metalView == nil || _commandQueue == nil) {
        return;
    }

    CAMetalLayer *metalLayer = (CAMetalLayer *)_metalView.layer;
    if (![metalLayer isKindOfClass:[CAMetalLayer class]]) {
        return;
    }

    if (_metalView.window == nil || NSIsEmptyRect(_metalView.bounds)) {
        return;
    }

    [self applyHDRPresentationStateToMetalLayer:metalLayer];
    [_metalView layoutSubtreeIfNeeded];

    id<CAMetalDrawable> drawable = [_metalView currentDrawable];
    if (drawable == nil) {
        Log(LOG_D, @"[startup] Enhanced drawable prewarm skipped because no drawable is available yet");
        return;
    }

    id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
    if (commandBuffer == nil) {
        return;
    }

    MTLRenderPassDescriptor *passDescriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    passDescriptor.colorAttachments[0].texture = drawable.texture;
    passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;
    passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);

    id<MTLRenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
    if (!renderEncoder) return;
    [renderEncoder endEncoding];
    [commandBuffer presentDrawable:drawable];
    [commandBuffer commit];

    Log(LOG_D, @"[startup] Enhanced drawable prewarm committed");
}

- (void)refreshEnhancedHDRPresentationIfNeeded
{
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced || !_enableHdr) {
        return;
    }

    NSScreen *screen = _view.window.screen ?: NSScreen.mainScreen;
    CGDirectDisplayID displayId = screen != nil ? getDisplayID(screen) : 0;
    BOOL screenSupportsEDRPresentation = [self currentDisplaySupportsEDRPresentation];
    if (_preparedHDRDisplayStateValid &&
        screenSupportsEDRPresentation == _preparedHDRDisplayHasEDRHeadroom &&
        displayId == _preparedHDRDisplayID) {
        return;
    }

    Log(LOG_I, @"[video] Enhanced HDR display state changed; rebuilding presentation state oldDisplay=%u newDisplay=%u oldSupportsEDR=%d newSupportsEDR=%d",
        (unsigned int)_preparedHDRDisplayID,
        (unsigned int)displayId,
        _preparedHDRDisplayHasEDRHeadroom ? 1 : 0,
        screenSupportsEDRPresentation ? 1 : 0);
    [self setupMetalRenderer];
}

- (BOOL)loadSharedMetalPipelineForPixelFormat:(MTLPixelFormat)pixelFormat
                                        error:(NSError **)errorOut
{
    id<MTLDevice> sharedDevice = nil;
    id<MTLComputePipelineState> sharedComputePipeline = nil;
    id<MTLRenderPipelineState> sharedBlitPipeline = nil;
    if (!MLGetSharedMetalPipelines(pixelFormat,
                                   &sharedDevice,
                                   &sharedComputePipeline,
                                   &sharedBlitPipeline,
                                   errorOut)) {
        return NO;
    }

    _device = sharedDevice;
    _computePipelineState = sharedComputePipeline;
    _blitRenderPipelineState = sharedBlitPipeline;
    _blitRenderPipelinePixelFormat = pixelFormat;
    return YES;
}

- (void)setupMetalPipeline {
    NSError *error = nil;
    id<MTLLibrary> library = [_device newLibraryWithSource:kMetalShaderSource options:nil error:&error];
    if (!library) {
        Log(LOG_E, @"Failed to create metal library: %@", error);
        return;
    }

    id<MTLFunction> fn = [library newFunctionWithName:@"ycbcrToRgb"];
    _computePipelineState = [_device newComputePipelineStateWithFunction:fn error:&error];
    if (!_computePipelineState) {
        Log(LOG_E, @"Failed to create pipeline state: %@", error);
    }

    id<MTLFunction> vertexFunction = [library newFunctionWithName:@"fullscreenVertex"];
    id<MTLFunction> fragmentFunction = [library newFunctionWithName:@"textureBlitFragment"];
    MTLRenderPipelineDescriptor *renderDescriptor = [[MTLRenderPipelineDescriptor alloc] init];
    renderDescriptor.vertexFunction = vertexFunction;
    renderDescriptor.fragmentFunction = fragmentFunction;
    renderDescriptor.colorAttachments[0].pixelFormat = _metalView.colorPixelFormat;
    _blitRenderPipelineState = [_device newRenderPipelineStateWithDescriptor:renderDescriptor error:&error];
    if (!_blitRenderPipelineState) {
        Log(LOG_E, @"Failed to create blit render pipeline state: %@", error);
    } else {
        _blitRenderPipelinePixelFormat = _metalView.colorPixelFormat;
    }
}

// Called under the presentation lock. Enqueue is a submission, not a display timestamp.
- (BOOL)enqueueDisplaySample:(CMSampleBufferRef)sampleBuffer enqueueTimeMs:(uint64_t)enqueueTimeMs
{
    if (!displayLayer || !sampleBuffer || displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) return NO;
    [displayLayer enqueueSampleBuffer:sampleBuffer];
    uint64_t nowMs = LiGetMillis();
    os_unfair_lock_lock(&_statsLock);
    [self recordRenderedFrameSampleAtTimeMs:nowMs enqueueTimeMs:enqueueTimeMs];
    os_unfair_lock_unlock(&_statsLock);
    return YES;
}

- (BOOL)isCurrentDecode:(const MLDecodeFrameContext *)context
{
    return _acceptingFrames && context->streamGeneration == _streamGeneration &&
           context->decoderGeneration == _decoderGeneration &&
           context->presentationGeneration == _actualPresentationState.generation;
}

- (void)enqueueDecodedImageBuffer:(CVImageBufferRef)imageBuffer
            presentationTimeStamp:(CMTime)presentationTimeStamp
                         duration:(CMTime)duration
                     frameContext:(const MLDecodeFrameContext *)frameContext
{
    (void)presentationTimeStamp;
    (void)duration;

    if (displayLayer == nil) {
        return;
    }

    // Submit to frame pacer for pacing/vsync tracking
    [self->_pacer submitPixelBuffer:imageBuffer
                      enqueueTimeUs:(LiGetMillis() * 1000)
                      receiveTimeMs:frameContext->enqueueTimeMs
                 presentationTimeMs:0
                       frameNumber:frameContext->frameNumber
                     isInterpolated:NO];

    if (_activeRendererMode == MLActiveVideoRendererModeNative &&
        displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
        Log(LOG_W, @"[video] Native display layer entered failed state; flushing and resuming");
        [displayLayer flushAndRemoveImage];
    }

    if (_activeRendererMode == MLActiveVideoRendererModeNative && !displayLayer.readyForMoreMediaData) {
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.nativeBackpressure++;
        os_unfair_lock_unlock(&_statsLock);
        _nativeDisplayBackpressureCount += 1;
        uint64_t nowMs = LiGetMillis();
        if (_nativeDisplayBackpressureWindowStartMs == 0 || nowMs - _nativeDisplayBackpressureWindowStartMs > 1000) {
            _nativeDisplayBackpressureWindowStartMs = nowMs;
            _nativeDisplayBackpressureBurstCount = 0;
            _nativeFallbackScheduled = NO;
        }
        _nativeDisplayBackpressureBurstCount += 1;
        if (_lastNativeDisplayBackpressureLogMs == 0 || nowMs - _lastNativeDisplayBackpressureLogMs >= 1000) {
            _lastNativeDisplayBackpressureLogMs = nowMs;
            Log(LOG_W, @"[video] Native display layer backpressure detected; dropping decoded frame count=%lu",
                (unsigned long)_nativeDisplayBackpressureCount);
            _nativeDisplayBackpressureCount = 0;
        }

        if (_nativeDisplayBackpressureBurstCount >= 8 && !_nativeFallbackScheduled) {
            _nativeFallbackScheduled = YES;
            Log(LOG_W, @"[video] Native display layer appears stalled under backpressure; flushing queued samples to recover");
            [displayLayer flush];
        }
        return;
    }

    _nativeDisplayBackpressureCount = 0;
    _nativeDisplayBackpressureWindowStartMs = 0;
    _nativeDisplayBackpressureBurstCount = 0;
    _nativeFallbackScheduled = NO;

    [self applyNativePresentationAttachmentsToImageBuffer:imageBuffer];

    if (_nativeImageFormatDesc == NULL ||
        !CMVideoFormatDescriptionMatchesImageBuffer(_nativeImageFormatDesc, imageBuffer)) {
        if (_nativeImageFormatDesc != NULL) {
            CFRelease(_nativeImageFormatDesc);
            _nativeImageFormatDesc = NULL;
        }

        OSStatus formatStatus = CMVideoFormatDescriptionCreateForImageBuffer(kCFAllocatorDefault,
                                                                             imageBuffer,
                                                                             &_nativeImageFormatDesc);
        if (formatStatus != noErr || _nativeImageFormatDesc == NULL) {
            os_unfair_lock_lock(&_statsLock);
            _submitProgress.sampleFailures++;
            os_unfair_lock_unlock(&_statsLock);
            Log(LOG_E, @"CMVideoFormatDescriptionCreateForImageBuffer failed: %d", (int)formatStatus);
            return;
        }
    }

    CMSampleTimingInfo timing = {
        .duration = kCMTimeInvalid,
        .presentationTimeStamp = CMClockGetTime(CMClockGetHostTimeClock()),
        .decodeTimeStamp = kCMTimeInvalid,
    };

    CMSampleBufferRef sampleBuffer = NULL;
    OSStatus status = CMSampleBufferCreateReadyWithImageBuffer(
        kCFAllocatorDefault,
        imageBuffer,
        _nativeImageFormatDesc,
        &timing,
        &sampleBuffer);
    if (status != noErr || sampleBuffer == NULL) {
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.sampleFailures++;
        os_unfair_lock_unlock(&_statsLock);
        Log(LOG_E, @"CMSampleBufferCreateReadyWithImageBuffer failed: %d", (int)status);
        return;
    }

    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, YES);
    if (attachments != NULL && CFArrayGetCount(attachments) > 0) {
        CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
        if (dict != NULL) {
            CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
        }
    }

    [self enqueueDisplaySample:sampleBuffer enqueueTimeMs:frameContext->enqueueTimeMs];
    CFRelease(sampleBuffer);
}

- (void)handleDecompressionOutput:(CVImageBufferRef)imageBuffer
             presentationTimeStamp:(CMTime)presentationTimeStamp
                          duration:(CMTime)duration
                      frameContext:(const MLDecodeFrameContext *)frameContext
{
    @synchronized(self) {
        if (![self isCurrentDecode:frameContext]) return;
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.vtOutputs++;
        os_unfair_lock_unlock(&_statsLock);
        OSType pixelFormat = CVPixelBufferGetPixelFormatType(imageBuffer);
        size_t planeCount = CVPixelBufferGetPlaneCount(imageBuffer);
        if (_lastLoggedDecodedPixelFormat != pixelFormat || _lastLoggedDecodedPlaneCount != planeCount) {
            _lastLoggedDecodedPixelFormat = pixelFormat;
            _lastLoggedDecodedPlaneCount = planeCount;
            Log(LOG_I, @"[video] Decoded image buffer format=0x%X planes=%zu renderer=%@ hdr=%d",
                (unsigned int)pixelFormat,
                planeCount,
                [self activeRendererModeName:_activeRendererMode],
                _enableHdr ? 1 : 0);
        }

        if (_activeRendererMode == MLActiveVideoRendererModeNative) {
            [self enqueueDecodedImageBuffer:imageBuffer
                       presentationTimeStamp:presentationTimeStamp
                                    duration:duration
                                frameContext:frameContext];
            return;
        }
    }

    CVImageBufferRef previousInterpolationSourceFrame = NULL;
    uint64_t sourceSequence = 0;
    BOOL measureInterpolationOnly = NO;
    @synchronized(self) {
        // A teardown can race the format checks above. Validate again under
        // the same lock that replaces the retained source and clears the cache.
        if (![self isCurrentDecode:frameContext] || _activeRendererMode != MLActiveVideoRendererModeEnhanced) return;
        const BOOL cacheMatchesSource = _currentFrame != NULL &&
            _previousInterpolationSourceFrame == _currentFrame &&
            CMTimeCompare(_previousInterpolationSourcePresentationTimeStamp, _currentFramePresentationTimeStamp) == 0;
        if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff &&
            !_interpolationProcessInFlight &&
            MLInterpolationCanStageAfterSource(_currentFrameSequence, _lastPresentedFrameSequence, cacheMatchesSource)) {
            CMTime sourceInterval = CMTimeSubtract(presentationTimeStamp, _currentFramePresentationTimeStamp);
            if (CMTIME_IS_NUMERIC(sourceInterval) && CMTimeCompare(sourceInterval, kCMTimeZero) > 0) {
                const double sourceIntervalMs = CMTimeGetSeconds(sourceInterval) * 1000.0;
                // Not const: the re-entry window below may demote a passing verdict to NO.
                BOOL gateOn = MLInterpolationCanFinishBeforeNextSource(sourceIntervalMs, _interpolationCallEmaMs,
                    _activeFrameInterpolationEngine == MLActiveVideoFrameInterpolationEngineVTLowLatency);
                if (gateOn && _interpolationGateOffSinceMs != 0 &&
                    !_interpolationGateOffProbeMs) {
                    // The Off left this gate and no probe finished after it: a single passing
                    // interval against the ema the Off measured against is the 48 ms
                    // self-sustained ring the field session measured. The probe is what the
                    // engine re-arms with, so the first re-entry waits for its verdict.
                    gateOn = NO;
                } else if (gateOn && _interpolationGateOffSinceMs != 0) {
                    // The probe that measured this re-arm has finished: allow the engine back
                    // while that verdict is still recent, then close the window.
                    const uint64_t gateNowMs = LiGetMillis();
                    const uint64_t gateProbeWindowMs = MAX((uint64_t)2000, _interpolationProbeBackoffMs);
                    if (gateNowMs >= _interpolationGateOffProbeMs &&
                        gateNowMs - _interpolationGateOffProbeMs > gateProbeWindowMs) {
                        gateOn = NO;
                    }
                }
                if (gateOn) {
                    if (_interpolationGateOffSinceMs != 0) {
                        _interpolationGateOffSinceMs = 0;
                        _interpolationGateOffFreshProbe = NO;
                        _interpolationGateOffProbeMs = 0;
                    }
                    previousInterpolationSourceFrame = CVBufferRetain(_previousInterpolationSourceFrame);
                } else {
                    const uint64_t nowMs = LiGetMillis();
                    if (_interpolationGateOffSinceMs == 0) {
                        _interpolationGateOffSinceMs = nowMs;
                        _interpolationGateOffFreshProbe = NO;
                        _interpolationGateOffProbeMs = 0;
                        if (!_interpolationGateOffLogged) {
                            _interpolationGateOffLogged = YES;
                            Log(LOG_W, @"[video] Frame interpolation cost gate off: measured %.0fms VT calls against a %.1fms source interval; a probe re-arms it",
                                (double)_interpolationCallEmaMs, sourceIntervalMs);
                        }
                    }
                    if (MLEnhancementProbeDue(_lastInterpolationTimingProbeMs, nowMs,
                                              MAX((uint64_t)2000, _interpolationProbeBackoffMs))) {
                        _lastInterpolationTimingProbeMs = nowMs;
                        _interpolationGateOffFreshProbe = YES;
                        measureInterpolationOnly = YES;
                        previousInterpolationSourceFrame = CVBufferRetain(_previousInterpolationSourceFrame);
                    }
                    _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
                    [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                                     report:MLVideoFrameInterpolationReportPausedForProcessing
                                                     reason:@"measured VT processing cost does not fit the current source interval"];
                }
            }
        }
        if (_currentFrame) {
            CVBufferRelease(_currentFrame);
        }
        if (_pendingInterpolatedFrame) {
            CVBufferRelease(_pendingInterpolatedFrame);
            _pendingInterpolatedFrame = NULL;
        }
        _pendingInterpolatedPresented = NO;
        _pendingInterpolatedForSourceSequence = 0;
        _pendingInterpolatedEnqueueTimeMs = 0;
        _pendingInterpolatedFrameNumber = 0;
        _deferredCurrentSourceSequence = 0;
        _interpolationStagingSequence = 0;
        _currentFrame = CVBufferRetain(imageBuffer);
        _currentFramePresentationTimeStamp = presentationTimeStamp;
        _currentFrameEnqueueTimeMs = frameContext->enqueueTimeMs;
        _currentFrameNumber = frameContext->frameNumber;
        _currentFrameSequence += 1;
        sourceSequence = _currentFrameSequence;
        if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff &&
            previousInterpolationSourceFrame != NULL) {
            if (!measureInterpolationOnly) {
                _interpolationStagingSequence = sourceSequence;
            }
            _interpolationStagingStartedAtMs = LiGetMillis();
            uint64_t previousInterpolationStagingBudgetMs = _interpolationStagingBudgetMs;
            const uint64_t nextInterpolationStagingBudgetMs = MLEnhancementAdaptiveBudgetMs(
                _interpolationCallEmaMs, _lastDisplayRefreshRate, self.frameRate);
            _interpolationStagingBudgetMs = MLEnhancementStableBudgetMs(
                previousInterpolationStagingBudgetMs, nextInterpolationStagingBudgetMs);
            // One line per budget change (not per frame) so a session log can
            // replay the engine's cost distribution and the window it was
            // charged against, instead of only the calls that tripped it.
            if (!measureInterpolationOnly && _interpolationStagingBudgetMs != previousInterpolationStagingBudgetMs) {
                Log(LOG_I, @"[video] VT frame interpolation staging budget %llums -> %llums (ema call %.0fms refresh %.1fHz source %d fps)",
                    (unsigned long long)previousInterpolationStagingBudgetMs,
                    (unsigned long long)_interpolationStagingBudgetMs,
                    (double)_interpolationCallEmaMs, _lastDisplayRefreshRate, self.frameRate);
            }
        }

        if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff &&
            previousInterpolationSourceFrame != NULL) {
            BOOL queuedInterpolation = [self stageInterpolatedFrameFromPreviousSource:previousInterpolationSourceFrame
                                                  toSource:imageBuffer
                                             frameSequence:sourceSequence
                                             enqueueTimeMs:frameContext->enqueueTimeMs
                                              frameNumber:frameContext->frameNumber
                                        displayRefreshRate:_lastDisplayRefreshRate
                                                measureOnly:measureInterpolationOnly];
            if (!queuedInterpolation && _interpolationStagingSequence == sourceSequence) {
                _interpolationStagingSequence = 0;
            }
        } else if (sourceSequence == 1 && _requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeOff) {
            _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
            [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                             report:MLVideoFrameInterpolationReportWaitingForSourceFrame
                                             reason:@"waiting for a previously presented source frame"];
        }
    }
    if (previousInterpolationSourceFrame) CVBufferRelease(previousInterpolationSourceFrame);
    [self requestEnhancedDrawForGeneration:frameContext->presentationGeneration];
}

- (VTDecompressionSessionRef)createDecompressionSessionForDescription:(CMVideoFormatDescriptionRef)description
                                                                 codec:(int)codec
                                                                  mode:(MLActiveVideoRendererMode)mode
                                                                   hdr:(BOOL)hdr CF_RETURNS_RETAINED
{
    VTDecompressionSessionRef session = NULL;

    NSMutableDictionary *destinationImageBufferAttributes = [@{
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    } mutableCopy];

    if (mode == MLActiveVideoRendererModeEnhanced) {
        if ((codec & VIDEO_FORMAT_MASK_YUV444) && (codec & VIDEO_FORMAT_MASK_10BIT)) {
            destinationImageBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey] =
                @(kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange);
        } else if (codec & VIDEO_FORMAT_MASK_YUV444) {
            destinationImageBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey] =
                @(kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange);
        } else if (codec & VIDEO_FORMAT_MASK_10BIT) {
            destinationImageBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey] =
                @(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange);
        } else {
            destinationImageBufferAttributes[(id)kCVPixelBufferPixelFormatTypeKey] =
                @(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
        }
    }

    OSStatus status = VTDecompressionSessionCreate(kCFAllocatorDefault,
                                                   description,
                                                   NULL,
                                                   (__bridge CFDictionaryRef)destinationImageBufferAttributes,
                                                   NULL,
                                                   &session);
    if (status != noErr || !session) {
        Log(LOG_E, @"VTDecompressionSessionCreate failed: %d", (int)status);
        MLRetireDecoder(session);
        return NULL;
    }

    status = VTSessionSetProperty(session,
                                  kVTDecompressionPropertyKey_RealTime,
                                  kCFBooleanTrue);
    if (status != noErr) {
        Log(LOG_W, @"Failed to enable VT realtime decode: %d", (int)status);
    }

    if (@available(macOS 11.0, *)) {
        status = VTSessionSetProperty(session,
                                      kVTDecompressionPropertyKey_PropagatePerFrameHDRDisplayMetadata,
                                      kCFBooleanTrue);
        if (status != noErr) {
            Log(LOG_W, @"Failed to enable per-frame HDR metadata propagation: %d", (int)status);
        }
    }
    if (@available(macOS 14.0, *)) {
        status = VTSessionSetProperty(session,
                                      kVTDecompressionPropertyKey_GeneratePerFrameHDRDisplayMetadata,
                                      kCFBooleanTrue);
        if (status != noErr) {
            Log(LOG_W, @"Failed to enable per-frame HDR metadata generation: %d", (int)status);
        }
    }

    CFTypeRef hardwareDecodeValue = NULL;
    status = VTSessionCopyProperty(session,
                                   kVTDecompressionPropertyKey_UsingHardwareAcceleratedVideoDecoder,
                                   NULL,
                                   &hardwareDecodeValue);
    if (status == noErr && hardwareDecodeValue != NULL && CFGetTypeID(hardwareDecodeValue) == CFBooleanGetTypeID()) {
        Log(LOG_I, @"[video] VT decode session ready: hardware=%d hdr=%d renderer=%@",
            CFBooleanGetValue(hardwareDecodeValue) ? 1 : 0,
            hdr ? 1 : 0,
            [self activeRendererModeName:mode]);
    } else {
        Log(LOG_I, @"[video] VT decode session ready: hardware=unknown hdr=%d renderer=%@ status=%d",
            hdr ? 1 : 0,
            [self activeRendererModeName:mode],
            (int)status);
    }
    if (hardwareDecodeValue) CFRelease(hardwareDecodeValue);
    return session;
}

- (float)requestedScaleFactorForSourceWidth:(NSUInteger)sourceWidth
                                 sourceHeight:(NSUInteger)sourceHeight
                                  targetWidth:(NSUInteger)targetWidth
                                 targetHeight:(NSUInteger)targetHeight
{
    if (sourceWidth == 0 || sourceHeight == 0 || targetWidth == 0 || targetHeight == 0) {
        return 1.0f;
    }

    float scaleX = (float)targetWidth / (float)sourceWidth;
    float scaleY = (float)targetHeight / (float)sourceHeight;
    if (fabsf(scaleX - scaleY) > 0.02f) {
        return 0.0f;
    }

    return scaleX;
}

- (BOOL)floatScaleFactor:(float)scaleFactor isSupportedByValues:(NSArray<NSNumber *> *)values
{
    for (NSNumber *value in values) {
        if (fabsf(value.floatValue - scaleFactor) < 0.02f) {
            return YES;
        }
    }
    return NO;
}

// Whether the panel has more pixels to fill than the stream delivered.
//
// A scaler's job is to invent pixels, so this is the only honest trigger for asking
// it to run. It deliberately does not ask about the aspect ratio: MetalFX is given an
// input size and an output size, not a factor, so a window that is wider than the
// stream in a different proportion still has to have every one of its pixels
// invented. Asking for a uniform factor first is what used to answer that window with
// "no upscale required" while it was being stretched to more than twice its size.
//
// Every axis has to grow. A window shorter than the stream is not one where the
// display is asking the client to make picture, and an edge-directed upscale filter
// has no claim over a frame that is being reduced.
- (BOOL)targetNeedsUpScaleFromSourceWidth:(NSUInteger)sourceWidth
                            sourceHeight:(NSUInteger)sourceHeight
                               targetWidth:(NSUInteger)targetWidth
                              targetHeight:(NSUInteger)targetHeight
{
    if (sourceWidth == 0 || sourceHeight == 0 || targetWidth == 0 || targetHeight == 0) {
        return NO;
    }

    return targetWidth > sourceWidth && targetHeight > sourceHeight;
}

// The answer the page needs travels with the answer the renderer needs: one decision written
// once, so the sentence and the engine cannot come from different worlds. Both out-parameters may
// be declined, as the reason always could.
#define MLSetEnhancementAnswer(reportValue, reasonValue)        \
    do {                                                        \
        if (reportOut != NULL) {                              \
            *reportOut = (reportValue);                       \
        }                                                     \
        if (reasonOut != NULL) {                              \
            *reasonOut = (reasonValue);                       \
        }                                                     \
    } while (0)

- (MLActiveVideoEnhancementEngine)resolveEnhancementEngineForSourceWidth:(NSUInteger)sourceWidth
                                                             sourceHeight:(NSUInteger)sourceHeight
                                                              targetWidth:(NSUInteger)targetWidth
                                                             targetHeight:(NSUInteger)targetHeight
                                                              scaleFactor:(float *)scaleFactorOut
                                                                   reason:(NSString **)reasonOut
                                                                  report:(MLVideoEnhancementReport *)reportOut
{
    float requestedScaleFactor = [self requestedScaleFactorForSourceWidth:sourceWidth
                                                              sourceHeight:sourceHeight
                                                               targetWidth:targetWidth
                                                              targetHeight:targetHeight];
    if (scaleFactorOut != NULL) {
        *scaleFactorOut = requestedScaleFactor;
    }

    if (_requestedEnhancementMode == MLRequestedVideoEnhancementModeOff) {
        MLSetEnhancementAnswer(MLVideoEnhancementReportDisabled,
            @"enhancement disabled");
        return MLActiveVideoEnhancementEngineNone;
    }

    const BOOL needsUpScale = [self targetNeedsUpScaleFromSourceWidth:sourceWidth
                                                        sourceHeight:sourceHeight
                                                         targetWidth:targetWidth
                                                        targetHeight:targetHeight];

    if (_enableHdr) {
        MLSetEnhancementAnswer(MLVideoEnhancementReportDisabledForHdr,
            needsUpScale
                ? @"HDR stream uses direct Metal scaling to preserve HDR output"
                : @"HDR stream bypasses post-processing to preserve HDR output");
        return needsUpScale ? MLActiveVideoEnhancementEngineBasicScaling
                            : MLActiveVideoEnhancementEngineNone;
    }

    if (!needsUpScale && _requestedEnhancementMode != MLRequestedVideoEnhancementModeBasicScaling) {
        MLSetEnhancementAnswer(MLVideoEnhancementReportNoUpScaleNeeded,
            @"target size does not require upscale");
        return MLActiveVideoEnhancementEngineNone;
    }

    // The VideoToolbox scalers are offered a scale factor, so they can only take a
    // window that is the stream's own shape. MetalFX can take the window as it is,
    // and when the two disagree the log has to say which of them the window caused.
    const BOOL uniformScaleAvailable = requestedScaleFactor > 1.0f;

    // Whether the answer "not available" means the operating system, rather than the hardware or
    // the window. Nothing above this line can tell those apart, and a player on macOS 15 who is
    // told the scaler "is unavailable" will resize the window forever: the scalers are macOS 26
    // API, so that answer is a sentence about the system, and it is the only one they can act on.
    BOOL videoToolboxScalerAPIAvailable = NO;

    BOOL vtLowLatencySupported = NO;
    BOOL vtQualitySupported = NO;
    if (@available(macOS 26.0, *)) {
        videoToolboxScalerAPIAvailable = YES;
        vtLowLatencySupported = VTLowLatencySuperResolutionScalerConfiguration.isSupported &&
            [self floatScaleFactor:requestedScaleFactor
                 isSupportedByValues:[VTLowLatencySuperResolutionScalerConfiguration supportedScaleFactorsForFrameWidth:(NSInteger)sourceWidth
                                                                                                             frameHeight:(NSInteger)sourceHeight]];
        vtQualitySupported = VTSuperResolutionScalerConfiguration.isSupported &&
            [self floatScaleFactor:requestedScaleFactor
                 isSupportedByValues:VTSuperResolutionScalerConfiguration.supportedScaleFactors];
    }

    BOOL metalFXSupported = MLMetalFXIsSupported(_device);

    // One refusal, three different things a player could be told to change: the system, the
    // window's shape, or nothing at all (this size or scale factor is simply not on the scaler's
    // list, and the fallback is what the requested mode asked for when the hardware declines).
    const MLVideoEnhancementReport hardwareScalerRefusedReport =
        !videoToolboxScalerAPIAvailable ? MLVideoEnhancementReportNeedsNewerSystem
        : (uniformScaleAvailable ? MLVideoEnhancementReportFellBack
                                 : MLVideoEnhancementReportNeedsStreamShape);

    switch (_requestedEnhancementMode) {
        case MLRequestedVideoEnhancementModeAuto:
            if (vtLowLatencySupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    @"Auto selected VT low-latency super resolution");
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    uniformScaleAvailable
                        ? @"Auto selected MetalFX"
                        : @"Auto selected MetalFX for a window that is not the stream's shape");
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            MLSetEnhancementAnswer(MLVideoEnhancementReportFellBack,
                @"Auto fell back to basic scaling");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeVTLowLatencySuperResolution:
            if (vtLowLatencySupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    @"VT low-latency super resolution requested");
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                MLSetEnhancementAnswer(hardwareScalerRefusedReport,
                    !videoToolboxScalerAPIAvailable
                        ? @"VT low-latency super resolution needs macOS 26; fell back to MetalFX"
                        : (uniformScaleAvailable
                            ? @"VT low-latency super resolution unavailable; fell back to MetalFX"
                            : @"VT low-latency super resolution needs the stream's own shape; MetalFX scales this window"));
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            MLSetEnhancementAnswer(hardwareScalerRefusedReport,
                videoToolboxScalerAPIAvailable
                    ? @"VT low-latency super resolution unavailable; fell back to basic scaling"
                    : @"VT low-latency super resolution needs macOS 26; fell back to basic scaling");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeVTQualitySuperResolution:
            if (vtQualitySupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    @"VT quality super resolution requested");
                return MLActiveVideoEnhancementEngineVTQualitySuperResolution;
            }
            if (vtLowLatencySupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportFellBack,
                    @"VT quality super resolution unavailable; fell back to VT low-latency super resolution");
                return MLActiveVideoEnhancementEngineVTLowLatencySuperResolution;
            }
            if (metalFXSupported) {
                MLSetEnhancementAnswer(hardwareScalerRefusedReport,
                    !videoToolboxScalerAPIAvailable
                        ? @"VT quality super resolution needs macOS 26; fell back to MetalFX"
                        : (uniformScaleAvailable
                            ? @"VT quality super resolution unavailable; fell back to MetalFX"
                            : @"VT quality super resolution needs the stream's own shape; MetalFX scales this window"));
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            MLSetEnhancementAnswer(hardwareScalerRefusedReport,
                videoToolboxScalerAPIAvailable
                    ? @"VT quality super resolution unavailable; fell back to basic scaling"
                    : @"VT quality super resolution needs macOS 26; fell back to basic scaling");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeMetalFXQuality:
            if (metalFXSupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    uniformScaleAvailable
                        ? @"MetalFX quality requested"
                        : @"MetalFX quality requested for a window that is not the stream's shape");
                return MLActiveVideoEnhancementEngineMetalFXQuality;
            }
            MLSetEnhancementAnswer(MLVideoEnhancementReportFellBack,
                @"MetalFX quality unavailable; fell back to basic scaling");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeMetalFXPerformance:
            if (metalFXSupported) {
                MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                    uniformScaleAvailable
                        ? @"MetalFX performance requested"
                        : @"MetalFX performance requested for a window that is not the stream's shape");
                return MLActiveVideoEnhancementEngineMetalFXPerformance;
            }
            MLSetEnhancementAnswer(MLVideoEnhancementReportFellBack,
                @"MetalFX performance unavailable; fell back to basic scaling");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeBasicScaling:
            MLSetEnhancementAnswer(MLVideoEnhancementReportActive,
                @"basic scaling requested");
            return MLActiveVideoEnhancementEngineBasicScaling;
        case MLRequestedVideoEnhancementModeOff:
        default:
            MLSetEnhancementAnswer(MLVideoEnhancementReportDisabled,
                @"enhancement disabled");
            return MLActiveVideoEnhancementEngineNone;
    }
}

- (NSDictionary *)resolvedFrameProcessorAttributesWithPreferredPixelFormat:(OSType)preferredPixelFormat
                                                             baseAttributes:(NSDictionary *)baseAttributes
{
    NSDictionary *preferredAttributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(preferredPixelFormat),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    // Merged by hand rather than through CVPixelBufferCreateResolvedAttributesDictionary:
    // a frame processor's destinationPixelBufferAttributes carry the frame geometry and
    // extended-pixel edges, and the resolver refuses that combination (-6660 measured on
    // Apple M2, macOS 26). Its fallback -- the preferred attributes alone -- is a pool with
    // no width or height, which CVPixelBufferPoolCreate rejects with -6682, so every
    // interpolation output pool failed to build.
    //
    // The configuration is also the authority on the output pixel format, so the merge
    // takes it from the base rather than from the preferred attributes: a low-latency
    // interpolation destination in any format other than the one the configuration
    // advertises makes every submit fail with VTFrameProcessorProcessingError (-19740,
    // underlying -50 measured on Apple M2, macOS 26) -- the pool built, the buffers came
    // back, and not one interpolated frame was ever produced. The preferred format applies
    // only where a configuration states none.
    NSMutableDictionary *merged = [[NSMutableDictionary alloc] initWithDictionary:baseAttributes ?: @{}];
    if (merged[(id)kCVPixelBufferPixelFormatTypeKey] == nil) {
        merged[(id)kCVPixelBufferPixelFormatTypeKey] = preferredAttributes[(id)kCVPixelBufferPixelFormatTypeKey];
    }
    merged[(id)kCVPixelBufferMetalCompatibilityKey] = preferredAttributes[(id)kCVPixelBufferMetalCompatibilityKey];
    merged[(id)kCVPixelBufferIOSurfacePropertiesKey] = preferredAttributes[(id)kCVPixelBufferIOSurfacePropertiesKey];
    return merged;
}

- (BOOL)shouldUseFrameInterpolationForDisplayRefreshRate:(double)displayRefreshRate
                                                  report:(MLVideoFrameInterpolationReport *)reportOut
                                                  reason:(NSString **)reasonOut
{
    if (_requestedFrameInterpolationMode == MLRequestedVideoFrameInterpolationModeOff) {
        if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportDisabled;
        if (reasonOut != NULL) *reasonOut = @"frame interpolation disabled";
        return NO;
    }

    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced) {
        if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportRequiresMetalRenderer;
        if (reasonOut != NULL) *reasonOut = @"frame interpolation is only available in Metal Renderer";
        return NO;
    }

    if (_enableHdr) {
        if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportDisabledForHdr;
        if (reasonOut != NULL) {
            *reasonOut = @"HDR stream keeps native Metal present path; frame interpolation stays disabled";
        }
        return NO;
    }

    if (!isfinite(displayRefreshRate) || displayRefreshRate <= 0.0) {
        if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportRefreshRateUnknown;
        if (reasonOut != NULL) *reasonOut = @"display refresh rate unavailable";
        return NO;
    }

    // The same answer the settings page gives before a stream starts
    // (InterpolationCadencePolicy.h), rather than a second copy of the arithmetic that could
    // drift away from it: a warning that names a frame rate this branch then refuses is worse
    // than no warning, because the player has already done what they were told.
    double minimumRefreshRate = MLInterpolationMinimumRefreshForSourceFps((double)self.frameRate);
    if (!MLInterpolationHasCadenceHeadroom(displayRefreshRate, self.frameRate)) {
        if (!_frameInterpolationForceAdmission) {
            if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportNoCadenceHeadroom;
            if (reasonOut != NULL) *reasonOut = [NSString stringWithFormat:@"display %.2fHz matches no whole multiple of stream %d FPS doubled (%.2f Hz per displayed frame)",
                              displayRefreshRate,
                              self.frameRate,
                              minimumRefreshRate];
            return NO;
        }
        // Forced admission keeps the refusal visible: the cadence answer stays
        // logged whenever it would have applied, because the extra frames compete
        // with source frames for the same scanout slots and a player who forces
        // interpolation deserves to see what was overridden.
        _frameInterpolationCadenceForced = YES;
        Log(LOG_W, @"[video] frame interpolation forced over cadence refusal: display %.2fHz carries no whole multiple of the %.2fHz cadence stream %d FPS needs",
            displayRefreshRate, minimumRefreshRate, self.frameRate);
    } else {
        _frameInterpolationCadenceForced = NO;
    }
    // The admission pairs the negotiated rate with the refresh; the hold
    // (presentationCadenceForInterpolationHold:) additionally watches the measured source
    // rate and snaps to a whole-refresh answer when the host produces less than the
    // agreement. Two answers, two questions: can this panel carry the stream, and is the
    // content keeping up with it.

    if (reportOut != NULL) *reportOut = _frameInterpolationCadenceForced
            ? MLVideoFrameInterpolationReportActiveForced
            : MLVideoFrameInterpolationReportActive;
    return YES;
}

- (BOOL)frameInterpolationConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                 supportsSourcePixelFormat:(OSType)pixelFormat API_AVAILABLE(macos(26.0))
{
    for (NSNumber *value in configuration.frameSupportedPixelFormats) {
        if ((OSType)value.unsignedIntValue == pixelFormat) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)prepareFrameInterpolationProcessorForSourceFrame:(CVImageBufferRef)sourceFrame
                                                  report:(MLVideoFrameInterpolationReport *)reportOut
{
    if (reportOut != NULL) {
        // Anything left unanswered reads as the runtime failure the caller already knows.
        *reportOut = MLVideoFrameInterpolationReportRuntimeUnavailable;
    }
    if (sourceFrame == NULL) {
        return NO;
    }

    if (@available(macOS 26.0, *)) {
        const NSInteger sourceWidth = (NSInteger)CVPixelBufferGetWidth(sourceFrame);
        const NSInteger sourceHeight = (NSInteger)CVPixelBufferGetHeight(sourceFrame);
        const OSType sourcePixelFormat = CVPixelBufferGetPixelFormatType(sourceFrame);
        const BOOL sizeMatches = (_frameInterpolationInputWidth == sourceWidth &&
                                  _frameInterpolationInputHeight == sourceHeight);

        switch (MLFrameInterpolationPrepareActionForSource(_frameInterpolationProcessor != nil,
                                                           sizeMatches,
                                                           _frameInterpolationSourcePixelFormat,
                                                           _frameInterpolationRefusedSourcePixelFormat,
                                                           sourcePixelFormat)) {
            case MLFrameInterpolationPrepareActionReuse:
                return YES;

            case MLFrameInterpolationPrepareActionBuildOutputPool:
                if ([self ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)_frameInterpolationConfiguration
                                                           sourcePixelFormat:sourcePixelFormat]) {
                    return YES;
                }
                // The configuration refused this format. Say so once and mean it: the
                // session beside it is not broken and must survive to the next stream.
                _frameInterpolationRefusedSourcePixelFormat = sourcePixelFormat;
                if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportSourceFormatUnsupported;
                return NO;

            case MLFrameInterpolationPrepareActionSourceFormatUnsupported:
                if (reportOut != NULL) *reportOut = MLVideoFrameInterpolationReportSourceFormatUnsupported;
                return NO;

            case MLFrameInterpolationPrepareActionRequestWarmup:
                break;
        }

        [self requestFrameInterpolationWarmupForStreamWidth:sourceWidth
                                               streamHeight:sourceHeight];
        if (reportOut != NULL) *reportOut = _frameInterpolationProcessor == nil
                ? MLVideoFrameInterpolationReportWarmup
                : MLVideoFrameInterpolationReportRuntimeUnavailable;
        return NO;
    }

    return NO;
}

- (BOOL)ensureFrameInterpolationOutputPoolForConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                                         sourcePixelFormat:(OSType)sourcePixelFormat API_AVAILABLE(macos(26.0))
{
    if (configuration == nil || _frameInterpolationProcessor == nil) {
        return NO;
    }

    if (![self frameInterpolationConfiguration:configuration
                        supportsSourcePixelFormat:sourcePixelFormat]) {
        Log(LOG_W, @"[video] VT frame interpolation doesn't support source pixel format 0x%X",
            (unsigned int)sourcePixelFormat);
        return NO;
    }

    if (_frameInterpolationOutputPool != NULL &&
        _frameInterpolationSourcePixelFormat == sourcePixelFormat) {
        return YES;
    }

    if (_frameInterpolationOutputPool != NULL) {
        CFRelease(_frameInterpolationOutputPool);
        _frameInterpolationOutputPool = NULL;
    }

    NSDictionary *outputAttributes =
        [self resolvedFrameProcessorAttributesWithPreferredPixelFormat:kCVPixelFormatType_32BGRA
                                                        baseAttributes:configuration.destinationPixelBufferAttributes];
    CVPixelBufferPoolRef pool = NULL;
    CVReturn poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                  NULL,
                                                  (__bridge CFDictionaryRef)outputAttributes,
                                                  &pool);
    if (poolStatus != kCVReturnSuccess || pool == NULL) {
        Log(LOG_W, @"[video] Failed to create VT frame interpolation output pool: %d", (int)poolStatus);
        return NO;
    }

    _frameInterpolationOutputPool = pool;
    _frameInterpolationSourcePixelFormat = sourcePixelFormat;
    _interpolationOverloadStrikes = 0;
    _interpolationSuspended = NO;
    _interpolationSuspendedSinceMs = 0;
    _interpolationProbeBackoffMs = 0;
    return YES;
}

- (void)requestFrameInterpolationWarmupForStreamWidth:(NSInteger)streamWidth
                                         streamHeight:(NSInteger)streamHeight
{
    if (_requestedFrameInterpolationMode != MLRequestedVideoFrameInterpolationModeVTLowLatency ||
        _activeRendererMode != MLActiveVideoRendererModeEnhanced ||
        _enableHdr ||
        streamWidth <= 0 ||
        streamHeight <= 0) {
        return;
    }

    if (@available(macOS 26.0, *)) {
        if (_frameInterpolationProcessor != nil &&
            _frameInterpolationInputWidth == streamWidth &&
            _frameInterpolationInputHeight == streamHeight) {
            return;
        }

        if (_frameInterpolationWarmupInFlight &&
            _frameInterpolationWarmupWidth == streamWidth &&
            _frameInterpolationWarmupHeight == streamHeight) {
            return;
        }

        // A GPU with no interpolation engine answers "zero slots" for every
        // size, and an oversized request is refused the same way. That answer
        // does not change between frames, so it is remembered here per size.
        // Without it every source frame re-asked: prepareFrameInterpolation
        // called into this method on each decoded frame, the refusal branch
        // cleared the in-flight flag, and the next frame built another pair of
        // VTLowLatencyFrameInterpolationConfigurations at frame rate - two
        // hardware capability queries and a queue hop per 16ms of video on
        // every Mac without the engine. It also flipped the runtime reason
        // between two sentences as the flag alternated, and the settings page
        // status only de-duplicates on an unchanged pair, so that alternation
        // posted a main-queue notification at display rate.
        if (streamWidth == _frameInterpolationNoSlotWidth &&
            streamHeight == _frameInterpolationNoSlotHeight) {
            return;
        }

        _frameInterpolationWarmupInFlight = YES;
        _frameInterpolationWarmupWidth = streamWidth;
        _frameInterpolationWarmupHeight = streamHeight;
        NSUInteger warmupGeneration = ++_frameInterpolationWarmupGeneration;

        dispatch_async(_vtWarmupQueue, ^{
            VTLowLatencyFrameInterpolationConfiguration *configuration =
                [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:streamWidth
                                                                            frameHeight:streamHeight
                                                                numberOfInterpolatedFrames:1];
            if (configuration == nil) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    @synchronized(self) {
                        if (warmupGeneration != self->_frameInterpolationWarmupGeneration) {
                            return;
                        }
                        self->_frameInterpolationWarmupInFlight = NO;


                    }
                });
                return;
            }

            // The configuration object is created even on a GPU with no
            // interpolation hardware; what such a machine reports back is zero
            // slots. Verified on Apple M2: every request from 720p to 4K, and
            // both initialisers, came back with numberOfInterpolatedFrames == 0,
            // while startSessionWithConfiguration:error: still succeeded. Starting
            // the session anyway is exactly what let the interface claim frame
            // interpolation while no additional frame was ever produced, so the
            // slot count, not the session result, decides whether the feature runs.
            if (configuration.numberOfInterpolatedFrames < 1) {
                // Zero at this size is not yet an answer about the hardware: an
                // oversized request is refused in exactly the same way. Ask the engine
                // the question the settings matrix asks, at a size it can answer.
                NSInteger slotsAtProbeSize = configuration.numberOfInterpolatedFrames;
                if (streamWidth > ML_INTERPOLATION_PROBE_WIDTH ||
                    streamHeight > ML_INTERPOLATION_PROBE_HEIGHT) {
                    VTLowLatencyFrameInterpolationConfiguration *probe =
                        [[VTLowLatencyFrameInterpolationConfiguration alloc]
                            initWithFrameWidth:ML_INTERPOLATION_PROBE_WIDTH
                                   frameHeight:ML_INTERPOLATION_PROBE_HEIGHT
                       numberOfInterpolatedFrames:1];
                    slotsAtProbeSize = probe ? probe.numberOfInterpolatedFrames : 0;
                }
                MLInterpolationSlotVerdict verdict =
                    MLClassifyInterpolationSlots(streamWidth, streamHeight,
                                                 configuration.numberOfInterpolatedFrames,
                                                 slotsAtProbeSize);
                Log(LOG_W, @"[video] VT frame interpolation offered %ld slots for %ldx%ld and "
                           @"%ld for %dx%d (%@); staying off",
                    (long)configuration.numberOfInterpolatedFrames,
                    (long)streamWidth, (long)streamHeight,
                    (long)slotsAtProbeSize,
                    ML_INTERPOLATION_PROBE_WIDTH, ML_INTERPOLATION_PROBE_HEIGHT,
                    @(MLInterpolationSlotReason(verdict)));
                NSString *slotReason = @(MLInterpolationSlotReason(verdict));
                dispatch_async(dispatch_get_main_queue(), ^{
                    @synchronized(self) {
                        if (warmupGeneration != self->_frameInterpolationWarmupGeneration) {
                            return;
                        }
                        self->_frameInterpolationWarmupInFlight = NO;
                        // Same turn as the flag: a reader that sees the request as
                        // finished must already see the refusal, or it re-asks.
                        self->_frameInterpolationNoSlotWidth = streamWidth;
                        self->_frameInterpolationNoSlotHeight = streamHeight;
                        [self logActiveFrameInterpolationEngine:MLActiveVideoFrameInterpolationEngineNone
                                                         report:MLVideoFrameInterpolationReportForSlotVerdict(verdict)
                                                         reason:slotReason];


                    }
                });
                return;
            }

            VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
            NSError *error = nil;
            BOOL started = [processor startSessionWithConfiguration:configuration error:&error];

            dispatch_async(dispatch_get_main_queue(), ^{
                @synchronized(self) {
                    if (warmupGeneration != self->_frameInterpolationWarmupGeneration) {
                        if (started) {
                            [processor endSession];
                        }
                        return;
                    }

                    self->_frameInterpolationWarmupInFlight = NO;
                    if (!started) {
                        Log(LOG_W, @"[video] Failed to prewarm VT frame interpolation session: %@", error);
                        return;
                    }

                    if (self->_frameInterpolationProcessor != nil &&
                        self->_frameInterpolationInputWidth == streamWidth &&
                        self->_frameInterpolationInputHeight == streamHeight) {
                        [processor endSession];
                        return;
                    }

                    NSUInteger preservedWarmupGeneration = self->_frameInterpolationWarmupGeneration;
                    [self teardownFrameInterpolationProcessor];
                    self->_frameInterpolationWarmupGeneration = preservedWarmupGeneration;
                    self->_frameInterpolationWarmupInFlight = NO;
                    self->_frameInterpolationWarmupWidth = streamWidth;
                    self->_frameInterpolationWarmupHeight = streamHeight;
                    self->_frameInterpolationProcessor = processor;
                    self->_frameInterpolationConfiguration = configuration;
                    self->_frameInterpolationInputWidth = streamWidth;
                    self->_frameInterpolationInputHeight = streamHeight;
                    self->_frameInterpolationSourcePixelFormat = 0;
                    Log(LOG_I, @"[video] VT frame interpolation prewarmed for %ldx%ld",
                        (long)streamWidth,
                        (long)streamHeight);


                }
            });
        });
    }
}

- (void)resolveHDRLuminanceFromHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                             hasHostMetadata:(BOOL)hasHostHdrMetadata
                                minLuminance:(float *)minOut
                                maxLuminance:(float *)maxOut
                      maxAverageLuminance:(float *)maxAverageOut
{
    float resolvedMinLuminance = fmaxf(_hdrMinLuminance, 0.0001f);
    float resolvedMaxLuminance = fmaxf(_hdrMaxLuminance, 100.0f);
    float resolvedMaxAverageLuminance = fmaxf(_hdrMaxAverageLuminance, 1.0f);
    const BOOL manualMetadataConfigured =
        _hdrClientDisplayProfileMode == MLHDRClientDisplayProfileModeManual;

    if (hasHostHdrMetadata &&
        hostHdrMetadata != NULL &&
        _hdrMetadataSourceMode != MLHDRMetadataSourceModeClientOverride) {
        if (hostHdrMetadata->minDisplayLuminance != 0) {
            resolvedMinLuminance = fmaxf((float)hostHdrMetadata->minDisplayLuminance / 10000.0f, 0.0001f);
        }
        if (hostHdrMetadata->maxDisplayLuminance != 0) {
            resolvedMaxLuminance = fmaxf((float)hostHdrMetadata->maxDisplayLuminance, 100.0f);
        }
        if (hostHdrMetadata->maxFrameAverageLightLevel != 0) {
            resolvedMaxAverageLuminance = fmaxf((float)hostHdrMetadata->maxFrameAverageLightLevel, 1.0f);
        } else if (hostHdrMetadata->maxFullFrameLuminance != 0) {
            resolvedMaxAverageLuminance = fmaxf((float)hostHdrMetadata->maxFullFrameLuminance, 1.0f);
        }
    }

    if (_hdrMetadataSourceMode == MLHDRMetadataSourceModeClientOverride ||
        (_hdrMetadataSourceMode == MLHDRMetadataSourceModeHybrid && manualMetadataConfigured) ||
        (!hasHostHdrMetadata && manualMetadataConfigured)) {
        resolvedMinLuminance = fmaxf(_hdrMinLuminance, 0.0001f);
        resolvedMaxLuminance = fmaxf(_hdrMaxLuminance, 100.0f);
        resolvedMaxAverageLuminance = fmaxf(_hdrMaxAverageLuminance, 1.0f);
    }

    if (minOut != NULL) {
        *minOut = resolvedMinLuminance;
    }
    if (maxOut != NULL) {
        *maxOut = resolvedMaxLuminance;
    }
    if (maxAverageOut != NULL) {
        *maxAverageOut = resolvedMaxAverageLuminance;
    }
}

- (void)copyResolvedHDRStaticMetadataWithHostMetadata:(const SS_HDR_METADATA *)hostHdrMetadata
                                      hasHostMetadata:(BOOL)hasHostHdrMetadata
                                       displayInfoOut:(CFDataRef *)displayInfoOut
                                       contentInfoOut:(CFDataRef *)contentInfoOut
                                         minLuminance:(float *)minOut
                                         maxLuminance:(float *)maxOut
                               maxAverageLuminance:(float *)maxAverageOut
{
    float resolvedMinLuminance = 0.0001f;
    float resolvedMaxLuminance = 1000.0f;
    float resolvedMaxAverageLuminance = 1000.0f;
    [self resolveHDRLuminanceFromHostMetadata:hostHdrMetadata
                               hasHostMetadata:hasHostHdrMetadata
                                  minLuminance:&resolvedMinLuminance
                                  maxLuminance:&resolvedMaxLuminance
                        maxAverageLuminance:&resolvedMaxAverageLuminance];

    if (minOut != NULL) {
        *minOut = resolvedMinLuminance;
    }
    if (maxOut != NULL) {
        *maxOut = resolvedMaxLuminance;
    }
    if (maxAverageOut != NULL) {
        *maxAverageOut = resolvedMaxAverageLuminance;
    }

    const BOOL manualMetadataConfigured =
        _hdrClientDisplayProfileMode == MLHDRClientDisplayProfileModeManual;
    const BOOL shouldUseHostStaticMetadata =
        hasHostHdrMetadata &&
        hostHdrMetadata != NULL &&
        _hdrMetadataSourceMode != MLHDRMetadataSourceModeClientOverride &&
        !(_hdrMetadataSourceMode == MLHDRMetadataSourceModeHybrid && manualMetadataConfigured);

    if (displayInfoOut != NULL) {
        *displayInfoOut = shouldUseHostStaticMetadata
            ? MLCreateMasteringDisplayColorVolumeData(hostHdrMetadata)
            : MLCreateMasteringDisplayColorVolumeDataFromLuminance(resolvedMinLuminance, resolvedMaxLuminance);
    }
    if (contentInfoOut != NULL) {
        *contentInfoOut = shouldUseHostStaticMetadata
            ? MLCreateContentLightLevelInfoData(hostHdrMetadata)
            : MLCreateContentLightLevelInfoDataFromLuminance(resolvedMaxLuminance, resolvedMaxAverageLuminance);
    }
}

- (CVImageBufferRef)copyInterpolatedFrameFromPreviousSource:(CVImageBufferRef)previousSourceFrame
                                                   toSource:(CVImageBufferRef)sourceFrame
                                                processor:(id)processor
                                               outputPool:(CVPixelBufferPoolRef)outputPool
                                        previousTimestamp:(CMTime)previousTimestamp
                                    presentationTimestamp:(CMTime)presentationTimestamp
                                             outputTimeStamp:(CMTime *)outputTimeStamp
{
    if (previousSourceFrame == NULL || sourceFrame == NULL) {
        return NULL;
    }

    if (processor == nil || outputPool == NULL) return NULL;

    CVPixelBufferRef destinationBuffer = NULL;
    CVReturn createStatus = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                               outputPool,
                                                               &destinationBuffer);
    if (createStatus != kCVReturnSuccess || destinationBuffer == NULL) {
        Log(LOG_W, @"[video] Failed to allocate VT frame interpolation output buffer: %d", (int)createStatus);
        return NULL;
    }

    if (@available(macOS 26.0, *)) {
        CMTime midpointTimestamp = CMTimeAdd(previousTimestamp,
            CMTimeMultiplyByFloat64(CMTimeSubtract(presentationTimestamp, previousTimestamp), 0.5));
        VTFrameProcessorFrame *sourceProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:sourceFrame
                                    presentationTimeStamp:presentationTimestamp];
        VTFrameProcessorFrame *previousProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:previousSourceFrame
                                    presentationTimeStamp:previousTimestamp];
        VTFrameProcessorFrame *destinationProcessorFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:destinationBuffer
                                    presentationTimeStamp:midpointTimestamp];
        if (sourceProcessorFrame == nil || previousProcessorFrame == nil || destinationProcessorFrame == nil) {
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        NSError *error = nil;
        VTLowLatencyFrameInterpolationParameters *parameters =
            [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:sourceProcessorFrame
                                                                    previousFrame:previousProcessorFrame
                                                               interpolationPhase:@[@0.5f]
                                                                destinationFrames:@[destinationProcessorFrame]];
        BOOL processed = parameters != nil &&
            [(VTFrameProcessor *)processor processWithParameters:parameters error:&error];
        if (!processed) {
            Log(LOG_W, @"[video] VT frame interpolation failed: %@", error);
            CVBufferRelease(destinationBuffer);
            return NULL;
        }

        if (outputTimeStamp) *outputTimeStamp = midpointTimestamp;
        return destinationBuffer;
    }

    CVBufferRelease(destinationBuffer);
    return NULL;
}

// A slow VT task never owns the source indefinitely. Expiring staging only
// releases presentation; the task keeps the single-flight slot until it finishes.
- (void)expireInterpolationStagingIfNeeded {
    @synchronized(self) {
        if (_interpolationStagingSequence != 0 &&
            !MLEnhancementShouldWait(true, _interpolationStagingStartedAtMs,
                LiGetMillis(), _interpolationStagingBudgetMs)) {
            _interpolationStagingSequence = 0;
        }
    }
}

- (BOOL)stageInterpolatedFrameFromPreviousSource:(CVImageBufferRef)previousSourceFrame
                                        toSource:(CVImageBufferRef)sourceFrame
                                   frameSequence:(uint64_t)sourceSequence
                                   enqueueTimeMs:(uint64_t)enqueueTimeMs
                                     frameNumber:(uint32_t)frameNumber
                              displayRefreshRate:(double)displayRefreshRate
                                     measureOnly:(BOOL)measureOnly
{
    @synchronized(self) {
        if (_interpolationProcessInFlight || _currentFrame != sourceFrame ||
            _previousInterpolationSourceFrame != previousSourceFrame) return NO;
        NSString *reason = nil;
        MLVideoFrameInterpolationReport report = MLVideoFrameInterpolationReportActive;
        if (![self shouldUseFrameInterpolationForDisplayRefreshRate:displayRefreshRate
                                                             report:&report
                                                             reason:&reason]) {
            _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
            [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                             report:report
                                             reason:reason];
            return NO;
        }

        MLVideoFrameInterpolationReport copyReport = MLVideoFrameInterpolationReportRuntimeUnavailable;
        BOOL prepared = [self prepareFrameInterpolationProcessorForSourceFrame:sourceFrame report:&copyReport];
        if (!prepared) {
            // Which sentence the log keeps and which line the settings page shows are the
            // same decision, so they are made in the same branch, one branch per answer.
            // Choosing them apart is what let a running interpolator answer with the refusal
            // sentence and a per-frame failure answer "not enabled". A third answer was
            // needed here: a stream decoded in a format the interpolator will never accept.
            // It is not a broken session, it is not warming up, and it must not be torn down
            // once per frame, so it says what is true instead of borrowing a neighbour's
            // sentence.
            NSString *runtimeReason;
            MLVideoFrameInterpolationReport runtimeReport;
            if (_frameInterpolationWarmupInFlight) {
                runtimeReason = @"VT frame interpolation warmup in progress";
                runtimeReport = MLVideoFrameInterpolationReportWarmup;
            } else if (copyReport == MLVideoFrameInterpolationReportSourceFormatUnsupported) {
                runtimeReason = @"VT frame interpolation cannot accept the decoded pixel format";
                runtimeReport = MLVideoFrameInterpolationReportSourceFormatUnsupported;
            } else {
                runtimeReason = @"VT frame interpolation unavailable at runtime";
                runtimeReport = MLVideoFrameInterpolationReportRuntimeUnavailable;
            }
            if (!_frameInterpolationWarmupInFlight &&
                _frameInterpolationProcessor != nil &&
                runtimeReport != MLVideoFrameInterpolationReportSourceFormatUnsupported) {
                [self teardownFrameInterpolationProcessor];
            }
            _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
            [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                                             report:runtimeReport
                                             reason:runtimeReason];
            return NO;
        }

        if (_interpolationSuspended) {
            // Not a permanent breaker: after a growing backoff let one fresh frame
            // probe the engine again, so a temporary thermal stall can recover.
            uint64_t probeNow = LiGetMillis();
            if (!MLEnhancementProbeDue(_interpolationSuspendedSinceMs, probeNow,
                                       MAX((uint64_t)2000, _interpolationProbeBackoffMs))) {
                _activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
                [self logActiveFrameInterpolationEngine:_activeFrameInterpolationEngine
                    report:MLVideoFrameInterpolationReportPausedForProcessing
                    reason:@"VT frame interpolation paused after processing failure or overload; presenting source frames and will retry after a cooldown"];
                return NO;
            }
        }

        if (@available(macOS 26.0, *)) {
            id sourceLifetime = (__bridge_transfer id)CVBufferRetain(sourceFrame);
            id previousLifetime = (__bridge_transfer id)CVBufferRetain(previousSourceFrame);
            id poolLifetime = (__bridge_transfer id)CFRetain(_frameInterpolationOutputPool);
            id processor = _frameInterpolationProcessor;
            CMTime inputTimestamp = _currentFramePresentationTimeStamp;
            CMTime previousTimestamp = _previousInterpolationSourcePresentationTimeStamp;
            if (!CMTIME_IS_NUMERIC(inputTimestamp) || !CMTIME_IS_NUMERIC(previousTimestamp) ||
                CMTimeCompare(inputTimestamp, previousTimestamp) <= 0) return NO;
            NSUInteger generation = _interpolationProcessGeneration;
            uint64_t presentationGeneration = _actualPresentationState.generation;
            uint64_t startedAtMs = _interpolationStagingStartedAtMs;
            uint64_t budgetMs = _interpolationStagingBudgetMs;
            _interpolationProcessInFlight = YES;
            dispatch_async(_vtInterpolationQueue, ^{
                @autoreleasepool {
                    CVImageBufferRef input = (__bridge CVImageBufferRef)sourceLifetime;
                    CVImageBufferRef previous = (__bridge CVImageBufferRef)previousLifetime;
                    CVPixelBufferPoolRef pool = (__bridge CVPixelBufferPoolRef)poolLifetime;
                    BOOL runTask;
                    @synchronized(self) {
                        // A timing probe measures VT even if the source has already displayed.
                        runTask = processor == self->_frameInterpolationProcessor &&
                            generation == self->_interpolationProcessGeneration &&
                            (measureOnly || MLEnhancementMayPublish(generation, self->_interpolationProcessGeneration,
                                sourceSequence, self->_currentFrameSequence, self->_currentFrame == input,
                                self->_lastPresentedFrameSequence == sourceSequence)) &&
                            MLEnhancementShouldWait(true, startedAtMs, LiGetMillis(), budgetMs);
                    }
                    uint64_t processStartedAtMs = LiGetMillis();
                    CMTime interpolatedTimeStamp = kCMTimeInvalid;
                    CVImageBufferRef interpolatedFrame = runTask ?
                        [self copyInterpolatedFrameFromPreviousSource:previous toSource:input
                            processor:processor outputPool:pool previousTimestamp:previousTimestamp
                            presentationTimestamp:inputTimestamp outputTimeStamp:&interpolatedTimeStamp] : NULL;
                    uint64_t processFinishedAtMs = LiGetMillis();
                    uint64_t processElapsedMs = processFinishedAtMs >= processStartedAtMs
                        ? processFinishedAtMs - processStartedAtMs : UINT64_MAX;
                    @synchronized(self) {
                        // An expired source still cost compute. Charge only the
                        // processor/configuration which actually ran the call.
                        if (runTask && processor == self->_frameInterpolationProcessor &&
                            generation == self->_interpolationProcessGeneration) {
                            // A measure-only probe charges the running estimate as well as
                            // reporting it: the re-arm window is anchored to the probe's
                            // verdict, and a verdict the estimate never absorbed cannot lower
                            // itself back down. The 2246 field session healed in seconds for
                            // exactly this reason; holding the estimate out of the probe is
                            // what pinned a cold-start reading and starved the re-arm forever.
                            if (processElapsedMs != UINT64_MAX) {
                                self->_interpolationCallEmaMs = self->_interpolationCallEmaMs == 0
                                    ? processElapsedMs
                                    : (self->_interpolationCallEmaMs * 3 + processElapsedMs) / 4;
                            }
                            self->_interpolationOverloadStrikes = MLEnhancementOverloadStrikes(
                                self->_interpolationOverloadStrikes, interpolatedFrame != NULL, processElapsedMs, budgetMs);
                            self->_interpolationSuspended = self->_interpolationOverloadStrikes >= 3;
                            if (self->_interpolationSuspended) {
                                // The engine never left None while the breaker held, so
                                // the engine-change log below cannot be trusted to carry
                                // the first trip: name the measured cost here, unconditionally.
                                Log(LOG_W, @"[video] VT frame interpolation breaker tripped: %.0fms call over a %llums budget (strike %u)",
                                    (double)processElapsedMs, (unsigned long long)budgetMs,
                                    self->_interpolationOverloadStrikes);
                                self->_interpolationSuspendedSinceMs = LiGetMillis();
                                self->_interpolationProbeBackoffMs = MLEnhancementNextBackoff(
                                    self->_interpolationProbeBackoffMs, processElapsedMs);
                                self->_activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineNone;
                                [self logActiveFrameInterpolationEngine:self->_activeFrameInterpolationEngine
                                    report:MLVideoFrameInterpolationReportPausedForProcessing
                                    reason:[NSString stringWithFormat:@"VT frame interpolation paused after processing failure or overload (%.0fms call over a %.0fms budget); presenting source frames and will retry after a cooldown",
                                            (double)processElapsedMs, (double)budgetMs]];
                            } else {
                                // A healthy probe cleared the breaker: forget the backoff.
                                self->_interpolationProbeBackoffMs = 0;
                            }
                        }
                        // The re-arm window is anchored to this probe's completion whether or
                        // not the call ran: a deadline-dropped probe still ends the wait for a
                        // verdict, and anchoring only the charged runs would lock the gate
                        // while probes keep arriving that never stamp.
                        if (measureOnly && processor == self->_frameInterpolationProcessor &&
                            generation == self->_interpolationProcessGeneration) {
                            self->_interpolationGateOffProbeMs = LiGetMillis();
                        }
                        self->_interpolationProcessInFlight = NO;
                        BOOL current = processor == self->_frameInterpolationProcessor &&
                            MLEnhancementMayPublish(generation, self->_interpolationProcessGeneration,
                                sourceSequence, self->_currentFrameSequence, self->_currentFrame == input,
                                self->_lastPresentedFrameSequence == sourceSequence);
                        if (presentationGeneration == self->_actualPresentationState.generation &&
                            self->_interpolationStagingSequence == sourceSequence)
                            self->_interpolationStagingSequence = 0;
                        if (measureOnly || !current || !interpolatedFrame || self->_interpolationSuspended ||
                            !MLEnhancementShouldWait(true, startedAtMs, LiGetMillis(), budgetMs)) {
                            if (interpolatedFrame) CVBufferRelease(interpolatedFrame);
                            // Preserve the paused processor identity. Retiring here
                            // would let the next source rewarm and fail at frame rate.
                        } else {
                            if (self->_pendingInterpolatedFrame) {
                                CVBufferRelease(self->_pendingInterpolatedFrame);
                            }
                            self->_pendingInterpolatedFrame = interpolatedFrame;
                            self->_pendingInterpolatedPresentationTimeStamp = interpolatedTimeStamp;
                            self->_pendingInterpolatedEnqueueTimeMs = enqueueTimeMs;
                            self->_pendingInterpolatedFrameNumber = frameNumber;
                            self->_pendingInterpolatedForSourceSequence = sourceSequence;
                            self->_pendingInterpolatedPresented = NO;
                            self->_deferredCurrentSourceSequence = sourceSequence;

                            self->_activeFrameInterpolationEngine = MLActiveVideoFrameInterpolationEngineVTLowLatency;
                            if (self->_frameInterpolationCadenceForced) {
                                // The engine runs because the player asked for it, not because the cadence
                                // allowed it. Say which of the two it is: collapsing this into the quiet
                                // success sentence is how a forced session would read as an ordinary one.
                                [self logActiveFrameInterpolationEngine:self->_activeFrameInterpolationEngine
                                                                 report:MLVideoFrameInterpolationReportActiveForced
                                                                 reason:@"forced interpolation over a cadence refusal; see the forced-over-cadence warning for the measured rates"];
                            } else {
                                [self logActiveFrameInterpolationEngine:self->_activeFrameInterpolationEngine
                                                                 report:MLVideoFrameInterpolationReportActive
                                                                 reason:[NSString stringWithFormat:@"display %.2fHz carries %d FPS doubled on whole refreshes",
                                                                         displayRefreshRate,
                                                                         self.frameRate]];
                            }
                        }
                    }
                    [self requestEnhancedDrawForGeneration:presentationGeneration];
                }
            });
            return YES;
        }
        return NO;
    }
}

// The hold, in seconds, that an interpolated present should ask the window server for, and
// the output frame rate that hold is the mirror of. Zero answers "no hold": a stream that
// does not interpolate gets its frames on the host's cadence and any hold added this side is
// latency nobody asked for, and a stream whose pairing the cadence policy refuses must not
// get a hold invented here -- the refusal already says this pairing cannot be smooth, and
// holding each frame for one refresh of a cadence that cannot carry it is how a wrong number
// gets dressed up as a fix. When the policy admits the pairing, the answer is exact: the
// doubled cadence is only smooth when every frame -- source and interpolated alike -- owns
// exactly k whole refreshes, so the hold is k measured refresh periods, which is the frame's
// own share of the panel and nothing else. This is the minimal answer to the presentation
// gap the honey feel pointed at: before it, every present went out unpaced and the window
// server decided how long each frame lasted, which is exactly the decision the panel must
// not be left to make on its own.
- (BOOL)presentationCadenceForInterpolationHold:(CFTimeInterval *)holdSecondsOut
                                     outputFps:(NSInteger *)outputFpsOut
{
    if (holdSecondsOut != NULL) {
        *holdSecondsOut = 0.0;
    }
    if (outputFpsOut != NULL) {
        *outputFpsOut = 0;
    }
    if (_requestedFrameInterpolationMode == MLRequestedVideoFrameInterpolationModeOff ||
        _activeFrameInterpolationEngine != MLActiveVideoFrameInterpolationEngineVTLowLatency ||
        _lastDisplayRefreshRate <= 0.0 ||
        self.frameRate <= 0) {
        _activeCadenceRefreshesPerFrame = 1;
        return NO;
    }
    if (!MLInterpolationHasCadenceHeadroom(_lastDisplayRefreshRate, self.frameRate)) {
        _activeCadenceRefreshesPerFrame = 1;
        return NO;
    }
    long long refreshesPerFrame;
    if (_measuredSourceFpsEma > 0.0 && _measuredSourceFpsEma < (double)self.frameRate * 0.9) {
        // The host is not producing the negotiated rate, so the negotiated cadence no
        // longer describes what the panel is actually being handed: one interpolated
        // frame per source pair caps the output at twice the measured rate, and a hold
        // computed for the agreement leaves that real output at a non-integer number of
        // refreshes -- frame gaps alternating between two and three scans, the beat a
        // player reads as jitter. Snap to the whole-refresh hold whose implied output
        // rate sits closest to the real production instead.
        // The production answer is the measured source rate plus the measured interpolation
        // rate, not a full interpolation assumption: the field session interpolated at a
        // ~50% success rate, and the assumed 72 FPS made the 60 FPS grid outrun the 52 FPS
        // the panel was actually being handed -- the short/long dwell alternation that read
        // as the second beat. Before the first window the assumption stands in, so a
        // decision made at stream start is not a no-hold.
        const double productionFps = _measuredInterpolatedFpsEma > 0.0
            ? _measuredSourceFpsEma + MIN(_measuredInterpolatedFpsEma, _measuredSourceFpsEma)
            : _measuredSourceFpsEma + MIN(_measuredSourceFpsEma, (double)self.frameRate);
        long long candidate = MLInterpolationSnappedRefreshesPerFrame(_lastDisplayRefreshRate, productionFps);
        // The snap's grid has no memory: a measured rate sitting on a grid boundary makes
        // the one-second windows swing the EMA across it every other window, and the hold
        // flips between the two adjacent grids -- the 45/36 FPS beat the field session read
        // as a second jitter. Hold the grid that is already active unless the candidate is
        // clearly closer to the real production: inside a dead zone the standing answer
        // wins, so the boundary can wobble without the panel feeling it.
        refreshesPerFrame = _activeCadenceRefreshesPerFrame;
        if (refreshesPerFrame < 2 || refreshesPerFrame > 6 || refreshesPerFrame != candidate) {
            const double currentImplied = _lastDisplayRefreshRate / (double)refreshesPerFrame;
            const double candidateImplied = _lastDisplayRefreshRate / (double)candidate;
            const double currentError = productionFps > currentImplied ? productionFps - currentImplied : currentImplied - productionFps;
            const double candidateError = productionFps > candidateImplied ? productionFps - candidateImplied : candidateImplied - productionFps;
            // The dead zone scales with the grid's own implied rate, not a fixed number of
            // frames. A fixed 4 FPS held the 45/36 boundary but let the 60/36 boundary wobble:
            // a 35 FPS source whose interpolation success swings 15-25 FPS drags production
            // across the 60 FPS grid's whole 30 FPS error band, and the hold flipped 98 times
            // in one session -- the beat the player reads as jitter. One third of the implied
            // rate keeps a wobble inside the standing grid (30 FPS grid: 10 FPS band) while a
            // real move to a neighbouring grid still wins, because a neighbour differs by a
            // whole implied-rate step, far more than the band.
            const double deadZone = currentImplied / 3.0;
            refreshesPerFrame = (candidateError + deadZone < currentError) ? candidate : refreshesPerFrame;
        }
        if (!_cadenceSnapLogged) {
            Log(LOG_W, @"[video] Presentation cadence snapped: agreement %d FPS, measured source %.1f FPS, measured interpolation %.1f FPS, output production %.0f FPS, holding %lld refresh(es) on %.2f Hz",
                (int)self.frameRate, _measuredSourceFpsEma, _measuredInterpolatedFpsEma, productionFps, refreshesPerFrame, _lastDisplayRefreshRate);
            _cadenceSnapLogged = YES;
        }
    } else {
        const double ratio = _lastDisplayRefreshRate / ((double)self.frameRate * 2.0);
        refreshesPerFrame = llround(ratio);
    }
    if (refreshesPerFrame < 1) {
        _activeCadenceRefreshesPerFrame = 1;
        return NO;
    }
    _activeCadenceRefreshesPerFrame = refreshesPerFrame;
    const CFTimeInterval hold = (CFTimeInterval)refreshesPerFrame / _lastDisplayRefreshRate;
    if (holdSecondsOut != NULL) {
        *holdSecondsOut = hold;
    }
    // The log names the output rate whether or not the caller asked for it. The enhanced
    // present only needs the hold and passes NULL for the rate; reading the answer back
    // through the caller's pointer printed "0 FPS output" on every admitted frame, which
    // is a log line that contradicts the admission it is supposed to document.
    const NSInteger outputFps = (NSInteger)llround(_lastDisplayRefreshRate / (double)refreshesPerFrame);
    if (outputFpsOut != NULL) {
        *outputFpsOut = outputFps;
    }

    // The field log printed 4786 copies of this line per 7 minutes: the panel refresh
    // rate re-quantises every display-link tick, so a nanosecond key changes on a wobble
    // that the printed millisecond value already rounds away. Key on what is printed.
    const int64_t holdMs = (int64_t)llround(hold * 1000.0);
    if (_lastLoggedPresentationHoldMs != holdMs || _lastLoggedPresentationHoldFps != outputFps) {
        _lastLoggedPresentationHoldMs = holdMs;
        _lastLoggedPresentationHoldFps = outputFps;
        Log(LOG_I, @"[video] Presentation cadence bound: each frame held %.3fms on %.2fHz display at %d FPS output",
            hold * 1000.0,
            _lastDisplayRefreshRate,
            (int)outputFps);
    }
    return YES;
}

- (void)cachePresentedInterpolationSourceFrame:(CVImageBufferRef)sourceFrame
                        presentationTimeStamp:(CMTime)presentationTimeStamp
{
    if (sourceFrame == NULL) {
        return;
    }

    @synchronized(self) {
        if (_previousInterpolationSourceFrame) {
            CVBufferRelease(_previousInterpolationSourceFrame);
        }
        _previousInterpolationSourceFrame = CVBufferRetain(sourceFrame);
        _previousInterpolationSourcePresentationTimeStamp = presentationTimeStamp;
    }
}

- (BOOL)prepareFrameProcessorForEngine:(MLActiveVideoEnhancementEngine)engine
                           sourceWidth:(NSUInteger)sourceWidth
                          sourceHeight:(NSUInteger)sourceHeight
                           scaleFactor:(float)scaleFactor
                         warmupPending:(BOOL *)warmupPending
{
    if (warmupPending != NULL) {
        *warmupPending = NO;
    }

    if (engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
        engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
        [self teardownEnhancementProcessor];
        return NO;
    }

    if (@available(macOS 26.0, *)) {
        if (_frameProcessor != nil &&
            _frameProcessorEngine == engine &&
            _frameProcessorInputWidth == (NSInteger)sourceWidth &&
            _frameProcessorInputHeight == (NSInteger)sourceHeight &&
            fabsf(_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
            return YES;
        }

        if (_enhancementWarmupInFlight &&
            _enhancementWarmupEngine == engine &&
            _enhancementWarmupWidth == (NSInteger)sourceWidth &&
            _enhancementWarmupHeight == (NSInteger)sourceHeight &&
            fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
            if (warmupPending != NULL) {
                *warmupPending = YES;
            }
            return NO;
        }

        [self requestEnhancementWarmupForEngine:engine
                                    sourceWidth:sourceWidth
                                   sourceHeight:sourceHeight
                                    scaleFactor:scaleFactor];
        if (_enhancementWarmupInFlight &&
            _enhancementWarmupEngine == engine &&
            _enhancementWarmupWidth == (NSInteger)sourceWidth &&
            _enhancementWarmupHeight == (NSInteger)sourceHeight &&
            fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
            if (warmupPending != NULL) {
                *warmupPending = YES;
            }
        }
        return NO;
    }

    return NO;
}

- (void)requestEnhancementWarmupForEngine:(MLActiveVideoEnhancementEngine)engine
                              sourceWidth:(NSInteger)sourceWidth
                             sourceHeight:(NSInteger)sourceHeight
                              scaleFactor:(float)scaleFactor
{
    @synchronized(self) {
        if ((engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
             engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) ||
            sourceWidth <= 0 ||
            sourceHeight <= 0 ||
            scaleFactor <= 1.0f) {
            return;
        }

        if (@available(macOS 26.0, *)) {
            if (_frameProcessor != nil &&
                _frameProcessorEngine == engine &&
                _frameProcessorInputWidth == sourceWidth &&
                _frameProcessorInputHeight == sourceHeight &&
                fabsf(_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
                return;
            }

            if (_enhancementWarmupInFlight &&
                _enhancementWarmupEngine == engine &&
                _enhancementWarmupWidth == sourceWidth &&
                _enhancementWarmupHeight == sourceHeight &&
                fabsf(_enhancementWarmupScaleFactor - scaleFactor) < 0.02f) {
                return;
            }

            _enhancementWarmupInFlight = YES;
            _enhancementWarmupWidth = sourceWidth;
            _enhancementWarmupHeight = sourceHeight;
            _enhancementWarmupScaleFactor = scaleFactor;
            _enhancementWarmupEngine = engine;
            NSUInteger warmupGeneration = ++_enhancementWarmupGeneration;

            dispatch_async(_vtWarmupQueue, ^{
                id configuration = nil;
                if (engine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution) {
                    configuration =
                        [[VTLowLatencySuperResolutionScalerConfiguration alloc] initWithFrameWidth:sourceWidth
                                                                                       frameHeight:sourceHeight
                                                                                       scaleFactor:scaleFactor];
                } else {
                    configuration =
                        [[VTSuperResolutionScalerConfiguration alloc] initWithFrameWidth:sourceWidth
                                                                             frameHeight:sourceHeight
                                                                             scaleFactor:(NSInteger)lroundf(scaleFactor)
                                                                               inputType:VTSuperResolutionScalerConfigurationInputTypeVideo
                                                                      usePrecomputedFlow:NO
                                                                   qualityPrioritization:VTSuperResolutionScalerConfigurationQualityPrioritizationNormal
                                                                                revision:VTSuperResolutionScalerConfiguration.defaultRevision];
                    if ([configuration respondsToSelector:@selector(configurationModelStatus)]) {
                        NSInteger modelStatus = (NSInteger)[configuration configurationModelStatus];
                        if (modelStatus != 2) {
                            dispatch_async(dispatch_get_main_queue(), ^{
                                if (warmupGeneration != self->_enhancementWarmupGeneration) {
                                    return;
                                }
                                self->_enhancementWarmupInFlight = NO;
                                Log(LOG_W, @"[video] VT quality super-resolution model not ready (status=%ld)", (long)modelStatus);
                            });
                            return;
                        }
                    }
                }

                if (configuration == nil) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (warmupGeneration != self->_enhancementWarmupGeneration) {
                            return;
                        }
                        self->_enhancementWarmupInFlight = NO;
                    });
                    return;
                }

                VTFrameProcessor *processor = [[VTFrameProcessor alloc] init];
                NSError *error = nil;
                BOOL started = [processor startSessionWithConfiguration:configuration error:&error];
                CVPixelBufferPoolRef pool = NULL;
                CVReturn poolStatus = kCVReturnError;

                if (started) {
                    NSDictionary *outputAttributes =
                        [self resolvedFrameProcessorAttributesWithPreferredPixelFormat:kCVPixelFormatType_32BGRA
                                                                        baseAttributes:[configuration destinationPixelBufferAttributes]];
                    poolStatus = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                                         NULL,
                                                         (__bridge CFDictionaryRef)outputAttributes,
                                                         &pool);
                    if (poolStatus != kCVReturnSuccess || pool == NULL) {
                        [processor endSession];
                        started = NO;
                    }
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    @synchronized(self) {
                        if (warmupGeneration != self->_enhancementWarmupGeneration) {
                            if (started) {
                                [processor endSession];
                            }
                            if (pool != NULL) {
                                CFRelease(pool);
                            }
                            return;
                        }

                        self->_enhancementWarmupInFlight = NO;
                        if (!started) {
                            if (poolStatus != kCVReturnSuccess && pool == NULL) {
                                Log(LOG_W, @"[video] Failed to prewarm VT frame processor output pool: %d", (int)poolStatus);
                            } else {
                                Log(LOG_W, @"[video] Failed to prewarm VT frame processor session: %@", error);
                            }
                            return;
                        }

                        if (self->_frameProcessor != nil &&
                            self->_frameProcessorEngine == engine &&
                            self->_frameProcessorInputWidth == sourceWidth &&
                            self->_frameProcessorInputHeight == sourceHeight &&
                            fabsf(self->_frameProcessorScaleFactor - scaleFactor) < 0.02f) {
                            [processor endSession];
                            if (pool != NULL) {
                                CFRelease(pool);
                            }
                            return;
                        }

                        NSUInteger preservedWarmupGeneration = self->_enhancementWarmupGeneration;
                        [self teardownEnhancementProcessor];
                        self->_enhancementWarmupGeneration = preservedWarmupGeneration;
                        self->_enhancementWarmupInFlight = NO;
                        self->_enhancementWarmupWidth = sourceWidth;
                        self->_enhancementWarmupHeight = sourceHeight;
                        self->_enhancementWarmupScaleFactor = scaleFactor;
                        self->_enhancementWarmupEngine = engine;
                        self->_frameProcessor = processor;
                        self->_frameProcessorConfiguration = configuration;
                        self->_frameProcessorOutputPool = pool;
                        self->_frameProcessorEngine = engine;
                        self->_frameProcessorInputWidth = sourceWidth;
                        self->_frameProcessorInputHeight = sourceHeight;
                        self->_frameProcessorScaleFactor = scaleFactor;
                        Log(LOG_I, @"[video] %@ prewarmed for %ldx%ld scale=%.2f",
                            MLVideoEnhancementEngineName(engine),
                            (long)sourceWidth,
                            (long)sourceHeight,
                            scaleFactor);
                    }
                });
            });
        }
    }
}


- (CVImageBufferRef)copyFrameUsingFrameProcessorIfNeeded:(CVImageBufferRef)sourceFrame
                                         activeEnhancement:(MLActiveVideoEnhancementEngine)engine
                                              scaleFactor:(float)scaleFactor
                                             frameSequence:(uint64_t)frameSequence
                                     presentationTimeStamp:(CMTime)presentationTimeStamp
                                          interpolatedFrame:(BOOL)isInterpolated
                                            warmupPending:(BOOL *)warmupPending
                                        processingPending:(BOOL *)processingPending
                                            waitForOutput:(BOOL *)waitForOutput
{
    if (warmupPending) *warmupPending = NO;
    if (processingPending) *processingPending = NO;
    if (waitForOutput) *waitForOutput = NO;
    if (sourceFrame == NULL) return NULL;
    if (engine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
        engine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
        return NULL;
    }

    @synchronized(self) {
        if (![self prepareFrameProcessorForEngine:engine
                                     sourceWidth:CVPixelBufferGetWidth(sourceFrame)
                                    sourceHeight:CVPixelBufferGetHeight(sourceFrame)
                                     scaleFactor:scaleFactor
                                   warmupPending:warmupPending]) return NULL;
        if (_frameProcessorOutputPool == NULL || _frameProcessor == nil) return NULL;
        if (_enhancementSuspended) {
            // Keep the session identity: automatic fallback must not reset the
            // breaker and recreate a failing/overloaded processor every frame.
            // After a growing backoff one frame probes the processor again, so a
            // thermal/scaled-frame stall is not a permanent session-long breaker.
            uint64_t probeNow = LiGetMillis();
            if (!MLEnhancementProbeDue(_enhancementSuspendedWhenMs, probeNow,
                                       MAX((uint64_t)2000, _enhancementProbeBackoffMs))) {
                if (processingPending) *processingPending = YES;
                return NULL;
            }
        }
        if (_enhancementResultFrame && _enhancementResultSourceFrame == sourceFrame &&
            _enhancementResultSequence == frameSequence) {
            return CVBufferRetain(_enhancementResultFrame);
        }
        if ((isInterpolated ? _enhancementFailedInterpolatedSequence : _enhancementFailedSequence) == frameSequence) {
            // The source and generated midpoint share a sequence, not a failure.
            // An expired/failed input must fall back without requeueing it or
            // retiring the session and resetting its overload history.
            if (processingPending) *processingPending = YES;
            return NULL;
        }
        uint64_t nowMs = LiGetMillis();
        // At most one display period of CPU wait, serviced by refresh retries,
        // not a blocking main-thread wait. Newer sources bypass the old task.
        double outputRate = MAX(_lastDisplayRefreshRate, (double)MAX(self.frameRate, 1));
        uint64_t budgetMs = MAX((uint64_t)1, (uint64_t)floor(1000.0 / outputRate));
        if (_enhancementProcessInFlight) {
            if (processingPending) *processingPending = YES;
            if (waitForOutput) *waitForOutput = MLEnhancementShouldWait(
                _enhancementTaskSourceFrame == sourceFrame && _enhancementTaskSequence == frameSequence,
                _enhancementTaskStartedAtMs, nowMs, budgetMs);
            return NULL;
        }
        if (@available(macOS 26.0, *)) {
            // ARC-backed CF snapshots remain alive through the queued task even
            // when stop retires all renderer-owned references immediately.
            id inputLifetime = (__bridge_transfer id)CVBufferRetain(sourceFrame);
            id poolLifetime = (__bridge_transfer id)CFRetain(_frameProcessorOutputPool);
            id previousSourceLifetime = _previousEnhancedSourceFrame
                ? (__bridge_transfer id)CVBufferRetain(_previousEnhancedSourceFrame) : nil;
            id previousOutputLifetime = _previousEnhancedOutputFrame
                ? (__bridge_transfer id)CVBufferRetain(_previousEnhancedOutputFrame) : nil;
            CMTime previousTimestamp = _previousEnhancedPresentationTimeStamp;
            CMTime inputTimestamp = CMTIME_IS_NUMERIC(presentationTimeStamp) ? presentationTimeStamp : kCMTimeZero;
            id processor = _frameProcessor;
            NSUInteger generation = _enhancementProcessGeneration;
            uint64_t presentationGeneration = _actualPresentationState.generation;
            _enhancementProcessInFlight = YES;
            _enhancementTaskSourceFrame = sourceFrame;
            _enhancementTaskSequence = frameSequence;
            _enhancementTaskStartedAtMs = nowMs;
            if (processingPending) *processingPending = YES;
            if (waitForOutput) *waitForOutput = YES;

            dispatch_async(_vtEnhancementQueue, ^{
                @autoreleasepool {
                    CVImageBufferRef input = (__bridge CVImageBufferRef)inputLifetime;
                    CVPixelBufferPoolRef pool = (__bridge CVPixelBufferPoolRef)poolLifetime;
                    CVPixelBufferRef output = NULL;
                    BOOL processed = NO;
                    NSError *error = nil;
                    // A superseded or expired queued task never starts VT.
                    BOOL currentTask = NO;
                    @synchronized(self) {
                        BOOL inputIsCurrent = isInterpolated
                            ? self->_pendingInterpolatedFrame == input && self->_pendingInterpolatedForSourceSequence == frameSequence
                            : self->_currentFrame == input;
                        BOOL alreadySubmitted = isInterpolated ? self->_pendingInterpolatedPresented
                            : self->_lastPresentedFrameSequence == frameSequence;
                        currentTask = processor == self->_frameProcessor &&
                            MLEnhancementMayPublish(generation, self->_enhancementProcessGeneration,
                                frameSequence, self->_currentFrameSequence, inputIsCurrent, alreadySubmitted) &&
                            MLEnhancementShouldWait(true, nowMs, LiGetMillis(), budgetMs);
                    }
                    uint64_t processStartedAtMs = LiGetMillis();
                    if (currentTask && CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &output) == kCVReturnSuccess && output) {
                        VTFrameProcessorFrame *source = [[VTFrameProcessorFrame alloc] initWithBuffer:input presentationTimeStamp:inputTimestamp];
                        VTFrameProcessorFrame *destination = [[VTFrameProcessorFrame alloc] initWithBuffer:output presentationTimeStamp:inputTimestamp];
                        if (source && destination) {
                            if (engine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution) {
                                VTLowLatencySuperResolutionScalerParameters *parameters =
                                    [[VTLowLatencySuperResolutionScalerParameters alloc] initWithSourceFrame:source destinationFrame:destination];
                                processed = parameters && [(VTFrameProcessor *)processor processWithParameters:parameters error:&error];
                            } else {
                                VTFrameProcessorFrame *previousSource = nil;
                                VTFrameProcessorFrame *previousOutput = nil;
                                if (previousSourceLifetime && previousOutputLifetime &&
                                    CMTIME_IS_NUMERIC(previousTimestamp) && CMTimeCompare(previousTimestamp, inputTimestamp) < 0) {
                                    previousSource = [[VTFrameProcessorFrame alloc] initWithBuffer:(__bridge CVImageBufferRef)previousSourceLifetime presentationTimeStamp:previousTimestamp];
                                    previousOutput = [[VTFrameProcessorFrame alloc] initWithBuffer:(__bridge CVImageBufferRef)previousOutputLifetime presentationTimeStamp:previousTimestamp];
                                }
                                VTSuperResolutionScalerParameters *parameters =
                                    [[VTSuperResolutionScalerParameters alloc] initWithSourceFrame:source
                                        previousFrame:previousSource previousOutputFrame:previousOutput opticalFlow:nil
                                        submissionMode:(previousSource && previousOutput ? VTSuperResolutionScalerParametersSubmissionModeSequential : VTSuperResolutionScalerParametersSubmissionModeRandom)
                                        destinationFrame:destination];
                                processed = parameters && [(VTFrameProcessor *)processor processWithParameters:parameters error:&error];
                            }
                        }
                    }
                    uint64_t processFinishedAtMs = LiGetMillis();
                    uint64_t processElapsedMs = processFinishedAtMs >= processStartedAtMs
                        ? processFinishedAtMs - processStartedAtMs : UINT64_MAX;
                    BOOL retryDraw = NO;
                    @synchronized(self) {
                        // Even an obsolete source consumed compute. Account for it,
                        // but never let a retired processor poison a newer session.
                        if (currentTask && processor == self->_frameProcessor &&
                            generation == self->_enhancementProcessGeneration) {
                            self->_enhancementOverloadStrikes = MLEnhancementOverloadStrikes(
                                self->_enhancementOverloadStrikes, processed, processElapsedMs, budgetMs);
                            self->_enhancementSuspended = self->_enhancementOverloadStrikes >= 3;
                            if (self->_enhancementSuspended) {
                                self->_enhancementSuspendedWhenMs = LiGetMillis();
                                self->_enhancementProbeBackoffMs = MLEnhancementNextBackoff(
                                    self->_enhancementProbeBackoffMs, processElapsedMs);
                                Log(LOG_W, @"[video] VT enhancement paused for this configuration: processed=%d elapsed=%llu ms budget=%llu ms backoff=%llu ms",
                                    processed, (unsigned long long)processElapsedMs, (unsigned long long)budgetMs,
                                    (unsigned long long)self->_enhancementProbeBackoffMs);
                                retryDraw = YES;
                            } else {
                                // A healthy probe cleared the breaker: forget the backoff.
                                self->_enhancementProbeBackoffMs = 0;
                            }
                        }
                        self->_enhancementProcessInFlight = NO;
                        self->_enhancementTaskSourceFrame = NULL;
                        BOOL inputIsCurrent = isInterpolated
                            ? self->_pendingInterpolatedFrame == input && self->_pendingInterpolatedForSourceSequence == frameSequence
                            : self->_currentFrame == input;
                        BOOL alreadySubmitted = isInterpolated ? self->_pendingInterpolatedPresented
                            : self->_lastPresentedFrameSequence == frameSequence;
                        BOOL eligible = processor == self->_frameProcessor &&
                            MLEnhancementMayPublish(generation, self->_enhancementProcessGeneration,
                                frameSequence, self->_currentFrameSequence, inputIsCurrent, alreadySubmitted);
                        BOOL publish = eligible && MLEnhancementShouldWait(true, nowMs, LiGetMillis(), budgetMs);
                        if (publish && processed && output && !self->_enhancementSuspended) {
                            if (self->_enhancementResultFrame) CVBufferRelease(self->_enhancementResultFrame);
                            if (self->_enhancementResultSourceFrame) CVBufferRelease(self->_enhancementResultSourceFrame);
                            self->_enhancementResultFrame = CVBufferRetain(output);
                            self->_enhancementResultSourceFrame = CVBufferRetain(input);
                            self->_enhancementResultSequence = frameSequence;
                            if (engine == MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
                                [self releasePreviousEnhancedFrames];
                                self->_previousEnhancedSourceFrame = CVBufferRetain(input);
                                self->_previousEnhancedOutputFrame = CVBufferRetain(output);
                                self->_previousEnhancedPresentationTimeStamp = inputTimestamp;
                            }
                            retryDraw = YES;
                        } else if (eligible) {
                            // Queue delay and processing share one presentation budget.
                            // Do not retry this source, even if VT was skipped entirely.
                            if (isInterpolated) self->_enhancementFailedInterpolatedSequence = frameSequence;
                            else self->_enhancementFailedSequence = frameSequence;
                            if (currentTask && !processed) Log(LOG_W, @"[video] Asynchronous VT enhancement failed: %@", error);
                            retryDraw = YES;
                        }
                    }
                    if (output) CVBufferRelease(output);
                    if (retryDraw) [self requestEnhancedDrawForGeneration:presentationGeneration];
                }
            });
        }
    }
    return NULL;
}

- (MTLPixelFormat)metalLumaPlaneFormatForPixelBuffer:(CVPixelBufferRef)pixelBuffer
{
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
    switch (pixelFormat) {
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return MTLPixelFormatR16Unorm;
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        default:
            return MTLPixelFormatR8Unorm;
    }
}

- (MTLPixelFormat)metalChromaPlaneFormatForPixelBuffer:(CVPixelBufferRef)pixelBuffer
{
    OSType pixelFormat = CVPixelBufferGetPixelFormatType(pixelBuffer);
    switch (pixelFormat) {
        case kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr10BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr16BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr10BiPlanarFullRange:
            return MTLPixelFormatRG16Unorm;
        case kCVPixelFormatType_422YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_422YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_444YpCbCr8BiPlanarFullRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange:
        case kCVPixelFormatType_420YpCbCr8BiPlanarFullRange:
        default:
            return MTLPixelFormatRG8Unorm;
    }
}

- (BOOL)encodePresentFromTexture:(id<MTLTexture>)sourceTexture
                    toDrawable:(id<CAMetalDrawable>)drawable
                  commandBuffer:(id<MTLCommandBuffer>)commandBuffer
{
    if (sourceTexture == nil || drawable == nil || commandBuffer == nil || _blitRenderPipelineState == nil) {
        return NO;
    }

    MTLRenderPassDescriptor *passDescriptor = [MTLRenderPassDescriptor renderPassDescriptor];
    passDescriptor.colorAttachments[0].texture = drawable.texture;
    // The content rectangle does not cover the drawable when the window's shape and
    // the stream's shape disagree, and whatever the drawable carried then belongs to
    // no picture at all: left as DontCare it shows the previous frame's leftovers in
    // the bars. Clear to black, which is what a letterbox is supposed to read as.
    passDescriptor.colorAttachments[0].loadAction = MTLLoadActionClear;
    passDescriptor.colorAttachments[0].clearColor = MTLClearColorMake(0.0, 0.0, 0.0, 1.0);
    passDescriptor.colorAttachments[0].storeAction = MTLStoreActionStore;

    id<MTLRenderCommandEncoder> renderEncoder = [commandBuffer renderCommandEncoderWithDescriptor:passDescriptor];
    if (renderEncoder == nil) {
        return NO;
    }

    [renderEncoder setRenderPipelineState:_blitRenderPipelineState];
    [renderEncoder setFragmentTexture:sourceTexture atIndex:0];
    const MLContentRect content = MLContentRectForSource((NSUInteger)sourceTexture.width,
                                                        (NSUInteger)sourceTexture.height,
                                                        (NSUInteger)drawable.texture.width,
                                                        (NSUInteger)drawable.texture.height);
    [renderEncoder setViewport:MLViewportForContent(content)];
    [renderEncoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [renderEncoder endEncoding];
    return YES;
}

- (BOOL)encodeMetalFXScalingFromTexture:(id<MTLTexture>)sourceTexture
                              engine:(MLActiveVideoEnhancementEngine)engine
                              toView:(MTKView *)view
                        commandBuffer:(id<MTLCommandBuffer>)commandBuffer
                            drawable:(id<CAMetalDrawable>)drawable
{
    if (sourceTexture == nil || view == nil || commandBuffer == nil || drawable == nil) {
        return NO;
    }

    if (!MLMetalFXIsSupported(_device)) {
        return NO;
    }

#if ML_HAS_METALFX
    if (@available(macOS 13.0, *)) {
        MTLFXSpatialScalerColorProcessingMode colorMode =
            _enableHdr ? MTLFXSpatialScalerColorProcessingModeHDR : MTLFXSpatialScalerColorProcessingModePerceptual;

        // A scaler that is handed the whole drawable produces drawable-sized output,
        // which is a picture that has already been stretched before the blit ever sees
        // it: the viewport cannot put back a shape the scaler discarded. The scaler is
        // therefore asked for the content rectangle, so its output keeps the stream's
        // shape and the blit only has to centre it.
        const MLContentRect content = MLContentRectForSource((NSUInteger)sourceTexture.width,
                                                            (NSUInteger)sourceTexture.height,
                                                            (NSUInteger)drawable.texture.width,
                                                            (NSUInteger)drawable.texture.height);

        if (_spatialScaler
            && ([_spatialScaler inputWidth] != sourceTexture.width
                || [_spatialScaler inputHeight] != sourceTexture.height
                || [_spatialScaler outputWidth] != content.width
                || [_spatialScaler outputHeight] != content.height
                || [_spatialScaler colorTextureFormat] != sourceTexture.pixelFormat
                || [_spatialScaler outputTextureFormat] != view.colorPixelFormat
                || [_spatialScaler colorProcessingMode] != colorMode)) {
            _spatialScaler = nil;
        }

        if (!_spatialScaler) {
            MTLFXSpatialScalerDescriptor *scalerDesc = [[MTLFXSpatialScalerDescriptor alloc] init];
            scalerDesc.inputWidth = sourceTexture.width;
            scalerDesc.inputHeight = sourceTexture.height;
            scalerDesc.outputWidth = content.width;
            scalerDesc.outputHeight = content.height;
            scalerDesc.colorTextureFormat = sourceTexture.pixelFormat;
            scalerDesc.outputTextureFormat = view.colorPixelFormat;
            scalerDesc.colorProcessingMode = colorMode;
            _spatialScaler = [scalerDesc newSpatialScalerWithDevice:_device];
        }

        if (!_spatialScaler) {
            return NO;
        }

        // A content rectangle that is smaller than the drawable cannot be written into
        // the drawable directly, so that case always goes through the intermediate the
        // private-storage case already needed. When the two shapes agree this is the
        // same decision it always was, including the path that renders straight into
        // the drawable and returns without a second pass.
        id<MTLTexture> targetTexture = drawable.texture;
        const BOOL needsIntermediateTexture = content.width != (NSUInteger)drawable.texture.width ||
                                              content.height != (NSUInteger)drawable.texture.height;
        if (drawable.texture.storageMode != MTLStorageModePrivate || needsIntermediateTexture) {
            if (!_upscaledTexture || _upscaledTexture.width != content.width
                || _upscaledTexture.height != content.height
                || _upscaledTexture.pixelFormat != drawable.texture.pixelFormat) {
                MTLTextureDescriptor *upscaledDesc =
                    [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:drawable.texture.pixelFormat
                                                                      width:content.width
                                                                     height:content.height
                                                                  mipmapped:NO];
                upscaledDesc.storageMode = MTLStorageModePrivate;
                upscaledDesc.usage = MTLTextureUsageShaderWrite | MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
                _upscaledTexture = [_device newTextureWithDescriptor:upscaledDesc];
            }
            targetTexture = _upscaledTexture;
        }

        if (!targetTexture) return NO;
        [_spatialScaler setColorTexture:sourceTexture];
        [_spatialScaler setOutputTexture:targetTexture];
        [_spatialScaler encodeToCommandBuffer:commandBuffer];

        if (targetTexture != drawable.texture) {
            return [self encodePresentFromTexture:targetTexture toDrawable:drawable commandBuffer:commandBuffer];
        }

        return YES;
    }
#endif

    return NO;
}

- (void)mtkView:(MTKView *)view drawableSizeWillChange:(CGSize)size {
}

- (void)recordEncodingFailureForGeneration:(uint64_t)generation
{
    @synchronized(self) {
        if (generation != _actualPresentationState.generation) return;
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.encodeFailures++;
        os_unfair_lock_unlock(&_statsLock);
    }
}

- (void)drawInMTKView:(MTKView *)view {
    if (_activeRendererMode != MLActiveVideoRendererModeEnhanced) {
        return;
    }

    if (_enableHdr) {
        [self refreshEnhancedHDRPresentationIfNeeded];
    }
    [self updateEnhancedQueueDepthIfNeeded];

    CVImageBufferRef frame = NULL;
    CVImageBufferRef interpolatedFrame = NULL;
    uint64_t frameEnqueueTimeMs = 0;
    uint32_t frameNumber = 0;
    uint64_t frameSequence = 0;
    BOOL presentingInterpolatedFrame = NO;
    BOOL hasInterpolatedPair = NO;
    BOOL prioritizeSource = NO;
    CMTime framePresentationTimeStamp = kCMTimeInvalid;
    uint64_t observationGeneration = 0;
    dispatch_semaphore_t inflightSemaphore = nil;
    NSUInteger inflightLimit = 0;
    @synchronized(self) {
        if (view != _metalView || _activeRendererMode != MLActiveVideoRendererModeEnhanced) return;
        observationGeneration = _actualPresentationState.generation;
        inflightSemaphore = _metalInflightSemaphore;
        inflightLimit = _metalInflightLimit;
        [self expireInterpolationStagingIfNeeded];
        os_unfair_lock_lock(&_statsLock);
        _submitProgress.drawCalls++;
        if (_interpolationStagingSequence && _interpolationStagingSequence == _currentFrameSequence) {
            _submitProgress.stagingWaits++;
        }
        os_unfair_lock_unlock(&_statsLock);
        // A refresh retry must not run SR/MetalFX again on an already submitted
        // source. Wait for staging so the source cannot overtake its midpoint.
        if (!MLPresentationNeedsDraw(_currentFrameSequence, _interpolationStagingSequence,
                                     _lastPresentedFrameSequence,
                                     _pendingInterpolatedForSourceSequence,
                                     _pendingInterpolatedPresented)) {
            return;
        }
        if (_currentFrame) {
            frame = CVBufferRetain(_currentFrame);
            frameEnqueueTimeMs = _currentFrameEnqueueTimeMs;
            frameNumber = _currentFrameNumber;
            frameSequence = _currentFrameSequence;
            framePresentationTimeStamp = _currentFramePresentationTimeStamp;
        }
        if (_pendingInterpolatedFrame != NULL &&
            frameSequence != 0 &&
            _pendingInterpolatedForSourceSequence == frameSequence &&
            _deferredCurrentSourceSequence == frameSequence) {
            hasInterpolatedPair = YES;
            if (!_pendingInterpolatedPresented) {
                interpolatedFrame = CVBufferRetain(_pendingInterpolatedFrame);
                frameEnqueueTimeMs = _pendingInterpolatedEnqueueTimeMs;
                frameNumber = _pendingInterpolatedFrameNumber;
                framePresentationTimeStamp = _pendingInterpolatedPresentationTimeStamp;
                presentingInterpolatedFrame = YES;
            }
        }
        prioritizeSource = MLEnhancementNeedsSourceProgress(
            _waitingForEnhancedSourceSequence, frameSequence, presentingInterpolatedFrame);
        if (_enhancementResultFrame && _enhancementResultSourceFrame == frame &&
            _enhancementResultSequence == frameSequence) prioritizeSource = NO;
    }

    CVImageBufferRef presentationFrame = interpolatedFrame != NULL ? interpolatedFrame : frame;
    if (!presentationFrame) {
        return;
    }

    if (inflightSemaphore != nil &&
        dispatch_semaphore_wait(inflightSemaphore, DISPATCH_TIME_NOW) != 0) {
        @synchronized(self) {
            if (observationGeneration == _actualPresentationState.generation) {
                os_unfair_lock_lock(&_statsLock);
                _submitProgress.gpuBusy++;
                os_unfair_lock_unlock(&_statsLock);
                _inflightBackpressureCount += 1;
                uint64_t nowMs = LiGetMillis();
                if (_lastInflightBackpressureLogMs == 0 || nowMs - _lastInflightBackpressureLogMs >= 1000) {
                    Log(LOG_W, @"[video] Enhanced inflight backpressure count=%lu depth=%lu (before enhancement)",
                        (unsigned long)_inflightBackpressureCount, (unsigned long)inflightLimit);
                    _lastInflightBackpressureLogMs = nowMs;
                    _inflightBackpressureCount = 0;
                }
            }
        }
        if (interpolatedFrame) CVBufferRelease(interpolatedFrame);
        if (frame) CVBufferRelease(frame);
        return;
    }
    BOOL submittedCommandBuffer = NO;
    CVImageBufferRef processedFrame = NULL;
    CVMetalTextureRef primaryTextureRef = NULL;
    CVMetalTextureRef secondaryTextureRef = NULL;
    __attribute__((objc_precise_lifetime)) id cacheOwner = nil;
    @try {
        // Lazy init pipeline
        if (!_computePipelineState) {
            [self setupMetalPipeline];
        }
        // stop() tears the texture cache down from another thread. Take our own reference under
        // the lock stop() has to take, and keep it for the whole method: a CVMetalTexture made
        // here finalizes against the cache that made it, and a cache freed first leaves CoreVideo
        // dereferencing a dead pointer (the 2026-09-26 SIGSEGV: CVMetalTexture::finalize ->
        // CFArrayAppendValue -> __CF_IS_OBJC). ARC drops the snapshot on every exit path.
        CVMetalTextureCacheRef cacheSnapshot = NULL;
        @synchronized(self) {
            if (_textureCache) {
                cacheSnapshot = (CVMetalTextureCacheRef)CFRetain(_textureCache);
            }
        }
        id textureCacheLifetime = (__bridge_transfer id)cacheSnapshot;
        if (!_computePipelineState || textureCacheLifetime == nil) {
            [self recordEncodingFailureForGeneration:observationGeneration];
            return;
        }
        // Keep the cache until the CVMetalTexture references have been released in @finally.
        cacheOwner = textureCacheLifetime;
        CVMetalTextureCacheRef textureCache = (__bridge CVMetalTextureCacheRef)cacheOwner;

        const NSUInteger sourceWidth = CVPixelBufferGetWidth(presentationFrame);
        const NSUInteger sourceHeight = CVPixelBufferGetHeight(presentationFrame);
        const NSUInteger drawableWidth = MAX((NSUInteger)1, (NSUInteger)llround(view.drawableSize.width));
        const NSUInteger drawableHeight = MAX((NSUInteger)1, (NSUInteger)llround(view.drawableSize.height));
        // Every question about this frame that involves a size is asked about the rectangle
        // the picture will occupy, not the rectangle the window occupies: a super
        // resolution processor handed the drawable builds pixels that are already out of
        // shape, and an enhancement decision made against the drawable can promise a
        // scaler that the letterbox then makes pointless.
        const MLContentRect contentRect = MLContentRectForSource(sourceWidth, sourceHeight,
                                                                 drawableWidth, drawableHeight);
        const NSUInteger targetWidth = contentRect.width;
        const NSUInteger targetHeight = contentRect.height;
        float resolvedScaleFactor = 1.0f;
        NSString *enhancementReason = nil;
        MLVideoEnhancementReport enhancementReport = MLVideoEnhancementReportActive;
        MLActiveVideoEnhancementEngine resolvedEngine =
            [self resolveEnhancementEngineForSourceWidth:sourceWidth
                                            sourceHeight:sourceHeight
                                             targetWidth:targetWidth
                                            targetHeight:targetHeight
                                             scaleFactor:&resolvedScaleFactor
                                                  reason:&enhancementReason
                                                  report:&enhancementReport];
        BOOL enhancementWarmupPending = NO;
        BOOL enhancementProcessingPending = NO;
        BOOL waitForEnhancedOutput = NO;
        @synchronized(self) {
            if (observationGeneration != _actualPresentationState.generation) return;
            _activeEnhancementEngine = resolvedEngine;
            if (resolvedEngine != MLActiveVideoEnhancementEngineVTLowLatencySuperResolution &&
                resolvedEngine != MLActiveVideoEnhancementEngineVTQualitySuperResolution) {
                [self logActiveEnhancementEngine:_activeEnhancementEngine reason:enhancementReason report:enhancementReport];
            }

            if (prioritizeSource &&
                (resolvedEngine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution ||
                 resolvedEngine == MLActiveVideoEnhancementEngineVTQualitySuperResolution)) {
                // Keep the VT session and its breaker intact during spatial fallback.
                enhancementProcessingPending = YES;
                os_unfair_lock_lock(&_statsLock);
                _submitProgress.sourceBypasses++;
                os_unfair_lock_unlock(&_statsLock);
            } else {
                processedFrame = [self copyFrameUsingFrameProcessorIfNeeded:presentationFrame
                                                         activeEnhancement:_activeEnhancementEngine
                                                               scaleFactor:resolvedScaleFactor
                                                             frameSequence:frameSequence
                                                     presentationTimeStamp:framePresentationTimeStamp
                                                         interpolatedFrame:presentingInterpolatedFrame
                                                             warmupPending:&enhancementWarmupPending
                                                         processingPending:&enhancementProcessingPending
                                                             waitForOutput:&waitForEnhancedOutput];
            }
            if (waitForEnhancedOutput) {
                if (!presentingInterpolatedFrame) _waitingForEnhancedSourceSequence = frameSequence;
                os_unfair_lock_lock(&_statsLock);
                _submitProgress.srWaits++;
                os_unfair_lock_unlock(&_statsLock);
                return;
            }
        }
        if (processedFrame == NULL &&
            (_activeEnhancementEngine == MLActiveVideoEnhancementEngineVTLowLatencySuperResolution ||
             _activeEnhancementEngine == MLActiveVideoEnhancementEngineVTQualitySuperResolution)) {
            if (!enhancementWarmupPending && !enhancementProcessingPending) {
                [self teardownEnhancementProcessor];
            }
            _activeEnhancementEngine = MLMetalFXIsSupported(_device)
                ? MLActiveVideoEnhancementEngineMetalFXQuality
                : MLActiveVideoEnhancementEngineBasicScaling;
            BOOL enhancementSuspended = NO;
            @synchronized(self) { enhancementSuspended = _enhancementSuspended; }
            [self logActiveEnhancementEngine:_activeEnhancementEngine
                                      reason:enhancementProcessingPending
                ? (enhancementSuspended
                    ? @"VT enhancement paused after processing failure or overload; using spatial scaling and will retry after a cooldown"
                    : @"VT enhancement busy or beyond this frame budget; temporarily using spatial scaling")
                : enhancementWarmupPending
                ? (_activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXQuality
                    ? @"VT enhancement warmup in progress; temporarily using MetalFX"
                    : @"VT enhancement warmup in progress; temporarily using basic scaling")
                : @"VT enhancement unavailable at runtime; fell back"
                                      report:enhancementProcessingPending
                ? MLVideoEnhancementProcessingReport(enhancementSuspended)
                : (enhancementWarmupPending ? MLVideoEnhancementReportWarmup : MLVideoEnhancementReportFellBack)];
        }

        if (processedFrame != NULL) {
            [self logActiveEnhancementEngine:_activeEnhancementEngine reason:enhancementReason report:enhancementReport];
        }
        CVImageBufferRef workingFrame = processedFrame != NULL ? processedFrame : presentationFrame;
        const OSType pixelFormat = CVPixelBufferGetPixelFormatType(workingFrame);
        const size_t workingWidth = CVPixelBufferGetWidth(workingFrame);
        const size_t workingHeight = CVPixelBufferGetHeight(workingFrame);
        const size_t planeCount = CVPixelBufferGetPlaneCount(workingFrame);

        id<MTLCommandBuffer> commandBuffer = [_commandQueue commandBuffer];
        if (commandBuffer == nil) {
            [self recordEncodingFailureForGeneration:observationGeneration];
            return;
        }

        id<MTLTexture> sourceRGBTexture = nil;

        if (planeCount >= 2) {
            const size_t lumaWidth = CVPixelBufferGetWidthOfPlane(workingFrame, 0);
            const size_t lumaHeight = CVPixelBufferGetHeightOfPlane(workingFrame, 0);
            const size_t chromaWidth = CVPixelBufferGetWidthOfPlane(workingFrame, 1);
            const size_t chromaHeight = CVPixelBufferGetHeightOfPlane(workingFrame, 1);
            CVReturn yStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                         textureCache,
                                                                         workingFrame,
                                                                         nil,
                                                                         [self metalLumaPlaneFormatForPixelBuffer:workingFrame],
                                                                         lumaWidth,
                                                                         lumaHeight,
                                                                         0,
                                                                         &primaryTextureRef);
            CVReturn uvStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                          textureCache,
                                                                          workingFrame,
                                                                          nil,
                                                                          [self metalChromaPlaneFormatForPixelBuffer:workingFrame],
                                                                          chromaWidth,
                                                                          chromaHeight,
                                                                          1,
                                                                          &secondaryTextureRef);
            if (yStatus == kCVReturnSuccess && uvStatus == kCVReturnSuccess && primaryTextureRef != NULL && secondaryTextureRef != NULL) {
                id<MTLTexture> yTexture = CVMetalTextureGetTexture(primaryTextureRef);
                id<MTLTexture> uvTexture = CVMetalTextureGetTexture(secondaryTextureRef);
                MLYCbCrConversionParameters conversionParams =
                    MLYCbCrConversionParametersForPixelFormat(pixelFormat,
                                                             _hdrTransferMode,
                                                             _hdrToneMapToSDR ? -_hdrOpticalOutputScale : _hdrOpticalOutputScale,
                                                             _hdrOutputUsesEDR,
                                                             _hdrToneMapToSDR,
                                                             _hdrToneMappingPolicy,
                                                             _hdrMinLuminance,
                                                             _hdrMaxLuminance,
                                                             _hdrMaxAverageLuminance);
                MTLPixelFormat intermediatePixelFormat = MTLPixelFormatBGRA8Unorm;
                if (_enableHdr && _hdrOutputUsesEDR) {
                    intermediatePixelFormat = MTLPixelFormatRGBA16Float;
                } else if (_enableHdr && !_hdrToneMapToSDR) {
                    intermediatePixelFormat = MTLPixelFormatBGR10A2Unorm;
                }
                id<MTLTexture> intermediateTexture = [self intermediateTextureForWidth:workingWidth
                                                                                height:workingHeight
                                                                           pixelFormat:intermediatePixelFormat];

                if (!yTexture || !uvTexture || !intermediateTexture) {
                    [self recordEncodingFailureForGeneration:observationGeneration];
                    return;
                }
                id<MTLComputeCommandEncoder> computeEncoder = [commandBuffer computeCommandEncoder];
                if (!computeEncoder) {
                    [self recordEncodingFailureForGeneration:observationGeneration];
                    return;
                }
                [computeEncoder setComputePipelineState:_computePipelineState];
                [computeEncoder setTexture:yTexture atIndex:0];
                [computeEncoder setTexture:uvTexture atIndex:1];
                [computeEncoder setTexture:intermediateTexture atIndex:2];
                [computeEncoder setBytes:&conversionParams length:sizeof(conversionParams) atIndex:0];

                NSUInteger w = _computePipelineState.threadExecutionWidth;
                NSUInteger h = MAX((NSUInteger)1, _computePipelineState.maxTotalThreadsPerThreadgroup / w);
                MTLSize threadsPerThreadgroup = MTLSizeMake(w, h, 1);
                MTLSize threadgroups = MTLSizeMake((workingWidth + w - 1) / w, (workingHeight + h - 1) / h, 1);
                [computeEncoder dispatchThreadgroups:threadgroups threadsPerThreadgroup:threadsPerThreadgroup];
                [computeEncoder endEncoding];
                sourceRGBTexture = intermediateTexture;
            }
        } else if (pixelFormat == kCVPixelFormatType_32BGRA) {
            CVReturn textureStatus = CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault,
                                                                               textureCache,
                                                                               workingFrame,
                                                                               nil,
                                                                               MTLPixelFormatBGRA8Unorm,
                                                                               workingWidth,
                                                                               workingHeight,
                                                                               0,
                                                                               &primaryTextureRef);
            if (textureStatus == kCVReturnSuccess && primaryTextureRef != NULL) {
                sourceRGBTexture = CVMetalTextureGetTexture(primaryTextureRef);
            }
        } else {
            Log(LOG_W, @"[video] Unsupported enhanced pixel format: 0x%X planes=%zu", (unsigned int)pixelFormat, planeCount);
        }

        if (sourceRGBTexture != nil) {
            CAMetalLayer *metalLayer = (CAMetalLayer *)view.layer;
            if ([metalLayer isKindOfClass:[CAMetalLayer class]]) {
                [self applyHDRPresentationStateToMetalLayer:metalLayer];
            }

            if (inflightSemaphore != nil) {
                [commandBuffer addCompletedHandler:^(id<MTLCommandBuffer> _) {
                    // Signal the exact semaphore reserved for this draw, even if stop
                    // replaces the renderer's semaphore before GPU completion.
                    dispatch_semaphore_signal(inflightSemaphore);
                }];
            }

            id<CAMetalDrawable> drawable = view.currentDrawable;
            if (drawable == nil) {
                @synchronized(self) {
                    if (observationGeneration != _actualPresentationState.generation) return;
                    os_unfair_lock_lock(&_statsLock);
                    _submitProgress.drawableMisses++;
                    os_unfair_lock_unlock(&_statsLock);
                    _drawableUnavailableCount += 1;
                    uint64_t nowMs = LiGetMillis();
                    if (_lastDrawableUnavailableLogMs == 0 || nowMs - _lastDrawableUnavailableLogMs >= 1000) {
                        Log(LOG_W, @"[video] Enhanced drawable unavailable count=%lu windowVisible=%d occluded=%d",
                            (unsigned long)_drawableUnavailableCount,
                            (_view.window != nil && _view.window.isVisible) ? 1 : 0,
                            (_view.window != nil && ((_view.window.occlusionState & NSWindowOcclusionStateVisible) != 0)) ? 0 : 1);
                        _lastDrawableUnavailableLogMs = nowMs;
                        _drawableUnavailableCount = 0;
                    }
                }
                return;
            }

            BOOL usedMetalFX = NO;
            if (_activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXQuality ||
                _activeEnhancementEngine == MLActiveVideoEnhancementEngineMetalFXPerformance) {
                usedMetalFX = [self encodeMetalFXScalingFromTexture:sourceRGBTexture
                                                             engine:_activeEnhancementEngine
                                                             toView:view
                                                       commandBuffer:commandBuffer
                                                           drawable:drawable];
                if (!usedMetalFX) {
                    _activeEnhancementEngine = MLActiveVideoEnhancementEngineBasicScaling;
                    [self logActiveEnhancementEngine:_activeEnhancementEngine
                                              reason:@"MetalFX unavailable at runtime; fell back to basic scaling"
                                              report:MLVideoEnhancementReportFellBack];
                }
            }

            if (!usedMetalFX && ![self encodePresentFromTexture:sourceRGBTexture
                                                     toDrawable:drawable
                                                   commandBuffer:commandBuffer]) {
                [self recordEncodingFailureForGeneration:observationGeneration];
                return;
            }

            // What the scalers made of this frame, charged where their pixels are drawn.
            //
            // MetalFX reports its own success, so it is asked. VideoToolbox super
            // resolution says nothing at this point; it announces itself by having handed
            // back an enlarged buffer, which is the only thing here that can tell its
            // output from the decoder's, because the processor returns NULL for every
            // other engine. The two are mutually exclusive by construction: an engine is
            // one of them, and a frame processor that gave up on VideoToolbox has already
            // moved the engine off it.
            MLScalerKind scalerKindForPresent = MLScalerKindNone;
            uint32_t scaledInputWidth = 0;
            uint32_t scaledInputHeight = 0;
            uint32_t scaledOutputWidth = 0;
            uint32_t scaledOutputHeight = 0;
            if (usedMetalFX) {
                scalerKindForPresent = MLScalerKindMetalFX;
                scaledInputWidth = (uint32_t)workingWidth;
                scaledInputHeight = (uint32_t)workingHeight;
                // The rectangle the picture occupies, not the rectangle the window
                // occupies. A scaler that wrote 1600x900 inside a 1600x1000 drawable made
                // 1600x900 of pixels, and the overlay has to print the number a player
                // could measure off the letterboxed picture.
                scaledOutputWidth = (uint32_t)contentRect.width;
                scaledOutputHeight = (uint32_t)contentRect.height;
            } else if (processedFrame != NULL) {
                scalerKindForPresent = MLScalerKindVideoToolbox;
                scaledInputWidth = (uint32_t)sourceWidth;
                scaledInputHeight = (uint32_t)sourceHeight;
                scaledOutputWidth = (uint32_t)workingWidth;
                scaledOutputHeight = (uint32_t)workingHeight;
            }

            MLScaledFrameEvidence scalingEvidence =
                MLHardwareScaledEvidenceForPresentedFrame(scalerKindForPresent,
                                                          scaledInputWidth,
                                                          scaledInputHeight,
                                                          scaledOutputWidth,
                                                          scaledOutputHeight);

            CFTimeInterval submittedAt = CACurrentMediaTime();
            BOOL actuallyScaled = scalingEvidence.reachedDisplay;
            __weak typeof(self) weakRenderer = self;
            [drawable addPresentedHandler:^(id<MTLDrawable> presentedDrawable) {
                __strong typeof(weakRenderer) renderer = weakRenderer;
                if (!renderer) return;
                [renderer recordActualDrawableTime:presentedDrawable.presentedTime
                                       submittedAt:submittedAt generation:observationGeneration
                                    drawableID:presentedDrawable.drawableID
                                     interpolated:presentingInterpolatedFrame scaled:actuallyScaled];
            }];

            CFTimeInterval presentationHoldSeconds = 0.0;
            if (hasInterpolatedPair &&
                [self presentationCadenceForInterpolationHold:&presentationHoldSeconds outputFps:NULL]) {
                @synchronized(self) {
                    if (!_lastSoftHoldLogLogged) {
                        _lastSoftHoldLogLogged = YES;
                        Log(LOG_I, @"[video] Presentation cadence locked (soft hold): interpolated pair paced at %.3fms/frame on %.2fHz display",
                            presentationHoldSeconds * 1000.0, _lastDisplayRefreshRate);
                    }
                }
                [commandBuffer presentDrawable:drawable afterMinimumDuration:presentationHoldSeconds];
            } else {
                [commandBuffer presentDrawable:drawable];
            }
            @synchronized(self) {
                if (observationGeneration != _actualPresentationState.generation || view != _metalView) return;
                [commandBuffer commit];
                submittedCommandBuffer = YES;
            }

            NSUInteger presentedCount = 0;
            @synchronized(self) {
                if (observationGeneration == _actualPresentationState.generation) {
                    if (!presentingInterpolatedFrame && frame && frameSequence && frameSequence != _lastPresentedFrameSequence) {
                        _lastPresentedFrameSequence = frameSequence;
                        presentedCount = ++_enhancedStartupPresentedFrameCount;
                        _waitingForEnhancedSourceSequence = 0;
                        [self cachePresentedInterpolationSourceFrame:frame presentationTimeStamp:framePresentationTimeStamp];
                        if (_deferredCurrentSourceSequence == frameSequence) {
                            _deferredCurrentSourceSequence = 0;
                            if (_pendingInterpolatedFrame) {
                                CVBufferRelease(_pendingInterpolatedFrame);
                                _pendingInterpolatedFrame = NULL;
                            }
                            _pendingInterpolatedPresented = NO;
                            _pendingInterpolatedForSourceSequence = 0;
                            _pendingInterpolatedEnqueueTimeMs = 0;
                            _pendingInterpolatedFrameNumber = 0;
                        }
                    } else if (presentingInterpolatedFrame && _pendingInterpolatedForSourceSequence == frameSequence) {
                        _pendingInterpolatedPresented = YES;
                    }

                    os_unfair_lock_lock(&_statsLock);
                    if (scalingEvidence.reachedDisplay) {
                        _activeWndVideoStats.scaledFrames += 1;
                        _activeWndVideoStats.scaledOutputWidth = scalingEvidence.outputWidth;
                        _activeWndVideoStats.scaledOutputHeight = scalingEvidence.outputHeight;
                    }

                    MLPresentedFrameAccounting accounting =
                        MLAccountingForPresentedFrame(presentingInterpolatedFrame, presentedCount > 0);

                    if (accounting & MLPresentedFrameAccountingInterpolated) {
                        _activeWndVideoStats.interpolatedFrames++;
                    }

                    if (accounting & MLPresentedFrameAccountingRendered) {
                        uint64_t presentMs = LiGetMillis();
                        [self recordRenderedFrameSampleAtTimeMs:presentMs enqueueTimeMs:frameEnqueueTimeMs];
                    }
                    os_unfair_lock_unlock(&_statsLock);
                }
            }
            if (presentedCount == 1) {
                uint64_t presentMs = LiGetMillis();
                unsigned long long startupMs = (_rendererStartTimeMs != 0 && presentMs >= _rendererStartTimeMs)
                    ? (unsigned long long)(presentMs - _rendererStartTimeMs)
                    : 0;
                unsigned long long queueAgeMs = (frameEnqueueTimeMs != 0 && presentMs >= frameEnqueueTimeMs)
                    ? (unsigned long long)(presentMs - frameEnqueueTimeMs)
                    : 0;
                Log(LOG_I, @"[video] Enhanced first present startup=%llums queueAge=%llums frame=%u",
                    startupMs,
                    queueAgeMs,
                    (unsigned int)frameNumber);
            }
        } else {
            [self recordEncodingFailureForGeneration:observationGeneration];
        }
    } @finally {
        if (primaryTextureRef) CFRelease(primaryTextureRef);
        if (secondaryTextureRef) CFRelease(secondaryTextureRef);
        if (processedFrame) CVBufferRelease(processedFrame);
        if (interpolatedFrame) CVBufferRelease(interpolatedFrame);
        if (frame) CVBufferRelease(frame);
        // No command buffer owns the permit on any pre-commit exit.
        if (inflightSemaphore != nil && !submittedCommandBuffer) {
            dispatch_semaphore_signal(inflightSemaphore);
        }
    }
}

- (void)start
{
    uint64_t generation;
    @synchronized(self) {
        if (!_acceptingFrames) return;
        generation = _streamGeneration;
    }
    void (^startBlock)(void) = ^{
        @synchronized(self->_displayLinkLifecycle) {
            // A stop or a new setup may have run while this block waited for main.
            @synchronized(self) {
                if (generation != self->_streamGeneration || !self->_acceptingFrames) return;
            }
            [self drainDisplayLink];
            @synchronized(self) {
                self->_rendererStartTimeMs = LiGetMillis();
                self->_enhancedStartupPacingUntilMs = self->_rendererStartTimeMs + kMLEnhancedStartupPacingWindowMs;
                self->_enhancedStartupPresentedFrameCount = 0;
                self->_didLogEnhancedStartupPacing = NO;
            }
            NSScreen *screen = self->_view.window.screen;
            CVDisplayLinkRef link = NULL;
            CVReturn status = kCVReturnError;
            if (screen) status = CVDisplayLinkCreateWithCGDisplay(getDisplayID(screen), &link);
            if (status != kCVReturnSuccess) status = CVDisplayLinkCreateWithActiveCGDisplays(&link);
            if (status != kCVReturnSuccess || !link) {
                Log(LOG_E, @"Failed to create CVDisplayLink: %d", status);
                return;
            }
            @synchronized(self) { self->_displayLink = link; }
            // CoreVideo owns this block. Its weak reference is safe even if a
            // delayed tick starts after the connection has released its renderer.
            __weak VideoDecoderRenderer *weakRenderer = self;
            status = CVDisplayLinkSetOutputHandler(link, ^CVReturn(CVDisplayLinkRef source,
                    const CVTimeStamp *now, const CVTimeStamp *outputTime,
                    CVOptionFlags flagsIn, CVOptionFlags *flagsOut) {
                @autoreleasepool {
                    VideoDecoderRenderer *renderer = weakRenderer;
                    if (!renderer || ![renderer->_displayPullLock tryLock]) return kCVReturnSuccess;
                    PML_CONNECTION_CONTEXT previous = LiGetThreadConnectionContext();
                    @try {
                        return displayLinkCallback(source, renderer);
                    } @finally {
                        LiSetThreadConnectionContext(previous);
                        [renderer->_displayPullLock unlock];
                    }
                }
            });
            if (status != kCVReturnSuccess) {
                Log(LOG_E, @"CVDisplayLinkSetOutputHandler() failed: %d", status);
                [self drainDisplayLink];
                return;
            }
            status = CVDisplayLinkStart(link);
            if (status != kCVReturnSuccess) {
                Log(LOG_E, @"CVDisplayLinkStart() failed: %d", status);
                [self drainDisplayLink];
                return;
            }
            Log(LOG_I, @"[video] Display link started in %llums renderer=%@",
                (unsigned long long)(LiGetMillis() - self->_rendererStartTimeMs),
                [self activeRendererModeName:self->_activeRendererMode]);
        }
    };
    if ([NSThread isMainThread]) startBlock();
    else dispatch_sync(dispatch_get_main_queue(), startBlock);
}

static CVReturn displayLinkCallback(CVDisplayLinkRef displayLink,
                                    VideoDecoderRenderer *self)
{
    uint64_t streamGeneration;
    PML_DEPACKETIZER_CONTEXT depacketizerCtx;
    @synchronized(self) {
        if (!self->_acceptingFrames || self->_compatibilityPending || displayLink != self->_displayLink) return kCVReturnSuccess;
        streamGeneration = self->_streamGeneration;
        depacketizerCtx = (PML_DEPACKETIZER_CONTEXT)self.depacketizerContext;
    }
    [self->_pacer signalVsync];
    [self performWatchdogEnhancedDraw];
    if (depacketizerCtx == NULL) {
        return kCVReturnSuccess;
    }
    if (depacketizerCtx->connectionContext != NULL) {
        LiSetThreadConnectionContext(depacketizerCtx->connectionContext);
    }

    VIDEO_FRAME_HANDLE handle;
    PDECODE_UNIT du;
    BOOL dequeuedAny = NO;
    double refreshPeriod = CVDisplayLinkGetActualOutputVideoRefreshPeriod(displayLink);
    double displayRefreshRate = refreshPeriod > 0.0 ? 1.0 / refreshPeriod : 0.0;
    int desiredPendingFrames;
    @synchronized(self) {
        if (streamGeneration != self->_streamGeneration || displayLink != self->_displayLink) return kCVReturnSuccess;
        self->_lastDisplayRefreshRate = displayRefreshRate;
        desiredPendingFrames = [self desiredPendingFramesForDisplayRefreshRate:displayRefreshRate];
    }
    if (self->_lastLoggedPendingTarget != desiredPendingFrames) {
        self->_lastLoggedPendingTarget = desiredPendingFrames;
        Log(LOG_I, @"[diag] Renderer pacing target updated: pending=%d framePacing=%ld mode=%ld buffer=%ld responsiveness=%d compatibility=%d vsync=%d sdrCompat=%d display=%.2fHz stream=%d",
            desiredPendingFrames,
            (long)self->_framePacingMode,
            (long)self->_smoothnessLatencyMode,
            (long)self->_timingBufferLevel,
            self->_timingPrioritizeResponsiveness ? 1 : 0,
            self->_timingCompatibilityMode ? 1 : 0,
            self->_timingEnableVsync ? 1 : 0,
            self->_timingSdrCompatibilityWorkaround ? 1 : 0,
            displayRefreshRate,
            self.frameRate);
    }

    while (YES) {
        BOOL refresh;
        MLActiveVideoRendererMode rendererMode;
        @synchronized(self) {
            if (streamGeneration != self->_streamGeneration || displayLink != self->_displayLink ||
                self->_compatibilityPending) return kCVReturnSuccess;
            refresh = self->_decoderRefreshPending;
            self->_decoderRefreshPending = NO;
            rendererMode = self->_activeRendererMode;
        }
        if (refresh) {
            requestDecoderRefreshCtx(depacketizerCtx);
            return kCVReturnSuccess;
        }
        if (!LiPollNextVideoFrameCtx(depacketizerCtx, &handle, &du)) break;
        dequeuedAny = YES;

        // Cache fields before LiCompleteVideoFrame() frees the decode unit.
        const uint64_t enqueueTimeMs = du->enqueueTimeMs;
        const uint64_t receiveTimeMs = du->receiveTimeMs;
        const unsigned int presentationTimeMs = du->presentationTimeMs;
        const int fullLengthBytes = du->fullLength;
        const int frameNumber = du->frameNumber;
        const uint64_t nowMs = LiGetMillis();

        if (self->_remainingDequeuedFrameLogCount > 0) {
            Log(LOG_D, @"[diag] Pull renderer dequeued frame=%d len=%d pending=%d enqueueAge=%llums",
                du->frameNumber,
                fullLengthBytes,
                LiGetPendingVideoFramesCtx(depacketizerCtx),
                (unsigned long long)(enqueueTimeMs != 0 && nowMs >= enqueueTimeMs ? nowMs - enqueueTimeMs : 0));
            self->_remainingDequeuedFrameLogCount -= 1;
        }
        self->_lastDequeuedFrameMs = nowMs;
        self->_lastIdleLogMs = 0;

        uint16_t closedIntervals[kMLRenderIntervalSampleCapacity];
        NSUInteger intervalCount = 0;
        VideoStats completedStats = {0};
        MLSubmitProgress progress = {0};
        os_unfair_lock_lock(&self->_statsLock);
        if (streamGeneration != self->_streamGeneration) {
            os_unfair_lock_unlock(&self->_statsLock);
            LiCompleteVideoFrameCtx(depacketizerCtx, handle, DR_NEED_IDR);
            return kCVReturnSuccess;
        }
        if (!self->_activeWndVideoStats.receivedFrames || nowMs < self->_activeWndVideoStats.measurementStartTimestamp) {
            self->_activeWndVideoStats.measurementStartTimestamp = nowMs;
            self->_lastFrameNumber = (uint32_t)frameNumber;
        } else {
            uint32_t missing = MLVideoFrameGap(&self->_lastFrameNumber, (uint32_t)frameNumber);
            self->_activeWndVideoStats.networkDroppedFrames += missing;
            self->_activeWndVideoStats.totalFrames += missing;
        }

        uint64_t now = nowMs;
        if (now - self->_activeWndVideoStats.measurementStartTimestamp >= 1000) {
            completedStats = self->_activeWndVideoStats;
            completedStats.jitterMs = self->_jitterMsEstimate;
            // We already hold _statsLock. The public getter would acquire it again.
            MLFinishVideoWindow(&completedStats, now, self->_completedVideoStats);
            intervalCount = self->_renderIntervalSampleCount;
            memcpy(closedIntervals, self->_renderIntervalSamples, intervalCount * sizeof(*closedIntervals));
            progress = self->_submitProgress;
            completedStats.hasDecoderOutputCount = rendererMode == MLActiveVideoRendererModeEnhanced ||
                                                   rendererMode == MLActiveVideoRendererModeNative;
            completedStats.decoderOutputFrames = progress.vtOutputs;
            self->_submitProgress = (MLSubmitProgress){0};
            self->_videoStats = completedStats;
            memset(&self->_activeWndVideoStats, 0, sizeof(VideoStats));
            self->_activeWndVideoStats.measurementStartTimestamp = now;
        }

        self->_activeWndVideoStats.receivedFrames++;
        self->_activeWndVideoStats.totalFrames++;

        if (fullLengthBytes > 0) {
            self->_activeWndVideoStats.receivedBytes += (uint64_t)fullLengthBytes;
        }

        // RFC3550-style jitter estimate using frame timing deltas.
        if (self->_lastFrameReceiveTimeMs != 0 && self->_lastFramePresentationTimeMs != 0) {
            int64_t arrivalDelta = (int64_t)(receiveTimeMs - self->_lastFrameReceiveTimeMs);
            int64_t nominalDelta = (int64_t)((int64_t)presentationTimeMs - (int64_t)self->_lastFramePresentationTimeMs);
            int64_t d = arrivalDelta - nominalDelta;
            if (d < 0) d = -d;
            self->_jitterMsEstimate += ((float)d - self->_jitterMsEstimate) / 16.0f;
        }
        self->_lastFrameReceiveTimeMs = receiveTimeMs;
        self->_lastFramePresentationTimeMs = presentationTimeMs;

        if (du->frameHostProcessingLatency != 0) {
            self->_activeWndVideoStats.totalHostProcessingLatency += du->frameHostProcessingLatency;
            self->_activeWndVideoStats.framesWithHostProcessingLatency++;
        }

        os_unfair_lock_unlock(&self->_statsLock);
        if (fullLengthBytes > 0) {
            [self->_bandwidthTracker addBytes:(NSUInteger)fullLengthBytes];
        }
        if (completedStats.lastUpdatedTimestamp) {
            completedStats.renderedFpsOnePercentLow = MLComputeRenderedOnePercentLowFps(closedIntervals, intervalCount);
            os_unfair_lock_lock(&self->_statsLock);
            BOOL currentWindow = streamGeneration == self->_streamGeneration;
            if (currentWindow) self->_completedVideoStats = completedStats;
            os_unfair_lock_unlock(&self->_statsLock);
            if (!currentWindow) {
                LiCompleteVideoFrameCtx(depacketizerCtx, handle, DR_NEED_IDR);
                break;
            }
            MLEmitClosedVideoStall(completedStats);
            Log(LOG_I, @"[video] Stream submit window source=%u submitted=%u interpolated=%u queueAvg=%.3fms decodeAvg=%.3fms pending=%d windowMs=%llu decodeAccepted=%u vtOutputs=%u",
                completedStats.receivedFrames, completedStats.renderedFrames, completedStats.interpolatedFrames,
                completedStats.renderedFrames ? (double)completedStats.totalRenderTime / completedStats.renderedFrames : 0.0,
                completedStats.decodedFrames ? (double)completedStats.totalDecodeTime / completedStats.decodedFrames : 0.0,
                LiGetPendingVideoFramesCtx(depacketizerCtx),
                (unsigned long long)(now - completedStats.measurementStartTimestamp), completedStats.decodedFrames, progress.vtOutputs);
            if (completedStats.receivedFrames && !completedStats.renderedFrames) {
                Log(LOG_W, @"[video] No source submission endMs=%llu mode=%ld received=%u decodeAccepted=%u vtOutputs=%u interpolated=%u drawPosts=%u drawCalls=%u stagingWaits=%u srWaits=%u sourceBypasses=%u gpuBusy=%u drawableMisses=%u nativeBackpressure=%u sampleFailures=%u encodeFailures=%u",
                    (unsigned long long)now, (long)rendererMode, completedStats.receivedFrames,
                    completedStats.decodedFrames, progress.vtOutputs, completedStats.interpolatedFrames,
                    progress.drawPosts, progress.drawCalls, progress.stagingWaits, progress.srWaits,
                    progress.sourceBypasses, progress.gpuBusy, progress.drawableMisses,
                    progress.nativeBackpressure, progress.sampleFailures, progress.encodeFailures);
            }

            @synchronized(self) {
                currentWindow = streamGeneration == self->_streamGeneration && displayLink == self->_displayLink;
                if (currentWindow) {
                    [self publishVideoCadenceRuntimeReadoutWithSourceFps:completedStats.receivedFps
                                                               outputFps:completedStats.renderedFps
                                                          interpolatedFps:completedStats.interpolatedFps
                                                               refreshHz:self->_lastDisplayRefreshRate];

                    // Blend this window's measured source rate into the cadence EMA. Only real
                    // received frames count -- the interpolated counter is a separate window -- and
                    // only while the interpolating engine is the one deciding holds, so a stream
                    // that never admitted it starts from a clean answer. A window with fewer than
                    // four frames is pause or startup, not a rate: reading it in would dip the EMA
                    // on every engine backoff and the hold would chase its own shadow.
                    if (self->_activeFrameInterpolationEngine == MLActiveVideoFrameInterpolationEngineVTLowLatency &&
                        completedStats.receivedFrames >= 4) {
                        double windowFps = completedStats.receivedFps;
                        if (self->_measuredSourceFpsEma <= 0.0) {
                            self->_measuredSourceFpsEma = windowFps;
                        } else {
                            self->_measuredSourceFpsEma = 0.5 * self->_measuredSourceFpsEma + 0.5 * windowFps;
                        }
                        if (fabs(self->_measuredSourceFpsEma - self->_lastLoggedMeasuredSourceFps) > 1.0) {
                            Log(LOG_I, @"[video] Measured source cadence: %.1f FPS over a %d FPS agreement (window %.0f)",
                                self->_measuredSourceFpsEma, (int)self.frameRate, windowFps);
                            self->_lastLoggedMeasuredSourceFps = self->_measuredSourceFpsEma;
                        }
                    }

                    // The interpolation counter is the other half of the production answer, and it
                    // blends with the same window rule: the snap must not assume one interpolated
                    // frame per source frame when the measured success rate says otherwise.
                    if (self->_activeFrameInterpolationEngine == MLActiveVideoFrameInterpolationEngineVTLowLatency &&
                        completedStats.receivedFrames >= 4) {
                        double interpWindowFps = completedStats.interpolatedFps;
                        if (self->_measuredInterpolatedFpsEma <= 0.0) {
                            self->_measuredInterpolatedFpsEma = interpWindowFps;
                        } else {
                            // Slower blend than the source rate: the interpolation success rate is
                            // bursty, and a one-second window that lands on a VT backoff swings the
                            // raw counter by more than a whole cadence grid. The 0.5 blend tracked
                            // that swing into the snap, which is how the grid wobbled across its
                            // boundary; 0.25 keeps the production answer from riding the burst.
                            self->_measuredInterpolatedFpsEma = 0.75 * self->_measuredInterpolatedFpsEma + 0.25 * interpWindowFps;
                        }
                        if (fabs(self->_measuredInterpolatedFpsEma - self->_lastLoggedMeasuredInterpolatedFps) > 1.0) {
                            Log(LOG_I, @"[video] Measured interpolation cadence: %.1f FPS against a %.1f FPS source (window %.0f)",
                                self->_measuredInterpolatedFpsEma, self->_measuredSourceFpsEma, interpWindowFps);
                            self->_lastLoggedMeasuredInterpolatedFps = self->_measuredInterpolatedFpsEma;
                        }
                    }
                }
            }
            if (!currentWindow) {
                LiCompleteVideoFrameCtx(depacketizerCtx, handle, DR_NEED_IDR);
                return kCVReturnSuccess;
            }
        }

        uint64_t decodeStart = LiGetMillis();
        // Submit to the renderer that polled this unit, even across reconnects.
        int ret = [self submitDecodeUnit:du streamGeneration:streamGeneration];
        LiCompleteVideoFrameCtx(depacketizerCtx, handle, ret);

        if (ret == DR_OK) {
            uint64_t renderSampleNowMs = LiGetMillis();
            os_unfair_lock_lock(&self->_statsLock);
            if (streamGeneration != self->_streamGeneration) {
                os_unfair_lock_unlock(&self->_statsLock);
                break;
            }
            self->_activeWndVideoStats.decodedFrames++;
            self->_activeWndVideoStats.totalDecodeTime += renderSampleNowMs - decodeStart;
            os_unfair_lock_unlock(&self->_statsLock);
            if (depacketizerCtx->connectionContext != NULL) {
                PML_INPUT_STREAM_CONTEXT inputCtx = &depacketizerCtx->connectionContext->inputContext;
                if (LiIsScrollTraceDiagnosticsEnabledCtx(inputCtx) &&
                    LiIsScrollTraceAwaitingRenderCtx(inputCtx) &&
                    LiGetScrollTraceIdCtx(inputCtx) != 0) {
                    uint64_t traceId = LiGetScrollTraceIdCtx(inputCtx);
                    uint64_t startMs = LiGetScrollTraceStartMsCtx(inputCtx);
                    uint64_t localDispatchMs = LiGetScrollTraceLocalDispatchMsCtx(inputCtx);
                    uint64_t sendMs = LiGetScrollTraceSentMsCtx(inputCtx);
                    short amount = LiGetScrollTraceLastDispatchAmountCtx(inputCtx);
                    BOOL horizontal = LiGetScrollTraceLastDispatchHorizontalCtx(inputCtx) ? YES : NO;
                    BOOL highRes = LiGetScrollTraceLastDispatchHighResCtx(inputCtx) ? YES : NO;
                    unsigned long long startAgeMs = startMs != 0 && renderSampleNowMs >= startMs ? renderSampleNowMs - startMs : 0;
                    unsigned long long localAgeMs = localDispatchMs != 0 && renderSampleNowMs >= localDispatchMs ? renderSampleNowMs - localDispatchMs : 0;
                    unsigned long long sendAgeMs = sendMs != 0 && renderSampleNowMs >= sendMs ? renderSampleNowMs - sendMs : 0;

                    if (amount != 0 && localDispatchMs != 0 && sendMs != 0) {
                        Log(LOG_D, @"[inputdiag] scroll-trace render trace=%llu axis=%@ amount=%d highRes=%d frame=%d startAge=%llums localAge=%llums sendAge=%llums pending=%d",
                            (unsigned long long)traceId,
                            horizontal ? @"H" : @"V",
                            (int)amount,
                            highRes ? 1 : 0,
                            frameNumber,
                            startAgeMs,
                            localAgeMs,
                            sendAgeMs,
                            LiGetPendingVideoFramesCtx(depacketizerCtx));
                    }
                    LiCompleteScrollTraceRenderCtx(inputCtx);
                }
            }
        }

        os_unfair_lock_lock(&self->_statsLock);
        if (streamGeneration != self->_streamGeneration) {
            os_unfair_lock_unlock(&self->_statsLock);
            break;
        }
        self->_videoStats = self->_activeWndVideoStats;
        self->_videoStats.jitterMs = self->_jitterMsEstimate;
        self->_videoStats.lastUpdatedTimestamp = LiGetMillis();
        os_unfair_lock_unlock(&self->_statsLock);

        int pendingFrames = LiGetPendingVideoFramesCtx(depacketizerCtx);
        if (pendingFrames <= desiredPendingFrames) {
            break;
        }
    }

    if (!dequeuedAny && self->_lastDequeuedFrameMs != 0) {
        uint64_t idleMs = LiGetMillis() - self->_lastDequeuedFrameMs;
        if (idleMs >= 2000 &&
            (self->_lastIdleLogMs == 0 || LiGetMillis() - self->_lastIdleLogMs >= 5000)) {
            self->_lastIdleLogMs = LiGetMillis();
            Log(LOG_W, @"[diag] Pull renderer idle for %llums pending=%d",
                (unsigned long long)idleMs,
                LiGetPendingVideoFramesCtx(depacketizerCtx));
        }
    }

    BOOL shouldRetryEnhancedFrame = NO;
    uint64_t presentationGeneration;
    @synchronized(self) {
        if (streamGeneration != self->_streamGeneration || self->_compatibilityPending ||
            displayLink != self->_displayLink) return kCVReturnSuccess;
        presentationGeneration = self->_actualPresentationState.generation;
        [self expireInterpolationStagingIfNeeded];
        // Both halves can fail submission under GPU/drawable pressure. Retry on
        // the next refresh even when no new decode arrives; never queue a backlog.
        shouldRetryEnhancedFrame = MLPresentationNeedsDraw(self->_currentFrameSequence,
            self->_interpolationStagingSequence, self->_lastPresentedFrameSequence,
            self->_pendingInterpolatedForSourceSequence, self->_pendingInterpolatedPresented);
    }
    if (shouldRetryEnhancedFrame) {
        [self requestEnhancedDrawForGeneration:presentationGeneration];
    }

    return kCVReturnSuccess;
}

#pragma mark - MLFramePacerDelegate

- (void)pacerRenderFrame:(CVPixelBufferRef)pixelBuffer
           enqueueTimeUs:(uint64_t)enqueueTimeUs
             interpolated:(BOOL)interpolated
{
    uint64_t nowUs = LiGetMillis() * 1000;
    os_unfair_lock_lock(&_statsLock);
    if (enqueueTimeUs && nowUs >= enqueueTimeUs) {
        _activeWndVideoStats.totalPacerTime += nowUs - enqueueTimeUs;
    }
    if (interpolated) {
        _activeWndVideoStats.interpolatedFrames++;
    } else {
        [self recordRenderedFrameSampleAtTimeMs:nowUs / 1000 enqueueTimeMs:enqueueTimeUs / 1000];
    }
    os_unfair_lock_unlock(&_statsLock);
}

- (void)pacerDidDropFrame
{
    os_unfair_lock_lock(&_statsLock);
    _activeWndVideoStats.pacerDroppedFrames++;
    os_unfair_lock_unlock(&_statsLock);
}

- (void)pacerCleanupRenderContext
{
    // No additional cleanup needed - handled by stop/dealloc.
}

- (void)stop
{
    uint64_t generation = [self retireVideoStream];
    CVMetalTextureCacheRef retiredCache = NULL;
    @synchronized(self) {
        if (generation != _streamGeneration) return;
        retiredCache = _textureCache;
        _textureCache = NULL;
        [self teardownEnhancementProcessor];
        [self teardownFrameInterpolationProcessor];
        [self teardownHDRPresentationResources];
        [self->_pacer stop];
        [self teardownNativePresentationResources];
        _intermediateTexture = nil;
        _lastLoggedDrawableWidth = 0;
        _lastLoggedDrawableHeight = 0;
        _rendererStartTimeMs = 0;
        _enhancedStartupPacingUntilMs = 0;
        _enhancedStartupPresentedFrameCount = 0;
        _didLogEnhancedStartupPacing = NO;
        _metalInflightSemaphore = nil;
        _metalInflightLimit = 0;
        _lastDrawableUnavailableLogMs = 0;
        _drawableUnavailableCount = 0;
        _lastInflightBackpressureLogMs = 0;
        _inflightBackpressureCount = 0;
    }
    // A draw holds its own cache reference until both textures have gone.
    if (retiredCache) CFRelease(retiredCache);
}

- (void)dealloc
{
    [self stop];
}

#define FRAME_START_PREFIX_SIZE 4
#define NALU_START_PREFIX_SIZE 3
#define NAL_LENGTH_PREFIX_SIZE 4

- (Boolean)readyForPictureData
{
    if (videoFormat & VIDEO_FORMAT_MASK_AV1) {
        return true;
    }
    if (videoFormat & VIDEO_FORMAT_MASK_H264) {
        return !waitingForSps && !waitingForPps;
    }
    else {
        // H.265 requires VPS in addition to SPS and PPS
        return !waitingForVps && !waitingForSps && !waitingForPps;
    }
}

- (NSData *)av1CodecConfigurationBoxForFrame:(NSData *)frameData
{
    AVIOContext *ioctx = NULL;
    int err = avio_open_dyn_buf(&ioctx);
    if (err < 0) {
        Log(LOG_E, @"avio_open_dyn_buf() failed: %d", err);
        return nil;
    }

    err = ff_isom_write_av1c(ioctx, (uint8_t *)frameData.bytes, (int)frameData.length, 1);
    if (err < 0) {
        Log(LOG_E, @"ff_isom_write_av1c() failed: %d", err);
    }

    uint8_t *av1cBuf = NULL;
    int av1cBufLen = avio_close_dyn_buf(ioctx, &av1cBuf);
    NSData *data = nil;
    if (err >= 0 && av1cBufLen > 0) {
        data = [NSData dataWithBytes:av1cBuf length:av1cBufLen];
    }

    av_free(av1cBuf);
    return data;
}

- (CMVideoFormatDescriptionRef)createAV1FormatDescriptionForIDRFrame:(NSData *)frameData CF_RETURNS_RETAINED
{
    NSMutableDictionary *extensions = [[NSMutableDictionary alloc] init];

    CodedBitstreamContext *cbsCtx = NULL;
    int err = ff_cbs_init(&cbsCtx, AV_CODEC_ID_AV1, NULL);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_init() failed: %d", err);
        return NULL;
    }

    AVPacket avPacket = {};
    avPacket.data = (uint8_t *)frameData.bytes;
    avPacket.size = (int)frameData.length;

    CodedBitstreamFragment cbsFrag = {};
    err = ff_cbs_read_packet(cbsCtx, &cbsFrag, &avPacket);
    if (err < 0) {
        Log(LOG_E, @"ff_cbs_read_packet() failed: %d", err);
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return NULL;
    }

#define SET_CFSTR_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (__bridge NSString*)(value)
#define SET_EXTENSION(key, value) extensions[(__bridge NSString*)key] = (value)

    SET_EXTENSION(kCMFormatDescriptionExtension_FormatName, @"av01");
    SET_EXTENSION(kCMFormatDescriptionExtension_Depth, @24);

    CodedBitstreamAV1Context *bitstreamCtx = (CodedBitstreamAV1Context *)cbsCtx->priv_data;
    AV1RawSequenceHeader *seqHeader = bitstreamCtx->sequence_header;
    if (seqHeader == NULL) {
        Log(LOG_E, @"AV1 sequence header not found in IDR frame");
        ff_cbs_fragment_free(&cbsFrag);
        ff_cbs_close(&cbsCtx);
        return NULL;
    }

    switch (seqHeader->color_config.color_primaries) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_709_2);
            break;
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_SMPTE_C);
            break;
        case 9:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ColorPrimaries,
                                kCMFormatDescriptionColorPrimaries_ITU_R_2020);
            break;
        default:
            break;
    }

    switch (seqHeader->color_config.transfer_characteristics) {
        case 1:
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_709_2);
            break;
        case 7:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_240M_1995);
            break;
        case 8:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_Linear);
            break;
        case 14:
        case 15:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2020);
            break;
        case 16:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ);
            break;
        case 17:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_TransferFunction,
                                kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG);
            break;
        default:
            break;
    }

    switch (seqHeader->color_config.matrix_coefficients) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_709_2);
            break;
        case 6:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_601_4);
            break;
        case 7:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_SMPTE_240M_1995);
            break;
        case 9:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_YCbCrMatrix,
                                kCMFormatDescriptionYCbCrMatrix_ITU_R_2020);
            break;
        default:
            break;
    }

    SET_EXTENSION(kCMFormatDescriptionExtension_FullRangeVideo, @(seqHeader->color_config.color_range == 1));
    SET_EXTENSION(kCMFormatDescriptionExtension_FieldCount, @(1));

    switch (seqHeader->color_config.chroma_sample_position) {
        case 1:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_Left);
            break;
        case 2:
            SET_CFSTR_EXTENSION(kCMFormatDescriptionExtension_ChromaLocationTopField,
                                kCMFormatDescriptionChromaLocation_TopLeft);
            break;
        default:
            break;
    }

    NSData *av1Config = [self av1CodecConfigurationBoxForFrame:frameData];
    if (av1Config != nil) {
        extensions[(__bridge NSString *)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms] = @{
            @"av1C": av1Config,
        };
    }
    extensions[@"BitsPerComponent"] = @(bitstreamCtx->bit_depth);

    CMVideoFormatDescriptionRef av1FormatDesc = NULL;
    OSStatus status = CMVideoFormatDescriptionCreate(kCFAllocatorDefault,
                                                     kCMVideoCodecType_AV1,
                                                     bitstreamCtx->frame_width,
                                                     bitstreamCtx->frame_height,
                                                     (__bridge CFDictionaryRef)extensions,
                                                     &av1FormatDesc);
    if (status != noErr) {
        Log(LOG_E, @"Failed to create AV1 format description: %d", (int)status);
        if (av1FormatDesc) CFRelease(av1FormatDesc);
        av1FormatDesc = NULL;
    }

#undef SET_EXTENSION
#undef SET_CFSTR_EXTENSION

    ff_cbs_fragment_free(&cbsFrag);
    ff_cbs_close(&cbsCtx);
    return av1FormatDesc;
}

static int MLAnnexBPrefixLength(const uint8_t *data, int length)
{
    if (!data || length < NALU_START_PREFIX_SIZE || data[0] || data[1]) return 0;
    if (data[2] == 1) return NALU_START_PREFIX_SIZE;
    if (length >= FRAME_START_PREFIX_SIZE && data[2] == 0 && data[3] == 1) return FRAME_START_PREFIX_SIZE;
    return 0;
}

- (BOOL)updateBufferForRange:(CMBlockBufferRef)frameBuffer dataBlock:(CMBlockBufferRef)dataBuffer offset:(int)offset length:(int)nalLength
{
    OSStatus status;
    size_t oldOffset = CMBlockBufferGetDataLength(frameBuffer);

    // createPictureSample supplies a single contiguous memory block.
    size_t available = 0;
    char *bytes = NULL;
    if (offset < 0 || nalLength <= NALU_START_PREFIX_SIZE ||
        CMBlockBufferGetDataPointer(dataBuffer, offset, &available, NULL, &bytes) != noErr ||
        !bytes || available < (size_t)nalLength) return NO;
    const int startCodeSize = MLAnnexBPrefixLength((const uint8_t *)bytes, nalLength);
    if (!startCodeSize) return NO;
    const int dataLength = nalLength - startCodeSize;
    if (dataLength <= 0) {
        Log(LOG_E, @"updateBufferForRange: invalid nalLength=%d startCodeSize=%d", nalLength, startCodeSize);
        return NO;
    }

    // Append a 4 byte buffer to the frame block for the length prefix
    status = CMBlockBufferAppendMemoryBlock(frameBuffer, NULL,
                                            NAL_LENGTH_PREFIX_SIZE,
                                            kCFAllocatorDefault, NULL, 0,
                                            NAL_LENGTH_PREFIX_SIZE, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendMemoryBlock failed: %d", (int)status);
        return NO;
    }

    // Write the length prefix to the new buffer
    const uint8_t lengthBytes[] = {(uint8_t)(dataLength >> 24), (uint8_t)(dataLength >> 16),
        (uint8_t)(dataLength >> 8), (uint8_t)dataLength};
    status = CMBlockBufferReplaceDataBytes(lengthBytes, frameBuffer,
                                           oldOffset, NAL_LENGTH_PREFIX_SIZE);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferReplaceDataBytes failed: %d", (int)status);
        return NO;
    }

    // Attach the data buffer to the frame buffer by reference
    status = CMBlockBufferAppendBufferReference(frameBuffer, dataBuffer, offset + startCodeSize, dataLength, 0);
    if (status != noErr) {
        Log(LOG_E, @"CMBlockBufferAppendBufferReference failed: %d", (int)status);
        return NO;
    }
    return YES;
}

- (int)submitDecodeUnit:(void *)unit
{
    uint64_t generation;
    @synchronized(self) { generation = _streamGeneration; }
    return [self submitDecodeUnit:unit streamGeneration:generation];
}

- (int)submitDecodeUnit:(void *)unit streamGeneration:(uint64_t)streamGeneration
{
    PDECODE_UNIT du = unit;
    if (!du || du->fullLength <= 0) return DR_NEED_IDR;
    // fullLength includes the borrowed parameter sets. Validate the whole
    // chain before publishing even its first parameter or allocating a picture.
    int remaining = du->fullLength, pictureLength = 0;
    for (PLENTRY entry = du->bufferList; entry; entry = entry->next) {
        if (!entry->data || entry->length <= 0 || entry->length > remaining) return DR_NEED_IDR;
        remaining -= entry->length;
        if (entry->bufferType == BUFFER_TYPE_PICDATA) pictureLength += entry->length;
    }
    if (remaining || !pictureLength) return DR_NEED_IDR;
    unsigned char *data = malloc(pictureLength);
    if (!data) return DR_NEED_IDR;

    int offset = 0;
    for (PLENTRY entry = du->bufferList; entry; entry = entry->next) {
        if (entry->bufferType == BUFFER_TYPE_PICDATA) {
            memcpy(data + offset, entry->data, entry->length);
            offset += entry->length;
        } else {
            // The parameter sets belong to the depacketizer until completion.
            int result = [self submitDecodeBuffer:(unsigned char *)entry->data length:entry->length
                                       bufferType:entry->bufferType frameType:du->frameType
                                              pts:du->presentationTimeMs frameNumber:du->frameNumber
                                    enqueueTimeMs:du->enqueueTimeMs streamGeneration:streamGeneration];
            if (result != DR_OK) {
                free(data);
                return result;
            }
        }
    }
    return [self submitDecodeBuffer:data length:offset bufferType:BUFFER_TYPE_PICDATA
                          frameType:du->frameType pts:du->presentationTimeMs frameNumber:du->frameNumber
                      enqueueTimeMs:du->enqueueTimeMs streamGeneration:streamGeneration];
}

- (int)submitDecodeBuffer:(unsigned char *)data length:(int)length bufferType:(int)bufferType frameType:(int)frameType pts:(unsigned int)pts
{
    uint64_t generation;
    @synchronized(self) { generation = _streamGeneration; }
    return [self submitDecodeBuffer:data length:length bufferType:bufferType frameType:frameType
                                pts:pts frameNumber:0 enqueueTimeMs:0 streamGeneration:generation];
}

// The pull renderer has one input producer. Build from local parameter sets,
// then publish the description and its decoder together if still current.
- (int)prepareVideoFormat:(unsigned char *)data length:(int)length bufferType:(int)type
         streamGeneration:(uint64_t)generation
{
    __attribute__((objc_precise_lifetime)) NSData *sps = nil, *pps = nil, *vps = nil;
    int codec;
    MLActiveVideoRendererMode mode;
    BOOL hdr, needsDecoder;
    MLDecodeFrameContext context;
    VTDecompressionSessionRef retired;
    CMVideoFormatDescriptionRef previous;
    @synchronized(self) {
        if (!_acceptingFrames || generation != _streamGeneration || _compatibilityPending) return DR_NEED_IDR;
        codec = videoFormat;
        if (type != BUFFER_TYPE_PICDATA) {
            int prefix = MLAnnexBPrefixLength(data, length);
            if ((codec & VIDEO_FORMAT_MASK_AV1) || !prefix || length <= prefix) return DR_NEED_IDR;
            NSData *parameter = [NSData dataWithBytes:data + prefix length:length - prefix];
            switch (type) {
                case BUFFER_TYPE_VPS:
                    vpsData = parameter;
                    waitingForVps = false;
                    waitingForSps = true;
                    break;
                case BUFFER_TYPE_SPS:
                    spsData = parameter;
                    waitingForSps = false;
                    waitingForPps = true;
                    break;
                case BUFFER_TYPE_PPS:
                    ppsData = parameter;
                    waitingForPps = false;
                    break;
                default:
                    return DR_NEED_IDR;
            }
            if (![self readyForPictureData]) return DR_OK;
            sps = spsData;
            pps = ppsData;
            vps = vpsData;
        } else if (!(codec & VIDEO_FORMAT_MASK_AV1)) {
            return DR_NEED_IDR;
        }
        mode = _activeRendererMode;
        needsDecoder = [self usesDecompressionSession];
        hdr = _enableHdr;
        retired = [self detachDecoder];
        previous = formatDesc;
        formatDesc = NULL;
        context = (MLDecodeFrameContext){ .streamGeneration = generation, .decoderGeneration = _decoderGeneration,
            .presentationGeneration = _actualPresentationState.generation };
    }
    MLRetireDecoder(retired);
    if (previous) CFRelease(previous);

    CMVideoFormatDescriptionRef description = NULL;
    OSStatus status = noErr;
    if (codec & VIDEO_FORMAT_MASK_AV1) {
        NSData *frame = [NSData dataWithBytesNoCopy:data length:length freeWhenDone:NO];
        description = [self createAV1FormatDescriptionForIDRFrame:frame];
    } else if (codec & VIDEO_FORMAT_MASK_H264) {
        const uint8_t *sets[] = { sps.bytes, pps.bytes };
        const size_t sizes[] = { sps.length, pps.length };
        status = CMVideoFormatDescriptionCreateFromH264ParameterSets(kCFAllocatorDefault, 2, sets, sizes,
                                                                     NAL_LENGTH_PREFIX_SIZE, &description);
    } else if (@available(iOS 11.0, macOS 10.14, *)) {
        const uint8_t *sets[] = { vps.bytes, sps.bytes, pps.bytes };
        const size_t sizes[] = { vps.length, sps.length, pps.length };
        status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(kCFAllocatorDefault, 3, sets, sizes,
                                                                     NAL_LENGTH_PREFIX_SIZE, NULL, &description);
    }
    if (status != noErr || !description) {
        if (description) CFRelease(description);
        Log(LOG_E, @"[video] Invalid format description for codec %d (status=%d)", codec, (int)status);
        return DR_NEED_IDR;
    }
    VTDecompressionSessionRef session = needsDecoder
        ? [self createDecompressionSessionForDescription:description codec:codec mode:mode hdr:hdr] : NULL;
    @synchronized(self) {
        if ([self isCurrentDecode:&context] && !_compatibilityPending) {
            // Only a valid description with a failed VT creation can fall back
            // on the first compressed picture. An obsolete creation never can.
            formatDesc = description;
            _decompressionSession = session;
            return DR_OK;
        }
    }
    MLRetireDecoder(session);
    CFRelease(description);
    return DR_NEED_IDR;
}

// All picture bytes come from malloc. Transfer them once to CoreMedia on
// success. No borrowed SPS/PPS/VPS buffer takes this path.
- (CMSampleBufferRef)createPictureSample:(unsigned char *)data length:(int)length
                                   codec:(int)codec description:(CMVideoFormatDescriptionRef)description
                               frameRate:(int)rate frameType:(int)frameType pts:(unsigned int)pts CF_RETURNS_RETAINED
{
    CMBlockBufferRef dataBlock = NULL, frameBlock = NULL;
    CMSampleBufferRef sample = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(NULL, data, length, kCFAllocatorDefault, NULL,
                                                        0, length, 0, &dataBlock);
    if (status != noErr) {
        free(data);
        return NULL;
    }
    status = CMBlockBufferCreateEmpty(NULL, 0, 0, &frameBlock);
    if (status != noErr) {
        CFRelease(dataBlock);
        return NULL;
    }
    BOOL ready = YES;
    if (codec & (VIDEO_FORMAT_MASK_H264 | VIDEO_FORMAT_MASK_H265)) {
        int last = -1;
        for (int i = 0; i <= length - NALU_START_PREFIX_SIZE; i++) {
            if (data[i] || data[i + 1] || data[i + 2] != 1) continue;
            int start = i > 0 && data[i - 1] == 0 ? i - 1 : i;
            if (last == -1) {
                // Annex B permits leading zero bytes, never an arbitrary payload.
                for (int j = 0; j < start; j++) if (data[j]) ready = NO;
                if (!ready) break;
            }
            if (last != -1 && ![self updateBufferForRange:frameBlock dataBlock:dataBlock offset:last length:start - last]) {
                ready = NO;
                break;
            }
            last = start;
            i += NALU_START_PREFIX_SIZE - 1;
        }
        ready = ready && last >= 0 && [self updateBufferForRange:frameBlock dataBlock:dataBlock offset:last length:length - last];
    } else {
        ready = CMBlockBufferAppendBufferReference(frameBlock, dataBlock, 0, length, 0) == noErr;
    }
    if (ready) {
        CMSampleTimingInfo timing = {
            .duration = rate > 0 ? CMTimeMake(1, rate) : kCMTimeInvalid,
            .presentationTimeStamp = CMTimeMake(pts, 1000),
            .decodeTimeStamp = kCMTimeInvalid,
        };
        status = CMSampleBufferCreate(kCFAllocatorDefault, frameBlock, true, NULL, NULL, description,
                                      1, 1, &timing, 0, NULL, &sample);
    }
    CFRelease(frameBlock);
    CFRelease(dataBlock);
    if (!ready || status != noErr || !sample) {
        if (sample) CFRelease(sample);
        return NULL;
    }
    CFArrayRef attachments = CMSampleBufferGetSampleAttachmentsArray(sample, YES);
    if (!attachments || !CFArrayGetCount(attachments)) {
        CFRelease(sample);
        return NULL;
    }
    CFMutableDictionaryRef dict = (CFMutableDictionaryRef)CFArrayGetValueAtIndex(attachments, 0);
    CFBooleanRef delta = frameType == FRAME_TYPE_PFRAME ? kCFBooleanTrue : kCFBooleanFalse;
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_DisplayImmediately, kCFBooleanTrue);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_IsDependedOnByOthers, kCFBooleanTrue);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_NotSync, delta);
    CFDictionarySetValue(dict, kCMSampleAttachmentKey_DependsOnOthers, delta);
    return sample;
}

- (BOOL)submitCompressedSample:(CMSampleBufferRef)sampleBuffer frameContext:(MLDecodeFrameContext)frameContext
{
    VTDecompressionSessionRef session;
    @synchronized(self) {
        if (![self isCurrentDecode:&frameContext] || _compatibilityPending) return NO;
        if (_activeRendererMode == MLActiveVideoRendererModeCompatibility) {
            return [self enqueueDisplaySample:sampleBuffer enqueueTimeMs:frameContext.enqueueTimeMs];
        }
        if (![self usesDecompressionSession]) return NO;
        session = _decompressionSession ? (VTDecompressionSessionRef)CFRetain(_decompressionSession) : NULL;
    }
    BOOL accepted = NO;
    if (session) {
        VTDecodeFrameFlags flags = kVTDecodeFrame_EnableAsynchronousDecompression | kVTDecodeFrame_1xRealTimePlayback;
        VTDecodeInfoFlags infoFlags = 0;
        __weak typeof(self) weakRenderer = self;
        // VT owns the block and its by-value context even for delayed or multiple outputs.
        OSStatus status = VTDecompressionSessionDecodeFrameWithOutputHandler(session, sampleBuffer, flags, &infoFlags,
            ^(OSStatus result, VTDecodeInfoFlags info, CVImageBufferRef image, CMTime pts, CMTime duration) {
                if (result == noErr && image && !(info & kVTDecodeInfo_FrameDropped)) {
                    [weakRenderer handleDecompressionOutput:image presentationTimeStamp:pts
                                                   duration:duration frameContext:&frameContext];
                }
            });
        CFRelease(session);
        accepted = status == noErr;
        if (!accepted) {
            Log(LOG_W, @"VT decode failed: %d infoFlags=0x%x", (int)status, (unsigned int)infoFlags);
        }
    }
    return accepted || [self scheduleCompatibilityForSample:sampleBuffer context:frameContext];
}

- (int)submitDecodeBuffer:(unsigned char *)data
                   length:(int)length
               bufferType:(int)bufferType
                frameType:(int)frameType
                      pts:(unsigned int)pts
              frameNumber:(uint32_t)frameNumber
            enqueueTimeMs:(uint64_t)enqueueTimeMs
         streamGeneration:(uint64_t)streamGeneration
{
    if (bufferType != BUFFER_TYPE_PICDATA) {
        return data ? [self prepareVideoFormat:data length:length bufferType:bufferType streamGeneration:streamGeneration]
                    : DR_NEED_IDR;
    }
    int codec, rate;
    @synchronized(self) {
        if (!data || length <= 0 || !_acceptingFrames || streamGeneration != _streamGeneration || _compatibilityPending) {
            free(data);
            return DR_NEED_IDR;
        }
        codec = videoFormat;
        rate = self.frameRate;
    }
    if ((codec & VIDEO_FORMAT_MASK_AV1) && frameType != FRAME_TYPE_PFRAME &&
        [self prepareVideoFormat:data length:length bufferType:bufferType streamGeneration:streamGeneration] != DR_OK) {
        free(data);
        return DR_NEED_IDR;
    }
    MLDecodeFrameContext context;
    CMVideoFormatDescriptionRef description;
    @synchronized(self) {
        if (streamGeneration != _streamGeneration || _compatibilityPending || !formatDesc || ![self readyForPictureData]) {
            free(data);
            return DR_NEED_IDR;
        }
        context = (MLDecodeFrameContext){ .streamGeneration = streamGeneration, .decoderGeneration = _decoderGeneration,
            .presentationGeneration = _actualPresentationState.generation,
            .enqueueTimeMs = enqueueTimeMs, .frameNumber = frameNumber, .syncFrame = frameType == FRAME_TYPE_IDR };
        if (displayLayer && displayLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
            AVSampleBufferDisplayLayer *failedLayer = displayLayer;
            Log(LOG_E, @"Display layer rendering failed: %@", failedLayer.error);
            dispatch_async(dispatch_get_main_queue(), ^{
                @synchronized(self) {
                    if ([self isCurrentDecode:&context] && !self->_compatibilityPending && failedLayer == self->displayLayer &&
                        failedLayer.status == AVQueuedSampleBufferRenderingStatusFailed) {
                        [self reinitializeDisplayLayer];
                    }
                }
            });
            free(data);
            return DR_NEED_IDR;
        }
        description = (CMVideoFormatDescriptionRef)CFRetain(formatDesc);
    }
    CMSampleBufferRef sample = [self createPictureSample:data length:length codec:codec description:description
                                              frameRate:rate frameType:frameType pts:pts];
    CFRelease(description);
    if (!sample) {
        @synchronized(self) {
            if ([self isCurrentDecode:&context]) {
                os_unfair_lock_lock(&_statsLock);
                _submitProgress.sampleFailures++;
                os_unfair_lock_unlock(&_statsLock);
            }
        }
        return DR_NEED_IDR;
    }
    BOOL accepted = [self submitCompressedSample:sample frameContext:context];
    CFRelease(sample);
    return accepted ? DR_OK : DR_NEED_IDR;
}

@end
