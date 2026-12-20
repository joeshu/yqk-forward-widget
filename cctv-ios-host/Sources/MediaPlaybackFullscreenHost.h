#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@class MediaPlaybackCicadaControls;

FOUNDATION_EXPORT NSString * const MediaPlaybackStatsHUDPreferenceKey;
FOUNDATION_EXPORT NSString * const MediaPlaybackStatsHUDPreferenceDidChangeNotification;

@interface MediaPlaybackFullscreenHost : UIViewController
@property(nonatomic,weak,nullable) UIView *backdrop;
@property(nonatomic,copy,nullable) dispatch_block_t onClose;
@property(nonatomic,copy,nullable) dispatch_block_t onTogglePlayPause;
/// F2: Fullscreen gesture callbacks wired to the owning MediaPlaybackViewController.
@property(nonatomic,copy,nullable) void (^onSeekBy)(NSTimeInterval delta);
@property(nonatomic,copy,nullable) void (^onSeekTo)(NSTimeInterval targetTime);
@property(nonatomic,copy,nullable) void (^onScrubPreviewSeekTo)(NSTimeInterval targetTime);
@property(nonatomic,copy,nullable) void (^onRequestPreviewImageAtTime)(NSTimeInterval targetTime, void (^completion)(UIImage * _Nullable image));
@property(nonatomic,copy,nullable) void (^onSetTemporaryRate)(double rate);
@property(nonatomic,copy,nullable) dispatch_block_t onRestoreRate;
@property(nonatomic,copy,nullable) NSTimeInterval (^onQueryDuration)(void);
@property(nonatomic,copy,nullable) NSTimeInterval (^onQueryPosition)(void);
/// F3: Lock state sync callback.
@property(nonatomic,copy,nullable) void (^onLockChanged)(BOOL locked);
@property(nonatomic,copy,nullable) void (^onScaleFillChanged)(BOOL fillVideo);
/// F8: Stats snapshot provider (called every 2s when stats HUD is enabled).
@property(nonatomic,copy,nullable) NSDictionary<NSString *, id> * _Nullable (^onRequestStatsSnapshot)(void);
@property(nonatomic,copy,nullable) dispatch_block_t onTogglePiP;
@property(nonatomic,copy,nullable) dispatch_block_t onOpenDrawer;
@property(nonatomic,copy,nullable) dispatch_block_t onOpenDLNACast;
@property(nonatomic,copy,nullable) dispatch_block_t onToggleMute;
@property(nonatomic,copy,nullable) void (^onAdjustRateBy)(double delta);

@property(nonatomic,strong,readonly) UIButton *closeButton;
@property(nonatomic,strong,readonly) UIButton *lockButton;
@property(nonatomic,strong,readonly) UIButton *pipButton;
@property(nonatomic,strong,readonly) UIButton *drawerButton;
@property(nonatomic,strong,readonly) UIButton *dlnaButton;
@property(nonatomic,assign,readonly) BOOL controlsLocked;
@property(nonatomic,assign,readonly) CGFloat videoZoomScale;

- (void)updatePlayingState:(BOOL)playing enabled:(BOOL)enabled;
- (void)updatePiPAvailable:(BOOL)available active:(BOOL)active;
/// F1: Reparents the inline MediaPlaybackCicadaControls into fullscreen host (and restores on exit).
- (void)attachControls:(nullable MediaPlaybackCicadaControls *)controls;
- (void)detachControlsToContainer:(nullable UIView *)inlineContainer;
- (void)attachAspectFitRenderView:(UIView *)renderView aspectRatio:(CGFloat)aspectRatio;
- (void)attachAspectFitRenderView:(UIView *)renderView aspectRatio:(CGFloat)aspectRatio discardingConstraints:(nullable NSArray<NSLayoutConstraint *> *)constraints;
- (void)updateAspectFitRenderViewAspectRatio:(CGFloat)aspectRatio;
- (void)showAutoNextCountdownWithTitle:(NSString *)nextTitle
                               seconds:(NSInteger)seconds
                             onConfirm:(dispatch_block_t)onConfirm
                              onCancel:(nullable dispatch_block_t)onCancel;
- (void)dismissAutoNextCountdown;
- (void)requestLandscapeIfPortrait;
- (void)restoreOrientationForPresenter:(UIViewController *)presenter;
@end

NS_ASSUME_NONNULL_END
