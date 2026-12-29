#import "MediaKeyRequest.h"
#import "MediaPlaybackHeaders.h"
#import "HostPublicDestination.h"
@interface MediaKeyRequest ()
@property(nonatomic,strong) NSURLSession *session;
@property(nonatomic,strong) NSMutableData *data;
@property(nonatomic,copy) void (^completion)(NSData *,NSError *);
@property(nonatomic,strong) NSError *failure;
@property(nonatomic) NSUInteger redirects;
@property(nonatomic) BOOL started;
@property(nonatomic) BOOL cancelled;
@end
static BOOL MediaKeyURLIsValid(NSURL *url) {
    return url.host.length && !url.user.length && !url.password.length &&
        [@[@"http", @"https"] containsObject:url.scheme.lowercaseString];
}
static NSOperationQueue *MediaKeyRequestDelegateQueue(void) {
    static NSOperationQueue *queue = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        queue = [[NSOperationQueue alloc] init];
        queue.name = @"cctvhost.mediakey";
        queue.maxConcurrentOperationCount = 1;
        queue.qualityOfService = NSQualityOfServiceUserInitiated;
    });
    return queue;
}
@implementation MediaKeyRequest
- (void)loadURL:(NSURL *)url headers:(NSDictionary *)headers completion:(void (^)(NSData *,NSError *))completion {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{[self loadURL:url headers:headers completion:completion];});return;}
    if(self.started){if(completion)completion(nil,[NSError errorWithDomain:@"CCTVHostKey" code:4 userInfo:@{NSLocalizedDescriptionKey:@"密钥请求对象只能使用一次"}]);return;}
    self.started=YES;
    if(!MediaKeyURLIsValid(url)){if(completion)completion(nil,[NSError errorWithDomain:@"CCTVHostKey" code:3 userInfo:@{NSLocalizedDescriptionKey:@"密钥地址无效"}]);return;}
    self.completion=completion;self.data=[NSMutableData data];
    NSDictionary *sanitized=MediaPlaybackHeadersFromResult(@{@"headers":headers?:@{}});
    [MediaKeyRequestDelegateQueue() addOperationWithBlock:^{
        if(self.cancelled){
            void (^done)(NSData *,NSError *)=self.completion;self.completion=nil;
            if(done)dispatch_async(dispatch_get_main_queue(),^{ done(nil,[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]); });
            return;
        }
        if(!HostURLIsPublicDestinationInline(url)){
            void (^done)(NSData *,NSError *)=self.completion;self.completion=nil;
            if(done)dispatch_async(dispatch_get_main_queue(),^{ done(nil,[NSError errorWithDomain:@"CCTVHostKey" code:3 userInfo:@{NSLocalizedDescriptionKey:@"密钥地址被安全策略拒绝"}]); });
            return;
        }
        NSURLSessionConfiguration *config=NSURLSessionConfiguration.ephemeralSessionConfiguration;
        config.timeoutIntervalForRequest=6;config.timeoutIntervalForResource=8;config.HTTPCookieStorage=nil;
        self.session=[NSURLSession sessionWithConfiguration:config delegate:self delegateQueue:MediaKeyRequestDelegateQueue()];
        NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url];
        request.allHTTPHeaderFields=sanitized;
        request.HTTPShouldHandleCookies=NO;
        request.cachePolicy=NSURLRequestReloadIgnoringLocalCacheData;
        [[self.session dataTaskWithRequest:request] resume];
    }];
}
- (void)cancel {
    // Do not nil self.completion here: URLSession still calls didCompleteWithError for the cancelled task, and that is the only path that delivers the cancellation error to the caller. Nil-ing it leaves the caller waiting past its deadline.
    [MediaKeyRequestDelegateQueue() addOperationWithBlock:^{
        self.cancelled=YES;
        [self.session invalidateAndCancel];
        self.session=nil;
    }];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse *)response statusCode]:0;
    if(status<200||status>=300||response.expectedContentLength>4096){self.failure=[NSError errorWithDomain:@"CCTVHostKey" code:status?:1 userInfo:@{NSLocalizedDescriptionKey:@"密钥响应无效或超过 4 KiB"}];completion(NSURLSessionResponseCancel);}else completion(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if(self.data.length+data.length>4096){self.failure=[NSError errorWithDomain:@"CCTVHostKey" code:2 userInfo:@{NSLocalizedDescriptionKey:@"密钥响应超过 4 KiB"}];[task cancel];return;}[self.data appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completion {
    NSURL *from=response.URL,*to=request.URL;
    if(++self.redirects>5||!MediaKeyURLIsValid(to)||!HostURLIsPublicDestinationInline(to)||([from.scheme.lowercaseString isEqual:@"https"]&&![to.scheme.lowercaseString isEqual:@"https"])){self.failure=[NSError errorWithDomain:@"CCTVHostKey" code:3 userInfo:@{NSLocalizedDescriptionKey:@"密钥重定向被拒绝"}];completion(nil);return;}
    NSMutableURLRequest *safe=[request mutableCopy];
    NSDictionary *headers=MediaPlaybackHeadersScopedToURL(request.allHTTPHeaderFields?:@{},from,to);
    // Clear fields explicitly: replacing allHTTPHeaderFields on a redirected
    // CFNetwork request can retain fields inherited from the original request.
    for(NSString *name in safe.allHTTPHeaderFields.allKeys)[safe setValue:nil forHTTPHeaderField:name];
    for(NSString *name in headers)[safe setValue:headers[name] forHTTPHeaderField:name];
    safe.HTTPShouldHandleCookies=NO;
    completion(safe);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    void (^completion)(NSData *,NSError *)=self.completion;self.completion=nil;
    NSError *failure=self.failure?:error;
    NSData *payload=failure?nil:[self.data copy];
    [session finishTasksAndInvalidate];self.session=nil;self.data=nil;
    if(completion){
        dispatch_async(dispatch_get_main_queue(),^{ completion(payload,failure); });
    }
}
@end
