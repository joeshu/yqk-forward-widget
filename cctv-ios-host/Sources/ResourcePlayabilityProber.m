#import "ResourcePlayabilityProber.h"
#import "MediaAPIClient.h"
#import "MediaChannelProbe.h"
#import "MediaPlaybackHeaders.h"
#import "HostPublicDestination.h"
#import "ProfileStore.h"
#import "ServiceStore.h"
#import "PyHost.h"
#import "MediaJARSource.h"
#import <QuartzCore/QuartzCore.h>

static NSString *PlayabilityTrim(id value) {
    if (![value isKindOfClass:NSString.class]) return @"";
    return [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

static BOOL PlayabilityLooksLikePageURL(NSString *rawURL) {
    NSURL *u = [NSURL URLWithString:rawURL ?: @""];
    NSString *ext = u.pathExtension.lowercaseString ?: @"";
    return [@[@"html", @"htm", @"shtml", @"php", @"asp", @"aspx", @"jsp"] containsObject:ext];
}

static NSString *PlayabilityReasonFromError(NSError * _Nullable error, NSInteger httpStatus, NSString *fallback) {
    if (httpStatus == 401 || httpStatus == 403) return @"需授权(403)";
    if (httpStatus == 404) return @"地址失效(404)";
    if (httpStatus == 429) return @"请求过频(429)";
    if (httpStatus >= 500) return [NSString stringWithFormat:@"服务异常(%ld)", (long)httpStatus];
    if ([error.domain isEqualToString:NSURLErrorDomain]) {
        if (error.code == NSURLErrorTimedOut) return @"请求超时";
        if (error.code == NSURLErrorNotConnectedToInternet) return @"网络离线";
        if (error.code == NSURLErrorCannotFindHost || error.code == NSURLErrorDNSLookupFailed) return @"域名无法解析";
        if (error.code == NSURLErrorCannotConnectToHost) return @"连接被拒";
        if (error.code == NSURLErrorSecureConnectionFailed || error.code == NSURLErrorServerCertificateUntrusted) return @"TLS证书异常";
    }
    return fallback.length ? fallback : @"探测失败";
}

static NSArray<NSString *> *PlayabilityExtractSampleStreamURLsFromPlaylistText(NSString *text, NSUInteger maxCount) {
    if (!text.length || maxCount == 0) return @[];
    NSMutableArray<NSString *> *urls = [NSMutableArray arrayWithCapacity:maxCount];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    [text enumerateLinesUsingBlock:^(NSString *line, BOOL *stop) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!trimmed.length || [trimmed hasPrefix:@"#"]) return;
        NSString *candidate = trimmed;
        if (![candidate hasPrefix:@"http://"] && ![candidate hasPrefix:@"https://"]) {
            NSRange comma = [candidate rangeOfString:@","];
            if (comma.location != NSNotFound && comma.location + 1 < candidate.length) {
                candidate = [[candidate substringFromIndex:comma.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
            }
        }
        NSRange hash = [candidate rangeOfString:@"#"];
        if (hash.location != NSNotFound) candidate = [candidate substringToIndex:hash.location];
        NSRange dollar = [candidate rangeOfString:@"$"];
        if (dollar.location != NSNotFound) candidate = [candidate substringToIndex:dollar.location];
        candidate = [candidate stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        NSURL *parsed = [NSURL URLWithString:candidate];
        NSString *scheme = parsed.scheme.lowercaseString ?: @"";
        if (parsed && parsed.host.length && !parsed.user.length && !parsed.password.length &&
            ([scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"]) &&
            ![seen containsObject:candidate]) {
            [seen addObject:candidate];
            [urls addObject:candidate];
            if (urls.count >= maxCount) *stop = YES;
        }
    }];
    return urls.copy;
}

static NSDictionary *PlayabilityMediaSourceForCatalogSite(NSDictionary *site, NSDictionary *catalog) {
    NSString *catalogID = PlayabilityTrim(catalog[@"id"]);
    NSString *siteKey = PlayabilityTrim(site[@"key"]);
    NSString *apiKind = PlayabilityTrim(site[@"apiKind"]);
    NSString *protocol = apiKind.length ? apiKind : @"tvbox-api";
    NSString *siteID = [NSString stringWithFormat:@"%@:%@:%@", protocol, catalogID, siteKey];
    NSString *type = [site[@"type"] respondsToSelector:@selector(stringValue)] ? [site[@"type"] stringValue] : (PlayabilityTrim(site[@"type"]).length ? PlayabilityTrim(site[@"type"]) : @"1");
    NSString *api = PlayabilityTrim(site[@"api"]);
    NSMutableDictionary *source = [@{
        @"id": siteID,
        @"name": PlayabilityTrim(site[@"name"]).length ? PlayabilityTrim(site[@"name"]) : @"影视站点",
        @"protocol": protocol,
        @"tvboxType": @([type integerValue]),
        @"api": api,
        @"url": api,
        @"options": site[@"ext"] ?: @"",
        @"header": [site[@"header"] isKindOfClass:NSDictionary.class] ? site[@"header"] : @{},
        @"playUrl": PlayabilityTrim(site[@"playUrl"]),
        @"catalogID": catalogID,
        @"tvboxSiteKey": siteKey,
        @"capabilities": [protocol isEqualToString:@"douban-index"] ? @[@"home", @"category", @"search"] : @[@"home", @"category", @"search", @"detail", @"play"],
    } mutableCopy];
    MediaJARAttachSource(source, site, catalog);
    return source.copy;
}

@interface ResourcePlayabilityProber ()
@property(nonatomic, assign, readwrite) BOOL running;
@property(nonatomic, assign) NSUInteger generation;
@property(nonatomic, strong) NSMutableSet<MediaAPIClient *> *activeClients;
@property(nonatomic, strong) NSMutableSet<MediaChannelProbe *> *activeChannelProbes;
@property(nonatomic, strong) NSMutableSet<NSURLSessionDataTask *> *activePlaylistTasks;
@property(nonatomic, strong) NSURLSession *playlistSession;
@property(nonatomic, strong) NSMutableArray<NSDictionary *> *pendingBatchItems;
@property(nonatomic, assign) NSUInteger activeBatchCount;
@property(nonatomic, assign) NSUInteger activeHeavyCount;
@property(nonatomic, assign) NSUInteger batchCompletedCount;
@property(nonatomic, assign) NSUInteger batchTotalCount;
@property(nonatomic, copy) NSDictionary *batchCatalog;
@property(nonatomic, assign) BOOL batchIncludeDeepJAR;
@property(nonatomic, copy, nullable) BOOL (^batchPlaybackBusy)(void);
@property(nonatomic, copy, nullable) void (^batchProgress)(NSUInteger, NSUInteger);
@property(nonatomic, copy, nullable) void (^batchCompletion)(NSDictionary<NSString *, id> *);
@property(nonatomic, assign) BOOL batchDeferred;
- (void)probeCatalogSite:(NSDictionary *)site catalog:(NSDictionary *)catalog deep:(BOOL)deep generation:(NSUInteger)generation completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;
- (void)probeCatalogLive:(NSDictionary *)live catalog:(NSDictionary *)catalog generation:(NSUInteger)generation completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion;
- (void)pumpBatchForGeneration:(NSUInteger)generation;
@end

@implementation ResourcePlayabilityProber

- (instancetype)init {
    if ((self = [super init])) {
        _activeClients = [NSMutableSet set];
        _activeChannelProbes = [NSMutableSet set];
        _activePlaylistTasks = [NSMutableSet set];
        NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.ephemeralSessionConfiguration;
        cfg.URLCache = nil;
        cfg.timeoutIntervalForRequest = 6.0;
        cfg.timeoutIntervalForResource = 8.0;
        cfg.HTTPMaximumConnectionsPerHost = 4;
        _playlistSession = [NSURLSession sessionWithConfiguration:cfg];
    }
    return self;
}

- (void)dealloc {
    [self cancel];
    [_playlistSession invalidateAndCancel];
}

- (void)cancel {
    self.generation++;
    self.running = NO;
    self.batchDeferred = NO;
    for (MediaAPIClient *client in self.activeClients.allObjects) [client cancel];
    [self.activeClients removeAllObjects];
    for (MediaChannelProbe *probe in self.activeChannelProbes.allObjects) [probe cancel];
    [self.activeChannelProbes removeAllObjects];
    for (NSURLSessionDataTask *task in self.activePlaylistTasks.allObjects) [task cancel];
    [self.activePlaylistTasks removeAllObjects];
    [self.pendingBatchItems removeAllObjects];
    self.activeBatchCount = 0;
    self.activeHeavyCount = 0;
    self.batchProgress = nil;
    self.batchCompletion = nil;
    self.batchPlaybackBusy = nil;
}

#pragma mark - Stream sampling

- (void)probeStreamURLs:(NSArray<NSString *> *)urls
                  index:(NSUInteger)index
                headers:(nullable NSDictionary<NSString *, NSString *> *)headers
             generation:(NSUInteger)generation
              startedAt:(CFTimeInterval)startedAt
            sampleCount:(NSUInteger)sampleCount
             completion:(void (^)(BOOL ok, NSInteger latencyMs, NSString *reason, NSUInteger tried))completion {
    if (generation != self.generation) return;
    if (index >= urls.count) {
        completion(NO, (NSInteger)((CACurrentMediaTime() - startedAt) * 1000), @"抽样流不可播", sampleCount);
        return;
    }
    NSString *raw = urls[index];
    NSURL *url = [NSURL URLWithString:raw];
    if (!url || !url.host.length) {
        [self probeStreamURLs:urls index:index + 1 headers:headers generation:generation startedAt:startedAt sampleCount:sampleCount completion:completion];
        return;
    }
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL allowed = HostURLIsLoopback(url) || HostURLIsPublicDestinationInline(url);
        dispatch_async(dispatch_get_main_queue(), ^{
            ResourcePlayabilityProber *owner = weakSelf;
            if (!owner || owner.generation != generation) return;
            if (!allowed) {
                [owner probeStreamURLs:urls index:index + 1 headers:headers generation:generation startedAt:startedAt sampleCount:sampleCount + 1 completion:completion];
                return;
            }
            MediaChannelProbe *probe = [MediaChannelProbe new];
            [owner.activeChannelProbes addObject:probe];
            [probe startWithURL:url headers:headers completion:^(NSDictionary<NSString *, id> *result) {
                ResourcePlayabilityProber *strong = weakSelf;
                if (!strong) return;
                [strong.activeChannelProbes removeObject:probe];
                if (strong.generation != generation) return;
                BOOL ok = [result[@"ok"] boolValue];
                NSInteger status = [result[@"status"] integerValue];
                NSInteger ms = [result[@"mediaFirstByteMs"] respondsToSelector:@selector(integerValue)]
                    ? [result[@"mediaFirstByteMs"] integerValue]
                    : [result[@"requestMs"] integerValue];
                if (ok) {
                    completion(YES, MAX(1, ms), @"", sampleCount + 1);
                    return;
                }
                if (index + 1 < urls.count) {
                    [strong probeStreamURLs:urls index:index + 1 headers:headers generation:generation startedAt:startedAt sampleCount:sampleCount + 1 completion:completion];
                    return;
                }
                NSString *reason = PlayabilityReasonFromError(nil, status, @"流探测失败");
                completion(NO, (NSInteger)((CACurrentMediaTime() - startedAt) * 1000), reason, sampleCount + 1);
            }];
        });
    });
}

#pragma mark - Playlist / Subscription probe

- (void)probePlaylistURL:(NSString *)urlString
                storeKey:(NSString *)storeKey
               catalogID:(nullable NSString *)catalogID
               userAgent:(nullable NSString *)userAgent
              generation:(NSUInteger)generation
              completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    CFTimeInterval startedAt = CACurrentMediaTime();
    NSString *clean = PlayabilityTrim(urlString);
    if (!clean.length || !storeKey.length) {
        if (completion) completion(nil);
        return;
    }
    NSDictionary *meta = [ProfileStore metadata:clean];
    NSArray *cachedChannels = [meta[@"cachedChannels"] isKindOfClass:NSArray.class] ? meta[@"cachedChannels"] : @[];
    NSMutableArray<NSString *> *cachedSamples = [NSMutableArray arrayWithCapacity:2];
    for (id rawCh in cachedChannels) {
        if (![rawCh isKindOfClass:NSDictionary.class]) continue;
        NSString *u = PlayabilityTrim(rawCh[@"remoteURL"] ?: rawCh[@"url"]);
        if ([u hasPrefix:@"http://"] || [u hasPrefix:@"https://"]) {
            [cachedSamples addObject:u];
            if (cachedSamples.count >= 2) break;
        }
    }
    NSDictionary *headers = userAgent.length ? @{@"User-Agent": userAgent} : nil;
    if (cachedSamples.count > 0) {
        [self probeStreamURLs:cachedSamples index:0 headers:headers generation:generation startedAt:startedAt sampleCount:0 completion:^(BOOL ok, NSInteger latencyMs, NSString *reason, NSUInteger tried) {
            [[ResourcePlayabilityStore shared] recordKey:storeKey
                                                   state:ok ? ResourcePlayabilityStatePlayable : ResourcePlayabilityStateUnplayable
                                                   stage:@"stream_sample"
                                                  reason:ok ? @"" : reason
                                               latencyMs:latencyMs
                                               probeMode:@"deep"
                                             sampleCount:tried
                                           sampleOkCount:ok ? 1 : 0
                                               catalogID:catalogID];
            if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
        }];
        return;
    }

    NSURL *playlistURL = [NSURL URLWithString:clean];
    NSString *scheme = playlistURL.scheme.lowercaseString ?: @"";
    if (!playlistURL || !playlistURL.host.length || (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"]) || playlistURL.user.length || playlistURL.password.length) {
        [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateUnplayable stage:@"reachability" reason:@"地址无效" latencyMs:0 probeMode:@"deep" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
        return;
    }

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        BOOL allowed = HostURLIsLoopback(playlistURL) || HostURLIsPublicDestinationInline(playlistURL);
        dispatch_async(dispatch_get_main_queue(), ^{
            ResourcePlayabilityProber *owner = weakSelf;
            if (!owner || owner.generation != generation) return;
            if (!allowed) {
                [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateUnplayable stage:@"reachability" reason:@"非公网地址" latencyMs:0 probeMode:@"deep" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
                if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
                return;
            }
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:playlistURL cachePolicy:NSURLRequestReloadIgnoringLocalCacheData timeoutInterval:6.0];
            [req setValue:@"bytes=0-65535" forHTTPHeaderField:@"Range"];
            if (userAgent.length) [req setValue:userAgent forHTTPHeaderField:@"User-Agent"];
            if (HostURLIsLoopback(playlistURL)) {
                NSString *tok = PyHostControlToken();
                if (tok.length) [req setValue:tok forHTTPHeaderField:@"X-CCTVHost-Token"];
            }
            __block NSURLSessionDataTask *task = nil;
            task = [owner.playlistSession dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    ResourcePlayabilityProber *strong = weakSelf;
                    if (!strong) return;
                    if (task) [strong.activePlaylistTasks removeObject:task];
                    if (strong.generation != generation) return;
                    NSInteger status = [response isKindOfClass:NSHTTPURLResponse.class] ? [(NSHTTPURLResponse *)response statusCode] : 0;
                    NSInteger elapsedMs = (NSInteger)((CACurrentMediaTime() - startedAt) * 1000);
                    if (error || (status != 200 && status != 206) || !data.length) {
                        NSString *reason = PlayabilityReasonFromError(error, status, @"清单拉取失败");
                        [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateUnplayable stage:@"reachability" reason:reason latencyMs:elapsedMs probeMode:@"deep" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
                        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
                        return;
                    }
                    NSData *slice = data.length > 65536 ? [data subdataWithRange:NSMakeRange(0, 65536)] : data;
                    NSString *text = [[NSString alloc] initWithData:slice encoding:NSUTF8StringEncoding];
                    if (!text) {
                        NSStringEncoding gbk = CFStringConvertEncodingToNSStringEncoding(kCFStringEncodingGB_18030_2000);
                        text = [[NSString alloc] initWithData:slice encoding:gbk];
                    }
                    NSArray<NSString *> *samples = PlayabilityExtractSampleStreamURLsFromPlaylistText(text ?: @"", 2);
                    if (!samples.count) {
                        [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateUnplayable stage:@"catalog" reason:@"清单无有效频道" latencyMs:elapsedMs probeMode:@"deep" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
                        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
                        return;
                    }
                    [strong probeStreamURLs:samples index:0 headers:headers generation:generation startedAt:startedAt sampleCount:0 completion:^(BOOL ok, NSInteger latencyMs, NSString *reason, NSUInteger tried) {
                        [[ResourcePlayabilityStore shared] recordKey:storeKey
                                                               state:ok ? ResourcePlayabilityStatePlayable : ResourcePlayabilityStateUnplayable
                                                               stage:@"stream_sample"
                                                              reason:ok ? @"" : reason
                                                           latencyMs:latencyMs
                                                           probeMode:@"deep"
                                                         sampleCount:tried
                                                       sampleOkCount:ok ? 1 : 0
                                                           catalogID:catalogID];
                        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
                    }];
                });
            }];
            [owner.activePlaylistTasks addObject:task];
            [task resume];
        });
    });
}

#pragma mark - VOD API pipeline (home -> detail -> play -> MediaChannelProbe)

- (void)probeVODClient:(MediaAPIClient *)client
              storeKey:(NSString *)storeKey
             catalogID:(nullable NSString *)catalogID
             probeMode:(NSString *)probeMode
            generation:(NSUInteger)generation
             startedAt:(CFTimeInterval)startedAt
            completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    [self.activeClients addObject:client];
    __weak typeof(self) weakSelf = self;
    void (^finish)(ResourcePlayabilityState, NSString *, NSString *, NSInteger, NSUInteger, NSUInteger) =
    ^(ResourcePlayabilityState state, NSString *stage, NSString *reason, NSInteger latencyMs, NSUInteger samples, NSUInteger okSamples) {
        ResourcePlayabilityProber *strong = weakSelf;
        if (strong) [strong.activeClients removeObject:client];
        [client cancel];
        if (!strong || strong.generation != generation) return;
        [[ResourcePlayabilityStore shared] recordKey:storeKey
                                               state:state
                                               stage:stage
                                              reason:reason
                                           latencyMs:latencyMs
                                           probeMode:probeMode
                                         sampleCount:samples
                                       sampleOkCount:okSamples
                                           catalogID:catalogID];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
    };

    void (^probeItemDetail)(NSDictionary *) = ^(NSDictionary *firstItem) {
        NSString *itemID = [firstItem[@"id"] respondsToSelector:@selector(description)] ? [firstItem[@"id"] description] : @"";
        if (!itemID.length) {
            finish(ResourcePlayabilityStateContentReady, @"catalog", @"首页可读", (NSInteger)((CACurrentMediaTime() - startedAt) * 1000), 0, 0);
            return;
        }
        [client call:@"detail" arguments:@{@"id": itemID} completion:^(id detailResult, NSError *detailError) {
            ResourcePlayabilityProber *strong = weakSelf;
            if (!strong || strong.generation != generation) return;
            NSInteger elapsedMs = (NSInteger)((CACurrentMediaTime() - startedAt) * 1000);
            if (detailError || ![detailResult isKindOfClass:NSDictionary.class]) {
                finish(ResourcePlayabilityStateUnplayable, @"detail", PlayabilityReasonFromError(detailError, 0, @"详情失败"), elapsedMs, 0, 0);
                return;
            }
            NSArray *lines = [detailResult[@"lines"] isKindOfClass:NSArray.class] ? detailResult[@"lines"] : @[];
            NSDictionary *firstLine = nil;
            NSDictionary *firstEpisode = nil;
            for (id rawLine in lines) {
                if (![rawLine isKindOfClass:NSDictionary.class]) continue;
                NSArray *eps = [rawLine[@"episodes"] isKindOfClass:NSArray.class] ? rawLine[@"episodes"] : @[];
                for (id rawEp in eps) {
                    if ([rawEp isKindOfClass:NSDictionary.class] && [rawEp[@"id"] description].length) {
                        firstLine = rawLine;
                        firstEpisode = rawEp;
                        break;
                    }
                }
                if (firstEpisode) break;
            }
            if (!firstEpisode) {
                finish(ResourcePlayabilityStateUnplayable, @"detail", @"无有效分集线路", elapsedMs, 0, 0);
                return;
            }
            NSMutableDictionary *playArgs = [@{@"id": [firstEpisode[@"id"] description]} mutableCopy];
            if ([firstLine[@"id"] description].length) playArgs[@"lineId"] = [firstLine[@"id"] description];
            [client call:@"play" arguments:playArgs completion:^(id playResult, NSError *playError) {
                ResourcePlayabilityProber *inner = weakSelf;
                if (!inner || inner.generation != generation) return;
                NSInteger playElapsedMs = (NSInteger)((CACurrentMediaTime() - startedAt) * 1000);
                if (playError || ![playResult isKindOfClass:NSDictionary.class]) {
                    finish(ResourcePlayabilityStateUnplayable, @"play_url", PlayabilityReasonFromError(playError, 0, @"无播放地址"), playElapsedMs, 0, 0);
                    return;
                }
                NSString *playURL = PlayabilityTrim(playResult[@"url"]);
                if (!playURL.length) {
                    finish(ResourcePlayabilityStateUnplayable, @"play_url", @"返回空地址", playElapsedMs, 0, 0);
                    return;
                }
                BOOL direct = MediaPlaybackResultIsDirectMedia(playResult);
                BOOL needsWeb = (!direct && ([playResult[@"parse"] integerValue] > 0 || [playResult[@"jx"] integerValue] > 0 || [playResult[@"requiresWebPlayback"] boolValue] || PlayabilityLooksLikePageURL(playURL)));
                if (needsWeb) {
                    finish(ResourcePlayabilityStateContentReady, @"play_url", @"需网页解析", playElapsedMs, 1, 0);
                    return;
                }
                NSDictionary *headers = MediaPlaybackHeadersFromResult(playResult);
                [inner probeStreamURLs:@[playURL] index:0 headers:headers generation:generation startedAt:startedAt sampleCount:0 completion:^(BOOL ok, NSInteger latencyMs, NSString *reason, NSUInteger tried) {
                    finish(ok ? ResourcePlayabilityStatePlayable : ResourcePlayabilityStateUnplayable,
                           @"stream_sample",
                           ok ? @"" : reason,
                           latencyMs,
                           tried,
                           ok ? 1 : 0);
                }];
            }];
        }];
    };

    [client call:@"home" arguments:@{} completion:^(id homeResult, NSError *homeError) {
        ResourcePlayabilityProber *strong = weakSelf;
        if (!strong || strong.generation != generation) return;
        NSInteger elapsedMs = (NSInteger)((CACurrentMediaTime() - startedAt) * 1000);
        if (homeError || ![homeResult isKindOfClass:NSDictionary.class]) {
            finish(ResourcePlayabilityStateUnplayable, @"catalog", PlayabilityReasonFromError(homeError, 0, @"首页失败"), elapsedMs, 0, 0);
            return;
        }
        NSArray *items = [homeResult[@"items"] isKindOfClass:NSArray.class] ? homeResult[@"items"] : @[];
        for (id row in items) {
            if ([row isKindOfClass:NSDictionary.class] && [row[@"id"] description].length) {
                probeItemDetail(row);
                return;
            }
        }
        NSArray *categories = [homeResult[@"categories"] isKindOfClass:NSArray.class] ? homeResult[@"categories"] : @[];
        NSDictionary *firstCat = nil;
        for (id row in categories) {
            if ([row isKindOfClass:NSDictionary.class] && [row[@"id"] description].length) { firstCat = row; break; }
        }
        if (!firstCat) {
            finish(ResourcePlayabilityStateUnplayable, @"catalog", @"目录为空", elapsedMs, 0, 0);
            return;
        }
        [client call:@"category" arguments:@{@"categoryId": [firstCat[@"id"] description], @"page": @1, @"filters": @{}} completion:^(id catResult, NSError *catError) {
            ResourcePlayabilityProber *inner = weakSelf;
            if (!inner || inner.generation != generation) return;
            NSInteger catMs = (NSInteger)((CACurrentMediaTime() - startedAt) * 1000);
            if (catError || ![catResult isKindOfClass:NSDictionary.class]) {
                finish(ResourcePlayabilityStateContentReady, @"catalog", @"分类待验证", catMs, 0, 0);
                return;
            }
            NSArray *catItems = [catResult[@"items"] isKindOfClass:NSArray.class] ? catResult[@"items"] : @[];
            for (id row in catItems) {
                if ([row isKindOfClass:NSDictionary.class] && [row[@"id"] description].length) {
                    probeItemDetail(row);
                    return;
                }
            }
            finish(ResourcePlayabilityStateUnplayable, @"catalog", @"分类无影片", catMs, 0, 0);
        }];
    }];
}

#pragma mark - Public single-item probes

- (void)probeSubscriptionURL:(NSString *)urlString
                  completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    NSUInteger gen = self.generation;
    NSString *key = [ResourcePlayabilityStore keyForSubscriptionURL:urlString];
    [self probePlaylistURL:urlString storeKey:key catalogID:nil userAgent:nil generation:gen completion:completion];
}

- (void)probePluginService:(NSDictionary *)service
                completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    if (![service isKindOfClass:NSDictionary.class]) { if (completion) completion(nil); return; }
    NSString *sid = PlayabilityTrim(service[@"id"]);
    NSString *key = [ResourcePlayabilityStore keyForPluginServiceID:sid];
    if (!key.length) { if (completion) completion(nil); return; }
    if (![PyHost isRunningServiceIdentifier:sid]) {
        [[ResourcePlayabilityStore shared] recordKey:key state:ResourcePlayabilityStateUnknown stage:@"reachability" reason:@"服务未启动" latencyMs:0 probeMode:@"quick" sampleCount:0 sampleOkCount:0 catalogID:nil];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:key]);
        return;
    }
    NSString *subURL = [ServiceStore subscriptionURLForService:service] ?: @"";
    NSString *kind = [ServiceStore resourceKindForService:service subscriptionURL:subURL];
    if ([kind isEqualToString:@"live"] && subURL.length) {
        [self probePlaylistURL:subURL storeKey:key catalogID:nil userAgent:nil generation:self.generation completion:completion];
        return;
    }
    NSInteger port = [service[@"port"] integerValue];
    if (port <= 0) {
        [[ResourcePlayabilityStore shared] recordKey:key state:ResourcePlayabilityStateUnplayable stage:@"reachability" reason:@"端口无效" latencyMs:0 probeMode:@"deep" sampleCount:0 sampleOkCount:0 catalogID:nil];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:key]);
        return;
    }
    MediaAPIClient *client = [[MediaAPIClient alloc] initWithPort:port requestTimeout:8.0];
    [self probeVODClient:client storeKey:key catalogID:nil probeMode:@"deep" generation:self.generation startedAt:CACurrentMediaTime() completion:completion];
}

- (void)probeCatalogSite:(NSDictionary *)site
                 catalog:(NSDictionary *)catalog
                    deep:(BOOL)deep
              completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    [self probeCatalogSite:site catalog:catalog deep:deep generation:self.generation completion:completion];
}

- (void)probeCatalogSite:(NSDictionary *)site
                 catalog:(NSDictionary *)catalog
                    deep:(BOOL)deep
              generation:(NSUInteger)generation
              completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    if (![site isKindOfClass:NSDictionary.class] || ![catalog isKindOfClass:NSDictionary.class]) {
        if (completion) completion(nil);
        return;
    }
    NSString *catalogID = PlayabilityTrim(catalog[@"id"]);
    NSString *siteKey = PlayabilityTrim(site[@"key"]);
    NSString *storeKey = [ResourcePlayabilityStore keyForCatalogID:catalogID siteKey:siteKey];
    if (!storeKey.length) { if (completion) completion(nil); return; }
    if (![site[@"supported"] boolValue]) {
        [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateUnplayable stage:@"reachability" reason:@"当前平台不支持" latencyMs:0 probeMode:@"quick" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
        return;
    }
    NSString *apiKind = PlayabilityTrim(site[@"apiKind"]);
    if ([apiKind isEqualToString:@"douban-index"]) {
        [[ResourcePlayabilityStore shared] recordKey:storeKey state:ResourcePlayabilityStateIndexOnly stage:@"catalog" reason:@"片名索引" latencyMs:0 probeMode:@"quick" sampleCount:0 sampleOkCount:0 catalogID:catalogID];
        if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
        return;
    }
    if ([apiKind isEqualToString:@"tvbox-api"] || [apiKind isEqualToString:@"maccms-api"]) {
        NSDictionary *source = PlayabilityMediaSourceForCatalogSite(site, catalog);
        MediaAPIClient *client = [[MediaAPIClient alloc] initWithTVBoxSource:source];
        [self probeVODClient:client storeKey:storeKey catalogID:catalogID probeMode:@"deep" generation:generation startedAt:CACurrentMediaTime() completion:completion];
        return;
    }
    if ([apiKind isEqualToString:@"jar-bridge"]) {
        NSDictionary *source = PlayabilityMediaSourceForCatalogSite(site, catalog);
        if (!deep) {
            NSDictionary *jarRef = [source[@"jar"] isKindOfClass:NSDictionary.class] ? source[@"jar"] : nil;
            NSString *jarURL = PlayabilityTrim(jarRef[@"url"]);
            BOOL validRef = jarURL.length > 0 && ([jarURL hasPrefix:@"http://"] || [jarURL hasPrefix:@"https://"] || [jarURL hasPrefix:@"file://"]);
            [[ResourcePlayabilityStore shared] recordKey:storeKey
                                                   state:validRef ? ResourcePlayabilityStateContentReady : ResourcePlayabilityStateUnplayable
                                                   stage:@"reachability"
                                                  reason:validRef ? @"JAR待深度探测" : @"缺少有效JAR地址"
                                               latencyMs:0
                                               probeMode:@"quick"
                                             sampleCount:0
                                           sampleOkCount:0
                                               catalogID:catalogID];
            if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
            return;
        }
        MediaAPIClient *client = [[MediaAPIClient alloc] initWithTVBoxSource:source];
        [self probeVODClient:client storeKey:storeKey catalogID:catalogID probeMode:@"deep" generation:generation startedAt:CACurrentMediaTime() completion:completion];
        return;
    }
    // Script / plugin site inside catalog: check if already imported & running
    NSDictionary *matchedService = nil;
    for (NSDictionary *svc in [ServiceStore services]) {
        NSString *svcCat = PlayabilityTrim(svc[@"tvboxCatalogID"]);
        if ([svcCat isEqualToString:catalogID] && [PlayabilityTrim(svc[@"tvboxSiteKey"]) isEqualToString:siteKey]) {
            matchedService = svc;
            break;
        }
    }
    if (matchedService && [PyHost isRunningServiceIdentifier:matchedService[@"id"]]) {
        NSInteger port = [matchedService[@"port"] integerValue];
        if (port > 0) {
            MediaAPIClient *client = [[MediaAPIClient alloc] initWithPort:port requestTimeout:8.0];
            [self probeVODClient:client storeKey:storeKey catalogID:catalogID probeMode:@"deep" generation:generation startedAt:CACurrentMediaTime() completion:completion];
            return;
        }
    }
    [[ResourcePlayabilityStore shared] recordKey:storeKey
                                           state:ResourcePlayabilityStateContentReady
                                           stage:@"reachability"
                                          reason:matchedService ? @"脚本未启动" : @"按需脚本站点"
                                       latencyMs:0
                                       probeMode:@"quick"
                                     sampleCount:0
                                   sampleOkCount:0
                                       catalogID:catalogID];
    if (completion) completion([[ResourcePlayabilityStore shared] recordForKey:storeKey]);
}

- (void)probeCatalogLive:(NSDictionary *)live
                 catalog:(NSDictionary *)catalog
              completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    [self probeCatalogLive:live catalog:catalog generation:self.generation completion:completion];
}

- (void)probeCatalogLive:(NSDictionary *)live
                 catalog:(NSDictionary *)catalog
              generation:(NSUInteger)generation
              completion:(void (^)(NSDictionary<NSString *, id> * _Nullable record))completion {
    if (![live isKindOfClass:NSDictionary.class] || ![catalog isKindOfClass:NSDictionary.class]) {
        if (completion) completion(nil);
        return;
    }
    NSString *catalogID = PlayabilityTrim(catalog[@"id"]);
    NSString *url = PlayabilityTrim(live[@"url"]);
    NSString *storeKey = [ResourcePlayabilityStore keyForCatalogID:catalogID liveURL:url];
    NSString *ua = PlayabilityTrim(live[@"ua"]);
    [self probePlaylistURL:url storeKey:storeKey catalogID:catalogID userAgent:ua.length ? ua : nil generation:generation completion:completion];
}

#pragma mark - Batch catalog probing

- (void)probeCatalog:(NSDictionary *)catalog
      includeDeepJAR:(BOOL)includeDeepJAR
        playbackBusy:(BOOL (^)(void))playbackBusy
            progress:(void (^)(NSUInteger completed, NSUInteger total))progress
          completion:(void (^)(NSDictionary<NSString *, id> *summary))completion {
    [self cancel];
    if (![catalog isKindOfClass:NSDictionary.class]) {
        if (completion) completion(@{@"totalCount": @0});
        return;
    }
    NSMutableArray<NSDictionary *> *queue = [NSMutableArray array];
    NSArray *sites = [catalog[@"sites"] isKindOfClass:NSArray.class] ? catalog[@"sites"] : @[];
    for (id rawSite in sites) {
        if (![rawSite isKindOfClass:NSDictionary.class] || ![rawSite[@"supported"] boolValue]) continue;
        BOOL heavy = includeDeepJAR && [PlayabilityTrim(rawSite[@"apiKind"]) isEqualToString:@"jar-bridge"];
        [queue addObject:@{@"kind": @"site", @"row": rawSite, @"heavy": @(heavy)}];
    }
    NSArray *lives = [catalog[@"lives"] isKindOfClass:NSArray.class] ? catalog[@"lives"] : @[];
    for (id rawLive in lives) {
        if (![rawLive isKindOfClass:NSDictionary.class] || ![rawLive[@"supported"] boolValue]) continue;
        [queue addObject:@{@"kind": @"live", @"row": rawLive, @"heavy": @NO}];
    }
    if (!queue.count) {
        if (completion) completion([[ResourcePlayabilityStore shared] summaryForCatalog:catalog]);
        return;
    }
    self.running = YES;
    self.batchCatalog = [catalog copy];
    self.batchIncludeDeepJAR = includeDeepJAR;
    self.batchPlaybackBusy = playbackBusy;
    self.batchProgress = progress;
    self.batchCompletion = completion;
    self.pendingBatchItems = queue;
    self.batchCompletedCount = 0;
    self.batchTotalCount = queue.count;
    self.activeBatchCount = 0;
    self.activeHeavyCount = 0;
    [self pumpBatchForGeneration:self.generation];
}

- (void)pumpBatchForGeneration:(NSUInteger)generation {
    if (generation != self.generation) return;
    if (!self.pendingBatchItems.count && self.activeBatchCount == 0) {
        self.running = NO;
        NSDictionary *summary = [[ResourcePlayabilityStore shared] summaryForCatalog:self.batchCatalog];
        void (^done)(NSDictionary *) = self.batchCompletion;
        self.batchCompletion = nil;
        self.batchProgress = nil;
        self.batchPlaybackBusy = nil;
        if (done) done(summary);
        return;
    }
    if (self.pendingBatchItems.count && self.batchPlaybackBusy && self.batchPlaybackBusy()) {
        if (!self.batchDeferred) {
            self.batchDeferred = YES;
            __weak typeof(self) weakSelf = self;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), dispatch_get_main_queue(), ^{
                ResourcePlayabilityProber *owner = weakSelf;
                if (!owner || owner.generation != generation) return;
                owner.batchDeferred = NO;
                [owner pumpBatchForGeneration:generation];
            });
        }
        return;
    }
    while (self.pendingBatchItems.count && self.activeBatchCount < 3) {
        NSUInteger pickIndex = NSNotFound;
        for (NSUInteger i = 0; i < self.pendingBatchItems.count; i++) {
            BOOL heavy = [self.pendingBatchItems[i][@"heavy"] boolValue];
            if (!heavy || self.activeHeavyCount == 0) {
                pickIndex = i;
                break;
            }
        }
        if (pickIndex == NSNotFound) break;
        NSDictionary *taskItem = self.pendingBatchItems[pickIndex];
        [self.pendingBatchItems removeObjectAtIndex:pickIndex];
        BOOL heavy = [taskItem[@"heavy"] boolValue];
        self.activeBatchCount++;
        if (heavy) self.activeHeavyCount++;

        __weak typeof(self) weakSelf = self;
        void (^itemDone)(NSDictionary *) = ^(__unused NSDictionary *record) {
            ResourcePlayabilityProber *owner = weakSelf;
            if (!owner || owner.generation != generation) return;
            if (owner.activeBatchCount > 0) owner.activeBatchCount--;
            if (heavy && owner.activeHeavyCount > 0) owner.activeHeavyCount--;
            owner.batchCompletedCount++;
            if (owner.batchProgress) owner.batchProgress(owner.batchCompletedCount, owner.batchTotalCount);
            [owner pumpBatchForGeneration:generation];
        };

        if ([taskItem[@"kind"] isEqualToString:@"live"]) {
            [self probeCatalogLive:taskItem[@"row"] catalog:self.batchCatalog generation:generation completion:itemDone];
        } else {
            [self probeCatalogSite:taskItem[@"row"] catalog:self.batchCatalog deep:self.batchIncludeDeepJAR generation:generation completion:itemDone];
        }
    }
}

@end
