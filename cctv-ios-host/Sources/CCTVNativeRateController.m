#import "CCTVNativeRateController.h"
#import <objc/message.h>
#include <math.h>
#include <string.h>

NSString *const CCTVNativePreferredRatePreferenceKey = @"cctv.nativePreferredRate.v1";
NSString *const CCTVNativeRateTierMax = @"MAX";
NSString *const CCTVNativeRateTier4K = @"4K";
NSString *const CCTVNativeRateTier1080P50 = @"HSDH";
NSString *const CCTVNativeRateTier1080P = @"HSD";
NSString *const CCTVNativeRateTier720P = @"SD";
NSString *const CCTVNativeRateTier540P = @"HD";
NSString *const CCTVNativeRateTier360P = @"LD";
NSString *const CCTVNativeRateTierAuto = @"AD";

static NSString *const kSDKOptDefaultRate = @"CNPlayerConfigOptionKey_DefaultRate";
static NSString *const kSDKOptVipRatePermission = @"CNPlayerConfigOptionKey_VipRatePermission";
static NSString *const kSDKOptLiveBitrateADRange = @"CNPlayerConfigOptionKey_LIVEBitrate_ADRange";
static NSString *const kSDKOptCDNBitrateInfo = @"CNPlayerConfigOptionKey_CDNBitrate_info";
static NSString *const kSDKOptRateNameInfo = @"CNPlayerConfigOptionKey_RateName_info";
static NSString *const kSDKOptRateBitrateInfo = @"CNPlayerConfigOptionKey_RateBitrate_info";

@interface CCTVNativeRateController ()
@property (nonatomic, copy, readwrite) NSString *activeChannelID;
@property (nonatomic, copy, readwrite) NSString *activeTierID;
@property (nonatomic, copy, readwrite) NSString *activeBitrateWindow;
@property (nonatomic, copy, readwrite) NSArray<NSDictionary *> *observedVideoTracks;
@property (nonatomic, assign, readwrite) NSInteger selectedTrackIndex;
@end

@implementation CCTVNativeRateController

- (instancetype)init {
    if ((self = [super init])) {
        _activeTierID = [CCTVNativeRateController preferredTierID];
        _activeBitrateWindow = @"";
        _observedVideoTracks = @[];
        _selectedTrackIndex = -1;
    }
    return self;
}

#pragma mark - Tier Catalog & Preferences

+ (NSArray<NSDictionary *> *)allTierDefinitions {
    static NSArray<NSDictionary *> *defs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        defs = @[
            @{@"id": CCTVNativeRateTierMax, @"title": @"最高画质（推荐）", @"short": @"最高", @"subtitle": @"自动锁定源站最高分辨率与码率（至 4K / 1080P）", @"sdkRate": @"AD", @"window": @"b=200-25000", @"maxKbps": @25000, @"maxHeight": @0, @"maxBps": @0, @"icon": @"sparkles"},
            @{@"id": CCTVNativeRateTier4K, @"title": @"4K 超高清", @"short": @"4K", @"subtitle": @"2160P 超高清原画（约 8–18 Mbps，无 4K 时取最高可用）", @"sdkRate": @"4K", @"window": @"b=200-20000", @"maxKbps": @20000, @"maxHeight": @2160, @"maxBps": @20000000, @"icon": @"4k.tv"},
            @{@"id": CCTVNativeRateTier1080P50, @"title": @"1080P 高帧率", @"short": @"1080P50", @"subtitle": @"1080P 50帧高码率（约 3.5–6 Mbps）", @"sdkRate": @"HSDH", @"window": @"b=200-8000", @"maxKbps": @8000, @"maxHeight": @1080, @"maxBps": @8000000, @"icon": @"tv.fill"},
            @{@"id": CCTVNativeRateTier1080P, @"title": @"1080P 超清", @"short": @"1080P", @"subtitle": @"1080P 蓝光画质（约 2.2–3.6 Mbps）", @"sdkRate": @"HSD", @"window": @"b=200-4000", @"maxKbps": @4000, @"maxHeight": @1080, @"maxBps": @4000000, @"icon": @"tv"},
            @{@"id": CCTVNativeRateTier720P, @"title": @"720P 高清", @"short": @"720P", @"subtitle": @"720P 高清均衡（约 1.6–2.2 Mbps）", @"sdkRate": @"SD", @"window": @"b=200-2200", @"maxKbps": @2200, @"maxHeight": @720, @"maxBps": @2200000, @"icon": @"display"},
            @{@"id": CCTVNativeRateTier540P, @"title": @"540P 标清", @"short": @"540P", @"subtitle": @"540P 标清流畅（约 1.3–1.6 Mbps）", @"sdkRate": @"HD", @"window": @"b=200-1600", @"maxKbps": @1600, @"maxHeight": @576, @"maxBps": @1600000, @"icon": @"rectangle.on.rectangle"},
            @{@"id": CCTVNativeRateTier360P, @"title": @"360P 流畅", @"short": @"360P", @"subtitle": @"移动网络省流优先（约 0.4–0.7 Mbps）", @"sdkRate": @"LD", @"window": @"b=200-700", @"maxKbps": @700, @"maxHeight": @360, @"maxBps": @700000, @"icon": @"tortoise"},
            @{@"id": CCTVNativeRateTierAuto, @"title": @"自动（自适应）", @"short": @"自动", @"subtitle": @"宽码率区间随实时网速动态升降档（ABR）", @"sdkRate": @"AD", @"window": @"b=200-25000", @"maxKbps": @25000, @"maxHeight": @0, @"maxBps": @0, @"icon": @"waveform.path.ecg"}
        ];
    });
    return defs;
}

+ (NSDictionary *)definitionForTierID:(NSString *)tierID {
    NSString *key = [tierID isKindOfClass:NSString.class] ? tierID : @"";
    for (NSDictionary *d in [self allTierDefinitions]) {
        if ([d[@"id"] isEqualToString:key]) return d;
    }
    return [self allTierDefinitions].firstObject;
}

+ (NSString *)preferredTierID {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:CCTVNativePreferredRatePreferenceKey];
    if (saved.length) {
        for (NSDictionary *d in [self allTierDefinitions]) {
            if ([d[@"id"] isEqualToString:saved]) return saved;
        }
    }
    return CCTVNativeRateTierMax;
}

+ (void)setPreferredTierID:(NSString *)tierID {
    NSDictionary *def = [self definitionForTierID:tierID];
    [NSUserDefaults.standardUserDefaults setObject:def[@"id"] forKey:CCTVNativePreferredRatePreferenceKey];
}

+ (NSString *)displayTitleForTierID:(NSString *)tierID {
    return [self definitionForTierID:tierID][@"title"] ?: @"最高画质（推荐）";
}

+ (NSString *)shortBadgeForTierID:(NSString *)tierID {
    return [self definitionForTierID:tierID][@"short"] ?: @"最高";
}

+ (BOOL)isNarrowBitrateChannelID:(NSString *)channelID {
    NSString *lower = [channelID isKindOfClass:NSString.class] ? channelID.lowercaseString : @"";
    return [lower isEqualToString:@"cctv3"] || [lower isEqualToString:@"cctv6"] || [lower isEqualToString:@"cctv8"];
}

+ (NSString *)bitrateWindowForTierID:(NSString *)tierID channelID:(NSString *)channelID {
    if ([self isNarrowBitrateChannelID:channelID]) return @"b=200-1200";
    NSDictionary *def = [self definitionForTierID:tierID];
    return def[@"window"] ?: @"b=200-25000";
}

+ (NSInteger)maxKbpsFromWindowString:(NSString *)window {
    if (![window isKindOfClass:NSString.class] || !window.length) return 0;
    NSRange dash = [window rangeOfString:@"-" options:NSBackwardsSearch];
    if (dash.location == NSNotFound || dash.location + 1 >= window.length) return 0;
    return [[window substringFromIndex:dash.location + 1] integerValue];
}

+ (NSDictionary *)enrichedConfigOptionsForChannelID:(NSString *)channelID baseOptions:(NSDictionary *)baseOptions {
    NSMutableDictionary *opts = baseOptions ? [baseOptions mutableCopy] : [NSMutableDictionary dictionary];
    NSString *tierID = [self preferredTierID];
    NSString *window = [self bitrateWindowForTierID:tierID channelID:channelID];
    BOOL narrow = [self isNarrowBitrateChannelID:channelID];

    // 1. 解除未登录 NLOGIN (b=200-1600) 限速并开启 VIP 档位权限，保证 Master M3U8 返回完整高码率轨道。
    //    注意：CNPlayerPolicyManager configWithOptions: 对 VipRatePermission 检查 NSString.length 再调 boolValue，
    //    传 NSNumber(@YES) 会被静默置为 NO，必须传 @"1"。
    opts[kSDKOptVipRatePermission] = @"1";
    opts[kSDKOptDefaultRate] = @"AD";
    opts[kSDKOptLiveBitrateADRange] = window;

    // 2. 注入宽底线高上限的 CDN 档位窗口、中文名与排序码率表：
    //    宽底线 (200-) 保证源站最高码率低于所选档位时不会返回空 M3U8。
    opts[kSDKOptCDNBitrateInfo] = narrow
        ? @{@"LD": @"b=200-700", @"STD": @"b=200-1200", @"HD": @"b=200-1200", @"SD": @"b=200-1200"}
        : @{
            @"LD": @"b=200-700",
            @"STD": @"b=200-1200",
            @"HD": @"b=200-1600",
            @"SD": @"b=200-2200",
            @"HSD": @"b=200-4000",
            @"HSDH": @"b=200-8000",
            @"2K": @"b=200-12000",
            @"4K": @"b=200-20000"
        };
    opts[kSDKOptRateNameInfo] = @{
        @"AD": @"自动",
        @"LD": @"360P 流畅",
        @"STD": @"480P 标清",
        @"HD": @"540P 标清",
        @"SD": @"720P 高清",
        @"HSD": @"1080P 超清",
        @"HSDH": @"1080P 高帧率",
        @"2K": @"2K 超清",
        @"4K": @"4K 超高清"
    };
    opts[kSDKOptRateBitrateInfo] = @{
        @"LD": @"200,700",
        @"STD": @"800,1200",
        @"HD": @"1300,1600",
        @"SD": @"1600,2200",
        @"HSD": @"2200,4000",
        @"HSDH": @"4000,8000",
        @"2K": @"8000,12000",
        @"4K": @"12000,20000"
    };
    return opts.copy;
}

+ (NSString *)adjustedUDRMURL:(NSString *)url channelID:(NSString *)channelID {
    if (![url isKindOfClass:NSString.class] || !url.length) return url;
    if ([self isNarrowBitrateChannelID:channelID]) return url;
    NSURLComponents *parts = [NSURLComponents componentsWithString:url];
    if (!parts.queryItems.count) return url;
    NSString *window = [self bitrateWindowForTierID:[self preferredTierID] channelID:channelID];
    NSString *bVal = [window hasPrefix:@"b="] ? [window substringFromIndex:2] : window;
    if (!bVal.length) return url;
    BOOL foundB = NO;
    NSMutableArray<NSURLQueryItem *> *updated = [NSMutableArray arrayWithCapacity:parts.queryItems.count];
    for (NSURLQueryItem *item in parts.queryItems) {
        if ([item.name.lowercaseString isEqualToString:@"b"]) {
            [updated addObject:[NSURLQueryItem queryItemWithName:item.name value:bVal]];
            foundB = YES;
        } else {
            [updated addObject:item];
        }
    }
    if (!foundB) return url;
    parts.queryItems = updated;
    return parts.string.length ? parts.string : url;
}

#pragma mark - Runtime Safe Helpers

static id CCTVRateSafeValueForKey(id target, NSString *key) {
    if (!target || !key.length) return nil;
    SEL sel = NSSelectorFromString(key);
    if (![target respondsToSelector:sel]) return nil;
    NSMethodSignature *sig = [target methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 2) return nil;
    char rt = sig.methodReturnType[0];
    if (rt == '@') {
        return ((id (*)(id, SEL))objc_msgSend)(target, sel);
    }
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = target;
    inv.selector = sel;
    [inv invoke];
    if (rt == 'i') { int v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'I') { unsigned int v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'q') { long long v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'Q') { unsigned long long v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'd') { double v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'f') { float v = 0; [inv getReturnValue:&v]; return @(v); }
    if (rt == 'B' || rt == 'c') { char v = 0; [inv getReturnValue:&v]; return @(v != 0); }
    return nil;
}

static NSInteger CCTVRateSafeIntForKey(id target, NSString *key, NSInteger fallback) {
    id val = CCTVRateSafeValueForKey(target, key);
    if (!val || ![val respondsToSelector:@selector(integerValue)]) return fallback;
    return [val integerValue];
}

static id CCTVRateFindCicadaCore(id player) {
    if (!player) return nil;
    id cursor = player;
    for (NSUInteger depth = 0; cursor && depth < 4; depth++) {
        if ([cursor respondsToSelector:NSSelectorFromString(@"getMediaInfo")] &&
            [cursor respondsToSelector:NSSelectorFromString(@"selectTrack:")]) {
            return cursor;
        }
        SEL coreSel = NSSelectorFromString(@"playerCore");
        if (![cursor respondsToSelector:coreSel]) break;
        NSMethodSignature *sig = [cursor methodSignatureForSelector:coreSel];
        if (!sig || sig.numberOfArguments != 2 || sig.methodReturnType[0] != '@') break;
        cursor = ((id (*)(id, SEL))objc_msgSend)(cursor, coreSel);
    }
    return nil;
}

static BOOL CCTVRateInvokeSelectTrack(id cicadaCore, int trackIndex) {
    if (!cicadaCore) return NO;
    SEL sel = NSSelectorFromString(@"selectTrack:");
    if (![cicadaCore respondsToSelector:sel]) return NO;
    NSMethodSignature *sig = [cicadaCore methodSignatureForSelector:sel];
    if (!sig || sig.numberOfArguments != 3) return NO;
    NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
    inv.target = cicadaCore;
    inv.selector = sel;
    const char *argType = [sig getArgumentTypeAtIndex:2];
    if (argType && (argType[0] == 'q' || argType[0] == 'l')) {
        long long idx64 = (long long)trackIndex;
        [inv setArgument:&idx64 atIndex:2];
    } else {
        int idx32 = trackIndex;
        [inv setArgument:&idx32 atIndex:2];
    }
    [inv invoke];
    return YES;
}

static NSArray<NSDictionary *> *CCTVRateCollectCicadaVideoTracks(id cicadaCore) {
    if (!cicadaCore) return @[];
    SEL infoSel = NSSelectorFromString(@"getMediaInfo");
    if (![cicadaCore respondsToSelector:infoSel]) return @[];
    NSMethodSignature *sig = [cicadaCore methodSignatureForSelector:infoSel];
    if (!sig || sig.numberOfArguments != 2 || sig.methodReturnType[0] != '@') return @[];
    id mediaInfo = ((id (*)(id, SEL))objc_msgSend)(cicadaCore, infoSel);
    id rawTracks = CCTVRateSafeValueForKey(mediaInfo, @"tracks");
    if (![rawTracks isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *videoTracks = [NSMutableArray array];
    for (id track in (NSArray *)rawTracks) {
        NSInteger trackType = CCTVRateSafeIntForKey(track, @"trackType", -1);
        NSInteger width = CCTVRateSafeIntForKey(track, @"videoWidth", 0);
        NSInteger height = CCTVRateSafeIntForKey(track, @"videoHeight", 0);
        NSInteger rawBitrate = CCTVRateSafeIntForKey(track, @"trackBitrate", 0);
        NSInteger trackIndex = CCTVRateSafeIntForKey(track, @"trackIndex", -1);
        BOOL isVideo = (trackType == 0) || (width > 0 && height > 0);
        if (!isVideo || trackIndex < 0) continue;
        double bps = rawBitrate > 0 ? (rawBitrate >= 50000 ? (double)rawBitrate : (double)rawBitrate * 1000.0) : 0;
        [videoTracks addObject:@{
            @"trackIndex": @(trackIndex),
            @"width": @(width),
            @"height": @(height),
            @"bitrateBps": @(bps)
        }];
    }
    [videoTracks sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ha = [a[@"height"] integerValue], hb = [b[@"height"] integerValue];
        if (ha != hb) return ha > hb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger wa = [a[@"width"] integerValue], wb = [b[@"width"] integerValue];
        if (wa != wb) return wa > wb ? NSOrderedAscending : NSOrderedDescending;
        double ba = [a[@"bitrateBps"] doubleValue], bb = [b[@"bitrateBps"] doubleValue];
        if (ba != bb) return ba > bb ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    return videoTracks.copy;
}

static NSDictionary *CCTVRatePickTrackForTier(NSArray<NSDictionary *> *sortedTracks, NSString *tierID) {
    if (!sortedTracks.count) return nil;
    if ([tierID isEqualToString:CCTVNativeRateTierAuto]) return nil;
    if ([tierID isEqualToString:CCTVNativeRateTierMax]) return sortedTracks.firstObject;
    NSDictionary *def = [CCTVNativeRateController definitionForTierID:tierID];
    NSInteger maxHeight = [def[@"maxHeight"] integerValue];
    double maxBps = [def[@"maxBps"] doubleValue];
    // sortedTracks 已按分辨率/码率降序排列，找到不超过目标上限的最高画质轨。
    for (NSDictionary *tr in sortedTracks) {
        NSInteger h = [tr[@"height"] integerValue];
        double bps = [tr[@"bitrateBps"] doubleValue];
        BOOL heightOK = (maxHeight <= 0) || (h <= 0) || (h <= maxHeight + 24);
        BOOL bpsOK = (maxBps <= 0) || (bps <= 0) || (bps <= maxBps * 1.15);
        if (heightOK && bpsOK) return tr;
    }
    // 若全部轨道均高于所选低档上限，则返回最低可用轨。
    return sortedTracks.lastObject;
}

static NSString *CCTVRateFormatTrackSummary(NSDictionary *track) {
    if (!track) return @"ABR 自适应";
    NSInteger w = [track[@"width"] integerValue], h = [track[@"height"] integerValue];
    double bps = [track[@"bitrateBps"] doubleValue];
    NSString *res = (w > 0 && h > 0) ? [NSString stringWithFormat:@"%ld×%ld", (long)w, (long)h] : @"视频轨";
    if (bps >= 1000000.0) return [NSString stringWithFormat:@"%@ · %.2f Mbps", res, bps / 1000000.0];
    if (bps > 0) return [NSString stringWithFormat:@"%@ · %.0f kbps", res, bps / 1000.0];
    return res;
}

#pragma mark - Lifecycle Hooks

- (void)resetForChannelID:(NSString *)channelID {
    self.activeChannelID = channelID ?: @"";
    self.activeTierID = [CCTVNativeRateController preferredTierID];
    self.activeBitrateWindow = [CCTVNativeRateController bitrateWindowForTierID:self.activeTierID channelID:channelID];
    self.observedVideoTracks = @[];
    self.selectedTrackIndex = -1;
}

- (void)handleVDNReadyForPlayer:(id)player channelID:(NSString *)channelID {
    if (!player) return;
    if (channelID.length) self.activeChannelID = channelID;
    SEL vipSel = NSSelectorFromString(@"configVipRatePermission:");
    if ([player respondsToSelector:vipSel]) {
        NSMethodSignature *sig = [player methodSignatureForSelector:vipSel];
        if (sig && sig.numberOfArguments == 3) {
            BOOL enable = YES;
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            inv.target = player;
            inv.selector = vipSel;
            [inv setArgument:&enable atIndex:2];
            [inv invoke];
        }
    }
    if ([CCTVNativeRateController isNarrowBitrateChannelID:channelID]) return;
    id item = CCTVRateSafeValueForKey(player, @"currentPlayerItem");
    id vdnData = CCTVRateSafeValueForKey(item, @"vdnDataItem");
    id chCfg = CCTVRateSafeValueForKey(vdnData, @"channelConfigItem");
    SEL setArrSel = NSSelectorFromString(@"setBitratesArr:");
    if (chCfg && [chCfg respondsToSelector:setArrSel]) {
        NSMethodSignature *sig = [chCfg methodSignatureForSelector:setArrSel];
        if (sig && sig.numberOfArguments == 3 && strcmp([sig getArgumentTypeAtIndex:2], "@") == 0) {
            id rawArr = CCTVRateSafeValueForKey(chCfg, @"bitratesArr");
            NSMutableArray<NSString *> *merged = [rawArr isKindOfClass:NSArray.class] ? [rawArr mutableCopy] : [NSMutableArray array];
            for (NSString *code in @[@"AD", @"LD", @"STD", @"HD", @"SD", @"HSD", @"HSDH", @"4K"]) {
                if (![merged containsObject:code]) [merged addObject:code];
            }
            ((void (*)(id, SEL, id))objc_msgSend)(chCfg, setArrSel, merged.copy);
        }
    }
}

- (NSString *)applyPreferredTrackOnPrepareDoneForPlayer:(id)player channelID:(NSString *)channelID {
    if (!player) return nil;
    if (channelID.length) self.activeChannelID = channelID;
    NSString *tierID = [CCTVNativeRateController preferredTierID];
    self.activeTierID = tierID;
    id cicada = CCTVRateFindCicadaCore(player);
    if (!cicada) return nil;
    NSArray<NSDictionary *> *tracks = CCTVRateCollectCicadaVideoTracks(cicada);
    self.observedVideoTracks = tracks;
    if (!tracks.count) return nil;
    if ([tierID isEqualToString:CCTVNativeRateTierAuto]) {
        self.selectedTrackIndex = -1;
        CCTVRateInvokeSelectTrack(cicada, -1);
        return [NSString stringWithFormat:@"SDK 检测到 %lu 档视频轨，已保持自动自适应（ABR）", (unsigned long)tracks.count];
    }
    NSDictionary *chosen = CCTVRatePickTrackForTier(tracks, tierID);
    if (!chosen) return nil;
    int idx = [chosen[@"trackIndex"] intValue];
    if (CCTVRateInvokeSelectTrack(cicada, idx)) {
        self.selectedTrackIndex = idx;
        return [NSString stringWithFormat:@"SDK 检测到 %lu 档视频轨，按「%@」锁定 #%d（%@）",
                (unsigned long)tracks.count,
                [CCTVNativeRateController shortBadgeForTierID:tierID],
                idx,
                CCTVRateFormatTrackSummary(chosen)];
    }
    return nil;
}

- (void)switchPlayer:(id)player
           channelID:(NSString *)channelID
            toTierID:(NSString *)tierID
    reconfigFallback:(void (^)(void))reconfigFallback
          completion:(void (^)(BOOL, NSString *, NSError *))completion {
    NSDictionary *def = [CCTVNativeRateController definitionForTierID:tierID];
    NSString *normalizedTier = def[@"id"];
    [CCTVNativeRateController setPreferredTierID:normalizedTier];
    self.activeTierID = normalizedTier;
    NSString *targetWindow = [CCTVNativeRateController bitrateWindowForTierID:normalizedTier channelID:channelID];
    NSInteger currentMaxKbps = [CCTVNativeRateController maxKbpsFromWindowString:self.activeBitrateWindow];
    NSInteger targetMaxKbps = [CCTVNativeRateController maxKbpsFromWindowString:targetWindow];
    BOOL needsWiderWindow = (targetMaxKbps > currentMaxKbps && currentMaxKbps > 0);

    // 1. 优先尝试 CicadaPlayer 零重连多轨秒切（当前 Master M3U8 已覆盖目标码率上限）
    id cicada = CCTVRateFindCicadaCore(player);
    if (cicada && !needsWiderWindow) {
        NSArray<NSDictionary *> *tracks = CCTVRateCollectCicadaVideoTracks(cicada);
        if (tracks.count) self.observedVideoTracks = tracks;
        if ([normalizedTier isEqualToString:CCTVNativeRateTierAuto]) {
            if (CCTVRateInvokeSelectTrack(cicada, -1)) {
                self.selectedTrackIndex = -1;
                if (completion) completion(YES, @"已切换为自动（ABR 自适应）", nil);
                return;
            }
        } else if (self.observedVideoTracks.count) {
            NSDictionary *chosen = CCTVRatePickTrackForTier(self.observedVideoTracks, normalizedTier);
            if (chosen && CCTVRateInvokeSelectTrack(cicada, [chosen[@"trackIndex"] intValue])) {
                self.selectedTrackIndex = [chosen[@"trackIndex"] integerValue];
                NSString *msg = [NSString stringWithFormat:@"已切换至 %@（%@）", def[@"short"], CCTVRateFormatTrackSummary(chosen)];
                if (completion) completion(YES, msg, nil);
                return;
            }
        }
    }

    // 2. 若需扩展码率窗口（如从 360P 切向 1080P/最高画质）或底层为 IJK 内核：
    //    优先走重起播以按新 LIVEBitrate_ADRange 拉取完整高码率 Master M3U8；
    //    若未提供 reconfigFallback 则尝试 SDK 原生 switchToRate:completionBlock:。
    if (reconfigFallback) {
        self.activeBitrateWindow = targetWindow;
        reconfigFallback();
        if (completion) completion(YES, [NSString stringWithFormat:@"已切换至 %@，正在按新码率窗口加载", def[@"title"]], nil);
        return;
    }

    SEL switchSel = NSSelectorFromString(@"switchToRate:completionBlock:");
    NSString *sdkRate = def[@"sdkRate"] ?: @"AD";
    if (player && [player respondsToSelector:switchSel]) {
        NSMethodSignature *sig = [player methodSignatureForSelector:switchSel];
        if (sig && sig.numberOfArguments == 4) {
            void (^sdkDone)(NSError *) = ^(NSError *err) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (completion) completion(err == nil, err ? @"档位切换失败" : [NSString stringWithFormat:@"已切换至 %@", def[@"title"]], err);
                });
            };
            ((void (*)(id, SEL, id, id))objc_msgSend)(player, switchSel, sdkRate, sdkDone);
            return;
        }
    }
    if (completion) completion(NO, @"当前播放会话暂不支持切换档位", nil);
}

- (NSString *)fallbackTierIDBelow:(NSString *)tierID {
    NSArray<NSString *> *order = @[
        CCTVNativeRateTierMax,
        CCTVNativeRateTier4K,
        CCTVNativeRateTier1080P50,
        CCTVNativeRateTier1080P,
        CCTVNativeRateTier720P,
        CCTVNativeRateTier540P,
        CCTVNativeRateTier360P
    ];
    NSUInteger idx = [order indexOfObject:tierID ?: @""];
    if (idx == NSNotFound || idx + 1 >= order.count) return CCTVNativeRateTier720P;
    return order[idx + 1];
}

- (void)handleVIPRateFailureForPlayer:(id)player
                            channelID:(NSString *)channelID
                     reconfigFallback:(void (^)(void))reconfigFallback {
    NSString *nextTier = [self fallbackTierIDBelow:self.activeTierID];
    [self switchPlayer:player channelID:channelID toTierID:nextTier reconfigFallback:reconfigFallback completion:nil];
}

#pragma mark - UI Presentation Helpers

- (NSArray<NSDictionary *> *)availableTierOptionsForChannelID:(NSString *)channelID {
    NSString *current = [CCTVNativeRateController preferredTierID];
    BOOL narrow = [CCTVNativeRateController isNarrowBitrateChannelID:channelID];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    for (NSDictionary *def in [CCTVNativeRateController allTierDefinitions]) {
        NSString *tid = def[@"id"];
        NSString *subtitle = def[@"subtitle"];
        NSString *badgeVal = def[@"short"];
        if (narrow && ![@[CCTVNativeRateTierMax, CCTVNativeRateTier540P, CCTVNativeRateTier360P, CCTVNativeRateTierAuto] containsObject:tid]) {
            subtitle = @"该频道源站最高 540P，点选后自动匹配源站最高可用轨";
        } else if (self.observedVideoTracks.count) {
            if ([tid isEqualToString:CCTVNativeRateTierAuto]) {
                subtitle = [NSString stringWithFormat:@"实测 %lu 档轨道自适应切换", (unsigned long)self.observedVideoTracks.count];
            } else {
                NSDictionary *matched = CCTVRatePickTrackForTier(self.observedVideoTracks, tid);
                if (matched) {
                    subtitle = [NSString stringWithFormat:@"实测匹配 · %@", CCTVRateFormatTrackSummary(matched)];
                }
            }
        }
        [out addObject:@{
            @"id": tid,
            @"title": def[@"title"],
            @"subtitle": subtitle ?: @"",
            @"value": badgeVal ?: @"",
            @"icon": def[@"icon"] ?: @"tv",
            @"selected": @([current isEqualToString:tid])
        }];
    }
    return out.copy;
}

- (NSString *)playbackInfoSummaryText {
    NSString *title = [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]];
    if (self.observedVideoTracks.count > 1) {
        return [NSString stringWithFormat:@"%@（实测 %lu 档可选）", title, (unsigned long)self.observedVideoTracks.count];
    }
    if (self.observedVideoTracks.count == 1) {
        return [NSString stringWithFormat:@"%@（单档源流）", title];
    }
    return [NSString stringWithFormat:@"%@（多档可选）", title];
}

- (NSString *)currentControlSheetBadgeText {
    NSString *shortTag = [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]];
    if (self.observedVideoTracks.count && self.selectedTrackIndex >= 0) {
        for (NSDictionary *tr in self.observedVideoTracks) {
            if ([tr[@"trackIndex"] integerValue] == self.selectedTrackIndex) {
                NSInteger h = [tr[@"height"] integerValue];
                if (h >= 2160) return [NSString stringWithFormat:@"%@ · 4K", shortTag];
                if (h >= 1080) return [NSString stringWithFormat:@"%@ · 1080P", shortTag];
                if (h >= 720) return [NSString stringWithFormat:@"%@ · 720P", shortTag];
                if (h >= 480) return [NSString stringWithFormat:@"%@ · 540P", shortTag];
            }
        }
    }
    return shortTag;
}

@end
