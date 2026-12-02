#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXTERN NSString *const CCTVNativePreferredRatePreferenceKey;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTierMax;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier4K;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier1080P50;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier1080P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier720P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier540P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier360P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTierAuto;

/// 央视直播页 CNPlayerSDK 频道码率与多档位控制器。
///
/// 职责：
/// 1. 解除 SDK 未登录 NLOGIN 默认 b=200-1600（540P 1.6M）硬限速，默认锁定「最高画质」；
/// 2. 通过 configOptions 注入 VipRatePermission、宽底线高上限 LIVEBitrate_ADRange、
///    全档位 CDNBitrate_info / RateName_info / RateBitrate_info，同时保留 CCTV-3/6/8 窄窗口保护；
/// 3. 在 VDN 就绪与 PrepareDone 时安全探测底层 CicadaPlayer 真实多轨列表并精准 selectTrack:，
///    同时支持运行时无缝切档、IJK/SDK switchToRate: 切换及异常自动降档兜底。
@interface CCTVNativeRateController : NSObject

@property (nonatomic, copy, readonly) NSString *activeChannelID;
@property (nonatomic, copy, readonly) NSString *activeTierID;
@property (nonatomic, copy, readonly) NSString *activeBitrateWindow;
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *observedVideoTracks;
@property (nonatomic, assign, readonly) NSInteger selectedTrackIndex;

+ (NSString *)preferredTierID;
+ (void)setPreferredTierID:(NSString *)tierID;
+ (NSString *)displayTitleForTierID:(NSString *)tierID;
+ (NSString *)shortBadgeForTierID:(NSString *)tierID;
+ (NSString *)bitrateWindowForTierID:(NSString *)tierID channelID:(nullable NSString *)channelID;
+ (BOOL)isNarrowBitrateChannelID:(nullable NSString *)channelID;
+ (NSArray<NSDictionary *> *)allTierDefinitions;

/// 为 playLIVEWithChannelID: / playLIVEWithUrl: / NativeChannelPreloader 生成高码率 configOptions。
+ (NSDictionary *)enrichedConfigOptionsForChannelID:(nullable NSString *)channelID
                                        baseOptions:(nullable NSDictionary *)baseOptions;

/// 按当前首选档位调整自选 UDRM 地址的 b= 码率窗口（保留 CCTV-3/6/8 窄窗口保护）。
+ (NSString *)adjustedUDRMURL:(NSString *)url channelID:(nullable NSString *)channelID;

/// 重置当前频道的观测轨道状态（切换频道或 stopPlayback 时调用）。
- (void)resetForChannelID:(nullable NSString *)channelID;

/// VDN 调度成功（state == 3）时开启 VIP 码率权限并补全 channelConfigItem 档位表。
- (void)handleVDNReadyForPlayer:(nullable id)player channelID:(nullable NSString *)channelID;

/// PrepareDone（loadState == 4）时探测 CicadaPlayer 真实视频轨道并锁定目标/最高轨。
/// 返回供诊断日志输出的摘要字符串（若无需切换或非 Cicada 内核则返回 nil 或简短说明）。
- (nullable NSString *)applyPreferredTrackOnPrepareDoneForPlayer:(nullable id)player
                                                       channelID:(nullable NSString *)channelID;

/// 运行时切换至指定画质档位：优先 Cicada 零重连 selectTrack:，需要扩展码率窗口或 IJK 内核时
/// 使用 SDK switchToRate:completionBlock: 或触发 reconfigFallback 重新起播。
- (void)switchPlayer:(nullable id)player
           channelID:(nullable NSString *)channelID
            toTierID:(NSString *)tierID
    reconfigFallback:(nullable void (^)(void))reconfigFallback
          completion:(nullable void (^)(BOOL ok, NSString *summary, NSError *_Nullable error))completion;

/// 收到 SDK vipRatePlayFailed: 回调时平滑降档恢复。
- (void)handleVIPRateFailureForPlayer:(nullable id)player
                            channelID:(nullable NSString *)channelID
                     reconfigFallback:(nullable void (^)(void))reconfigFallback;

/// 返回供 UI 面板展示的多档位选项（含实测轨道分辨率/码率标注与选中状态）。
- (NSArray<NSDictionary *> *)availableTierOptionsForChannelID:(nullable NSString *)channelID;

/// 当前频道档位与实测多轨状态摘要（供「播放信息」面板显示）。
- (NSString *)playbackInfoSummaryText;

/// 当前档位短标签（供控制中心状态胶囊显示）。
- (NSString *)currentControlSheetBadgeText;

@end

NS_ASSUME_NONNULL_END
