#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 央视/频道页收起播放器或深滚列表时浮现的液态玻璃“正在播放”迷你胶囊。
/// 展示台标、绿点直播脉冲、频道名与当前 EPG 节目；支持播放/暂停、静音、展开播放器，
/// 以及左右轻扫快速切换上一台/下一台。
@interface HostLiveMiniPlayerBar : UIView

@property (nonatomic, copy, nullable) dispatch_block_t onTogglePlayPause;
@property (nonatomic, copy, nullable) dispatch_block_t onToggleMute;
@property (nonatomic, copy, nullable) dispatch_block_t onExpandPlayer;
@property (nonatomic, copy, nullable) void (^onSwipeChannelDelta)(NSInteger delta);

- (void)updateChannelName:(NSString *)channelName
               nowProgram:(nullable NSString *)nowProgram
                logoImage:(nullable UIImage *)logoImage
                   paused:(BOOL)paused
                    muted:(BOOL)muted;

- (void)reloadThemeAppearance;

@end

NS_ASSUME_NONNULL_END
