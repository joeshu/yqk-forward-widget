#import "HostBrokenPipeProtection.h"
#import "PyHost.h"
#import "JSPluginRuntime.h"
#import "NodePluginRuntime.h"
#import "HostRuntimeLifecycleCoordinator.h"
#import "RuntimeDiagnostics.h"
#import "PluginLogStore.h"
#import "ServiceStore.h"
#import "HostPublicDestination.h"
#import <arpa/inet.h>
#import <fcntl.h>
#import <netdb.h>
#import <netinet/in.h>
#import <pthread.h>
#import <stdlib.h>
#import <stdio.h>
#import <string.h>
#import <sys/socket.h>
#import <time.h>
#import <unistd.h>
#import <math.h>
#import <mach/mach.h>
#import <mach/task_info.h>
#import <QuartzCore/QuartzCore.h>

static NSString *gPyHostControlToken(void) {
    static NSString *token;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        token = [[NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""] lowercaseString];
    });
    return token;
}
NSString *PyHostControlToken(void) { return gPyHostControlToken(); }

#if __has_include(<Python.h>)
#define PY_SSIZE_T_CLEAN
#import <Python.h>
#import <CommonCrypto/CommonCryptor.h>
#define PYHOST_AVAILABLE 1
#else
#define PYHOST_AVAILABLE 0
#endif

#if PYHOST_AVAILABLE
// alivcffmpeg.framework exports this FFmpeg 4.2 API surface. Keep the formats
// opaque here so Python can probe media without shipping a CLI executable.
typedef struct AVFormatContext AVFormatContext;
typedef struct AVInputFormat AVInputFormat;
typedef struct AVDictionary AVDictionary;
typedef struct AVCodec AVCodec;
extern unsigned avcodec_version(void);
extern unsigned avformat_version(void);
extern unsigned avutil_version(void);
extern const AVCodec *avcodec_find_decoder_by_name(const char *name);
extern int avformat_network_init(void);
extern int av_dict_set(AVDictionary **dictionary, const char *key, const char *value, int flags);
extern void av_dict_free(AVDictionary **dictionary);
extern int avformat_open_input(AVFormatContext **context, const char *url,
                               const AVInputFormat *format, AVDictionary **options);
extern int avformat_find_stream_info(AVFormatContext *context, AVDictionary **options);
extern int av_find_best_stream(AVFormatContext *context, int mediaType,
                               int wantedStream, int relatedStream,
                               AVCodec **decoder, int flags);
extern void avformat_close_input(AVFormatContext **context);
extern int av_strerror(int errorCode, char *buffer, size_t bufferSize);
#endif

@interface PyHostTask : NSObject
@property(nonatomic, copy) NSString *identifier;
@property(nonatomic, copy) NSString *scriptPath;
@property(nonatomic, copy) NSString *dataDir;
@property(nonatomic, copy) NSString *pythonHome;
@property(nonatomic, copy) NSArray<NSString *> *arguments;
@property(nonatomic, copy) void (^logHandler)(NSString *);
@property(nonatomic) NSInteger port;
@property(nonatomic) pthread_t thread;
@property(nonatomic) BOOL initializesInterpreter;
@property(nonatomic) BOOL running;
@property(nonatomic) BOOL stopping;
@property(nonatomic) BOOL threadExited;
@property(nonatomic) BOOL sessionReady;
@property(nonatomic, strong) NSError *error;
@property(nonatomic, copy) NSString *diagnosticStage;
@end
@implementation PyHostTask @end

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_mutex_t gBreadcrumbLock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t gCondition = PTHREAD_COND_INITIALIZER;
static NSMutableDictionary<NSString *, PyHostTask *> *gTasks;
static NSMutableDictionary<NSString *, NSError *> *gTaskFailures;
static NSMutableDictionary<NSString *, void (^)(NSString *)> *gLogHandlers;
static void (^gFallbackLogHandler)(NSString *);
static BOOL gStartedOnce = NO;
static BOOL gInterpreterReady = NO;
static BOOL gInterpreterInitializing = NO;
static NSError *gInterpreterFailure;
static NSString *gProcessSessionID;
#if PYHOST_AVAILABLE
static PyObject *gServiceRuntime = NULL;
static PyObject *gWriteFunction = NULL;
static PyObject *gJSFunction = NULL;
static PyObject *gNodeFunction = NULL;
static BOOL gHostCryptoModuleRegistered = NO;
#endif

NSNotificationName const PyHostRuntimeStateDidChangeNotification = @"PyHostRuntimeStateDidChangeNotification";

static void ensureMaps(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gTasks = [NSMutableDictionary dictionary]; gTaskFailures = [NSMutableDictionary dictionary]; gLogHandlers = [NSMutableDictionary dictionary]; });
}

static NSString *pythonBreadcrumbPath(void) {
    NSString *support = NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject;
    return [[[[support stringByAppendingPathComponent:@"ysp"] stringByAppendingPathComponent:@"diagnostics"] stringByAppendingPathComponent:@"python-active-sessions"] stringByAppendingPathExtension:@"json"];
}

static NSString *pythonProcessSessionID(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gProcessSessionID = NSUUID.UUID.UUIDString.lowercaseString; });
    return gProcessSessionID;
}

static NSMutableDictionary<NSString *, NSDictionary *> *readPythonBreadcrumbsLocked(void) {
    NSData *data = [NSData dataWithContentsOfFile:pythonBreadcrumbPath() options:0 error:NULL];
    id root = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
    id rows = [root isKindOfClass:NSDictionary.class] ? root[@"sessions"] : nil;
    return [rows isKindOfClass:NSDictionary.class] ? [rows mutableCopy] : [NSMutableDictionary dictionary];
}

static void writePythonBreadcrumbsLocked(NSDictionary<NSString *, NSDictionary *> *rows) {
    NSString *path = pythonBreadcrumbPath();
    NSFileManager *manager = NSFileManager.defaultManager;
    [manager createDirectoryAtPath:path.stringByDeletingLastPathComponent withIntermediateDirectories:YES attributes:nil error:NULL];
    if (!rows.count) {
        [manager removeItemAtPath:path error:NULL];
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:@{@"version":@1, @"sessions":rows} options:0 error:NULL];
    if (!data.length || ![data writeToFile:path options:NSDataWritingAtomic error:NULL]) return;
    NSFileHandle *file = [NSFileHandle fileHandleForWritingAtPath:path];
    // iOS 13+ 的 NSError 版本不抛 ObjC 异常，失败时忽略即可（数据已原子写入）。
    [file synchronizeAndReturnError:NULL];
    [file closeAndReturnError:NULL];
}

static NSDictionary *pythonProcessMemoryFields(void) {
    task_vm_info_data_t info;
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t result = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    if (result != KERN_SUCCESS) return @{};
    return @{@"process_resident_bytes":@(info.resident_size), @"process_phys_footprint_bytes":@(info.phys_footprint)};
}

static NSString *pythonISO8601Timestamp(void) {
    static NSISO8601DateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ formatter = [NSISO8601DateFormatter new]; });
    @synchronized(formatter) { return [formatter stringFromDate:NSDate.date] ?: @""; }
}

static NSDictionary *pythonBreadcrumbRecord(PyHostTask *task, NSString *stage) {
    NSString *scriptName = task.scriptPath.lastPathComponent.length ? task.scriptPath.lastPathComponent : @"unknown.py";
    NSMutableDictionary *record = [@{@"process_session_id":pythonProcessSessionID(),
                                    @"process_id":@(NSProcessInfo.processInfo.processIdentifier),
                                    @"service_id":task.identifier ?: @"unknown",
                                    @"script_name":scriptName,
                                    @"stage":stage ?: @"unknown",
                                    @"port":@(task.port),
                                    @"updated_at":pythonISO8601Timestamp()} mutableCopy];
    [record addEntriesFromDictionary:pythonProcessMemoryFields()];
    return record;
}

static void recordPythonBreadcrumb(PyHostTask *task, NSString *stage) {
    if (!task.identifier.length) return;
    task.diagnosticStage = stage ?: @"unknown";
    if (!RuntimeDiagnostics.shared.enabled) return;
    NSDictionary *record = pythonBreadcrumbRecord(task, task.diagnosticStage);
    pthread_mutex_lock(&gBreadcrumbLock);
    NSMutableDictionary *rows = readPythonBreadcrumbsLocked();
    rows[task.identifier] = record;
    writePythonBreadcrumbsLocked(rows);
    pthread_mutex_unlock(&gBreadcrumbLock);
    [RuntimeDiagnostics.shared recordEventSynchronously:@"python_runtime_breadcrumb" category:@"plugin" fields:record];
}

static void clearPythonBreadcrumb(PyHostTask *task) {
    if (!task.identifier.length) return;
    pthread_mutex_lock(&gBreadcrumbLock);
    NSMutableDictionary *rows = readPythonBreadcrumbsLocked();
    NSDictionary *record = rows[task.identifier];
    if ([record[@"process_session_id"] isEqual:pythonProcessSessionID()]) [rows removeObjectForKey:task.identifier];
    writePythonBreadcrumbsLocked(rows);
    pthread_mutex_unlock(&gBreadcrumbLock);
}

static void recoverPythonBreadcrumbs(void) {
    NSMutableArray<NSDictionary *> *interrupted = [NSMutableArray array];
    pthread_mutex_lock(&gBreadcrumbLock);
    NSMutableDictionary *rows = readPythonBreadcrumbsLocked();
    NSString *sessionID = pythonProcessSessionID();
    for (NSString *identifier in rows.allKeys.copy) {
        NSDictionary *record = rows[identifier];
        if (![record[@"process_session_id"] isEqual:sessionID]) {
            if (![record[@"stage"] isEqual:@"terminal"]) [interrupted addObject:record];
            [rows removeObjectForKey:identifier];
        }
    }
    writePythonBreadcrumbsLocked(rows);
    pthread_mutex_unlock(&gBreadcrumbLock);
    NSString *previousAppState = RuntimeDiagnostics.shared.previousSessionTerminationState ?: @"unknown";
    for (NSDictionary *record in interrupted) {
        NSString *serviceID = [record[@"service_id"] isKindOfClass:NSString.class] ? record[@"service_id"] : @"";
        NSString *scriptName = [record[@"script_name"] isKindOfClass:NSString.class] ? record[@"script_name"] : @"Python 脚本";
        NSString *stage = [record[@"stage"] isKindOfClass:NSString.class] ? record[@"stage"] : @"未知阶段";
        NSString *recoveryClass = @"previous_python_session_active_with_unknown_app_exit";
        NSString *appExitDescription = @"上次应用结束状态未知";
        if ([previousAppState isEqualToString:@"closed"]) {
            recoveryClass = @"previous_python_session_active_after_clean_app_exit";
            appExitDescription = @"上次应用结束标记已关闭";
        } else if ([previousAppState isEqualToString:@"unclosed"]) {
            recoveryClass = @"previous_python_session_active_after_unclosed_app_session";
            appExitDescription = @"上次应用没有写入正常结束标记";
        }
        if (serviceID.length) [PluginLogStore.shared appendLine:[NSString stringWithFormat:@"%@；Python 服务 %@ 上次处于 %@ 阶段。此记录说明服务未完成清理，不能单独判定为 App 崩溃。", appExitDescription, scriptName, stage] forIdentifier:serviceID];
        if (!RuntimeDiagnostics.shared.enabled) continue;
        NSMutableDictionary *fields = [record mutableCopy];
        fields[@"previous_app_session_state"] = previousAppState;
        fields[@"recovery_class"] = recoveryClass;
        [RuntimeDiagnostics.shared recordEventSynchronously:@"python_session_interrupted" category:@"plugin" fields:fields];
    }
}

static void notifyRuntimeStateChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:PyHostRuntimeStateDidChangeNotification object:nil];
    });
}
static void emitLogForIdentifier(NSString *identifier, NSString *text) {
    if (!text.length) return;
    ensureMaps();
    NSArray<NSString *> *lines = [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet];
    pthread_mutex_lock(&gLock);
    void (^handler)(NSString *) = [((identifier.length ? gLogHandlers[identifier] : nil) ?: gFallbackLogHandler) copy];
    pthread_mutex_unlock(&gLock);
    if (handler) for (NSString *line in lines) if (line.length) handler(line);
}
static void emitLog(NSString *text) { emitLogForIdentifier(nil, text); }

#if PYHOST_AVAILABLE
@interface PyHostFFmpegPrefetchDelegate : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSMutableData *buffer;
@property (nonatomic) NSUInteger maxBytes;
@property (nonatomic) NSUInteger redirectCount;
@property (nonatomic) BOOL hitLimit;
@property (nonatomic) NSInteger statusCode;
@property (nonatomic, strong) NSError *failure;
@property (nonatomic, strong) dispatch_semaphore_t done;
@end

@implementation PyHostFFmpegPrefetchDelegate
static BOOL PyHostSameOrigin(NSURL *a, NSURL *b) {
    if (!a || !b) return NO;
    NSString *sa = a.scheme.lowercaseString ?: @"", *sb = b.scheme.lowercaseString ?: @"";
    NSString *ha = HostNormalizedURLHost(a), *hb = HostNormalizedURLHost(b);
    NSInteger pa = a.port ? a.port.integerValue : ([sa isEqualToString:@"https"] ? 443 : 80);
    NSInteger pb = b.port ? b.port.integerValue : ([sb isEqualToString:@"https"] ? 443 : 80);
    return [sa isEqualToString:sb] && [ha isEqualToString:hb] && pa == pb;
}
__attribute__((unused)) static BOOL PyHostIPv4Blocked(uint32_t ip) {
    uint8_t a = (ip >> 24) & 0xff, b = (ip >> 16) & 0xff;
    return a == 0 || a == 10 || a == 127 || (a == 100 && b >= 64 && b <= 127) || (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) || (a == 192 && b == 168) || a >= 224;
}
- (instancetype)init {
    if ((self = [super init])) {
        _buffer = [NSMutableData data];
        _maxBytes = 2 * 1024 * 1024;
        _done = dispatch_semaphore_create(0);
    }
    return self;
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    self.redirectCount += 1;
    NSURL *fromURL = response.URL ?: task.originalRequest.URL;
    NSURL *toURL = request.URL;
    NSString *fromScheme = fromURL.scheme.lowercaseString ?: @"";
    NSString *toScheme = toURL.scheme.lowercaseString ?: @"";
    if (self.redirectCount > 5 || !toURL || !([toScheme isEqualToString:@"http"] || [toScheme isEqualToString:@"https"])
        || ([fromScheme isEqualToString:@"https"] && ![toScheme isEqualToString:@"https"])
        || toURL.user.length || toURL.password.length || !HostURLIsPublicDestinationInline(toURL)) {
        self.failure = [NSError errorWithDomain:@"PyHostFFmpeg" code:403 userInfo:@{NSLocalizedDescriptionKey:@"FFmpeg probe redirect destination is blocked"}];
        completionHandler(nil);
        return;
    }
    if (!PyHostSameOrigin(fromURL, toURL)) {
        NSMutableURLRequest *mut = [request mutableCopy];
        NSSet<NSString *> *sensitive = [NSSet setWithArray:@[@"authorization",@"cookie",@"proxy-authorization",@"x-api-key",@"x-auth",@"x-auth-token",@"x-access-token",@"x-session",@"x-session-id",@"x-token",@"x-csrf-token",@"x-xsrf-token",@"host",@"content-length",@"transfer-encoding"]];
        NSDictionary<NSString *, NSString *> *fields = [mut.allHTTPHeaderFields copy];
        for (NSString *key in fields) {
            NSString *low = key.lowercaseString ?: @"";
            if ([sensitive containsObject:low] || [low hasPrefix:@"x-cctvhost-"]) {
                [mut setValue:nil forHTTPHeaderField:key];
            }
        }
        completionHandler(mut);
        return;
    }
    completionHandler(request);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    if ([response isKindOfClass:NSHTTPURLResponse.class]) {
        NSInteger code = ((NSHTTPURLResponse *)response).statusCode;
        self.statusCode = code;
        if (code < 200 || code >= 300) {
            self.failure = [NSError errorWithDomain:@"PyHostFFmpeg" code:code userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"FFmpeg probe HTTP status %ld", (long)code]}];
            completionHandler(NSURLSessionResponseCancel);
            return;
        }
    }
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveData:(NSData *)data {
    if (self.buffer.length >= self.maxBytes) {
        self.hitLimit = YES;
        [dataTask cancel];
        return;
    }
    NSUInteger remaining = self.maxBytes - self.buffer.length;
    if (data.length >= remaining) {
        [self.buffer appendBytes:data.bytes length:remaining];
        self.hitLimit = YES;
        [dataTask cancel];
        return;
    }
    [self.buffer appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    if (error && !self.hitLimit && !self.failure) {
        self.failure = error;
    }
    dispatch_semaphore_signal(self.done);
}
@end
#endif

@implementation PyHost

+ (void)recoverInterruptedPythonSessions {
    recoverPythonBreadcrumbs();
}

+ (BOOL)running {
    ensureMaps(); pthread_mutex_lock(&gLock);
    BOOL active = NO; for (PyHostTask *task in gTasks.allValues) if (task.running) { active = YES; break; }
    pthread_mutex_unlock(&gLock);
    return active || NodePluginRuntime.shared.hasActivePlugin || JSPluginRuntime.shared.activeSessionIdentifiers.count > 0;
}
+ (BOOL)isRunningServiceIdentifier:(NSString *)identifier {
    if (!identifier.length) return NO;
    ensureMaps(); pthread_mutex_lock(&gLock); BOOL active = gTasks[identifier].running; pthread_mutex_unlock(&gLock);
    return active || [NodePluginRuntime.shared isRunningServiceIdentifier:identifier] || [JSPluginRuntime.shared.activeSessionIdentifiers containsObject:identifier];
}
+ (BOOL)isManagedServiceIdentifier:(NSString *)identifier {
    if(!identifier.length)return NO;
    ensureMaps();pthread_mutex_lock(&gLock);PyHostTask *task=gTasks[identifier];BOOL pythonManaged=task&&(task.running||!task.threadExited);pthread_mutex_unlock(&gLock);
    return pythonManaged||[[NodePluginRuntime.shared managedServiceIdentifiers] containsObject:identifier]||[[JSPluginRuntime.shared managedServiceIdentifiers] containsObject:identifier];
}
+ (BOOL)isStartingServiceIdentifier:(NSString *)identifier {
    if(!identifier.length)return NO;
    ensureMaps();pthread_mutex_lock(&gLock);PyHostTask *task=gTasks[identifier];BOOL pythonStarting=task&&!task.threadExited&&!task.sessionReady&&!task.stopping;pthread_mutex_unlock(&gLock);
    return pythonStarting||[NodePluginRuntime.shared isStartingServiceIdentifier:identifier]||([[JSPluginRuntime.shared managedServiceIdentifiers] containsObject:identifier]&&![JSPluginRuntime.shared.activeSessionIdentifiers containsObject:identifier]);
}
+ (BOOL)hasUncertainSessionForServiceIdentifier:(NSString *)identifier {
    return identifier.length&&[NodePluginRuntime.shared hasUncertainSessionForServiceIdentifier:identifier];
}
+ (NSArray<NSString *> *)runningServiceIdentifiers {
    ensureMaps(); pthread_mutex_lock(&gLock); NSMutableArray *ids = [NSMutableArray array];
    for (PyHostTask *task in gTasks.allValues) if (task.running && task.identifier.length) [ids addObject:task.identifier];
    pthread_mutex_unlock(&gLock);
    for (NSString *identifier in NodePluginRuntime.shared.activeSessionIdentifiers) if (![ids containsObject:identifier]) [ids addObject:identifier];
    for (NSString *identifier in JSPluginRuntime.shared.activeSessionIdentifiers) if (![ids containsObject:identifier]) [ids addObject:identifier];
    return ids.copy;
}
+ (BOOL)startedOnce { pthread_mutex_lock(&gLock); BOOL value = gStartedOnce; pthread_mutex_unlock(&gLock); return value; }
+ (NSInteger)port {
    ensureMaps(); pthread_mutex_lock(&gLock); NSInteger value = 0;
    for (PyHostTask *task in gTasks.allValues) if (task.running) { value = task.port; break; }
    pthread_mutex_unlock(&gLock); return value;
}
+ (NSError *)startupError {
    pthread_mutex_lock(&gLock); NSError *value = gInterpreterFailure; pthread_mutex_unlock(&gLock); return value;
}
+ (NSError *)startupErrorForServiceIdentifier:(NSString *)identifier {ensureMaps();pthread_mutex_lock(&gLock);NSError *value=gTasks[identifier].error?:gTaskFailures[identifier]?:gInterpreterFailure;pthread_mutex_unlock(&gLock);return value;}
+ (NSString *)runtimeStatusDescription {
    NSArray *identifiers = self.runningServiceIdentifiers;
    pthread_mutex_lock(&gLock); BOOL initializing = gInterpreterInitializing; BOOL ready = gInterpreterReady; NSError *failure = gInterpreterFailure; pthread_mutex_unlock(&gLock);
    if (failure) return @"启动异常 · 查看日志";
    if (!identifiers.count) return initializing ? @"Python 初始化中" : @"已停止";
    if (initializing || !ready) return @"运行时初始化中";
    return [NSString stringWithFormat:@"%lu 个服务运行中 · HTTP 状态单独检测", (unsigned long)identifiers.count];
}
+ (NSString *)runtimeStatusDescriptionForServiceIdentifier:(NSString *)identifier {
    if (![identifier isKindOfClass:NSString.class] || !identifier.length) return @"服务 ID 未知";
    if ([NodePluginRuntime.shared isStartingServiceIdentifier:identifier]) return @"Node 服务启动中 · HTTP 健康状态未知";
    if ([self hasUncertainSessionForServiceIdentifier:identifier]) return @"Node 启动结果未知 · 可尝试停止后重试";
    if ([[JSPluginRuntime.shared managedServiceIdentifiers] containsObject:identifier] && ![JSPluginRuntime.shared.activeSessionIdentifiers containsObject:identifier]) return @"JavaScriptCore 会话启动中或待回收";
    ensureMaps();pthread_mutex_lock(&gLock);PyHostTask *task=gTasks[identifier];BOOL pythonStarting=task&&!task.threadExited&&!task.sessionReady&&!task.stopping;NSError *failure=task.error?:gTaskFailures[identifier];pthread_mutex_unlock(&gLock);
    if(pythonStarting)return @"Python 服务启动中 · HTTP 健康状态未知";
    if ([self isRunningServiceIdentifier:identifier]) return @"该服务的运行会话活跃 · HTTP 健康状态未知";
    if(!failure){pthread_mutex_lock(&gLock);failure=gInterpreterFailure;pthread_mutex_unlock(&gLock);}
    if (failure) return [NSString stringWithFormat:@"启动异常 · %@", failure.localizedDescription ?: @"查看服务日志"];
    return @"已停止 · HTTP 健康状态未知";
}
+ (void)setLogHandler:(void (^)(NSString *))handler {
    ensureMaps(); pthread_mutex_lock(&gLock); gFallbackLogHandler = [handler copy]; pthread_mutex_unlock(&gLock);
}
+ (void)setLogHandler:(void (^)(NSString *))handler forServiceIdentifier:(NSString *)identifier {
    if (!identifier.length) { [self setLogHandler:handler]; return; }
    ensureMaps(); pthread_mutex_lock(&gLock); if (handler) gLogHandlers[identifier] = [handler copy]; else [gLogHandlers removeObjectForKey:identifier]; pthread_mutex_unlock(&gLock);
}

#if PYHOST_AVAILABLE
static NSString *CCTVPluginBridgeServiceID(NSString *json) {
    NSData *data=[json dataUsingEncoding:NSUTF8StringEncoding];
    id payload=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
    if(![payload isKindOfClass:NSDictionary.class])return @"unknown";
    NSString *serviceID=[payload[@"serviceID"] isKindOfClass:NSString.class]?payload[@"serviceID"]:nil;
    if(!serviceID.length)serviceID=[payload[@"session"] isKindOfClass:NSString.class]?payload[@"session"]:nil;
    return serviceID.length?serviceID:@"unknown";
}
static NSDictionary *CCTVPluginBridgeRequestMeta(NSString *json) {
    NSData *data=[json dataUsingEncoding:NSUTF8StringEncoding];
    id payload=data?[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL]:nil;
    if(![payload isKindOfClass:NSDictionary.class])return @{};
    NSMutableDictionary *meta=[NSMutableDictionary dictionary];
    if([payload[@"protocol"] isKindOfClass:NSString.class]&&[payload[@"protocol"] length])meta[@"protocol"]=payload[@"protocol"];
    if([payload[@"moduleType"] isKindOfClass:NSString.class]&&[payload[@"moduleType"] length])meta[@"module_type"]=payload[@"moduleType"];
    if([payload[@"entry"] isKindOfClass:NSString.class]&&[payload[@"entry"] length])meta[@"entry"]=[payload[@"entry"] lastPathComponent];
    return meta;
}
static void CCTVRecordPluginBridgeResult(NSString *engine, NSString *operation, NSString *serviceID, NSString *requestID, NSTimeInterval startedAt, NSString *reply, NSError *bridgeError, NSString *requestJSON) {
    if(!RuntimeDiagnostics.shared.enabled)return;
    id result=nil;
    if(reply.length)result=[NSJSONSerialization JSONObjectWithData:[reply dataUsingEncoding:NSUTF8StringEncoding] options:NSJSONReadingFragmentsAllowed error:NULL];
    BOOL resultIsDictionary=[result isKindOfClass:NSDictionary.class];
    BOOL operationOK=resultIsDictionary&&[result[@"ok"] isKindOfClass:NSNumber.class]&&[result[@"ok"] boolValue];
    NSString *failureStage=bridgeError?@"bridge_runtime_error":(!reply.length?@"empty_bridge_response":(!resultIsDictionary?@"invalid_bridge_response":(!operationOK?@"plugin_operation_error":@"none")));
    NSMutableDictionary *fields=[@{@"engine":engine?:@"unknown",
                                    @"operation":operation?:@"unknown",
                                    @"service_id":serviceID?:@"unknown",
                                    @"request_id":requestID?:@"",
                                    @"elapsed_ms":@((NSInteger)((CACurrentMediaTime()-startedAt)*1000)),
                                    @"response_bytes":@([reply lengthOfBytesUsingEncoding:NSUTF8StringEncoding]),
                                    @"failure_stage":failureStage,
                                    @"response_ok":@(operationOK),
                                    @"error_domain":bridgeError.domain?:@"",
                                    @"error_code":@(bridgeError.code)} mutableCopy];
    id pluginError=resultIsDictionary?result[@"error"]:nil;
    NSString *message=[pluginError isKindOfClass:NSString.class]?pluginError:([pluginError isKindOfClass:NSDictionary.class]&&[pluginError[@"message"] isKindOfClass:NSString.class]?pluginError[@"message"]:nil);
    if(!message.length)message=bridgeError.localizedDescription;
    if(message.length)fields[@"error_message"]=message;
    if(requestJSON.length)[fields addEntriesFromDictionary:CCTVPluginBridgeRequestMeta(requestJSON)];
    [RuntimeDiagnostics.shared recordEvent:operationOK?@"plugin_bridge_succeeded":@"plugin_bridge_failed" category:@"plugin" fields:fields];
}
static PyObject *pyHostWrite(PyObject *self, PyObject *args) {
    @autoreleasepool {
        const char *bytes = NULL, *session = NULL; Py_ssize_t length = 0;
        if (!PyArg_ParseTuple(args, "y#|s", &bytes, &length, &session)) return NULL;
        NSString *text = [[NSString alloc] initWithBytes:bytes length:(NSUInteger)length encoding:NSUTF8StringEncoding];
        NSString *ident = session ? [NSString stringWithUTF8String:session] : nil;
        if (text) {
            Py_BEGIN_ALLOW_THREADS
            emitLogForIdentifier(ident, text);
            Py_END_ALLOW_THREADS
        }
        return PyLong_FromSsize_t(length);
    }
}
static PyObject *pyHostRuntimeStage(PyObject *self, PyObject *args) {
    const char *service = NULL, *stage = NULL;
    if (!PyArg_ParseTuple(args, "ss", &service, &stage)) return NULL;
    @autoreleasepool {
        NSString *serviceID = [NSString stringWithUTF8String:service] ?: @"";
        NSString *stageName = [NSString stringWithUTF8String:stage] ?: @"";
        static NSSet<NSString *> *allowedStages;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            allowedStages = [NSSet setWithArray:@[
                @"python_runner_entered", @"python_plugin_script_loading",
                @"media_service_main_started", @"media_service_listener_bound",
                @"media_engine_prepare_started", @"media_server_loop_started",
                @"spider_module_import_started", @"spider_module_loaded",
                @"spider_constructor_started", @"spider_init_started",
                @"spider_init_succeeded", @"spider_ready", @"spider_prepare_failed"
            ]];
        });
        if (!serviceID.length || ![allowedStages containsObject:stageName] || !RuntimeDiagnostics.shared.enabled)
            Py_RETURN_NONE;
        ensureMaps();
        pthread_mutex_lock(&gLock);
        PyHostTask *task = gTasks[serviceID];
        pthread_mutex_unlock(&gLock);
        if (task && !task.threadExited) recordPythonBreadcrumb(task, stageName);
    }
    Py_RETURN_NONE;
}
static PyObject *pyHostPythonException(PyObject *self, PyObject *args) {
    const char *service = NULL, *thread = NULL, *type = NULL, *file = NULL, *message = NULL, *traceback = NULL;
    int line = 0;
    if (!PyArg_ParseTuple(args, "ssssiss", &service, &thread, &type, &file, &line, &message, &traceback)) return NULL;
    @autoreleasepool {
        NSString *serviceID = [NSString stringWithUTF8String:service] ?: @"unknown";
        NSString *trace = [NSString stringWithUTF8String:traceback] ?: @"Python 后台线程发生未捕获异常";
        NSDictionary *fields = @{@"engine":@"python",
                                 @"service_id":serviceID,
                                 @"thread_name":[NSString stringWithUTF8String:thread] ?: @"unknown",
                                 @"exception_type":[NSString stringWithUTF8String:type] ?: @"Exception",
                                 @"source_file":[NSString stringWithUTF8String:file] ?: @"unknown",
                                 @"line_number":@(line),
                                 @"error_message":[NSString stringWithUTF8String:message] ?: @""};
        Py_BEGIN_ALLOW_THREADS
        ensureMaps();
        pthread_mutex_lock(&gLock); PyHostTask *task = gTasks[serviceID]; pthread_mutex_unlock(&gLock);
        if (task) recordPythonBreadcrumb(task, @"background_thread_exception");
        [RuntimeDiagnostics.shared recordEventSynchronously:@"python_background_thread_exception" category:@"plugin" fields:fields];
        emitLogForIdentifier(serviceID, trace);
        Py_END_ALLOW_THREADS
    }
    Py_RETURN_NONE;
}
static PyObject *pyHostPythonResourceLimit(PyObject *self, PyObject *args) {
    const char *service = NULL, *reason = NULL;
    long long observedBytes = 0, limitBytes = 0, rejectionCount = 1, suppressedCount = 0;
    if (!PyArg_ParseTuple(args, "ssLLLL", &service, &reason, &observedBytes, &limitBytes, &rejectionCount, &suppressedCount)) return NULL;
    @autoreleasepool {
        NSString *serviceID = [NSString stringWithUTF8String:service] ?: @"unknown";
        NSString *reasonText = [NSString stringWithUTF8String:reason] ?: @"resource_budget";
        NSDictionary *fields = @{@"engine":@"python",
                                 @"service_id":serviceID,
                                 @"resource":@"http_response_body",
                                 @"rejection_reason":reasonText,
                                 @"observed_bytes":@(observedBytes),
                                 @"limit_bytes":@(limitBytes),
                                 @"rejection_count":@(rejectionCount),
                                 @"suppressed_rejection_count":@(suppressedCount)};
        NSString *logMsg = [NSString stringWithFormat:@"[宿主] HTTP 响应被资源上限拦截 · %@ · 累计 %lld 次（省略重复 %lld 次）· %lld / %lld bytes", reasonText, rejectionCount, suppressedCount, observedBytes, limitBytes];
        Py_BEGIN_ALLOW_THREADS
        ensureMaps();
        pthread_mutex_lock(&gLock); PyHostTask *task = gTasks[serviceID]; pthread_mutex_unlock(&gLock);
        if (task) recordPythonBreadcrumb(task, @"http_response_rejected");
        [RuntimeDiagnostics.shared recordEventSynchronously:@"python_http_response_rejected" category:@"plugin" fields:fields];
        emitLogForIdentifier(serviceID, logMsg);
        Py_END_ALLOW_THREADS
    }
    Py_RETURN_NONE;
}
static PyObject *pyHostPythonHTTPWorkerRejected(PyObject *self, PyObject *args) {
    const char *service = NULL, *reason = NULL;
    long long rejectionCount = 1, suppressedCount = 0;
    if (!PyArg_ParseTuple(args, "ssLL", &service, &reason, &rejectionCount, &suppressedCount)) return NULL;
    @autoreleasepool {
        NSString *serviceID = [NSString stringWithUTF8String:service] ?: @"unknown";
        NSString *reasonText = [NSString stringWithUTF8String:reason] ?: @"handler_limit";
        NSDictionary *fields = @{@"engine":@"python",
                                 @"service_id":serviceID,
                                 @"resource":@"http_handler",
                                 @"rejection_reason":reasonText,
                                 @"rejection_count":@(rejectionCount),
                                 @"suppressed_rejection_count":@(suppressedCount)};
        NSString *logMsg = [NSString stringWithFormat:@"[宿主] HTTP 请求因并发保护被拒绝 · %@ · 累计 %lld 次（省略重复 %lld 次）", reasonText, rejectionCount, suppressedCount];
        Py_BEGIN_ALLOW_THREADS
        [RuntimeDiagnostics.shared recordEventSynchronously:@"python_http_worker_rejected" category:@"plugin" fields:fields];
        emitLogForIdentifier(serviceID, logMsg);
        Py_END_ALLOW_THREADS
    }
    Py_RETURN_NONE;
}
static PyObject *pyHostJSCall(PyObject *self, PyObject *args) {
    const char *operation = NULL, *json = NULL;
    if (!PyArg_ParseTuple(args, "ss", &operation, &json)) return NULL;
    @autoreleasepool {
        BOOL diagnosticsEnabled=RuntimeDiagnostics.shared.enabled;
        NSString *operationName=[NSString stringWithUTF8String:operation];
        NSString *requestJSON=[NSString stringWithUTF8String:json];
        if(!operationName.length||!requestJSON){PyErr_SetString(PyExc_ValueError,"Invalid UTF-8 JS bridge request");return NULL;}
        NSString *serviceID=diagnosticsEnabled?CCTVPluginBridgeServiceID(requestJSON):@"";
        NSString *requestID=diagnosticsEnabled?NSUUID.UUID.UUIDString.lowercaseString:@"";
        NSTimeInterval startedAt=diagnosticsEnabled?CACurrentMediaTime():0;
        if(diagnosticsEnabled)[RuntimeDiagnostics.shared recordEvent:@"plugin_bridge_started" category:@"plugin" fields:@{@"engine":@"javascriptcore", @"operation":operationName?:@"unknown", @"service_id":serviceID, @"request_id":requestID}];
        NSString *reply = nil; NSError *error = nil;
        // play 桥超时须小于媒体 API 的 15 秒 play 超时：失败从桥侧先返回，会话
        // 按 JSPluginRuntime 的超时复位路径恢复；否则 HTTP 层先断、桥调用成孤儿
        // 并把会话标 unresponsive（证据：15 秒见超时，桥又占队列 25 秒）。
        // 其他操作仍用 40 秒：同类错位（HTTP 默认 20 秒）未动——慢 home/category
        // 解析需要更长的桥预算，收紧会误杀正常慢请求，须另议。
        NSTimeInterval bridgeTimeout=[operationName isEqualToString:@"play"]?12:40;
        Py_BEGIN_ALLOW_THREADS
        reply = [[JSPluginRuntime shared] callOperation:operationName json:requestJSON timeout:bridgeTimeout error:&error];
        Py_END_ALLOW_THREADS
        if(diagnosticsEnabled)CCTVRecordPluginBridgeResult(@"javascriptcore",operationName,serviceID,requestID,startedAt,reply,error,requestJSON);
        if (!reply) { PyErr_SetString(PyExc_RuntimeError, error.localizedDescription.UTF8String ?: "JS bridge failed"); return NULL; }
        return PyUnicode_FromString(reply.UTF8String);
    }
}
static PyObject *pyHostNodeCall(PyObject *self, PyObject *args) {
    const char *operation = NULL, *json = NULL;
    if (!PyArg_ParseTuple(args, "ss", &operation, &json)) return NULL;
    @autoreleasepool {
        BOOL diagnosticsEnabled=RuntimeDiagnostics.shared.enabled;
        NSString *operationName=[NSString stringWithUTF8String:operation];
        NSString *requestJSON=[NSString stringWithUTF8String:json];
        NSString *serviceID=diagnosticsEnabled?CCTVPluginBridgeServiceID(requestJSON):@"";
        NSString *requestID=diagnosticsEnabled?NSUUID.UUID.UUIDString.lowercaseString:@"";
        NSTimeInterval startedAt=diagnosticsEnabled?CACurrentMediaTime():0;
        if(diagnosticsEnabled)[RuntimeDiagnostics.shared recordEvent:@"plugin_bridge_started" category:@"plugin" fields:@{@"engine":@"node", @"operation":operationName?:@"unknown", @"service_id":serviceID, @"request_id":requestID}];
        NSString *reply = nil; NSError *error = nil;
        Py_BEGIN_ALLOW_THREADS
        reply = [NodePluginRuntime.shared callOperation:operationName json:requestJSON error:&error];
        Py_END_ALLOW_THREADS
        if(diagnosticsEnabled)CCTVRecordPluginBridgeResult(@"node",operationName,serviceID,requestID,startedAt,reply,error,requestJSON);
        if (!reply) { PyErr_SetString(PyExc_RuntimeError, error.localizedDescription.UTF8String ?: "Node bridge failed"); return NULL; }
        return PyUnicode_FromString(reply.UTF8String);
    }
}

static NSString *CCTVFFmpegVersionString(unsigned version) {
    return [NSString stringWithFormat:@"%u.%u.%u", (version >> 16) & 0xff,
            (version >> 8) & 0xff, version & 0xff];
}
static PyObject *pyHostFFmpegCall(PyObject *self, PyObject *args) {
    const char *json = NULL;
    if (!PyArg_ParseTuple(args, "s", &json)) return NULL;
    if (strlen(json) > 65536) { PyErr_SetString(PyExc_ValueError, "FFmpeg request exceeds 64 KiB"); return NULL; }
    @autoreleasepool {
        NSData *requestData = [[NSString stringWithUTF8String:json] dataUsingEncoding:NSUTF8StringEncoding];
        id requestObject = requestData ? [NSJSONSerialization JSONObjectWithData:requestData options:0 error:NULL] : nil;
        if (![requestObject isKindOfClass:NSDictionary.class]) {
            PyErr_SetString(PyExc_ValueError, "FFmpeg request must be a JSON object");
            return NULL;
        }
        NSDictionary *request = requestObject;
        NSString *operation = [request[@"operation"] isKindOfClass:NSString.class] ? request[@"operation"] : @"";
        if ([operation isEqualToString:@"capabilities"]) {
            NSArray<NSString *> *names = @[@"h264", @"hevc", @"aac", @"mpeg4", @"mp3"];
            NSMutableDictionary *decoders = [NSMutableDictionary dictionaryWithCapacity:names.count];
            for (NSString *name in names)
                decoders[name] = @(avcodec_find_decoder_by_name(name.UTF8String) != NULL);
            NSDictionary *reply = @{
                @"native_library":@YES,
                @"command_line":@NO,
                @"engine":@"alivcffmpeg.framework",
                @"libavcodec":CCTVFFmpegVersionString(avcodec_version()),
                @"libavformat":CCTVFFmpegVersionString(avformat_version()),
                @"libavutil":CCTVFFmpegVersionString(avutil_version()),
                @"operations":@[@"probe"],
                @"decoders":decoders
            };
            NSData *replyData = [NSJSONSerialization dataWithJSONObject:reply options:0 error:NULL];
            NSString *replyText = replyData ? [[NSString alloc] initWithData:replyData encoding:NSUTF8StringEncoding] : nil;
            if (!replyText) { PyErr_SetString(PyExc_RuntimeError, "could not encode FFmpeg capabilities"); return NULL; }
            return PyUnicode_FromString(replyText.UTF8String);
        }
        if (![operation isEqualToString:@"probe"]) {
            PyErr_SetString(PyExc_ValueError, "unsupported native FFmpeg operation");
            return NULL;
        }
        NSString *url = [request[@"url"] isKindOfClass:NSString.class] ? request[@"url"] : @"";
        NSURLComponents *components = [NSURLComponents componentsWithString:url];
        NSString *scheme = components.scheme.lowercaseString ?: @"";
        BOOL localPath = [url hasPrefix:@"/"];
        BOOL networkURL = ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])
            && components.host.length && !components.user && !components.password;
        BOOL fileURL = [scheme isEqualToString:@"file"] && !components.host.length
            && !components.user && !components.password;
        if (!url.length || url.length > 4096 || [url containsString:@"\r"] || [url containsString:@"\n"]
            || !(localPath || networkURL || fileURL)) {
            PyErr_SetString(PyExc_ValueError, "FFmpeg probe accepts a local file or HTTP(S) URL");
            return NULL;
        }
        if (localPath || fileURL) {
            NSString *rawPath = fileURL ? (components.path ?: @"") : url;
            NSString *resolved = [[rawPath stringByStandardizingPath] stringByResolvingSymlinksInPath];
            NSString *servicesRoot = [[ServiceStore.directory stringByStandardizingPath] stringByResolvingSymlinksInPath];
            NSString *tmpRoot = [[NSTemporaryDirectory() stringByStandardizingPath] stringByResolvingSymlinksInPath];
            BOOL inServices = servicesRoot.length && ([resolved isEqualToString:servicesRoot] || [resolved hasPrefix:[servicesRoot stringByAppendingString:@"/"]]);
            BOOL inTmp = tmpRoot.length && ([resolved isEqualToString:tmpRoot] || [resolved hasPrefix:[tmpRoot stringByAppendingString:@"/"]]);
            if (!resolved.length || !(inServices || inTmp)) {
                PyErr_SetString(PyExc_PermissionError, "FFmpeg probe local path must stay inside service data or temporary directory");
                return NULL;
            }
            url = resolved;
        }
        if (networkURL) {
            NSURL *probeTargetURL = [NSURL URLWithString:url];
            BOOL allowedHost = NO;
            Py_BEGIN_ALLOW_THREADS
            allowedHost = HostURLIsPublicDestinationInline(probeTargetURL);
            Py_END_ALLOW_THREADS
            if (!allowedHost) {
                PyErr_SetString(PyExc_PermissionError, "FFmpeg probe destination host is blocked");
                return NULL;
            }
        }
        NSNumber *timeoutNumber = [request[@"timeout"] isKindOfClass:NSNumber.class] ? request[@"timeout"] : @12;
        double timeout = timeoutNumber.doubleValue;
        if (!isfinite(timeout) || timeout < 1 || timeout > 30) {
            PyErr_SetString(PyExc_ValueError, "FFmpeg probe timeout must be from 1 to 30 seconds");
            return NULL;
        }
        NSDictionary *headers = [request[@"headers"] isKindOfClass:NSDictionary.class] ? request[@"headers"] : @{};
        if (headers.count > 64) { PyErr_SetString(PyExc_ValueError, "too many FFmpeg request headers"); return NULL; }
        NSMutableDictionary<NSString *, NSString *> *validatedHeaders = [NSMutableDictionary dictionary];
        size_t headerBytes = 0;
        NSCharacterSet *headerNameCharacters = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-"];
        NSSet<NSString *> *blockedFFmpegHeaders = [NSSet setWithArray:@[@"host",@"connection",@"transfer-encoding",@"content-length",@"upgrade",@"proxy-authorization",@"proxy-authenticate"]];
        for (id rawKey in headers) {
            id rawValue = headers[rawKey];
            if (![rawKey isKindOfClass:NSString.class] || ![rawValue isKindOfClass:NSString.class]) {
                PyErr_SetString(PyExc_ValueError, "FFmpeg headers must contain text names and values"); return NULL;
            }
            NSString *key = rawKey, *value = rawValue;
            NSString *low = key.lowercaseString ?: @"";
            if (!key.length || key.length > 128 || value.length > 4096
                || [key rangeOfCharacterFromSet:headerNameCharacters.invertedSet].location != NSNotFound
                || [value containsString:@"\r"] || [value containsString:@"\n"]
                || [low hasPrefix:@"x-cctvhost-"] || [blockedFFmpegHeaders containsObject:low]) {
                PyErr_SetString(PyExc_ValueError, "invalid FFmpeg request header"); return NULL;
            }
            headerBytes += [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + [value lengthOfBytesUsingEncoding:NSUTF8StringEncoding] + 4;
            if (headerBytes > 16384) {
                PyErr_SetString(PyExc_ValueError, "FFmpeg request headers exceed 16 KiB"); return NULL;
            }
            validatedHeaders[key] = value;
        }
        static dispatch_semaphore_t ffmpegSlots;
        static dispatch_once_t ffmpegSlotsOnce;
        dispatch_once(&ffmpegSlotsOnce, ^{ ffmpegSlots = dispatch_semaphore_create(4); });
        NSString *probePath = url;
        NSString *tempPath = nil;
        if (networkURL) {
            NSURL *targetURL = components.URL;
            if (!targetURL) {
                PyErr_SetString(PyExc_ValueError, "FFmpeg probe URL is invalid");
                return NULL;
            }
            NSURLSessionConfiguration *config = [NSURLSessionConfiguration ephemeralSessionConfiguration];
            config.timeoutIntervalForRequest = timeout;
            config.timeoutIntervalForResource = timeout;
            config.HTTPShouldSetCookies = NO;
            config.URLCache = nil;
            config.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
            PyHostFFmpegPrefetchDelegate *delegate = [PyHostFFmpegPrefetchDelegate new];
            NSURLSession *session = [NSURLSession sessionWithConfiguration:config delegate:delegate delegateQueue:nil];
            NSMutableURLRequest *fetchRequest = [NSMutableURLRequest requestWithURL:targetURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:timeout];
            fetchRequest.HTTPMethod = @"GET";
            for (NSString *key in validatedHeaders) {
                [fetchRequest setValue:validatedHeaders[key] forHTTPHeaderField:key];
            }
            NSURLSessionDataTask *task = [session dataTaskWithRequest:fetchRequest];
            long waitRes = 0;
            Py_BEGIN_ALLOW_THREADS
            [task resume];
            waitRes = dispatch_semaphore_wait(delegate.done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
            if (waitRes != 0) [task cancel];
            [session invalidateAndCancel];
            Py_END_ALLOW_THREADS
            if (waitRes != 0) {
                PyErr_SetString(PyExc_RuntimeError, "FFmpeg probe prefetch timed out");
                return NULL;
            }
            if (delegate.failure) {
                PyErr_Format(PyExc_RuntimeError, "FFmpeg probe prefetch failed: %s", delegate.failure.localizedDescription.UTF8String ?: "network error");
                return NULL;
            }
            if (!delegate.buffer.length) {
                PyErr_SetString(PyExc_RuntimeError, "FFmpeg probe prefetch returned empty body");
                return NULL;
            }
            tempPath = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"cctv-ffprobe-%@.bin", NSUUID.UUID.UUIDString]];
            const char *cPath = tempPath.fileSystemRepresentation;
            int fd = open(cPath, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0600);
            if (fd < 0) {
                PyErr_SetString(PyExc_RuntimeError, "FFmpeg probe could not create temporary file");
                return NULL;
            }
            const uint8_t *bytes = delegate.buffer.bytes;
            size_t total = delegate.buffer.length, written = 0;
            BOOL writeOK = YES;
            while (written < total) {
                ssize_t n = write(fd, bytes + written, total - written);
                if (n < 0) {
                    if (errno == EINTR) continue;
                    writeOK = NO;
                    break;
                }
                written += (size_t)n;
            }
            if (close(fd) != 0) writeOK = NO;
            if (!writeOK) {
                unlink(cPath);
                PyErr_SetString(PyExc_RuntimeError, "FFmpeg probe could not write temporary file");
                return NULL;
            }
            probePath = tempPath;
        }
        AVDictionary *options = NULL;
        char timeoutText[32];
        snprintf(timeoutText, sizeof(timeoutText), "%lld", (long long)(timeout * 1000000.0));
        // Always probe bounded local bytes with protocol_whitelist="file" and a safe container format_whitelist
        // so FFmpeg cannot re-resolve DNS, follow redirects, or parse m3u8/concat playlists into local file reads.
        const char *whitelist = "file";
        const char *formatWhitelist = "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,mpegts,flv,avi,ogg,mp3,aac,flac,wav,asf,rm,mpeg,mxf";
        if (av_dict_set(&options, "rw_timeout", timeoutText, 0) < 0
            || av_dict_set(&options, "protocol_whitelist", whitelist, 0) < 0
            || av_dict_set(&options, "format_whitelist", formatWhitelist, 0) < 0
            || av_dict_set(&options, "follow_location", "0", 0) < 0
            || av_dict_set(&options, "probesize", "2097152", 0) < 0
            || av_dict_set(&options, "analyzeduration", "5000000", 0) < 0
            || av_dict_set(&options, "max_probe_packets", "256", 0) < 0) {
            av_dict_free(&options);
            if (tempPath) unlink(tempPath.fileSystemRepresentation);
            PyErr_SetString(PyExc_MemoryError, "could not allocate FFmpeg probe options");
            return NULL;
        }
        static dispatch_once_t networkOnce;
        static int networkResult = 0;
        dispatch_once(&networkOnce, ^{ networkResult = avformat_network_init(); });
        if (networkResult < 0) {
            av_dict_free(&options);
            if (tempPath) unlink(tempPath.fileSystemRepresentation);
            PyErr_SetString(PyExc_RuntimeError, "FFmpeg network initialization failed");
            return NULL;
        }
        AVFormatContext *context = NULL;
        int openResult = 0, infoResult = 0;
        long semWaitResult = 0;
        const char *probePathUTF8 = probePath.fileSystemRepresentation;
        Py_BEGIN_ALLOW_THREADS
        semWaitResult = dispatch_semaphore_wait(ffmpegSlots, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)));
        if (semWaitResult == 0) {
            openResult = avformat_open_input(&context, probePathUTF8, NULL, &options);
            if (openResult >= 0) infoResult = avformat_find_stream_info(context, NULL);
            dispatch_semaphore_signal(ffmpegSlots);
        }
        Py_END_ALLOW_THREADS
        if (tempPath) unlink(tempPath.fileSystemRepresentation);
        if (semWaitResult != 0) {
            av_dict_free(&options);
            PyErr_SetString(PyExc_RuntimeError, "FFmpeg media probe concurrency limit reached");
            return NULL;
        }
        av_dict_free(&options);
        int failure = openResult < 0 ? openResult : infoResult;
        if (failure < 0) {
            char errorText[256] = {0};
            av_strerror(failure, errorText, sizeof(errorText));
            if (context) { Py_BEGIN_ALLOW_THREADS avformat_close_input(&context); Py_END_ALLOW_THREADS }
            PyErr_Format(PyExc_RuntimeError, "FFmpeg media probe failed (%d): %s", failure, errorText);
            return NULL;
        }
        int videoIndex = av_find_best_stream(context, 0, -1, -1, NULL, 0);
        int audioIndex = av_find_best_stream(context, 1, -1, -1, NULL, 0);
        int subtitleIndex = av_find_best_stream(context, 3, -1, -1, NULL, 0);
        Py_BEGIN_ALLOW_THREADS
        avformat_close_input(&context);
        Py_END_ALLOW_THREADS
        NSDictionary *reply = @{
            @"ok":@YES,
            @"has_video":@(videoIndex >= 0), @"video_stream_index":@(videoIndex),
            @"has_audio":@(audioIndex >= 0), @"audio_stream_index":@(audioIndex),
            @"has_subtitles":@(subtitleIndex >= 0), @"subtitle_stream_index":@(subtitleIndex),
            @"verification":@"native-demux-stream-discovery-only"
        };
        NSData *replyData = [NSJSONSerialization dataWithJSONObject:reply options:0 error:NULL];
        NSString *replyText = replyData ? [[NSString alloc] initWithData:replyData encoding:NSUTF8StringEncoding] : nil;
        if (!replyText) { PyErr_SetString(PyExc_RuntimeError, "could not encode FFmpeg probe result"); return NULL; }
        return PyUnicode_FromString(replyText.UTF8String);
    }
}
static PyMethodDef writeMethod = {"_pyhost_write", pyHostWrite, METH_VARARGS, "Forward Python output to its service log."};
static PyMethodDef pythonRuntimeStageMethod = {"_cctvhost_python_stage", pyHostRuntimeStage, METH_VARARGS, "Persist a bounded Python runtime phase for crash recovery diagnostics."};
static PyMethodDef pythonExceptionMethod = {"_cctvhost_python_exception", pyHostPythonException, METH_VARARGS, "Persist and log an uncaught Python worker-thread exception."};
static PyMethodDef pythonResourceLimitMethod = {"_cctvhost_python_resource_limit", pyHostPythonResourceLimit, METH_VARARGS, "Persist and log a Python service resource-limit rejection."};
static PyMethodDef pythonHTTPWorkerRejectedMethod = {"_cctvhost_python_http_worker_rejected", pyHostPythonHTTPWorkerRejected, METH_VARARGS, "Persist and log a Python HTTP handler concurrency rejection."};
static PyMethodDef jsMethod = {"_cctvhost_js_call", pyHostJSCall, METH_VARARGS, "Call the native JavaScriptCore plugin host."};
static PyMethodDef nodeMethod = {"_cctvhost_node_call", pyHostNodeCall, METH_VARARGS, "Call the Node.js Mobile plugin host."};
static PyMethodDef ffmpegMethod = {"_cctvhost_ffmpeg_call", pyHostFFmpegCall, METH_VARARGS, "Use the bundled in-process FFmpeg libraries."};

typedef struct { PyObject_HEAD CCCryptorRef cryptor; pthread_mutex_t lock; BOOL lockReady; } PyHostCryptoCTR;
static int pyHostCryptoCTRInit(PyHostCryptoCTR *self, PyObject *args, PyObject *kwargs) {
    PyObject *keyObject = NULL, *ivObject = NULL;
    static char *keywords[] = {"key", "iv", NULL};
    if (!PyArg_ParseTupleAndKeywords(args, kwargs, "OO:AES_CTR", keywords, &keyObject, &ivObject)) return -1;
    Py_buffer key = {0}, iv = {0};
    if (PyObject_GetBuffer(keyObject, &key, PyBUF_SIMPLE) < 0) return -1;
    if (PyObject_GetBuffer(ivObject, &iv, PyBUF_SIMPLE) < 0) { PyBuffer_Release(&key); return -1; }
    if (key.len != 16 || iv.len != 16) {
        PyBuffer_Release(&iv); PyBuffer_Release(&key);
        PyErr_SetString(PyExc_ValueError, "AES_CTR requires a 16-byte AES-128 key and a 16-byte counter block");
        return -1;
    }
    CCCryptorStatus status = kCCSuccess;
    Py_BEGIN_ALLOW_THREADS
    if (self->lockReady) pthread_mutex_lock(&self->lock);
    if (self->cryptor) { CCCryptorRelease(self->cryptor); self->cryptor = NULL; }
    status = CCCryptorCreateWithMode(kCCEncrypt, kCCModeCTR, kCCAlgorithmAES,
        ccNoPadding, iv.buf, key.buf, (size_t)key.len, NULL, 0, 0, kCCModeOptionCTR_BE, &self->cryptor);
    if (status != kCCSuccess) self->cryptor = NULL;
    if (self->lockReady) pthread_mutex_unlock(&self->lock);
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&iv); PyBuffer_Release(&key);
    if (status != kCCSuccess) {
        PyErr_Format(PyExc_RuntimeError, "CommonCrypto AES-CTR initialization failed (%d)", (int)status);
        return -1;
    }
    return 0;
}
static void pyHostCryptoCTRDealloc(PyHostCryptoCTR *self) {
    if (self->lockReady) pthread_mutex_lock(&self->lock);
    if (self->cryptor) { CCCryptorRelease(self->cryptor); self->cryptor = NULL; }
    if (self->lockReady) { pthread_mutex_unlock(&self->lock); pthread_mutex_destroy(&self->lock); self->lockReady = NO; }
    Py_TYPE(self)->tp_free((PyObject *)self);
}
static PyObject *pyHostCryptoCTRUpdate(PyHostCryptoCTR *self, PyObject *args) {
    PyObject *inputObject = NULL;
    if (!PyArg_ParseTuple(args, "O:update", &inputObject)) return NULL;
    Py_buffer input = {0};
    if (PyObject_GetBuffer(inputObject, &input, PyBUF_SIMPLE) < 0) return NULL;
    PyObject *output = PyBytes_FromStringAndSize(NULL, input.len);
    if (!output) { PyBuffer_Release(&input); return NULL; }
    size_t inputLength = (size_t)input.len;
    size_t moved = 0;
    CCCryptorStatus status = kCCSuccess;
    BOOL closed = NO;
    Py_BEGIN_ALLOW_THREADS
    if (self->lockReady) pthread_mutex_lock(&self->lock);
    if (!self->cryptor) {
        closed = YES;
    } else {
        status = CCCryptorUpdate(self->cryptor, input.buf, inputLength,
            PyBytes_AS_STRING(output), inputLength, &moved);
    }
    if (self->lockReady) pthread_mutex_unlock(&self->lock);
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&input);
    if (closed) {
        Py_DECREF(output);
        PyErr_SetString(PyExc_RuntimeError, "AES_CTR context is closed");
        return NULL;
    }
    if (status != kCCSuccess || moved != inputLength) {
        Py_DECREF(output);
        if (status != kCCSuccess) PyErr_Format(PyExc_RuntimeError, "CommonCrypto AES-CTR update failed (%d)", (int)status);
        else PyErr_SetString(PyExc_RuntimeError, "CommonCrypto AES-CTR returned an unexpected output length");
        return NULL;
    }
    return output;
}
static PyObject *pyHostCryptoCTRClose(PyHostCryptoCTR *self, PyObject *Py_UNUSED(ignored)) {
    Py_BEGIN_ALLOW_THREADS
    if (self->lockReady) pthread_mutex_lock(&self->lock);
    if (self->cryptor) { CCCryptorRelease(self->cryptor); self->cryptor = NULL; }
    if (self->lockReady) pthread_mutex_unlock(&self->lock);
    Py_END_ALLOW_THREADS
    Py_RETURN_NONE;
}
static PyMethodDef pyHostCryptoCTRMethods[] = {
    {"update", (PyCFunction)pyHostCryptoCTRUpdate, METH_VARARGS, "Transform the next AES-CTR bytes, preserving the counter across calls."},
    {"close", (PyCFunction)pyHostCryptoCTRClose, METH_NOARGS, "Release the CommonCrypto context."},
    {NULL, NULL, 0, NULL}
};
static PyObject *pyHostCryptoCTRNew(PyTypeObject *type, PyObject *args, PyObject *kwargs) {
    PyHostCryptoCTR *self = (PyHostCryptoCTR *)type->tp_alloc(type, 0);
    if (self) {
        self->cryptor = NULL;
        self->lockReady = (pthread_mutex_init(&self->lock, NULL) == 0);
    }
    return (PyObject *)self;
}
static PyObject *pyHostCryptoAESCBCDecrypt(PyObject *Py_UNUSED(module), PyObject *args) {
    Py_buffer key = {0}, iv = {0}, data = {0};
    if (!PyArg_ParseTuple(args, "y*y*y*:aes_cbc_decrypt", &key, &iv, &data)) return NULL;
    if ((key.len != 16 && key.len != 24 && key.len != 32) || iv.len != 16) {
        PyBuffer_Release(&key); PyBuffer_Release(&iv); PyBuffer_Release(&data);
        PyErr_SetString(PyExc_ValueError, "aes_cbc_decrypt requires a 16/24/32-byte key and a 16-byte IV");
        return NULL;
    }
    PyObject *output = PyBytes_FromStringAndSize(NULL, data.len);
    if (!output) {
        PyBuffer_Release(&key); PyBuffer_Release(&iv); PyBuffer_Release(&data);
        return NULL;
    }
    size_t moved = 0;
    CCCryptorStatus status = kCCSuccess;
    Py_BEGIN_ALLOW_THREADS
    status = CCCrypt(kCCDecrypt, kCCAlgorithmAES, kCCOptionPKCS7Padding,
                     key.buf, (size_t)key.len, iv.buf,
                     data.buf, (size_t)data.len,
                     PyBytes_AS_STRING(output), (size_t)data.len, &moved);
    Py_END_ALLOW_THREADS
    PyBuffer_Release(&key); PyBuffer_Release(&iv); PyBuffer_Release(&data);
    if (status != kCCSuccess) {
        Py_DECREF(output);
        PyErr_Format(PyExc_RuntimeError, "CommonCrypto AES-CBC decrypt failed (%d)", (int)status);
        return NULL;
    }
    PyObject *trimmed = PyBytes_FromStringAndSize(PyBytes_AS_STRING(output), (Py_ssize_t)moved);
    Py_DECREF(output);
    return trimmed;
}
static PyMethodDef pyHostCryptoModuleMethods[] = {
    {"aes_cbc_decrypt", pyHostCryptoAESCBCDecrypt, METH_VARARGS, "Decrypt AES-CBC with PKCS7 padding while releasing the CPython GIL."},
    {NULL, NULL, 0, NULL}
};
static PyTypeObject pyHostCryptoCTRType = { PyVarObject_HEAD_INIT(NULL, 0) };
static PyModuleDef pyHostCryptoModule = {
    PyModuleDef_HEAD_INIT, "hostcrypto", "CCTVHost native cryptographic acceleration.", -1, pyHostCryptoModuleMethods,
    NULL, NULL, NULL, NULL
};
static PyObject *PyInit_hostcrypto(void) {
    pyHostCryptoCTRType.tp_name = "hostcrypto.AES_CTR";
    pyHostCryptoCTRType.tp_basicsize = sizeof(PyHostCryptoCTR);
    pyHostCryptoCTRType.tp_flags = Py_TPFLAGS_DEFAULT;
    pyHostCryptoCTRType.tp_doc = "Stateful CommonCrypto AES-128-CTR context.";
    pyHostCryptoCTRType.tp_new = pyHostCryptoCTRNew;
    pyHostCryptoCTRType.tp_init = (initproc)pyHostCryptoCTRInit;
    pyHostCryptoCTRType.tp_dealloc = (destructor)pyHostCryptoCTRDealloc;
    pyHostCryptoCTRType.tp_methods = pyHostCryptoCTRMethods;
    if (PyType_Ready(&pyHostCryptoCTRType) < 0) return NULL;
    PyObject *module = PyModule_Create(&pyHostCryptoModule);
    if (!module) return NULL;
    Py_INCREF(&pyHostCryptoCTRType);
    if (PyModule_AddObject(module, "AES_CTR", (PyObject *)&pyHostCryptoCTRType) < 0) {
        Py_DECREF(&pyHostCryptoCTRType); Py_DECREF(module); return NULL;
    }
    if (PyModule_AddStringConstant(module, "backend", "CommonCrypto") < 0) { Py_DECREF(module); return NULL; }
    Py_INCREF(Py_True);
    if (PyModule_AddObject(module, "available", Py_True) < 0) { Py_DECREF(Py_True); Py_DECREF(module); return NULL; }
    return module;
}

static BOOL initializeInterpreter(PyHostTask *task, NSError **failure) {
    int pipePolicy=HostProtectDefaultBrokenPipe();
    [RuntimeDiagnostics.shared recordEvent:@"python_sigpipe_policy" category:@"plugin" fields:@{@"service_id":task.identifier?:@"",@"policy_result":@(pipePolicy),@"existing_custom_handler_preserved":@(pipePolicy==2)}];
    if(pipePolicy<0){if(failure)*failure=[NSError errorWithDomain:@"CCTVHostPython" code:16 userInfo:@{NSLocalizedDescriptionKey:@"无法配置 Python HTTP 断开连接保护"}];return NO;}
    if(!gHostCryptoModuleRegistered){if(PyImport_AppendInittab("hostcrypto",PyInit_hostcrypto)==-1){if(failure)*failure=[NSError errorWithDomain:@"PyHost" code:17 userInfo:@{NSLocalizedDescriptionKey:@"无法注册 Python 原生 AES-CTR 模块"}];return NO;}gHostCryptoModuleRegistered=YES;}
    NSString *home = task.pythonHome;
    setenv("SSL_CERT_FILE", [[home stringByAppendingPathComponent:@"ssl/cert.pem"] UTF8String], 1);
    setenv("SSL_CERT_DIR", "", 1);
    PyConfig config; PyConfig_InitPythonConfig(&config); config.install_signal_handlers = 0;
    PyStatus status = PyConfig_SetBytesString(&config, &config.home, home.UTF8String);
    NSString *lib = [home stringByAppendingPathComponent:@"lib/python3.13"];
    NSString *dyn = [lib stringByAppendingPathComponent:@"lib-dynload"];
    if (!PyStatus_Exception(status)) {
        config.module_search_paths_set = 1;
        wchar_t *value = Py_DecodeLocale(lib.fileSystemRepresentation, NULL);
        if (!value) status = PyStatus_NoMemory(); else { status = PyWideStringList_Append(&config.module_search_paths, value); PyMem_RawFree(value); }
    }
    if (!PyStatus_Exception(status)) {
        wchar_t *value = Py_DecodeLocale(dyn.fileSystemRepresentation, NULL);
        if (!value) status = PyStatus_NoMemory(); else { status = PyWideStringList_Append(&config.module_search_paths, value); PyMem_RawFree(value); }
    }
    if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
    PyConfig_Clear(&config);
    if (PyStatus_Exception(status)) {
        NSString *message = [NSString stringWithFormat:@"Python 初始化失败: %s", status.err_msg ?: "unknown"];
        if (failure) *failure = [NSError errorWithDomain:@"PyHost" code:11 userInfo:@{NSLocalizedDescriptionKey:message}];
        return NO;
    }
    PyObject *sysPath = PySys_GetObject("path");
    NSString *vendor = [home stringByAppendingPathComponent:@"lib/python3.13/site-packages"];
    if ([NSFileManager.defaultManager fileExistsAtPath:vendor]) { PyObject *site = PyUnicode_FromString(vendor.UTF8String); if (site && sysPath) PyList_Insert(sysPath, 0, site); Py_XDECREF(site); }
    PyObject *builtins = PyEval_GetBuiltins();
    gWriteFunction = PyCFunction_New(&writeMethod, NULL);
    PyObject *pythonRuntimeStageFunction = PyCFunction_New(&pythonRuntimeStageMethod, NULL);
    PyObject *pythonExceptionFunction = PyCFunction_New(&pythonExceptionMethod, NULL);
    PyObject *pythonResourceLimitFunction = PyCFunction_New(&pythonResourceLimitMethod, NULL);
    PyObject *pythonHTTPWorkerRejectedFunction = PyCFunction_New(&pythonHTTPWorkerRejectedMethod, NULL);
    gJSFunction = PyCFunction_New(&jsMethod, NULL);
    gNodeFunction = PyCFunction_New(&nodeMethod, NULL);
    PyObject *ffmpegFunction = PyCFunction_New(&ffmpegMethod, NULL);
    [JSPluginRuntime shared].logHandler = ^(NSString *line) { emitLog([@"[JS] " stringByAppendingString:line]); };
    NodePluginRuntime.shared.logHandler = ^(NSString *line) { emitLog([@"[Node] " stringByAppendingString:line]); };
    PyObject *mainDict = PyDict_New();
    PyDict_SetItemString(mainDict, "__builtins__", builtins);
    if (gWriteFunction) PyDict_SetItemString(mainDict, "_pyhost_write", gWriteFunction);
    const char *bootstrapSource =
        "import sys, io, threading\n"
        "class _HostStream(io.TextIOBase):\n"
        " def write(self, value):\n"
        "  owner = getattr(threading.current_thread(), '_host_session', None)\n"
        "  raw = value.encode('utf-8', 'replace')\n"
        "  _pyhost_write(raw, owner.identifier) if owner else _pyhost_write(raw)\n"
        "  return len(value)\n"
        " def flush(self): pass\n"
        " def writable(self): return True\n"
        "sys.stdout = sys.stderr = _HostStream()\n";
    PyObject *bootstrap = PyRun_String(bootstrapSource, Py_file_input, mainDict, mainDict); Py_XDECREF(bootstrap); Py_XDECREF(mainDict);
    PyObject *resourceDir = PyUnicode_FromString(NSBundle.mainBundle.resourcePath.UTF8String);
    if (sysPath && resourceDir) PyList_Insert(sysPath, 0, resourceDir); Py_XDECREF(resourceDir);
    gServiceRuntime = PyImport_ImportModule("host_service_runtime");
    if (!gServiceRuntime) {
        Py_XDECREF(pythonRuntimeStageFunction); Py_XDECREF(pythonExceptionFunction);
        Py_XDECREF(pythonResourceLimitFunction); Py_XDECREF(pythonHTTPWorkerRejectedFunction);
        Py_XDECREF(ffmpegFunction);
        PyErr_Clear(); if (failure) *failure = [NSError errorWithDomain:@"PyHost" code:12 userInfo:@{NSLocalizedDescriptionKey:@"Python 服务管理器加载失败"}]; return NO;
    }
    PyObject *caps = PyDict_New();
    if (caps) {
        PyObject *tokObj = PyUnicode_FromString(PyHostControlToken().UTF8String ?: "");
        if (tokObj) { PyDict_SetItemString(caps, "control_token", tokObj); Py_DECREF(tokObj); }
        if (gJSFunction) PyDict_SetItemString(caps, "_cctvhost_js_call", gJSFunction);
        if (gNodeFunction) PyDict_SetItemString(caps, "_cctvhost_node_call", gNodeFunction);
        if (ffmpegFunction) PyDict_SetItemString(caps, "_cctvhost_ffmpeg_call", ffmpegFunction);
        if (pythonRuntimeStageFunction) PyDict_SetItemString(caps, "_cctvhost_python_stage", pythonRuntimeStageFunction);
        if (pythonExceptionFunction) PyDict_SetItemString(caps, "_cctvhost_python_exception", pythonExceptionFunction);
        if (pythonResourceLimitFunction) PyDict_SetItemString(caps, "_cctvhost_python_resource_limit", pythonResourceLimitFunction);
        if (pythonHTTPWorkerRejectedFunction) PyDict_SetItemString(caps, "_cctvhost_python_http_worker_rejected", pythonHTTPWorkerRejectedFunction);
        PyObject *configureFn = PyObject_GetAttrString(gServiceRuntime, "configure_host_capabilities");
        if (configureFn && PyCallable_Check(configureFn)) {
            PyObject *res = PyObject_CallFunctionObjArgs(configureFn, caps, NULL);
            if (!res) PyErr_Clear();
            Py_XDECREF(res);
        } else {
            PyErr_Clear();
        }
        Py_XDECREF(configureFn);
        Py_DECREF(caps);
    }
    Py_XDECREF(pythonRuntimeStageFunction); Py_XDECREF(pythonExceptionFunction);
    Py_XDECREF(pythonResourceLimitFunction); Py_XDECREF(pythonHTTPWorkerRejectedFunction);
    Py_XDECREF(ffmpegFunction);
    emitLog(@"Python 共享解释器就绪；服务脚本按 ID 分别跟踪，解释器内部并非进程级隔离");
    return YES;
}

static void taskFinished(PyHostTask *task, BOOL active, NSError *error) {
    ensureMaps();pthread_mutex_lock(&gLock); task.running = active; task.error = error; task.threadExited = YES;BOOL stopRequested=task.stopping;
    if(!active && gTasks[task.identifier]==task){[gTasks removeObjectForKey:task.identifier];if(error)gTaskFailures[task.identifier]=error;else [gTaskFailures removeObjectForKey:task.identifier];if(gTaskFailures.count>256)[gTaskFailures removeObjectForKey:gTaskFailures.allKeys.firstObject];}
    pthread_cond_broadcast(&gCondition); pthread_mutex_unlock(&gLock);
    NSString *event=error?@"python_runtime_failed":(active?@"python_runtime_background_work_active":(stopRequested?@"python_runtime_stopped":@"python_runtime_exited_unexpectedly"));
    NSString *previousStage = task.diagnosticStage ?: @"unknown";
    NSString *finalStage = active ? @"background_work_active" : (error ? @"failed" : (stopRequested ? @"stopped" : @"returned_without_background_work"));
    recordPythonBreadcrumb(task, active ? @"background_work_active" : @"terminal");
    NSMutableDictionary *fields=[@{@"engine":@"python", @"service_id":task.identifier?:@"unknown", @"script_name":task.scriptPath.lastPathComponent?:@"unknown.py", @"last_runtime_stage":previousStage, @"final_stage":finalStage, @"port":@(task.port), @"background_work_active":@(active), @"stop_requested":@(stopRequested), @"unexpected_exit":@(!active&&!stopRequested&&!error), @"error_domain":error.domain?:@"", @"error_code":@(error.code)} mutableCopy];
    if(error.localizedDescription.length)fields[@"error_message"]=error.localizedDescription;
    if(error)fields[@"failure_stage"]=error.code==11?@"interpreter_initialization":(error.code==12?@"script_entry":@"runtime_task");
    [fields addEntriesFromDictionary:pythonProcessMemoryFields()];
    [RuntimeDiagnostics.shared recordEventSynchronously:event category:@"plugin" fields:fields];
    if (!active) clearPythonBreadcrumb(task);
    notifyRuntimeStateChanged();
}

static void *pyThread(void *rawTask) {
    @autoreleasepool {
        PyHostTask *task = (__bridge_transfer PyHostTask *)rawTask;
        recordPythonBreadcrumb(task, @"thread_started");
        BOOL initialize = NO;
        pthread_mutex_lock(&gLock);
        if (task.initializesInterpreter) initialize = YES;
        else while (gInterpreterInitializing && !gInterpreterReady && !gInterpreterFailure) pthread_cond_wait(&gCondition, &gLock);
        BOOL ready = gInterpreterReady; NSError *initFailure = gInterpreterFailure;
        pthread_mutex_unlock(&gLock);
        PyGILState_STATE gil = PyGILState_UNLOCKED;
        if (initialize) {
            recordPythonBreadcrumb(task, @"interpreter_initializing");
            NSError *failure = nil;
            if (!initializeInterpreter(task, &failure)) {
                pthread_mutex_lock(&gLock); gInterpreterFailure = failure; gInterpreterInitializing = NO; pthread_cond_broadcast(&gCondition); pthread_mutex_unlock(&gLock);
                emitLogForIdentifier(task.identifier, failure.localizedDescription); taskFinished(task, NO, failure); if (Py_IsInitialized()) PyEval_SaveThread(); return NULL;
            }
            pthread_mutex_lock(&gLock); gInterpreterReady = YES; gInterpreterInitializing = NO; pthread_cond_broadcast(&gCondition); pthread_mutex_unlock(&gLock);
        } else if (ready) gil = PyGILState_Ensure();
        else {
            NSError *failure = initFailure ?: [NSError errorWithDomain:@"PyHost" code:8 userInfo:@{NSLocalizedDescriptionKey:@"Python 初始化失败，请重开 App。"}];
            taskFinished(task, NO, failure); return NULL;
        }

        pthread_mutex_lock(&gLock);BOOL cancelled=task.stopping;if(!cancelled){task.sessionReady=YES;task.running=YES;}pthread_cond_broadcast(&gCondition);pthread_mutex_unlock(&gLock);
        if(cancelled){if(initialize)PyEval_SaveThread();else PyGILState_Release(gil);taskFinished(task,NO,nil);return NULL;}
        recordPythonBreadcrumb(task, @"script_entry_starting");
        [RuntimeDiagnostics.shared recordEventSynchronously:@"python_script_entry_started" category:@"plugin" fields:@{@"engine":@"python", @"service_id":task.identifier?:@"unknown", @"script_name":task.scriptPath.lastPathComponent?:@"unknown.py", @"port":@(task.port)}];
        notifyRuntimeStateChanged();

        PyObject *path = PyUnicode_FromString(task.scriptPath.UTF8String);
        PyObject *identifier = PyUnicode_FromString(task.identifier.UTF8String);
        PyObject *dataDir = PyUnicode_FromString(task.dataDir.UTF8String);
        PyObject *port = PyLong_FromLong((long)task.port);
        PyObject *arguments = PyList_New((Py_ssize_t)task.arguments.count);
        BOOL argumentsOK = (arguments != NULL);
        for (NSUInteger index = 0; argumentsOK && index < task.arguments.count; index++) {
            const char *utf8Arg = task.arguments[index].UTF8String;
            PyObject *pyArg = utf8Arg ? PyUnicode_FromString(utf8Arg) : NULL;
            if (!pyArg) { argumentsOK = NO; break; }
            PyList_SET_ITEM(arguments, (Py_ssize_t)index, pyArg);
        }
        if (!argumentsOK) { Py_XDECREF(arguments); arguments = NULL; }
        emitLogForIdentifier(task.identifier, @"Python 服务启动请求已交给运行时");
        PyObject *run = PyObject_GetAttrString(gServiceRuntime, "run_script");
        PyObject *result = (run && path && identifier && dataDir && port && arguments)
            ? PyObject_CallFunctionObjArgs(run, path, identifier, dataDir, port, arguments, NULL) : NULL;
        Py_XDECREF(run); Py_XDECREF(path); Py_XDECREF(identifier); Py_XDECREF(dataDir); Py_XDECREF(port); Py_XDECREF(arguments);
        NSError *failure = nil;
        if (result) { Py_DECREF(result); emitLogForIdentifier(task.identifier, @"Python 服务入口已返回；宿主继续跟踪该服务的后台任务"); }
        else {
            PyObject *raised = PyErr_GetRaisedException();
            if (raised) { PyObject *text = PyObject_Str(raised); const char *utf8 = text ? PyUnicode_AsUTF8(text) : NULL; NSString *message = utf8 ? [NSString stringWithUTF8String:utf8] : @"Python 插件启动失败"; if (message.length > 1024) message = [message substringToIndex:1024]; failure = [NSError errorWithDomain:@"PyHost" code:12 userInfo:@{NSLocalizedDescriptionKey:message}]; Py_XDECREF(text); PyErr_DisplayException(raised); Py_DECREF(raised); }
            emitLogForIdentifier(task.identifier, @"Python 插件异常退出（详见该服务日志）");
        }
        PyErr_Clear();
        PyObject *idleFunction = PyObject_GetAttrString(gServiceRuntime, "is_idle");
        PyObject *serviceID = PyUnicode_FromString(task.identifier.UTF8String);
        PyObject *idle = idleFunction && serviceID ? PyObject_CallFunctionObjArgs(idleFunction, serviceID, NULL) : NULL;
        BOOL clean = idle && PyObject_IsTrue(idle) > 0;
        Py_XDECREF(idleFunction); Py_XDECREF(serviceID); Py_XDECREF(idle); PyErr_Clear();
        if (initialize) PyEval_SaveThread(); else PyGILState_Release(gil);
        recordPythonBreadcrumb(task, clean ? @"script_returned_idle" : @"background_work_active");
        taskFinished(task, !clean, failure);
        return NULL;
    }
}
#endif

+ (BOOL)startWithScript:(NSString *)scriptName port:(NSInteger)port dataDir:(NSString *)dataDir error:(NSError **)error {
    return [self startScriptAtPath:[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:scriptName] identifier:scriptName port:port dataDir:dataDir arguments:nil error:error];
}
+ (BOOL)startScriptAtPath:(NSString *)path port:(NSInteger)port dataDir:(NSString *)dataDir arguments:(NSArray<NSString *> *)arguments error:(NSError **)error {
    return [self startScriptAtPath:path identifier:path.lastPathComponent port:port dataDir:dataDir arguments:arguments error:error];
}
+ (BOOL)startScriptAtPath:(NSString *)path identifier:(NSString *)identifier port:(NSInteger)port dataDir:(NSString *)dataDir arguments:(NSArray<NSString *> *)arguments error:(NSError **)error {
    ensureMaps();
    [HostRuntimeLifecycleCoordinator.shared noteRuntimeActivity:HostRuntimeKindPython];
    if (!identifier.length || !path.length || !dataDir.length) { if (error) *error = [NSError errorWithDomain:@"PyHost" code:2 userInfo:@{NSLocalizedDescriptionKey:@"服务 ID、脚本路径和数据目录不能为空。"}]; return NO; }
#if !PYHOST_AVAILABLE
    if (error) *error = [NSError errorWithDomain:@"PyHost" code:3 userInfo:@{NSLocalizedDescriptionKey:@"此构建未包含 CPython 运行时；插件未启动。"}]; return NO;
#else
    (void)gPyHostControlToken();
    NSString *res = NSBundle.mainBundle.resourcePath, *home = [res stringByAppendingPathComponent:@"python"];
    NSString *stdlib = [home stringByAppendingPathComponent:@"lib/python3.13"], *dynload = [stdlib stringByAppendingPathComponent:@"lib-dynload"];
    BOOL runtimeOK = [NSFileManager.defaultManager fileExistsAtPath:path] && [NSFileManager.defaultManager fileExistsAtPath:stdlib] && [NSFileManager.defaultManager fileExistsAtPath:dynload] && [NSFileManager.defaultManager fileExistsAtPath:[home stringByAppendingPathComponent:@"ssl/cert.pem"]] && [NSFileManager.defaultManager fileExistsAtPath:[res stringByAppendingPathComponent:@"host_service_runtime.py"]];
    NSArray *extensions = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dynload error:nil] ?: @[];
    for (NSString *module in @[@"_ssl", @"_socket", @"_hashlib", @"select", @"_struct"]) { BOOL found = NO; for (NSString *file in extensions) if ([file hasPrefix:[module stringByAppendingString:@"."]] && ([file hasSuffix:@".fwork"] || [file hasSuffix:@".so"])) { found = YES; break; } if (!found) runtimeOK = NO; }
    if (!runtimeOK) { if (error) *error = [NSError errorWithDomain:@"PyHost" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Python 运行时不完整：需要插件脚本、python 标准库、设备扩展模块以及 SSL 证书。"}]; return NO; }
    NSError *directoryError = nil;
    if (![NSFileManager.defaultManager createDirectoryAtPath:dataDir withIntermediateDirectories:YES attributes:nil error:&directoryError]) { if (error) *error = directoryError; return NO; }
    PyHostTask *task = [PyHostTask new]; task.identifier = identifier; task.scriptPath = path; task.pythonHome = home; task.dataDir = dataDir; task.port = port; task.arguments = arguments.copy ?: @[];
    pthread_mutex_lock(&gLock);
    if(gInterpreterFailure){NSError *failure=gInterpreterFailure;pthread_mutex_unlock(&gLock);if(error)*error=failure;return NO;}
    PyHostTask *previous = gTasks[identifier];
    if (previous && (previous.running || !previous.threadExited)) { pthread_mutex_unlock(&gLock); if (error) *error = [NSError errorWithDomain:@"PyHost" code:4 userInfo:@{NSLocalizedDescriptionKey:@"该服务已经运行或正在启停。"}]; return NO; }
    if (previous) [gTasks removeObjectForKey:identifier];
    [gTaskFailures removeObjectForKey:identifier];
    task.initializesInterpreter = !gInterpreterReady && !gInterpreterInitializing;
    if (task.initializesInterpreter) gInterpreterInitializing = YES;
    gStartedOnce = YES; gTasks[identifier] = task;
    void *threadContext = (__bridge_retained void *)task;
    pthread_t thread;
    int rc = pthread_create(&thread, NULL, pyThread, threadContext);
    if (rc != 0) { __unused id releasedContext = (__bridge_transfer id)threadContext; if (task.initializesInterpreter) { gInterpreterInitializing = NO; pthread_cond_broadcast(&gCondition); } [gTasks removeObjectForKey:identifier]; pthread_mutex_unlock(&gLock); if (error) *error = [NSError errorWithDomain:@"PyHost" code:5 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"无法创建 Python 线程 (%d)", rc]}]; return NO; }
    task.thread=thread;
    pthread_detach(thread); pthread_mutex_unlock(&gLock); notifyRuntimeStateChanged(); return YES;
#endif
}

+ (BOOL)stopServiceIdentifier:(NSString *)identifier error:(NSError **)error {
    if (!identifier.length) { if (error) *error = [NSError errorWithDomain:@"PyHost" code:13 userInfo:@{NSLocalizedDescriptionKey:@"服务 ID 不能为空。"}]; return NO; }
    ensureMaps();
#if !PYHOST_AVAILABLE
    if (![NodePluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:error]) return NO;
    return [JSPluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:error];
#else
    pthread_mutex_lock(&gLock); PyHostTask *task = gTasks[identifier];
    if (!task) { pthread_mutex_unlock(&gLock); if (![NodePluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:error]) return NO;if(![JSPluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:error])return NO;pthread_mutex_lock(&gLock);[gTaskFailures removeObjectForKey:identifier];pthread_mutex_unlock(&gLock);notifyRuntimeStateChanged();return YES; }
    task.stopping = YES;
    for (NSUInteger wait = 0; !task.sessionReady && !task.threadExited && wait < 500; wait++) {
#if defined(__APPLE__)
        struct timespec relWait = { .tv_sec = 0, .tv_nsec = 10000000 };
        pthread_cond_timedwait_relative_np(&gCondition, &gLock, &relWait);
#else
        struct timespec deadline; clock_gettime(CLOCK_REALTIME, &deadline); deadline.tv_nsec += 10000000; if (deadline.tv_nsec >= 1000000000) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000; } pthread_cond_timedwait(&gCondition, &gLock, &deadline);
#endif
    }
    BOOL exited = task.threadExited, ready = task.sessionReady; pthread_mutex_unlock(&gLock);
    if (exited && !task.running) { clearPythonBreadcrumb(task); NSError *failure=nil;if(![JSPluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:&failure]||![NodePluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:&failure]){if(error)*error=failure;return NO;}pthread_mutex_lock(&gLock);[gTaskFailures removeObjectForKey:identifier];pthread_mutex_unlock(&gLock);notifyRuntimeStateChanged();return YES; }
    if (!ready) { if (error) *error = task.error ?: [NSError errorWithDomain:@"PyHost" code:7 userInfo:@{NSLocalizedDescriptionKey:@"Python 初始化尚未完成，请稍后停止。"}]; return NO; }
    PyGILState_STATE gil = PyGILState_Ensure();
    PyObject *result = gServiceRuntime ? PyObject_CallMethod(gServiceRuntime, "stop_session", "sd", identifier.UTF8String, 5.0) : NULL;
    BOOL stopped = result && PyObject_IsTrue(result) > 0; Py_XDECREF(result);
    NSString *message = @"服务管理器尚未就绪，请稍后重试。";
    if (!stopped && gServiceRuntime) { PyObject *detail = PyObject_CallMethod(gServiceRuntime, "last_error", "s", identifier.UTF8String); const char *utf8 = detail && PyUnicode_Check(detail) ? PyUnicode_AsUTF8(detail) : NULL; if (utf8 && *utf8) message = [NSString stringWithUTF8String:utf8]; Py_XDECREF(detail); }
    PyErr_Clear(); PyGILState_Release(gil);
    if (!stopped) { if (error) *error = [NSError errorWithDomain:@"PyHost" code:6 userInfo:@{NSLocalizedDescriptionKey:message}]; pthread_mutex_lock(&gLock); task.stopping = NO; pthread_mutex_unlock(&gLock); return NO; }
    for (NSUInteger attempt = 0; attempt < 500; attempt++) {
        pthread_mutex_lock(&gLock);
        if (!task.threadExited) {
#if defined(__APPLE__)
            struct timespec relWait = { .tv_sec = 0, .tv_nsec = 10000000 };
            pthread_cond_timedwait_relative_np(&gCondition, &gLock, &relWait);
#endif
        }
        exited = task.threadExited;
        if (exited) { task.running = NO; task.stopping = NO; [gTasks removeObjectForKey:identifier]; }
        pthread_mutex_unlock(&gLock);
        if (exited) { clearPythonBreadcrumb(task); NSError *failure=nil;if(![JSPluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:&failure]||![NodePluginRuntime.shared stopSessionsForServiceIdentifier:identifier error:&failure]){if(error)*error=failure;return NO;}notifyRuntimeStateChanged(); return YES; }
#if !defined(__APPLE__)
        [NSThread sleepForTimeInterval:.01];
#endif
    }
    if (error) *error = [NSError errorWithDomain:@"PyHost" code:9 userInfo:@{NSLocalizedDescriptionKey:@"服务线程正在结束，请稍后重试。"}]; return NO;
#endif
}
+ (BOOL)stopWithError:(NSError **)error {
    NSMutableArray *identifiers = [self.runningServiceIdentifiers mutableCopy];
    for(NSString *identifier in NodePluginRuntime.shared.managedServiceIdentifiers)if(![identifiers containsObject:identifier])[identifiers addObject:identifier];
    for(NSString *identifier in JSPluginRuntime.shared.managedServiceIdentifiers)if(![identifiers containsObject:identifier])[identifiers addObject:identifier];
    BOOL success = YES; NSError *first = nil;
    for (NSString *identifier in identifiers) { NSError *failure = nil; if (![self stopServiceIdentifier:identifier error:&failure]) { success = NO; if (!first) first = failure; } }
    if (!success && error) *error = first; return success;
}
+ (void)stop { NSError *error = nil; if (![self stopWithError:&error] && error) emitLog(error.localizedDescription); }
+ (void)refreshListenersAfterForeground {
    [NodePluginRuntime.shared refreshListenersAfterForeground];
#if PYHOST_AVAILABLE
    static dispatch_queue_t fgQueue;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fgQueue = dispatch_queue_create("com.cctvhost.pyhost.foreground", DISPATCH_QUEUE_SERIAL);
    });
    dispatch_block_t work = ^{
        pthread_mutex_lock(&gLock);
        BOOL ready = gInterpreterReady && gServiceRuntime != NULL;
        pthread_mutex_unlock(&gLock);
        if (!ready) return;
        PyGILState_STATE gil = PyGILState_Ensure();
        if (gServiceRuntime) {
            PyObject *rebind = PyObject_CallMethod(gServiceRuntime, "rebind_active_listeners", NULL);
            Py_XDECREF(rebind);
        }
        PyErr_Clear();
        PyGILState_Release(gil);
    };
    if (NSThread.isMainThread) dispatch_async(fgQueue, work);
    else work();
#endif
}

@end
