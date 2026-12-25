#import "HostChannelSpeedTester.h"
#import "HostMemoryBudgetCoordinator.h"
#import <QuartzCore/QuartzCore.h>

@interface HostChannelSpeedTester ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, assign, readwrite) BOOL running;
@property (nonatomic, assign) NSUInteger generation;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *pending;
@property (nonatomic, strong) NSMutableSet<NSURLSessionDataTask *> *activeTasks;
@property (nonatomic, assign) NSUInteger totalCount;
@property (nonatomic, assign) NSUInteger completedCount;
@property (nonatomic, assign) NSUInteger reachableCount;
@property (nonatomic, copy, nullable) void (^progressHandler)(NSUInteger, NSUInteger, NSUInteger, NSString * _Nullable, BOOL, double);
@property (nonatomic, copy, nullable) void (^completionHandler)(NSUInteger, NSUInteger, BOOL);
- (void)pumpQueueForGeneration:(NSUInteger)gen;
- (void)probeItem:(NSDictionary *)item generation:(NSUInteger)gen;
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
        _session = [NSURLSession sessionWithConfiguration:cfg];
        _pending = [NSMutableArray array];
        _activeTasks = [NSMutableSet set];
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
    NSDictionary *headers = [item[@"headers"] isKindOfClass:NSDictionary.class] ? item[@"headers"] : @{};
    for (NSString *k in headers) {
        if ([k isKindOfClass:NSString.class] && [headers[k] isKindOfClass:NSString.class]) {
            [req setValue:headers[k] forHTTPHeaderField:k];
        }
    }
    CFTimeInterval started = CACurrentMediaTime();
    __weak typeof(self) weakSelf = self;
    __block NSURLSessionDataTask *task = nil;
    task = [self.session dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        double elapsedMs = MAX(1.0, (CACurrentMediaTime() - started) * 1000.0);
        NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)response).statusCode : 0;
        BOOL ok = (error == nil && status >= 200 && status < 400);
        dispatch_async(dispatch_get_main_queue(), ^{
            HostChannelSpeedTester *s = weakSelf;
            if (!s || !s.running || s.generation != gen) return;
            if (task) [s.activeTasks removeObject:task];
            s.completedCount++;
            if (ok) s.reachableCount++;
            if (s.progressHandler) s.progressHandler(s.completedCount, s.totalCount, s.reachableCount, cid, ok, ok ? elapsedMs : 0);
            [s pumpQueueForGeneration:gen];
        });
    }];
    if (task) {
        [self.activeTasks addObject:task];
        [task resume];
    }
}

- (void)cancel {
    if (!self.running && !self.activeTasks.count) return;
    self.generation++;
    self.running = NO;
    for (NSURLSessionDataTask *t in self.activeTasks.copy) {
        [t cancel];
    }
    [self.activeTasks removeAllObjects];
    [self.pending removeAllObjects];
    void (^done)(NSUInteger, NSUInteger, BOOL) = self.completionHandler;
    NSUInteger total = self.totalCount, ok = self.reachableCount;
    self.progressHandler = nil;
    self.completionHandler = nil;
    if (done) dispatch_async(dispatch_get_main_queue(), ^{ done(total, ok, YES); });
}

@end
