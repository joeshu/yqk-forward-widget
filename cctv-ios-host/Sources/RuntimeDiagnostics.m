#import "RuntimeDiagnostics.h"
#import "HostLogRedactor.h"
#import <UIKit/UIKit.h>
#import <MetricKit/MetricKit.h>
#import <mach/mach.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdatomic.h>
#import <errno.h>

static NSString * const RuntimeDiagnosticsPreferenceKey = @"runtimeDiagnosticsEnabled";
static unsigned long long const RuntimeDiagnosticsMaximumBytes = 4 * 1024 * 1024;
static unsigned long long const RuntimeDiagnosticsRetainedBytes = 3 * 1024 * 1024;
static NSUInteger const RuntimeDiagnosticsMaximumSessions = 24;
static unsigned long long const RuntimeDiagnosticsMaximumTotalBytes = 32 * 1024 * 1024;
static void *RuntimeDiagnosticsQueueKey = &RuntimeDiagnosticsQueueKey;
static RuntimeDiagnostics *RuntimeDiagnosticsExceptionTarget;
static NSUncaughtExceptionHandler *RuntimeDiagnosticsPreviousExceptionHandler;
static BOOL RuntimeDiagnosticsExceptionHandlerInstalled;
static BOOL RuntimeDiagnosticsHandlingException;
static _Atomic(BOOL) RuntimeDiagnosticsCrashEnabled = false;
static char RuntimeDiagnosticsCrashLogPath[2048];

static void RuntimeDiagnosticsWriteAll(int fd, const char *buf, size_t len) {
    size_t offset = 0;
    while (offset < len) {
        ssize_t written = write(fd, buf + offset, len - offset);
        if (written > 0) {
            offset += (size_t)written;
        } else if (written < 0 && errno == EINTR) {
            continue;
        } else {
            break;
        }
    }
}

static NSString *RuntimeDiagnosticsStringValue(id value) {
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return [value stringValue];
    return nil;
}

static void RuntimeDiagnosticsCollectCallStackFrames(id value, NSMutableArray<NSString *> *frames, NSUInteger depth) {
    if (depth > 16 || frames.count >= 16) return;
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in (NSArray *)value) {
            RuntimeDiagnosticsCollectCallStackFrames(item, frames, depth + 1);
            if (frames.count >= 16) break;
        }
        return;
    }
    if (![value isKindOfClass:NSDictionary.class]) return;
    NSDictionary *dictionary = value;
    NSString *binaryUUID = RuntimeDiagnosticsStringValue(dictionary[@"binaryUUID"] ?: dictionary[@"binaryUuid"]);
    NSString *binaryName = RuntimeDiagnosticsStringValue(dictionary[@"binaryName"] ?: dictionary[@"imageName"]);
    NSString *offset = RuntimeDiagnosticsStringValue(dictionary[@"offsetIntoBinaryTextSegment"] ?: dictionary[@"offset"]);
    NSString *sampleCount = RuntimeDiagnosticsStringValue(dictionary[@"sampleCount"]);
    if (offset.length) {
        NSMutableArray<NSString *> *parts = [NSMutableArray array];
        if (binaryName.length) [parts addObject:[NSString stringWithFormat:@"image=%@", binaryName]];
        if (binaryUUID.length) [parts addObject:[NSString stringWithFormat:@"uuid=%@", binaryUUID]];
        if (offset.length) [parts addObject:[NSString stringWithFormat:@"offset=%@", offset]];
        // Addresses are intentionally omitted; UUID plus image offset is enough
        // to locate a frame against the matching dSYM and is more stable.
        if (sampleCount.length) [parts addObject:[NSString stringWithFormat:@"samples=%@", sampleCount]];
        [frames addObject:[parts componentsJoinedByString:@" "]];
    }
    for (id key in dictionary) {
        if (![key isKindOfClass:NSString.class]) continue;
        if ([key isEqualToString:@"binaryImages"] || [key isEqualToString:@"binaryImageList"]) continue;
        RuntimeDiagnosticsCollectCallStackFrames(dictionary[key], frames, depth + 1);
        if (frames.count >= 16) break;
    }
}

static void RuntimeDiagnosticsHandleUncaughtException(NSException *exception) {
    if (!RuntimeDiagnosticsHandlingException) {
        RuntimeDiagnosticsHandlingException = YES;
        if (atomic_load(&RuntimeDiagnosticsCrashEnabled) && RuntimeDiagnosticsCrashLogPath[0] != '\0') {
            int fd = open(RuntimeDiagnosticsCrashLogPath, O_WRONLY | O_APPEND | O_CREAT, 0600);
            if (fd >= 0) {
                static const char prefix[] = "{\"event\":\"uncaught_objc_exception\",\"category\":\"crash\",\"exception_name\":\"";
                static const char suffix[] = "\"}\n";
                RuntimeDiagnosticsWriteAll(fd, prefix, sizeof(prefix) - 1);
                const char *excName = exception ? exception.name.UTF8String : "NSException";
                if (!excName) excName = "NSException";
                char clean[128];
                size_t ci = 0;
                for (size_t i = 0; excName[i] != '\0' && ci < sizeof(clean) - 1; i++) {
                    unsigned char ch = (unsigned char)excName[i];
                    clean[ci++] = (ch >= 0x20 && ch < 0x7f && ch != '"' && ch != '\\') ? (char)ch : '_';
                }
                clean[ci] = '\0';
                RuntimeDiagnosticsWriteAll(fd, clean, ci);
                RuntimeDiagnosticsWriteAll(fd, suffix, sizeof(suffix) - 1);
                close(fd);
            }
        }
        RuntimeDiagnosticsHandlingException = NO;
    }
    NSUncaughtExceptionHandler *previous = RuntimeDiagnosticsPreviousExceptionHandler;
    if (previous && previous != RuntimeDiagnosticsHandleUncaughtException) previous(exception);
}

@interface RuntimeDiagnostics () <MXMetricManagerSubscriber>
@property(nonatomic, copy) NSString *logPath;
@property(nonatomic, copy) NSString *sessionsDirectoryPath;
@property(nonatomic, copy) NSString *legacyLogPath;
@property(nonatomic, copy) NSString *sessionMarkerPath;
@property(nonatomic, copy) NSString *sessionID;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic) BOOL diagnosticModeEnabled;
@property(nonatomic, copy) NSString *previousUnclosedSessionID;
@property(nonatomic, copy, readwrite) NSString *previousSessionTerminationState;
- (id)safeValue:(id)value key:(NSString *)key depth:(NSUInteger)depth;
- (NSString *)safeText:(NSString *)text;
- (NSDictionary * _Nullable)readSessionMarker;
- (BOOL)writeSessionMarker:(NSDictionary *)marker;
- (void)migrateLegacyLogIfNeeded;
- (NSString * _Nullable)pathForSessionID:(nullable NSString *)sessionID;
- (void)pruneOldSessions;
- (void)recordEvent:(NSString *)event category:(NSString *)category fields:(nullable NSDictionary<NSString *, id> *)fields synchronously:(BOOL)synchronously;
- (void)writeLineDataOnQueue:(NSData *)line synchronously:(BOOL)synchronously;
- (void)writeRecordOnQueue:(NSDictionary *)record synchronously:(BOOL)synchronously;
-  (void)trimLogToTail;
@end

static NSString *RuntimeDiagnosticsISO8601String(NSDate *date) {
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ formatter = [NSISO8601DateFormatter new]; });
    @synchronized(formatter) { return [formatter stringFromDate:date ?: NSDate.date] ?: @""; }
}

@implementation RuntimeDiagnostics

+ (instancetype)shared {
    static RuntimeDiagnostics *diagnostics;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ diagnostics = [RuntimeDiagnostics new]; });
    return diagnostics;
}

- (instancetype)init {
    if ((self = [super init])) {
        NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
        NSString *directory = [[support stringByAppendingPathComponent:@"ysp"] stringByAppendingPathComponent:@"diagnostics"];
        self.sessionsDirectoryPath = [directory stringByAppendingPathComponent:@"sessions"];
        self.legacyLogPath = [[directory stringByAppendingPathComponent:@"runtime-debug"] stringByAppendingPathExtension:@"jsonl"];
        self.sessionMarkerPath = [directory stringByAppendingPathComponent:@"runtime-session.json"];
        self.sessionID = NSUUID.UUID.UUIDString.lowercaseString;
        self.logPath = [self pathForSessionID:self.sessionID];
        self.queue = dispatch_queue_create("com.cctvhost.runtime-diagnostics", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(self.queue, RuntimeDiagnosticsQueueKey, (__bridge void *)self, NULL);
        _previousSessionTerminationState = @"unknown";
        _diagnosticModeEnabled = [NSUserDefaults.standardUserDefaults boolForKey:RuntimeDiagnosticsPreferenceKey];
        if (self.logPath.length) {
            const char *fsPath = self.logPath.fileSystemRepresentation;
            if (fsPath) strlcpy(RuntimeDiagnosticsCrashLogPath, fsPath, sizeof(RuntimeDiagnosticsCrashLogPath));
        }
        atomic_store(&RuntimeDiagnosticsCrashEnabled, _diagnosticModeEnabled);
        RuntimeDiagnosticsExceptionTarget = self;
        if (!RuntimeDiagnosticsExceptionHandlerInstalled) {
            RuntimeDiagnosticsPreviousExceptionHandler = NSGetUncaughtExceptionHandler();
            NSSetUncaughtExceptionHandler(RuntimeDiagnosticsHandleUncaughtException);
            RuntimeDiagnosticsExceptionHandlerInstalled = YES;
        }
        if (@available(iOS 13.0, *)) [[MXMetricManager sharedManager] addSubscriber:self];
        dispatch_async(self.queue, ^{ [self migrateLegacyLogIfNeeded]; [self pruneOldSessions]; });
    }
    return self;
}

- (NSString *)pathForSessionID:(nullable NSString *)sessionID {
    if (![sessionID isKindOfClass:NSString.class] || !sessionID.length || sessionID.length > 80) return nil;
    NSString *lower = sessionID.lowercaseString;
    BOOL isUUID = [[NSUUID alloc] initWithUUIDString:lower] != nil;
    BOOL isLegacy = [lower hasPrefix:@"legacy-"];
    if (!isUUID && !isLegacy) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789-"];
    if ([lower rangeOfCharacterFromSet:allowed.invertedSet].location != NSNotFound) return nil;
    return [[self.sessionsDirectoryPath stringByAppendingPathComponent:lower] stringByAppendingPathExtension:@"jsonl"];
}

- (void)migrateLegacyLogIfNeeded {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSData *legacy = [NSData dataWithContentsOfFile:self.legacyLogPath options:0 error:NULL];
    if (!legacy.length) return;
    if (legacy.length > RuntimeDiagnosticsMaximumBytes) legacy = [legacy subdataWithRange:NSMakeRange(legacy.length - RuntimeDiagnosticsMaximumBytes, RuntimeDiagnosticsMaximumBytes)];
    NSString *text = [[NSString alloc] initWithData:legacy encoding:NSUTF8StringEncoding];
    if (!text.length) return;
    NSMutableDictionary<NSString *, NSMutableArray<NSString *> *> *groups = [NSMutableDictionary dictionary];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        NSData *lineData = [line dataUsingEncoding:NSUTF8StringEncoding];
        id object = [NSJSONSerialization JSONObjectWithData:lineData options:NSJSONReadingFragmentsAllowed error:NULL];
        NSString *sessionID = [object isKindOfClass:NSDictionary.class] ? object[@"session_id"] : nil;
        if (![sessionID isKindOfClass:NSString.class] || !sessionID.length || ![self pathForSessionID:sessionID]) sessionID = @"legacy-unknown";
        if (!groups[sessionID]) groups[sessionID] = [NSMutableArray array];
        [groups[sessionID] addObject:line];
    }
    if (!groups.count) return;
    [fm createDirectoryAtPath:self.sessionsDirectoryPath withIntermediateDirectories:YES attributes:nil error:NULL];
    for (NSString *sessionID in groups) {
        NSString *path = [self pathForSessionID:sessionID];
        NSData *existingData = [NSData dataWithContentsOfFile:path options:0 error:NULL];
        NSString *existingText = existingData.length ? [[NSString alloc] initWithData:existingData encoding:NSUTF8StringEncoding] : @"";
        NSMutableArray<NSString *> *merged = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set];
        for (NSString *line in [existingText componentsSeparatedByString:@"\n"]) if (line.length && ![seen containsObject:line]) { [seen addObject:line]; [merged addObject:line]; }
        for (NSString *line in groups[sessionID]) if (![seen containsObject:line]) { [seen addObject:line]; [merged addObject:line]; }
        NSString *combined = [[merged componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
        if (![combined writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:NULL]) return;
    }
    // Remove the old aggregate only after all per-session files were written.
    [fm removeItemAtPath:self.legacyLogPath error:NULL];
}

- (void)pruneOldSessions {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:self.sessionsDirectoryPath error:NULL];
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *name in files) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"jsonl"]) continue;
        NSString *path = [self.sessionsDirectoryPath stringByAppendingPathComponent:name];
        NSDictionary *attributes = [fm attributesOfItemAtPath:path error:NULL];
        unsigned long long size = [attributes fileSize];
        total += size;
        [items addObject:@{@"path":path, @"name":name, @"size":@(size), @"date":attributes[NSFileModificationDate] ?: NSDate.distantPast}];
    }
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [a[@"date"] compare:b[@"date"]]; }];
    // Reserve one maximum-sized file for the active app run. This keeps the
    // combined directory within its advertised 32 MiB cap as that file grows.
    unsigned long long retainedBytesBudget = RuntimeDiagnosticsMaximumTotalBytes - RuntimeDiagnosticsMaximumBytes;
    while (items.count > 1 && (items.count > RuntimeDiagnosticsMaximumSessions || total > retainedBytesBudget)) {
        NSDictionary *oldest = items.firstObject;
        if ([oldest[@"name"] isEqualToString:[self.logPath lastPathComponent]]) {
            [items removeObjectAtIndex:0];
            [items addObject:oldest];
            if (items.count == 1) break;
            continue;
        }
        if ([fm removeItemAtPath:oldest[@"path"] error:NULL]) total -= [oldest[@"size"] unsignedLongLongValue];
        [items removeObjectAtIndex:0];
    }
}

- (BOOL)isEnabled {
    @synchronized (self) { return _diagnosticModeEnabled; }
}

- (void)setEnabled:(BOOL)enabled {
    static NSLock *toggleLock = nil;
    static dispatch_once_t toggleOnce;
    dispatch_once(&toggleOnce, ^{ toggleLock = [NSLock new]; });
    [toggleLock lock];
    NSString *sessionID = nil;
    NSString *logPath = nil;
    BOOL changed = NO;
    @synchronized (self) {
        if (_diagnosticModeEnabled != enabled) {
            changed = YES;
            sessionID = self.sessionID;
            logPath = self.logPath;
            _diagnosticModeEnabled = enabled;
            [NSUserDefaults.standardUserDefaults setBool:enabled forKey:RuntimeDiagnosticsPreferenceKey];
        }
    }
    if (!changed) { [toggleLock unlock]; return; }
    if (logPath.length) {
        const char *fsPath = logPath.fileSystemRepresentation;
        if (fsPath) strlcpy(RuntimeDiagnosticsCrashLogPath, fsPath, sizeof(RuntimeDiagnosticsCrashLogPath));
    }
    atomic_store(&RuntimeDiagnosticsCrashEnabled, enabled);
    [toggleLock unlock];
    if (!enabled) {
        NSString *now = RuntimeDiagnosticsISO8601String(NSDate.date);
        NSDictionary *disabledRecord = @{
            @"time": now,
            @"session_id": sessionID ?: @"unknown",
            @"event_id": NSUUID.UUID.UUIDString.lowercaseString,
            @"category": @"diagnostics",
            @"event": @"diagnostics_disabled"
        };
        NSDictionary *marker = @{@"open":@NO, @"session_id":sessionID ?: @"unknown", @"last_checkpoint":@"diagnostics_disabled", @"last_checkpoint_at":now};
        dispatch_async(self.queue, ^{
            [self writeRecordOnQueue:disabledRecord synchronously:YES];
            [self writeSessionMarker:marker];
        });
        return;
    }
    NSString *version = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"unknown";
    NSString *build = [NSBundle.mainBundle objectForInfoDictionaryKey:@"CFBundleVersion"] ?: @"unknown";
    NSDictionary *fields = @{
        @"app_version":version, @"app_build":build, @"ios_version":UIDevice.currentDevice.systemVersion ?: @"unknown"
    };
    [self recordEvent:@"diagnostics_enabled" category:@"diagnostics" fields:fields];
    [self recordLifecycleCheckpoint:@"diagnostics_session_opened" fields:fields];
}

static id RuntimeDiagnosticsJSONSafeObject(id value, NSUInteger depth) {
    if (!value || value == NSNull.null || depth > 8) return nil;
    if ([value isKindOfClass:NSString.class]) return value;
    if ([value isKindOfClass:NSNumber.class]) return isfinite([(NSNumber *)value doubleValue]) ? value : @0;
    if ([value isKindOfClass:NSDate.class]) return RuntimeDiagnosticsISO8601String((NSDate *)value);
    if ([value isKindOfClass:NSData.class]) return [NSString stringWithFormat:@"<data:%lu>", (unsigned long)[(NSData *)value length]];
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *out = [NSMutableArray array];
        for (id item in (NSArray *)value) {
            id safe = RuntimeDiagnosticsJSONSafeObject(item, depth + 1);
            if (safe) [out addObject:safe];
        }
        return out;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (id key in (NSDictionary *)value) {
            if (![key isKindOfClass:NSString.class]) continue;
            id safe = RuntimeDiagnosticsJSONSafeObject(((NSDictionary *)value)[key], depth + 1);
            if (safe) out[key] = safe;
        }
        return out;
    }
    return [value description] ?: @"";
}

- (NSDictionary *)readSessionMarker {
    __block NSDictionary *result = nil;
    dispatch_block_t readBlock = ^{
        NSData *data = [NSData dataWithContentsOfFile:self.sessionMarkerPath options:0 error:NULL];
        id value = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        result = [value isKindOfClass:NSDictionary.class] ? value : nil;
    };
    if (dispatch_get_specific(RuntimeDiagnosticsQueueKey) == (__bridge void *)self) {
        readBlock();
    } else if (self.queue) {
        dispatch_sync(self.queue, readBlock);
    } else {
        readBlock();
    }
    return result;
}

- (BOOL)writeSessionMarker:(NSDictionary *)marker {
    if (![marker isKindOfClass:NSDictionary.class]) return NO;
    id safeMarker = [NSJSONSerialization isValidJSONObject:marker] ? marker : RuntimeDiagnosticsJSONSafeObject(marker, 0);
    if (![safeMarker isKindOfClass:NSDictionary.class] || ![NSJSONSerialization isValidJSONObject:safeMarker]) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:safeMarker options:0 error:NULL];
    if (!data.length) return NO;
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm createDirectoryAtPath:self.sessionMarkerPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    return [data writeToFile:self.sessionMarkerPath options:NSDataWritingAtomic error:NULL];
}

- (void)beginAppSessionWithFields:(NSDictionary<NSString *,id> *)fields {
    if (!self.enabled) return;
    NSDictionary *copiedFields = [fields isKindOfClass:NSDictionary.class] ? [fields copy] : @{};
    dispatch_async(self.queue, ^{
        if (!self.enabled) return;
        NSDictionary *previous = [self readSessionMarker];
        NSString *termState = !previous ? @"unknown" : ([previous[@"open"] boolValue] ? @"unclosed" : @"closed");
        NSString *unclosedID = [previous[@"open"] boolValue] && [previous[@"session_id"] isKindOfClass:NSString.class] ? previous[@"session_id"] : @"";
        dispatch_async(dispatch_get_main_queue(), ^{
            self.previousSessionTerminationState = termState;
            if (unclosedID.length) self.previousUnclosedSessionID = unclosedID;
        });
        if ([previous[@"open"] boolValue]) {
            NSMutableDictionary *recovery = [NSMutableDictionary dictionary];
            for (NSString *key in @[@"session_id", @"started_at", @"last_checkpoint", @"last_checkpoint_at", @"last_checkpoint_context", @"app_version", @"app_build", @"ios_version", @"application_state", @"system_uptime_seconds", @"process_phys_footprint_bytes", @"process_phys_footprint_sample_checkpoint", @"active_playback_attempt_id", @"active_playback_service_id", @"active_playback_source_host", @"active_playback_outcome", @"last_playback_attempt_id", @"last_playback_outcome", @"last_playback_source_host", @"last_playback_failure_kind", @"last_playback_http_status", @"last_playback_line_index", @"last_playback_episode_index"])
                if (previous[key]) recovery[key] = previous[key];
            // Older builds mislabeled NSProcessInfo.systemUptime as process uptime.
            if (!recovery[@"system_uptime_seconds"] && previous[@"process_uptime_seconds"])
                recovery[@"system_uptime_seconds"] = previous[@"process_uptime_seconds"];
            recovery[@"termination_reason"] = @"unknown";
            recovery[@"interpretation"] = @"上次会话未记录到正常结束；可能是崩溃、系统回收、强制关闭或设备重启，不能仅据此判定原因";
            [self recordEventSynchronously:@"previous_session_unclosed" category:@"lifecycle" fields:recovery];
        }
        NSString *now = RuntimeDiagnosticsISO8601String(NSDate.date);
        NSMutableDictionary *marker = [NSMutableDictionary dictionaryWithDictionary:copiedFields];
        marker[@"open"] = @YES;
        marker[@"session_id"] = self.sessionID ?: @"unknown";
        marker[@"started_at"] = now;
        marker[@"last_checkpoint"] = @"process_launch";
        marker[@"last_checkpoint_at"] = now;
        BOOL markerSaved = [self writeSessionMarker:marker];
        NSMutableDictionary *startupFields = [NSMutableDictionary dictionaryWithDictionary:copiedFields];
        startupFields[@"session_marker_saved"] = @(markerSaved);
        [self recordEventSynchronously:@"app_started" category:@"lifecycle" fields:startupFields];
    });
}

- (void)didReceiveMetricPayloads:(NSArray<MXMetricPayload *> *)payloads {
    if (!self.enabled) return;
    for (MXMetricPayload *payload in payloads ?: @[]) {
        MXAppLaunchMetric *launchMetric = payload.applicationLaunchMetrics;
        MXHistogram<NSUnitDuration *> *firstDraw = launchMetric.histogrammedTimeToFirstDraw;
        if (firstDraw.totalBucketCount > 0) {
            // Aggregate histogram over the reporting interval; the mean uses bucket midpoints.
            NSUInteger samples = 0;
            double weightedSeconds = 0;
            for (MXHistogramBucket<NSUnitDuration *> *bucket in firstDraw.bucketEnumerator) {
                double start = [bucket.bucketStart measurementByConvertingToUnit:NSUnitDuration.seconds].doubleValue;
                double end = [bucket.bucketEnd measurementByConvertingToUnit:NSUnitDuration.seconds].doubleValue;
                samples += (NSUInteger)bucket.bucketCount;
                weightedSeconds += (start + end) / 2.0 * (double)bucket.bucketCount;
            }
            NSMutableDictionary *launchFields = [@{
                @"report_is_aggregate":@YES,
                @"time_to_first_draw_samples":@(samples),
                @"time_to_first_draw_bucket_count":@(firstDraw.totalBucketCount),
                @"time_to_first_draw_mean_ms":@(samples ? (NSInteger)(weightedSeconds / (double)samples * 1000.0) : 0)
            } mutableCopy];
            if (payload.timeStampBegin) launchFields[@"metric_period_start"] = RuntimeDiagnosticsISO8601String(payload.timeStampBegin);
            if (payload.timeStampEnd) launchFields[@"metric_period_end"] = RuntimeDiagnosticsISO8601String(payload.timeStampEnd);
            [self recordEvent:@"perf_metrickit_launch_metrics" category:@"performance" fields:launchFields];
        }
        if (@available(iOS 14.0, *)) {
            MXAppExitMetric *exitMetric = payload.applicationExitMetrics;
            if (exitMetric) {
                NSMutableDictionary<NSString *, id> *fields = [NSMutableDictionary dictionaryWithDictionary:@{
                    @"report_is_aggregate":@YES,
                    @"includes_multiple_application_versions":@(payload.includesMultipleApplicationVersions)
                }];
                if (payload.timeStampBegin)
                    fields[@"metric_period_start"] = RuntimeDiagnosticsISO8601String(payload.timeStampBegin);
                if (payload.timeStampEnd)
                    fields[@"metric_period_end"] = RuntimeDiagnosticsISO8601String(payload.timeStampEnd);

                MXForegroundExitData *foreground = exitMetric.foregroundExitData;
                if (foreground) {
                    fields[@"foreground_normal_exit_count"] = @(foreground.cumulativeNormalAppExitCount);
                    fields[@"foreground_abnormal_exit_count"] = @(foreground.cumulativeAbnormalExitCount);
                    fields[@"foreground_watchdog_exit_count"] = @(foreground.cumulativeAppWatchdogExitCount);
                    fields[@"foreground_memory_limit_exit_count"] = @(foreground.cumulativeMemoryResourceLimitExitCount);
                    fields[@"foreground_bad_access_exit_count"] = @(foreground.cumulativeBadAccessExitCount);
                    fields[@"foreground_illegal_instruction_exit_count"] = @(foreground.cumulativeIllegalInstructionExitCount);
                }

                MXBackgroundExitData *background = exitMetric.backgroundExitData;
                if (background) {
                    fields[@"background_normal_exit_count"] = @(background.cumulativeNormalAppExitCount);
                    fields[@"background_abnormal_exit_count"] = @(background.cumulativeAbnormalExitCount);
                    fields[@"background_watchdog_exit_count"] = @(background.cumulativeAppWatchdogExitCount);
                    fields[@"background_memory_limit_exit_count"] = @(background.cumulativeMemoryResourceLimitExitCount);
                    fields[@"background_memory_pressure_exit_count"] = @(background.cumulativeMemoryPressureExitCount);
                    fields[@"background_cpu_limit_exit_count"] = @(background.cumulativeCPUResourceLimitExitCount);
                    fields[@"background_bad_access_exit_count"] = @(background.cumulativeBadAccessExitCount);
                    fields[@"background_illegal_instruction_exit_count"] = @(background.cumulativeIllegalInstructionExitCount);
                    fields[@"background_task_timeout_exit_count"] = @(background.cumulativeBackgroundTaskAssertionTimeoutExitCount);
                    fields[@"background_locked_file_exit_count"] = @(background.cumulativeSuspendedWithLockedFileExitCount);
                }

                // MetricKit reports counts aggregated over a reporting interval, not
                // the exact exit time or session. Keep that distinction explicit.
                [self recordEventSynchronously:@"metrickit_app_exit_metrics_received" category:@"crash" fields:fields];
            }
        }
    }
}

- (void)didReceiveDiagnosticPayloads:(NSArray<MXDiagnosticPayload *> *)payloads API_AVAILABLE(ios(14.0)) {
    if (!self.enabled) return;
    for (MXDiagnosticPayload *payload in payloads ?: @[]) {
        for (MXCrashDiagnostic *crash in payload.crashDiagnostics ?: @[]) {
            NSMutableDictionary *fields = [@{
                @"related_session_id":self.previousUnclosedSessionID.length ? self.previousUnclosedSessionID : @"unknown",
                @"exception_type":crash.exceptionType.stringValue ?: @"unknown",
                @"exception_code":crash.exceptionCode.stringValue ?: @"unknown",
                @"signal":crash.signal ?: @"",
                @"termination_reason":crash.terminationReason ?: @"",
                @"call_stack_available":@(crash.callStackTree != nil)
            } mutableCopy];
            if (crash.callStackTree) {
                NSData *stackJSON = [crash.callStackTree JSONRepresentation];
                fields[@"call_stack_tree_json_bytes"] = @(stackJSON.length);
                id stackObject = stackJSON.length ? [NSJSONSerialization JSONObjectWithData:stackJSON options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
                NSMutableArray<NSString *> *frames = [NSMutableArray array];
                RuntimeDiagnosticsCollectCallStackFrames(stackObject, frames, 0);
                fields[@"call_stack_frame_summary_count"] = @(frames.count);
                fields[@"call_stack_summary_parsed"] = @(stackObject != nil);
                if (frames.count) fields[@"call_stack_frame_summaries"] = frames;
            }
            if (@available(iOS 17.0, *)) {
                MXCrashDiagnosticObjectiveCExceptionReason *reason = crash.exceptionReason;
                if (reason.composedMessage.length) fields[@"exception_reason"] = reason.composedMessage;
                if (reason.exceptionType.length) fields[@"exception_reason_type"] = reason.exceptionType;
                if (reason.exceptionName.length) fields[@"exception_reason_name"] = reason.exceptionName;
            }
            [self recordEventSynchronously:@"metrickit_crash_diagnostic_received" category:@"crash" fields:fields];
        }
        for (MXHangDiagnostic *hang in payload.hangDiagnostics ?: @[]) {
            NSMeasurement<NSUnitDuration *> *duration = hang.hangDuration;
            double hangSeconds = duration ? [duration measurementByConvertingToUnit:NSUnitDuration.seconds].doubleValue : 0;
            NSMutableDictionary *fields = [@{
                @"related_session_id":self.previousUnclosedSessionID.length ? self.previousUnclosedSessionID : @"unknown",
                @"hang_duration_ms":@((NSInteger)(hangSeconds * 1000.0)),
                @"app_build":hang.metaData.applicationBuildVersion ?: @"unknown",
                @"call_stack_available":@(hang.callStackTree != nil)
            } mutableCopy];
            if (hang.callStackTree) {
                NSData *stackJSON = [hang.callStackTree JSONRepresentation];
                fields[@"call_stack_tree_json_bytes"] = @(stackJSON.length);
                id stackObject = stackJSON.length ? [NSJSONSerialization JSONObjectWithData:stackJSON options:NSJSONReadingFragmentsAllowed error:NULL] : nil;
                NSMutableArray<NSString *> *frames = [NSMutableArray array];
                RuntimeDiagnosticsCollectCallStackFrames(stackObject, frames, 0);
                fields[@"call_stack_frame_summary_count"] = @(frames.count);
                fields[@"call_stack_summary_parsed"] = @(stackObject != nil);
                if (frames.count) fields[@"call_stack_frame_summaries"] = frames;
            }
            [self recordEvent:@"metrickit_hang_diagnostic_received" category:@"hang" fields:fields];
        }
        NSMutableDictionary *summary = [@{
            @"crash_count":@(payload.crashDiagnostics.count),
            @"hang_count":@(payload.hangDiagnostics.count),
            @"cpu_exception_count":@(payload.cpuExceptionDiagnostics.count),
            @"disk_write_exception_count":@(payload.diskWriteExceptionDiagnostics.count)
        } mutableCopy];
        if (payload.timeStampBegin) summary[@"diagnostic_period_start"] = RuntimeDiagnosticsISO8601String(payload.timeStampBegin);
        if (payload.timeStampEnd) summary[@"diagnostic_period_end"] = RuntimeDiagnosticsISO8601String(payload.timeStampEnd);
        [self recordEvent:@"metrickit_diagnostic_payload_summary" category:@"diagnostics" fields:summary];
    }
}

- (void)recordLifecycleCheckpoint:(NSString *)checkpoint fields:(NSDictionary<NSString *,id> *)fields {
    if (!checkpoint.length || !self.enabled) return;
    NSMutableDictionary *checkpointFields = [fields mutableCopy] ?: [NSMutableDictionary dictionary];
    task_vm_info_data_t memoryInfo = {0};
    mach_msg_type_number_t memoryInfoCount = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&memoryInfo, &memoryInfoCount) == KERN_SUCCESS) {
        checkpointFields[@"process_phys_footprint_bytes"] = @(memoryInfo.phys_footprint);
        checkpointFields[@"process_phys_footprint_sample_checkpoint"] = checkpoint;
    }
    NSString *checkpointCopy = [checkpoint copy];
    NSString *timestamp = RuntimeDiagnosticsISO8601String(NSDate.date);
    dispatch_async(self.queue, ^{
        if (!self.enabled) return;
        NSDictionary *previous = [self readSessionMarker];
        NSMutableDictionary *marker = [NSMutableDictionary dictionaryWithDictionary:previous ?: @{}];
        marker[@"open"] = @YES;
        marker[@"session_id"] = self.sessionID ?: @"unknown";
        marker[@"last_checkpoint"] = checkpointCopy;
        marker[@"last_checkpoint_at"] = timestamp;
        NSSet<NSString *> *contextKeys = [NSSet setWithArray:@[@"service_id", @"source_generation", @"render_serial", @"item_count", @"category_count", @"home_mode", @"module_view_count", @"item_index", @"episode_index", @"page", @"provider_count", @"request_id"]];
        NSMutableDictionary *checkpointContext = [NSMutableDictionary dictionary];
        for (NSString *key in contextKeys) {
            id value = checkpointFields[key];
            if ([value isKindOfClass:NSNumber.class] || ([key isEqualToString:@"service_id"] && [value isKindOfClass:NSString.class] && [(NSString *)value length] <= 80)) checkpointContext[key] = value;
        }
        if (checkpointContext.count) marker[@"last_checkpoint_context"] = checkpointContext;
        else [marker removeObjectForKey:@"last_checkpoint_context"];
        if (checkpointFields.count) {
            for (NSString *key in @[@"app_version", @"app_build", @"ios_version", @"application_state", @"system_uptime_seconds", @"process_phys_footprint_bytes", @"process_phys_footprint_sample_checkpoint", @"active_playback_attempt_id", @"active_playback_service_id", @"active_playback_source_host", @"active_playback_outcome", @"last_playback_attempt_id", @"last_playback_outcome", @"last_playback_source_host", @"last_playback_failure_kind", @"last_playback_http_status", @"last_playback_line_index", @"last_playback_episode_index"])
                if (checkpointFields[key]) marker[key] = checkpointFields[key];
        }
        if (!checkpointFields[@"process_phys_footprint_bytes"]) {
            [marker removeObjectForKey:@"process_phys_footprint_bytes"];
            [marker removeObjectForKey:@"process_phys_footprint_sample_checkpoint"];
        }
        BOOL markerSaved = [self writeSessionMarker:marker];
        NSMutableDictionary *eventFields = [checkpointFields mutableCopy];
        eventFields[@"session_marker_saved"] = @(markerSaved);
        [self recordEvent:checkpointCopy category:@"lifecycle" fields:eventFields];
    });
}

- (void)endAppSession {
    if (!self.enabled) return;
    dispatch_block_t closeBlock = ^{
        if (!self.enabled) return;
        NSString *now = RuntimeDiagnosticsISO8601String(NSDate.date);
        [self recordEventSynchronously:@"app_will_terminate" category:@"lifecycle" fields:nil];
        NSDictionary *previous = [self readSessionMarker];
        NSMutableDictionary *marker = [NSMutableDictionary dictionaryWithDictionary:previous ?: @{}];
        marker[@"open"] = @NO;
        marker[@"last_checkpoint"] = @"app_will_terminate";
        marker[@"last_checkpoint_at"] = now;
        BOOL closed = [self writeSessionMarker:marker];
        [self recordEventSynchronously:@"app_session_closed" category:@"lifecycle" fields:@{
            @"session_marker_closed":@(closed),
            @"last_checkpoint":@"app_will_terminate"
        }];
    };
    if (dispatch_get_specific(RuntimeDiagnosticsQueueKey) == (__bridge void *)self) {
        closeBlock();
    } else {
        dispatch_sync(self.queue, closeBlock);
    }
}

- (void)recordEvent:(NSString *)event category:(NSString *)category fields:(NSDictionary<NSString *,id> *)fields {
    [self recordEvent:event category:category fields:fields synchronously:NO];
}

- (void)recordEventSynchronously:(NSString *)event category:(NSString *)category fields:(NSDictionary<NSString *,id> *)fields {
    [self recordEvent:event category:category fields:fields synchronously:YES];
}

- (void)writeLineDataOnQueue:(NSData *)line synchronously:(BOOL)synchronously {
    if (!line.length || line.length > 8192) return;
    @autoreleasepool {
        NSFileManager *fm = NSFileManager.defaultManager;
        [fm createDirectoryAtPath:self.logPath.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
        BOOL newSessionFile = ![fm fileExistsAtPath:self.logPath];
        if (newSessionFile) [fm createFileAtPath:self.logPath contents:nil attributes:nil];
        unsigned long long size = [[fm attributesOfItemAtPath:self.logPath error:NULL] fileSize];
        if (size + line.length > RuntimeDiagnosticsMaximumBytes) [self trimLogToTail];
        NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:self.logPath];
        // NSError 版文件句柄 API（iOS 13.4+）在磁盘满 / 句柄失效时返回 NO 而非抛异常。
        BOOL written = YES;
        if (file) written = [file seekToEndReturningOffset:NULL error:NULL] && [file writeData:line error:NULL];
        if (written && synchronously) [file synchronizeAndReturnError:NULL];
        [file closeAndReturnError:NULL];
        if (written && newSessionFile) [self pruneOldSessions];
    }
}

- (void)writeRecordOnQueue:(NSDictionary *)record synchronously:(BOOL)synchronously {
    if (![record isKindOfClass:NSDictionary.class]) return;
    id safeRecord = [NSJSONSerialization isValidJSONObject:record] ? record : RuntimeDiagnosticsJSONSafeObject(record, 0);
    if (![safeRecord isKindOfClass:NSDictionary.class] || ![NSJSONSerialization isValidJSONObject:safeRecord]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:safeRecord options:0 error:NULL];
    if (!json.length) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    [self writeLineDataOnQueue:line synchronously:synchronously];
}

- (void)recordEvent:(NSString *)event category:(NSString *)category fields:(NSDictionary<NSString *,id> *)fields synchronously:(BOOL)synchronously {
    if (!event.length || !category.length) return;
    @synchronized (self) { if (!self.enabled) return; }
    NSMutableDictionary *record = [NSMutableDictionary dictionary];
    record[@"time"] = RuntimeDiagnosticsISO8601String(NSDate.date);
    record[@"session_id"] = self.sessionID ?: @"unknown";
    record[@"event_id"] = NSUUID.UUID.UUIDString.lowercaseString;
    record[@"category"] = [self safeText:category];
    record[@"event"] = [self safeText:event];
    if ([fields isKindOfClass:NSDictionary.class] && fields.count) {
        record[@"fields"] = [self safeValue:fields key:@"fields" depth:0] ?: @{};
    }
    id safeRecord = [NSJSONSerialization isValidJSONObject:record] ? record : RuntimeDiagnosticsJSONSafeObject(record, 0);
    if (![safeRecord isKindOfClass:NSDictionary.class] || ![NSJSONSerialization isValidJSONObject:safeRecord]) return;
    NSData *json = [NSJSONSerialization dataWithJSONObject:safeRecord options:0 error:NULL];
    if (!json.length) return;
    NSMutableData *line = [json mutableCopy];
    [line appendBytes:"\n" length:1];
    if (line.length > 8192) return;
    dispatch_block_t write = ^{ [self writeLineDataOnQueue:line synchronously:synchronously]; };
    if (!synchronously) dispatch_async(self.queue, write);
    else if (dispatch_get_specific(RuntimeDiagnosticsQueueKey) == (__bridge void *)self) write();
    else dispatch_sync(self.queue, write);
}

- (void)trimLogToTail {
    NSFileHandle *reader = [NSFileHandle fileHandleForReadingAtPath:self.logPath];
    if (!reader) return;
    unsigned long long size = [[NSFileManager.defaultManager attributesOfItemAtPath:self.logPath error:NULL] fileSize];
    unsigned long long offset = size > RuntimeDiagnosticsRetainedBytes ? size - RuntimeDiagnosticsRetainedBytes : 0;
    [reader seekToOffset:offset error:NULL];
    NSData *tail = [reader readDataToEndOfFileAndReturnError:NULL] ?: [NSData data];
    [reader closeAndReturnError:NULL];
    NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    NSRange boundary = [tail rangeOfData:newline options:0 range:NSMakeRange(0, tail.length)];
    NSData *retained = boundary.location == NSNotFound ? tail : [tail subdataWithRange:NSMakeRange(NSMaxRange(boundary), tail.length - NSMaxRange(boundary))];
    [retained writeToFile:self.logPath atomically:YES];
}

- (NSArray<NSDictionary *> *)readEventsAtPath:(NSString *)path {
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:NULL];
    NSString *text = data.length ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
    if (!text.length) return @[];
    NSMutableArray *events = [NSMutableArray array];
    for (NSString *line in [text componentsSeparatedByString:@"\n"]) {
        if (!line.length) continue;
        id item = [NSJSONSerialization JSONObjectWithData:[line dataUsingEncoding:NSUTF8StringEncoding] options:NSJSONReadingFragmentsAllowed error:NULL];
        if ([item isKindOfClass:NSDictionary.class]) [events addObject:item];
    }
    return events;
}

- (NSDictionary *)summaryForSessionID:(NSString *)sessionID path:(NSString *)path marker:(NSDictionary *)marker {
    NSFileHandle *reader = [NSFileHandle fileHandleForReadingAtPath:path];
    if (!reader) return nil;
    __block NSUInteger eventCount = 0, errorCount = 0, slowCount = 0;
    __block unsigned long long peakFootprintBytes = 0;
    __block NSString *firstTime = nil, *lastTime = nil, *lastEvent = nil, *version = nil, *build = nil;
    __block BOOL cleanlyEnded = NO;
    void (^consumeLine)(NSData *) = ^(NSData *lineData) {
        if (!lineData.length || lineData.length > 8192) return;
        id event = [NSJSONSerialization JSONObjectWithData:lineData options:NSJSONReadingFragmentsAllowed error:NULL];
        if (![event isKindOfClass:NSDictionary.class]) return;
        eventCount++;
        NSString *time = [event[@"time"] isKindOfClass:NSString.class] ? event[@"time"] : nil;
        if (!firstTime) firstTime = time;
        if (time) lastTime = time;
        if ([event[@"event"] isKindOfClass:NSString.class]) lastEvent = event[@"event"];
        NSDictionary *fields = [event[@"fields"] isKindOfClass:NSDictionary.class] ? event[@"fields"] : nil;
        if ([fields[@"app_version"] isKindOfClass:NSString.class]) version = fields[@"app_version"];
        if ([fields[@"app_build"] isKindOfClass:NSString.class]) build = fields[@"app_build"];
        if ([fields[@"process_phys_footprint_bytes"] isKindOfClass:NSNumber.class]) {
            unsigned long long fp = [fields[@"process_phys_footprint_bytes"] unsignedLongLongValue];
            if (fp > peakFootprintBytes) peakFootprintBytes = fp;
        }
        if ([fields[@"elapsed_ms"] isKindOfClass:NSNumber.class] && [fields[@"elapsed_ms"] integerValue] >= 3000) slowCount++;
        NSString *evLower = [lastEvent lowercaseString] ?: @"";
        if ([evLower containsString:@"fail"] || [evLower containsString:@"error"] || [evLower containsString:@"timeout"] || [evLower containsString:@"reject"] || [evLower containsString:@"exception"]) errorCount++;
        if ([event[@"event"] isEqualToString:@"app_session_closed"] || [event[@"event"] isEqualToString:@"diagnostics_disabled"]) cleanlyEnded = YES;
    };
    NSMutableData *pending = [NSMutableData data];
    NSData *newline = [@"\n" dataUsingEncoding:NSUTF8StringEncoding];
    @try {
        while (YES) {
            NSData *chunk = [reader readDataOfLength:64 * 1024];
            if (!chunk.length) break;
            [pending appendData:chunk];
            NSRange boundary;
            while ((boundary = [pending rangeOfData:newline options:0 range:NSMakeRange(0, pending.length)]).location != NSNotFound) {
                NSData *line = [pending subdataWithRange:NSMakeRange(0, boundary.location)];
                consumeLine(line);
                NSUInteger consumed = NSMaxRange(boundary);
                [pending replaceBytesInRange:NSMakeRange(0, consumed) withBytes:NULL length:0];
            }
            // Malformed/oversized legacy records are skipped without allowing a
            // newline-free corrupt file to grow the temporary buffer without bound.
            if (pending.length > 8192) [pending setLength:0];
        }
        consumeLine(pending);
    } @catch (NSException *exception) {
        NSLog(@"[CCTVHost] diagnostics session scan raised %@", exception.name);
        [reader closeAndReturnError:NULL];
        return nil;
    }
    [reader closeFile];
    if (!eventCount) return nil;
    NSDictionary *attributes = [NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];
    return @{@"session_id":sessionID, @"event_count":@(eventCount), @"error_count":@(errorCount), @"slow_count":@(slowCount), @"peak_footprint_bytes":@(peakFootprintBytes), @"bytes":@([attributes fileSize]), @"started_at":firstTime ?: @"", @"ended_at":lastTime ?: firstTime ?: @"", @"last_event":lastEvent ?: @"", @"is_current":@([sessionID isEqualToString:self.sessionID]), @"is_open":@([marker[@"open"] boolValue] && [marker[@"session_id"] isEqualToString:sessionID]), @"cleanly_ended":@(cleanlyEnded), @"app_version":version ?: @"", @"app_build":build ?: @""};
}

- (void)loadSessionsWithCompletion:(void (^)(NSArray<NSDictionary *> *, NSError *))completion {
    if (!completion) return;
    dispatch_async(self.queue, ^{
        [self migrateLegacyLogIfNeeded];
        NSFileManager *fm = NSFileManager.defaultManager;
        NSArray<NSString *> *files = [fm contentsOfDirectoryAtPath:self.sessionsDirectoryPath error:NULL] ?: @[];
        NSMutableArray<NSDictionary *> *sessions = [NSMutableArray array];
        NSDictionary *marker = [self readSessionMarker];
        for (NSString *name in files) {
            if (![name.pathExtension.lowercaseString isEqualToString:@"jsonl"]) continue;
            NSString *sessionID = [name stringByDeletingPathExtension].lowercaseString;
            NSString *path = [self pathForSessionID:sessionID];
            if (!path) continue;
            NSDictionary *summary = [self summaryForSessionID:sessionID path:path marker:marker];
            if (summary) [sessions addObject:summary];
        }
        [sessions sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"started_at"] compare:a[@"started_at"]]; }];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(sessions, nil); });
    });
}

- (void)loadEventsForSessionID:(NSString *)sessionID completion:(void (^)(NSArray<NSDictionary *> *, NSError *))completion {
    if (!completion) return;
    dispatch_async(self.queue, ^{
        NSString *path = [self pathForSessionID:sessionID];
        NSError *error = nil;
        NSArray *events = path ? [self readEventsAtPath:path] : @[];
        if (!path || !events.count) error = [NSError errorWithDomain:@"CCTVHostDiagnostics" code:2 userInfo:@{NSLocalizedDescriptionKey:@"这次运行没有可读取的诊断记录，记录可能已清理或过期。"}];
        dispatch_async(dispatch_get_main_queue(), ^{ completion(events, error); });
    });
}

- (void)prepareExportForSessionID:(NSString *)sessionID completion:(void (^)(NSURL *, NSError *))completion {
    if (!completion) return;
    dispatch_async(self.queue, ^{
        NSString *sourcePath = [self pathForSessionID:sessionID];
        NSData *data = sourcePath ? [NSData dataWithContentsOfFile:sourcePath options:0 error:NULL] : nil;
        NSError *error = nil;
        NSURL *url = nil;
        if (!data.length) error = [NSError errorWithDomain:@"CCTVHostDiagnostics" code:1 userInfo:@{NSLocalizedDescriptionKey:@"这次运行暂无诊断记录。请先开启运行诊断并复现问题。"}];
        else {
            NSString *timestamp = [RuntimeDiagnosticsISO8601String(NSDate.date) stringByReplacingOccurrencesOfString:@":" withString:@"-"];
            NSString *shortID = sessionID.length > 8 ? [sessionID substringToIndex:8] : sessionID;
            NSString *name = [NSString stringWithFormat:@"CCTVHost-运行诊断-%@-%@.jsonl", timestamp, shortID];
            NSString *path = [NSTemporaryDirectory() stringByAppendingPathComponent:name];
            if ([data writeToFile:path options:NSDataWritingAtomic error:&error]) url = [NSURL fileURLWithPath:path];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(url, error); });
    });
}

- (void)deleteSessionID:(NSString *)sessionID completion:(void (^)(NSError *))completion {
    dispatch_async(self.queue, ^{
        NSString *path = [self pathForSessionID:sessionID];
        NSError *error = nil;
        if (!path) error = [NSError errorWithDomain:@"CCTVHostDiagnostics" code:3 userInfo:@{NSLocalizedDescriptionKey:@"无效的运行记录编号。"}];
        else if ([NSFileManager.defaultManager fileExistsAtPath:path] && ![NSFileManager.defaultManager removeItemAtPath:path error:&error]) { }
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
    });
}

- (void)clearAllSessionsWithCompletion:(void (^)(NSError *))completion {
    dispatch_async(self.queue, ^{
        NSError *error = nil;
        NSFileManager *fm = NSFileManager.defaultManager;
        if ([fm fileExistsAtPath:self.sessionsDirectoryPath] && ![fm removeItemAtPath:self.sessionsDirectoryPath error:&error]) { }
        if (!error && [fm fileExistsAtPath:self.legacyLogPath]) [fm removeItemAtPath:self.legacyLogPath error:&error];
        if (!error && self.enabled) {
            [fm createDirectoryAtPath:self.sessionsDirectoryPath withIntermediateDirectories:YES attributes:nil error:&error];
        }
        if (!error) {
            if (self.enabled) {
                NSDictionary *previous = [self readSessionMarker] ?: @{};
                NSMutableDictionary *marker = [NSMutableDictionary dictionary];
                for (NSString *key in @[@"started_at", @"app_version", @"app_build", @"ios_version", @"application_state", @"system_uptime_seconds"]) if (previous[key]) marker[key] = previous[key];
                if (!marker[@"system_uptime_seconds"] && previous[@"process_uptime_seconds"])
                    marker[@"system_uptime_seconds"] = previous[@"process_uptime_seconds"];
                marker[@"open"] = @YES; marker[@"session_id"] = self.sessionID ?: @"unknown"; marker[@"last_checkpoint"] = @"diagnostics_cleared"; marker[@"last_checkpoint_at"] = RuntimeDiagnosticsISO8601String(NSDate.date);
                [self writeSessionMarker:marker];
            }
            else [fm removeItemAtPath:self.sessionMarkerPath error:NULL];
        }
        dispatch_async(dispatch_get_main_queue(), ^{ if (completion) completion(error); });
    });
}

- (id)safeValue:(id)value key:(NSString *)key depth:(NSUInteger)depth {
    if (!value || value == NSNull.null) return NSNull.null;
    if (depth > 3) return @"[truncated]";
    NSString *lower = key.lowercaseString;
    if (([lower isEqualToString:@"request_header_count"] || [lower isEqualToString:@"request_user_agent_present"] || [lower isEqualToString:@"request_referrer_present"] || [lower isEqualToString:@"request_origin_present"] || [lower isEqualToString:@"request_auth_material_present"]) && [value isKindOfClass:NSNumber.class]) return value;
    // This field is a boolean about URL presence, not a URL value. Keeping it
    // makes media-resolution failures diagnosable without exposing an address.
    if ([lower isEqualToString:@"result_has_media_url"] && [value isKindOfClass:NSNumber.class]) return value;
    for (NSString *sensitive in @[@"url", @"token", @"cookie", @"auth", @"secret", @"password", @"signature", @"credential", @"header", @"path", @"query", @"body", @"argument"])
        if ([lower containsString:sensitive]) return @"[redacted]";
    if ([value isKindOfClass:NSString.class]) return [self safeText:value];
    if ([value isKindOfClass:NSNumber.class]) return value;
    if ([value isKindOfClass:NSDate.class]) return RuntimeDiagnosticsISO8601String(value);
    if ([value isKindOfClass:NSArray.class]) {
        NSMutableArray *array = [NSMutableArray array];
        for (id item in [(NSArray *)value subarrayWithRange:NSMakeRange(0, MIN([(NSArray *)value count], 32))]) [array addObject:[self safeValue:item key:key depth:depth + 1] ?: NSNull.null];
        return array;
    }
    if ([value isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *dictionary = [NSMutableDictionary dictionary];
        NSUInteger count = 0;
        for (id rawKey in value) {
            if (![rawKey isKindOfClass:NSString.class] || count++ >= 32) continue;
            NSString *safeKey = [self safeText:rawKey];
            dictionary[safeKey] = [self safeValue:value[rawKey] key:rawKey depth:depth + 1] ?: NSNull.null;
        }
        return dictionary;
    }
    return [self safeText:[value description] ?: @""];
}

- (NSString *)safeText:(NSString *)text {
    if (![text isKindOfClass:NSString.class]) return @"";
    NSString *safe = [HostLogRedactor redactText:text];
    safe = [safe stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    safe = [safe stringByReplacingOccurrencesOfString:@"\n" withString:@" "];
    static NSRegularExpression *urlPattern = nil;
    static NSRegularExpression *pathPattern = nil;
    static dispatch_once_t regexOnce;
    dispatch_once(&regexOnce, ^{
        urlPattern = [NSRegularExpression regularExpressionWithPattern:@"(?i)(https?|file)://[^\\s\\\"'<>]+" options:0 error:NULL];
        pathPattern = [NSRegularExpression regularExpressionWithPattern:@"(?:/private/var/|/var/mobile/|/Users/)[^\\s,;]+" options:0 error:NULL];
    });
    if (urlPattern) safe = [urlPattern stringByReplacingMatchesInString:safe options:0 range:NSMakeRange(0, safe.length) withTemplate:@"[URL redacted]"];
    if (pathPattern) safe = [pathPattern stringByReplacingMatchesInString:safe options:0 range:NSMakeRange(0, safe.length) withTemplate:@"[path redacted]"];
    if (safe.length > 512) { NSUInteger end = 512; unichar last = [safe characterAtIndex:end - 1]; if (last >= 0xd800 && last <= 0xdbff) end--; safe = [[safe substringToIndex:end] stringByAppendingString:@"…"]; }
    return safe;
}

- (void)prepareExportWithCompletion:(void (^)(NSURL *, NSError *))completion {
    [self prepareExportForSessionID:self.sessionID completion:completion];
}

- (NSDictionary<NSString *, id> *)analyzeEvents:(NSArray<NSDictionary *> *)events {
    NSUInteger totalCount = 0, errorCount = 0, slowCount = 0;
    NSInteger maxElapsedMS = 0;
    NSString *slowestEvent = @"", *slowestServiceID = @"";
    unsigned long long peakFootprintBytes = 0;
    NSMutableOrderedSet<NSString *> *failedServices = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *backoffHosts = [NSMutableOrderedSet orderedSet];
    NSMutableOrderedSet<NSString *> *topIssues = [NSMutableOrderedSet orderedSet];
    NSMutableDictionary<NSString *, NSNumber *> *categoryCounts = [NSMutableDictionary dictionary];

    for (NSDictionary *event in events ?: @[]) {
        if (![event isKindOfClass:NSDictionary.class]) continue;
        totalCount++;
        NSString *name = [event[@"event"] isKindOfClass:NSString.class] ? event[@"event"] : @"";
        NSString *category = [event[@"category"] isKindOfClass:NSString.class] ? event[@"category"] : @"unknown";
        categoryCounts[category] = @([categoryCounts[category] unsignedIntegerValue] + 1);
        NSDictionary *fields = [event[@"fields"] isKindOfClass:NSDictionary.class] ? event[@"fields"] : @{};
        NSString *serviceID = [fields[@"service_id"] isKindOfClass:NSString.class] ? fields[@"service_id"] : @"";
        if ([fields[@"process_phys_footprint_bytes"] isKindOfClass:NSNumber.class]) {
            unsigned long long fp = [fields[@"process_phys_footprint_bytes"] unsignedLongLongValue];
            if (fp > peakFootprintBytes) peakFootprintBytes = fp;
        }
        if ([fields[@"elapsed_ms"] isKindOfClass:NSNumber.class]) {
            NSInteger elapsed = [fields[@"elapsed_ms"] integerValue];
            if (elapsed >= 3000) {
                slowCount++;
                if (elapsed > maxElapsedMS) {
                    maxElapsedMS = elapsed;
                    slowestEvent = name;
                    slowestServiceID = serviceID;
                }
            }
        }
        NSString *lower = name.lowercaseString;
        BOOL isError = [lower containsString:@"fail"] || [lower containsString:@"error"] || [lower containsString:@"timeout"] || [lower containsString:@"reject"] || [lower containsString:@"exception"];
        if (isError) {
            errorCount++;
            if (serviceID.length && ![serviceID isEqualToString:@"unknown"]) [failedServices addObject:serviceID];
        }
        if ([name isEqualToString:@"image_domain_backoff_started"] || [name isEqualToString:@"image_domain_backoff_entered"]) {
            NSString *host = [fields[@"image_host"] isKindOfClass:NSString.class] ? fields[@"image_host"] : ([fields[@"host"] isKindOfClass:NSString.class] ? fields[@"host"] : @"");
            if (host.length) [backoffHosts addObject:host];
        }
        if ([name isEqualToString:@"plugin_bridge_failed"] || [name isEqualToString:@"media_api_request_failed"] || [name isEqualToString:@"media_detail_failed"] || [name isEqualToString:@"media_home_failed"]) {
            NSString *msg = [fields[@"error_message"] isKindOfClass:NSString.class] ? fields[@"error_message"] : ([fields[@"plugin_error_message"] isKindOfClass:NSString.class] ? fields[@"plugin_error_message"] : @"");
            if (msg.length > 96) msg = [[msg substringToIndex:96] stringByAppendingString:@"…"];
            if (msg.length && topIssues.count < 6) {
                [topIssues addObject:serviceID.length ? [NSString stringWithFormat:@"[%@] %@：%@", serviceID, name, msg] : [NSString stringWithFormat:@"%@：%@", name, msg]];
            }
        }
    }
    if (maxElapsedMS >= 3000 && topIssues.count < 6) {
        [topIssues addObject:[NSString stringWithFormat:@"最慢耗时：%@%@ (%ld ms)", slowestEvent, slowestServiceID.length ? [NSString stringWithFormat:@" [%@]", slowestServiceID] : @"", (long)maxElapsedMS]];
    }
    if (backoffHosts.count && topIssues.count < 6) {
        [topIssues addObject:[NSString stringWithFormat:@"海报域名退避保护：%@", [[backoffHosts array] componentsJoinedByString:@", "]]];
    }
    return @{
        @"total_count": @(totalCount),
        @"error_count": @(errorCount),
        @"slow_count": @(slowCount),
        @"max_elapsed_ms": @(maxElapsedMS),
        @"slowest_event": slowestEvent ?: @"",
        @"slowest_service_id": slowestServiceID ?: @"",
        @"peak_footprint_bytes": @(peakFootprintBytes),
        @"failed_services": [failedServices array] ?: @[],
        @"domain_backoff_hosts": [backoffHosts array] ?: @[],
        @"top_issues": [topIssues array] ?: @[],
        @"category_counts": [categoryCounts copy] ?: @{}
    };
}

- (NSString *)formattedDiagnosticReportForSessionID:(NSString *)sessionID events:(NSArray<NSDictionary *> *)events {
    NSDictionary *analysis = [self analyzeEvents:events];
    unsigned long long peakBytes = [analysis[@"peak_footprint_bytes"] unsignedLongLongValue];
    NSString *peakText = peakBytes > 0 ? [NSString stringWithFormat:@"%.1f MB", (double)peakBytes / (1024.0 * 1024.0)] : @"未采样";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"# CCTVHost 运行诊断分析 (%@)", sessionID.length ? sessionID : (self.sessionID ?: @"当前会话")]];
    [lines addObject:[NSString stringWithFormat:@"- 事件总数：%@ 条 · 异常/失败：%@ 条 · 慢操作(>=3s)：%@ 条 · 峰值内存：%@", analysis[@"total_count"] ?: @0, analysis[@"error_count"] ?: @0, analysis[@"slow_count"] ?: @0, peakText]];
    NSArray *failedServices = [analysis[@"failed_services"] isKindOfClass:NSArray.class] ? analysis[@"failed_services"] : @[];
    if (failedServices.count) [lines addObject:[NSString stringWithFormat:@"- 涉及异常的服务 ID：%@", [failedServices componentsJoinedByString:@", "]]];
    NSArray *backoffHosts = [analysis[@"domain_backoff_hosts"] isKindOfClass:NSArray.class] ? analysis[@"domain_backoff_hosts"] : @[];
    if (backoffHosts.count) [lines addObject:[NSString stringWithFormat:@"- 触发退避的海报域名：%@", [backoffHosts componentsJoinedByString:@", "]]];
    NSArray *issues = [analysis[@"top_issues"] isKindOfClass:NSArray.class] ? analysis[@"top_issues"] : @[];
    if (issues.count) {
        [lines addObject:@"- 关键诊断摘要："];
        for (NSString *issue in issues) [lines addObject:[NSString stringWithFormat:@"  • %@", issue]];
    } else {
        [lines addObject:@"- 关键诊断摘要：本次运行未检测到明显错误或超时阻塞。"];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@end
