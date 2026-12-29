#import "HostChannelSpeedTester.h"
#import "HostMemoryBudgetCoordinator.h"
#import "HostPublicDestination.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

static BOOL HostSpeedTesterIsLoopbackURL(NSURL *url) {
    return HostURLIsLoopback(url);
}

static NSString *HostSpeedTesterControlToken(void) {
    typedef NSString *(*TokenFn)(void);
    static TokenFn fn = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fn = (TokenFn)dlsym(RTLD_DEFAULT, "PyHostControlToken");
    });
    NSString *tok = fn ? fn() : nil;
    if (!tok.length) tok = NSProcessInfo.processInfo.environment[@"CCTVHOST_CONTROL_TOKEN"];
    return tok.length ? tok : nil;
}

@interface HostChannelSpeedTester () <NSURLSessionDataDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pending;
@property (nonatomic, strong) NSMutableSet<NSURLSessionDataTask *> *activeTasks;
@property (nonatomic, strong) NSMapTable<NSURLSessionTask *, NSMutableDictionary *> *taskContexts;
@property (nonatomic, assign) NSUInteger totalCount;
@property (nonatomic, assign) NSUInteger completedCount;
@property (nonatomic, assign) NSUInteger reachableCount;
@property (nonatomic, copy, nullable) void (^progressHandler)(NSUInteger, NSUInteger, NSUInteger, NSString * _Nullable, BOOL, double);
@property (nonatomic, copy, nullable) void (^completionHandler)(NSUInteger, NSUInteger, BOOL);
- (void)pumpQueueForGeneration:(NSUInteger)gen;
- (void)probeItem:(NSDictionary *)item generation:(NSUInteger)gen;
@end

@interface HostSpeedTesterDelegateProxy : NSObject <NSURLSessionDataDelegate>
@property (nonatomic, weak) HostChannelSpeedTester *target;
@end

@implementation HostSpeedTesterDelegateProxy
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    HostChannelSpeedTester *target = self.target;
    if (!target) { completionHandler(nil); return; }
    [target URLSession:session task:task willPerformHTTPRedirection:response newRequest:request completionHandler:completionHandler];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    HostChannelSpeedTester *target = self.target;
    if (!target) { completionHandler(NSURLSessionResponseCancel); return; }
    [target URLSession:session dataTask:dataTask didReceiveResponse:response completionHandler:completionHandler];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    HostChannelSpeedTester *target = self.target;
    if (!target) return;
    [target URLSession:session task:task didCompleteWithError:error];
}
@end

@implementation HostChannelSpeedTester

- (instancetype)init {
    if ((self = [super init])) {
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.URLCache = nil;
        cfg.HTTPCookieStorage = nil;
        cfg.timeoutIntervalForRequest = 3.0;
        cfg.timeoutIntervalForResource = 3.5;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        HostSpeedTesterDelegateProxy *proxy = [HostSpeedTesterDelegateProxy new];
        proxy.target = self;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:proxy delegateQueue:NSOperationQueue.mainQueue];
        _pending = [NSMutableArray array];
        _activeTasks = [NSMutableSet set];
        _taskContexts = [NSMapTable strongToStrongObjectsMapTable];
    }
    return self;
}

- (void)dealloc {
    [self.session invalidateAndCancel];
}

- (NSUInteger)maxConcurrency {
    HostMemoryBudgetPressure pressure = [HostMemoryBudgetCoordinator.shared currentPressure];
    if (pressure == HostMemoryBudgetPressureCritical) return 1;
    if (pressure == HostMemoryBudgetPressureWarning) return 2;
    return 6;
}

- (void)startTestingChannels:(NSArray<NSDictionary *> *)channels
                  onProgress:(void (^)(NSUInteger, NSUInteger, NSUInteger, NSString * _Nullable, BOOL, double))onProgress
                onCompletion:(void (^)(NSUInteger, NSUInteger, BOOL))onCompletion {
    if (!NSThread.isMainThread) {
        NSArray *snapshot = [channels copy];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self startTestingChannels:snapshot onProgress:onProgress onCompletion:onCompletion];
        });
        return;
    }
    [self cancel];
    NSMutableArray<NSDictionary *> *valid = [NSMutableArray array];
    for (NSDictionary *ch in channels) {
        if (![ch isKindOfClass:NSDictionary.class]) continue;
        NSString *urlStr = [ch[@"remoteURL"] isKindOfClass:NSString.class] ? ch[@"remoteURL"] : @"";
        if (!urlStr.length && [ch[@"routes"] isKindOfClass:NSArray.class]) {
            NSDictionary *firstRoute = [ch[@"routes"] firstObject];
            if ([firstRoute isKindOfClass:NSDictionary.class] && [firstRoute[@"url"] isKindOfClass:NSString.class]) {
                urlStr = firstRoute[@"url"];
            }
        }
        if (urlStr.length && ([urlStr hasPrefix:@"http://"] || [urlStr hasPrefix:@"https://"])) {
            [valid addObject:@{@"id": [ch[@"id"] description] ?: @"", @"url": urlStr, @"headers": [ch[@"headers"] isKindOfClass:NSDictionary.class] ? ch[@"headers"] : @{}}];
        }
    }
    if (!valid.count) {
        if (onCompletion) dispatch_async(dispatch_get_main_queue(), ^{ onCompletion(0, 0, NO); });
        return;
    }
    self.generation++;
    self.running = YES;
    self.pending = valid;
    self.totalCount = valid.count;
    self.completedCount = 0;
    self.reachableCount = 0;
    self.progressHandler = onProgress;
    self.completionHandler = onCompletion;
    [self pumpQueueForGeneration:self.generation];
}

- (void)pumpQueueForGeneration:(NSUInteger)gen {
    if (!self.running || gen != self.generation) return;
    NSUInteger limit = [self maxConcurrency];
    while (self.activeTasks.count < limit && self.pending.count > 0) {
        NSDictionary *item = self.pending.firstObject;
        [self.pending removeObjectAtIndex:0];
        [self probeItem:item generation:gen];
    }
    if (self.activeTasks.count == 0 && self.pending.count == 0) {
        self.running = NO;
        void (^done)(NSUInteger, NSUInteger, BOOL) = self.completionHandler;
        NSUInteger total = self.totalCount, ok = self.reachableCount;
        self.progressHandler = nil;
        self.completionHandler = nil;
        if (done) done(total, ok, NO);
    }
}

- (void)probeItem:(NSDictionary *)item generation:(NSUInteger)gen {
    NSString *cid = item[@"id"] ?: @"";
    NSURL *url = [NSURL URLWithString:item[@"url"] ?: @""];
    if (!url) {
        self.completedCount++;
        if (self.progressHandler) self.progressHandler(self.completedCount, self.totalCount, self.reachableCount, cid, NO, 0);
        return;
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
    req.HTTPMethod = @"GET";
    [req setValue:@"bytes=0-0" forHTTPHeaderField:@"Range"];
    NSCharacterSet *crlf = [NSCharacterSet characterSetWithCharactersInString:@"\r\n"];
    NSDictionary *headers = [item[@"headers"] isKindOfClass:NSDictionary.class] ? item[@"headers"] : @{};
    for (NSString *k in headers) {
        NSString *v = headers[k];
        if ([k isKindOfClass:NSString.class] && [v isKindOfClass:NSString.class] &&
            [k rangeOfCharacterFromSet:crlf].location == NSNotFound &&
            [v rangeOfCharacterFromSet:crlf].location == NSNotFound) {
            [req setValue:v forHTTPHeaderField:k];
        }
    }
    if (HostSpeedTesterIsLoopbackURL(url)) {
        NSString *tok = HostSpeedTesterControlToken();
        if (tok.length) [req setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];
    }
    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:req];
    if (!task) {
        self.completedCount++;
        if (self.progressHandler) self.progressHandler(self.completedCount, self.totalCount, self.reachableCount, cid, NO, 0);
        return;
    }
    NSMutableDictionary *ctx = [@{
        @"gen": @(gen),
        @"cid": cid,
        @"started": @(CACurrentMediaTime()),
        @"redirects": @0,
        @"status": @0,
        @"headersReceived": @NO,
        @"elapsedMs": @0.0
    } mutableCopy];
    [self.taskContexts setObject:ctx forKey:task];
    [self.activeTasks addObject:task];
    [task resume];
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    (void)session;
    NSMutableDictionary *ctx = [self.taskContexts objectForKey:task];
    if (!ctx || !self.running || [ctx[@"gen"] unsignedIntegerValue] != self.generation) {
        completionHandler(nil);
        return;
    }
    NSUInteger redirects = [ctx[@"redirects"] unsignedIntegerValue] + 1;
    ctx[@"redirects"] = @(redirects);
    NSURL *sourceURL = response.URL ?: task.originalRequest.URL;
    NSURL *target = request.URL;
    NSString *scheme = target.scheme.lowercaseString ?: @"";
    NSString *sourceScheme = sourceURL.scheme.lowercaseString ?: @"";
    BOOL fromLoopback = HostSpeedTesterIsLoopbackURL(sourceURL);
    BOOL toLoopback = HostSpeedTesterIsLoopbackURL(target);
    BOOL downgrade = [sourceScheme isEqual:@"https"] && ![scheme isEqual:@"https"];
    BOOL allowed = (redirects <= 5) && ([scheme isEqual:@"http"] || [scheme isEqual:@"https"]) &&
                   target.host.length > 0 && !target.user.length && !target.password.length && !downgrade &&
                   !(!fromLoopback && toLoopback);
    if (!allowed) {
        completionHandler(nil);
        return;
    }
    NSMutableURLRequest *safe = [request mutableCopy];
    if (fromLoopback && toLoopback) {
        NSString *tok = HostSpeedTesterControlToken();
        if (tok.length) [safe setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];
        completionHandler(safe);
        return;
    }
    [safe setValue:nil forHTTPHeaderField:@"X-CCTVHost-Token"];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        completionHandler(HostURLIsPublicDestinationInline(target) ? safe : nil);
    });
}

- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)dataTask didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    (void)session;
    NSMutableDictionary *ctx = [self.taskContexts objectForKey:dataTask];
    if (ctx) {
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        double started = [ctx[@"started"] doubleValue];
        ctx[@"status"] = @(status);
        ctx[@"headersReceived"] = @YES;
        ctx[@"elapsedMs"] = @(MAX(1.0, (CACurrentMediaTime() - started) * 1000.0));
    }
    completionHandler(NSURLSessionResponseCancel);
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    (void)session;
    NSMutableDictionary *ctx = [self.taskContexts objectForKey:task];
    [self.taskContexts removeObjectForKey:task];
    if ([task isKindOfClass:NSURLSessionDataTask.class]) {
        [self.activeTasks removeObject:(NSURLSessionDataTask *)task];
    }
    if (!ctx || !self.running || [ctx[@"gen"] unsignedIntegerValue] != self.generation) return;
    NSUInteger gen = [ctx[@"gen"] unsignedIntegerValue];
    NSString *cid = ctx[@"cid"] ?: @"";
    BOOL headersReceived = [ctx[@"headersReceived"] boolValue];
    NSInteger status = [ctx[@"status"] integerValue];
    double elapsedMs = [ctx[@"elapsedMs"] doubleValue];
    BOOL cancelledAfterHeaders = headersReceived && error && [error.domain isEqualToString:NSURLErrorDomain] && error.code == NSURLErrorCancelled;
    BOOL ok = headersReceived && status >= 200 && status < 400 && (!error || cancelledAfterHeaders);
    self.completedCount++;
    if (ok) self.reachableCount++;
    if (self.progressHandler) self.progressHandler(self.completedCount, self.totalCount, self.reachableCount, cid, ok, ok ? elapsedMs : 0);
    [self pumpQueueForGeneration:gen];
}

- (void)cancel {
    if (!NSThread.isMainThread) {
        dispatch_async(dispatch_get_main_queue(), ^{ [self cancel]; });
        return;
    }
    if (!self.running && !self.activeTasks.count) return;
    self.generation++;
    self.running = NO;
    for (NSURLSessionDataTask *t in self.activeTasks.copy) {
        [t cancel];
    }
    [self.activeTasks removeAllObjects];
    [self.taskContexts removeAllObjects];
    [self.pending removeAllObjects];
    void (^done)(NSUInteger, NSUInteger, BOOL) = self.completionHandler;
    NSUInteger total = self.totalCount, ok = self.reachableCount;
    self.progressHandler = nil;
    self.completionHandler = nil;
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(total, ok, YES); });
}

@end
