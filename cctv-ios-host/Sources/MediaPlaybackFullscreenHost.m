#import "MediaPlaybackFullscreenHost.h"
#import "MediaPlaybackCicadaControls.h"
#import "PlaybackOverlayController.h"
#import "HostTheme.h"
#import "RuntimeDiagnostics.h"
#import <MediaPlayer/MediaPlayer.h>
#import <math.h>

NSString * const MediaPlaybackStatsHUDPreferenceKey = @"cctv.mediaStatsHUDEnabled.v1";
NSString * const MediaPlaybackStatsHUDPreferenceDidChangeNotification = @"CCTVHostMediaPlaybackStatsHUDPreferenceDidChange";

typedef NS_ENUM(NSInteger, FullscreenPanMode) {
    FullscreenPanModeNone = 0,
    FullscreenPanModeSeek,
    FullscreenPanModeBrightness,
    FullscreenPanModeVolume
};

// The playback controller owns the session. This host presents the render view,
// reparented full controls (F1), gestures (F2), screen lock (F3), and stats HUD (F8).
@interface MediaPlaybackFullscreenHost () <UIGestureRecognizerDelegate>
@property(nonatomic,strong,readwrite) UIButton *closeButton;
@property(nonatomic,strong,readwrite) UIButton *lockButton;
@property(nonatomic,strong,readwrite) UIButton *pipButton;
@property(nonatomic,strong) UIButton *playPauseButton;
@property(nonatomic,weak) MediaPlaybackCicadaControls *attachedControls;
@property(nonatomic,strong) PlaybackOverlayController *overlayController;
@property(nonatomic,assign,readwrite) BOOL controlsLocked;
@property(nonatomic,assign) BOOL controlsHidden;
@property(nonatomic,assign) BOOL playingNow;
@property(nonatomic) BOOL closing;
@property(nonatomic,weak) UIWindowScene *orientationScene;
@property(nonatomic) UIInterfaceOrientationMask orientationToRestore;
@property(nonatomic,strong) UIButton *scaleButton;
@property(nonatomic) BOOL fillVideo;
@property(nonatomic,weak) UIView *aspectFitRenderView;
@property(nonatomic) CGFloat aspectFitRenderViewRatio;
// F2: Gesture feedback pill (sibling Liquid Glass behind UILabel — never inside UILabel)
@property(nonatomic,strong) UIVisualEffectView *feedbackGlass;
@property(nonatomic,strong) UILabel *feedbackLabel;
@property(nonatomic,assign) NSUInteger feedbackGeneration;
@property(nonatomic,assign) FullscreenPanMode panMode;
@property(nonatomic,assign) CGPoint panStartPoint;
@property(nonatomic,assign) NSTimeInterval panStartPosition;
@property(nonatomic,assign) NSTimeInterval panTargetPosition;
@property(nonatomic,assign) CGFloat panStartBrightness;
@property(nonatomic,assign) float panStartVolume;
@property(nonatomic,strong) MPVolumeView *hiddenVolumeView;
@property(nonatomic,assign) BOOL longPressActive;
// F8: Monospace stats HUD (sibling Liquid Glass behind UILabel — never inside UILabel)
@property(nonatomic,strong) UIVisualEffectView *statsGlass;
@property(nonatomic,strong) UILabel *statsLabel;
@property(nonatomic,strong,nullable) NSTimer *statsTimer;
- (void)closeFullscreen;
- (void)notifyClosed;
- (void)refreshStatsHUD;
- (void)applyOverlayVisibility:(BOOL)visible;
- (void)syncStatsHUDTimer;
- (void)showFeedback:(NSString *)text;
@end

@implementation MediaPlaybackFullscreenHost

- (BOOL)shouldAutorotate { return YES; }
- (UIInterfaceOrientationMask)supportedInterfaceOrientations { return UIInterfaceOrientationMaskAllButUpsideDown; }

- (void)dealloc {
    [self.statsTimer invalidate];
    [self.overlayController invalidate];
    [NSNotificationCenter.defaultCenter removeObserver:self];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.view.accessibilityViewIsModal = YES;
    self.view.clipsToBounds = YES;

    // F2: Single tap, double tap (±10s), long press (3x), pan (seek/brightness/volume)
    UITapGestureRecognizer *singleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleSingleTap:)];
    singleTap.cancelsTouchesInView = NO;
    singleTap.delegate = self;

    UITapGestureRecognizer *doubleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(handleDoubleTap:)];
    doubleTap.numberOfTapsRequired = 2;
    doubleTap.cancelsTouchesInView = NO;
    doubleTap.delegate = self;
    [singleTap requireGestureRecognizerToFail:doubleTap];

    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
    longPress.minimumPressDuration = 0.48;
    longPress.cancelsTouchesInView = NO;
    longPress.allowableMovement = 18;
    longPress.delegate = self;

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
    pan.maximumNumberOfTouches = 1;
    pan.cancelsTouchesInView = NO;
    pan.delegate = self;

    [self.view addGestureRecognizer:singleTap];
    [self.view addGestureRecognizer:doubleTap];
    [self.view addGestureRecognizer:longPress];
    [self.view addGestureRecognizer:pan];

    // Hidden MPVolumeView for F2 right-side vertical volume gesture
    self.hiddenVolumeView = [[MPVolumeView alloc] initWithFrame:CGRectMake(-1000, -1000, 1, 1)];
    self.hiddenVolumeView.alpha = 0.001;
    self.hiddenVolumeView.userInteractionEnabled = NO;
    [self.view addSubview:self.hiddenVolumeView];

    // Top-right close button
    UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
    close.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(close, 22.0);
    HostInstallPressFeedback(close);
    [close setImage:[UIImage systemImageNamed:@"xmark"] forState:UIControlStateNormal];
    close.accessibilityLabel = @"退出全屏";
    close.accessibilityIdentifier = @"media-cicada-close-fullscreen";
    [close addTarget:self action:@selector(closeFullscreen) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:close];
    self.closeButton = close;

    // F3: Top-right lock button beside close button
    UIButton *lockBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    lockBtn.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(lockBtn, 22.0);
    HostInstallPressFeedback(lockBtn);
    [lockBtn setImage:[UIImage systemImageNamed:@"lock.open"] forState:UIControlStateNormal];
    lockBtn.accessibilityLabel = @"锁定全屏手势与控制条";
    lockBtn.accessibilityValue = @"未锁定";
    lockBtn.accessibilityIdentifier = @"media-fullscreen-lock";
    [lockBtn addTarget:self action:@selector(toggleLockTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:lockBtn];
    self.lockButton = lockBtn;

    UIButton *pip=[UIButton buttonWithType:UIButtonTypeSystem];
    pip.translatesAutoresizingMaskIntoConstraints=NO;
    HostStyleVideoOverlayGlassButton(pip, 22.0);
    HostInstallPressFeedback(pip);
    [pip setImage:[UIImage systemImageNamed:@"pip.enter"] forState:UIControlStateNormal];
    pip.accessibilityLabel=@"画中画";
    pip.accessibilityIdentifier=@"media-fullscreen-pip";
    pip.accessibilityHint=@"开启或退出画中画";
    pip.hidden=YES;
    [pip addTarget:self action:@selector(togglePiPTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:pip];
    self.pipButton=pip;

    UIButton *scale = [UIButton buttonWithType:UIButtonTypeSystem];
    scale.translatesAutoresizingMaskIntoConstraints = NO;
    HostStyleVideoOverlayGlassButton(scale, 22);
    HostInstallPressFeedback(scale);
    [scale setImage:[UIImage systemImageNamed:@"aspectratio"] forState:UIControlStateNormal];
    scale.accessibilityIdentifier = @"media-fullscreen-scale";
    scale.accessibilityLabel = @"画面比例";
    scale.accessibilityValue = @"完整原比例";
    scale.accessibilityHint = @"切换铺满，可能裁切边缘";
    [scale addTarget:self action:@selector(toggleVideoScale) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:scale];
    self.scaleButton = scale;

    // Fallback play/pause button (hidden when full MediaPlaybackCicadaControls is attached via F1)
    UIButton *playPause=[UIButton buttonWithType:UIButtonTypeSystem];
    playPause.translatesAutoresizingMaskIntoConstraints=NO;
    HostStyleVideoOverlayGlassButton(playPause, 24.0);
    HostInstallPressFeedback(playPause);
    playPause.accessibilityIdentifier = @"media-cicada-fullscreen-playpause";
    [playPause addTarget:self action:@selector(togglePlayPauseTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:playPause];
    self.playPauseButton = playPause;

    // F2: Gesture feedback pill (sibling glass behind UILabel — never inside UILabel)
    self.feedbackGlass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.56], 16.0);
    self.feedbackGlass.translatesAutoresizingMaskIntoConstraints = NO;
    self.feedbackGlass.userInteractionEnabled = NO;
    self.feedbackGlass.hidden = YES;
    self.feedbackGlass.layer.borderWidth = 0.65;
    self.feedbackGlass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [self.view addSubview:self.feedbackGlass];

    self.feedbackLabel = [UILabel new];
    self.feedbackLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.feedbackLabel.font = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleSubheadline] scaledFontForFont:[UIFont systemFontOfSize:14 weight:UIFontWeightSemibold]];
    self.feedbackLabel.adjustsFontForContentSizeCategory = YES;
    self.feedbackLabel.textColor = UIColor.whiteColor;
    self.feedbackLabel.textAlignment = NSTextAlignmentCenter;
    self.feedbackLabel.backgroundColor = UIColor.clearColor;
    self.feedbackLabel.hidden = YES;
    self.feedbackLabel.accessibilityIdentifier = @"media-fullscreen-gesture-feedback";
    [self.view addSubview:self.feedbackLabel];

    // F8: Stats HUD in top-left corner (sibling glass behind UILabel, default OFF)
    self.statsGlass = HostMakeLiquidGlassView(YES, NO, [UIColor colorWithWhite:0.06 alpha:0.58], 10.0);
    self.statsGlass.translatesAutoresizingMaskIntoConstraints = NO;
    self.statsGlass.userInteractionEnabled = NO;
    self.statsGlass.hidden = YES;
    self.statsGlass.layer.borderWidth = 0.6;
    self.statsGlass.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.20].CGColor;
    [self.view addSubview:self.statsGlass];

    self.statsLabel = [UILabel new];
    self.statsLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statsLabel.font = HostMonoCodeFont(11.0, UIFontWeightMedium);
    self.statsLabel.adjustsFontForContentSizeCategory = YES;
    self.statsLabel.textColor = [UIColor colorWithWhite:0.96 alpha:0.95];
    self.statsLabel.numberOfLines = 1;
    self.statsLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    self.statsLabel.backgroundColor = UIColor.clearColor;
    self.statsLabel.hidden = YES;
    self.statsLabel.accessibilityIdentifier = @"media-fullscreen-stats-hud";
    [self.view addSubview:self.statsLabel];

    [NSLayoutConstraint activateConstraints:@[
        [close.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-12],
        [close.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:8],
        [close.widthAnchor constraintEqualToConstant:kHostMinTouchTarget],
        [close.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],

        [lockBtn.trailingAnchor constraintEqualToAnchor:close.leadingAnchor constant:-10],
        [lockBtn.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
        [lockBtn.widthAnchor constraintEqualToConstant:kHostMinTouchTarget],
        [lockBtn.heightAnchor constraintEqualToConstant:kHostMinTouchTarget],

        [scale.trailingAnchor constraintEqualToAnchor:lockBtn.leadingAnchor constant:-10],
        [scale.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
        [scale.widthAnchor constraintEqualToConstant:44],
        [scale.heightAnchor constraintEqualToConstant:44],
        [pip.trailingAnchor constraintEqualToAnchor:scale.leadingAnchor constant:-10],
        [pip.centerYAnchor constraintEqualToAnchor:close.centerYAnchor],
        [pip.widthAnchor constraintEqualToConstant:44],
        [pip.heightAnchor constraintEqualToConstant:44],

        [playPause.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [playPause.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-20],
        [playPause.widthAnchor constraintEqualToConstant:48],
        [playPause.heightAnchor constraintEqualToConstant:48],

        [self.feedbackLabel.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.feedbackLabel.topAnchor constraintEqualToAnchor:close.bottomAnchor constant:10],
        [self.feedbackLabel.heightAnchor constraintGreaterThanOrEqualToConstant:34],
        [self.feedbackGlass.leadingAnchor constraintEqualToAnchor:self.feedbackLabel.leadingAnchor constant:-16],
        [self.feedbackGlass.trailingAnchor constraintEqualToAnchor:self.feedbackLabel.trailingAnchor constant:16],
        [self.feedbackGlass.topAnchor constraintEqualToAnchor:self.feedbackLabel.topAnchor],
        [self.feedbackGlass.bottomAnchor constraintEqualToAnchor:self.feedbackLabel.bottomAnchor],

        [self.statsLabel.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:22],
        [self.statsLabel.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor constant:14],
        [self.statsLabel.trailingAnchor constraintLessThanOrEqualToAnchor:pip.leadingAnchor constant:-18],
        [self.statsGlass.leadingAnchor constraintEqualToAnchor:self.statsLabel.leadingAnchor constant:-10],
        [self.statsGlass.trailingAnchor constraintEqualToAnchor:self.statsLabel.trailingAnchor constant:10],
        [self.statsGlass.topAnchor constraintEqualToAnchor:self.statsLabel.topAnchor constant:-5],
        [self.statsGlass.bottomAnchor constraintEqualToAnchor:self.statsLabel.bottomAnchor constant:5]
    ]];

    // F1: 3-second auto-hide overlay controller (VoiceOver-aware)
    self.overlayController = [PlaybackOverlayController new];
    __weak typeof(self) weakSelf = self;
    self.overlayController.onVisibilityChanged = ^(BOOL visible) {
        [weakSelf applyOverlayVisibility:visible];
    };
    self.overlayController.canAutoHide = ^BOOL {
        MediaPlaybackFullscreenHost *owner = weakSelf;
        return owner && owner.playingNow && !owner.controlsLocked && !owner.attachedControls.seekSlider.tracking && !owner.attachedControls.menuPresented && owner.panMode == FullscreenPanModeNone && !owner.longPressActive && !UIAccessibilityIsVoiceOverRunning();
    };
    [self.overlayController show];

    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(statsPreferenceChanged:) name:MediaPlaybackStatsHUDPreferenceDidChangeNotification object:nil];
    [self syncStatsHUDTimer];
}
#pragma mark - F1 Full Controls Reparenting

- (void)attachControls:(MediaPlaybackCicadaControls *)controls {
    self.attachedControls = controls;
    if (!controls) {
        self.playPauseButton.hidden = NO;
        return;
    }
    [self loadViewIfNeeded];
    [controls mountInContainer:self.view fullscreen:YES];
    self.playPauseButton.hidden = YES;
    controls.view.hidden = self.controlsLocked || self.controlsHidden;
    [self.view bringSubviewToFront:controls.view];
    [self.view bringSubviewToFront:self.closeButton];
    [self.view bringSubviewToFront:self.lockButton];
    [self.view bringSubviewToFront:self.pipButton];
    [self.view bringSubviewToFront:self.feedbackGlass];
    [self.view bringSubviewToFront:self.feedbackLabel];
    if (self.view.subviews.lastObject != self.statsLabel && !self.attachedControls.menuPresented) {
        [self.view bringSubviewToFront:self.statsGlass];
        [self.view bringSubviewToFront:self.statsLabel];
    }
    [self.overlayController show];
}

- (void)toggleControlsVisibility {
    if(UIAccessibilityIsVoiceOverRunning())return;
    self.controlsHidden=!self.controlsHidden;
    NSMutableArray<UIView *> *hud=[NSMutableArray arrayWithObjects:self.closeButton, self.scaleButton, self.playPauseButton, nil];
    if(self.pipButton&&!self.pipButton.hidden)[hud addObject:self.pipButton];
    HostAnimateHUDVisibility(hud, self.controlsHidden);
}

- (void)detachControlsToContainer:(UIView *)inlineContainer {
    MediaPlaybackCicadaControls *controls = self.attachedControls;
    self.attachedControls = nil;
    if (controls && inlineContainer) {
        [controls mountInContainer:inlineContainer fullscreen:NO];
    }
    self.playPauseButton.hidden = NO;
}

- (void)applyOverlayVisibility:(BOOL)visible {
    self.controlsHidden = !visible;
    if (self.controlsLocked) {
        self.scaleButton.alpha = 0.0;
        self.closeButton.alpha = 0.0;
        self.playPauseButton.alpha = 0.0;
        self.pipButton.alpha = 0.0;
        self.attachedControls.view.hidden = YES;
        self.lockButton.alpha = visible ? 1.0 : 0.35;
        return;
    }
    NSMutableArray<UIView *> *targets = [NSMutableArray arrayWithObjects:self.closeButton, self.lockButton, self.scaleButton, nil];
    if (self.pipButton && !self.pipButton.hidden) [targets addObject:self.pipButton];
    if (self.attachedControls) {
        self.attachedControls.view.hidden = !visible;
        self.attachedControls.view.alpha = 1.0;
    } else {
        [targets addObject:self.playPauseButton];
    }
    HostAnimateHUDVisibility(targets, !visible);
}

#pragma mark - F3 Screen Lock

- (void)toggleLockTapped {
    HostHapticImpactMedium();
    self.controlsLocked = !self.controlsLocked;
    [self.lockButton setImage:[UIImage systemImageNamed:self.controlsLocked ? @"lock.fill" : @"lock.open"] forState:UIControlStateNormal];
    self.lockButton.accessibilityValue = self.controlsLocked ? @"已锁定" : @"未锁定";
    self.lockButton.accessibilityLabel = self.controlsLocked ? @"解锁全屏手势与控制条" : @"锁定全屏手势与控制条";
    UIColor *tint = self.controlsLocked ? [HostAccent() colorWithAlphaComponent:0.55] : [UIColor colorWithWhite:0.08 alpha:0.42];
    HostStyleVideoOverlayGlassContainerWithTint(self.lockButton, 22.0, tint);
    self.scaleButton.hidden = self.controlsLocked;
    if (self.onLockChanged) self.onLockChanged(self.controlsLocked);
    if (self.controlsLocked) {
        self.scaleButton.alpha = 0.0;
        self.closeButton.alpha = 0.0;
        self.attachedControls.view.hidden = YES;
        self.playPauseButton.alpha = 0.0;
        self.pipButton.alpha = 0.0;
        self.lockButton.alpha = 1.0;
        [self showFeedback:@"全屏手势已锁定"];
    } else {
        [self.overlayController show];
        [self showFeedback:@"全屏手势已解锁"];
    }
}

#pragma mark - F2 Fullscreen Gestures

- (void)handleSingleTap:(UITapGestureRecognizer *)tap {
    if (UIAccessibilityIsVoiceOverRunning()) return;
    if (self.controlsLocked) {
        self.lockButton.alpha = 1.0;
        [self showFeedback:@"画面已锁定 · 点按右上锁图标解锁"];
        return;
    }
    [self.overlayController toggle];
}

- (void)handleDoubleTap:(UITapGestureRecognizer *)tap {
    if (self.controlsLocked) {
        [self showFeedback:@"画面已锁定 · 点按右上锁图标解锁"];
        return;
    }
    CGSize size = self.view.bounds.size;
    if (size.width <= 1 || size.height <= 1) return;
    CGPoint loc = [tap locationInView:self.view];
    CGFloat xRatio = loc.x / size.width;
    CGFloat yRatio = loc.y / size.height;
    // Match inline dead zones: center 32%-68% and bottom 84%+ do not seek.
    if (yRatio >= 0.84 || (xRatio >= 0.32 && xRatio <= 0.68)) return;
    NSTimeInterval delta = (xRatio < 0.32) ? -10.0 : 10.0;
    HostHapticImpactLight();
    if (self.onSeekBy) self.onSeekBy(delta);
    [self showFeedback:delta < 0 ? @"后退 10 秒" : @"快进 10 秒"];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)press {
    if (self.controlsLocked) return;
    if (press.state == UIGestureRecognizerStateBegan) {
        self.longPressActive = YES;
        HostHapticImpactMedium();
        if (self.onSetTemporaryRate) self.onSetTemporaryRate(3.0);
        [self showFeedback:@"3.0× 临时倍速"];
    } else if (press.state == UIGestureRecognizerStateEnded || press.state == UIGestureRecognizerStateCancelled || press.state == UIGestureRecognizerStateFailed) {
        if (!self.longPressActive) return;
        self.longPressActive = NO;
        if (self.onRestoreRate) self.onRestoreRate();
        double saved = [NSUserDefaults.standardUserDefaults objectForKey:@"cctv.mediaPlaybackRate"] ? [NSUserDefaults.standardUserDefaults doubleForKey:@"cctv.mediaPlaybackRate"] : 1.0;
        [self showFeedback:[NSString stringWithFormat:@"恢复 %.2g×", saved]];
    }
}

- (UISlider *)systemVolumeSlider {
    for (UIView *sub in self.hiddenVolumeView.subviews) {
        if ([sub isKindOfClass:UISlider.class]) return (UISlider *)sub;
    }
    return nil;
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    if (self.controlsLocked) return;
    CGPoint loc = [pan locationInView:self.view];
    CGPoint trans = [pan translationInView:self.view];
    CGSize size = self.view.bounds.size;
    if (size.width <= 1 || size.height <= 1) return;

    if (pan.state == UIGestureRecognizerStateBegan) {
        self.panMode = FullscreenPanModeNone;
        self.panStartPoint = loc;
        self.panStartPosition = self.onQueryPosition ? self.onQueryPosition() : 0;
        self.panTargetPosition = self.panStartPosition;
        UIScreen *screen = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
        self.panStartBrightness = screen.brightness;
        UISlider *volSlider = [self systemVolumeSlider];
        self.panStartVolume = volSlider ? volSlider.value : 0.5f;
    } else if (pan.state == UIGestureRecognizerStateChanged) {
        if (self.panMode == FullscreenPanModeNone) {
            if (fabs(trans.x) < 12 && fabs(trans.y) < 12) return;
            if (fabs(trans.x) > fabs(trans.y)) {
                self.panMode = FullscreenPanModeSeek;
            } else {
                self.panMode = (self.panStartPoint.x < size.width * 0.5) ? FullscreenPanModeBrightness : FullscreenPanModeVolume;
            }
        }
        if (self.panMode == FullscreenPanModeSeek) {
            NSTimeInterval duration = self.onQueryDuration ? self.onQueryDuration() : 0;
            if (!isfinite(duration) || duration <= 0 || !isfinite(self.panStartPosition)) { self.panMode = FullscreenPanModeNone; return; }
            NSTimeInterval maxDelta = MIN(180.0, duration * 0.25);
            NSTimeInterval delta = (trans.x / MAX(120.0, size.width * 0.6)) * maxDelta;
            self.panTargetPosition = MIN(duration, MAX(0, self.panStartPosition + delta));
            NSInteger s = (NSInteger)llround(self.panTargetPosition);
            NSInteger total = (NSInteger)llround(duration);
            [self showFeedback:[NSString stringWithFormat:@"%02ld:%02ld / %02ld:%02ld", (long)(s / 60), (long)(s % 60), (long)(total / 60), (long)(total % 60)]];
        } else if (self.panMode == FullscreenPanModeBrightness) {
            UIScreen *screen = self.view.window.windowScene.screen ?: UIScreen.mainScreen;
            CGFloat next = MIN(1.0, MAX(0.0, self.panStartBrightness - (trans.y / MAX(160.0, size.height * 0.55))));
            screen.brightness = next;
            [self showFeedback:[NSString stringWithFormat:@"亮度 %.0f%%", next * 100.0]];
        } else if (self.panMode == FullscreenPanModeVolume) {
            UISlider *volSlider = [self systemVolumeSlider];
            float next = (float)MIN(1.0, MAX(0.0, self.panStartVolume - (trans.y / MAX(160.0, size.height * 0.55))));
            if (volSlider) volSlider.value = next;
            [self showFeedback:[NSString stringWithFormat:@"音量 %.0f%%", next * 100.0]];
        }
    } else if (pan.state == UIGestureRecognizerStateEnded) {
        if (self.panMode == FullscreenPanModeSeek && self.onSeekTo) {
            self.onSeekTo(self.panTargetPosition);
            HostHapticSelection();
        }
        self.panMode = FullscreenPanModeNone;
    } else if (pan.state == UIGestureRecognizerStateCancelled || pan.state == UIGestureRecognizerStateFailed) {
        self.panMode = FullscreenPanModeNone;
    }
}

- (void)showFeedback:(NSString *)text {
    self.feedbackGeneration++;
    NSUInteger gen = self.feedbackGeneration;
    self.feedbackLabel.text = text;
    self.feedbackLabel.hidden = NO;
    self.feedbackGlass.hidden = NO;
    self.feedbackLabel.alpha = 1.0;
    self.feedbackGlass.alpha = 1.0;
    [self.view bringSubviewToFront:self.feedbackGlass];
    [self.view bringSubviewToFront:self.feedbackLabel];
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(900 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        MediaPlaybackFullscreenHost *owner = weakSelf;
        if (!owner || owner.feedbackGeneration != gen) return;
        [UIView animateWithDuration:UIAccessibilityIsReduceMotionEnabled() ? 0.0 : 0.20 animations:^{
            owner.feedbackLabel.alpha = 0.0;
            owner.feedbackGlass.alpha = 0.0;
        } completion:^(BOOL finished) {
            if (owner.feedbackGeneration == gen) {
                owner.feedbackLabel.hidden = YES;
                owner.feedbackGlass.hidden = YES;
            }
        }];
    });
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldReceiveTouch:(UITouch *)touch {
    for (UIView *view = touch.view; view && view != self.view; view = view.superview) {
        if ([view isKindOfClass:UIControl.class] || view == self.attachedControls.view) return NO;
    }
    return YES;
}

#pragma mark - F8 Stats HUD

- (void)statsPreferenceChanged:(NSNotification *)note {
    [self syncStatsHUDTimer];
}

- (void)syncStatsHUDTimer {
    BOOL enabled = [NSUserDefaults.standardUserDefaults boolForKey:MediaPlaybackStatsHUDPreferenceKey];
    [self.statsTimer invalidate];
    self.statsTimer = nil;
    self.statsGlass.hidden = !enabled;
    self.statsLabel.hidden = !enabled;
    if (!enabled) return;
    [self refreshStatsHUD];
    __weak typeof(self) weakSelf = self;
    self.statsTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(__unused NSTimer *t) {
        [weakSelf refreshStatsHUD];
    }];
}

- (void)refreshStatsHUD {
    if (self.statsLabel.hidden || !self.onRequestStatsSnapshot) return;
    NSDictionary *stats = self.onRequestStatsSnapshot();
    if (!stats.count) {
        self.statsLabel.text = @"统计等待首帧…";
        return;
    }
    NSInteger w = [stats[@"width"] integerValue], h = [stats[@"height"] integerValue];
    double fps = [stats[@"fps"] doubleValue];
    double kbps = [stats[@"bitrateKbps"] doubleValue];
    NSString *hw = [stats[@"hwdec"] isKindOfClass:NSString.class] && [stats[@"hwdec"] length] ? stats[@"hwdec"] : @"软解";
    NSInteger dropped = [stats[@"droppedFrames"] integerValue];
    double buf = [stats[@"bufferAhead"] doubleValue];
    NSString *res = (w > 0 && h > 0) ? [NSString stringWithFormat:@"%ld×%ld", (long)w, (long)h] : @"--";
    NSString *fpsStr = fps > 0.1 ? [NSString stringWithFormat:@"%.1ffps", fps] : @"--fps";
    NSString *rateStr = kbps > 0.5 ? (kbps >= 1000.0 ? [NSString stringWithFormat:@"%.1fMbps", kbps / 1000.0] : [NSString stringWithFormat:@"%.0fkbps", kbps]) : @"--";
    self.statsLabel.text = [NSString stringWithFormat:@"%@ · %@ · %@ · %@ · 丢帧%ld · 缓冲%.1fs", res, fpsStr, rateStr, hw, (long)MAX(0, dropped), MAX(0.0, buf)];
    [self.view bringSubviewToFront:self.statsGlass];
    [self.view bringSubviewToFront:self.statsLabel];
}

#pragma mark - Playback & Render Attachment

- (void)togglePlayPauseTapped {
    HostHapticImpactMedium();
    if (self.onTogglePlayPause) self.onTogglePlayPause();
}

- (void)togglePiPTapped {HostHapticImpactMedium();if(self.onTogglePiP)self.onTogglePiP();}
- (void)updatePiPAvailable:(BOOL)available active:(BOOL)active {
    self.pipButton.hidden=!available;
    [self.pipButton setImage:[UIImage systemImageNamed:active?@"pip.exit":@"pip.enter"] forState:UIControlStateNormal];
    self.pipButton.accessibilityLabel=active?@"退出画中画":@"开启画中画";
}
- (void)updatePlayingState:(BOOL)playing enabled:(BOOL)enabled {
    BOOL stateChanged = (self.playingNow != playing);
    self.playingNow = playing;
    [self.playPauseButton setImage:[UIImage systemImageNamed:playing ? @"pause.fill" : @"play.fill"] forState:UIControlStateNormal];
    self.playPauseButton.accessibilityLabel = playing ? @"暂停" : @"播放";
    self.playPauseButton.enabled = enabled;
    if (stateChanged && !self.attachedControls.menuPresented) {
        if (playing) [self.overlayController rearmAutoHide];
        else [self.overlayController show];
    }
}

- (void)attachAspectFitRenderView:(UIView *)renderView aspectRatio:(CGFloat)aspectRatio {
    if (!renderView) return;
    self.aspectFitRenderView = renderView;
    [self updateAspectFitRenderViewAspectRatio:aspectRatio];
    renderView.translatesAutoresizingMaskIntoConstraints = YES;
    renderView.autoresizingMask = UIViewAutoresizingNone;
    [self.view insertSubview:renderView atIndex:0];
    if (self.backdrop) [self.view sendSubviewToBack:self.backdrop];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
}

- (void)attachAspectFitRenderView:(UIView *)renderView aspectRatio:(CGFloat)aspectRatio discardingConstraints:(NSArray<NSLayoutConstraint *> * _Nullable)constraints {
    [NSLayoutConstraint deactivateConstraints:constraints ?: @[]];
    [self attachAspectFitRenderView:renderView aspectRatio:aspectRatio];
}

- (void)updateAspectFitRenderViewAspectRatio:(CGFloat)aspectRatio {
    self.aspectFitRenderViewRatio = isfinite(aspectRatio) && aspectRatio > 0.1 && aspectRatio < 10.0 ? aspectRatio : (16.0 / 9.0);
    [self.view setNeedsLayout];
}

- (void)toggleVideoScale {
    if (self.controlsLocked || !self.aspectFitRenderView) return;
    self.fillVideo = !self.fillVideo;
    [self.scaleButton setImage:[UIImage systemImageNamed:self.fillVideo ? @"aspectratio.fill" : @"aspectratio"] forState:UIControlStateNormal];
    self.scaleButton.accessibilityValue = self.fillVideo ? @"铺满裁切" : @"完整原比例";
    self.scaleButton.accessibilityHint = self.fillVideo ? @"恢复完整画面" : @"切换铺满，可能裁切边缘";
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self showFeedback:self.scaleButton.accessibilityValue];
    [self.overlayController show];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIView *renderView = self.aspectFitRenderView;
    CGRect bounds = self.view.bounds;
    if (!renderView || bounds.size.width <= 1 || bounds.size.height <= 1) return;
    CGFloat ratio = self.aspectFitRenderViewRatio > 0 ? self.aspectFitRenderViewRatio : (16.0 / 9.0);
    CGFloat width = bounds.size.width, height = bounds.size.height;
    if ((width / height > ratio) != self.fillVideo) width = height * ratio;
    else height = width / ratio;
    CGRect frame = CGRectMake(bounds.origin.x + (bounds.size.width - width) / 2.0, bounds.origin.y + (bounds.size.height - height) / 2.0, width, height);
    CGRect previous = renderView.frame;
    if (fabs(previous.origin.x - frame.origin.x) > 0.5 || fabs(previous.origin.y - frame.origin.y) > 0.5 || fabs(previous.size.width - frame.size.width) > 0.5 || fabs(previous.size.height - frame.size.height) > 0.5) renderView.frame = frame;
    [renderView setNeedsLayout];
}

- (void)requestLandscapeIfPortrait {
    UIWindowScene *scene = self.view.window.windowScene;
    UIInterfaceOrientation orientation = scene.interfaceOrientation;
    if (!scene || !UIInterfaceOrientationIsPortrait(orientation)) return;
    self.orientationScene = scene;
    self.orientationToRestore = (UIInterfaceOrientationMask)(1UL << orientation);
    [self setNeedsUpdateOfSupportedInterfaceOrientations];
    UIWindowSceneGeometryPreferencesIOS *preferences = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:UIInterfaceOrientationMaskLandscape];
    [scene requestGeometryUpdateWithPreferences:preferences errorHandler:^(NSError *error) {
        [RuntimeDiagnostics.shared recordEvent:@"playback_fullscreen_rotation_denied" category:@"playback" fields:@{@"error_code": @(error.code)}];
    }];
}

- (void)restoreOrientationForPresenter:(UIViewController *)presenter {
    UIWindowScene *scene = self.orientationScene;
    if (!self.orientationToRestore || !scene || presenter.viewIfLoaded.window.windowScene != scene) return;
    [presenter setNeedsUpdateOfSupportedInterfaceOrientations];
    UIWindowSceneGeometryPreferencesIOS *preferences = [[UIWindowSceneGeometryPreferencesIOS alloc] initWithInterfaceOrientations:self.orientationToRestore];
    self.orientationToRestore = 0;
    [scene requestGeometryUpdateWithPreferences:preferences errorHandler:nil];
}

- (void)closeFullscreen {
    if (self.isBeingPresented || self.isBeingDismissed || !self.presentingViewController) return;
    HostHapticImpactMedium();
    [self notifyClosed];
}

- (BOOL)accessibilityPerformEscape {
    [self closeFullscreen];
    return self.closing;
}

- (void)notifyClosed {
    if (self.closing) return;
    self.closing = YES;
    [self.statsTimer invalidate];
    self.statsTimer = nil;
    [self.overlayController invalidate];
    dispatch_block_t close = self.onClose;
    self.onClose = nil;
    if (close) close();
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (self.isBeingDismissed) [self notifyClosed];
}

@end
