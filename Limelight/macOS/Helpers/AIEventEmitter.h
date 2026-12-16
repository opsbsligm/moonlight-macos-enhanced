//
//  AIEventEmitter.h
//  Moonlight
//
//  Semantic runtime event stream for Agent consumption. Each event is one
//  JSON line appended to a JSONL file. The schema is stable: the `event`
//  field names the event type, `data` carries typed fields, `seq` is a
//  process-wide monotonic counter, and `ts` is ISO-8601 UTC.
//
//  Best effort: a private queue orders this process's writes; cooperating
//  processes use an advisory file lock. A torn tail is preserved, not repaired.
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AIEventEmitter : NSObject

/// Emit a semantic event. `event` is a stable snake_case identifier
/// (e.g. "key_mapping", "edge_controls_opened"). `data` holds typed
/// values that an Agent can branch on without parsing prose. Passing
/// nil for data is valid (the key is omitted, not an empty object).
+ (void)emit:(NSString *)event data:(nullable NSDictionary<NSString *, id> *)data;

/// The absolute path of the JSONL event file. An invalid ML_AI_EVENTS_PATH
/// override resolves to an empty path instead of the default file.
+ (NSString *)eventsFilePath;

/// Drain previously queued appends, including their sync and close attempts.
/// This is a barrier, not an acknowledgement that storage accepted the data.
+ (void)flushAndClose;

/// Read a bounded, complete JSONL snapshot without creating or modifying it.
/// Distinguishes ENOENT (not created yet), EFBIG, EBADMSG and I/O errors.
+ (nullable NSData *)eventSnapshotWithCount:(NSUInteger *)count
                                      error:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
