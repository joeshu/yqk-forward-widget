#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

FOUNDATION_EXTERN NSString *const CCTVNativePreferredRatePreferenceKey;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTierMax;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier4K;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier1080P50;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier1080P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier720P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier540P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier480P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTier360P;
FOUNDATION_EXTERN NSString *const CCTVNativeRateTierAuto;

/// 央视直播页 CNPlayerSDK 频道码率与多档位控制器。
///
/// 设计依据（央视影音 7.9.32 逆向 + CDN 实测）：
/// 1. CDN b=200-4000 覆盖全部 5 档实测变体（1080P _pd 3.2M / 720P _td 1.8M /
///    576P _ud 1.35M / 480P _hd 0.9M / 360P _md 0.6M），默认锁定 1080P；
/// 2. 当频道源站最高不足目标档位（如 CCTV-1/2 等 540P 频道）时，按降序贴近取
///    「不超过目标的最高可用轨」，绝不因无最高档而回退到最低码率（360P）；
/// 3. 网速不佳时基于滑动窗口卡顿检测（30s 内卡顿 ≥2 次或单次持续缓冲 ≥4.5s）
///    逐级下调 1 档（1080P → 720P → 576P → 480P → 360P），含 5s 起播保护期、
///    12s 防抖冷却期与 60s 连续流畅回升机制，且不污染用户持久首选档位。
@interface CCTVNativeRateController : NSObject

@property (nonatomic, copy, readonly) NSString *activeChannelID;
@property (nonatomic, copy, readonly) NSString *activeTierID;
@property (nonatomic, copy, readonly) NSString *activeBitrateWindow;
@property (nonatomic, copy, readonly) NSArray<NSDictionary *> *observedVideoTracks;
@property (nonatomic, assign, readonly) NSInteger selectedTrackIndex;
@property (nonatomic, assign, readonly) BOOL autoDowngraded;
@property (nonatomic, copy, readonly) NSString *autoDowngradeReason;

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

/// 重置当前频道的观测轨道与卡顿状态（切换频道或 stopPlayback 时调用）。
- (void)resetForChannelID:(nullable NSString *)channelID;

/// VDN 调度成功（state == 3）时开启 VIP 码率权限并补全 channelConfigItem 档位表。
- (void)handleVDNReadyForPlayer:(nullable id)player channelID:(nullable NSString *)channelID;

/// PrepareDone（loadState == 4）时探测 CicadaPlayer 真实视频轨道并锁定目标/最高可用轨。
- (nullable NSString *)applyPreferredTrackOnPrepareDoneForPlayer:(nullable id)player
                                                       channelID:(nullable NSString *)channelID;

/// 首帧渲染完成时记录起播保护基准，并在 PrepareDone 未拿到轨道时补做一次轨道锁定。
- (nullable NSString *)noteFirstRenderForPlayer:(nullable id)player
                                      channelID:(nullable NSString *)channelID
                                            now:(NSTimeInterval)now;

/// 响应 SDK loadState 变化（11=Stalled 卡顿，12=StalledRecovery 恢复），网速差时逐级下调 1 档。
- (nullable NSString *)noteLoadState:(NSUInteger)loadState
                              player:(nullable id)player
                           channelID:(nullable NSString *)channelID
                                 now:(NSTimeInterval)now
                    reconfigFallback:(nullable void (^)(void))reconfigFallback;

/// 每秒周期回调：持续缓冲 ≥4.5s 时逐级降档；连续流畅 ≥60s 时尝试逐级回升至用户首选档位。
- (nullable NSString *)notePeriodicTickForPlayer:(nullable id)player
                                       channelID:(nullable NSString *)channelID
                                       isPlaying:(BOOL)isPlaying
                                  isTimeshifting:(BOOL)isTimeshifting
                                             now:(NSTimeInterval)now
                                reconfigFallback:(nullable void (^)(void))reconfigFallback;

/// 运行时手动切换至指定画质档位：优先 Cicada 零重连 selectTrack:，需要扩展码率窗口或 IJK 内核时
/// 使用重起播或 SDK switchToRate:completionBlock:。
- (void)switchPlayer:(nullable id)player
           channelID:(nullable NSString *)channelID
            toTierID:(NSString *)tierID
    reconfigFallback:(nullable void (^)(void))reconfigFallback
          completion:(nullable void (^)(BOOL ok, NSString *summary, NSError *_Nullable error))completion;

/// 收到 SDK vipRatePlayFailed: 回调时逐级降档恢复（会话级降档，不污染用户持久首选）。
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
