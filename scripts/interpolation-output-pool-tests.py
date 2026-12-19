#!/usr/bin/env python3
"""Prove the interpolation output pool really builds, with the shipping methods on real VideoToolbox.

The 4:4:4 hold-back fixed one layer of "interpolation never mounts" and exposed the next:
every output pool creation failed with -6682 (kCVReturnInternalError) on Apple M2 /
macOS 26, so even a 4:2:0 stream that the configuration accepts never reached the
interpolator. The cause is measurable, not folklore:

  VTLowLatencyFrameInterpolationConfiguration.destinationPixelBufferAttributes carries
  the frame geometry (Width/Height/ExtendedPixels...) plus its own pixel format.
  The old attribute step ran those attributes through
  CVPixelBufferCreateResolvedAttributesDictionary, which refuses geometry alongside
  extended pixels (-6660 measured), and then fell back to the renderer's preferred
  attributes ALONE -- a dictionary with a pixel format, Metal and IOSurface keys but
  no width or height. CVPixelBufferPoolCreate cannot build a pool of unknown size and
  answers -6682. Every session, every Mac, silently: the settings page said the
  engine, the runtime said warm, and no interpolated frame was ever made.

The third layer arrived once the pool existed: the merge overrode the configuration's
own destination format with the renderer's preferred BGRA, the pool built, buffers came
back, and every submit failed with VTFrameProcessorProcessingError (-19740, underlying
-50, measured on Apple M2 / macOS 26). A low-latency interpolation destination must use
the pixel format the configuration advertises -- 420v for a video-range stream -- so the
configuration is the authority on the format and the preferred value only fills a gap.

The probe lifts the two shipping methods --
resolvedFrameProcessorAttributesWithPreferredPixelFormat:baseAttributes: and
ensureFrameInterpolationOutputPoolForConfiguration:sourcePixelFormat: -- straight out
of VideoDecoderRenderer.m, hands them a real low-latency configuration, and demands a
usable pool: one that allocates a real 1920x1080 buffer in the configuration's own
format. It then submits the pool's buffer to a started session and demands the callback
report success -- a pool that builds but rejects every frame is how -19740 shipped. The
old resolver shape and a BGRA-overriding merge are replayed as planted mutations, each
must fail its own assertion, so the test is the regression and not a photo of today's
green.
"""
import os, re, subprocess, sys, tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import apple_toolchain

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
RENDERER = os.path.join(ROOT, "Limelight", "Stream", "VideoDecoderRenderer.m")

RESOLVER = "- (NSDictionary *)resolvedFrameProcessorAttributesWithPreferredPixelFormat:"
POOL = "- (BOOL)ensureFrameInterpolationOutputPoolForConfiguration:"

# The attribute step as it shipped before the fix: resolver first, bare preferred on
# refusal. Written out from git history, not paraphrased, so replaying it here is
# running the old code and not an impression of it.
LEGACY_RESOLVER = r"""
- (NSDictionary *)resolvedFrameProcessorAttributesWithPreferredPixelFormat:(OSType)preferredPixelFormat
                                                             baseAttributes:(NSDictionary *)baseAttributes
{
    NSDictionary *preferredAttributes = @{
        (id)kCVPixelBufferPixelFormatTypeKey: @(preferredPixelFormat),
        (id)kCVPixelBufferMetalCompatibilityKey: @YES,
        (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
    };

    CFDictionaryRef resolved = NULL;
    CVReturn status = CVPixelBufferCreateResolvedAttributesDictionary(kCFAllocatorDefault,
                                                                      (__bridge CFArrayRef)@[preferredAttributes, baseAttributes ?: @{}],
                                                                      &resolved);
    if (status != kCVReturnSuccess || resolved == NULL) {
        return preferredAttributes;
    }

    return CFBridgingRelease(resolved);
}
"""

DRIVER = r"""
#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>
#import <dispatch/dispatch.h>
#import <string.h>

@interface FakeRenderer : NSObject {
@public
    CVPixelBufferPoolRef _frameInterpolationOutputPool;
    OSType _frameInterpolationSourcePixelFormat;
    id _frameInterpolationProcessor;
    NSUInteger _interpolationOverloadStrikes;
    BOOL _interpolationSuspended;
    uint64_t _interpolationSuspendedSinceMs;
    uint64_t _interpolationProbeBackoffMs;
}
@end

// The renderer logs through its own macro; the probe stays quiet but compiles.
#define Log(level, fmt, ...) ((void)0)
#define LOG_W 3

@implementation FakeRenderer
@@RESOLVER@@
@@POOL@@
// The probe's job is the pool, not the format survey; the format gate belongs to the
// sibling probe and always answers "yes, build the pool" here.
- (BOOL)frameInterpolationConfiguration:(VTLowLatencyFrameInterpolationConfiguration *)configuration
                 supportsSourcePixelFormat:(OSType)pixelFormat {
    return YES;
}
@end

static CVPixelBufferRef newDestination(VTLowLatencyFrameInterpolationConfiguration *configuration,
                                       VTFrameProcessor *session, BOOL reference) {
    @autoreleasepool {
        if (reference) {
            CVPixelBufferRef native = NULL;
            CVReturn result = CVPixelBufferCreate(kCFAllocatorDefault, 1920, 1080,
                kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                (__bridge CFDictionaryRef)configuration.destinationPixelBufferAttributes, &native);
            return result == kCVReturnSuccess ? native : NULL;
        }
        FakeRenderer *renderer = [[FakeRenderer alloc] init];
        renderer->_interpolationOverloadStrikes = 3;
        renderer->_interpolationSuspended = YES;
        if ([renderer ensureFrameInterpolationOutputPoolForConfiguration:configuration sourcePixelFormat:0x34323076] ||
            renderer->_interpolationOverloadStrikes != 3 || !renderer->_interpolationSuspended) {
            printf("scenario breaker refused=0\n"); return 0;
        }
        renderer->_frameInterpolationProcessor = session;
        BOOL built = [renderer ensureFrameInterpolationOutputPoolForConfiguration:configuration
                                                               sourcePixelFormat:0x34323076];
        if (!built || renderer->_frameInterpolationOutputPool == NULL) {
            printf("scenario pool ready=0\n");
            return 0;
        }
        if (renderer->_interpolationOverloadStrikes != 0 || renderer->_interpolationSuspended) {
            printf("scenario breaker fresh=0\n"); return 0;
        }
        renderer->_interpolationOverloadStrikes = 3;
        renderer->_interpolationSuspended = YES;
        BOOL cached = [renderer ensureFrameInterpolationOutputPoolForConfiguration:configuration
                                                               sourcePixelFormat:0x34323076];
        if (!cached || renderer->_interpolationOverloadStrikes != 3 || !renderer->_interpolationSuspended) {
            printf("scenario breaker cached=0\n"); return 0;
        }
        BOOL rebuilt = [renderer ensureFrameInterpolationOutputPoolForConfiguration:configuration
                                                                sourcePixelFormat:0x34323066];
        if (!rebuilt || renderer->_interpolationOverloadStrikes != 0 || renderer->_interpolationSuspended) {
            printf("scenario breaker rebuild=0\n"); return 0;
        }
        printf("scenario breaker fresh=1 cached=1 rebuild=1 refused=1\n");
        CVPixelBufferRef buffer = NULL;
        CVReturn status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault,
                                                             renderer->_frameInterpolationOutputPool,
                                                             &buffer);
        CVPixelBufferPoolRelease(renderer->_frameInterpolationOutputPool);
        if (status != kCVReturnSuccess || buffer == NULL) {
            printf("scenario pool ready=1 buffer=0\n");
            return 0;
        }
        return buffer;
    }
}

int main(int argc, char **argv) {
    @autoreleasepool {
        VTLowLatencyFrameInterpolationConfiguration *configuration =
            [[VTLowLatencyFrameInterpolationConfiguration alloc]
                initWithFrameWidth:1920 frameHeight:1080 numberOfInterpolatedFrames:1];
        if (configuration == nil) {
            printf("scenario pool skipped\n");
            return 0;
        }
        VTFrameProcessor *session = [[VTFrameProcessor alloc] init];
        CVPixelBufferRef buffer = newDestination(configuration, session,
                                                argc == 2 && strcmp(argv[1], "--native") == 0);
        if (!buffer) return 0;
        CVPixelBufferPoolRef sourcePool = NULL;
        NSDictionary *sourceAttributes = @{
            (id)kCVPixelBufferPixelFormatTypeKey: @(0x34323076),
            (id)kCVPixelBufferWidthKey: @1920,
            (id)kCVPixelBufferHeightKey: @1080,
            (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
        };
        if (CVPixelBufferPoolCreate(kCFAllocatorDefault, NULL,
                (__bridge CFDictionaryRef)sourceAttributes, &sourcePool) != kCVReturnSuccess) return 1;
        printf("scenario pool ready=1 buffer=1 width=%zu height=%zu fmt=0x%X\n",
               CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
               (unsigned)CVPixelBufferGetPixelFormatType(buffer));

        // A pool that builds is not a pool that interpolates. Submit the shipping
        // pool's buffer to a started session and report what the callback says;
        // -19740 is the number the override bug shipped behind.
        NSError *sessionError = nil;
        if (![session startSessionWithConfiguration:configuration error:&sessionError]) {
            printf("scenario submit ok=0 err=session\n");
            CVPixelBufferRelease(buffer);
            return 0;
        }
        CVPixelBufferRef source = NULL, previous = NULL;
        if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, sourcePool, &source) != kCVReturnSuccess ||
            CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, sourcePool, &previous) != kCVReturnSuccess) return 1;
        VTFrameProcessorFrame *sourceFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:source presentationTimeStamp:CMTimeMake(4, 60)];
        VTFrameProcessorFrame *previousFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:previous presentationTimeStamp:CMTimeMake(2, 60)];
        VTFrameProcessorFrame *destinationFrame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:buffer presentationTimeStamp:CMTimeMake(3, 60)];
        if (!sourceFrame || !previousFrame || !destinationFrame) return 1;
        VTLowLatencyFrameInterpolationParameters *params =
            [[VTLowLatencyFrameInterpolationParameters alloc]
                initWithSourceFrame:sourceFrame
                      previousFrame:previousFrame
                   interpolationPhase:@[@(0.5)]
                    destinationFrames:@[destinationFrame]];
        if (params == nil) {
            printf("scenario submit ok=0 err=init\n");
        } else {
            dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
            __block NSError *failure = nil;
            [session processWithParameters:params
                         completionHandler:^(id<VTFrameProcessorParameters> completed, NSError *error) {
                failure = error;
                dispatch_semaphore_signal(semaphore);
            }];
            if (dispatch_semaphore_wait(semaphore,
                    dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)) == 0) {
                id underlying = failure.userInfo[NSUnderlyingErrorKey];
                NSInteger cause = [underlying isKindOfClass:NSError.class] ? [(NSError *)underlying code] :
                    [underlying isKindOfClass:NSNumber.class] ? [underlying integerValue] : 0;
                printf("scenario submit ok=%d err=%ld vt=%d cause=%ld\n", failure == nil,
                       (long)failure.code, [failure.domain isEqualToString:VTFrameProcessorErrorDomain],
                       (long)cause);
            } else {
                printf("scenario submit ok=0 err=timeout\n");
            }
        }
        if (source) CVPixelBufferRelease(source);
        if (previous) CVPixelBufferRelease(previous);
        CVPixelBufferRelease(buffer);
        [session endSession];
        if (sourcePool) CVPixelBufferPoolRelease(sourcePool);
    }
    return 0;
}
"""


def read(path):
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def brace_span(text, start):
    brace = text.index("{", start)
    depth, index = 0, brace
    while index < len(text):
        if text[index] == "{":
            depth += 1
        elif text[index] == "}":
            depth -= 1
            if depth == 0:
                return text[start:index + 1]
        index += 1
    raise AssertionError("unbalanced braces in " + text[start:start + 60])


def definition_span(text, signature):
    for match in re.finditer(re.escape(signature), text):
        semicolon = text.find(";", match.start())
        brace = text.find("{", match.start())
        if 0 <= brace < semicolon:
            return brace_span(text, match.start())
    raise AssertionError("no definition of " + signature)


def strip_objc_comments(method):
    method = re.sub(r"/\*.*?\*/", " ", method, flags=re.S)
    return re.sub(r"//[^\n]*", " ", method)


def build(source, resolver=None, pool=None):
    return (DRIVER
            .replace("@@RESOLVER@@", definition_span(source, RESOLVER) if resolver is None else resolver)
            .replace("@@POOL@@", definition_span(source, POOL) if pool is None else pool))


def compiled(source, name, clang, sdk, *arguments):
    with tempfile.TemporaryDirectory() as work:
        path = os.path.join(work, name + ".m")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(source)
        command = [clang, "-fobjc-arc", "-isysroot", sdk, "-mmacosx-version-min=26.0",
                   "-framework", "Foundation", "-framework", "CoreVideo",
                   "-framework", "CoreMedia", "-framework", "VideoToolbox", path, "-o", os.path.join(work, name)]
        built = subprocess.run(command, capture_output=True, text=True)
        if built.returncode != 0:
            return None, (built.stdout + built.stderr).strip()[-1800:]
        ran = subprocess.run([os.path.join(work, name), *arguments], capture_output=True, text=True, timeout=30)
        return ran.stdout if ran.returncode == 0 else None, (ran.stdout + ran.stderr).strip()[-1800:]


def fields_from(output):
    lines = [line for line in output.splitlines() if line.startswith("scenario ")]
    return dict(pair.split("=", 1) for line in lines for pair in line.split()[2:] if "=" in pair)


def hosted_mac_vm():
    if os.getenv("GITHUB_ACTIONS") != "true" or os.getenv("RUNNER_ENVIRONMENT") != "github-hosted":
        return False

    def sysctl(name):
        result = subprocess.run(["/usr/sbin/sysctl", "-n", name], capture_output=True, text=True)
        return result.stdout.strip() if result.returncode == 0 else ""

    return sysctl("kern.hv_vmm_present") == "1" or sysctl("hw.model").startswith("VirtualMac")


def unavailable_on_vm(virtual, native, shipping):
    required = {"ready": "1", "buffer": "1", "width": "1920", "height": "1080",
                "fmt": "0x34323076", "ok": "0", "vt": "1"}
    return (virtual and native.get("err") in ("-19730", "-19740") and "cause" in native
            and native["err"] == shipping.get("err") and native["cause"] == shipping.get("cause")
            and all(native.get(key) == shipping.get(key) == value for key, value in required.items()))


failures = []


def check(ok, message):
    print("%-4s %s" % ("ok" if ok else "FAIL", message))
    if not ok:
        failures.append(message)


def main():
    source = read(RENDERER)
    print("-- does the interpolation output pool really exist --")

    rejected = dict(ready="1", buffer="1", width="1920", height="1080", fmt="0x34323076",
                    ok="0", vt="1", err="-19740", cause="-50")
    check(unavailable_on_vm(True, rejected, rejected) and not unavailable_on_vm(False, rejected, rejected),
          "matching processor failures can only diagnose a hosted virtual Mac")
    for invalid in [dict(rejected, err="-19741"), dict(rejected, fmt="0x42475241"), dict(rejected, vt="0"), {}]:
        check(not unavailable_on_vm(True, invalid, invalid), "matching invalid controls still fail")
    for difference in [dict(ok="1", err="0"), dict(fmt="0x42475241"), dict(err="timeout"),
                       dict(err="-19741"), dict(vt="0"), dict(cause="0"), dict(width="0")]:
        altered = dict(rejected, **difference)
        check(not unavailable_on_vm(True, altered, rejected) and not unavailable_on_vm(True, rejected, altered),
              "a mismatched reference or shipping callback is never excused: %s" % difference)

    resolver = definition_span(source, RESOLVER)
    pool = definition_span(source, POOL)

    # --- shape of the fix, before running it ---------------------------------
    check("NSMutableDictionary" in resolver and "initWithDictionary:baseAttributes" in resolver,
          "the attribute step starts from the configuration's own attributes, so its "
          "geometry and pixel format survive instead of asking the resolver that refuses it")
    check("CVPixelBufferCreateResolvedAttributesDictionary" not in strip_objc_comments(resolver),
          "the resolver that returned -6660 on this combination is gone from the merge")
    check("preferredAttributes;" not in strip_objc_comments(resolver),
          "no path returns the bare preferred attributes -- a pool without width "
          "and height is how every interpolation silently died")
    check("kCVPixelBufferPixelFormatTypeKey] == nil" in strip_objc_comments(resolver),
          "the preferred pixel format only fills a gap -- the configuration's own "
          "destination format is the authority, which is what -19740 demanded")
    check("CVPixelBufferPoolCreate" in pool,
          "the pool step still builds a real CVPixelBufferPool")

    try:
        clang, sdk = apple_toolchain.clang_and_sdk("interpolation output pool probe")
    except SystemExit as error:  # a host with no Apple compiler is a skip
        print("%s" % error)
        return 1 if sys.platform == "darwin" and os.getenv("CI") else 0

    # --- the shipping methods, on real VideoToolbox --------------------------
    out, log = compiled(build(source), "clean", clang, sdk)
    check(out is not None,
          "the shipping pool methods compile" if out is not None
          else "the shipping pool methods must compile:" + log)
    if out is None:
        return finish()
    if "skipped" in out:
        check(not os.getenv("CI"), "this host has no low-latency interpolation configuration")
        return finish()
    print("     %s" % out.strip())
    fields = fields_from(out)
    check(fields.get("ready") == "1",
          "a real 1920x1080 configuration builds an output pool (the pre-fix "
          "code answered -6682 here and interpolation never mounted)")
    check(fields.get("buffer") == "1",
          "the pool hands out a real pixel buffer")
    check(fields.get("width") == "1920" and fields.get("height") == "1080",
          "the buffers carry the configuration's geometry, not an unspecified size")
    check(fields.get("fmt") == "0x34323076",
          "the buffers carry the configuration's own video-range 4:2:0 format, "
          "not the renderer's preferred override")
    check(all(fields.get(key) == "1" for key in ("fresh", "cached", "rebuild", "refused")),
          "new/rebuilt pool resets overload, while cached/refused pool preserves suspension")
    for name, broken_pool in (
        ("no-strike-reset", pool.replace("_interpolationOverloadStrikes = 0;", "_interpolationOverloadStrikes += 0;")),
        ("no-suspension-reset", pool.replace("_interpolationSuspended = NO;", "_interpolationSuspended = _interpolationSuspended;")),
        ("cached-pool-rebuild", pool.replace("_frameInterpolationSourcePixelFormat == sourcePixelFormat", "_frameInterpolationSourcePixelFormat == 0")),
    ):
        bad, detail = compiled(build(source, pool=broken_pool), name, clang, sdk)
        check(bad is not None, name + " must compile before it can be rejected: " + detail)
        if bad is not None:
            check("scenario breaker" in bad and "=0" in bad and "fresh=1 cached=1 rebuild=1 refused=1" not in bad,
                  name + " is caught by actual pool lifecycle replay")
    reference, log = compiled(build(source), "native", clang, sdk, "--native")
    native = fields_from(reference or "")
    virtual = hosted_mac_vm()
    print("     native control (hosted VM=%s): %s" % (virtual, (reference or "").strip()))
    check(native.get("ready") == native.get("buffer") == "1" and native.get("width") == "1920"
          and native.get("height") == "1080" and native.get("fmt") == "0x34323076",
          "CoreVideo allocates a native 420v control without either renderer method")
    unavailable = unavailable_on_vm(virtual, native, fields)
    if not unavailable:
        check(native.get("ok") == "1" and native.get("err") == "0", "the native control processes a frame")
        check(fields.get("ok") == "1" and fields.get("err") == "0",
              "the shipping pool's buffer submits to a started session and the callback "
              "reports success (a BGRA destination reported -19740 for every frame)")
    else:
        print("     hosted VM cannot process native or renderer 420v (VT %s); "
              "real interpolation must pass on the physical Mac" % native["err"])

    # --- the old code has to fail these same assertions ----------------------
    legacy, log = compiled(build(source, resolver=LEGACY_RESOLVER), "legacy", clang, sdk)
    check(legacy is not None,
          "the pre-fix resolver shape compiles" if legacy is not None
          else "the pre-fix resolver shape must compile:" + log)
    if legacy is not None:
        check("ready=0" in legacy,
              "the probe catches the old resolver+fallback attribute step "
              "(it reported %r where the fix reports a pool)" % legacy.strip())

    # --- a merge that loses the geometry has to fail too ---------------------
    stripped = resolver.replace(
        "NSMutableDictionary *merged = [[NSMutableDictionary alloc] initWithDictionary:baseAttributes ?: @{}];",
        "NSMutableDictionary *merged = [[NSMutableDictionary alloc] init];")
    check(stripped != resolver, "the mutation that drops the geometry is a real edit")
    bad, log = compiled(build(source, resolver=stripped), "stripped", clang, sdk)
    check(bad is not None,
          "the geometry-stripped mutation compiles" if bad is not None
          else "the geometry-stripped mutation must compile:" + log)
    if bad is not None:
        check("ready=0" in bad,
              "the probe notices an attribute merge that forgets the frame size "
              "(reported %r)" % bad.strip())

    # --- the shipped bug: overriding the format builds a pool that never submits
    overriding = resolver.replace(
        "if (merged[(id)kCVPixelBufferPixelFormatTypeKey] == nil) {",
        "if (YES) {")
    check(overriding != resolver, "the mutation that reinstates the format override is a real edit")
    overridden, log = compiled(build(source, resolver=overriding), "override", clang, sdk)
    check(overridden is not None,
          "the format-overriding mutation compiles" if overridden is not None
          else "the format-overriding mutation must compile:" + log)
    if overridden is not None:
        print("     %s" % overridden.strip())
        check("fmt=0x42475241" in overridden,
              "the mutation really ships BGRA destinations (reported %r)" % overridden.strip())
        if not unavailable or native["err"] == "-19740":
            check("ok=0 err=-19740" in overridden,
                  "the probe catches the override bug where it actually hurt: the pool "
                  "builds, the buffers exist, and every submit fails -19740 (reported %r)"
                  % overridden.strip())
        else:
            check(fields_from(overridden).get("err") in ("-19730", "-19740") and "ok=0" in overridden,
                  "even without a working native session the BGRA mutation must be rejected by VT")

    return finish()


def finish():
    print("%d interpolation-output-pool failures" % len(failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
