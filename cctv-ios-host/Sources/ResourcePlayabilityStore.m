#import "ResourcePlayabilityStore.h"

NSNotificationName const ResourcePlayabilityDidUpdateNotification = @"ResourcePlayabilityDidUpdateNotification";

static NSUInteger const ResourcePlayabilityRecordLimit = 512;
static NSTimeInterval const ResourcePlayabilityExpirySeconds = 7.0 * 24.0 * 3600.0;
static NSTimeInterval const ResourcePlayabilityPlaybackGraceSeconds = 5.0 * 60.0;

@interface ResourcePlayabilityStore ()
@property(nonatomic, strong) NSLock *lock;
@property(nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary<NSString *, id> *> *records;
@property(nonatomic, strong) dispatch_queue_t persistenceQueue;
@property(nonatomic, copy) NSString *storagePath;
@property(nonatomic) BOOL writeScheduled;
@property(nonatomic) NSUInteger clearEpoch;
- (void)loadPersistedAsync;
- (void)schedulePersist;
@end

@implementation ResourcePlayabilityStore

+ (instancetype)shared {
    static ResourcePlayabilityStore *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [self new]; });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) {
        _lock = [NSLock new];
        _records = [NSMutableDictionary dictionary];
        _persistenceQueue = dispatch_queue_create("com.cctvhost.resource-playability.store",
                                                  dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        NSURL *support = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
        NSURL *dir = [support URLByAppendingPathComponent:@"CCTVHost" isDirectory:YES];
        if (dir) {
            [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:NULL];
            _storagePath = [[dir URLByAppendingPathComponent:@"ResourcePlayability-v1.json"] path];
        }
        [self loadPersistedAsync];
    }
    return self;
}

+ (NSString *)trimmedString:(id)value {
    if (![value isKindOfClass:NSString.class]) return @"";
    return [(NSString *)value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}

+ (NSString *)keyForSubscriptionURL:(NSString *)url {
    NSString *clean = [self trimmedString:url];
    return clean.length ? [@"sub:" stringByAppendingString:clean] : @"";
}

+ (NSString *)keyForPluginServiceID:(NSString *)serviceID {
    NSString *clean = [self trimmedString:serviceID];
    if ([clean hasPrefix:@"plugin:"]) return clean;
    return clean.length ? [@"plugin:" stringByAppendingString:clean] : @"";
}

+ (NSString *)keyForCatalogID:(NSString *)catalogID siteKey:(NSString *)siteKey {
    NSString *cat = [self trimmedString:catalogID];
    NSString *key = [self trimmedString:siteKey];
    if (!cat.length || !key.length) return @"";
    return [NSString stringWithFormat:@"site:%@:%@", cat, key];
}

+ (NSString *)keyForCatalogID:(NSString *)catalogID liveURL:(NSString *)liveURL {
    NSString *cat = [self trimmedString:catalogID];
    NSString *url = [self trimmedString:liveURL];
    if (!cat.length || !url.length) return @"";
    return [NSString stringWithFormat:@"live:%@:%@", cat, url];
}

+ (NSString *)keyForMediaSource:(NSDictionary *)source {
    if (![source isKindOfClass:NSDictionary.class]) return @"";
    NSString *catalogID = [self trimmedString:source[@"catalogID"]];
    if (!catalogID.length) catalogID = [self trimmedString:source[@"tvboxCatalogID"]];
    NSString *siteKey = [self trimmedString:source[@"tvboxSiteKey"]];
    if (catalogID.length && siteKey.length) {
        return [self keyForCatalogID:catalogID siteKey:siteKey];
    }
    NSString *sourceID = [self trimmedString:source[@"id"]];
    if (!sourceID.length) return @"";
    for (NSString *prefix in @[@"tvbox-api:", @"maccms-api:", @"jar-bridge:", @"douban-index:"]) {
        if ([sourceID hasPrefix:prefix]) {
            NSString *rest = [sourceID substringFromIndex:prefix.length];
            NSRange sep = [rest rangeOfString:@":"];
            if (sep.location != NSNotFound && sep.location > 0 && sep.location + 1 < rest.length) {
                NSString *cat = [rest substringToIndex:sep.location];
                NSString *key = [rest substringFromIndex:sep.location + 1];
                return [self keyForCatalogID:cat siteKey:key];
            }
        }
    }
    return [self keyForPluginServiceID:sourceID];
}

+ (NSString *)keyForConfigProfile:(NSDictionary *)profile {
    if (![profile isKindOfClass:NSDictionary.class]) return @"";
    NSString *source = [self trimmedString:profile[@"source"]];
    if (!source.length) return @"";
    if ([source hasPrefix:@"tvbox:"]) return @"";
    if ([source hasPrefix:@"plugin:"]) return source;
    return [self keyForSubscriptionURL:source];
}

+ (NSString *)stateNameForState:(ResourcePlayabilityState)state {
    switch (state) {
        case ResourcePlayabilityStatePlayable: return @"playable";
        case ResourcePlayabilityStateContentReady: return @"content_ready";
        case ResourcePlayabilityStateIndexOnly: return @"index_only";
        case ResourcePlayabilityStateUnplayable: return @"unplayable";
        case ResourcePlayabilityStateUnknown:
        default: return @"unknown";
    }
}

+ (ResourcePlayabilityState)stateFromName:(NSString *)name {
    NSString *lower = [[self trimmedString:name] lowercaseString];
    if ([lower isEqualToString:@"playable"]) return ResourcePlayabilityStatePlayable;
    if ([lower isEqualToString:@"content_ready"]) return ResourcePlayabilityStateContentReady;
    if ([lower isEqualToString:@"index_only"]) return ResourcePlayabilityStateIndexOnly;
    if ([lower isEqualToString:@"unplayable"]) return ResourcePlayabilityStateUnplayable;
    return ResourcePlayabilityStateUnknown;
}

+ (NSString *)badgeTextForRecord:(NSDictionary<NSString *, id> *)record {
    if (![record isKindOfClass:NSDictionary.class]) return @"未检测";
    ResourcePlayabilityState state = [self stateFromName:record[@"state"]];
    NSInteger ms = [record[@"latencyMs"] respondsToSelector:@selector(integerValue)] ? [record[@"latencyMs"] integerValue] : 0;
    NSString *latText = ms >= 1000 ? [NSString stringWithFormat:@"%.1fs", ms / 1000.0] : (ms > 0 ? [NSString stringWithFormat:@"%ldms", (long)ms] : @"");
    NSString *reason = [self trimmedString:record[@"reason"]];
    BOOL expired = [record[@"expired"] boolValue];
    NSString *prefix = expired ? @"需复测 · " : @"";
    switch (state) {
        case ResourcePlayabilityStatePlayable:
            return latText.length ? [NSString stringWithFormat:@"%@可播 · %@", prefix, latText] : [NSString stringWithFormat:@"%@可播", prefix];
        case ResourcePlayabilityStateContentReady:
            if (reason.length) return [NSString stringWithFormat:@"%@内容可用 · %@", prefix, reason];
            return latText.length ? [NSString stringWithFormat:@"%@内容可用 · %@", prefix, latText] : [NSString stringWithFormat:@"%@内容可用", prefix];
        case ResourcePlayabilityStateIndexOnly:
            return @"仅索引";
        case ResourcePlayabilityStateUnplayable:
            return reason.length ? [NSString stringWithFormat:@"%@不可播 · %@", prefix, reason] : [NSString stringWithFormat:@"%@不可播", prefix];
        case ResourcePlayabilityStateUnknown:
        default:
            return @"未检测";
    }
}

- (void)loadPersistedAsync {
    if (!self.storagePath.length) return;
    [self.lock lock];
    NSUInteger startEpoch = self.clearEpoch;
    [self.lock unlock];
    NSString *path = self.storagePath;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.persistenceQueue, ^{
        NSData *data = [NSData dataWithContentsOfFile:path options:NSDataReadingMappedIfSafe error:NULL];
        if (!data.length) return;
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (![json isKindOfClass:NSDictionary.class]) return;
        NSDictionary *rawRecords = [json[@"records"] isKindOfClass:NSDictionary.class] ? json[@"records"] : nil;
        if (!rawRecords.count) return;
        ResourcePlayabilityStore *owner = weakSelf;
        if (!owner) return;
        [owner.lock lock];
        if (owner.clearEpoch == startEpoch) {
            for (id k in rawRecords) {
                if (![k isKindOfClass:NSString.class]) continue;
                id v = rawRecords[k];
                if ([v isKindOfClass:NSDictionary.class] && !owner.records[k]) {
                    owner.records[k] = v;
                }
            }
        }
        [owner.lock unlock];
        dispatch_async(dispatch_get_main_queue(), ^{
            [NSNotificationCenter.defaultCenter postNotificationName:ResourcePlayabilityDidUpdateNotification object:owner userInfo:@{@"bulk": @YES}];
        });
    });
}

- (void)schedulePersist {
    if (!self.storagePath.length) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.persistenceQueue, ^{
        ResourcePlayabilityStore *owner = weakSelf;
        if (!owner || owner.writeScheduled) return;
        owner.writeScheduled = YES;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(800 * NSEC_PER_MSEC)), owner.persistenceQueue, ^{
            ResourcePlayabilityStore *strong = weakSelf;
            if (!strong) return;
            [strong.lock lock];
            NSDictionary *snapshot = [strong.records copy];
            [strong.lock unlock];
            NSDictionary *payload = @{@"version": @1, @"records": snapshot ?: @{}};
            NSData *data = [NSJSONSerialization isValidJSONObject:payload] ? [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL] : nil;
            if (data.length) {
                [data writeToFile:strong.storagePath options:NSDataWritingAtomic error:NULL];
            }
            strong.writeScheduled = NO;
        });
    });
}

- (NSDictionary<NSString *, id> *)recordForKey:(NSString *)key {
    NSString *clean = [ResourcePlayabilityStore trimmedString:key];
    if (!clean.length) return nil;
    [self.lock lock];
    NSDictionary *raw = self.records[clean];
    [self.lock unlock];
    if (![raw isKindOfClass:NSDictionary.class]) return nil;
    NSTimeInterval probedAt = [raw[@"probedAt"] respondsToSelector:@selector(doubleValue)] ? [raw[@"probedAt"] doubleValue] : 0;
    BOOL expired = probedAt > 0 && (NSDate.date.timeIntervalSince1970 - probedAt) > ResourcePlayabilityExpirySeconds;
    if (!expired) return raw;
    NSMutableDictionary *copy = [raw mutableCopy];
    copy[@"expired"] = @YES;
    return copy.copy;
}

- (ResourcePlayabilityState)stateForKey:(NSString *)key {
    NSDictionary *record = [self recordForKey:key];
    if (!record) return ResourcePlayabilityStateUnknown;
    return [ResourcePlayabilityStore stateFromName:record[@"state"]];
}

- (void)recordKey:(NSString *)key
            state:(ResourcePlayabilityState)state
            stage:(NSString *)stage
           reason:(NSString *)reason
        latencyMs:(NSInteger)latencyMs
        probeMode:(NSString *)probeMode
      sampleCount:(NSUInteger)sampleCount
    sampleOkCount:(NSUInteger)sampleOkCount
        catalogID:(NSString *)catalogID {
    NSString *cleanKey = [ResourcePlayabilityStore trimmedString:key];
    if (!cleanKey.length) return;
    NSString *cleanReason = [ResourcePlayabilityStore trimmedString:reason];
    if (cleanReason.length > 64) cleanReason = [cleanReason substringToIndex:64];
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    NSMutableDictionary *entry = [@{
        @"state": [ResourcePlayabilityStore stateNameForState:state],
        @"stage": [ResourcePlayabilityStore trimmedString:stage].length ? [ResourcePlayabilityStore trimmedString:stage] : @"unknown",
        @"reason": cleanReason,
        @"latencyMs": @(MAX(0, latencyMs)),
        @"probedAt": @(now),
        @"probeMode": [ResourcePlayabilityStore trimmedString:probeMode].length ? [ResourcePlayabilityStore trimmedString:probeMode] : @"quick",
        @"sampleCount": @(sampleCount),
        @"sampleOkCount": @(sampleOkCount),
    } mutableCopy];
    NSString *cleanCatalogID = [ResourcePlayabilityStore trimmedString:catalogID];
    if (cleanCatalogID.length) entry[@"catalogID"] = cleanCatalogID;

    [self.lock lock];
    self.records[cleanKey] = entry.copy;
    if (self.records.count > ResourcePlayabilityRecordLimit) {
        NSArray<NSString *> *sortedKeys = [self.records keysSortedByValueUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double ta = [a[@"probedAt"] doubleValue], tb = [b[@"probedAt"] doubleValue];
            return ta < tb ? NSOrderedAscending : (ta > tb ? NSOrderedDescending : NSOrderedSame);
        }];
        NSUInteger excess = self.records.count - ResourcePlayabilityRecordLimit;
        for (NSUInteger i = 0; i < excess && i < sortedKeys.count; i++) {
            [self.records removeObjectForKey:sortedKeys[i]];
        }
    }
    [self.lock unlock];
    [self schedulePersist];

    NSMutableDictionary *userInfo = [@{@"key": cleanKey, @"state": entry[@"state"]} mutableCopy];
    if (cleanCatalogID.length) userInfo[@"catalogID"] = cleanCatalogID;
    dispatch_async(dispatch_get_main_queue(), ^{
        [NSNotificationCenter.defaultCenter postNotificationName:ResourcePlayabilityDidUpdateNotification object:self userInfo:userInfo];
    });
}

- (void)recordPlaybackFirstFrameForSource:(NSDictionary *)source latencyMs:(NSInteger)latencyMs {
    NSString *key = [ResourcePlayabilityStore keyForMediaSource:source];
    if (!key.length) return;
    NSString *catalogID = [ResourcePlayabilityStore trimmedString:source[@"catalogID"]];
    if (!catalogID.length) catalogID = [ResourcePlayabilityStore trimmedString:source[@"tvboxCatalogID"]];
    [self recordKey:key
              state:ResourcePlayabilityStatePlayable
              stage:@"playback_first_frame"
             reason:@"实测已出首帧"
          latencyMs:latencyMs
          probeMode:@"playback"
        sampleCount:1
      sampleOkCount:1
          catalogID:catalogID];
}

- (void)recordPlaybackTerminalFailureForSource:(NSDictionary *)source failureKind:(NSString *)failureKind {
    NSString *key = [ResourcePlayabilityStore keyForMediaSource:source];
    if (!key.length) return;
    NSDictionary *existing = [self recordForKey:key];
    if (existing && [ResourcePlayabilityStore stateFromName:existing[@"state"]] == ResourcePlayabilityStatePlayable &&
        [existing[@"probeMode"] isEqualToString:@"playback"]) {
        NSTimeInterval age = NSDate.date.timeIntervalSince1970 - [existing[@"probedAt"] doubleValue];
        if (age >= 0 && age < ResourcePlayabilityPlaybackGraceSeconds) {
            return;
        }
    }
    NSString *catalogID = [ResourcePlayabilityStore trimmedString:source[@"catalogID"]];
    if (!catalogID.length) catalogID = [ResourcePlayabilityStore trimmedString:source[@"tvboxCatalogID"]];
    NSString *reason = [ResourcePlayabilityStore trimmedString:failureKind];
    if (!reason.length) reason = @"播放失败";
    [self recordKey:key
              state:ResourcePlayabilityStateUnplayable
              stage:@"playback_failed"
             reason:reason
          latencyMs:0
          probeMode:@"playback"
        sampleCount:1
      sampleOkCount:0
          catalogID:catalogID];
}

- (NSDictionary<NSString *, id> *)summaryForCatalog:(NSDictionary *)catalog {
    NSString *catalogID = [ResourcePlayabilityStore trimmedString:catalog[@"id"]];
    NSArray *sites = [catalog[@"sites"] isKindOfClass:NSArray.class] ? catalog[@"sites"] : @[];
    NSArray *lives = [catalog[@"lives"] isKindOfClass:NSArray.class] ? catalog[@"lives"] : @[];
    NSUInteger playable = 0, contentReady = 0, indexOnly = 0, unplayable = 0, unknown = 0, total = 0;
    NSTimeInterval latest = 0;
    for (id rawSite in sites) {
        if (![rawSite isKindOfClass:NSDictionary.class] || ![rawSite[@"supported"] boolValue]) continue;
        total++;
        NSString *apiKind = [ResourcePlayabilityStore trimmedString:rawSite[@"apiKind"]];
        NSString *key = [ResourcePlayabilityStore keyForCatalogID:catalogID siteKey:rawSite[@"key"]];
        NSDictionary *rec = key.length ? [self recordForKey:key] : nil;
        ResourcePlayabilityState st = rec ? [ResourcePlayabilityStore stateFromName:rec[@"state"]] : ResourcePlayabilityStateUnknown;
        if (st == ResourcePlayabilityStateUnknown && [apiKind isEqualToString:@"douban-index"]) {
            st = ResourcePlayabilityStateIndexOnly;
        }
        double ts = [rec[@"probedAt"] doubleValue];
        if (ts > latest) latest = ts;
        switch (st) {
            case ResourcePlayabilityStatePlayable: playable++; break;
            case ResourcePlayabilityStateContentReady: contentReady++; break;
            case ResourcePlayabilityStateIndexOnly: indexOnly++; break;
            case ResourcePlayabilityStateUnplayable: unplayable++; break;
            default: unknown++; break;
        }
    }
    for (id rawLive in lives) {
        if (![rawLive isKindOfClass:NSDictionary.class] || ![rawLive[@"supported"] boolValue]) continue;
        total++;
        NSString *key = [ResourcePlayabilityStore keyForCatalogID:catalogID liveURL:rawLive[@"url"]];
        NSDictionary *rec = key.length ? [self recordForKey:key] : nil;
        ResourcePlayabilityState st = rec ? [ResourcePlayabilityStore stateFromName:rec[@"state"]] : ResourcePlayabilityStateUnknown;
        double ts = [rec[@"probedAt"] doubleValue];
        if (ts > latest) latest = ts;
        switch (st) {
            case ResourcePlayabilityStatePlayable: playable++; break;
            case ResourcePlayabilityStateContentReady: contentReady++; break;
            case ResourcePlayabilityStateIndexOnly: indexOnly++; break;
            case ResourcePlayabilityStateUnplayable: unplayable++; break;
            default: unknown++; break;
        }
    }
    NSUInteger probed = total >= unknown ? (total - unknown) : 0;
    return @{
        @"playableCount": @(playable),
        @"contentReadyCount": @(contentReady),
        @"indexOnlyCount": @(indexOnly),
        @"unplayableCount": @(unplayable),
        @"unknownCount": @(unknown),
        @"probedCount": @(probed),
        @"totalCount": @(total),
        @"latestProbedAt": @(latest),
    };
}

- (void)removeRecordForKey:(NSString *)key {
    NSString *clean = [ResourcePlayabilityStore trimmedString:key];
    if (!clean.length) return;
    [self.lock lock];
    [self.records removeObjectForKey:clean];
    [self.lock unlock];
    [self schedulePersist];
}

- (void)clear {
    [self.lock lock];
    self.clearEpoch++;
    [self.records removeAllObjects];
    [self.lock unlock];
    [self schedulePersist];
}

@end
