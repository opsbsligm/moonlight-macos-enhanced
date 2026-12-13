// Bounded asynchronous VT super-resolution admission/publication decisions.
#pragma once
#include <stdbool.h>
#include <stdint.h>
static inline bool MLEnhancementMayPublish(uint64_t taskGeneration, uint64_t currentGeneration,
                                           uint64_t taskSequence, uint64_t currentSequence,
                                           bool inputIsCurrent, bool alreadySubmitted) {
    return taskGeneration == currentGeneration && taskSequence == currentSequence &&
           inputIsCurrent && !alreadySubmitted;
}
static inline bool MLEnhancementShouldWait(bool sameInput, uint64_t startedAtMs,
                                          uint64_t nowMs, uint64_t budgetMs) {
    return sameInput && nowMs >= startedAtMs && nowMs - startedAtMs < budgetMs;
}

// Current-session circuit breaker: isolated mild overruns can recover, but a
// failed call or a four-period task must not continually occupy the accelerator.
// Missing the publish deadline alone is not an overrun the engine can be killed
// for: measured on the acceptance machine, one 1080p VTLLFI call costs 18-41ms
// against an 11ms source-frame deadline, and every such call still lands inside
// the doubled cadence's own recovery room. Striking those charges the engine for
// the calendar, not the compute, and opens the breaker on the first three frames
// of every dynamic scene. A call at twice the deadline is a different answer --
// that is the pace at which the single-flight task stops being an addition to
// the frame and starts being a tax on it -- so gross overruns accumulate and the
// severe multiplier still trips at once.
// Four times the budget is the severe pace, but it trips at once only after
// the engine has already shown it is slow (at least one earlier strike): a
// single 98-109ms call against a 22ms budget was measured on the acceptance
// machine as GPU preemption in a large scene, not engine death -- the same
// engine then interpolated 31fps for hours before and after. Charging that
// isolated spike with a full trip opens the breaker for two seconds of
// visible cadence pause over one outlying call, so it scores one strike and
// the next honest call clears it. An engine that truly cannot keep up still
// trips within two frames: a severe call right after any strike, or two
// consecutive gross overloads.
static inline uint32_t MLEnhancementOverloadStrikes(uint32_t previous, bool processed,
                                                   uint64_t elapsedMs, uint64_t budgetMs) {
    if (!processed || budgetMs == 0) return 3;
    // UINT64_MAX is the caller's "the clock underflowed" sentinel, not a
    // measured cost: an unmeasurably long call is a hard trip either way.
    if (elapsedMs == UINT64_MAX) return 3;
    if (elapsedMs / budgetMs >= 4) return previous >= 1 ? 3 : 1;
    if (elapsedMs / budgetMs >= 2) return previous >= 2 ? 3 : previous + 1;
    return 0;
}

// The staging deadline one interpolation task may hold presentation. A display
// period alone is the wrong shape of answer: VT low-latency interpolation is
// lawful work whose cost is set by the image, not by the panel, so a 180Hz
// display period (~5ms) sits below any honest VTLLFI call and opens the breaker
// on the first three frames -- a budget that cannot be met is a refusal wearing
// the breaker's clothes. The deadline is one source frame period: the instant
// the next source supersedes this task's input, so work finished later cannot
// reach a present that still wants it, and MLEnhancementMayPublish already
// refuses that publication. It is still a deadline the task is charged against:
// a call over the budget scores a strike and a call at four times the budget
// trips the breaker once the engine has already shown it is slow, so an
// engine that cannot keep up still stops.
static inline uint64_t MLEnhancementStagingBudgetMs(double refreshHz, int sourceFps) {
    if (refreshHz <= 0.0 || sourceFps <= 0) {
        return 16;
    }
    const double sourceFrameMs = 1000.0 / (double)sourceFps;
    const double displayFrameMs = 1000.0 / refreshHz;
    double budget = sourceFrameMs;
    if (budget < displayFrameMs) {
        budget = displayFrameMs;
    }
    // A service window below this cannot hold a real call at any resolution, so
    // a high refresh rate must not squeeze it away.
    if (budget < 8.0) {
        budget = 8.0;
    }
    uint64_t floored = (uint64_t)budget;
    return floored < 1 ? 1 : floored;
}

// The same deadline again, once the engine has shown what a call costs. A fixed
// window guesses; a measured one knows. The EMA of finished calls sets the
// window at a quarter above the typical call. The window may never exceed two
// source frames as a floor for its ceiling -- past four source frames the task
// came from, and a call that slow should earn strikes under the multiplier
// rules above rather than be forgiven by a budget that grew out of all reason.
// The ceiling itself follows the measured engine above that floor at 1.5x its
// typical call: the measured 1080p VTLLFI call costs 18-41ms, so at a 90fps
// source the old fixed 22ms ceiling sat below the typical call and struck the
// engine for being honest on every frame.
static inline uint64_t MLEnhancementAdaptiveBudgetMs(uint64_t emaCallMs,
                                                    double refreshHz, int sourceFps) {
    const uint64_t frameBudget = MLEnhancementStagingBudgetMs(refreshHz, sourceFps);
    if (emaCallMs == 0) {
        return frameBudget;
    }
    uint64_t measured = emaCallMs + emaCallMs / 4 + 1;
    uint64_t emaCeiling = (emaCallMs * 3) / 2;
    uint64_t ceiling = emaCeiling > 2 * frameBudget ? emaCeiling : 2 * frameBudget;
    if (ceiling > 4 * frameBudget) {
        ceiling = 4 * frameBudget;
    }
    if (measured > ceiling) {
        measured = ceiling;
    }
    return measured > frameBudget ? measured : frameBudget;
}

// Compare against the last accepted budget. Subtract in descending order so
// a one-millisecond change in either direction cannot wrap an unsigned delta.
static inline uint64_t MLEnhancementStableBudgetMs(uint64_t current, uint64_t candidate) {
    uint64_t delta = candidate > current ? candidate - current : current - candidate;
    return delta > 2 ? candidate : current;
}

// A completed VT task can lose its source before the main thread redraws.
// Give the next source a chance to submit before waiting for VT again.
static inline bool MLEnhancementNeedsSourceProgress(uint64_t waitingSequence,
                                                    uint64_t sequence, bool midpoint) {
    return !midpoint && waitingSequence != 0 && sequence != 0 && waitingSequence != sequence;
}

// Cooldown probe: a paused engine re-tests one frame after a growing backoff.
// Without this the breaker is permanent for the whole session, so a temporary
// thermal/scaled-frame stall (for example 4x super-resolution while hot) can
// never recover even after the GPU has cooled down.
static inline bool MLEnhancementProbeDue(uint64_t suspendedSinceMs, uint64_t nowMs, uint64_t backoffMs) {
    return nowMs >= suspendedSinceMs && nowMs - suspendedSinceMs >= backoffMs;
}

// A costly probe must also leave room for normal presentation. Cap its compute
// duty cycle by waiting at least eight times the measured call duration, while
// retaining exponential retry and a bounded opportunity to recover.
static inline uint64_t MLEnhancementNextBackoff(uint64_t previousMs, uint64_t elapsedMs) {
    uint64_t exponential = previousMs == 0 ? 2000 : (previousMs >= 30000 ? 60000 : previousMs * 2);
    uint64_t measured = elapsedMs >= 7500 ? 60000 : elapsedMs * 8;
    uint64_t next = exponential > measured ? exponential : measured;
    return next > 60000 ? 60000 : next;
}
