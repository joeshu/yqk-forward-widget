#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// Builds the Cicada/MPV playback HUD and owns its view references. Playback state
/// and control behavior remain owned by the view controller.
@interface MediaPlaybackCicadaControls : NSObject
@property(nonatomic,strong,readonly) UIView *view;
@property(nonatomic,strong,readonly) UIButton *playPauseButton;
@property(nonatomic,strong,readonly) UIButton *rewindButton;
@property(nonatomic,strong,readonly) UIButton *forwardButton;
@property(nonatomic,strong,readonly) UIButton *rateButton;
@property(nonatomic,strong,readonly) UIButton *optionsButton;
@property(nonatomic,strong,readonly) UIButton *pipButton;
@property(nonatomic,strong,readonly) UIButton *fullscreenButton;
@property(nonatomic,strong,readonly) UISlider *seekSlider;
@property(nonatomic,strong,readonly) UIProgressView *bufferProgressView;
@property(nonatomic,strong,readonly) UIActivityIndicatorView *bufferingSpinner;
@property(nonatomic,strong,readonly) UILabel *elapsedLabel;
@property(nonatomic,strong,readonly) UILabel *durationLabel;

- (instancetype)initWithVideoView:(UIView *)videoView
                           target:(id)target
                 playPauseAction:(SEL)playPauseAction
                     rewindAction:(SEL)rewindAction
                    forwardAction:(SEL)forwardAction
                 fullscreenAction:(SEL)fullscreenAction
                 beginScrubAction:(SEL)beginScrubAction
                changeScrubAction:(SEL)changeScrubAction
                   endScrubAction:(SEL)endScrubAction
                cancelScrubAction:(SEL)cancelScrubAction NS_DESIGNATED_INITIALIZER;
- (void)configurePiPTarget:(nullable id)target action:(nullable SEL)action;
- (instancetype)init NS_UNAVAILABLE;

/// F1: Reparents the control bar cleanly between inline videoView and fullscreen host container,
/// pinning to safeAreaLayoutGuide bottom so controls never float above letterboxed video.
- (void)mountInContainer:(UIView *)container fullscreen:(BOOL)fullscreen;

/// F4: Updates buffer progress bar (0..1) and inline/fullscreen stall spinner.
@property(nonatomic,readonly) BOOL menuPresented;
@property(nonatomic,copy,nullable) void (^onMenuVisibilityChanged)(BOOL presented);
- (void)updateBufferProgress:(float)progress buffering:(BOOL)buffering;
@end

NS_ASSUME_NONNULL_END
