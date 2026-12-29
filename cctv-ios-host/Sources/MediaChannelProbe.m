#import "MediaChannelProbe.h"
#import "MediaPlaybackHeaders.h"
#import "HostPublicDestination.h"
#import <QuartzCore/QuartzCore.h>
#include <dlfcn.h>

static BOOL MediaChannelProbeIsLoopbackURL(NSURL *url) {
    return HostURLIsLoopback(url);
}

static NSString *MediaChannelProbeControlToken(void) {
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

static const NSUInteger MediaChannelProbeByteLimit = 8192;
static const NSUInteger MediaChannelProbeSegmentByteLimit = 65536;

@interface MediaChannelProbe () <NSURLSessionDataDelegate, NSURLSessionTaskDelegate>
@property(nonatomic,strong) NSURL *credentialOrigin;
@property(nonatomic,strong) NSURLSession *session;
@property(nonatomic,strong) NSURLSessionDataTask *task;
@property(nonatomic,copy) void (^completion)(NSDictionary<NSString *,id> *);
@property(nonatomic,copy) NSDictionary<NSString *,NSString *> *customHeaders;
@property(nonatomic,strong) NSMutableData *buffer;
@property(nonatomic,copy) NSString *contentType;
@property(nonatomic,strong) NSURL *finalURL;
@property(nonatomic) CFTimeInterval startedAt;
@property(nonatomic) CFTimeInterval responseAt;
@property(nonatomic) NSUInteger byteCount;
@property(nonatomic) NSUInteger byteLimit;
@property(nonatomic) NSInteger statusCode;
@property(nonatomic) NSUInteger redirectCount;
@property(nonatomic) BOOL probingSegment;
@property(nonatomic) double manifestRequestMs;
@property(nonatomic) CFTimeInterval probeStart;
@property(nonatomic) CFTimeInterval firstByte;
@property(nonatomic) NSUInteger playlistDepth;
@property(nonatomic) BOOL invalidSample;
@property(nonatomic) BOOL finished;
- (void)startRequestForURL:(NSURL *)url rangeLimit:(NSUInteger)limit allowLoopback:(BOOL)allowLoopback;
- (void)finishWithError:(NSError *)error;
- (void)completeSample:(NSURLSessionTask *)task truncated:(BOOL)truncated;
@end

static NSURL *MediaChannelProbeExtractFirstHLSSegment(NSString *playlist, NSURL *baseURL) {
    if (!playlist.length || !baseURL) return nil;
    BOOL live=[playlist containsString:@"#EXT-X-MEDIA-SEQUENCE:"] && [playlist containsString:@"#EXTINF:"] &&
        ![playlist containsString:@"#EXT-X-ENDLIST"] && ![playlist containsString:@"#EXT-X-START:"] &&
        ![playlist containsString:@"#EXT-X-PLAYLIST-TYPE:"] && ![playlist containsString:@"#EXT-X-PART:"];
    NSMutableArray<NSURL *> *edge=[NSMutableArray arrayWithCapacity:3];
    __block BOOL gap=NO;
    __block NSURL *found = nil;
    [playlist enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if([trimmed isEqual:@"#EXT-X-GAP"])gap=YES;
        if (!trimmed.length || [trimmed hasPrefix:@"#"]) return;
        if(gap){gap=NO;return;}
        NSURL *resolved = [NSURL URLWithString:trimmed relativeToURL:baseURL].absoluteURL;
        NSString *scheme = resolved.scheme.lowercaseString;
        if (resolved.host.length && ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"])) {
            if(live){
                if(edge.count==3)[edge removeObjectAtIndex:0];
                [edge addObject:resolved];
                return;
            }
            found = resolved;
            *stop = YES;
        }
    }];
    return edge.firstObject ?: found;
}

@implementation MediaChannelProbe
- (void)startWithURL:(NSURL *)url completion:(void (^)(NSDictionary<NSString *,id> *))completion {
    [self startWithURL:url headers:nil completion:completion];
}

- (void)startWithURL:(NSURL *)url headers:(NSDictionary<NSString *,NSString *> *)headers completion:(void (^)(NSDictionary<NSString *,id> *))completion {
    NSAssert(NSThread.isMainThread, @"Channel probes are started on the main thread");
    NSString *scheme=url.scheme.lowercaseString;
    if(!url.host.length||(![scheme isEqual:@"http"]&&![scheme isEqual:@"https"])){
        if(completion)completion(@{@"ok":@NO,@"status":@0,@"requestMs":@0,@"sampleBytes":@0,@"sampleKBps":@0});
        return;
    }
    self.completion=completion;
    self.customHeaders=headers.count?MediaPlaybackHeadersFromResult(@{@"headers":headers}):@{};
    self.buffer=[NSMutableData data];
    self.byteLimit=MediaChannelProbeByteLimit;
    self.probingSegment=NO;
    self.probeStart=self.startedAt=CACurrentMediaTime();
    NSURLSessionConfiguration *configuration=NSURLSessionConfiguration.ephemeralSessionConfiguration;
    configuration.timeoutIntervalForRequest=3.0;
    configuration.timeoutIntervalForResource=4.0;
    configuration.HTTPMaximumConnectionsPerHost=1;
    configuration.URLCache=nil;
    configuration.HTTPCookieStorage=nil;
    configuration.HTTPShouldSetCookies=NO;
    self.session=[NSURLSession sessionWithConfiguration:configuration delegate:self delegateQueue:nil];
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,6*NSEC_PER_SEC),dispatch_get_main_queue(),^{
        [weakSelf finishWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorTimedOut userInfo:nil]];
    });
    self.credentialOrigin=url;
    [self startRequestForURL:url rangeLimit:self.byteLimit allowLoopback:MediaChannelProbeIsLoopbackURL(url)];
}

- (void)startRequestForURL:(NSURL *)url rangeLimit:(NSUInteger)limit allowLoopback:(BOOL)allowLoopback {
    BOOL targetLoopback = MediaChannelProbeIsLoopbackURL(url);
    if (targetLoopback && !allowLoopback) {
        [self finishWithError:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorNoPermissionsToReadFile userInfo:nil]];
        return;
    }
    NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:url cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:3.0];
    request.HTTPMethod=@"GET";
    request.HTTPShouldHandleCookies=NO;
    NSDictionary *scoped=MediaPlaybackHeadersScopedToURL(self.customHeaders,self.credentialOrigin,url);
    for(NSString *key in scoped){
        [request setValue:scoped[key] forHTTPHeaderField:key];
    }
    if(![request valueForHTTPHeaderField:@"User-Agent"])[request setValue:@"CCTVHost/1" forHTTPHeaderField:@"User-Agent"];
    if(allowLoopback && targetLoopback){NSString *tok=MediaChannelProbeControlToken();if(tok.length)[request setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];}
    [request setValue:[NSString stringWithFormat:@"bytes=0-%lu",(unsigned long)(limit-1)] forHTTPHeaderField:@"Range"];
    [request setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    NSURLSessionDataTask *task=nil;
    @synchronized(self){
        if(self.finished)return;
        task=[self.session dataTaskWithRequest:request];
        self.task=task;
    }
    [task resume];
}

- (void)dealloc {[self cancel];}
- (void)cancel {
    NSURLSessionDataTask *task=nil;
    NSURLSession *session=nil;
    @synchronized(self){
        if(self.finished)return;
        self.finished=YES;
        task=self.task;
        session=self.session;
        self.completion=nil;self.task=nil;self.session=nil;self.buffer=nil;
    }
    [task cancel];
    [session invalidateAndCancel];
}
- (void)finishWithError:(NSError *)error {
    void (^completion)(NSDictionary *)=nil;
    NSURLSession *session=nil;
    NSDictionary *result=nil;
    @synchronized(self){
        if(self.finished)return;
        self.finished=YES;
        BOOL ok=!error&&!self.invalidSample&&self.byteCount>0&&self.statusCode>=200&&self.statusCode<300;
        double requestMs=self.manifestRequestMs>0?self.manifestRequestMs:(self.responseAt>0?MAX(0,(self.responseAt-self.startedAt)*1000.0):MAX(0,(CACurrentMediaTime()-self.startedAt)*1000.0));
        double elapsed=MAX(0.001,CACurrentMediaTime()-self.startedAt);
        double sampleKBps=ok?(self.byteCount/1024.0)/elapsed:0;
        NSMutableDictionary *dict=[@{@"ok":@(ok),@"status":@(self.statusCode),@"requestMs":@(requestMs),@"sampleBytes":@(self.byteCount),@"sampleKBps":@(sampleKBps),@"error":@(error!=nil)} mutableCopy];
        if(ok)dict[@"mediaFirstByteMs"]=@((self.firstByte-self.probeStart)*1000);
        if(self.contentType.length)dict[@"contentType"]=self.contentType;
        if(self.buffer.length>0&&!self.probingSegment){
            dict[@"headerBytes"]=[self.buffer subdataWithRange:NSMakeRange(0,MIN(self.buffer.length,(NSUInteger)512))];
        }
        result=dict.copy;
        completion=self.completion;
        self.completion=nil;
        session=self.session;
        self.session=nil;self.task=nil;self.buffer=nil;
    }
    [session invalidateAndCancel];
    if(completion){if(NSThread.isMainThread)completion(result);else dispatch_async(dispatch_get_main_queue(),^{completion(result);});}
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveResponse:(NSURLResponse *)response completionHandler:(void (^)(NSURLSessionResponseDisposition))completionHandler {
    NSInteger code=0;
    @synchronized(self){
        if(task!=self.task){completionHandler(NSURLSessionResponseCancel);return;}
        if([response isKindOfClass:NSHTTPURLResponse.class])self.statusCode=[(NSHTTPURLResponse *)response statusCode];
        self.responseAt=CACurrentMediaTime();
        self.finalURL=response.URL;
        NSString *mime=response.MIMEType.lowercaseString?:@"";
        if(!self.probingSegment)self.contentType=mime;
        self.invalidSample=[mime isEqual:@"text/html"]||[mime containsString:@"json"];
        code=self.statusCode;
    }
    if(self.invalidSample||code<200||code>=300){completionHandler(NSURLSessionResponseCancel);[self finishWithError:nil];return;}
    completionHandler(NSURLSessionResponseAllow);
}
- (void)URLSession:(NSURLSession *)session dataTask:(NSURLSessionDataTask *)task didReceiveData:(NSData *)data {
    @synchronized(self){
        if(self.finished||task!=self.task)return;
        NSUInteger count=MIN(data.length,self.byteLimit-self.byteCount);
        if(!count)return;
        if(!self.byteCount)self.firstByte=CACurrentMediaTime();
        [self.buffer appendBytes:data.bytes length:count];
        self.byteCount+=count;
        if(self.byteCount<self.byteLimit)return;
    }
    [self completeSample:task truncated:YES];
}

- (void)completeSample:(NSURLSessionTask *)task truncated:(BOOL)truncated {
    @synchronized(self){
        if(self.finished||task!=self.task)return;
        NSData *data=self.buffer;
        if(truncated){
            NSRange end=[data rangeOfData:[@"\n" dataUsingEncoding:NSUTF8StringEncoding]
                                  options:NSDataSearchBackwards range:NSMakeRange(0,data.length)];
            data=[data subdataWithRange:NSMakeRange(0,end.location==NSNotFound?MIN(data.length,7):end.location)];
        }
        NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        text=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if([text hasPrefix:@"#EXTM3U"]){
            NSURL *next=MediaChannelProbeExtractFirstHLSSegment(text,self.finalURL);
            BOOL downgrade=[self.finalURL.scheme.lowercaseString isEqual:@"https"]&&[next.scheme.lowercaseString isEqual:@"http"];
            BOOL allowLoopback=MediaChannelProbeIsLoopbackURL(self.finalURL);
            BOOL nextLoopback=MediaChannelProbeIsLoopbackURL(next);
            if(next&&!next.user&&!next.password&&!downgrade&&(!nextLoopback||allowLoopback)&&self.playlistDepth<2){
                if(!self.playlistDepth)self.manifestRequestMs=(self.responseAt-self.probeStart)*1000;
                self.playlistDepth++;
                self.probingSegment=YES;
                self.byteLimit=MediaChannelProbeSegmentByteLimit;
                self.byteCount=0;
                self.statusCode=0;
                self.buffer.length=0;
                self.startedAt=CACurrentMediaTime();
                self.responseAt=self.firstByte=0;
                [task cancel];
                [self startRequestForURL:next rangeLimit:self.byteLimit allowLoopback:allowLoopback];
                return;
            }
            self.invalidSample=YES;
        }else if(([text hasPrefix:@"<"]&&!([text rangeOfString:@"<MPD" options:NSCaseInsensitiveSearch].location!=NSNotFound||[text rangeOfString:@":MPD" options:NSCaseInsensitiveSearch].location!=NSNotFound))||[text hasPrefix:@"{"]||
                 [self.contentType.lowercaseString hasPrefix:@"text/html"]||
                 [self.contentType.lowercaseString hasPrefix:@"application/json"]){
            self.invalidSample=YES;
        }
    }
    [self finishWithError:nil];
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler {
    NSURL *target=request.URL;
    NSString *scheme=target.scheme.lowercaseString;
    NSUInteger redirects=0;
    NSUInteger currentLimit=MediaChannelProbeByteLimit;
    @synchronized(self){
        if(task!=self.task){completionHandler(nil);return;}
        self.redirectCount++;
        redirects=self.redirectCount;
        currentLimit=self.byteLimit;
    }
    NSURL *sourceURL=response.URL?:task.originalRequest.URL;
    BOOL fromLoopback=MediaChannelProbeIsLoopbackURL(sourceURL);
    BOOL toLoopback=MediaChannelProbeIsLoopbackURL(target);
    if(redirects>5||!target.host.length||(![scheme isEqual:@"http"]&&![scheme isEqual:@"https"])||([sourceURL.scheme.lowercaseString isEqual:@"https"]&&[scheme isEqual:@"http"])||(!fromLoopback&&toLoopback)||(!(fromLoopback&&toLoopback)&&!HostURLIsPublicDestinationInline(target))){
        completionHandler(nil);[self finishWithError:nil];return;
    }
    NSMutableURLRequest *safe=[request mutableCopy];
    safe.HTTPMethod=@"GET";
    safe.HTTPBody=nil;
    safe.HTTPShouldHandleCookies=NO;
    NSDictionary *scoped=MediaPlaybackHeadersScopedToURL(self.customHeaders?:@{},self.credentialOrigin,target);
    for(NSString *header in self.customHeaders)[safe setValue:nil forHTTPHeaderField:header];
    [safe setValue:nil forHTTPHeaderField:@"X-CCTVHost-Token"];
    for(NSString *k in scoped)[safe setValue:scoped[k] forHTTPHeaderField:k];
    if(fromLoopback&&toLoopback){NSString *tok=MediaChannelProbeControlToken();if(tok.length)[safe setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];}
    if(![safe valueForHTTPHeaderField:@"User-Agent"])[safe setValue:@"CCTVHost/1" forHTTPHeaderField:@"User-Agent"];
    [safe setValue:@"identity" forHTTPHeaderField:@"Accept-Encoding"];
    [safe setValue:[NSString stringWithFormat:@"bytes=0-%lu",(unsigned long)(currentLimit-1)] forHTTPHeaderField:@"Range"];
    completionHandler(safe);
}
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error {
    @synchronized(self){
        if(self.finished||task!=self.task)return;
    }
    if(error)[self finishWithError:error];
    else [self completeSample:task truncated:NO];
}
@end
