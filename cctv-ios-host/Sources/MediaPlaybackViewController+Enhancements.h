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
- (void)teardownEnhancements;
- (NSDictionary<NSString *, id> *)buildEnhancementStatsSnapshot;
- (void)setMuteEnabledForEnhancements:(BOOL)muted;
- (void)adjustPlaybackRateByDelta:(double)delta;
- (void)configureFullscreenHostEnhancements:(MediaPlaybackFullscreenHost *)host;
- (void)reportRemotePlaybackProgress:(NSTimeInterval)position duration:(NSTimeInterval)duration paused:(BOOL)paused completed:(BOOL)completed;
- (BOOL)presentFullscreenAutoNextCountdownIfPossibleWithConfirm:(dispatch_block_t)onConfirm;
- (void)handleMPVPictureInPictureFailureNotification:(NSNotification *)notification;
- (void)captureActivePlaybackScreenshotWithCompletion:(void (^)(UIImage * _Nullable image, NSError * _Nullable error))completion;
- (void)captureAndPresentScreenshotFromViewController:(UIViewController *)presenter;

@end

NS_ASSUME_NONNULL_END
