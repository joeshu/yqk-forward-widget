#import "MediaPlaybackCicadaControls.h"
#import "HostTheme.h"

// Keep UIControl tracking and cancellation semantics, including starts off the thumb.
@interface CCTVMediaTimelineSlider : UISlider
@end

@implementation CCTVMediaTimelineSlider
- (void)previewTouch:(UITouch *)touch {
    CGRect track = [self trackRectForBounds:self.bounds];
    CGFloat left = CGRectGetMidX([self thumbRectForBounds:self.bounds trackRect:track value:self.minimumValue]);
    CGFloat right = CGRectGetMidX([self thumbRectForBounds:self.bounds trackRect:track value:self.maximumValue]);
    if (fabs(right - left) < 1) return;
    CGFloat fraction = ([touch locationInView:self].x - left) / (right - left);
    self.value = self.minimumValue + MIN(1, MAX(0, fraction)) * (self.maximumValue - self.minimumValue);
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}
- (BOOL)beginTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (!self.enabled) return NO;
    [self previewTouch:touch];
    return YES;
}
- (BOOL)continueTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [self previewTouch:touch];
    return YES;
}
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    if (touch) [self previewTouch:touch];
}
@end

@interface CCTVMediaMenuButton : UIButton
@property(nonatomic,assign,readonly) BOOL menuPresented;
@property(nonatomic,copy,nullable) void (^onMenuStateChanged)(BOOL presented);
@end

@implementation CCTVMediaMenuButton
- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction willDisplayMenuForConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    [super contextMenuInteraction:interaction willDisplayMenuForConfiguration:configuration animator:animator];
    _menuPresented = YES;
    if (self.onMenuStateChanged) self.onMenuStateChanged(YES);
}
- (void)contextMenuInteraction:(UIContextMenuInteraction *)interaction willEndForConfiguration:(UIContextMenuConfiguration *)configuration animator:(id<UIContextMenuInteractionAnimating>)animator {
    [super contextMenuInteraction:interaction willEndForConfiguration:configuration animator:animator];
    _menuPresented = NO;
    if (self.onMenuStateChanged) self.onMenuStateChanged(NO);
}
@end

@interface MediaPlaybackCicadaControls ()
@property(nonatomic,strong,readwrite) UIView *view;
- (UIButton *)menuControlButton:(nullable NSString *)symbol label:(NSString *)label onMenuStateChanged:(void (^)(BOOL presented))handler;
@property(nonatomic,strong,readwrite) UIButton *playPauseButton;
@property(nonatomic,strong,readwrite) UIButton *rewindButton;
@property(nonatomic,strong,readwrite) UIButton *forwardButton;
@property(nonatomic,strong,readwrite) UIButton *rateButton;
@property(nonatomic,strong,readwrite) UIButton *optionsButton;
@property(nonatomic,strong,readwrite) UIButton *pipButton;
@property(nonatomic,strong,readwrite) UIButton *fullscreenButton;
@property(nonatomic,strong,readwrite) UISlider *seekSlider;
@property(nonatomic,strong,readwrite) UIProgressView *bufferProgressView;
@property(nonatomic,strong,readwrite) UIActivityIndicatorView *bufferingSpinner;
@property(nonatomic,strong,readwrite) UILabel *elapsedLabel;
@property(nonatomic,strong,readwrite) UILabel *durationLabel;
@property(nonatomic,copy) NSArray<NSLayoutConstraint *> *containerConstraints;
- (UIButton *)controlButton:(NSString *)symbol label:(NSString *)label target:(nullable id)target action:(SEL)action;
@end

@implementation MediaPlaybackCicadaControls

- (instancetype)initWithVideoView:(UIView *)videoView target:(id)target playPauseAction:(SEL)playPauseAction rewindAction:(SEL)rewindAction forwardAction:(SEL)forwardAction fullscreenAction:(SEL)fullscreenAction beginScrubAction:(SEL)beginScrubAction changeScrubAction:(SEL)changeScrubAction endScrubAction:(SEL)endScrubAction cancelScrubAction:(SEL)cancelScrubAction {
    if((self=[super init])) {
        _view=[UIView new];
        _view.translatesAutoresizingMaskIntoConstraints=NO;
        HostStyleVideoOverlayGlassContainer(_view, kHostRadiusCard);
        _view.hidden=YES;
        _view.accessibilityIdentifier=@"media-cicada-controls";

        _rewindButton=[self controlButton:@"gobackward.10" label:@"后退10秒" target:target action:rewindAction];
        _rewindButton.accessibilityIdentifier=@"media-cicada-rewind";
        _rewindButton.accessibilityHint=@"回退 10 秒";

        _playPauseButton=[self controlButton:@"pause.fill" label:@"暂停" target:target action:playPauseAction];
        _playPauseButton.accessibilityIdentifier=@"media-cicada-play-pause";
        _playPauseButton.accessibilityHint=@"暂停或继续播放";

        _forwardButton=[self controlButton:@"goforward.10" label:@"快进10秒" target:target action:forwardAction];
        _forwardButton.accessibilityIdentifier=@"media-cicada-forward";
        _forwardButton.accessibilityHint=@"快进 10 秒";

        __weak typeof(self) weakControls = self;
        _rateButton=[self menuControlButton:nil label:@"倍速" onMenuStateChanged:^(BOOL presented){
            MediaPlaybackCicadaControls *o = weakControls;
            if (o && o.onMenuVisibilityChanged) o.onMenuVisibilityChanged(o.menuPresented);
        }];
        _rateButton.accessibilityIdentifier=@"media-cicada-rate";
        _rateButton.showsMenuAsPrimaryAction=YES;
        _rateButton.accessibilityHint=@"调整播放倍速";

        _optionsButton=[self menuControlButton:@"slider.horizontal.3" label:@"画面比例与播放设置" onMenuStateChanged:^(BOOL presented){
            MediaPlaybackCicadaControls *o = weakControls;
            if (o && o.onMenuVisibilityChanged) o.onMenuVisibilityChanged(o.menuPresented);
        }];
        _optionsButton.accessibilityIdentifier=@"media-cicada-options";
        _optionsButton.showsMenuAsPrimaryAction=YES;
        _optionsButton.accessibilityHint=@"画面比例与播放设置";

        _pipButton=[self controlButton:@"pip.enter" label:@"画中画" target:nil action:NULL];
        _pipButton.accessibilityIdentifier=@"media-cicada-pip";
        _pipButton.accessibilityHint=@"开启或退出画中画";

        _fullscreenButton=[self controlButton:@"arrow.up.left.and.arrow.down.right" label:@"全屏" target:target action:fullscreenAction];
        _fullscreenButton.accessibilityIdentifier=@"media-cicada-fullscreen";
        _fullscreenButton.accessibilityHint=@"进入或退出全屏";

        UIStackView *buttons=[[UIStackView alloc] initWithArrangedSubviews:@[_rewindButton,_playPauseButton,_forwardButton,_rateButton,_optionsButton,_pipButton,_fullscreenButton]];
        buttons.distribution=UIStackViewDistributionFillEqually;
        buttons.spacing=2;

        _elapsedLabel=[UILabel new];
        _elapsedLabel.accessibilityIdentifier=@"media-cicada-elapsed";
        _durationLabel=[UILabel new];
        _durationLabel.accessibilityIdentifier=@"media-cicada-duration";
        for(UILabel *label in @[_elapsedLabel,_durationLabel]){
            label.textColor=UIColor.whiteColor;
            label.font=[UIFont monospacedDigitSystemFontOfSize:11 weight:UIFontWeightMedium];
            [label setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
        }

        // F4: Buffer progress track layered behind UISlider track + compact stall spinner.
        UIView *sliderWrap=[UIView new];
        sliderWrap.translatesAutoresizingMaskIntoConstraints=NO;
        // A centered arranged UIView has no intrinsic height. Give the whole
        // slider a stable hit-test region instead of relying on track sizing.
        [sliderWrap.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active=YES;
        _bufferProgressView=[[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
        _bufferProgressView.translatesAutoresizingMaskIntoConstraints=NO;
        _bufferProgressView.progressTintColor=[UIColor colorWithWhite:1.0 alpha:0.38];
        _bufferProgressView.trackTintColor=[UIColor colorWithWhite:1.0 alpha:0.16];
        _bufferProgressView.userInteractionEnabled=NO;
        _bufferProgressView.accessibilityIdentifier=@"media-cicada-buffer-progress";
        [sliderWrap addSubview:_bufferProgressView];

        _seekSlider=[CCTVMediaTimelineSlider new];
        _seekSlider.translatesAutoresizingMaskIntoConstraints=NO;
        _seekSlider.minimumValue=0;
        _seekSlider.maximumValue=1;
        _seekSlider.minimumTrackTintColor=UIColor.whiteColor;
        _seekSlider.maximumTrackTintColor=UIColor.clearColor;
        _seekSlider.accessibilityLabel=@"播放进度";
        _seekSlider.accessibilityIdentifier=@"media-cicada-progress";
        [_seekSlider addTarget:target action:beginScrubAction forControlEvents:UIControlEventTouchDown];
        [_seekSlider addTarget:target action:changeScrubAction forControlEvents:UIControlEventValueChanged];
        [_seekSlider addTarget:target action:endScrubAction forControlEvents:UIControlEventTouchUpInside|UIControlEventTouchUpOutside];
        [_seekSlider addTarget:target action:cancelScrubAction forControlEvents:UIControlEventTouchCancel];
        [sliderWrap addSubview:_seekSlider];

        [NSLayoutConstraint activateConstraints:@[
            [_bufferProgressView.leadingAnchor constraintEqualToAnchor:sliderWrap.leadingAnchor constant:2],
            [_bufferProgressView.trailingAnchor constraintEqualToAnchor:sliderWrap.trailingAnchor constant:-2],
            [_bufferProgressView.centerYAnchor constraintEqualToAnchor:sliderWrap.centerYAnchor],
            [_bufferProgressView.heightAnchor constraintEqualToConstant:3],
            [_seekSlider.leadingAnchor constraintEqualToAnchor:sliderWrap.leadingAnchor],
            [_seekSlider.trailingAnchor constraintEqualToAnchor:sliderWrap.trailingAnchor],
            [_seekSlider.topAnchor constraintEqualToAnchor:sliderWrap.topAnchor],
            [_seekSlider.bottomAnchor constraintEqualToAnchor:sliderWrap.bottomAnchor]
        ]];

        _bufferingSpinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        _bufferingSpinner.color=UIColor.whiteColor;
        _bufferingSpinner.hidesWhenStopped=YES;
        _bufferingSpinner.accessibilityIdentifier=@"media-cicada-buffering-spinner";
        _bufferingSpinner.accessibilityLabel=@"正在缓冲";

        UIStackView *timeline=[[UIStackView alloc] initWithArrangedSubviews:@[_elapsedLabel,sliderWrap,_bufferingSpinner,_durationLabel]];
        timeline.spacing=8;
        timeline.alignment=UIStackViewAlignmentCenter;
        [timeline.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active=YES;

        UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:@[buttons,timeline]];
        stack.translatesAutoresizingMaskIntoConstraints=NO;
        stack.axis=UILayoutConstraintAxisVertical;
        [_view addSubview:stack];

        [NSLayoutConstraint activateConstraints:@[
            [stack.leadingAnchor constraintEqualToAnchor:_view.leadingAnchor constant:8],
            [stack.trailingAnchor constraintEqualToAnchor:_view.trailingAnchor constant:-8],
            [stack.topAnchor constraintEqualToAnchor:_view.topAnchor constant:2],
            [stack.bottomAnchor constraintEqualToAnchor:_view.bottomAnchor constant:-4]
        ]];

        [self mountInContainer:videoView fullscreen:NO];
    }
    return self;
}

- (void)mountInContainer:(UIView *)container fullscreen:(BOOL)fullscreen {
    if (!container) return;
    if (self.containerConstraints.count) {
        [NSLayoutConstraint deactivateConstraints:self.containerConstraints];
        self.containerConstraints = @[];
    }
    if (self.view.superview != container) {
        [self.view removeFromSuperview];
        [container addSubview:self.view];
    } else {
        [container bringSubviewToFront:self.view];
    }
    CGFloat inset = fullscreen ? 16.0 : 8.0;
    self.containerConstraints = @[
        [self.view.leadingAnchor constraintEqualToAnchor:container.safeAreaLayoutGuide.leadingAnchor constant:inset],
        [self.view.trailingAnchor constraintEqualToAnchor:container.safeAreaLayoutGuide.trailingAnchor constant:-inset],
        [self.view.bottomAnchor constraintEqualToAnchor:container.safeAreaLayoutGuide.bottomAnchor constant:-inset]
    ];
    [NSLayoutConstraint activateConstraints:self.containerConstraints];
    NSString *fsIcon = fullscreen ? @"arrow.down.right.and.arrow.up.left" : @"arrow.up.left.and.arrow.down.right";
    [self.fullscreenButton setImage:[UIImage systemImageNamed:fsIcon] forState:UIControlStateNormal];
    self.fullscreenButton.accessibilityLabel = fullscreen ? @"退出全屏" : @"全屏";
    self.pipButton.hidden = fullscreen;
    [container layoutIfNeeded];
}

- (void)updateBufferProgress:(float)progress buffering:(BOOL)buffering {
    float clamped = isfinite(progress) ? MIN(1.0f, MAX(0.0f, progress)) : 0.0f;
    [self.bufferProgressView setProgress:clamped animated:NO];
    if (buffering) {
        if (!self.bufferingSpinner.isAnimating) [self.bufferingSpinner startAnimating];
    } else {
        if (self.bufferingSpinner.isAnimating) [self.bufferingSpinner stopAnimating];
    }
}

- (UIButton *)controlButton:(NSString *)symbol label:(NSString *)label target:(id)target action:(SEL)action {
    UIButton *button=[UIButton buttonWithType:UIButtonTypeSystem];
    button.tintColor=UIColor.whiteColor;
    button.titleLabel.font=[UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    button.accessibilityLabel=label;
    HostInstallPressFeedback(button);
    if(symbol.length)[button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    else [button setTitle:label forState:UIControlStateNormal];
    if(target&&action)[button addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    [button.heightAnchor constraintGreaterThanOrEqualToConstant:44].active=YES;
    return button;
}
- (void)configurePiPTarget:(nullable id)target action:(nullable SEL)action {
    [self.pipButton removeTarget:nil action:NULL forControlEvents:UIControlEventTouchUpInside];
    if(target&&action)[self.pipButton addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
}
- (BOOL)menuPresented {
    BOOL opt = [self.optionsButton isKindOfClass:CCTVMediaMenuButton.class] && ((CCTVMediaMenuButton *)self.optionsButton).menuPresented;
    BOOL rate = [self.rateButton isKindOfClass:CCTVMediaMenuButton.class] && ((CCTVMediaMenuButton *)self.rateButton).menuPresented;
    return opt || rate;
}

- (UIButton *)menuControlButton:(nullable NSString *)symbol label:(NSString *)label onMenuStateChanged:(void (^)(BOOL presented))handler {
    CCTVMediaMenuButton *button = [CCTVMediaMenuButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.tintColor = UIColor.whiteColor;
    button.titleLabel.font = HostMonospacedDigitFont(12, UIFontWeightSemibold, UIFontTextStyleCaption1);
    if (symbol.length) [button setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    button.accessibilityLabel = label;
    button.onMenuStateChanged = handler;
    HostInstallPressFeedback(button);
    [button.widthAnchor constraintGreaterThanOrEqualToConstant:kHostMinTouchTarget].active = YES;
    [button.heightAnchor constraintEqualToConstant:kHostMinTouchTarget].active = YES;
    return button;
}

@end
