#import "MediaPlaybackSniffFetch.h"
#import "MediaPlaybackHeaders.h"
#import "HostPublicDestination.h"

static const NSUInteger MediaPlaybackSniffMaximumBytes=2*1024*1024;

@interface MediaPlaybackSniffFetch () <NSURLSessionDataDelegate,NSURLSessionTaskDelegate>
@property(nonatomic,strong) NSURLSession *session;
@property(nonatomic,strong) NSURLSessionDataTask *task;
@property(nonatomic,strong) NSMutableData *body;
@property(nonatomic,strong,nullable) NSURLResponse *response;
@property(nonatomic,copy) void (^completion)(NSData *,NSURLResponse *,NSError *);
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic) NSUInteger requestGeneration;
@property(nonatomic) BOOL finished;
- (void)finishWithError:(nullable NSError *)error;
@end

@implementation MediaPlaybackSniffFetch
- (void)startWithRequest:(NSURLRequest *)request completion:(void (^)(NSData *,NSURLResponse *,NSError *))completion {
    NSAssert(NSThread.isMainThread,@"Media page sniffing starts on the main thread");
    if(self.session||self.task)[self cancel];
    NSUInteger gen=0;
    @synchronized(self){self.requestGeneration++;gen=self.requestGeneration;self.finished=NO;self.redirectCount=0;self.response=nil;}
    self.completion=completion;self.body=[NSMutableData data];
    NSMutableURLRequest *safe=[request mutableCopy];safe.HTTPShouldHandleCookies=NO;safe.timeoutInterval=3.5;
    NSURL *targetURL=safe.URL;
    __weak typeof(self) weakSelf=self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
        BOOL allowed=HostURLIsPublicDestinationInline(targetURL);
        dispatch_async(dispatch_get_main_queue(),^{
            MediaPlaybackSniffFetch *owner=weakSelf;
            if(!owner)return;
            @synchronized(owner){if(owner.finished||owner.requestGeneration!=gen)return;}
            if(!allowed){
                [owner finishWithError:[NSError errorWithDomain:@"MediaPlaybackSniffFetch" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Media page URL was rejected"}]];
                return;
            }
            NSURLSessionConfiguration *configuration=NSURLSessionConfiguration.ephemeralSessionConfiguration;
            configuration.timeoutIntervalForRequest=3.5;configuration.timeoutIntervalForResource=8.0;
            configuration.HTTPMaximumConnectionsPerHost=1;configuration.URLCache=nil;configuration.HTTPCookieStorage=nil;configuration.HTTPShouldSetCookies=NO;
            owner.session=[NSURLSession sessionWithConfiguration:configuration delegate:owner delegateQueue:nil];
            owner.task=[owner.session dataTaskWithRequest:safe];[owner.task resume];
        });
    });
}
- (void)dealloc {[self cancel];}
- (void)cancel {
    NSURLSessionDataTask *task=nil;NSURLSession *session=nil;
    @synchronized(self){
        self.requestGeneration++;
        if(self.finished)return;self.finished=YES;
        task=self.task;session=self.session;
        self.completion=nil;self.task=nil;self.session=nil;self.response=nil;self.body=nil;
    }
    [task cancel];[session invalidateAndCancel];
}
- (BOOL)isDirectMediaResponse:(NSURLResponse *)response {
    NSString *mime=response.MIMEType.lowercaseString?:@"";
    return [mime hasPrefix:@"video/"]||[mime hasPrefix:@"audio/"]||[mime containsString:@"mpegurl"]||[mime containsString:@"dash+xml"];
}
- (void)finishWithError:(NSError *)error {
    NSData *data=nil;NSURLResponse *response=nil;
    void (^completion)(NSData *,NSURLResponse *,NSError *)=nil;
    NSURLSession *session=nil;
    @synchronized(self){
        if(self.finished)return;self.finished=YES;
        data=[self.body copy]?:[NSData data];response=self.response;
        completion=self.completion;self.completion=nil;
        session=self.session;self.session=nil;self.task=nil;self.body=nil;
    }
    [session finishTasksAndInvalidate];
    if(completion)dispatch_async(dispatch_get_main_queue(),^{completion(data,response,error);});
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    @synchronized(self){if(self.finished){completionHandler(NSURLSessionResponseCancel);return;}self.response=response;}
    NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse *)response statusCode]:0;
    if(status<200||status>=300){completionHandler(NSURLSessionResponseCancel);[self finishWithError:[NSError errorWithDomain:@"MediaPlaybackSniffFetch" code:1 userInfo:@{NSLocalizedDescriptionKey:@"Media page returned an unsuccessful HTTP status"}]];return;}
    if([self isDirectMediaResponse:response]){completionHandler(NSURLSessionResponseCancel);[self finishWithError:nil];return;}
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    BOOL exceeded=NO;
    @synchronized(self){
        if(self.finished||!self.body)return;
        if(data.length>MediaPlaybackSniffMaximumBytes-self.body.length)exceeded=YES;
        else[self.body appendData:data];
    }
    if(exceeded){[task cancel];[self finishWithError:[NSError errorWithDomain:@"MediaPlaybackSniffFetch" code:2 userInfo:@{NSLocalizedDescriptionKey:@"Media page exceeded the 2 MiB extraction limit"}]];}
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSURL *from=response.URL,*to=request.URL;NSString *scheme=to.scheme.lowercaseString;
    BOOL tooManyRedirects=NO;
    @synchronized(self){self.redirectCount++;tooManyRedirects=(self.redirectCount>5);}
    if(tooManyRedirects||!to.host.length||(![scheme isEqual:@"http"]&&![scheme isEqual:@"https"])||([from.scheme.lowercaseString isEqual:@"https"]&&[scheme isEqual:@"http"])||!HostURLIsPublicDestinationInline(to)){
        completionHandler(nil);[self finishWithError:[NSError errorWithDomain:@"MediaPlaybackSniffFetch" code:3 userInfo:@{NSLocalizedDescriptionKey:@"Media page redirect was rejected"}]];return;
    }
    NSMutableURLRequest *safe=[request mutableCopy];
    NSDictionary<NSString *, NSString *> *scopedHeaders = MediaPlaybackHeadersScopedToURL(request.allHTTPHeaderFields?:@{},from,to);
    for (NSString *existingKey in safe.allHTTPHeaderFields.allKeys) [safe setValue:nil forHTTPHeaderField:existingKey];
    for (NSString *keptKey in scopedHeaders) [safe setValue:scopedHeaders[keptKey] forHTTPHeaderField:keptKey];
    safe.HTTPShouldHandleCookies=NO;
    completionHandler(safe);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    @synchronized(self){if(self.finished)return;}
    [self finishWithError:error];
}
@end
