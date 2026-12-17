//
//  AIEventEmitter.m
//  Moonlight
//

#import "AIEventEmitter.h"

#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static const off_t AIEventLogLimit = 16 * 1024 * 1024;

static dispatch_queue_t AIEventQueue(void) {
    static dispatch_queue_t queue;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        queue = dispatch_queue_create("moonlight.ai-events", DISPATCH_QUEUE_SERIAL);
    });
    return queue;
}

// Do not follow a symlink in a parent either, including when making the log
// directory. An invalid override must never fall back to the real log.
static int AIEventDirectory(NSString *path, BOOL create) {
    NSArray<NSString *> *parts = path.pathComponents;
    if (!path.isAbsolutePath || parts.count < 2 || [parts containsObject:@".."] ||
        [parts containsObject:@"."] || [path hasSuffix:@"/"]) {
        errno = EINVAL;
        return -1;
    }
    const int flags = O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW;
    int dir = open("/", flags);
    for (NSUInteger i = 1; dir >= 0 && i + 1 < parts.count; i++) {
        const char *name = parts[i].fileSystemRepresentation;
        int child = openat(dir, name, flags);
        if (child < 0 && errno == ENOENT && create) {
            if (mkdirat(dir, name, 0700) == 0 || errno == EEXIST) {
                child = openat(dir, name, flags);
            }
        }
        int saved = errno;
        close(dir);
        dir = child;
        errno = saved;
    }
    return dir;
}

static BOOL AIEventRegularFile(const struct stat *info) {
    return S_ISREG(info->st_mode) && info->st_nlink == 1 && info->st_uid == geteuid();
}

static BOOL AIEventLock(int fd, int operation) {
    // A stalled or unrelated lock holder must not hang the headless client.
    for (unsigned attempt = 0; attempt < 100; attempt++) {
        if (flock(fd, operation | LOCK_NB) == 0) return YES;
        if (errno != EINTR && errno != EWOULDBLOCK) return NO;
        usleep(5000);
    }
    errno = EBUSY;
    return NO;
}

// Returns a locked descriptor owned by exactly one operation. No check/create
// split that can truncate a racing writer, and no cached cursor after rotation.
static int AIEventOpen(NSString *path, BOOL append, struct stat *info) {
    int dir = AIEventDirectory(path, append);
    if (dir < 0) return -1;
    NSString *leaf = path.lastPathComponent;
    const char *name = leaf.fileSystemRepresentation;
    struct stat entry;
    int fd = -1;
    int found = fstatat(dir, name, &entry, AT_SYMLINK_NOFOLLOW);
    if (found == 0 && !AIEventRegularFile(&entry)) {
        errno = EINVAL;
    } else if (found == 0 || (append && errno == ENOENT)) {
        int flags = O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | O_NOCTTY;
        flags |= append ? (O_RDWR | O_APPEND | O_CREAT) : O_RDONLY;
        fd = openat(dir, name, flags, 0600);
    }
    int saved = errno;
    close(dir);
    if (fd < 0) {
        errno = saved;
        return -1;
    }
    if (!AIEventLock(fd, append ? LOCK_EX : LOCK_SH) || fstat(fd, info) != 0 ||
        !AIEventRegularFile(info) || lstat(path.fileSystemRepresentation, &entry) != 0 ||
        !AIEventRegularFile(&entry) || info->st_dev != entry.st_dev || info->st_ino != entry.st_ino) {
        close(fd);
        errno = EIO; // Losing a race after open is not an absent log.
        return -1;
    }
    return fd;
}

static BOOL AIEventRead(int fd, void *buffer, size_t length, off_t offset) {
    uint8_t *cursor = buffer;
    while (length > 0) {
        ssize_t n = pread(fd, cursor, length, offset);
        if (n < 0 && errno == EINTR) continue;
        if (n <= 0) return NO;
        cursor += n;
        offset += n;
        length -= (size_t)n;
    }
    return YES;
}

static void AIEventAppend(NSString *path, NSData *line) {
    struct stat info;
    int fd = AIEventOpen(path, YES, &info);
    if (fd < 0) return;
    if (info.st_size < 0 || info.st_size > AIEventLogLimit ||
        line.length > (NSUInteger)(AIEventLogLimit - info.st_size)) {
        close(fd);
        return;
    }
    // Keep even an interrupted writer's bytes intact. Never glue a new JSON
    // object to a partial record or truncate someone else's evidence.
    char last;
    if (info.st_size == 0 || (AIEventRead(fd, &last, 1, info.st_size - 1) && last == '\n')) {
        const uint8_t *cursor = line.bytes;
        size_t left = line.length;
        while (left > 0) {
            ssize_t n = write(fd, cursor, left);
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) break;
            cursor += n;
            left -= (size_t)n;
        }
        // Best effort, including after a short write. Never retry the whole
        // record on sync failure: the bytes may already be present.
        while (fsync(fd) < 0 && errno == EINTR) {}
    }
    close(fd); // Also releases the advisory lock.
}

static NSData *AIEventReadError(int code, NSError **error) {
    if (error) *error = [NSError errorWithDomain:NSPOSIXErrorDomain code:code userInfo:nil];
    return nil;
}

@implementation AIEventEmitter

+ (NSString *)eventsFilePath {
    const char *override = getenv("ML_AI_EVENTS_PATH");
    if (override != NULL) {
        // Empty, invalid UTF-8, relative and unexpanded tilde paths must not
        // select the default log, or be interpreted relative to the root fd.
        NSString *path = [NSString stringWithUTF8String:override];
        return [path hasPrefix:@"/"] ? path : @"";
    }
    NSString *logs = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs/Moonlight"];
    return [logs stringByAppendingPathComponent:@"ai-events.jsonl"];
}

+ (void)emit:(NSString *)event data:(nullable NSDictionary<NSString *, id> *)data {
    if (event.length == 0) return;
    NSString *path = [self eventsFilePath];
    NSString *eventCopy = [event copy];
    NSDictionary *dataCopy = data.count > 0 ? [data copy] : nil;
    dispatch_async(AIEventQueue(), ^{
        @autoreleasepool {
            [self appendLineForEvent:eventCopy data:dataCopy path:path];
        }
    });
}

+ (void)flushAndClose {
    // Each queued append has synced and closed its own descriptor before
    // this barrier runs. The next emit can open a different file.
    dispatch_sync(AIEventQueue(), ^{});
}

+ (void)appendLineForEvent:(NSString *)event data:(nullable NSDictionary<NSString *, id> *)data
                      path:(NSString *)path {
    static unsigned long long sequence;
    static NSDateFormatter *formatter;
    if (formatter == nil) {
        formatter = [[NSDateFormatter alloc] init];
        formatter.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        formatter.timeZone = [NSTimeZone timeZoneWithName:@"UTC"];
        formatter.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
    }
    NSMutableDictionary *line = [NSMutableDictionary dictionary];
    line[@"ts"] = [formatter stringFromDate:[NSDate date]];
    sequence += 1;
    line[@"seq"] = @(sequence);
    line[@"pid"] = @(getpid());
    line[@"event"] = event;
    if (data != nil) {
        line[@"data"] = data;
    }
    if (![NSJSONSerialization isValidJSONObject:line]) return;
    NSData *bytes = [NSJSONSerialization dataWithJSONObject:line options:0 error:NULL];
    if (!bytes) return;
    NSMutableData *lineData = [NSMutableData dataWithData:bytes];
    [lineData appendBytes:(const uint8_t *)"\n" length:1];
    AIEventAppend(path, lineData);
}

+ (nullable NSData *)eventSnapshotWithCount:(NSUInteger *)count error:(NSError **)error {
    *count = 0;
    NSString *path = [self eventsFilePath];
    struct stat info;
    int fd = AIEventOpen(path, NO, &info);
    if (fd < 0) return AIEventReadError(errno, error);
    if (info.st_size < 0 || info.st_size > AIEventLogLimit) {
        close(fd);
        return AIEventReadError(EFBIG, error);
    }
    NSMutableData *bytes = [NSMutableData dataWithLength:(NSUInteger)info.st_size];
    struct stat after;
    BOOL complete = AIEventRead(fd, bytes.mutableBytes, bytes.length, 0) &&
        lstat(path.fileSystemRepresentation, &after) == 0 && AIEventRegularFile(&after) &&
        after.st_dev == info.st_dev && after.st_ino == info.st_ino && after.st_size == info.st_size;
    close(fd); // Validation and a slow consumer must not block the writer.
    if (!complete) return AIEventReadError(EIO, error);

    // Validate framing without normalizing whitespace, re-encoding or adding
    // a newline to the exact byte snapshot returned to the caller.
    const uint8_t *start = bytes.bytes;
    NSUInteger records = 0;
    BOOL framingFailed = NO;
    size_t remaining = bytes.length;
    while (remaining > 0) {
        const uint8_t *end = memchr(start, '\n', remaining);
        if (!end) { framingFailed = YES; break; }
        size_t length = (size_t)(end - start);
        @autoreleasepool {
            NSData *row = [NSData dataWithBytes:start length:length];
            if (![[NSString alloc] initWithData:row encoding:NSUTF8StringEncoding] ||
                memchr(start, '\0', length) ||
                ![[NSJSONSerialization JSONObjectWithData:row options:0 error:NULL]
                  isKindOfClass:NSDictionary.class]) {
                framingFailed = YES;
                break;
            }
        }
        records++;
        start = end + 1;
        remaining -= length + 1;
    }
    // A rejected frame must leave the loop before the snapshot is returned: an
    // early return from inside the per-row autorelease pool raced the ARC
    // write-back of `error` and retained a dangling pointer. One exit keeps the
    // error out-param and the byte snapshot alive together.
    if (framingFailed) return AIEventReadError(EBADMSG, error);
    *count = records;
    return bytes;
}

@end
