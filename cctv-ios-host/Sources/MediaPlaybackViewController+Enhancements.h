#import "MediaPlaybackViewController.h"

@class HostPlaybackStallRecovery;
@class HostPlayerStatsHUDView;
@class MediaPlaybackFullscreenHost;

NS_ASSUME_NONNULL_BEGIN

@interface MediaPlaybackViewController (Enhancements)

- (HostPlaybackStallRecovery *)stallRecoveryCoordinator;
- (BOOL)executeStallRecoveryAtPosition:(NSTimeInterval)stalledAt engine:(NSString *)engine;
- (void)installInlineStatsHUDIfNeeded;
- (void)refreshInlineStatsHUD;
- (void)toggleInlineStatsHUD;
- (NSDictionary<NSString *, id> *)buildEnhancementStatsSnapshot;
- (void)setMuteEnabledForEnhancements:(BOOL)muted;
- (void)adjustPlaybackRateByDelta:(double)delta;
- (void)configureFullscreenHostEnhancements:(MediaPlaybackFullscreenHost *)host;

@end

NS_ASSUME_NONNULL_END
