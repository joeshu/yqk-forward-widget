#import "HostSyncRequest.h"
#import "HostRedirectHeaders.h"
#import "HostPublicDestination.h"

BOOL HostURLIsPublicDestination(NSURL *target) {
    return HostURLIsPublicDestinationInline(target);
}

static BOOL HostSyncRequestDestinationAllowed(NSURL *target, NSURLSessionConfiguration *configuration) {
#ifdef CCTV_ALLOW_TEST_LOOPBACK
    if (configuration.protocolClasses.count > 0) {
        NSString *scheme = target.scheme.lowercaseString ?: @"";
        if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) return NO;
        if (target.user.length || target.password.length) return NO;
        NSString *host = HostNormalizedURLHost(target);
        if (!host.length || [host hasSuffix:@".local"] || [host hasSuffix:@".internal"]) return NO;
        return YES;
    }
#else
    (void)configuration;
#endif
    return HostURLIsPublicDestination(target);
}

@interface HostSyncRequest () <NSURLSessionDataDelegate>
@property(nonatomic, strong) NSURLSession *session;
@property(nonatomic, strong) NSMutableData *body;
@property(nonatomic, strong) NSHTTPURLResponse *response;
@property(nonatomic, strong) dispatch_semaphore_t done;
@property(nonatomic, copy) NSString *failure;
@property(nonatomic) BOOL finished;
@property(nonatomic) BOOL cancelled;
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic, strong) NSURLSessionConfiguration *configuration;
@end
@implementation HostSyncRequest
- (instancetype)initWithConfiguration:(NSURLSessionConfiguration *)configuration {if((self=[super init]))_configuration=configuration.copy;return self;}
- (NSDictionary *)performRequest:(NSURLRequest *)request {
    NSTimeInterval budget=request.timeoutInterval<10 ? request.timeoutInterval : 12;
    if(NSThread.isMainThread)return @{@"error":@"同步 JS 请求须从后台调用"};
    if(!HostSyncRequestDestinationAllowed(request.URL, self.configuration))return @{@"error":@"禁止访问内网或保留地址"};
    @synchronized(self){
        if(self.cancelled)return @{@"error":@"请求已取消"};
        self.body=[NSMutableData data];self.done=dispatch_semaphore_create(0);
        NSURLSessionConfiguration *configuration=self.configuration.copy?:NSURLSessionConfiguration.ephemeralSessionConfiguration;
        configuration.URLCache=nil;configuration.HTTPCookieStorage=nil;configuration.timeoutIntervalForRequest=10;configuration.timeoutIntervalForResource=budget;
        NSOperationQueue *delegate=[NSOperationQueue new];delegate.maxConcurrentOperationCount=1;
        self.session=[NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:delegate];
        [[self.session dataTaskWithRequest:request] resume];
    }
    if(dispatch_semaphore_wait(self.done,dispatch_time(DISPATCH_TIME_NOW,(int64_t)((budget+0.25)*NSEC_PER_SEC)))!=0){@synchronized(self){if(!self.failure.length)self.failure=@"同步 JS 请求超时";}[self cancel];}
    @synchronized(self){
        [self.session invalidateAndCancel];self.session=nil;
        if(self.failure.length)return @{@"error":self.failure};
        NSStringEncoding encoding=NSUTF8StringEncoding;NSString *charset=self.response.textEncodingName;
        if(charset.length){CFStringEncoding cf=CFStringConvertIANACharSetNameToEncoding((__bridge CFStringRef)charset);if(cf!=kCFStringEncodingInvalidId)encoding=CFStringConvertEncodingToNSStringEncoding(cf);}
        NSString *text=[[NSString alloc] initWithData:self.body encoding:encoding]?:[[NSString alloc] initWithData:self.body encoding:NSUTF8StringEncoding]?:@"";
        return @{@"code":@(self.response.statusCode),@"status":@(self.response.statusCode),@"url":self.response.URL.absoluteString?:@"",@"headers":self.response.allHeaderFields?:@{},@"content":text,@"base64":[self.body base64EncodedStringWithOptions:0]};
    }
}
- (void)finish:(NSString *)failure {
    @synchronized(self){if(self.finished)return;self.finished=YES;if(failure.length&&!self.failure.length)self.failure=failure;if(self.done)dispatch_semaphore_signal(self.done);}
}
- (void)cancel {
    @synchronized(self){self.cancelled=YES;[self.session invalidateAndCancel];[self finish:@"请求已取消"];}
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completion {
    BOOL valid=[response isKindOfClass:NSHTTPURLResponse.class] && response.expectedContentLength<=2*1024*1024;
    if(valid){@synchronized(self){self.response=(id)response;}}completion(valid?NSURLSessionResponseAllow:NSURLSessionResponseCancel);if(!valid)[self finish:@"JS 响应无效或超过 2 MB"];
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    @synchronized(self){if(self.finished)return;if(self.body.length+data.length>2*1024*1024){[task cancel];[self finish:@"JS 响应超过 2 MB"];return;}[self.body appendData:data];}
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error { [self finish:error.localizedDescription]; }
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest *))completion {
    BOOL downgrade=[response.URL.scheme.lowercaseString isEqual:@"https"] && ![request.URL.scheme.lowercaseString isEqual:@"https"];
    BOOL allowed=(++self.redirectCount<=5) && [@[@"http",@"https"] containsObject:request.URL.scheme.lowercaseString] && request.URL.host.length && !request.URL.user.length && !request.URL.password.length && !downgrade && HostSyncRequestDestinationAllowed(request.URL, session.configuration ?: self.configuration);
    NSMutableURLRequest *redirect=[request mutableCopy];
    BOOL trusted=HostRedirectHeaders(@{@"X-CCTVHost-Origin-Probe":@"1"},response.URL,request.URL).count>0;
    NSString *method=redirect.HTTPMethod.uppercaseString?:@"GET";
    // A 307/308 may retain an authentication-bearing POST body. Header
    // filtering alone cannot make such a cross-origin redirect safe.
    if(!trusted && (![@[@"GET",@"HEAD"] containsObject:method] || redirect.HTTPBody.length || redirect.HTTPBodyStream))allowed=NO;
    NSDictionary<NSString *, NSString *> *filteredHeaders = HostRedirectHeaders(request.allHTTPHeaderFields?:@{},response.URL,request.URL);
    for (NSString *existingKey in redirect.allHTTPHeaderFields.allKeys) [redirect setValue:nil forHTTPHeaderField:existingKey];
    for (NSString *keptKey in filteredHeaders) [redirect setValue:filteredHeaders[keptKey] forHTTPHeaderField:keptKey];
    completion(allowed?redirect:nil);
}
@end

@interface HostBoundedResponse : NSObject <NSURLSessionDataDelegate>
@property(nonatomic) NSUInteger maximumBytes;
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic,strong) NSMutableData *body;
@property(nonatomic,strong) NSError *limitError;
@property(nonatomic,copy) void (^completion)(NSData *, NSURLResponse *, NSError *);
@end

@implementation HostBoundedResponse
- (void)setLimitReached {
    self.limitError=[NSError errorWithDomain:@"CCTVHost.ResponseLimit" code:1
        userInfo:@{NSLocalizedDescriptionKey:@"下载内容超过大小上限"}];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSURL *target=request.URL;
    NSString *scheme=target.scheme.lowercaseString?:@"";
    NSString *sourceScheme=response.URL.scheme.lowercaseString?:@"";
    BOOL downgrade=[sourceScheme isEqual:@"https"]&&![scheme isEqual:@"https"];
    NSString *sourceHost=[[response.URL.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]]?:@"";
    NSString *targetHost=[[target.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]]?:@"";
    BOOL sourceLoopback=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:sourceHost];
    BOOL targetLoopback=[@[@"127.0.0.1",@"localhost",@"::1"] containsObject:targetHost];
    BOOL destOK=sourceLoopback ? (targetLoopback || HostURLIsPublicDestination(target)) : HostURLIsPublicDestination(target);
    BOOL allowed=(++self.redirectCount<=5)&&([scheme isEqual:@"http"]||[scheme isEqual:@"https"])&&target.host.length>0&&!target.user.length&&!target.password.length&&!downgrade&&destOK;
    if(!allowed){completionHandler(nil);return;}
    NSMutableURLRequest *redirect=[request mutableCopy];
    BOOL trusted=HostRedirectHeaders(@{@"X-CCTVHost-Origin-Probe":@"1"},response.URL,target).count>0;
    NSString *method=redirect.HTTPMethod.uppercaseString?:@"GET";
    if(!trusted && (![@[@"GET",@"HEAD"] containsObject:method] || redirect.HTTPBody.length || redirect.HTTPBodyStream)){completionHandler(nil);return;}
    NSDictionary<NSString *,NSString *> *filteredHeaders=HostRedirectHeaders(request.allHTTPHeaderFields?:@{},response.URL,target);
    for(NSString *existingKey in redirect.allHTTPHeaderFields.allKeys)[redirect setValue:nil forHTTPHeaderField:existingKey];
    for(NSString *keptKey in filteredHeaders)[redirect setValue:filteredHeaders[keptKey] forHTTPHeaderField:keptKey];
    if(!targetLoopback)[redirect setValue:nil forHTTPHeaderField:@"X-CCTVHost-Token"];
    completionHandler(redirect);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task
 didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))handler {
    BOOL oversized=response.expectedContentLength>0 && (unsigned long long)response.expectedContentLength>self.maximumBytes;
    if(oversized)[self setLimitReached];
    handler(oversized?NSURLSessionResponseCancel:NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    if(self.limitError)return;
    if(data.length>self.maximumBytes-self.body.length){
        [self setLimitReached];
        [task cancel];
        return;
    }
    [self.body appendData:data];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    NSError *failure=self.limitError?:error;
    self.completion(failure?nil:self.body,task.response,failure);
    [session finishTasksAndInvalidate];
}
@end

NSURLSessionDataTask *HostBoundedDataTask(NSURLRequest *request, NSUInteger maximumBytes,
                                         void (^completion)(NSData *, NSURLResponse *, NSError *)) {
    NSURL *url=request.URL;
    NSString *scheme=url.scheme.lowercaseString?:@"";
    if(!url||!url.host.length||url.user.length||url.password.length||(![scheme isEqualToString:@"http"]&&![scheme isEqualToString:@"https"])){
        NSError *err=[NSError errorWithDomain:@"CCTVHost.InvalidURL" code:1 userInfo:@{NSLocalizedDescriptionKey:@"无效的 HTTP/HTTPS 地址"}];
        if(completion)dispatch_async(dispatch_get_main_queue(),^{completion(nil,nil,err);});
        return nil;
    }
    HostBoundedResponse *delegate=[HostBoundedResponse new];
    delegate.maximumBytes=maximumBytes;
    delegate.body=[NSMutableData data];
    delegate.completion=completion;
    NSURLSession *session=[NSURLSession sessionWithConfiguration:NSURLSessionConfiguration.ephemeralSessionConfiguration
                                                       delegate:delegate delegateQueue:nil];
    return [session dataTaskWithRequest:request];
}
