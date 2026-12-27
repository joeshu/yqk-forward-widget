#import "HostSyncRequest.h"
#import "XMLTVStore.h"
#import "ProfileStore.h"
#import <TargetConditionals.h>
#if TARGET_OS_IOS
#import <UIKit/UIKit.h>
#endif
#import <zlib.h>
#import <float.h>
#import <CommonCrypto/CommonDigest.h>
#include <dlfcn.h>

static BOOL XMLTVStoreIsLoopbackURL(NSURL *url) {
    NSString *h = [[url.host lowercaseString] stringByTrimmingCharactersInSet:[NSCharacterSet characterSetWithCharactersInString:@"[]"]];
    return h.length > 0 && ([h isEqualToString:@"127.0.0.1"] || [h isEqualToString:@"localhost"] || [h isEqualToString:@"::1"]);
}

static NSString *XMLTVStoreControlToken(void) {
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

@interface XMLTVReader : NSObject <NSXMLParserDelegate>
@property(nonatomic,strong) NSMutableDictionary *channels;
@property(nonatomic,strong) NSMutableDictionary *aliases;
@property(nonatomic,strong) NSMutableDictionary *programme;
@property(nonatomic,strong) NSMutableString *text;
@property(nonatomic,copy) NSString *channel;
@property(nonatomic,copy) NSString *element;
@property(nonatomic,strong) NSDateFormatter *formatter;
@property(nonatomic,assign) NSUInteger count;
@end
@implementation XMLTVReader
- (instancetype)init {if(self=[super init]){_channels=[NSMutableDictionary dictionary];_aliases=[NSMutableDictionary dictionary];_formatter=[NSDateFormatter new];_formatter.locale=[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];_formatter.timeZone=[NSTimeZone timeZoneForSecondsFromGMT:0];_formatter.dateFormat=@"yyyyMMddHHmmss Z";}return self;}
- (NSTimeInterval)timestamp:(NSString *)s {
    if(!s.length)return 0;
    NSString *value=[s stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(value.length==14)value=[value stringByAppendingString:@" +0000"];
    else if(value.length==15&&([value hasSuffix:@"Z"]||[value hasSuffix:@"z"]))value=[[value substringToIndex:14] stringByAppendingString:@" +0000"];
    else if(value.length==19&&([value characterAtIndex:14]=='+'||[value characterAtIndex:14]=='-'))value=[NSString stringWithFormat:@"%@ %@",[value substringToIndex:14],[value substringFromIndex:14]];
    return [[self.formatter dateFromString:value] timeIntervalSince1970];
}
- (void)parser:(NSXMLParser *)p didStartElement:(NSString *)e namespaceURI:(NSString *)n qualifiedName:(NSString *)q attributes:(NSDictionary *)a {
    self.element=e;self.text=[NSMutableString string];
    if([e isEqual:@"channel"])self.channel=a[@"id"];
    if([e isEqual:@"programme"]){self.programme=[@{@"channel":a[@"channel"]?:@"",@"start":@([self timestamp:a[@"start"]]),@"end":@([self timestamp:a[@"stop"]])} mutableCopy];if(++self.count>250000)[p abortParsing];}
}
- (void)parser:(NSXMLParser *)p foundCharacters:(NSString *)s {if(self.text.length+s.length>65536){[p abortParsing];return;}[self.text appendString:s];}
- (void)parser:(NSXMLParser *)p didEndElement:(NSString *)e namespaceURI:(NSString *)n qualifiedName:(NSString *)q {
    NSString *text=[self.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if([e isEqual:@"display-name"]&&self.channel.length&&text.length)self.aliases[text.lowercaseString]=self.channel;
    if([e isEqual:@"channel"])self.channel=nil;
    if([e isEqual:@"title"]&&self.programme&&![self.programme[@"title"] length])self.programme[@"title"]=text;
    if([e isEqual:@"programme"]){NSString *cid=self.programme[@"channel"];if(cid.length&&[self.programme[@"title"] length]&&[self.programme[@"start"] doubleValue]>0&&[self.programme[@"end"] doubleValue]>[self.programme[@"start"] doubleValue]){NSMutableArray *rows=self.channels[cid];if(!rows){rows=[NSMutableArray array];self.channels[cid]=rows;}[rows addObject:@{@"start":self.programme[@"start"],@"end":self.programme[@"end"],@"title":self.programme[@"title"]}];}self.programme=nil;}
    self.text=[NSMutableString string];
}
@end
static const NSUInteger XMLTVDiskEntryLimit = 16 * 1024 * 1024;
static const NSUInteger XMLTVDiskTotalLimit = 64 * 1024 * 1024;
static const NSUInteger XMLTVDiskFileCountLimit = 32;

@interface XMLTVStore ()
@property(nonatomic,strong) NSMutableDictionary *cache;
@property(nonatomic,strong) NSMutableDictionary *tasks;
@property(nonatomic,strong) NSMutableDictionary *callbacks;
@property(nonatomic,strong) NSMutableSet<NSString *> *forcedSources;
@property(nonatomic,assign) BOOL paused;
@property(nonatomic,assign) NSUInteger generation;
@property(nonatomic,strong) dispatch_queue_t diskQueue;
- (void)complete:(NSString *)source cache:(NSDictionary *)cache error:(NSError *)error;
- (void)evictDiskCacheLocked;
@end
@implementation XMLTVStore
+ (instancetype)shared {static XMLTVStore *s;static dispatch_once_t once;dispatch_once(&once,^{s=[self new];s.cache=[NSMutableDictionary dictionary];s.tasks=[NSMutableDictionary dictionary];s.callbacks=[NSMutableDictionary dictionary];s.forcedSources=[NSMutableSet set];s.diskQueue=dispatch_queue_create("com.cctvhost.xmltv",DISPATCH_QUEUE_SERIAL);
#if TARGET_OS_IOS
    [NSNotificationCenter.defaultCenter addObserver:s selector:@selector(evictMemoryCache) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
#endif
});return s;}
+ (NSDictionary *)parseData:(NSData *)input error:(NSError **)error {
    NSData *data=input;const unsigned char *b=data.bytes;
    if(data.length>64*1024*1024)goto invalid;
    if(data.length>2&&b[0]==0x1f&&b[1]==0x8b){z_stream stream={0};if(inflateInit2(&stream,15+32)!=Z_OK)goto invalid;stream.next_in=(Bytef *)data.bytes;stream.avail_in=(uInt)data.length;NSMutableData *out=[NSMutableData data];int rc;unsigned char buffer[32768];do{stream.next_out=buffer;stream.avail_out=sizeof(buffer);rc=inflate(&stream,Z_NO_FLUSH);[out appendBytes:buffer length:sizeof(buffer)-stream.avail_out];if(out.length>64*1024*1024){rc=Z_MEM_ERROR;break;}}while(rc==Z_OK);inflateEnd(&stream);if(rc!=Z_STREAM_END)goto invalid;data=out;}
    {@autoreleasepool{XMLTVReader *reader=[XMLTVReader new];NSXMLParser *p=[[NSXMLParser alloc] initWithData:data];p.shouldResolveExternalEntities=NO;p.delegate=reader;
        if(![p parse]||!reader.channels.count)goto invalid;
        NSMutableDictionary *result=[NSMutableDictionary dictionary];
        NSTimeInterval now=NSDate.date.timeIntervalSince1970;
        NSTimeInterval windowStart=now-6*3600,windowEnd=now+48*3600;
        for(NSString *cid in reader.channels){
            NSArray *rawRows=reader.channels[cid];
            NSMutableArray *windowed=[NSMutableArray array];
            for(NSDictionary *row in rawRows){
                NSTimeInterval s=[row[@"start"] doubleValue],e=[row[@"end"] doubleValue];
                if(e>=windowStart && s<=windowEnd)[windowed addObject:row];
            }
            NSArray *chosen=windowed.count?windowed:rawRows;
            NSArray *rows=[chosen sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){return [a[@"start"] compare:b[@"start"]];}];
            result[cid.lowercaseString]=rows;
        }
        for(NSString *alias in reader.aliases)if(!result[alias])result[alias]=result[[reader.aliases[alias] lowercaseString]];
        return result;}}
invalid:
    if(error)*error=[NSError errorWithDomain:@"XMLTV" code:1 userInfo:@{NSLocalizedDescriptionKey:@"XMLTV 数据无效、过大或没有有效节目，请检查来源。"}];return nil;
}
- (NSString *)pathForSource:(NSString *)s {
    static NSString *cachedDir=nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken,^{
        cachedDir=[NSSearchPathForDirectoriesInDomains(NSCachesDirectory,NSUserDomainMask,YES).firstObject stringByAppendingPathComponent:@"XMLTV"];
        [NSFileManager.defaultManager createDirectoryAtPath:cachedDir withIntermediateDirectories:YES attributes:nil error:NULL];
    });
    NSData *d=[s dataUsingEncoding:NSUTF8StringEncoding];unsigned char hash[CC_SHA256_DIGEST_LENGTH];CC_SHA256(d.bytes,(CC_LONG)d.length,hash);NSMutableString *key=[NSMutableString string];for(int i=0;i<CC_SHA256_DIGEST_LENGTH;i++)[key appendFormat:@"%02x",hash[i]];return [cachedDir stringByAppendingPathComponent:[key stringByAppendingString:@".plist"]];
}
- (NSArray *)cachedRowsForSource:(NSString *)source channel:(NSString *)identifier {if(!source.length||!identifier.length)return @[];@synchronized(self){return self.cache[source][@"rows"][identifier.lowercaseString]?:@[];}}
- (void)setPaused:(BOOL)paused {
    NSArray *tasksToCancel=nil;NSDictionary *pending=nil;
    @synchronized(self){
        _paused=paused;if(!paused)return;self.generation++;
        tasksToCancel=[self.tasks.allValues copy];[self.tasks removeAllObjects];
        pending=[self.callbacks copy];[self.callbacks removeAllObjects];
        [self.forcedSources removeAllObjects];
    }
    for(NSURLSessionDataTask *task in tasksToCancel)[task cancel];
    if(!pending.count)return;
    void (^notifyCancelled)(void)=^{
        NSError *err=[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil];
        for(NSArray *blocks in pending.allValues)for(void (^block)(NSDictionary *,NSError *) in blocks)block(nil,err);
    };
    if(NSThread.isMainThread)notifyCancelled();
    else dispatch_async(dispatch_get_main_queue(),notifyCancelled);
}
- (void)loadSource:(NSString *)source channel:(NSString *)identifier force:(BOOL)force completion:(void (^)(NSArray<NSDictionary *> *,NSError *))completion {
    if(![ProfileStore isHTTP:source]){completion(@[],[NSError errorWithDomain:@"XMLTV" code:2 userInfo:@{NSLocalizedDescriptionKey:@"请先配置有效的 XMLTV 地址。"}]);return;}
    void (^finish)(NSDictionary *,NSError *)=^(NSDictionary *cache,NSError *error){completion(cache[@"rows"][identifier.lowercaseString]?:@[],error);};
    NSUInteger generation=0;NSDictionary *memory=nil;BOOL joinedExisting=NO;BOOL isPaused=NO;NSArray *pausedRows=nil;
    @synchronized(self){
        if(_paused){isPaused=YES;pausedRows=self.cache[source][@"rows"][identifier.lowercaseString]?:@[];}
        else if(self.callbacks[source]){if(force)[self.forcedSources addObject:source];[self.callbacks[source] addObject:[finish copy]];joinedExisting=YES;}
        else{self.callbacks[source]=[NSMutableArray arrayWithObject:[finish copy]];if(force)[self.forcedSources addObject:source];generation=self.generation;memory=self.cache[source];}
    }
    if(isPaused){completion(pausedRows,pausedRows.count?nil:[NSError errorWithDomain:NSURLErrorDomain code:NSURLErrorCancelled userInfo:nil]);return;}
    if(joinedExisting)return;
    NSString *path=[self pathForSource:source];
    dispatch_async(self.diskQueue,^{[self evictDiskCacheLocked];NSDictionary *cached=memory?:[NSDictionary dictionaryWithContentsOfFile:path]; if(cached){ [[NSFileManager defaultManager] setAttributes:@{NSFileModificationDate:NSDate.date} ofItemAtPath:path error:NULL]; } dispatch_async(dispatch_get_main_queue(),^{
        BOOL effectiveForce=force;
        @synchronized(self){
            if(generation!=self.generation||_paused)return;
            if(cached){while(self.cache.count>=4&&!self.cache[source]){NSString *oldestKey=nil;double oldestTS=DBL_MAX;for(NSString *k in self.cache){double t=[self.cache[k][@"ts"] doubleValue];if(t<oldestTS){oldestTS=t;oldestKey=k;}}if(!oldestKey)break;[self.cache removeObjectForKey:oldestKey];}self.cache[source]=cached;}
            if([self.forcedSources containsObject:source])effectiveForce=YES;
        }
        NSTimeInterval age=NSDate.date.timeIntervalSince1970-[cached[@"ts"] doubleValue];
        if(!effectiveForce&&cached&&age>=0&&age<6*3600){[self complete:source cache:cached error:nil];return;}
        NSURL *requestURL=[NSURL URLWithString:source];
        if(!requestURL){[self complete:source cache:cached error:[NSError errorWithDomain:@"XMLTV" code:2 userInfo:@{NSLocalizedDescriptionKey:@"请先配置有效的 XMLTV 地址。"}]];return;}
        NSMutableURLRequest *request=[NSMutableURLRequest requestWithURL:requestURL];request.timeoutInterval=20;
        if(XMLTVStoreIsLoopbackURL(requestURL)){NSString *tok=XMLTVStoreControlToken();if(tok.length)[request setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];}
        NSURLSessionDataTask *task=HostBoundedDataTask(request, 64*1024*1024, ^(NSData *data,NSURLResponse *response,NSError *error){
            dispatch_async(self.diskQueue,^{NSError *parseError=error;NSDictionary *rows=nil;
                NSInteger status=[response isKindOfClass:NSHTTPURLResponse.class]?[(NSHTTPURLResponse *)response statusCode]:0;
                if(!error&&status>=200&&status<300)rows=[XMLTVStore parseData:data error:&parseError];
                else if(!parseError)parseError=[NSError errorWithDomain:@"XMLTV" code:status userInfo:@{NSLocalizedDescriptionKey:@"节目单下载失败，保留上次缓存。"}];
                NSDictionary *entry=rows?@{@"rows":rows,@"ts":@(NSDate.date.timeIntervalSince1970)}:cached;
                dispatch_async(dispatch_get_main_queue(),^{if(generation!=self.generation)return;if(entry){@synchronized(self){while(self.cache.count>=4&&!self.cache[source]){NSString *oldestKey=nil;double oldestTS=DBL_MAX;for(NSString *k in self.cache){double t=[self.cache[k][@"ts"] doubleValue];if(t<oldestTS){oldestTS=t;oldestKey=k;}}if(!oldestKey)break;[self.cache removeObjectForKey:oldestKey];}self.cache[source]=entry;}}[self complete:source cache:entry error:parseError];if(rows)dispatch_async(self.diskQueue,^{NSData *encoded=[NSPropertyListSerialization dataWithPropertyList:entry format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];if(encoded.length&&encoded.length<=XMLTVDiskEntryLimit){[encoded writeToFile:path options:NSDataWritingAtomic error:NULL];[self evictDiskCacheLocked];}});});
            });
        });
        BOOL shouldResume=NO;
        @synchronized(self){
            if(generation==self.generation&&!_paused){self.tasks[source]=task;shouldResume=YES;}
        }
        if(shouldResume)[task resume];
        else [task cancel];
    });});
}
- (void)evictDiskCacheLocked {
    NSString *dir=[[self pathForSource:@"lru"] stringByDeletingLastPathComponent]; NSArray<NSString *> *files=[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:NULL]; NSMutableArray *items=[NSMutableArray array]; unsigned long long total=0;
    for(NSString *name in files){if(![name.pathExtension isEqualToString:@"plist"])continue;NSString *path=[dir stringByAppendingPathComponent:name];NSDictionary *attrs=[NSFileManager.defaultManager attributesOfItemAtPath:path error:NULL];unsigned long long size=[attrs[NSFileSize] unsignedLongLongValue];if(!size)continue;if(size>XMLTVDiskEntryLimit){[NSFileManager.defaultManager removeItemAtPath:path error:NULL];continue;}[items addObject:@{ @"path":path, @"date":attrs[NSFileModificationDate]?:NSDate.distantPast, @"size":@(size)}];total+=size;}
    [items sortUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){return [a[@"date"] compare:b[@"date"]];}];
    while(items.count>XMLTVDiskFileCountLimit||total>XMLTVDiskTotalLimit){NSDictionary *oldest=items.firstObject;if(!oldest)break;total-=[oldest[@"size"] unsignedLongLongValue];[NSFileManager.defaultManager removeItemAtPath:oldest[@"path"] error:NULL];[items removeObjectAtIndex:0];}
}
- (void)complete:(NSString *)source cache:(NSDictionary *)cache error:(NSError *)error {NSArray *blocks=nil;@synchronized(self){blocks=[self.callbacks[source] copy];[self.callbacks removeObjectForKey:source];[self.tasks removeObjectForKey:source];[self.forcedSources removeObject:source];}for(void (^block)(NSDictionary *,NSError *) in blocks)block(cache,error);}
- (void)evictMemoryCache {if(NSThread.isMainThread){@synchronized(self){[self.cache removeAllObjects];}}else dispatch_async(dispatch_get_main_queue(),^{@synchronized(self){[self.cache removeAllObjects];}});}
- (void)clear {[self setPaused:YES];@synchronized(self){[self.cache removeAllObjects];}NSString *dir=[[self pathForSource:@"clear"] stringByDeletingLastPathComponent];dispatch_async(self.diskQueue,^{@synchronized(self){[NSFileManager.defaultManager removeItemAtPath:dir error:NULL];[NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];}});[self setPaused:NO];}
@end
