#import "CCTVNativeRateController.h"
#import <objc/message.h>
#include <math.h>
#include <string.h>

NSString *const CCTVNativePreferredRatePreferenceKey = @"cctv.nativePreferredRate.v2";
NSString *const CCTVNativeRateTierMax = @"MAX";
NSString *const CCTVNativeRateTier4K = @"4K";
NSString *const CCTVNativeRateTier1080P50 = @"HSDH";
NSString *const CCTVNativeRateTier1080P = @"HSD";
NSString *const CCTVNativeRateTier720P = @"SD";
NSString *const CCTVNativeRateTier540P = @"HD";
NSString *const CCTVNativeRateTier480P = @"STD";
NSString *const CCTVNativeRateTier360P = @"LD";
NSString *const CCTVNativeRateTierAuto = @"AD";

static NSString *const kSDKOptDefaultRate = @"CNPlayerConfigOptionKey_DefaultRate";
static NSString *const kSDKOptDefaultRateBitrate = @"CNPlayerConfigOptionKey_DefaultRateBitrate";
static NSString *const kSDKOptVipRatePermission = @"CNPlayerConfigOptionKey_VipRatePermission";
static NSString *const kSDKOptLiveBitrateADRange = @"CNPlayerConfigOptionKey_LIVEBitrate_ADRange";
static NSString *const kSDKOptCDNBitrateInfo = @"CNPlayerConfigOptionKey_CDNBitrate_info";
static NSString *const kSDKOptRateNameInfo = @"CNPlayerConfigOptionKey_RateName_info";
static NSString *const kSDKOptRateBitrateInfo = @"CNPlayerConfigOptionKey_RateBitrate_info";

// 基于央视 HLS 8 秒分片实测特性设定的抗震荡自适应参数
static const NSTimeInterval kRateStartupGraceSeconds = 5.0;       // 首帧后起播缓冲稳定期
static const NSTimeInterval kRateStallWindowSeconds = 30.0;       // 滑动统计窗口
static const NSUInteger     kRateStallCountThreshold = 2;         // 30s 内卡顿 >= 2 次逐级降 1 档
static const NSTimeInterval kRateSingleStallThreshold = 4.5;      // 单次持续缓冲 >= 4.5s 逐级降 1 档
static const NSTimeInterval kRateSwitchCooldownSeconds = 12.0;    // 每次升降档后冷却 12s（1.5 个 8s TS 分片）
static const NSTimeInterval kRateRecoveryStableSeconds = 60.0;    // 连续流畅 60s 尝试回升 1 档
static const NSUInteger     kRateMaxRecoveryAttempts = 2;         // 单频道会话最多回升探测 2 次，防弱网乒乓

@interface CCTVNativeRateController ()
@property (nonatomic, copy, readwrite) NSString *activeChannelID;
@property (nonatomic, copy, readwrite) NSString *activeTierID;
@property (nonatomic, copy, readwrite) NSString *activeBitrateWindow;
@property (nonatomic, copy, readwrite) NSArray<NSDictionary *> *observedVideoTracks;
@property (nonatomic, assign, readwrite) NSInteger selectedTrackIndex;
@property (nonatomic, assign, readwrite) BOOL autoDowngraded;
@property (nonatomic, copy, readwrite) NSString *autoDowngradeReason;

@property (nonatomic, copy) NSArray<NSDictionary *> *observedSDKRates; // 频道真实 VDN videoRateItems（按码率降序，不含 AD）
@property (nonatomic, copy) NSString *activeSDKRateCode;
@property (nonatomic, assign) BOOL didEnforceSDKRateThisSession;
@property (nonatomic, assign) NSTimeInterval firstRenderTime;
@property (nonatomic, assign) NSTimeInterval stallStartTime;
@property (nonatomic, assign) BOOL currentlyStalled;
@property (nonatomic, assign) NSTimeInterval lastStepTime;
@property (nonatomic, assign) NSTimeInterval stableSinceTime;
@property (nonatomic, assign) NSUInteger recoveryAttempts;
@property (nonatomic, assign) NSUInteger trackLockRetryCount;
@property (nonatomic, strong) NSMutableArray<NSNumber *> *stallTimestamps;
@end

@implementation CCTVNativeRateController

- (instancetype)init {
    if ((self = [super init])) {
        _activeTierID = [CCTVNativeRateController preferredTierID];
        _activeBitrateWindow = @"";
        _observedVideoTracks = @[];
        _observedSDKRates = @[];
        _activeSDKRateCode = @"";
        _selectedTrackIndex = -1;
        _autoDowngradeReason = @"";
        _stallTimestamps = [NSMutableArray array];
    }
    return self;
}

#pragma mark - Tier Catalog & Preferences

+ (NSArray<NSDictionary *> *)allTierDefinitions {
    static NSArray<NSDictionary *> *defs = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        // 对齐 CNPlayerSDK 二进制内置非重叠 CDN 码率段与央视 CDN 实测 5 档变体：
        // - HSD (b=2200-4000) -> 仅返回 _pd (1080P 3.2M)，IJK/Cicada 均不可能回落 360P
        // - SD  (b=1600-2100) -> 仅返回 _td (720P 1.8M)
        // - HD  (b=1300-1600) -> 仅返回 _ud (576P/540P 1.35M)
        // - STD (b=800-1200)  -> 仅返回 _hd (480P 0.9M)
        // - LD  (b=200-700)   -> 仅返回 _md (360P 0.6M)
        // - AD  (b=200-4000)  -> 完整 5 档 ABR 自适应（仅在用户主动选择「自动」时使用）
        defs = @[
            @{@"id": CCTVNativeRateTier1080P, @"title": @"1080P 超清（推荐）", @"short": @"1080P", @"subtitle": @"默认直锁 1080P（3.2M，无 1080P 时取最高可用，弱网逐级下调）", @"sdkRate": @"HSD", @"targetKbps": @3200, @"window": @"b=200-4000", @"cdnBand": @"b=2200-4000", @"maxKbps": @4000, @"maxHeight": @1080, @"maxBps": @4000000, @"icon": @"sparkles"},
            @{@"id": CCTVNativeRateTier720P, @"title": @"720P 高清", @"short": @"720P", @"subtitle": @"1280×720 高清均衡（约 1.8–2.1 Mbps）", @"sdkRate": @"SD", @"targetKbps": @1800, @"window": @"b=200-2100", @"cdnBand": @"b=1600-2100", @"maxKbps": @2100, @"maxHeight": @720, @"maxBps": @2100000, @"icon": @"display"},
            @{@"id": CCTVNativeRateTier540P, @"title": @"576P 标清+", @"short": @"576P", @"subtitle": @"1024×576 / 540P 流畅均衡（约 1.1–1.6 Mbps）", @"sdkRate": @"HD", @"targetKbps": @1350, @"window": @"b=200-1600", @"cdnBand": @"b=1300-1600", @"maxKbps": @1600, @"maxHeight": @576, @"maxBps": @1600000, @"icon": @"rectangle.on.rectangle"},
            @{@"id": CCTVNativeRateTier480P, @"title": @"480P 标清", @"short": @"480P", @"subtitle": @"854×480 弱网稳态画质（约 0.9 Mbps）", @"sdkRate": @"STD", @"targetKbps": @900, @"window": @"b=200-1000", @"cdnBand": @"b=800-1200", @"maxKbps": @1200, @"maxHeight": @480, @"maxBps": @1200000, @"icon": @"cellularbars"},
            @{@"id": CCTVNativeRateTier360P, @"title": @"360P 流畅", @"short": @"360P", @"subtitle": @"640×360 极速省流兜底（约 0.6 Mbps）", @"sdkRate": @"LD", @"targetKbps": @600, @"window": @"b=200-700", @"cdnBand": @"b=200-700", @"maxKbps": @700, @"maxHeight": @360, @"maxBps": @700000, @"icon": @"tortoise"},
            @{@"id": CCTVNativeRateTier1080P50, @"title": @"1080P 高帧率", @"short": @"1080P50", @"subtitle": @"1080P 50帧高码率（约 4–8 Mbps，无高帧率时取 1080P/最高）", @"sdkRate": @"HSDH", @"targetKbps": @6000, @"window": @"b=200-8000", @"cdnBand": @"b=4000-8000", @"maxKbps": @8000, @"maxHeight": @1080, @"maxBps": @8000000, @"icon": @"tv.fill"},
            @{@"id": CCTVNativeRateTier4K, @"title": @"4K 超高清", @"short": @"4K", @"subtitle": @"2160P 超高清（仅 4K 频道可用，否则取最高可用轨）", @"sdkRate": @"4K", @"targetKbps": @15000, @"window": @"b=200-20000", @"cdnBand": @"b=8000-20000", @"maxKbps": @20000, @"maxHeight": @2160, @"maxBps": @20000000, @"icon": @"4k.tv"},
            @{@"id": CCTVNativeRateTierMax, @"title": @"原画最高", @"short": @"最高", @"subtitle": @"不设上限锁定源站最高轨（无高码率时取最高可用）", @"sdkRate": @"HSD", @"targetKbps": @15000, @"window": @"b=200-20000", @"cdnBand": @"b=2200-20000", @"maxKbps": @20000, @"maxHeight": @0, @"maxBps": @0, @"icon": @"tv"},
            @{@"id": CCTVNativeRateTierAuto, @"title": @"自动（ABR 自适应）", @"short": @"自动", @"subtitle": @"在 360P–1080P 间由播放器随实时网速自动升降档", @"sdkRate": @"AD", @"targetKbps": @0, @"window": @"b=200-4000", @"cdnBand": @"b=200-4000", @"maxKbps": @4000, @"maxHeight": @0, @"maxBps": @0, @"icon": @"waveform.path.ecg"}
        ];
    });
    return defs;
}

+ (NSArray<NSString *> *)descendingLadderOrder {
    static NSArray<NSString *> *order = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        order = @[
            CCTVNativeRateTierMax,
            CCTVNativeRateTier4K,
            CCTVNativeRateTier1080P50,
            CCTVNativeRateTier1080P,
            CCTVNativeRateTier720P,
            CCTVNativeRateTier540P,
            CCTVNativeRateTier480P,
            CCTVNativeRateTier360P
        ];
    });
    return order;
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
    return CCTVNativeRateTier1080P;
}

+ (void)setPreferredTierID:(NSString *)tierID {
    NSDictionary *def = [self definitionForTierID:tierID];
    [NSUserDefaults.standardUserDefaults setObject:def[@"id"] forKey:CCTVNativePreferredRatePreferenceKey];
}

+ (NSString *)displayTitleForTierID:(NSString *)tierID {
    return [self definitionForTierID:tierID][@"title"] ?: @"1080P 超清（推荐）";
}

+ (NSString *)shortBadgeForTierID:(NSString *)tierID {
    return [self definitionForTierID:tierID][@"short"] ?: @"1080P";
}

+ (BOOL)isNarrowBitrateChannelID:(NSString *)channelID {
    NSString *lower = [channelID isKindOfClass:NSString.class] ? channelID.lowercaseString : @"";
    return [lower isEqualToString:@"cctv3"] || [lower isEqualToString:@"cctv6"] || [lower isEqualToString:@"cctv8"];
}

+ (NSString *)bitrateWindowForTierID:(NSString *)tierID channelID:(NSString *)channelID {
    if ([self isNarrowBitrateChannelID:channelID]) return @"b=200-1200";
    NSDictionary *def = [self definitionForTierID:tierID];
    return def[@"window"] ?: @"b=200-4000";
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
    NSDictionary *def = [self definitionForTierID:tierID];
    NSString *window = [self bitrateWindowForTierID:tierID channelID:channelID];
    BOOL narrow = [self isNarrowBitrateChannelID:channelID];

    // 1. 解除未登录 NLOGIN 限速并开启 VIP 档位权限（VipRatePermission 必须传 NSString @"1"）。
    // 2. 关键修复：不再强塞 DefaultRate=@"AD"！
    //    此前 DefaultRate=@"AD" + b=200-4000 会让 CDN 返回 5 档 Master M3U8，
    //    而 IJK 内核无 selectTrack:，会直接挑选最低的 360P (600kbps) 变体播放！
    //    改为按目标档位传入精确 DefaultRate（默认 @"HSD"）+ DefaultRateBitrate（@"3200"），
    //    并搭配非重叠 CDNBitrate_info（与 CNPlayerSDK 二进制内置一致）：
    //    - 1080P 频道（如 CCTV-5/5+/16）直接命中 HSD -> b=2200-4000 -> CDN 仅返回 1080P 单轨，绝不掉最低；
    //    - 540P 频道（如 CCTV-1/2）VDN 真实 bitratesArr 不含 HSD，SDK 自动回退最高可用固定档（HD/STD），
    //      并在 handleVDNReadyForPlayer: 二次校准确保绝不落入 AD/360P！
    opts[kSDKOptVipRatePermission] = @"1";
    NSString *defaultRate = narrow ? ([tierID isEqualToString:CCTVNativeRateTier360P] ? @"LD" : @"STD") : (def[@"sdkRate"] ?: @"HSD");
    opts[kSDKOptDefaultRate] = defaultRate;
    NSInteger targetKbps = narrow ? ([tierID isEqualToString:CCTVNativeRateTier360P] ? 600 : 1000) : [def[@"targetKbps"] integerValue];
    if (targetKbps > 0) {
        opts[kSDKOptDefaultRateBitrate] = [NSString stringWithFormat:@"%ld", (long)targetKbps];
    }
    opts[kSDKOptLiveBitrateADRange] = window;

    // 3. 精确非重叠 CDN 码率窗口（与 CNPlayerSDK 二进制 b=200-700 / 800-1200 / 1300-1600 / 1600-2100 / 2200-3600 对齐）：
    //    确保每个固定档位向 CDN 请求单一清晰度变体，彻底杜绝 IJK / Cicada 误选 360P 最低档。
    opts[kSDKOptCDNBitrateInfo] = narrow
        ? @{@"LD": @"b=200-700", @"STD": @"b=800-1200", @"HD": @"b=800-1200", @"SD": @"b=800-1200"}
        : @{
            @"LD": @"b=200-700",
            @"STD": @"b=800-1200",
            @"HD": @"b=1300-1600",
            @"SD": @"b=1600-2100",
            @"HSD": @"b=2200-4000",
            @"HSDH": @"b=4000-8000",
            @"2K": @"b=8000-12000",
            @"4K": @"b=12000-20000"
        };
    opts[kSDKOptRateNameInfo] = @{
        @"AD": @"自动",
        @"LD": @"360P 流畅",
        @"STD": @"480P 标清",
        @"HD": @"576P 标清+",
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
        @"SD": @"1600,2100",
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
    if (!parts.host.length) return url;
    NSString *window = [self bitrateWindowForTierID:[self preferredTierID] channelID:channelID];
    NSString *bVal = [window hasPrefix:@"b="] ? [window substringFromIndex:2] : window;
    if (!bVal.length) return url;
    BOOL foundB = NO;
    NSMutableArray<NSURLQueryItem *> *updated = [NSMutableArray arrayWithCapacity:parts.queryItems.count + 1];
    for (NSURLQueryItem *item in parts.queryItems) {
        if ([item.name.lowercaseString isEqualToString:@"b"]) {
            [updated addObject:[NSURLQueryItem queryItemWithName:item.name value:bVal]];
            foundB = YES;
        } else {
            [updated addObject:item];
        }
    }
    if (!foundB) {
        NSString *lowerHost = parts.host.lowercaseString ?: @"";
        NSString *lowerPath = parts.path.lowercaseString ?: @"";
        BOOL isMyqcloudUDRM = ([lowerHost containsString:@"myqcloud.com"] || [lowerHost containsString:@"myalicdn.com"]) && [lowerPath containsString:@"/udrm"];
        if (!isMyqcloudUDRM) return url;
        [updated addObject:[NSURLQueryItem queryItemWithName:@"b" value:bVal]];
    }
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

static NSString *CCTVRateSafeStringForKey(id target, NSString *key) {
    id val = CCTVRateSafeValueForKey(target, key);
    return ([val isKindOfClass:NSString.class] && [(NSString *)val length]) ? (NSString *)val : @"";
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

static BOOL CCTVRateInvokeSwitchToRate(id player, NSString *sdkRate, void (^completion)(NSError *_Nullable error)) {
    if (!player || !sdkRate.length) return NO;
    SEL switchSel = NSSelectorFromString(@"switchToRate:completionBlock:");
    if (![player respondsToSelector:switchSel]) return NO;
    NSMethodSignature *sig = [player methodSignatureForSelector:switchSel];
    if (!sig || sig.numberOfArguments != 4) return NO;
    void (^cb)(NSError *) = ^(NSError *err) {
        if (completion) {
            dispatch_async(dispatch_get_main_queue(), ^{ completion(err); });
        }
    };
    ((void (*)(id, SEL, id, id))objc_msgSend)(player, switchSel, sdkRate, cb);
    return YES;
}

static NSInteger CCTVRateRankForSDKRateCode(NSString *code) {
    NSString *u = [code isKindOfClass:NSString.class] ? code.uppercaseString : @"";
    if ([u isEqualToString:@"4K"] || [u isEqualToString:@"8K"]) return 700;
    if ([u isEqualToString:@"2K"]) return 600;
    if ([u isEqualToString:@"HSDH"]) return 500;
    if ([u isEqualToString:@"HSD"]) return 400;
    if ([u isEqualToString:@"SD"]) return 300;
    if ([u isEqualToString:@"HD"]) return 200;
    if ([u isEqualToString:@"STD"]) return 100;
    if ([u isEqualToString:@"LD"]) return 50;
    return 0;
}

static NSString *CCTVRateTierIDForSDKRateCode(NSString *code) {
    NSString *u = [code isKindOfClass:NSString.class] ? code.uppercaseString : @"";
    if ([u isEqualToString:@"4K"] || [u isEqualToString:@"8K"]) return CCTVNativeRateTier4K;
    if ([u isEqualToString:@"HSDH"]) return CCTVNativeRateTier1080P50;
    if ([u isEqualToString:@"HSD"]) return CCTVNativeRateTier1080P;
    if ([u isEqualToString:@"SD"]) return CCTVNativeRateTier720P;
    if ([u isEqualToString:@"HD"]) return CCTVNativeRateTier540P;
    if ([u isEqualToString:@"STD"]) return CCTVNativeRateTier480P;
    if ([u isEqualToString:@"LD"]) return CCTVNativeRateTier360P;
    if ([u isEqualToString:@"AD"]) return CCTVNativeRateTierAuto;
    return CCTVNativeRateTier1080P;
}

static NSArray<NSDictionary *> *CCTVRateCollectSDKVideoRates(id player, NSString **currentRateOut) {
    if (currentRateOut) *currentRateOut = @"";
    if (!player) return @[];
    id item = CCTVRateSafeValueForKey(player, @"currentPlayerItem");
    id rateMgr = CCTVRateSafeValueForKey(item, @"rateManager");
    if (!rateMgr) return @[];
    id curItem = CCTVRateSafeValueForKey(rateMgr, @"currentRateItem");
    NSString *curCode = CCTVRateSafeStringForKey(curItem, @"rate");
    if (currentRateOut) *currentRateOut = curCode;

    id rawItems = CCTVRateSafeValueForKey(rateMgr, @"videoRateItems");
    if (![rawItems isKindOfClass:NSArray.class] || ![(NSArray *)rawItems count]) {
        rawItems = CCTVRateSafeValueForKey(rateMgr, @"rateItems");
    }
    if (![rawItems isKindOfClass:NSArray.class]) return @[];
    NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (id ri in (NSArray *)rawItems) {
        NSString *code = CCTVRateSafeStringForKey(ri, @"rate");
        if (!code.length || [code.uppercaseString isEqualToString:@"AD"]) continue;
        if ([seen containsObject:code.uppercaseString]) continue;
        [seen addObject:code.uppercaseString];
        NSInteger br = CCTVRateSafeIntForKey(ri, @"bitrate", 0);
        NSString *name = CCTVRateSafeStringForKey(ri, @"name_cn");
        [out addObject:@{
            @"rate": code,
            @"bitrate": @(br),
            @"rank": @(CCTVRateRankForSDKRateCode(code)),
            @"name": name.length ? name : code
        }];
    }
    // 严格按画质等级 + 码率降序排列（index 0 = 频道最高固定清晰度，lastObject = 最低）
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSInteger ra = [a[@"rank"] integerValue], rb = [b[@"rank"] integerValue];
        if (ra != rb) return ra > rb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger ba = [a[@"bitrate"] integerValue], bb = [b[@"bitrate"] integerValue];
        if (ba != bb) return ba > bb ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    return out.copy;
}

static NSDictionary *CCTVRatePickSDKRateForTier(NSArray<NSDictionary *> *sortedRates, NSString *tierID) {
    if (!sortedRates.count) return nil;
    if ([tierID isEqualToString:CCTVNativeRateTierAuto]) return nil;
    if ([tierID isEqualToString:CCTVNativeRateTierMax]) return sortedRates.firstObject;
    NSDictionary *def = [CCTVNativeRateController definitionForTierID:tierID];
    NSString *wantCode = def[@"sdkRate"] ?: @"HSD";
    NSInteger wantRank = CCTVRateRankForSDKRateCode(wantCode);
    // 降序列表中选择第一个 rank <= wantRank 的最高可用固定档（如无 1080P 则取 720P/576P，绝不掉 360P！）
    for (NSDictionary *entry in sortedRates) {
        NSInteger r = [entry[@"rank"] integerValue];
        if (r > 0 && r <= wantRank) return entry;
    }
    // 若用户目标 >= 1080P 且源站码率代码非标准，兜底取最高可用固定档
    if (wantRank >= 400) return sortedRates.firstObject;
    return sortedRates.lastObject;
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
        // 明确排除纯音频(1)与字幕(2)；CicadaPlayer HLS Master 变体可能是 trackType=0(VIDEO) 或 3(VOD/HLS variant)
        if (trackType == 1 || trackType == 2) continue;
        NSInteger width = CCTVRateSafeIntForKey(track, @"videoWidth", 0);
        NSInteger height = CCTVRateSafeIntForKey(track, @"videoHeight", 0);
        NSInteger rawBitrate = CCTVRateSafeIntForKey(track, @"trackBitrate", 0);
        NSInteger trackIndex = CCTVRateSafeIntForKey(track, @"trackIndex", -1);
        BOOL isVideoOrVariant = (trackType == 0) || (trackType == 3) || (width > 0 && height > 0) || (rawBitrate > 0);
        if (!isVideoOrVariant || trackIndex < 0) continue;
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
        double ba = [a[@"bitrateBps"] doubleValue], bb = [b[@"bitrateBps"] doubleValue];
        if (ba != bb) return ba > bb ? NSOrderedAscending : NSOrderedDescending;
        NSInteger wa = [a[@"width"] integerValue], wb = [b[@"width"] integerValue];
        if (wa != wb) return wa > wb ? NSOrderedAscending : NSOrderedDescending;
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

    for (NSDictionary *tr in sortedTracks) {
        NSInteger h = [tr[@"height"] integerValue];
        double bps = [tr[@"bitrateBps"] doubleValue];
        BOOL heightOK = (maxHeight <= 0) || (h <= 0) || (h <= maxHeight + 24);
        BOOL bpsOK = (maxBps <= 0) || (bps <= 0) || (bps <= maxBps * 1.25);
        if (heightOK && bpsOK) return tr;
    }
    if (maxHeight > 0) {
        for (NSDictionary *tr in sortedTracks) {
            NSInteger h = [tr[@"height"] integerValue];
            if (h > 0 && h <= maxHeight + 24) return tr;
        }
    }
    if (maxHeight >= 1080 || maxHeight <= 0) {
        return sortedTracks.firstObject;
    }
    return sortedTracks.lastObject;
}

static NSString *CCTVRateInferTierIDForTrack(NSDictionary *track, NSString *fallbackTierID) {
    if (!track) return fallbackTierID ?: CCTVNativeRateTier1080P;
    NSInteger h = [track[@"height"] integerValue];
    double bps = [track[@"bitrateBps"] doubleValue];
    if (h >= 2000) return CCTVNativeRateTier4K;
    if (h >= 1000) return (bps >= 4800000.0) ? CCTVNativeRateTier1080P50 : CCTVNativeRateTier1080P;
    if (h >= 680) return CCTVNativeRateTier720P;
    if (h >= 520) return CCTVNativeRateTier540P;
    if (h >= 440) return CCTVNativeRateTier480P;
    if (h > 0) return CCTVNativeRateTier360P;
    if (bps >= 2600000.0) return CCTVNativeRateTier1080P;
    if (bps >= 1500000.0) return CCTVNativeRateTier720P;
    if (bps >= 1050000.0) return CCTVNativeRateTier540P;
    if (bps >= 750000.0) return CCTVNativeRateTier480P;
    if (bps > 0) return CCTVNativeRateTier360P;
    return fallbackTierID ?: CCTVNativeRateTier1080P;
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
    self.observedSDKRates = @[];
    self.activeSDKRateCode = @"";
    self.didEnforceSDKRateThisSession = NO;
    self.selectedTrackIndex = -1;
    self.autoDowngraded = NO;
    self.autoDowngradeReason = @"";
    self.firstRenderTime = 0;
    self.stallStartTime = 0;
    self.currentlyStalled = NO;
    self.lastStepTime = 0;
    self.stableSinceTime = 0;
    self.recoveryAttempts = 0;
    self.trackLockRetryCount = 0;
    [self.stallTimestamps removeAllObjects];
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
    // 重要：不再向 channelConfigItem.bitratesArr 强行注入频道源站并不存在的高档位，
    // 避免 540P 频道误请求 b=2200-4000 空清单；改为读取 VDN 返回的真实 videoRateItems。
    NSString *curCode = @"";
    NSArray<NSDictionary *> *sdkRates = CCTVRateCollectSDKVideoRates(player, &curCode);
    if (sdkRates.count) self.observedSDKRates = sdkRates;
    if (curCode.length) self.activeSDKRateCode = curCode;
}

- (nullable NSString *)enforceRealSDKRateIfNeededForPlayer:(id)player trigger:(NSString *)trigger {
    if (!player || self.didEnforceSDKRateThisSession) return nil;
    NSString *tierID = self.activeTierID.length ? self.activeTierID : [CCTVNativeRateController preferredTierID];
    if ([tierID isEqualToString:CCTVNativeRateTierAuto]) return nil;

    NSString *curCode = @"";
    NSArray<NSDictionary *> *sdkRates = CCTVRateCollectSDKVideoRates(player, &curCode);
    if (sdkRates.count) self.observedSDKRates = sdkRates;
    if (curCode.length) self.activeSDKRateCode = curCode;
    if (!self.observedSDKRates.count) return nil;

    NSDictionary *best = CCTVRatePickSDKRateForTier(self.observedSDKRates, tierID);
    NSString *bestCode = best[@"rate"] ?: @"";
    if (!bestCode.length) return nil;

    NSInteger curRank = CCTVRateRankForSDKRateCode(curCode);
    NSInteger bestRank = CCTVRateRankForSDKRateCode(bestCode);
    BOOL isAD = [curCode.uppercaseString isEqualToString:@"AD"];
    // 若 SDK 因无 1080P 而默认落到了 AD 或比最高可用固定档更低的档位（如 LD 360P），
    // 立即通过 switchToRate: 切到该频道真实支持的最高可用固定档（如 HD 576P / SD 720P / HSD 1080P）！
    if (isAD || (curRank < bestRank)) {
        self.didEnforceSDKRateThisSession = YES;
        if (CCTVRateInvokeSwitchToRate(player, bestCode, nil)) {
            self.activeSDKRateCode = bestCode;
            self.activeTierID = CCTVRateTierIDForSDKRateCode(bestCode);
            return [NSString stringWithFormat:@"SDK(%@) 检测到当前档位 %@ 低于频道最高可用固定档，已直切至 %@（共 %lu 档可选）",
                    trigger,
                    curCode.length ? curCode : @"AD",
                    [CCTVNativeRateController shortBadgeForTierID:self.activeTierID],
                    (unsigned long)self.observedSDKRates.count];
        }
    } else if (curCode.length) {
        self.activeTierID = CCTVRateTierIDForSDKRateCode(curCode);
    }
    return nil;
}

- (NSString *)lockPreferredTrackForPlayer:(id)player channelID:(NSString *)channelID trigger:(NSString *)trigger {
    if (!player) return nil;
    if (channelID.length) self.activeChannelID = channelID;
    NSString *tierID = self.activeTierID.length ? self.activeTierID : [CCTVNativeRateController preferredTierID];
    self.activeTierID = tierID;

    // 1. 先检查 VDN 真实固定档位表（同时覆盖 IJK 与 Cicada 内核，彻底避免落入 AD/最低档）
    NSString *sdkEnforceNote = [self enforceRealSDKRateIfNeededForPlayer:player trigger:trigger];

    // 2. 若底层为 CicadaPlayer 且当前 Master M3U8 含多条视频轨，继续按目标档位精准 selectTrack:
    id cicada = CCTVRateFindCicadaCore(player);
    if (!cicada) return sdkEnforceNote;
    NSArray<NSDictionary *> *tracks = CCTVRateCollectCicadaVideoTracks(cicada);
    if (!tracks.count) return sdkEnforceNote;
    self.observedVideoTracks = tracks;
    if ([tierID isEqualToString:CCTVNativeRateTierAuto]) {
        self.selectedTrackIndex = -1;
        CCTVRateInvokeSelectTrack(cicada, -1);
        return sdkEnforceNote ?: [NSString stringWithFormat:@"SDK(%@) 检测到 %lu 档视频轨，保持自动自适应（ABR）", trigger, (unsigned long)tracks.count];
    }
    NSDictionary *chosen = CCTVRatePickTrackForTier(tracks, tierID);
    if (!chosen) return sdkEnforceNote;
    int idx = [chosen[@"trackIndex"] intValue];
    if (CCTVRateInvokeSelectTrack(cicada, idx)) {
        self.selectedTrackIndex = idx;
        return [NSString stringWithFormat:@"SDK(%@) 检测到 %lu 档视频轨，按「%@」锁定 #%d（%@）",
                trigger,
                (unsigned long)tracks.count,
                [CCTVNativeRateController shortBadgeForTierID:tierID],
                idx,
                CCTVRateFormatTrackSummary(chosen)];
    }
    return sdkEnforceNote;
}

- (NSString *)applyPreferredTrackOnPrepareDoneForPlayer:(id)player channelID:(NSString *)channelID {
    return [self lockPreferredTrackForPlayer:player channelID:channelID trigger:@"PrepareDone"];
}

- (NSString *)noteFirstRenderForPlayer:(id)player channelID:(NSString *)channelID now:(NSTimeInterval)now {
    if (self.firstRenderTime <= 0) {
        self.firstRenderTime = now;
        self.stableSinceTime = now;
    }
    if (![self.activeTierID isEqualToString:CCTVNativeRateTierAuto] &&
        (self.observedVideoTracks.count == 0 || self.selectedTrackIndex < 0)) {
        return [self lockPreferredTrackForPlayer:player channelID:channelID trigger:@"FirstRender补锁"];
    }
    return nil;
}

#pragma mark - Scientific Network-Adaptive Step-Down & Recovery

- (nullable NSString *)stepDownTierIDBelow:(NSString *)tierID {
    NSArray<NSString *> *order = [CCTVNativeRateController descendingLadderOrder];
    NSUInteger idx = [order indexOfObject:tierID ?: @""];
    if (idx == NSNotFound || idx + 1 >= order.count) return nil;
    return order[idx + 1];
}

- (nullable NSString *)stepUpTierIDAbove:(NSString *)tierID cappedBy:(NSString *)preferredTierID {
    NSArray<NSString *> *order = [CCTVNativeRateController descendingLadderOrder];
    NSUInteger curIdx = [order indexOfObject:tierID ?: @""];
    NSUInteger prefIdx = [order indexOfObject:preferredTierID ?: @""];
    if (curIdx == NSNotFound || prefIdx == NSNotFound || curIdx <= prefIdx) return nil;
    return order[curIdx - 1];
}

- (nullable NSString *)performSessionStepDownForPlayer:(id)player
                                             channelID:(NSString *)channelID
                                                reason:(NSString *)reason
                                                   now:(NSTimeInterval)now
                                      reconfigFallback:(void (^)(void))reconfigFallback {
    if ([self.activeTierID isEqualToString:CCTVNativeRateTierAuto] ||
        [self.activeTierID isEqualToString:CCTVNativeRateTier360P]) {
        return nil;
    }
    if (self.lastStepTime > 0 && (now - self.lastStepTime) < kRateSwitchCooldownSeconds) {
        return nil;
    }
    id cicada = CCTVRateFindCicadaCore(player);
    if (cicada) {
        NSArray<NSDictionary *> *fresh = CCTVRateCollectCicadaVideoTracks(cicada);
        if (fresh.count) self.observedVideoTracks = fresh;
    }
    NSString *curCode = @"";
    NSArray<NSDictionary *> *freshRates = CCTVRateCollectSDKVideoRates(player, &curCode);
    if (freshRates.count) self.observedSDKRates = freshRates;
    if (curCode.length) self.activeSDKRateCode = curCode;

    // 1. 优先在实测 Cicada 多轨中精确下调 1 轨（零重连秒切，绝不跳至最低档）
    if (cicada && self.observedVideoTracks.count > 1) {
        NSInteger curPos = -1;
        for (NSUInteger i = 0; i < self.observedVideoTracks.count; i++) {
            if ([self.observedVideoTracks[i][@"trackIndex"] integerValue] == self.selectedTrackIndex) {
                curPos = (NSInteger)i;
                break;
            }
        }
        if (curPos < 0) curPos = 0;
        if (curPos + 1 < (NSInteger)self.observedVideoTracks.count) {
            NSDictionary *nextTrack = self.observedVideoTracks[(NSUInteger)(curPos + 1)];
            int nextIdx = [nextTrack[@"trackIndex"] intValue];
            if (CCTVRateInvokeSelectTrack(cicada, nextIdx)) {
                NSString *prevBadge = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
                self.selectedTrackIndex = nextIdx;
                self.activeTierID = CCTVRateInferTierIDForTrack(nextTrack, [self stepDownTierIDBelow:self.activeTierID]);
                self.autoDowngraded = YES;
                self.autoDowngradeReason = reason ?: @"网速波动";
                self.lastStepTime = now;
                self.stableSinceTime = now;
                self.currentlyStalled = NO;
                self.stallStartTime = 0;
                [self.stallTimestamps removeAllObjects];
                return [NSString stringWithFormat:@"网速自适应降档（%@）：%@ → %@（%@，保留用户首选 %@）",
                        self.autoDowngradeReason,
                        prevBadge,
                        [CCTVNativeRateController shortBadgeForTierID:self.activeTierID],
                        CCTVRateFormatTrackSummary(nextTrack),
                        [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]]];
            }
        }
        return nil;
    }

    // 2. SDK 真实固定档位列表（IJK 内核或单变体直连）：按真实支持列表逐级下调 1 档
    if (self.observedSDKRates.count > 1) {
        NSInteger curPos = -1;
        for (NSUInteger i = 0; i < self.observedSDKRates.count; i++) {
            if ([self.observedSDKRates[i][@"rate"] caseInsensitiveCompare:self.activeSDKRateCode] == NSOrderedSame) {
                curPos = (NSInteger)i;
                break;
            }
        }
        if (curPos < 0) curPos = 0;
        if (curPos + 1 < (NSInteger)self.observedSDKRates.count) {
            NSDictionary *nextEntry = self.observedSDKRates[(NSUInteger)(curPos + 1)];
            NSString *nextCode = nextEntry[@"rate"] ?: @"";
            if (nextCode.length && CCTVRateInvokeSwitchToRate(player, nextCode, nil)) {
                NSString *prevBadge = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
                self.activeSDKRateCode = nextCode;
                self.activeTierID = CCTVRateTierIDForSDKRateCode(nextCode);
                self.autoDowngraded = YES;
                self.autoDowngradeReason = reason ?: @"网速波动";
                self.lastStepTime = now;
                self.stableSinceTime = now;
                self.currentlyStalled = NO;
                self.stallStartTime = 0;
                [self.stallTimestamps removeAllObjects];
                return [NSString stringWithFormat:@"网速自适应降档（%@）：%@ → %@（保留用户首选 %@）",
                        self.autoDowngradeReason,
                        prevBadge,
                        [CCTVNativeRateController shortBadgeForTierID:self.activeTierID],
                        [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]]];
            }
        }
        return nil;
    }

    // 单档频道（无任何更低可用轨或 SDK 档位）不做无意义降档或重连
    if (self.observedVideoTracks.count == 1 || self.observedSDKRates.count == 1) {
        return nil;
    }

    // 3. 最终兜底：按阶梯下调 1 档
    NSString *nextTier = [self stepDownTierIDBelow:self.activeTierID];
    if (!nextTier) return nil;
    NSString *prevBadge = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
    NSDictionary *def = [CCTVNativeRateController definitionForTierID:nextTier];
    self.activeTierID = nextTier;
    self.autoDowngraded = YES;
    self.autoDowngradeReason = reason ?: @"网速波动";
    self.lastStepTime = now;
    self.stableSinceTime = now;
    self.currentlyStalled = NO;
    self.stallStartTime = 0;
    [self.stallTimestamps removeAllObjects];
    if (CCTVRateInvokeSwitchToRate(player, def[@"sdkRate"] ?: @"SD", nil)) {
        self.activeSDKRateCode = def[@"sdkRate"] ?: @"SD";
        return [NSString stringWithFormat:@"网速自适应降档（%@）：%@ → %@", self.autoDowngradeReason, prevBadge, def[@"short"]];
    }
    if (reconfigFallback) {
        self.activeBitrateWindow = [CCTVNativeRateController bitrateWindowForTierID:nextTier channelID:channelID];
        reconfigFallback();
        return [NSString stringWithFormat:@"网速自适应降档（%@）：%@ → %@（重建拉流）", self.autoDowngradeReason, prevBadge, def[@"short"]];
    }
    return nil;
}

- (nullable NSString *)performSessionStepUpForPlayer:(id)player now:(NSTimeInterval)now {
    if (!self.autoDowngraded || self.recoveryAttempts >= kRateMaxRecoveryAttempts) return nil;
    if (self.lastStepTime > 0 && (now - self.lastStepTime) < kRateSwitchCooldownSeconds) return nil;
    NSString *preferred = [CCTVNativeRateController preferredTierID];
    if ([preferred isEqualToString:CCTVNativeRateTierAuto]) return nil;

    // 1. Cicada 多轨零重连回升 1 轨
    id cicada = CCTVRateFindCicadaCore(player);
    if (cicada && self.observedVideoTracks.count > 1) {
        NSDictionary *preferredTrack = CCTVRatePickTrackForTier(self.observedVideoTracks, preferred);
        NSInteger prefPos = preferredTrack ? (NSInteger)[self.observedVideoTracks indexOfObject:preferredTrack] : 0;
        NSInteger curPos = -1;
        for (NSUInteger i = 0; i < self.observedVideoTracks.count; i++) {
            if ([self.observedVideoTracks[i][@"trackIndex"] integerValue] == self.selectedTrackIndex) {
                curPos = (NSInteger)i;
                break;
            }
        }
        if (curPos <= prefPos || curPos <= 0) {
            self.autoDowngraded = NO;
            self.autoDowngradeReason = @"";
            return nil;
        }
        NSDictionary *upTrack = self.observedVideoTracks[(NSUInteger)(curPos - 1)];
        int upIdx = [upTrack[@"trackIndex"] intValue];
        if (!CCTVRateInvokeSelectTrack(cicada, upIdx)) return nil;
        NSString *prevBadge = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
        self.selectedTrackIndex = upIdx;
        self.activeTierID = CCTVRateInferTierIDForTrack(upTrack, [self stepUpTierIDAbove:self.activeTierID cappedBy:preferred]);
        self.recoveryAttempts += 1;
        self.lastStepTime = now;
        self.stableSinceTime = now;
        if (curPos - 1 <= prefPos) {
            self.autoDowngraded = NO;
            self.autoDowngradeReason = @"";
        }
        return [NSString stringWithFormat:@"网络恢复流畅（连续 %.0fs 无卡顿）：%@ → %@（%@）",
                kRateRecoveryStableSeconds,
                prevBadge,
                [CCTVNativeRateController shortBadgeForTierID:self.activeTierID],
                CCTVRateFormatTrackSummary(upTrack)];
    }

    // 2. SDK 固定档位回升 1 档（IJK 或单轨模式）
    if (self.observedSDKRates.count > 1) {
        NSDictionary *prefEntry = CCTVRatePickSDKRateForTier(self.observedSDKRates, preferred);
        NSInteger prefPos = prefEntry ? (NSInteger)[self.observedSDKRates indexOfObject:prefEntry] : 0;
        NSInteger curPos = -1;
        for (NSUInteger i = 0; i < self.observedSDKRates.count; i++) {
            if ([self.observedSDKRates[i][@"rate"] caseInsensitiveCompare:self.activeSDKRateCode] == NSOrderedSame) {
                curPos = (NSInteger)i;
                break;
            }
        }
        if (curPos <= prefPos || curPos <= 0) {
            self.autoDowngraded = NO;
            self.autoDowngradeReason = @"";
            return nil;
        }
        NSDictionary *upEntry = self.observedSDKRates[(NSUInteger)(curPos - 1)];
        NSString *upCode = upEntry[@"rate"] ?: @"";
        if (!upCode.length || !CCTVRateInvokeSwitchToRate(player, upCode, nil)) return nil;
        NSString *prevBadge = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
        self.activeSDKRateCode = upCode;
        self.activeTierID = CCTVRateTierIDForSDKRateCode(upCode);
        self.recoveryAttempts += 1;
        self.lastStepTime = now;
        self.stableSinceTime = now;
        if (curPos - 1 <= prefPos) {
            self.autoDowngraded = NO;
            self.autoDowngradeReason = @"";
        }
        return [NSString stringWithFormat:@"网络恢复流畅（连续 %.0fs 无卡顿）：%@ → %@",
                kRateRecoveryStableSeconds,
                prevBadge,
                [CCTVNativeRateController shortBadgeForTierID:self.activeTierID]];
    }
    return nil;
}

- (NSString *)noteLoadState:(NSUInteger)loadState
                     player:(id)player
                  channelID:(NSString *)channelID
                        now:(NSTimeInterval)now
           reconfigFallback:(void (^)(void))reconfigFallback {
    if (loadState == 12) { // StalledRecovery
        self.currentlyStalled = NO;
        self.stallStartTime = 0;
        self.stableSinceTime = now;
        return nil;
    }
    if (loadState != 11) return nil; // 仅响应 Stalled (11)
    if (self.firstRenderTime <= 0 || (now - self.firstRenderTime) < kRateStartupGraceSeconds) {
        return nil;
    }
    if (!self.currentlyStalled) {
        self.currentlyStalled = YES;
        self.stallStartTime = now;
        [self.stallTimestamps addObject:@(now)];
    }
    NSMutableArray<NSNumber *> *recent = [NSMutableArray array];
    for (NSNumber *ts in self.stallTimestamps) {
        if (now - ts.doubleValue <= kRateStallWindowSeconds) [recent addObject:ts];
    }
    self.stallTimestamps = recent;
    if (self.stallTimestamps.count >= kRateStallCountThreshold) {
        NSString *reason = [NSString stringWithFormat:@"%.0fs内卡顿%lu次", kRateStallWindowSeconds, (unsigned long)self.stallTimestamps.count];
        return [self performSessionStepDownForPlayer:player channelID:channelID reason:reason now:now reconfigFallback:reconfigFallback];
    }
    return nil;
}

- (NSString *)notePeriodicTickForPlayer:(id)player
                              channelID:(NSString *)channelID
                              isPlaying:(BOOL)isPlaying
                         isTimeshifting:(BOOL)isTimeshifting
                                    now:(NSTimeInterval)now
                       reconfigFallback:(void (^)(void))reconfigFallback {
    if (!player || isTimeshifting) return nil;

    if (isPlaying && ![self.activeTierID isEqualToString:CCTVNativeRateTierAuto] &&
        (self.observedVideoTracks.count == 0 || self.selectedTrackIndex < 0) &&
        self.trackLockRetryCount < 3) {
        self.trackLockRetryCount += 1;
        NSString *locked = [self lockPreferredTrackForPlayer:player channelID:channelID trigger:@"延迟补锁"];
        if (locked.length) return locked;
    }

    if (self.firstRenderTime <= 0 || (now - self.firstRenderTime) < kRateStartupGraceSeconds) {
        return nil;
    }

    if (self.currentlyStalled && self.stallStartTime > 0 && (now - self.stallStartTime) >= kRateSingleStallThreshold) {
        NSString *reason = [NSString stringWithFormat:@"持续缓冲%.1fs", now - self.stallStartTime];
        return [self performSessionStepDownForPlayer:player channelID:channelID reason:reason now:now reconfigFallback:reconfigFallback];
    }

    if (isPlaying && !self.currentlyStalled && self.autoDowngraded) {
        if (self.stableSinceTime <= 0) self.stableSinceTime = now;
        if ((now - self.stableSinceTime) >= kRateRecoveryStableSeconds) {
            return [self performSessionStepUpForPlayer:player now:now];
        }
    }
    return nil;
}

#pragma mark - Manual Switch & VIP Fallback

- (void)switchPlayer:(id)player
           channelID:(NSString *)channelID
            toTierID:(NSString *)tierID
    reconfigFallback:(void (^)(void))reconfigFallback
          completion:(void (^)(BOOL, NSString *, NSError *))completion {
    NSDictionary *def = [CCTVNativeRateController definitionForTierID:tierID];
    NSString *normalizedTier = def[@"id"];
    [CCTVNativeRateController setPreferredTierID:normalizedTier];
    self.activeTierID = normalizedTier;
    self.autoDowngraded = NO;
    self.autoDowngradeReason = @"";
    self.currentlyStalled = NO;
    self.stallStartTime = 0;
    self.recoveryAttempts = 0;
    self.didEnforceSDKRateThisSession = YES;
    [self.stallTimestamps removeAllObjects];

    NSString *targetWindow = [CCTVNativeRateController bitrateWindowForTierID:normalizedTier channelID:channelID];
    NSInteger currentMaxKbps = [CCTVNativeRateController maxKbpsFromWindowString:self.activeBitrateWindow];
    NSInteger targetMaxKbps = [CCTVNativeRateController maxKbpsFromWindowString:targetWindow];
    BOOL needsWiderWindow = (targetMaxKbps > currentMaxKbps && currentMaxKbps > 0);

    // 1. 优先尝试 CicadaPlayer 零重连多轨秒切（当前 Master M3U8 含多轨且覆盖目标码率上限）
    id cicada = CCTVRateFindCicadaCore(player);
    if (cicada && !needsWiderWindow) {
        NSArray<NSDictionary *> *tracks = CCTVRateCollectCicadaVideoTracks(cicada);
        if (tracks.count) self.observedVideoTracks = tracks;
        if ([normalizedTier isEqualToString:CCTVNativeRateTierAuto] && self.observedVideoTracks.count > 1) {
            if (CCTVRateInvokeSelectTrack(cicada, -1)) {
                self.selectedTrackIndex = -1;
                if (completion) completion(YES, @"已切换为自动（ABR 自适应）", nil);
                return;
            }
        } else if (self.observedVideoTracks.count > 1) {
            NSDictionary *chosen = CCTVRatePickTrackForTier(self.observedVideoTracks, normalizedTier);
            if (chosen && CCTVRateInvokeSelectTrack(cicada, [chosen[@"trackIndex"] intValue])) {
                self.selectedTrackIndex = [chosen[@"trackIndex"] integerValue];
                NSString *msg = [NSString stringWithFormat:@"已切换至 %@（%@）", def[@"short"], CCTVRateFormatTrackSummary(chosen)];
                if (completion) completion(YES, msg, nil);
                return;
            }
        }
    }

    // 2. 尝试 SDK 原生 switchToRate:completionBlock:（按频道真实支持档位向下贴近，绝不掉最低）
    NSString *curCode = @"";
    NSArray<NSDictionary *> *sdkRates = CCTVRateCollectSDKVideoRates(player, &curCode);
    if (sdkRates.count) self.observedSDKRates = sdkRates;
    NSString *sdkRate = [normalizedTier isEqualToString:CCTVNativeRateTierAuto]
        ? @"AD"
        : (CCTVRatePickSDKRateForTier(self.observedSDKRates, normalizedTier)[@"rate"] ?: (def[@"sdkRate"] ?: @"HSD"));
    if (player && sdkRate.length && self.observedSDKRates.count > 0 && !needsWiderWindow) {
        __weak typeof(self) weakSelf = self;
        if (CCTVRateInvokeSwitchToRate(player, sdkRate, ^(NSError *err) {
            if (!err) {
                weakSelf.activeSDKRateCode = sdkRate;
                if (completion) completion(YES, [NSString stringWithFormat:@"已切换至 %@", [CCTVNativeRateController displayTitleForTierID:CCTVRateTierIDForSDKRateCode(sdkRate)]], nil);
            } else if (reconfigFallback) {
                weakSelf.activeBitrateWindow = targetWindow;
                reconfigFallback();
                if (completion) completion(YES, [NSString stringWithFormat:@"已切换至 %@，正在按新码率加载", def[@"title"]], nil);
            } else {
                if (completion) completion(NO, @"档位切换失败", err);
            }
        })) {
            return;
        }
    }

    // 3. 需要扩展码率窗口或原生接口不可用时重建拉流
    if (reconfigFallback) {
        self.activeBitrateWindow = targetWindow;
        reconfigFallback();
        if (completion) completion(YES, [NSString stringWithFormat:@"已切换至 %@，正在按新码率窗口加载", def[@"title"]], nil);
        return;
    }

    if (completion) completion(NO, @"当前播放会话暂不支持切换档位", nil);
}

- (void)handleVIPRateFailureForPlayer:(id)player
                            channelID:(NSString *)channelID
                     reconfigFallback:(void (^)(void))reconfigFallback {
    self.lastStepTime = 0;
    [self performSessionStepDownForPlayer:player
                                channelID:channelID
                                   reason:@"VIP码率受限"
                                      now:NSDate.date.timeIntervalSince1970
                         reconfigFallback:reconfigFallback];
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
        if (narrow && ![@[CCTVNativeRateTier540P, CCTVNativeRateTier480P, CCTVNativeRateTier360P, CCTVNativeRateTierAuto] containsObject:tid]) {
            subtitle = @"该频道源站最高 540P，自动贴近最高可用轨（不掉最低）";
        } else if (self.observedVideoTracks.count > 1) {
            if ([tid isEqualToString:CCTVNativeRateTierAuto]) {
                subtitle = [NSString stringWithFormat:@"实测 %lu 档轨道自适应切换", (unsigned long)self.observedVideoTracks.count];
            } else {
                NSDictionary *matched = CCTVRatePickTrackForTier(self.observedVideoTracks, tid);
                if (matched) {
                    subtitle = [NSString stringWithFormat:@"实测匹配 · %@", CCTVRateFormatTrackSummary(matched)];
                }
            }
        } else if (self.observedSDKRates.count > 0) {
            if ([tid isEqualToString:CCTVNativeRateTierAuto]) {
                subtitle = [NSString stringWithFormat:@"SDK 共 %lu 档固定码率自适应", (unsigned long)self.observedSDKRates.count];
            } else {
                NSDictionary *matched = CCTVRatePickSDKRateForTier(self.observedSDKRates, tid);
                if (matched) {
                    NSString *matchedTier = CCTVRateTierIDForSDKRateCode(matched[@"rate"]);
                    subtitle = [NSString stringWithFormat:@"频道实测匹配 · %@", [CCTVNativeRateController shortBadgeForTierID:matchedTier]];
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
    NSString *prefShort = [CCTVNativeRateController shortBadgeForTierID:[CCTVNativeRateController preferredTierID]];
    NSString *activeShort = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
    if (self.autoDowngraded && ![activeShort isEqualToString:prefShort]) {
        return [NSString stringWithFormat:@"%@ → %@（网速自动降档）", prefShort, activeShort];
    }
    NSUInteger tierCount = MAX(self.observedVideoTracks.count, self.observedSDKRates.count);
    if (tierCount > 1) {
        return [NSString stringWithFormat:@"%@（实测 %lu 档可选）", activeShort, (unsigned long)tierCount];
    }
    if (tierCount == 1) {
        return [NSString stringWithFormat:@"%@（单档源流）", activeShort];
    }
    return [NSString stringWithFormat:@"%@（多档可选）", activeShort];
}

- (NSString *)currentControlSheetBadgeText {
    NSString *activeShort = [CCTVNativeRateController shortBadgeForTierID:self.activeTierID];
    if (self.autoDowngraded) {
        return [NSString stringWithFormat:@"%@ · 自动降档", activeShort];
    }
    if (self.observedVideoTracks.count && self.selectedTrackIndex >= 0) {
        for (NSDictionary *tr in self.observedVideoTracks) {
            if ([tr[@"trackIndex"] integerValue] == self.selectedTrackIndex) {
                NSInteger h = [tr[@"height"] integerValue];
                if (h >= 2160 && ![activeShort isEqualToString:@"4K"]) return [NSString stringWithFormat:@"%@ · 4K", activeShort];
                if (h >= 1080 && ![activeShort containsString:@"1080P"]) return [NSString stringWithFormat:@"%@ · 1080P", activeShort];
                if (h >= 720 && ![activeShort isEqualToString:@"720P"]) return [NSString stringWithFormat:@"%@ · 720P", activeShort];
                if (h >= 520 && ![activeShort isEqualToString:@"576P"]) return [NSString stringWithFormat:@"%@ · 540P", activeShort];
                if (h >= 440 && ![activeShort isEqualToString:@"480P"]) return [NSString stringWithFormat:@"%@ · 480P", activeShort];
            }
        }
    }
    return activeShort;
}

@end
